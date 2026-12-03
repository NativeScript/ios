#include "HttpLoader.h"
#import <Foundation/Foundation.h>
#include <algorithm>
#include <cctype>
#include <cstring>

#include <atomic>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <vector>
#include "Caches.h"
#include "Helpers.h"
#include "ModuleInternal.h"
#include "ModuleInternalCallbacks.h"
#include "ModuleUrl.h"
#include "Runtime.h"
#include "RuntimeConfig.h"

namespace tns {

static inline bool StartsWith(const std::string& s, const char* prefix) {
  size_t n = strlen(prefix);
  return s.size() >= n && s.compare(0, n, prefix) == 0;
}

// ─────────────────────────────────────────────────────────────
// Remote-module security gate
//
// Boot-time only: values come from nativescript.config / package.json
// (`security.allowRemoteModules`, `security.remoteModuleAllowlist`) and
// are never registered on ns:runtime getConfig/setConfig.

static std::once_flag s_securityConfigInitFlag;
static bool s_allowRemoteModules = false;
static RemoteModuleAllowlist s_remoteModuleAllowlist;

// Returns true when `url` is authorized by allowlist `entry`.
//
// This is intentionally stricter than a raw string-prefix test: after the
// matched entry text, the next character in `url` must be a URL-component
// boundary ('/', '?', or '#'), the URL must end exactly at the entry, or the
// entry must itself end in '/'. That refuses lookalike-host and lookalike-port
// bypasses — an entry of "https://cdn.example.com" must NOT authorize
// "https://cdn.example.com.attacker.com/x.js" or
// "https://cdn.example.com:9999/x.js". To allow a specific port, include it in
// the allowlist entry (deny-by-default for anything not explicitly listed).
static bool RemoteUrlMatchesAllowlistEntry(const std::string& url, const std::string& entry) {
  if (entry.empty()) return false;
  if (url.size() < entry.size()) return false;
  if (url.compare(0, entry.size(), entry) != 0) return false;
  if (url.size() == entry.size()) return true;  // exact match
  if (entry.back() == '/') return true;         // entry ended at a boundary
  const char next = url[entry.size()];
  return next == '/' || next == '?' || next == '#';
}

static std::string NormalizeRemoteModuleAllowlistEntry(const std::string& entry) {
  const std::string url = NormalizeHttpModuleUrl(entry);
  return url.empty() ? entry : url;
}

RemoteModuleAllowlist RemoteModuleAllowlistFromConfig(id value) {
  RemoteModuleAllowlist allowlist;
  if (![value isKindOfClass:[NSArray class]] || [(NSArray*)value count] == 0) {
    return allowlist;
  }
  allowlist.inForce = true;
  for (id item in (NSArray*)value) {
    if (![item isKindOfClass:[NSString class]]) {
      continue;
    }
    const std::optional<std::string> entry = ToExactUtf8((NSString*)item);
    if (entry.has_value() && !entry->empty()) {
      allowlist.entries.push_back(NormalizeRemoteModuleAllowlistEntry(*entry));
    }
  }
  return allowlist;
}

bool RemoteUrlAllowedByAllowlist(const std::string& url, const RemoteModuleAllowlist& allowlist) {
  if (!allowlist.inForce) {
    return true;
  }
  for (const std::string& entry : allowlist.entries) {
    if (RemoteUrlMatchesAllowlistEntry(url, entry)) {
      return true;
    }
  }
  return false;
}

static void InitializeSecurityConfig() {
  std::call_once(s_securityConfigInitFlag, []() {
    @autoreleasepool {
      id securityValue = Runtime::GetAppConfigValue("security");
      if (!securityValue || ![securityValue isKindOfClass:[NSDictionary class]]) {
        return;
      }

      NSDictionary* security = (NSDictionary*)securityValue;

      id allowRemote = security[@"allowRemoteModules"];
      if (allowRemote && [allowRemote respondsToSelector:@selector(boolValue)]) {
        s_allowRemoteModules = [allowRemote boolValue];
      }

      s_remoteModuleAllowlist = RemoteModuleAllowlistFromConfig(security[@"remoteModuleAllowlist"]);
    }
  });
}

bool IsRemoteModulesAllowed() {
  if (RuntimeConfig.IsDebug) {
    return true;
  }

  InitializeSecurityConfig();
  return s_allowRemoteModules;
}

bool IsRemoteUrlAllowed(const std::string& url) {
  if (RuntimeConfig.IsDebug) {
    return true;
  }

  InitializeSecurityConfig();
  if (!s_allowRemoteModules) {
    return false;
  }

  return RemoteUrlAllowedByAllowlist(url, s_remoteModuleAllowlist);
}

// ─────────────────────────────────────────────────────────────
// Boot-evaluation flag
//
// ─────────────────────────────────────────────────────────────
// HTTP loader helpers

// URLs touched before the client configures anything (the local trampoline's
// clean `/ns/core/*` imports) carry no query, so they canonicalize identically
// under any vocabulary.
std::string CanonicalizeHttpUrlKey(const std::string& url) {
  const std::string normalizedUrl = NormalizeHttpModuleUrl(url);
  return normalizedUrl.empty() ? url : CanonicalizeNormalizedHttpUrlKey(normalizedUrl);
}

std::string CanonicalizeNormalizedHttpUrlKey(const std::string& normalizedUrl) {
  // Per-isolate vocabulary, so this runs on the isolate's own thread only.
  const CanonicalizationConfig* canonConfig = CanonicalizationConfigForCurrentIsolate();
  // Drop fragment entirely
  size_t hashPos = normalizedUrl.find('#');
  std::string noHash =
      (hashPos == std::string::npos) ? normalizedUrl : normalizedUrl.substr(0, hashPos);

  // Locate path start and query start
  size_t schemePos = noHash.find("://");
  if (schemePos == std::string::npos) {
    // Unexpected shape; fall back to removing whole query
    size_t q = noHash.find('?');
    return (q == std::string::npos) ? noHash : noHash.substr(0, q);
  }
  size_t pathStart = noHash.find('/', schemePos + 3);
  if (pathStart == std::string::npos) {
    // No path; nothing to normalize
    return noHash;
  }
  size_t qPos = noHash.find('?', pathStart);
  std::string originAndPath = (qPos == std::string::npos) ? noHash : noHash.substr(0, qPos);
  std::string query = (qPos == std::string::npos) ? std::string() : noHash.substr(qPos + 1);

  // IMPORTANT: This function is used as an HTTP module registry/cache key.
  // For general-purpose HTTP module loading (public internet), the query string
  // can be part of the module's identity (auth, content versioning, routing, etc).
  // Therefore query normalization (sorting/dropping) applies only to dev
  // endpoints, per the client-supplied vocabulary above.
  //
  // The dev server serves every module under ONE canonical URL — module
  // identity IS the URL string. Freshness after an HMR edit is handled by
  // ns:module `invalidateModules` (registry evict) and the server's own
  // response caching headers, never by URL variation. There is deliberately
  // no path-tag vocabulary to collapse here.
  //
  // Why `preserveQueryFor` exists (and is checked BEFORE the dev-endpoint
  // prefix test, so it covers endpoints nested under a dev prefix): for some
  // endpoints the query IS the identity. A framework that fetches recompiled
  // component metadata under a timestamped query is the motivating case —
  // stripping that timestamp would collapse every HMR fetch onto the boot-time
  // cache key, and the client would forever replay stale metadata.
  //
  // Until a client supplies that vocabulary, canonicalization is purely
  // mechanical: the fragment is gone and the query stays, because which params
  // are cache-busters and which paths are dev endpoints is knowledge only the
  // client has. Guessing would silently collapse two distinct modules onto one
  // registry key.
  if (canonConfig == nullptr) {
    return noHash;
  }

  {
    std::string pathOnly = originAndPath.substr(pathStart);
    for (const auto& p : canonConfig->preserveQueryPrefixes) {
      if (!p.empty() && pathOnly.find(p) != std::string::npos) {
        return noHash;  // query preserved verbatim (fragment already removed)
      }
    }
    bool isDevEndpoint = false;
    for (const auto& p : canonConfig->devPathPrefixes) {
      if (!p.empty() && StartsWith(pathOnly, p.c_str())) {
        isDevEndpoint = true;
        break;
      }
    }
    if (!isDevEndpoint) {
      return noHash;
    }
  }

  if (query.empty()) return originAndPath;

  // Keep all params except the configured cache busters; sort for stability.
  std::vector<std::string> kept;
  size_t start = 0;
  while (start <= query.size()) {
    size_t amp = query.find('&', start);
    std::string pair =
        (amp == std::string::npos) ? query.substr(start) : query.substr(start, amp - start);
    if (!pair.empty()) {
      size_t eq = pair.find('=');
      std::string name = (eq == std::string::npos) ? pair : pair.substr(0, eq);
      bool drop = std::find(canonConfig->stripParams.begin(), canonConfig->stripParams.end(),
                            name) != canonConfig->stripParams.end();
      if (!drop) kept.push_back(pair);
    }
    if (amp == std::string::npos) break;
    start = amp + 1;
  }
  if (kept.empty()) return originAndPath;
  std::sort(kept.begin(), kept.end());
  std::string rebuilt = originAndPath + "?";
  for (size_t i = 0; i < kept.size(); i++) {
    if (i > 0) rebuilt += "&";
    rebuilt += kept[i];
  }
  return rebuilt;
}

// ============================================================================
// HTTP module fetching
// ============================================================================
//
// Two fetch primitives back the HTTP ESM loader:
//   - `HttpFetchModule` — the synchronous fetch V8's ResolveModuleCallback
//     falls back to for anything the module-graph walk missed
//     (the callback is synchronous — still true as of 14.9.207.39 — so
//     this fallback must be native and blocking).
//   - `FetchModuleBodyAsync` — the primitive behind the module-graph walk
//     (StartModuleGraphLoad), which fetches the transitive closure
//     concurrently off the JS thread before instantiation begins.
//
// Both issue their requests through StartModuleFetchTask, so they share one
// HTTP cache and its switch, BuildModuleFetchRequest shapes every request,
// and ClassifyModuleResponse judges every response. Neither can drift into
// its own idea of what a valid module response is.
//
// Concurrent per-module fetches overlap with on-device compile, which
// measured fastest on real apps (HMR_API_NECESSITY_REVIEW.md §8.3).

// Forward declarations — these helpers are defined below their first use,
// matching the existing convention in this file.
static bool PerformHttpFetchOnceSync(const std::string& url, std::string& out,
                                     std::string& contentType, int& status, bool& waitExpired);

// ── The module-fetch timeout policy ──────────────────────────────────────────
//
// One request timeout for every module-fetch attempt, read by every path: the
// synchronous fallback, each async attempt, and the session's own default. It
// MUST live in exactly one place — the async session once said 10s while every
// NSMutableURLRequest overrode it to 5s, so raising the session alone would
// have changed nothing.
//
// Debug runtimes get 30s: dev servers transform cold modules on demand, and
// real toolchain responses have been measured at 5–9s — comfortably past the
// old flat 5s, which expired mid-transform. A timed-out dependency fetch left
// the module absent from the registry, hid its subtree from the graph walk,
// and dumped it onto the blocking synchronous fallback (the "module graph
// walk missed" warnings). Release keeps 5s: remote module loading there is
// opt-in through the security gate, and nothing measured justifies relaxing
// its budget.
static NSTimeInterval ModuleFetchTimeoutInterval() {
  return RuntimeConfig.IsDebug ? 30.0 : 5.0;
}

// Transport-error retry delay, shared by the sync and async paths. Long enough
// to let a transient hiccup pass, short enough not to matter against the
// request timeout.
static constexpr double kModuleFetchRetryDelaySeconds = 0.12;

// How long the synchronous fallback waits past the request timeout before it
// gives up on a task whose completion never arrived. The request timeout is an
// idle timeout, so a response still trickling in can legitimately outlast it;
// this margin is what makes the blocking wait finite regardless.
static constexpr double kModuleFetchSyncWaitMarginSeconds = 5.0;

// synchronous-fetch timing histogram.
//
// The histogram is intentionally coarse —
// just three buckets — and we log a summary once per kFetchSyncSummaryEvery
// completions. That keeps the noise low (one line per ~100 fetches) while
// still surfacing tail behavior. The "fast" bucket means a request landed
// in <10ms (typical for a kept-alive HTTP/1.1 connection on loopback);
// "slow" means >100ms (which usually means a fresh TCP/TLS handshake or
// a large response body). If most fetches are "fast", keep-alive is
// working. If most are "slow", we still have churn to track down.
static std::atomic<size_t> g_fetchSyncCount{0};
static std::atomic<uint64_t> g_fetchSyncTotalMs{0};
static std::atomic<size_t> g_fetchSyncFast{0};    // <10ms
static std::atomic<size_t> g_fetchSyncMedium{0};  // 10–99ms
static std::atomic<size_t> g_fetchSyncSlow{0};    // >=100ms
static constexpr size_t kFetchSyncSummaryEvery = 100;

// ── The module response policy ───────────────────────────────────────────────
//
// Module scripts are strict about MIME: the HTML spec's "fetch a single module
// script" fails the fetch outright for anything that is not a JavaScript or
// JSON MIME type, where a classic script would sniff and run it anyway. That
// strictness is the whole point — an SPA dev server answering an unknown path
// with `200 text/html` should say so, not hand HTML to the parser and produce
// `Unexpected token '<'` from somewhere deep in the graph.
//
// Both transports classify here, so the synchronous fallback and the async
// walk cannot disagree about what a response means.

// "text/javascript; charset=utf-8" → "text/javascript": parameters stripped,
// trimmed, lowercased.
static std::string MimeEssence(const std::string& contentType) {
  size_t semi = contentType.find(';');
  std::string essence = semi == std::string::npos ? contentType : contentType.substr(0, semi);
  size_t begin = essence.find_first_not_of(" \t");
  if (begin == std::string::npos) {
    return "";
  }
  size_t end = essence.find_last_not_of(" \t");
  essence = essence.substr(begin, end - begin + 1);
  for (char& c : essence) {
    c = (char)tolower((unsigned char)c);
  }
  return essence;
}

// The HTML spec's JavaScript MIME type essence list, verbatim.
static bool IsJavaScriptMimeEssence(const std::string& essence) {
  static const char* const kJavaScriptEssences[] = {"application/ecmascript",
                                                    "application/javascript",
                                                    "application/x-ecmascript",
                                                    "application/x-javascript",
                                                    "text/ecmascript",
                                                    "text/javascript",
                                                    "text/javascript1.0",
                                                    "text/javascript1.1",
                                                    "text/javascript1.2",
                                                    "text/javascript1.3",
                                                    "text/javascript1.4",
                                                    "text/javascript1.5",
                                                    "text/jscript",
                                                    "text/livescript",
                                                    "text/x-ecmascript",
                                                    "text/x-javascript"};
  for (const char* candidate : kJavaScriptEssences) {
    if (essence == candidate) {
      return true;
    }
  }
  return false;
}

// A JSON MIME type is application/json, text/json, or any `+json` subtype.
static bool IsJsonMimeEssence(const std::string& essence) {
  if (essence == "application/json" || essence == "text/json") {
    return true;
  }
  const std::string suffix = "+json";
  return essence.size() > suffix.size() &&
         essence.compare(essence.size() - suffix.size(), suffix.size(), suffix) == 0;
}

// `transportOk` means a response arrived at all; everything else about it —
// status, MIME, emptiness — is policy decided here. `body` is moved into the
// result on success.
static void ClassifyModuleResponse(const std::string& url, bool transportOk, int status,
                                   const std::string& contentType, std::string& body,
                                   ModuleFetchResult& result) {
  result.status = status;
  result.contentType = contentType;

  if (!transportOk) {
    result.failureReason = "HTTP import failed: " + url + " (network error)";
    return;
  }
  if (status == 204 || status == 205) {
    // "No content" carries no module, which the web treats as a network error
    // for a module script rather than as an empty module.
    result.failureReason =
        "HTTP import failed: " + url + " (status=" + std::to_string(status) + ", no content)";
    return;
  }
  if (status < 200 || status >= 300) {
    result.failureReason =
        "HTTP import failed: " + url + " (status=" + std::to_string(status) + ")";
    return;
  }

  const std::string essence = MimeEssence(contentType);
  if (essence.empty()) {
    result.failureReason =
        "Expected a JavaScript module but '" + url + "' responded with no MIME type";
    return;
  }

  if (IsJsonMimeEssence(essence)) {
    if (body.empty()) {
      result.failureReason =
          "Expected a JSON module but '" + url + "' responded with an empty body";
      return;
    }
    result.kind = ModuleResponseKind::kJson;
  } else if (IsJavaScriptMimeEssence(essence)) {
    result.kind = ModuleResponseKind::kJavaScript;
    // An empty 2xx JavaScript body is a valid module: type-only TypeScript
    // modules transform to zero runtime code and dev servers serve them as
    // empty 200s. Failing here would kill the whole graph with a misleading
    // "status=200".
    if (body.empty()) {
      body = "export {};\n";
      TNS_DEBUG(Esm, "[http-loader] empty 2xx body for %s — serving canonical empty module",
                url.c_str());
    }
  } else {
    result.failureReason =
        "Expected a JavaScript module but '" + url + "' responded with MIME type '" + essence + "'";
    return;
  }

  result.ok = true;
  result.body = std::move(body);
}

bool HttpFetchModule(const std::string& url, ModuleFetchResult& result) {
  result = ModuleFetchResult();

  // Security gate: the single point of enforcement for all HTTP module
  // loading, checked before any network turn.
  if (!IsRemoteUrlAllowed(url)) {
    result.status = 403;
    result.failureReason = "HTTP import blocked: remote module loading is not allowed for " + url;
    TNS_DEBUG(Esm, "[http-esm][security][blocked] %s", url.c_str());
    return false;
  }

  // Hoist the category check once per call so the branches below share a
  // single read.
  const bool traceFetch = tns::LogCategoryEnabled(tns::LogCategory::Fetch);

  // Time the network branch end-to-end so the per-URL log can attribute
  // milliseconds to each fetch. Measured here rather than inside
  // PerformHttpFetchOnceSync so the retry interval is billed to the URL too —
  // which is what the user sees as "this URL was slow".
  const uint64_t netStartUs =
      traceFetch ? (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 * 1000.0) : 0ull;

  std::string body;
  std::string contentType;
  int status = 0;
  bool waitExpired = false;
  bool transportOk = PerformHttpFetchOnceSync(url, body, contentType, status, waitExpired);
  if (!transportOk && !waitExpired) {
    // One retry, and only for a transport error: an HTTP status is an answer,
    // not a failure to communicate, so asking again would just repeat it. An
    // expired wait is not retried: it already blocked this thread for longer
    // than a request may take.
    TNS_DEBUG(Esm, "[http-loader] retrying %s after initial fetch error", url.c_str());
    usleep((useconds_t)(kModuleFetchRetryDelaySeconds * 1000.0 * 1000.0));
    transportOk = PerformHttpFetchOnceSync(url, body, contentType, status, waitExpired);
  }
  // NOTE: no long dev-server-startup retry loop here on purpose. The CLI's
  // `compileWithWatch` gates app deploy/restart on its `vite serve`
  // readiness probe (bundler-compiler-service), so a connection-refused at
  // boot is a real failure, not a startup race — surface it immediately.

  ClassifyModuleResponse(url, transportOk, status, contentType, body, result);
  if (waitExpired) {
    result.failureReason =
        "HTTP import failed: " + url + " (no response within " +
        std::to_string((int)(ModuleFetchTimeoutInterval() + kModuleFetchSyncWaitMarginSeconds)) +
        "s)";
  }

  if (!result.ok) {
    TNS_DEBUG(Esm, "[http-loader][fetch-sync][reject] %s", result.failureReason.c_str());
    return false;
  }

  if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
    const char* ctstr = result.contentType.empty() ? "<none>" : result.contentType.c_str();
    TNS_DEBUG(Esm, "[http-loader] fetched status=%d content-type=%s bytes=%llu", result.status,
              ctstr, (unsigned long long)result.body.size());
  }
  if (traceFetch) {
    const uint64_t netEndUs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 * 1000.0);
    const uint64_t netMs = netEndUs > netStartUs ? (netEndUs - netStartUs) / 1000ull : 0ull;
    TNS_DEBUG(Fetch, "[http-loader][fetch][network] %s bytes=%lu ms=%llu", url.c_str(),
              (unsigned long)result.body.size(), (unsigned long long)netMs);
  }

  return true;
}

// ─────────────────────────────────────────────────────────────
// The module HTTP cache
//
// Module fetches use ephemeral sessions, so no cookies or credentials persist.
// While the cache is enabled each origin has an on-disk NSURLCache in its own
// directory, so one origin's cache can be dropped without touching another's;
// the app's shared NSURLCache is never read, replaced or resized. While it is
// disabled fetches go through sessions without a cache.
//
// The graph walk and the synchronous fallback each have sessions of their
// own, configured alike, so a blocking fallback fetch never waits for a
// connection held by the walk's fetches to the same host. An origin's two
// sessions share its one NSURLCache instance, so what either path stores the
// other reads.
//
// Every session's delegate queue is its own background queue, never the main
// queue, so a thread blocked waiting on one of its tasks does not hold up the
// completion it waits for.
//
// On disk, under Library/Caches/ns-module-http-cache:
//   origins/<percent-encoded origin>/<generation>/   one NSURLCache directory
//   trash/                                           deleted in the background
// A cache is dropped by moving its directory into trash, which is atomic; its
// sessions finish the tasks they have in flight, and anything those tasks store
// lands in the moved directory or, should a write recreate the old path, in a
// generation older than the one the origin uses next. An origin always opens
// its highest generation, and removes the others when it does. At most
// kModuleCacheMaxOrigins origin directories outlive a launch.
//
// All of it is process-wide, guarded by one mutex: fetch threads, every
// isolate's thread and the inspector's socket thread read and change it.

static constexpr NSUInteger kModuleCacheMemoryCapacity = 8 * 1024 * 1024;
static constexpr NSUInteger kModuleCacheDiskCapacity = 256 * 1024 * 1024;

// Origins come and go with dev-server addresses (a new LAN IP or port is a new
// origin), so the partitions kept on disk need a bound: launch keeps this many
// of the most recently opened ones.
static constexpr NSUInteger kModuleCacheMaxOrigins = 8;

// Top-level app config key; `false` starts the process with the cache off.
static constexpr const char* kModuleHttpCacheConfigKey = "moduleHttpCache";

namespace {

enum class ModuleFetchPath { kGraphWalk, kSynchronousFallback };

// One session per path; the fallback's is created on first use, since most
// processes never take the fallback.
struct ModuleSessions {
  NSURLSession* graphWalk = nil;            // retained
  NSURLSession* synchronousFallback = nil;  // retained

  NSURLSession*& For(ModuleFetchPath path) {
    return path == ModuleFetchPath::kGraphWalk ? graphWalk : synchronousFallback;
  }
};

struct ModuleCachePartition {
  NSURLCache* cache = nil;  // retained
  ModuleSessions sessions;
  NSURL* directory = nil;  // retained
  uint64_t generation = 0;
};

struct ModuleHttpCacheState {
  std::mutex mutex;
  bool initialized = false;
  bool userEnabled = true;
  std::set<uint64_t> inspectorDisabledConnections;
  std::map<std::string, ModuleCachePartition> partitions;
  // The generation each origin must open next, set when its cache is dropped
  // in this process.
  std::map<std::string, uint64_t> reservedGenerations;
  ModuleSessions uncached;
  NSURL* root = nil;  // retained
};

ModuleHttpCacheState& CacheState() {
  static auto* state = new ModuleHttpCacheState();
  return *state;
}

}  // namespace

static NSURLSessionConfiguration* ModuleSessionConfiguration(NSURLCache* cache) {
  NSURLSessionConfiguration* config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
  // nil, not the ephemeral configuration's default in-memory cache: an
  // uncached session must not cache at all.
  config.URLCache = cache;
  config.HTTPShouldSetCookies = NO;
  // Every module request overrides this (BuildModuleFetchRequest sets the
  // same policy value); the session default exists so the two settings can
  // never disagree about the budget again.
  config.timeoutIntervalForRequest = ModuleFetchTimeoutInterval();
  config.HTTPMaximumConnectionsPerHost = 32;
  return config;
}

// The session `path` uses with `cache` (nil: uncached), created on first use.
static NSURLSession* SessionLocked(ModuleSessions& sessions, ModuleFetchPath path,
                                   NSURLCache* cache) {
  NSURLSession*& session = sessions.For(path);
  if (session == nil) {
    session = [[NSURLSession sessionWithConfiguration:ModuleSessionConfiguration(cache)] retain];
  }
  return session;
}

// The sessions finish what they have in flight without being used again.
static void RetireSessions(ModuleSessions& sessions) {
  for (NSURLSession* session : {sessions.graphWalk, sessions.synchronousFallback}) {
    [session finishTasksAndInvalidate];
    [session release];
  }
  sessions = ModuleSessions();
}

static NSURL* OriginsDirectory(ModuleHttpCacheState& state) {
  return [state.root URLByAppendingPathComponent:@"origins" isDirectory:YES];
}

static NSURL* TrashDirectory(ModuleHttpCacheState& state) {
  return [state.root URLByAppendingPathComponent:@"trash" isDirectory:YES];
}

// Moves `item` into trash under a fresh name. Returns false only when `item`
// still exists afterwards.
static bool MoveToTrash(ModuleHttpCacheState& state, NSURL* item) {
  NSFileManager* fm = [NSFileManager defaultManager];
  NSURL* trash = TrashDirectory(state);
  [fm createDirectoryAtURL:trash withIntermediateDirectories:YES attributes:nil error:nil];
  NSURL* destination = [trash URLByAppendingPathComponent:[NSUUID UUID].UUIDString];
  if ([fm moveItemAtURL:item toURL:destination error:nil]) {
    return true;
  }
  if (![fm fileExistsAtPath:item.path]) {
    return true;
  }
  return [fm removeItemAtURL:item error:nil];
}

static void PurgeTrashInBackground(ModuleHttpCacheState& state) {
  NSURL* trash = TrashDirectory(state);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    @autoreleasepool {
      NSFileManager* fm = [NSFileManager defaultManager];
      for (NSURL* item in [fm contentsOfDirectoryAtURL:trash
                            includingPropertiesForKeys:nil
                                               options:0
                                                 error:nil]) {
        [fm removeItemAtURL:item error:nil];
      }
    }
  });
}

// "http://127.0.0.1:8080" → "http%3A%2F%2F127.0.0.1%3A8080": collision-free
// and a single path component.
static NSString* OriginDirectoryName(const std::string& origin) {
  static const char kHex[] = "0123456789ABCDEF";
  std::string name;
  for (unsigned char c : origin) {
    if (isalnum(c) || c == '.' || c == '-') {
      name += (char)c;
    } else {
      name += '%';
      name += kHex[c >> 4];
      name += kHex[c & 0xF];
    }
  }
  return [NSString stringWithUTF8String:name.c_str()];
}

// Keeps the kModuleCacheMaxOrigins origin directories opened most recently
// (PartitionLocked stamps each one's modification date) and trashes the rest;
// one whose date cannot be read counts as the oldest. Only safe before any
// partition is open.
static void PruneOriginsLocked(ModuleHttpCacheState& state) {
  NSArray<NSURL*>* origins =
      [[NSFileManager defaultManager] contentsOfDirectoryAtURL:OriginsDirectory(state)
                                    includingPropertiesForKeys:@[ NSURLContentModificationDateKey ]
                                                       options:0
                                                         error:nil];
  if (origins.count <= kModuleCacheMaxOrigins) {
    return;
  }
  auto openedAt = ^NSDate*(NSURL* url) {
    NSDate* date = nil;
    [url getResourceValue:&date forKey:NSURLContentModificationDateKey error:nil];
    return date ?: [NSDate distantPast];
  };
  NSArray<NSURL*>* newestFirst =
      [origins sortedArrayUsingComparator:^NSComparisonResult(NSURL* a, NSURL* b) {
        return [openedAt(b) compare:openedAt(a)];
      }];
  for (NSUInteger i = kModuleCacheMaxOrigins; i < newestFirst.count; i++) {
    MoveToTrash(state, newestFirst[i]);
  }
}

static void InitializeModuleHttpCacheLocked(ModuleHttpCacheState& state) {
  if (state.initialized) {
    return;
  }
  state.initialized = true;

  NSURL* caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory
                                                         inDomains:NSUserDomainMask]
                      .firstObject;
  state.root = [[caches URLByAppendingPathComponent:@"ns-module-http-cache"
                                        isDirectory:YES] retain];

  NSArray<NSString*>* arguments = [NSProcessInfo processInfo].arguments;
  id configured = Runtime::GetAppConfigValue(kModuleHttpCacheConfigKey);
  if ([configured isKindOfClass:[NSNumber class]] && ![(NSNumber*)configured boolValue]) {
    state.userEnabled = false;
  }
  if ([arguments containsObject:@"--nativescript-no-module-cache"]) {
    state.userEnabled = false;
  }

  // Anything at the root besides the two directories above is not a cache
  // this runtime opens, so it goes too.
  NSFileManager* fm = [NSFileManager defaultManager];
  const bool clearAtLaunch = [arguments containsObject:@"--nativescript-clear-module-cache"];
  for (NSURL* item in [fm contentsOfDirectoryAtURL:state.root
                        includingPropertiesForKeys:nil
                                           options:0
                                             error:nil]) {
    NSString* name = item.lastPathComponent;
    if ([name isEqualToString:@"trash"] || ([name isEqualToString:@"origins"] && !clearAtLaunch)) {
      continue;
    }
    MoveToTrash(state, item);
  }
  PruneOriginsLocked(state);
  PurgeTrashInBackground(state);
}

// The partition for `origin`, opened on first use in this process. Opening
// reuses the origin's highest generation on disk unless its cache was dropped
// in this process, and removes every other generation.
static ModuleCachePartition& PartitionLocked(ModuleHttpCacheState& state,
                                             const std::string& origin) {
  auto it = state.partitions.find(origin);
  if (it != state.partitions.end()) {
    return it->second;
  }

  NSFileManager* fm = [NSFileManager defaultManager];
  NSURL* originDirectory =
      [OriginsDirectory(state) URLByAppendingPathComponent:OriginDirectoryName(origin)
                                               isDirectory:YES];
  uint64_t highest = 0;
  NSArray<NSURL*>* entries = [fm contentsOfDirectoryAtURL:originDirectory
                               includingPropertiesForKeys:nil
                                                  options:0
                                                    error:nil];
  for (NSURL* entry in entries) {
    const char* name = entry.lastPathComponent.UTF8String;
    char* end = nullptr;
    const unsigned long long generation = strtoull(name, &end, 10);
    if (end != name && *end == '\0') {
      highest = std::max<uint64_t>(highest, generation);
    }
  }
  auto reserved = state.reservedGenerations.find(origin);
  const uint64_t generation = reserved != state.reservedGenerations.end()
                                  ? reserved->second
                                  : std::max<uint64_t>(highest, 1);

  NSString* generationName = [NSString stringWithFormat:@"%llu", (unsigned long long)generation];
  for (NSURL* entry in entries) {
    if (![entry.lastPathComponent isEqualToString:generationName]) {
      MoveToTrash(state, entry);
    }
  }

  NSURL* directory = [originDirectory URLByAppendingPathComponent:generationName isDirectory:YES];
  [fm createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil];
  // When it was last opened, which is what PruneOriginsLocked keeps by.
  [fm setAttributes:@{NSFileModificationDate : [NSDate date]}
       ofItemAtPath:originDirectory.path
              error:nil];
  ModuleCachePartition& partition = state.partitions[origin];
  partition.cache = [[NSURLCache alloc] initWithMemoryCapacity:kModuleCacheMemoryCapacity
                                                  diskCapacity:kModuleCacheDiskCapacity
                                                  directoryURL:directory];
  partition.directory = [directory retain];
  partition.generation = generation;
  return partition;
}

// Drops the cache of one open partition: its directory moves to trash, an
// empty directory for the next generation takes its place, and both sessions
// are retired.
static void DropPartitionLocked(ModuleHttpCacheState& state, const std::string& origin) {
  auto it = state.partitions.find(origin);
  if (it == state.partitions.end()) {
    return;
  }
  ModuleCachePartition partition = it->second;
  state.partitions.erase(it);

  MoveToTrash(state, partition.directory);
  const uint64_t next = partition.generation + 1;
  state.reservedGenerations[origin] = next;
  NSURL* nextDirectory = [[partition.directory URLByDeletingLastPathComponent]
      URLByAppendingPathComponent:[NSString stringWithFormat:@"%llu", (unsigned long long)next]
                      isDirectory:YES];
  [[NSFileManager defaultManager] createDirectoryAtURL:nextDirectory
                           withIntermediateDirectories:YES
                                            attributes:nil
                                                 error:nil];

  RetireSessions(partition.sessions);
  [partition.cache release];
  [partition.directory release];
}

static void ClearModuleHttpCacheLocked(ModuleHttpCacheState& state) {
  // Every origin at once, opened in this process or not; the open ones then
  // get their next-generation directory back.
  MoveToTrash(state, OriginsDirectory(state));
  std::vector<std::string> open;
  for (const auto& entry : state.partitions) {
    open.push_back(entry.first);
  }
  for (const std::string& origin : open) {
    DropPartitionLocked(state, origin);
  }
  PurgeTrashInBackground(state);
}

void SetModuleHttpCacheEnabled(bool enabled) {
  ModuleHttpCacheState& state = CacheState();
  std::lock_guard<std::mutex> lock(state.mutex);
  @autoreleasepool {
    InitializeModuleHttpCacheLocked(state);
  }
  state.userEnabled = enabled;
}

void SetModuleHttpCacheDisabledByInspector(uint64_t connectionId, bool disabled) {
  ModuleHttpCacheState& state = CacheState();
  std::lock_guard<std::mutex> lock(state.mutex);
  if (disabled) {
    state.inspectorDisabledConnections.insert(connectionId);
  } else {
    state.inspectorDisabledConnections.erase(connectionId);
  }
}

void ClearModuleHttpCache() {
  ModuleHttpCacheState& state = CacheState();
  std::lock_guard<std::mutex> lock(state.mutex);
  @autoreleasepool {
    InitializeModuleHttpCacheLocked(state);
    ClearModuleHttpCacheLocked(state);
  }
}

// Whether a Clear-Site-Data value, a comma-separated list of quoted strings,
// holds "cache" or "*".
static bool ClearSiteDataClearsCache(NSString* value) {
  NSCharacterSet* whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
  for (NSString* item in [value componentsSeparatedByString:@","]) {
    NSString* directive = [item stringByTrimmingCharactersInSet:whitespace];
    if ([directive isEqualToString:@"\"cache\""] || [directive isEqualToString:@"\"*\""]) {
      return true;
    }
  }
  return false;
}

// Clear-Site-Data "cache" drops the cache of the response URL's origin. The
// partition the response was fetched through goes too, which is the same one
// unless a redirect crossed origins: the carrier itself is stored there, and
// left in place it would be replayed from the cache and clear again on every
// hit. Plain http: origins are honoured as well.
static void ApplyClearSiteData(NSURLResponse* response, const std::string& fetchingOrigin) {
  if (![response isKindOfClass:[NSHTTPURLResponse class]]) {
    return;
  }
  NSString* value = [(NSHTTPURLResponse*)response valueForHTTPHeaderField:@"Clear-Site-Data"];
  if (value == nil || !ClearSiteDataClearsCache(value)) {
    return;
  }
  const std::string responseOrigin = HttpUrlOrigin(response.URL.absoluteString.UTF8String ?: "");

  ModuleHttpCacheState& state = CacheState();
  std::lock_guard<std::mutex> lock(state.mutex);
  std::vector<std::string> origins{responseOrigin};
  // Each origin once: a second pass would also trash the next-generation
  // directory the first one reserved.
  if (fetchingOrigin != responseOrigin) {
    origins.push_back(fetchingOrigin);
  }
  for (const std::string& origin : origins) {
    if (origin.empty()) {
      continue;
    }
    if (state.partitions.count(origin) != 0) {
      DropPartitionLocked(state, origin);
    } else {
      MoveToTrash(state,
                  [OriginsDirectory(state) URLByAppendingPathComponent:OriginDirectoryName(origin)
                                                           isDirectory:YES]);
    }
  }
  PurgeTrashInBackground(state);
}

// Shared request builder for every module fetch. Caching follows the protocol
// policy, so the server's response headers decide freshness. Returns an
// autoreleased NSMutableURLRequest (nil for unparseable URLs).
static NSMutableURLRequest* BuildModuleFetchRequest(const std::string& url) {
  NSURL* u = [NSURL URLWithString:[NSString stringWithUTF8String:url.c_str()]];
  if (!u) {
    return nil;
  }

  NSMutableURLRequest* request = [NSMutableURLRequest requestWithURL:u];
  [request setHTTPMethod:@"GET"];
  [request setValue:@"application/javascript, text/javascript, */*;q=0.1"
      forHTTPHeaderField:@"Accept"];
  [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
  [request setTimeoutInterval:ModuleFetchTimeoutInterval()];
  [request setHTTPShouldHandleCookies:NO];
  return request;
}

// What a finished module fetch task produced, read off the NSURLResponse.
// `transportOk` means a response arrived at all; whether it is a usable module
// is ClassifyModuleResponse's call.
struct ModuleFetchOutcome {
  bool transportOk = false;
  int status = 0;
  std::string contentType;
  std::string body;
};

static ModuleFetchOutcome ReadModuleFetchOutcome(NSData* data, NSURLResponse* response,
                                                 NSError* error) {
  ModuleFetchOutcome outcome;
  outcome.transportOk = error == nil;
  if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
    NSHTTPURLResponse* httpResp = (NSHTTPURLResponse*)response;
    outcome.status = (int)[httpResp statusCode];
    NSString* ct = [httpResp allHeaderFields][@"Content-Type"];
    if (ct) {
      const char* utf8 = [ct UTF8String];
      if (utf8) outcome.contentType = std::string(utf8);
    }
  }
  if (data && [data length] > 0) {
    outcome.body.assign(static_cast<const char*>([data bytes]), static_cast<size_t>([data length]));
  }
  return outcome;
}

// Every module request goes out through here, whichever path issued it: the
// cache switch is read now, so it decides this request alone. `handler` runs
// exactly once, on the session's delegate queue, after the response's
// Clear-Site-Data has taken effect, so nothing the loader requests from then on
// can come from the cleared cache. `path` picks which of the two paths' sessions
// carries it. Returns the resumed task, autoreleased.
static NSURLSessionDataTask* StartModuleFetchTask(ModuleFetchPath path,
                                                  NSMutableURLRequest* request,
                                                  void (^handler)(NSData*, NSURLResponse*,
                                                                  NSError*)) {
  ModuleHttpCacheState& state = CacheState();
  std::lock_guard<std::mutex> lock(state.mutex);
  InitializeModuleHttpCacheLocked(state);

  const bool enabled = state.userEnabled && state.inspectorDisabledConnections.empty();
  const std::string origin =
      enabled ? HttpUrlOrigin(request.URL.absoluteString.UTF8String ?: "") : std::string();
  NSURLSession* session = nil;
  if (!origin.empty()) {
    ModuleCachePartition& partition = PartitionLocked(state, origin);
    session = SessionLocked(partition.sessions, path, partition.cache);
  } else {
    [request setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
    [request setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    [request setValue:@"no-cache" forHTTPHeaderField:@"Pragma"];
    session = SessionLocked(state.uncached, path, nil);
  }
  void (^delivered)(NSData*, NSURLResponse*, NSError*) =
      ^(NSData* data, NSURLResponse* response, NSError* error) {
        @autoreleasepool {
          try {
            ApplyClearSiteData(response, origin);
          } catch (...) {
            Log(@"NativeScript: could not apply Clear-Site-Data from a module response");
          }
        }
        handler(data, response, error);
      };
  // Created and resumed under the lock: a cache dropped on another thread
  // invalidates its session, which then refuses new tasks.
  NSURLSessionDataTask* task = [session dataTaskWithRequest:request completionHandler:delivered];
  [task resume];
  return task;
}

// One blocking fetch attempt for the synchronous fallback, on the fallback's
// own session over the same cache as the async path. The wait is bounded: `waitExpired` reports a
// task that had not completed when it ran out, which is then cancelled.
static bool PerformHttpFetchOnceSync(const std::string& url, std::string& out,
                                     std::string& contentType, int& status, bool& waitExpired) {
  waitExpired = false;
  @autoreleasepool {
    NSMutableURLRequest* request = BuildModuleFetchRequest(url);
    if (!request) {
      status = 0;
      return false;
    }

    // Shared with the completion handler, which can outlive this frame when
    // the wait expires.
    struct SyncFetchState {
      dispatch_semaphore_t done = dispatch_semaphore_create(0);
      ModuleFetchOutcome outcome;
      std::string errorDescription;
      ~SyncFetchState() { dispatch_release(done); }
    };
    auto state = std::make_shared<SyncFetchState>();

    const auto fetchStartUs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 * 1000.0);

    NSURLSessionDataTask* task = StartModuleFetchTask(
        ModuleFetchPath::kSynchronousFallback, request,
        ^(NSData* data, NSURLResponse* response, NSError* error) {
          try {
            state->outcome = ReadModuleFetchOutcome(data, response, error);
            if (error != nil) {
              NSString* desc = error.localizedDescription ?: @"<no description>";
              NSString* domain = error.domain ?: @"<no domain>";
              state->errorDescription = std::string(domain.UTF8String) +
                                        " code=" + std::to_string((long)error.code) + " " +
                                        desc.UTF8String;
            }
          } catch (...) {
            state->outcome = ModuleFetchOutcome();
          }
          dispatch_semaphore_signal(state->done);
        });

    const double waitSeconds = request.timeoutInterval + kModuleFetchSyncWaitMarginSeconds;
    if (dispatch_semaphore_wait(
            state->done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitSeconds * NSEC_PER_SEC))) !=
        0) {
      [task cancel];
      waitExpired = true;
      status = 0;
      Log(@"NativeScript: synchronous module fetch of %s got no response within %.0fs", url.c_str(),
          waitSeconds);
      return false;
    }

    const auto fetchEndUs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 * 1000.0);
    const uint64_t fetchMs =
        fetchEndUs > fetchStartUs ? (fetchEndUs - fetchStartUs) / 1000ull : 0ull;
    g_fetchSyncTotalMs.fetch_add(fetchMs, std::memory_order_relaxed);
    if (fetchMs < 10) {
      g_fetchSyncFast.fetch_add(1, std::memory_order_relaxed);
    } else if (fetchMs < 100) {
      g_fetchSyncMedium.fetch_add(1, std::memory_order_relaxed);
    } else {
      g_fetchSyncSlow.fetch_add(1, std::memory_order_relaxed);
    }
    const size_t syncCount = g_fetchSyncCount.fetch_add(1, std::memory_order_relaxed) + 1;
    if (syncCount > 0 && syncCount % kFetchSyncSummaryEvery == 0 &&
        tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
      const size_t fast = g_fetchSyncFast.load(std::memory_order_relaxed);
      const size_t medium = g_fetchSyncMedium.load(std::memory_order_relaxed);
      const size_t slow = g_fetchSyncSlow.load(std::memory_order_relaxed);
      const uint64_t totalMs = g_fetchSyncTotalMs.load(std::memory_order_relaxed);
      const uint64_t avgMs = syncCount ? totalMs / (uint64_t)syncCount : 0;
      TNS_DEBUG(Esm,
                "[http-loader][fetch-sync][summary] count=%lu avg=%llums fast(<10ms)=%lu "
                "medium=%lu slow(>=100ms)=%lu",
                (unsigned long)syncCount, (unsigned long long)avgMs, (unsigned long)fast,
                (unsigned long)medium, (unsigned long)slow);
    }

    ModuleFetchOutcome& outcome = state->outcome;
    status = outcome.status;
    contentType = outcome.contentType;
    if (!outcome.transportOk) {
      TNS_DEBUG(Esm, "[http-loader][fetch-error] url=%s %s status=%d bodyEmpty=%d ms=%llu",
                url.c_str(), state->errorDescription.c_str(), outcome.status,
                outcome.body.empty() ? 1 : 0, (unsigned long long)fetchMs);
      return false;
    }
    out.swap(outcome.body);
    return true;
  }
}

// One network attempt for FetchModuleBodyAsync. Takes ownership of
// `completionHeap` (heap-allocated so the ObjC block can carry the
// std::function across threads without ARC) and guarantees exactly one
// invocation + delete. Retries once on transport error, mirroring the
// single-retry policy of the synchronous path.
//
// `fetchDeadline` (absolute CFAbsoluteTime, 0 = unbounded) is the enclosing
// graph load's fetch budget. Two full policy attempts plus the retry delay
// can outlast the pumped wait's deadline (e.g. 30s + 0.12s + 30s vs a 60s
// graph budget), so a bounded attempt clamps its request timeout to the time
// remaining and the retry fires only while some budget is left. A fetch that
// lands late is still reported — a dep failure stays on the designed path —
// but no request is issued that could only complete past the deadline.
static void PerformModuleFetchAsyncAttempt(
    const std::string& url, int attempt, CFAbsoluteTime fetchDeadline,
    std::function<void(ModuleFetchResult result)>* completionHeap) {
  @autoreleasepool {
    const double remaining =
        fetchDeadline > 0 ? fetchDeadline - CFAbsoluteTimeGetCurrent() : 0;
    if (fetchDeadline > 0 && remaining <= 0) {
      ModuleFetchResult failed;
      failed.failureReason =
          "HTTP import failed: " + url + " (module graph fetch deadline exceeded)";
      (*completionHeap)(std::move(failed));
      delete completionHeap;
      return;
    }

    NSMutableURLRequest* request = BuildModuleFetchRequest(url);
    if (!request) {
      ModuleFetchResult failed;
      failed.failureReason = "HTTP import failed: " + url + " (malformed request URL)";
      (*completionHeap)(std::move(failed));
      delete completionHeap;
      return;
    }

    if (fetchDeadline > 0 && remaining < request.timeoutInterval) {
      [request setTimeoutInterval:remaining];
    }

    const std::string urlCopy = url;
    const uint64_t startUs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 * 1000.0);
    StartModuleFetchTask(
        ModuleFetchPath::kGraphWalk, request,
        ^(NSData* data, NSURLResponse* response, NSError* error) {
          // NSURLSession invokes this block, so a C++ exception leaving it is
          // an std::terminate rather than a failure anyone can report. Nothing
          // here runs JS — the compile is posted to the isolate's own thread —
          // so an escape could only come from an allocation failure, but the
          // containment is structural on purpose: the graph load must hear
          // back exactly once or it waits out its entire deadline.
          bool retrying = false;
          ModuleFetchResult result;
          try {
            ModuleFetchOutcome outcome = ReadModuleFetchOutcome(data, response, error);
            int status = outcome.status;
            std::string contentType = std::move(outcome.contentType);
            std::string body = std::move(outcome.body);

            // Transport error → one retry while the enclosing load's budget
            // can still fit the delay — the same single-retry policy the
            // sync path applies, without blocking any thread. The retry's
            // own request clamps to whatever remains when it fires.
            const bool retryFitsDeadline =
                fetchDeadline <= 0 ||
                fetchDeadline - CFAbsoluteTimeGetCurrent() > kModuleFetchRetryDelaySeconds;
            if (error != nil && attempt == 0 && retryFitsDeadline) {
              TNS_DEBUG(Esm, "[http-loader][fetch-async] retrying %s after transport error: %s",
                        urlCopy.c_str(),
                        (error.localizedDescription ?: @"<no description>").UTF8String);
              dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                           (int64_t)(kModuleFetchRetryDelaySeconds * NSEC_PER_SEC)),
                             dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                               PerformModuleFetchAsyncAttempt(urlCopy, 1, fetchDeadline,
                                                              completionHeap);
                             });
              // Set only once the retry is actually queued: it now owns the
              // completion, and this attempt must not settle it too.
              retrying = true;
            } else {
              ClassifyModuleResponse(urlCopy, error == nil, status, contentType, body, result);

              if (!result.ok) {
                TNS_DEBUG(Esm, "[http-loader][fetch-async][reject] attempt=%d %s", attempt,
                          result.failureReason.c_str());
              } else if (tns::LogCategoryEnabled(tns::LogCategory::Fetch)) {
                const uint64_t endUs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 * 1000.0);
                const uint64_t ms = endUs > startUs ? (endUs - startUs) / 1000ull : 0ull;
                TNS_DEBUG(Fetch, "[http-loader][fetch][async] %s bytes=%lu ms=%llu",
                          urlCopy.c_str(), (unsigned long)result.body.size(),
                          (unsigned long long)ms);
              }
            }
          } catch (...) {
            if (retrying) {
              // The retry owns the completion and will settle it; nothing to
              // report from here.
              return;
            }
            result = ModuleFetchResult();
            result.failureReason =
                "HTTP import failed: " + urlCopy + " (internal error handling the response)";
          }

          if (retrying) {
            return;
          }
          // Guarded for the same reason: the completion posts to the
          // isolate's loop, and a throw on the way out would cross the
          // ObjC boundary instead of failing the load.
          try {
            (*completionHeap)(std::move(result));
          } catch (...) {
            Log(@"NativeScript: module fetch completion threw for %s", urlCopy.c_str());
          }
          delete completionHeap;
        });
  }
}

void FetchModuleBodyAsync(const std::string& url, CFAbsoluteTime fetchDeadline,
                          std::function<void(ModuleFetchResult result)> completion) {
  // Security gate: single point of enforcement, same as HttpFetchModule.
  if (!IsRemoteUrlAllowed(url)) {
    TNS_DEBUG(Esm, "[http-esm][security][blocked] %s", url.c_str());
    ModuleFetchResult blocked;
    blocked.status = 403;
    blocked.failureReason = "HTTP import blocked: remote module loading is not allowed for " + url;
    completion(std::move(blocked));
    return;
  }

  auto* completionHeap = new std::function<void(ModuleFetchResult)>(std::move(completion));
  PerformModuleFetchAsyncAttempt(url, 0, fetchDeadline, completionHeap);
}

// Cold-boot JS-thread runloop pump.
//

}  // namespace tns
