// The link-time platform functions of the runtime-common core.
//
// ns/Platform.h declares a function named Log, which Helpers.h defines as a
// macro, so the core headers come before Helpers.h and the definition below
// names it in parentheses.
#include "ns/AppFiles.h"
#include "ns/IsolateState.h"
#include "ns/JsError.h"
#include "ns/LoaderConfig.h"
#include "ns/Loop.h"
#include "ns/Platform.h"
#include "ns/RuntimeAccess.h"
#include "ns/Thread.h"
#include "ns/http/ModuleTransport.h"
#include "ns/loader/ModuleIdentity.h"

#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <fcntl.h>
#include <pthread/qos.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdio>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

#include "Caches.h"
#include "Helpers.h"
#include "HttpLoader.h"
#include "ModuleUrl.h"
#include "NativeScriptException.h"
#include "NativeScriptPlatform.h"
#include "NsBuiltinModules.h"
#include "Runtime.h"
#include "RuntimeConfig.h"
#include "ada/ada.h"
#include "napi/NapiModules.h"

namespace nativescript::common::platform {

namespace {

tns::LogCategory ToLogCategory(TraceCategory category) {
  switch (category) {
    case TraceCategory::kEsm:
      return tns::LogCategory::Esm;
    case TraceCategory::kFetch:
      return tns::LogCategory::Fetch;
    case TraceCategory::kRegistry:
      return tns::LogCategory::Registry;
  }
  return tns::LogCategory::Esm;
}

std::shared_ptr<const LoaderConfig>& LoaderSnapshotStorage() {
  static std::shared_ptr<const LoaderConfig> snapshot = std::make_shared<const LoaderConfig>();
  return snapshot;
}

}  // namespace

std::shared_ptr<const LoaderConfig> LoaderSnapshot() {
  return std::atomic_load(&LoaderSnapshotStorage());
}

void ApplyThreadPriority(ThreadPriority priority) {
  qos_class_t qos = QOS_CLASS_USER_INITIATED;
  switch (priority) {
    case ThreadPriority::kUserInitiated:
      qos = QOS_CLASS_USER_INITIATED;
      break;
    case ThreadPriority::kUtility:
      qos = QOS_CLASS_UTILITY;
      break;
  }
  pthread_set_qos_class_self_np(qos, 0);
}

void RunJob(const std::function<void()>& job) {
  @autoreleasepool {
    job();
  }
}

std::shared_ptr<Loop> LoopFor(v8::Isolate* isolate) {
  tns::NativeScriptPlatform* platform = tns::NativeScriptPlatform::Instance();
  return platform != nullptr ? platform->LookupEventLoop(isolate) : nullptr;
}

IsolateStateBag* StateBag(v8::Isolate* isolate) {
  tns::Runtime* runtime = tns::Runtime::GetRuntime(isolate);
  return runtime != nullptr ? runtime->StateBag() : nullptr;
}

std::optional<FileInfo> Stat(std::string_view logicalPath) {
  const std::string path(logicalPath);
  struct stat st;
  if (stat(path.c_str(), &st) != 0) {
    return std::nullopt;
  }
  FileInfo info;
  info.isFile = S_ISREG(st.st_mode);
  info.size = static_cast<uint64_t>(st.st_size);
  char token[48];
  snprintf(token, sizeof(token), "%lld.%09ld", static_cast<long long>(st.st_mtimespec.tv_sec),
           static_cast<long>(st.st_mtimespec.tv_nsec));
  info.freshnessToken = token;
  return info;
}

bool ReadFile(std::string_view logicalPath, std::string& out) {
  const std::string path(logicalPath);
  int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
  if (fd < 0) {
    return false;
  }
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
    close(fd);
    return false;
  }
  out.resize(static_cast<size_t>(st.st_size));
  size_t done = 0;
  while (done < out.size()) {
    const ssize_t got = read(fd, out.data() + done, out.size() - done);
    if (got < 0 && errno == EINTR) {
      continue;
    }
    if (got <= 0) {
      break;
    }
    done += static_cast<size_t>(got);
  }
  close(fd);
  return done == out.size();
}

v8::Local<v8::Context> MainContext(v8::Isolate* isolate) {
  return tns::Caches::Get(isolate)->GetContext();
}

v8::MaybeLocal<v8::Module> BuiltinModule(v8::Local<v8::Context> context,
                                         const std::string& specifier) {
  v8::Isolate* isolate = v8::Isolate::GetCurrent();
  try {
    v8::TryCatch tc(isolate);
    v8::Local<v8::Module> module;
    if (tns::NsBuiltinModules::GetModule(context, specifier).ToLocal(&module)) {
      return module;
    }
    if (tc.HasCaught()) {
      // A termination rethrows itself when the TryCatch closes.
      if (!tc.HasTerminated()) {
        tc.ReThrow();
      }
      return v8::MaybeLocal<v8::Module>();
    }
  } catch (tns::NativeScriptException& ex) {
    ex.ReThrowToV8(isolate);
    return v8::MaybeLocal<v8::Module>();
  } catch (JsError& ex) {
    ex.ThrowToV8(isolate);
    return v8::MaybeLocal<v8::Module>();
  } catch (Terminated& ex) {
    ex.ThrowToV8(isolate);
    return v8::MaybeLocal<v8::Module>();
  }
  isolate->ThrowException(v8::Exception::Error(
      tns::ToV8String(isolate, tns::NsBuiltinModules::NotFoundMessage(specifier))));
  return v8::MaybeLocal<v8::Module>();
}

std::optional<v8::MaybeLocal<v8::Value>> RequireNativeAddon(v8::Local<v8::Context> context,
                                                            const std::string& request,
                                                            v8::Local<v8::Object> module) {
  // iOS loads Node-API modules by their registered name only; no file is an
  // addon here.
  if (!module.IsEmpty() || !tns::NapiModules::IsRegistered(request)) {
    return std::nullopt;
  }
  v8::Local<v8::Object> exports;
  if (!tns::NapiModules::GetExports(context, request).ToLocal(&exports)) {
    return v8::MaybeLocal<v8::Value>();
  }
  return v8::MaybeLocal<v8::Value>(exports);
}

void(Log)(std::string_view message) {
  const std::string line(message);
  Log(@"%s", line.c_str());
}

bool TraceEnabled(TraceCategory category) {
  return tns::LogCategoryEnabled(ToLogCategory(category));
}

void Trace(TraceCategory category, std::string_view message) {
  const tns::LogCategory logCategory = ToLogCategory(category);
  if (tns::LogCategoryEnabled(logCategory)) {
    const std::string line(message);
    tns::EmitDebugLog(logCategory, "%s", line.c_str());
  }
}

std::optional<UrlParts> ParseUrl(std::string_view input, std::string_view base) {
  ada::result<ada::url_aggregator> url;
  if (base.empty()) {
    url = ada::parse<ada::url_aggregator>(input, nullptr);
  } else {
    auto baseUrl = ada::parse<ada::url_aggregator>(base, nullptr);
    if (!baseUrl) {
      return std::nullopt;
    }
    url = ada::parse<ada::url_aggregator>(input, &baseUrl.value());
  }
  if (!url) {
    return std::nullopt;
  }
  UrlParts parts;
  parts.href = std::string(url->get_href());
  parts.protocol = std::string(url->get_protocol());
  parts.host = std::string(url->get_host());
  parts.pathname = std::string(url->get_pathname());
  if (url->has_search()) {
    const std::string_view search = url->get_search();
    parts.query = search.empty() ? std::string() : std::string(search.substr(1));
  }
  return parts;
}

// Runs once, under the core's state mutex, on whichever thread first needs the
// loader; it reads app config and launch arguments only.
http::HttpLoaderConfig ReadHttpLoaderConfig() {
  http::HttpLoaderConfig config;
  config.isDebug = RuntimeConfig.IsDebug;
  @autoreleasepool {
    id security = tns::Runtime::GetAppConfigValue("security");
    if ([security isKindOfClass:[NSDictionary class]]) {
      id allowRemote = ((NSDictionary*)security)[@"allowRemoteModules"];
      if ([allowRemote respondsToSelector:@selector(boolValue)]) {
        config.allowRemoteModules = [allowRemote boolValue];
      }
      config.remoteModuleAllowlist =
          tns::RemoteModuleAllowlistItems(((NSDictionary*)security)[@"remoteModuleAllowlist"]);
    }

    id moduleHttpCache = tns::Runtime::GetAppConfigValue("moduleHttpCache");
    if ([moduleHttpCache isKindOfClass:[NSNumber class]] && ![moduleHttpCache boolValue]) {
      config.moduleHttpCacheAtStartup = false;
    }
    if ([[NSProcessInfo processInfo].arguments containsObject:@"--nativescript-no-module-cache"]) {
      config.moduleHttpCacheAtStartup = false;
    }
  }
  return config;
}

http::ModuleTransport& HttpTransport() { return tns::ModuleHttpTransport(); }

}  // namespace nativescript::common::platform

namespace tns {

namespace {

bool EndsWith(std::string_view text, std::string_view suffix) {
  return text.size() >= suffix.size() &&
         text.compare(text.size() - suffix.size(), suffix.size(), suffix) == 0;
}

bool IsFlattenedCodeCacheName(std::string_view name) {
  for (std::string_view kind : {".cache", ".mcache"}) {
    if (!EndsWith(name, kind)) {
      continue;
    }
    std::string_view source = name.substr(0, name.size() - kind.size());
    for (std::string_view extension : {".js", ".mjs", ".cjs"}) {
      if (source.size() > extension.size() && EndsWith(source, extension)) {
        return true;
      }
    }
  }
  return false;
}

// The names code caches had before they moved to codeCacheDir: the source's
// path relative to the app, '/' flattened to '-', plus `.cache` or `.mcache`,
// in the top level of Caches; and the `.XXXXXX` temporaries an interrupted
// write left beside them. Caches is shared with the app, so nothing else may
// match.
bool IsLegacyCodeCacheName(std::string_view name) {
  constexpr size_t kTemporarySuffix = 7;
  return IsFlattenedCodeCacheName(name) ||
         (name.size() > kTemporarySuffix && name[name.size() - kTemporarySuffix] == '.' &&
          IsFlattenedCodeCacheName(name.substr(0, name.size() - kTemporarySuffix)));
}

// Old caches are never read again, so they are deleted once: on the first
// launch that finds no codeCacheDir. The sweep creates it when it is done.
void DeleteLegacyCodeCachesOnce(NSString* cachesDir, NSString* codeCacheDir) {
  static std::once_flag once;
  std::call_once(once, [cachesDir, codeCacheDir]() {
    struct stat st;
    // Decided here, before anything can write a cache and so create the
    // directory.
    if (cachesDir == nil || stat([codeCacheDir fileSystemRepresentation], &st) == 0) {
      return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      @autoreleasepool {
        NSFileManager* fileManager = [NSFileManager defaultManager];
        for (NSString* name in [fileManager contentsOfDirectoryAtPath:cachesDir error:nil]) {
          if (!IsLegacyCodeCacheName([name UTF8String])) {
            continue;
          }
          const char* path =
              [[cachesDir stringByAppendingPathComponent:name] fileSystemRepresentation];
          struct stat entry;
          if (lstat(path, &entry) == 0 && S_ISREG(entry.st_mode)) {
            unlink(path);
          }
        }
        [fileManager createDirectoryAtPath:codeCacheDir
               withIntermediateDirectories:YES
                                attributes:nil
                                     error:nil];
      }
    });
  });
}

// A Mac Catalyst app outside the App Sandbox gets the user's ~/Library/Caches,
// which every such app shares; a sandboxed one gets its container's, and iOS
// always gives each app its own.
bool IsSharedCachesDirectory(NSString* cachesDir) {
#if TARGET_OS_MACCATALYST
  return [cachesDir rangeOfString:@"/Library/Containers/"].location == NSNotFound;
#else
  return false;
#endif
}

struct CachesLocation {
  // Nil when the system gives no Caches directory.
  NSString* caches = nil;
  NSString* app = nil;
  bool shared = false;
};

// Autoreleased strings: use them inside the caller's pool.
CachesLocation ResolveCachesLocation() {
  CachesLocation location;
  NSArray* caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
  location.caches = caches.count > 0 ? caches[0] : nil;
  location.app = location.caches;
  location.shared = location.caches != nil && IsSharedCachesDirectory(location.caches);
  if (location.shared) {
    // The macOS convention for an app's files in the shared directory.
    NSString* bundleId = [[NSBundle mainBundle] bundleIdentifier];
    location.app = [location.caches
        stringByAppendingPathComponent:bundleId != nil ? bundleId
                                                       : [[NSProcessInfo processInfo] processName]];
  }
  return location;
}

// file:// plus the app root's path with every occurrence of BaseDir removed:
// file:///app for the usual layout. Taken from the unstandardized strings,
// which are spelled alike; on a device the standardized app root may not start
// with BaseDir's spelling.
std::string LegacyAppRootOrigin() {
  std::string path = RuntimeConfig.ApplicationPath;
  const std::string& baseDir = RuntimeConfig.BaseDir;
  if (!baseDir.empty()) {
    for (size_t pos = path.find(baseDir); pos != std::string::npos; pos = path.find(baseDir, pos)) {
      path.erase(pos, baseDir.size());
    }
  }
  return "file://" + path;
}

void StartBackgroundObserver() {
  static std::once_flag once;
  std::call_once(once, []() {
    [[NSNotificationCenter defaultCenter]
        addObserverForName:@"UIApplicationDidEnterBackgroundNotification"
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification* note) {
                  Runtime::NotifyAppBackgrounded();
                }];
  });
}

}  // namespace

void RefreshLoaderConfig() {
  nativescript::common::LoaderConfig config;
  config.appRootAliases = {{"/private/var", "/var"}};
  @autoreleasepool {
    // stringByStandardizingPath drops /private only when the shorter path
    // exists; the alias makes the root's spelling that of every key either way.
    NSString* appRoot = [[NSString stringWithUTF8String:RuntimeConfig.ApplicationPath.c_str()]
        stringByStandardizingPath];
    config.appRoot = nativescript::common::loader::CanonicalFilePath(
        appRoot != nil ? std::string([appRoot UTF8String]) : RuntimeConfig.ApplicationPath, config);
  }
  config.virtualFileRoots = {"/app"};
  config.walkNodeModules = true;
  config.globalModuleRoots = {config.appRoot + "/tns_modules",
                              config.appRoot + "/tns_modules/tns-core-modules"};
  config.commonJsThisHasExtends = false;
  // `"appSchemeOrigins": true` in the app's package.json opts into the
  // LoaderConfig defaults: app:// origins and absolute import.meta paths.
  id appSchemeOrigins = tns::Runtime::GetAppConfigValue("appSchemeOrigins");
  if (!([appSchemeOrigins isKindOfClass:[NSNumber class]] && [appSchemeOrigins boolValue])) {
    config.appRootOrigin = LegacyAppRootOrigin();
    config.legacyOrigins = true;
  }
  config.reportedPathPrefix = RuntimeConfig.BaseDir;
  config.isDebug = RuntimeConfig.IsDebug;
  config.enforceImportAttributes = false;
  config.codeCacheEnabled = !RuntimeConfig.IsDebug;
  @autoreleasepool {
    const CachesLocation location = ResolveCachesLocation();
    NSString* codeCacheDir =
        [location.app stringByAppendingPathComponent:@"NativeScript/CodeCache"];
    config.codeCacheDir = codeCacheDir != nil ? [codeCacheDir UTF8String] : "";
    // The top level of a shared Caches holds other apps' files too.
    if (!location.shared) {
      DeleteLegacyCodeCachesOnce(location.caches, codeCacheDir);
    }
  }
  config.v8Flags = Runtime::V8Flags();
  std::atomic_store(&nativescript::common::platform::LoaderSnapshotStorage(),
                    std::make_shared<const nativescript::common::LoaderConfig>(std::move(config)));
  StartBackgroundObserver();
}

std::string AppCachesDirectory() {
  @autoreleasepool {
    NSString* app = ResolveCachesLocation().app;
    return app != nil ? std::string([app fileSystemRepresentation]) : std::string();
  }
}

}  // namespace tns
