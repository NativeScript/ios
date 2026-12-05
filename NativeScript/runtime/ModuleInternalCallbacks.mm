// ModuleInternalCallbacks.mm
#include "ModuleInternalCallbacks.h"
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <sys/qos.h>
#include <sys/stat.h>
#include <v8.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <queue>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>
#include "Caches.h"
#include "EventLoop.h"
#include "ExternalMemory.h"
#include "Helpers.h"  // for tns::Exists
#include "HttpLoader.h"
#include "ModuleInternal.h"  // for CompileFileEsModule / EvaluateModuleGraph
#include "ModuleUrl.h"
#include "NativeScriptException.h"
#include "NativeScriptPlatform.h"
#include "NsBuiltinModules.h"
#include "Runtime.h"  // for GetAppConfigValue
#include "RuntimeConfig.h"
#include "ns/AppFiles.h"
#include "ns/JsError.h"
#include "ns/loader/CodeCache.h"
#include "ns/loader/CodeCacheQueue.h"
#include "ns/loader/FileCompile.h"
#include "ns/loader/ImportMap.h"
#include "ns/loader/LoaderState.h"
#include "ns/loader/ModuleIdentity.h"
#include "ns/loader/ModuleRegistry.h"
#include "ns/loader/Resolver.h"
#include "robin_hood.h"

// Do NOT pull all v8 symbols into namespace here; String would clash with
// other typedefs inside the NativeScript codebase. We refer to v8 symbols
// with explicit `v8::` qualification to avoid ambiguities.

namespace tns {

namespace loader = nativescript::common::loader;

static inline bool StartsWith(const std::string& s, const char* prefix) {
  size_t n = strlen(prefix);
  return s.size() >= n && s.compare(0, n, prefix) == 0;
}

static bool ShouldTraceRegistryKey(const std::string& rawKey, const std::string& registryKey);
static const char* ModuleStatusToString(v8::Module::Status status);
// Defined with the async graph pipeline below; called from
// QuiesceModuleLoadsForIsolate so in-flight walks can't touch a disposed
// isolate.
static void KillAsyncGraphLoadsForIsolate(v8::Isolate* isolate);
static void DrainStreamedCompilesForIsolate(v8::Isolate* isolate);
static v8::MaybeLocal<v8::Module> CompileJsonTextAsEsModule(
    v8::Isolate* isolate, v8::Local<v8::Context> context, const std::string& jsonText,
    const std::string& registryKey, const std::string& displayUrl, const std::string& filePath);

namespace {
struct AsyncGraphLoad;

// ── Off-thread compile of large HTTP module bodies ───────────────────────────
//
// ScriptStreamingTask::Run() works on the isolate's heap from another thread
// (it opens a LocalIsolate), so the isolate must outlive every Run() and a
// task that has run must be destroyed before the isolate is disposed. Hence:
//   - StreamedModuleCompile (StreamedSource + task) is owned by the isolate's
//     ModuleLoaderState and created, finalized and destroyed on the isolate
//     thread only;
//   - background threads hold a StreamTicket, which never owns V8 state;
//   - StreamCompileGate counts Run() calls in flight; teardown closes it and
//     waits for zero before the event loop stops and the state is destroyed.

// Hands the fetched body to the stream. GetMoreData blocks until it is fed or
// cancelled; V8 takes ownership of the chunk and delete[]s it.
class StreamFeed {
 public:
  void Feed(std::unique_ptr<uint8_t[]> chunk, size_t length) {
    std::lock_guard<std::mutex> lock(mutex_);
    chunk_ = std::move(chunk);
    length_ = length;
    ready_ = true;
    cv_.notify_all();
  }

  void Cancel() {
    std::lock_guard<std::mutex> lock(mutex_);
    ready_ = true;
    cv_.notify_all();
  }

  size_t Take(const uint8_t** src) {
    std::unique_lock<std::mutex> lock(mutex_);
    cv_.wait(lock, [this] { return ready_; });
    if (chunk_ == nullptr) {
      return 0;
    }
    *src = chunk_.release();
    return length_;
  }

 private:
  std::mutex mutex_;
  std::condition_variable cv_;
  std::unique_ptr<uint8_t[]> chunk_;
  size_t length_ = 0;
  bool ready_ = false;
};

class FeedSourceStream : public v8::ScriptCompiler::ExternalSourceStream {
 public:
  explicit FeedSourceStream(std::shared_ptr<StreamFeed> feed) : feed_(std::move(feed)) {}
  size_t GetMoreData(const uint8_t** src) override { return feed_->Take(src); }

 private:
  std::shared_ptr<StreamFeed> feed_;
};

class StreamCompileGate {
 public:
  // False once closed: no Run() may start after teardown began.
  bool TryEnter() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (closed_) {
      return false;
    }
    inFlight_++;
    return true;
  }

  // A job queued before teardown began still holds the gate; once closed, its
  // read and compile are wasted work the drain would wait for.
  bool IsClosed() {
    std::lock_guard<std::mutex> lock(mutex_);
    return closed_;
  }

  void Leave() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (--inFlight_ == 0) {
      cv_.notify_all();
    }
  }

  // Isolate thread. A Run() that needs a GC parks until the isolate thread
  // performs it (CollectionBarrier::AwaitCollectionBackground), and the
  // waiting thread is not parked itself, so a plain wait could deadlock:
  // `serviceGcRequests` runs between short waits to let that GC happen.
  void CloseAndDrain(const std::function<void()>& serviceGcRequests) {
    std::unique_lock<std::mutex> lock(mutex_);
    closed_ = true;
    while (inFlight_ > 0) {
      if (cv_.wait_for(lock, std::chrono::milliseconds(2), [this] { return inFlight_ == 0; })) {
        break;
      }
      lock.unlock();
      serviceGcRequests();
      lock.lock();
    }
  }

 private:
  std::mutex mutex_;
  std::condition_variable cv_;
  int inFlight_ = 0;
  bool closed_ = false;
};

// The background threads' view of one streamed compile. `task` is owned by
// the isolate-side StreamedModuleCompile and may be used only between a
// successful gate->TryEnter() and the matching Leave(). `ran` and `ascii` are
// written before the completion task is posted and read after it runs.
struct StreamTicket {
  uint64_t id = 0;
  std::shared_ptr<StreamCompileGate> gate;
  std::shared_ptr<StreamFeed> feed;
  v8::ScriptCompiler::ScriptStreamingTask* task = nullptr;
  bool ran = false;
  bool ascii = false;
};

struct StreamedModuleCompile {
  ~StreamedModuleCompile() {
    if (feed != nullptr) {
      feed->Cancel();
    }
  }
  std::shared_ptr<StreamFeed> feed;
  // Declared before `task`, which points into it.
  std::unique_ptr<v8::ScriptCompiler::StreamedSource> source;
  std::unique_ptr<v8::ScriptCompiler::ScriptStreamingTask> task;
};

// ── Off-thread load of large file modules ───────────────────────────────────
//
// An .mjs file of kStreamingCompileThresholdBytes or more (or, with a fresh
// code cache, kOffThreadCacheConsumeThresholdBytes) is read on a
// StreamCompilePool thread, which then either consumes that cache there or
// runs a streamed compile; the isolate thread only finalizes. The ownership
// rules above apply unchanged: FileModuleCompile holds the V8 tasks and
// belongs to the isolate's ModuleLoaderState, and the pool thread reaches it
// only between gate->TryEnter() and Leave().
struct FileModuleCompile {
  ~FileModuleCompile() {
    if (feed != nullptr) {
      feed->Cancel();
    }
  }
  // Streamed compile, when the file has no fresh code cache.
  std::shared_ptr<StreamFeed> feed;
  // Declared before `streamTask`, which points into it.
  std::unique_ptr<v8::ScriptCompiler::StreamedSource> source;
  std::unique_ptr<v8::ScriptCompiler::ScriptStreamingTask> streamTask;
  // Cache consumption, created and run by the pool thread.
  std::unique_ptr<v8::ScriptCompiler::ConsumeCodeCacheTask> consumeTask;
};

// Bumped by the pool each time a file load posts its completion, so a
// synchronous wait can sleep until there is something to run.
class FileJobSignal {
 public:
  uint64_t Generation() {
    std::lock_guard<std::mutex> lock(mutex_);
    return generation_;
  }

  void Notify() {
    std::lock_guard<std::mutex> lock(mutex_);
    generation_++;
    cv_.notify_all();
  }

  void WaitForChange(uint64_t seen, std::chrono::milliseconds timeout) {
    std::unique_lock<std::mutex> lock(mutex_);
    cv_.wait_for(lock, timeout, [this, seen] { return generation_ != seen; });
  }

 private:
  std::mutex mutex_;
  std::condition_variable cv_;
  uint64_t generation_ = 0;
};

// One file module loading in the background. The pool thread fills the
// result fields and then posts the completion; the isolate thread reads them
// only after that completion ran or `ready` reads true.
struct FileModuleJob {
  enum class Mode { kStream, kConsume };
  uint64_t id = 0;
  v8::Isolate* isolate = nullptr;
  std::shared_ptr<StreamCompileGate> gate;
  std::shared_ptr<FileJobSignal> signal;
  Mode mode = Mode::kStream;
  // As resolved, for the registry's file-path record.
  std::string path;
  // Read, reported (with `query`) and code-cached.
  std::string canonicalPath;
  std::string key;
  std::string query;
  // The code cache as dispatch decided it: fresh for kConsume. Null when
  // caching is off, or once the pool found the source changed since.
  std::optional<nativescript::common::loader::CodeCacheEntry> cache;
  // Valid between gate->TryEnter() and Leave() on the pool thread.
  FileModuleCompile* compile = nullptr;

  // Pool thread results.
  std::string body;
  bool readOk = false;
  bool ascii = false;
  // The stream or the cache consumption ran; without it the isolate thread
  // compiles `body` itself.
  bool ran = false;
  std::atomic<bool> ready{false};

  // Isolate thread only. Walks waiting on this module, each holding one
  // pendingFetches count for it. Strong: nothing else keeps a walk alive
  // while only file loads are outstanding.
  std::vector<std::shared_ptr<AsyncGraphLoad>> waiters;
  // The result has been compiled and registered, or dropped.
  bool finalized = false;
  // Removed from the registry (invalidated) while loading: the result is
  // dropped rather than registered.
  bool superseded = false;
};

// The module-loader state one isolate keeps beside the core's registry and
// vocabulary (ns/loader/LoaderState.h). v8::Global handles are bound to the
// isolate that created them, so each isolate (main + every Worker) keeps its
// own set. Lives in a Caches state slot (Caches::StateFor), so it is
// destroyed with the isolate's Caches — under the teardown Locker, while the
// isolate is still alive — which lets the v8::Global members Reset safely in
// their own destructors; nothing is left to static/thread destructors (where
// __cxa_finalize_ranges-time v8::Global resets crash). Access from the
// isolate's thread only, per the slot contract.
struct ModuleLoaderState {
  // In-flight async graph walks; entries are weak so a finished load frees
  // itself. A pending NSURLSession completion can hold the load's shared_ptr
  // past teardown, so QuiesceModuleLoadsForIsolate must flag these dead and
  // Reset their context Globals while the isolate is still alive — the slot
  // destructor alone is not enough for them.
  std::vector<std::weak_ptr<AsyncGraphLoad>> asyncGraphLoads;

  // HTTP dynamic imports currently fetching/evaluating, for coalescing.
  robin_hood::unordered_set<std::string> modulesInFlight;

  // Dynamic HTTP import waiters: resolve to the module namespace.
  robin_hood::unordered_map<std::string, std::vector<v8::Global<v8::Promise::Resolver>>>
      httpDynamicWaiters;

  // Holds the facade target across that facade's InstantiateModule and nothing
  // else — the facade's resolve callback is the only reader.
  v8::Global<v8::Module> pendingFacadeTarget;

  // Streamed compiles issued and not yet finalized or discarded, by ticket id.
  // QuiesceModuleLoadsForIsolate drains the gate before any of these die.
  std::shared_ptr<StreamCompileGate> streamGate = std::make_shared<StreamCompileGate>();
  std::unordered_map<uint64_t, std::unique_ptr<StreamedModuleCompile>> streamedCompiles;
  uint64_t nextStreamedCompileId = 1;

  // File modules loading in the background, by registry key, and their V8
  // tasks by job id. The tasks share the streaming gate's teardown drain.
  robin_hood::unordered_map<std::string, std::shared_ptr<FileModuleJob>> fileJobs;
  std::unordered_map<uint64_t, std::unique_ptr<FileModuleCompile>> fileCompiles;
  uint64_t nextFileJobId = 1;
  std::shared_ptr<FileJobSignal> fileJobSignal = std::make_shared<FileJobSignal>();
  // SyncModuleLoadScopes on the stack, and the continuations of walks that
  // started before the outermost one and whose file load or HTTP fetch landed
  // inside it. Those continue only once the outermost scope exits: their
  // completion may evaluate modules, which must not happen inside a
  // synchronous load. Walks started inside the scope (the graph being loaded,
  // or an import() its own evaluation awaits) are never parked.
  int syncLoadDepth = 0;
  uint64_t nextWalkSeq = 1;
  uint64_t parkWalksBefore = 0;
  std::vector<std::function<void()>> parkedWalks;

  // import() promises of file modules whose graph is still loading. Kept here
  // rather than in the walk's completion, which may be destroyed off-thread.
  std::unordered_map<uint64_t, v8::Global<v8::Promise::Resolver>> fileDynamicImports;
  uint64_t nextFileDynamicImportId = 1;
};

// This isolate's loader state, or null once teardown has begun — callers must
// bail: QuiesceModuleLoadsForIsolate kills only the loads that exist when it
// runs, so none may start after it.
ModuleLoaderState* ModuleLoaderStateFor(v8::Isolate* isolate) {
  if (Caches::IsTearingDown(isolate) || loader::IsClosing(isolate)) {
    return nullptr;
  }
  return Caches::StateFor<ModuleLoaderState>(isolate);
}

// The single module request in the facade source, and the source itself. Both
// match Node's required_module_facade_source_string so the semantics (live
// bindings, enumerable re-exports, overridable __esModule) stay identical.
constexpr const char* kRequireFacadeSpecifier = "original";
constexpr const char* kRequireFacadeSource =
    "export * from 'original'; export { default } from 'original'; "
    "export const __esModule = true;";

// Resolves the facade's one request. Passed only to a facade's
// InstantiateModule, so the general resolver never sees 'original' and user
// code can never reach this slot.
v8::MaybeLocal<v8::Module> ResolveRequireFacadeTarget(v8::Local<v8::Context> context,
                                                      v8::Local<v8::String> specifier,
                                                      v8::Local<v8::FixedArray> import_attributes,
                                                      v8::Local<v8::Module> referrer) {
  v8::Isolate* isolate = v8::Isolate::GetCurrent();
  auto* state = ModuleLoaderStateFor(isolate);
  v8::String::Utf8Value specUtf8(isolate, specifier);
  const std::string spec = *specUtf8 ? *specUtf8 : "";
  if (state == nullptr || state->pendingFacadeTarget.IsEmpty() || spec != kRequireFacadeSpecifier) {
    Log(@"FATAL: require(esm) facade resolve for '%s' with no pending target", spec.c_str());
    isolate->ThrowException(v8::Exception::Error(
        tns::ToV8String(isolate, "require(esm) facade could not be linked to its target module")));
    return v8::MaybeLocal<v8::Module>();
  }
  return v8::MaybeLocal<v8::Module>(state->pendingFacadeTarget.Get(isolate));
}

}  // namespace

v8::MaybeLocal<v8::Module> GetOrCreateRequireFacade(v8::Isolate* isolate,
                                                    v8::Local<v8::Context> context,
                                                    v8::Local<v8::Module> target,
                                                    const std::string& targetCanonicalPath) {
  if (target.IsEmpty()) {
    return v8::MaybeLocal<v8::Module>();
  }
  auto* state = ModuleLoaderStateFor(isolate);
  if (state == nullptr) {
    return v8::MaybeLocal<v8::Module>();
  }

  v8::Local<v8::Module> cached = loader::FindRequireFacade(isolate, target);
  if (!cached.IsEmpty()) {
    return v8::MaybeLocal<v8::Module>(cached);
  }

  v8::EscapableHandleScope hs(isolate);
  const std::string facadeUrl = "ns:require-facade:" + targetCanonicalPath;

  v8::Local<v8::String> urlV8;
  if (!v8::String::NewFromUtf8(isolate, facadeUrl.c_str(), v8::NewStringType::kNormal)
           .ToLocal(&urlV8)) {
    return v8::MaybeLocal<v8::Module>();
  }
  v8::ScriptOrigin origin(urlV8, 0, 0, false, -1, v8::Local<v8::Value>(), false, false, true);
  v8::ScriptCompiler::Source source(tns::ToV8String(isolate, kRequireFacadeSource), origin);

  v8::TryCatch tc(isolate);
  v8::Local<v8::Module> facade;
  if (!v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(&facade)) {
    throw NativeScriptException(isolate, tc,
                                "Cannot compile the require() facade for " + targetCanonicalPath);
  }

  bool linked = false;
  {
    // The slot must be clear again whichever way instantiation ends.
    struct PendingTargetScope {
      ModuleLoaderState* state;
      ~PendingTargetScope() { state->pendingFacadeTarget.Reset(); }
    } pendingScope{state};
    state->pendingFacadeTarget.Reset(isolate, target);
    linked = facade->InstantiateModule(context, &ResolveRequireFacadeTarget).FromMaybe(false);
  }
  if (!linked) {
    throw NativeScriptException(isolate, tc,
                                "Cannot link the require() facade for " + targetCanonicalPath);
  }

  // Three re-export statements over an already-evaluated module: trivially
  // synchronous, so the strict policy's settled-promise requirement holds.
  ModuleEvaluationOptions evalOptions;
  evalOptions.policy = ModuleEvaluationPolicy::kSyncStrict;
  EvaluateModuleGraph(isolate, context, facade, facadeUrl, evalOptions);

  // The facade is deliberately absent from the registry: nothing resolves to
  // it by name, and its source has no import.meta or dynamic import, so no
  // host callback ever needs to find it.
  loader::AddRequireFacade(isolate, target, facade);

  return hs.Escape(facade);
}

// Turn a value JS handed us into a real v8::Promise.
//
// A promise that reaches us from JS is usually NOT a v8::Promise: PromiseProxy
// replaces the global Promise with a Proxy whose construct trap returns
// `new Proxy(promise, ...)` so callbacks can be marshaled back to the creating
// runloop. Such a value satisfies `instanceof Promise` in JS but fails
// v8::Value::IsPromise(), so testing for a v8::Promise silently rejects
// perfectly good input. Adopt any thenable instead — Resolver::New builds on the
// intrinsic %Promise%, which the global override does not affect, and resolving
// it with a thenable adopts that thenable's state.
//
// Values produced by V8 itself (Module::Evaluate) are genuine promises and take
// the fast path.
static v8::MaybeLocal<v8::Promise> AdoptThenable(v8::Isolate* isolate,
                                                 v8::Local<v8::Context> context,
                                                 v8::Local<v8::Value> value) {
  if (value.IsEmpty()) {
    return v8::MaybeLocal<v8::Promise>();
  }
  if (value->IsPromise()) {
    return value.As<v8::Promise>();
  }
  if (!value->IsObject()) {
    return v8::MaybeLocal<v8::Promise>();
  }

  v8::Local<v8::Value> thenVal;
  if (!value.As<v8::Object>()->Get(context, tns::ToV8String(isolate, "then")).ToLocal(&thenVal) ||
      !thenVal->IsFunction()) {
    return v8::MaybeLocal<v8::Promise>();
  }

  v8::Local<v8::Promise::Resolver> adopter;
  if (!v8::Promise::Resolver::New(context).ToLocal(&adopter) ||
      adopter->Resolve(context, value).IsNothing()) {
    return v8::MaybeLocal<v8::Promise>();
  }
  return adopter->GetPromise();
}

// "message (line L:C)" for a caught exception, or empty. The line/column are
// the part no caller can reconstruct from a failure code.
static std::string DescribeCaughtError(v8::Isolate* isolate, v8::Local<v8::Context> context,
                                       const v8::TryCatch& tc) {
  if (!tc.HasCaught()) {
    return std::string();
  }
  v8::Local<v8::Message> message = tc.Message();
  if (message.IsEmpty()) {
    return std::string();
  }
  v8::String::Utf8Value text(isolate, message->Get());
  std::string described = *text ? *text : "";
  int line = message->GetLineNumber(context).FromMaybe(0);
  if (line > 0) {
    described +=
        " (line " + std::to_string(line) + ":" + std::to_string(message->GetStartColumn()) + ")";
  }
  return described;
}

// Compile-only variant for use inside ResolveModuleCallback. It compiles a v8::Module and
// registers it under urlStr but does NOT instantiate or evaluate. V8 is currently instantiating
// the importer and will handle instantiation of this dependency.
//
// On compile failure the exception is left PENDING, the same contract as
// ModuleInternal::CompileFileEsModule: it names the file, line and column,
// which nothing downstream can reconstruct. A caller that cannot let it
// propagate must consume it through its own TryCatch and route the text into
// its own failure channel — never drop it.
//
// `compile` produces the module for `origin`; it is not called when the key is
// already registered.
using ModuleCompileStep = std::function<v8::MaybeLocal<v8::Module>(const v8::ScriptOrigin& origin)>;

static v8::MaybeLocal<v8::Module> CompileAndRegisterModule(v8::Isolate* isolate,
                                                           v8::Local<v8::Context> context,
                                                           const std::string& urlStr,
                                                           const ModuleCompileStep& compile) {
  v8::EscapableHandleScope hs(isolate);
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return v8::MaybeLocal<v8::Module>();
  }
  const std::string registryKey = loader::RegistryKeyFor(isolate, urlStr);
  if (tns::LogCategoryEnabled(tns::LogCategory::Esm) &&
      ShouldTraceRegistryKey(urlStr, registryKey)) {
    TNS_DEBUG(Esm, "[resolver][register-resolve-only] raw=%s key=%s", urlStr.c_str(),
              registryKey.c_str());
  }

  // Checked before compiling: recompiling a key that is already registered
  // would mint a second module identity while importers hold the first.
  v8::Local<v8::Module> existing = loader::FindRegisteredModule(isolate, registryKey);
  if (!existing.IsEmpty()) {
    return hs.Escape(existing);
  }

  v8::Local<v8::String> urlV8;
  if (!v8::String::NewFromUtf8(isolate, urlStr.c_str(), v8::NewStringType::kNormal)
           .ToLocal(&urlV8)) {
    return v8::MaybeLocal<v8::Module>();
  }
  v8::ScriptOrigin origin(urlV8, 0, 0, false, -1, v8::Local<v8::Value>(), false, false, true);
  v8::Local<v8::Module> mod;
  {
    v8::TryCatch tcCompile(isolate);
    if (!compile(origin).ToLocal(&mod)) {
      TNS_DEBUG(Esm, "[http-esm][compile][fail] %s %s", urlStr.c_str(),
                DescribeCaughtError(isolate, context, tcCompile).c_str());
      tcCompile.ReThrow();
      return v8::MaybeLocal<v8::Module>();
    }
  }
  loader::SetRegisteredModule(isolate, registryKey, mod);
  return hs.Escape(mod);
}

static v8::MaybeLocal<v8::Module> CompileModuleForResolveRegisterOnly(
    v8::Isolate* isolate, v8::Local<v8::Context> context, const std::string& code,
    const std::string& urlStr) {
  return CompileAndRegisterModule(
      isolate, context, urlStr, [isolate, &code](const v8::ScriptOrigin& origin) {
        // Length-aware conversion: module source may contain embedded NUL
        // bytes, which the char* overload would truncate.
        v8::ScriptCompiler::Source src(tns::ToV8String(isolate, code), origin);
        return v8::ScriptCompiler::CompileModule(isolate, &src);
      });
}

// A module body the isolate keeps as an external one-byte string. Valid only
// for pure-ASCII bodies: a one-byte string is Latin-1, which matches the
// UTF-8 bytes the streamed compile parsed only below 0x80. The bytes live
// outside the V8 heap, so they are charged as external memory for as long as
// the string holds them.
class OwnedAsciiSource : public v8::String::ExternalOneByteStringResource {
 public:
  OwnedAsciiSource(std::string body, v8::Isolate* isolate, int gateId)
      : body_(std::move(body)), charge_(isolate, gateId) {}
  const char* data() const override { return body_.data(); }
  size_t length() const override { return body_.size(); }
  // Isolate thread, while the string is reachable: it can run a collection.
  void Charge() { charge_.Set(body_.size()); }

 private:
  std::string body_;
  ExternalMemoryCharge charge_;
};

// Finalizes a streamed compile whose ScriptStreamingTask::Run() has returned.
// `body` must be the exact bytes the stream was fed.
static v8::MaybeLocal<v8::Module> CompileStreamedModuleRegisterOnly(v8::Isolate* isolate,
                                                                    v8::Local<v8::Context> context,
                                                                    StreamedModuleCompile& streamed,
                                                                    std::string body, bool ascii,
                                                                    const std::string& urlStr) {
  return CompileAndRegisterModule(
      isolate, context, urlStr,
      [isolate, context, &streamed, &body, ascii](const v8::ScriptOrigin& origin) {
        v8::Local<v8::String> sourceText;
        if (ascii) {
          auto* resource =
              new OwnedAsciiSource(std::move(body), isolate, Caches::Get(isolate)->getGateId());
          if (!v8::String::NewExternalOneByte(isolate, resource).ToLocal(&sourceText)) {
            delete resource;
            return v8::MaybeLocal<v8::Module>();
          }
          resource->Charge();
        } else {
          sourceText = tns::ToV8String(isolate, body);
        }
        return v8::ScriptCompiler::CompileModule(context, streamed.source.get(), sourceText,
                                                 origin);
      });
}

// Neutralize any in-flight async graph loads for `isolate`: their fetch
// completions check the dead flag before touching V8, and their context
// Globals are Reset here, while the isolate is still alive. Background compiles
// are waited out for the same reason. The rest of the loader state is
// destroyed with the isolate's Caches, and the core's registry when the
// runtime closes its state bag.
void QuiesceModuleLoadsForIsolate(v8::Isolate* isolate) {
  loader::Quiesce(isolate);
  KillAsyncGraphLoadsForIsolate(isolate);
  DrainStreamedCompilesForIsolate(isolate);
}

static bool ShouldTraceRegistryKey(const std::string& rawKey, const std::string& registryKey) {
  if (rawKey != registryKey) {
    return true;
  }

  return StartsWith(registryKey, "node:") || StartsWith(registryKey, "blob:");
}

v8::MaybeLocal<v8::Module> LoadHttpModuleForUrl(v8::Isolate* isolate,
                                                v8::Local<v8::Context> context,
                                                const std::string& requestedUrl) {
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return v8::MaybeLocal<v8::Module>();
  }
  const std::string registryKey = CanonicalizeNormalizedHttpUrlKey(requestedUrl);

  TNS_DEBUG(Esm, "[http-esm][load][begin] request=%s key=%s", requestedUrl.c_str(),
            registryKey.c_str());

  v8::Local<v8::Module> existing = loader::FindRegisteredModule(isolate, registryKey);
  if (!existing.IsEmpty()) {
    if (existing->GetStatus() != v8::Module::kErrored) {
      TNS_DEBUG(Esm, "[http-esm][load][cache-hit] key=%s", registryKey.c_str());
      return v8::MaybeLocal<v8::Module>(existing);
    }

    TNS_DEBUG(Esm, "[http-esm][load][drop-errored] key=%s", registryKey.c_str());
    RemoveModuleFromRegistry(isolate, registryKey);
  }

  // Reaching this point means the graph walk did not discover this URL, so the
  // module is about to be fetched synchronously, blocking the JS thread for a
  // whole round trip. That is an invariant violation, not a mode — always
  // visible, in every build, so it cannot hide behind a disabled trace
  // category. The fallback itself stays: correctness first, diagnosis loud.
  Log(@"NativeScript: module graph walk missed %s — falling back to a blocking "
      @"synchronous fetch. This should not happen; please report it.",
      requestedUrl.c_str());

  ModuleFetchResult fetched;
  if (!HttpFetchModule(requestedUrl, fetched)) {
    TNS_DEBUG(Esm, "[http-esm][load][fetch-fail] request=%s key=%s status=%d", requestedUrl.c_str(),
              registryKey.c_str(), fetched.status);
    // The classifier's reason names the URL and the cause (status, MIME, or
    // transport); a generic message here would lose all of it.
    isolate->ThrowException(v8::Exception::Error(tns::ToV8String(isolate, fetched.failureReason)));
    return v8::MaybeLocal<v8::Module>();
  }

  if (fetched.kind == ModuleResponseKind::kJson) {
    return CompileJsonTextAsEsModule(isolate, context, fetched.body, registryKey, requestedUrl,
                                     std::string());
  }

  const std::string& body = fetched.body;
  v8::Local<v8::Module> loaded;
  {
    v8::TryCatch tcCompile(isolate);
    if (!CompileModuleForResolveRegisterOnly(isolate, context, body, registryKey)
             .ToLocal(&loaded)) {
      TNS_DEBUG(Esm, "[http-esm][load][compile-fail] request=%s key=%s bytes=%zu",
                requestedUrl.c_str(), registryKey.c_str(), body.size());
      if (tcCompile.HasCaught()) {
        // The compile error names the module, line and column; replacing it
        // with a generic "compile failed" would strictly lose information.
        tcCompile.ReThrow();
      } else {
        std::string msg = "HTTP import compile failed: " + requestedUrl;
        isolate->ThrowException(v8::Exception::Error(tns::ToV8String(isolate, msg.c_str())));
      }
      return v8::MaybeLocal<v8::Module>();
    }
  }

  TNS_DEBUG(Esm, "[http-esm][load][ok] request=%s key=%s type=%s bytes=%zu", requestedUrl.c_str(),
            registryKey.c_str(), fetched.contentType.c_str(), body.size());

  return loaded;
}

// ────────────────────────────────────────────────────────────────────────────
// Async HTTP module-graph pipeline
//
// See the contract comment in ModuleInternalCallbacks.h. Mechanically:
//
//   EnqueueUrl(root)
//     → FetchModuleBodyAsync (NSURLSession on a
//       background queue — see HttpLoader.mm)
//     → JavaScript bodies of kStreamingCompileThresholdBytes or more: parse +
//       bytecode generation on a StreamCompilePool thread (V8 streaming)
//     → hop to the isolate's JS thread (ExecuteOnRunLoop on the runtime loop)
//     → CompileModuleForResolveRegisterOnly, or the streamed compile's
//       finalization (registers under the canonical URL key — the exact
//       entry ResolveModuleCallback will look up)
//     → GetModuleRequests() → ResolveModuleSpecifier → EnqueueUrl(…)
//     → when pendingFetches drains, onComplete fires on the JS thread.
//
// Thread discipline: `visited`, `pendingFetches`, `failed`, `completed` are
// touched ONLY on the isolate's JS thread (every fetch completion hops there
// first). Off-thread work is the I/O and ScriptStreamingTask::Run(). The one
// crossing signal is `dead`, an atomic set by isolate teardown so in-flight
// completions become no-ops instead of touching a disposed isolate.
//
// Failure semantics are deliberately unchanged from the synchronous loader:
// only a ROOT fetch/compile failure fails the walk (mirroring today's
// reject on LoadHttpModuleForUrl miss). A dependency failure is logged and
// left for the resolver's synchronous fallback to surface during
// instantiation — so in Stage A the walk is purely an optimization layer.

namespace {
struct AsyncGraphLoad {
  v8::Isolate* isolate = nullptr;
  v8::Global<v8::Context> context;
  std::string rootKey;                             // canonical registry key of the root URL
  robin_hood::unordered_set<std::string> visited;  // canonical keys (JS thread only)
  int pendingFetches = 0;                          // JS thread only
  int pendingHttpFetches = 0;                      // JS thread only; part of pendingFetches
  // Start order among this isolate's walks (ModuleLoaderState::parkedWalks).
  uint64_t seq = 0;
  bool failed = false;                             // JS thread only (root failure)
  bool completed = false;                          // JS thread only
  std::string failureMessage;
  size_t fetchedCount = 0;
  size_t compiledCount = 0;
  uint64_t startUs = 0;
  // Bounds this load's fetch attempts and their retries — the same deadline
  // the pumped wait enforces, so a bounded fetch can never outlive the wait
  // pumping for it. nullopt = unbounded.
  ModuleFetchDeadline fetchDeadline;
  std::atomic<bool> dead{false};  // set by isolate teardown (any thread)
  std::function<void(bool ok, const std::string& errorMessage, v8::Local<v8::Context> context)>
      onComplete;

  ~AsyncGraphLoad() {
    // May run on any thread: fetch and compile threads hold references until
    // they unwind. By then `context` must be empty, which completion
    // (AsyncGraphMaybeComplete) and teardown (KillAsyncGraphLoadsForIsolate)
    // ensure on the isolate thread.
    g_asyncGraphLoadsInFlightCounter().fetch_sub(1, std::memory_order_acq_rel);
  }

  static std::atomic<int>& g_asyncGraphLoadsInFlightCounter() {
    static std::atomic<int> counter{0};
    return counter;
  }
};

// Adapter so fetch completions ride the isolate's foreground task queue
// (EventLoop::PostV8Task) like any other v8 platform task.
class FetchCompletionTask : public v8::Task {
 public:
  explicit FetchCompletionTask(std::function<void()> fn) : fn_(std::move(fn)) {}
  void Run() override { fn_(); }

 private:
  std::function<void()> fn_;
};

// Registration and quiesce both run on the isolate's thread (the slot
// contract); background fetch completions only ever touch the AsyncGraphLoad
// they retain, never this list, so no lock is needed.
void RegisterAsyncGraphLoad(v8::Isolate* isolate, const std::shared_ptr<AsyncGraphLoad>& load) {
  auto* state = ModuleLoaderStateFor(isolate);
  if (state == nullptr) {
    return;
  }
  auto& loads = state->asyncGraphLoads;
  // Prune expired entries opportunistically so the vector stays small.
  loads.erase(std::remove_if(loads.begin(), loads.end(),
                             [](const std::weak_ptr<AsyncGraphLoad>& w) { return w.expired(); }),
              loads.end());
  loads.push_back(load);
}

// Smaller JavaScript bodies compile on the isolate thread: for them the round
// trip through a background thread costs more than the compile it moves.
constexpr size_t kStreamingCompileThresholdBytes = 32 * 1024;

// A file module with a fresh code cache moves off the isolate thread only from
// this size: deserializing costs ~1-2.5 ms/MB (~6 ms/MB minified) on the
// isolate thread, so below it the hop costs the walk more latency than the
// isolate thread saves.
constexpr size_t kOffThreadCacheConsumeThresholdBytes = 256 * 1024;

// Threads that run ScriptStreamingTask::Run(). The background parser checks
// for stack overflow against V8's --stack-size (984 KB on arm64) below the
// stack pointer at which Run() starts, so a thread with less stack than that
// overflows for real before the parser can report a RangeError. GCD worker
// threads have 512 KB, hence dedicated threads with a larger stack.
class StreamCompilePool {
 public:
  static StreamCompilePool& Shared() {
    // Never destroyed: its threads wait on its members for the life of the
    // process.
    static StreamCompilePool* pool = new StreamCompilePool();
    return *pool;
  }

  // False when no thread could be started to run `job`, which is then
  // dropped without running.
  bool Post(std::function<void()> job) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (jobs_.size() >= idle_ && threads_ < maxThreads_ && StartThreadLocked()) {
        threads_++;
      }
      if (threads_ == 0) {
        return false;
      }
      jobs_.push_back(std::move(job));
    }
    cv_.notify_one();
    return true;
  }

 private:
  static constexpr size_t kStackBytes = 2 * 1024 * 1024;

  StreamCompilePool() {
    const unsigned cpus = std::thread::hardware_concurrency();
    maxThreads_ = std::clamp(cpus > 1 ? cpus - 1 : 1u, 1u, 4u);
  }

  bool StartThreadLocked() {
    pthread_attr_t attr;
    if (pthread_attr_init(&attr) != 0) {
      return false;
    }
    pthread_attr_setstacksize(&attr, kStackBytes);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    pthread_t thread;
    const bool started = pthread_create(&thread, &attr, &ThreadMain, this) == 0;
    pthread_attr_destroy(&attr);
    return started;
  }

  static void* ThreadMain(void* arg) {
    pthread_setname_np("org.nativescript.esm.stream-compile");
    auto* pool = static_cast<StreamCompilePool*>(arg);
    for (;;) {
      std::function<void()> job;
      {
        std::unique_lock<std::mutex> lock(pool->mutex_);
        pool->idle_++;
        pool->cv_.wait(lock, [pool] { return !pool->jobs_.empty(); });
        pool->idle_--;
        job = std::move(pool->jobs_.front());
        pool->jobs_.pop_front();
      }
      @autoreleasepool {
        job();
      }
    }
    return nullptr;
  }

  std::mutex mutex_;
  std::condition_variable cv_;
  std::deque<std::function<void()>> jobs_;
  size_t idle_ = 0;
  unsigned threads_ = 0;
  unsigned maxThreads_ = 1;
};

// Isolate thread, at fetch issue. Null when V8 declines to stream; otherwise
// the compile is parked in the loader state, its stream empty until the
// transport feeds it.
std::shared_ptr<StreamTicket> BeginStreamedCompile(v8::Isolate* isolate, ModuleLoaderState& state) {
  auto compile = std::make_unique<StreamedModuleCompile>();
  compile->feed = std::make_shared<StreamFeed>();
  compile->source = std::make_unique<v8::ScriptCompiler::StreamedSource>(
      std::make_unique<FeedSourceStream>(compile->feed), v8::ScriptCompiler::StreamedSource::UTF8);
  // Streaming follows --lazy-streaming, not --lazy, so the --no-lazy that
  // Runtime sets outside debug has to be passed explicitly.
  const auto options = RuntimeConfig.IsDebug ? v8::ScriptCompiler::kNoCompileOptions
                                             : v8::ScriptCompiler::kEagerCompile;
  compile->task.reset(v8::ScriptCompiler::StartStreaming(isolate, compile->source.get(),
                                                         v8::ScriptType::kModule, options));
  if (compile->task == nullptr) {
    return nullptr;
  }
  auto ticket = std::make_shared<StreamTicket>();
  ticket->id = state.nextStreamedCompileId++;
  ticket->gate = state.streamGate;
  ticket->feed = compile->feed;
  ticket->task = compile->task.get();
  state.streamedCompiles.emplace(ticket->id, std::move(compile));
  return ticket;
}

// The issuing isolate's compile for `ticket`, now owned by the caller.
// Isolate thread only.
std::unique_ptr<StreamedModuleCompile> TakeStreamedCompile(v8::Isolate* isolate,
                                                           const StreamTicket* ticket) {
  auto* state = ticket != nullptr ? ModuleLoaderStateFor(isolate) : nullptr;
  if (state == nullptr) {
    return nullptr;
  }
  auto it = state->streamedCompiles.find(ticket->id);
  if (it == state->streamedCompiles.end()) {
    return nullptr;
  }
  std::unique_ptr<StreamedModuleCompile> compile = std::move(it->second);
  state->streamedCompiles.erase(it);
  return compile;
}

bool IsAscii(const std::string& bytes) {
  const unsigned char* p = reinterpret_cast<const unsigned char*>(bytes.data());
  const size_t n = bytes.size();
  size_t i = 0;
  for (; i + sizeof(uint64_t) <= n; i += sizeof(uint64_t)) {
    uint64_t word;
    memcpy(&word, p + i, sizeof(word));
    if (word & 0x8080808080808080ull) {
      return false;
    }
  }
  for (; i < n; i++) {
    if (p[i] & 0x80) {
      return false;
    }
  }
  return true;
}

// Transport thread. Feeds `result` to the ticket's stream and runs the compile
// on the StreamCompilePool, which calls `postCompletion` once Run() has
// returned. Returns false, without running anything, when the body is not to
// be streamed; the caller then posts the completion itself.
bool DispatchStreamedCompile(const std::shared_ptr<AsyncGraphLoad>& load,
                             const std::shared_ptr<StreamTicket>& ticket,
                             const std::shared_ptr<ModuleFetchResult>& result,
                             std::function<void()> postCompletion) {
  if (!result->ok || result->kind != ModuleResponseKind::kJavaScript ||
      result->body.size() < kStreamingCompileThresholdBytes) {
    return false;
  }
  // The stream skips a leading UTF-8 BOM that the full source string would
  // keep, which would shift every position the finalized script reports.
  if (StartsWith(result->body, "\xEF\xBB\xBF")) {
    return false;
  }
  if (!ticket->gate->TryEnter()) {
    return false;
  }
  if (load->dead.load(std::memory_order_acquire)) {
    ticket->gate->Leave();
    return false;
  }
  // Init-captures: a plain copy of a const& parameter is a const member, which
  // std::move below would copy instead of releasing.
  const bool posted = StreamCompilePool::Shared().Post(
      [load = load, ticket = ticket, result = result, postCompletion]() mutable {
        const std::shared_ptr<StreamCompileGate> gate = ticket->gate;
        {
          // Teardown waits on the gate and nothing else, so everything the job
          // holds is released before Leave().
          const std::shared_ptr<AsyncGraphLoad> jobLoad = std::move(load);
          const std::shared_ptr<StreamTicket> jobTicket = std::move(ticket);
          const std::shared_ptr<ModuleFetchResult> jobResult = std::move(result);
          const std::function<void()> jobPostCompletion = std::move(postCompletion);
          if (!jobLoad->dead.load(std::memory_order_acquire)) {
            const std::string& body = jobResult->body;
            std::unique_ptr<uint8_t[]> chunk(new uint8_t[body.size()]);
            memcpy(chunk.get(), body.data(), body.size());
            jobTicket->ascii = IsAscii(body);
            jobTicket->feed->Feed(std::move(chunk), body.size());
            jobTicket->task->Run();
            jobTicket->ran = true;
            // Posted before Leave(): teardown stops the event loop only after the
            // gate drains, so this post cannot be dropped off the isolate thread.
            jobPostCompletion();
          }
        }
        gate->Leave();
      });
  if (!posted) {
    ticket->gate->Leave();
    return false;
  }
  return true;
}
}  // namespace

bool HasPendingAsyncModuleGraphWork() {
  return AsyncGraphLoad::g_asyncGraphLoadsInFlightCounter().load(std::memory_order_acquire) > 0;
}

// Isolate-teardown hook: mark every in-flight load owned by `isolate` dead
// (pending fetch completions become no-ops) and Reset their context Globals
// NOW, while the isolate is still alive — nothing may destroy a v8::Global
// after isolate disposal, and a pending NSURLSession completion can hold a
// load's shared_ptr past teardown, so the slot destructor alone cannot cover
// these. Called from QuiesceModuleLoadsForIsolate.
static void KillAsyncGraphLoadsForIsolate(v8::Isolate* isolate) {
  // Teardown has begun, so ModuleLoaderStateFor would be null.
  auto* state = Caches::ExistingStateFor<ModuleLoaderState>(isolate);
  if (state == nullptr) {
    return;
  }
  for (auto& weak : state->asyncGraphLoads) {
    if (auto load = weak.lock()) {
      load->dead.store(true, std::memory_order_release);
      load->context.Reset();
    }
  }
  state->asyncGraphLoads.clear();
  for (auto& entry : state->fileJobs) {
    entry.second->waiters.clear();
  }
  state->fileJobs.clear();
  state->parkedWalks.clear();
}

// Isolate-teardown hook, after KillAsyncGraphLoadsForIsolate and before the
// event loop stops: closes the streaming gate, waits out every Run() in flight
// and destroys the compiles that will never be finalized, all while the
// isolate is alive and locked. A Run() parked on a GC request is released by
// running the loop's nestable v8 tasks, where V8 posted the request.
static void DrainStreamedCompilesForIsolate(v8::Isolate* isolate) {
  auto* state = Caches::ExistingStateFor<ModuleLoaderState>(isolate);
  if (state == nullptr) {
    return;
  }
  Runtime* runtime = Runtime::GetRuntime(isolate);
  std::shared_ptr<EventLoop> loop = runtime != nullptr ? runtime->GetEventLoop() : nullptr;
  state->streamGate->CloseAndDrain([&loop]() {
    if (loop != nullptr) {
      loop->RunNestableV8Tasks();
    }
  });
  state->streamedCompiles.clear();
  state->fileCompiles.clear();
}

// The static resolver, import() and the graph walk all resolve through
// loader::ResolveModuleSpecifier, so a module gets one registry key whichever
// of them reaches it first.
using loader::ImportMapLookup;
using loader::ModuleResolution;
using loader::UnresolvedModuleMessage;

// A specifier's exact UTF-8, or nullopt when it contains U+0000: the path and
// URL APIs behind resolution read C strings and would load whatever precedes it.
static std::optional<std::string> ModuleSpecifierUtf8(v8::Isolate* isolate,
                                                      v8::Local<v8::String> specifier) {
  std::string spec = tns::ToString(isolate, specifier);
  if (spec.find('\0') != std::string::npos) {
    return std::nullopt;
  }
  return spec;
}

static std::string NulSpecifierMessage(v8::Isolate* isolate, v8::Local<v8::String> specifier) {
  std::string shown;
  for (char c : tns::ToString(isolate, specifier)) {
    if (c == '\0') {
      shown += "\\u0000";
    } else {
      shown += c;
    }
  }
  return "Cannot resolve module specifier \"" + shown +
         "\": a module specifier must not contain U+0000";
}

static bool IsRegularFile(const std::string& p) {
  const std::string normalized = nativescript::common::loader::NormalizePath(p);
  struct stat st;
  if (stat(normalized.c_str(), &st) != 0) {
    return false;
  }
  return (st.st_mode & S_IFMT) == S_IFREG;
}

static void AsyncGraphEnqueue(const std::shared_ptr<AsyncGraphLoad>& load,
                              const ModuleResolution& resolution);

// Walk `mod`'s static module requests and enqueue every edge the walk can
// resolve. JS thread only; `moduleKey` is the registry key the module was
// registered under, which is also the referrer for relative resolution.
static void AsyncGraphWalkModuleRequests(const std::shared_ptr<AsyncGraphLoad>& load,
                                         v8::Local<v8::Context> context, v8::Local<v8::Module> mod,
                                         const std::string& moduleKey) {
  v8::Isolate* isolate = load->isolate;
  v8::Local<v8::FixedArray> requests = mod->GetModuleRequests();
  const int length = requests->Length();
  for (int i = 0; i < length; i++) {
    v8::Local<v8::ModuleRequest> request = requests->Get(i).As<v8::ModuleRequest>();
    if (request.IsEmpty()) {
      continue;
    }
    // A specifier holding U+0000 is left for the resolver to refuse at link.
    const std::optional<std::string> spec = ModuleSpecifierUtf8(isolate, request->GetSpecifier());
    if (!spec.has_value()) {
      continue;
    }
    // Builtins are served by the resolver from the builtin registry, and an
    // unresolved specifier (typically a bare name with no import-map entry,
    // or one an HTTP importer may not use) stays on the resolver's lazy path —
    // where it either resolves later or fails with the resolver's own
    // message. An unmapped bare specifier's subtree is therefore not
    // discovered here; any HTTP edge inside it is pathological and lands on
    // the synchronous anomaly guard.
    const ModuleResolution resolution = loader::ResolveModuleSpecifier(isolate, *spec, moduleKey);
    if (resolution.kind == ModuleResolution::Kind::kBuiltin ||
        resolution.kind == ModuleResolution::Kind::kBlob ||
        resolution.kind == ModuleResolution::Kind::kUnresolved) {
      continue;
    }
    AsyncGraphEnqueue(load, resolution);
  }
}

// Fire onComplete exactly once, when the frontier has drained. JS thread only.
static void AsyncGraphMaybeComplete(const std::shared_ptr<AsyncGraphLoad>& load,
                                    v8::Local<v8::Context> context) {
  if (load->completed || load->pendingFetches > 0) {
    return;
  }
  load->completed = true;
  if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
    const uint64_t endUs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 * 1000.0);
    const uint64_t ms = endUs > load->startUs ? (endUs - load->startUs) / 1000ull : 0ull;
    TNS_DEBUG(Esm, "[async-graph][done] root=%s urls=%lu fetched=%lu compiled=%lu ms=%llu ok=%d",
              load->rootKey.c_str(), (unsigned long)load->visited.size(),
              (unsigned long)load->fetchedCount, (unsigned long)load->compiledCount,
              (unsigned long long)ms, load->failed ? 0 : 1);
  }
  auto onComplete = std::move(load->onComplete);
  load->onComplete = nullptr;
  // Fetch and compile threads may still hold the load and drop the last
  // reference, so a completed load must own no V8 handle. Reset before the
  // callback, so no way out of it skips this; the callback gets `context`
  // from the caller's handle scope.
  load->context.Reset();
  if (onComplete) {
    // The completion may run outside any V8 host callback (CFRunLoop
    // callout), where a pending exception thrown by the legacy loader's
    // debug path (isolate->ThrowException in LoadHttpModuleForUrl) has no
    // V8 frame to land in. Every failure path below already surfaces the
    // error through promise rejection, so swallow anything left pending.
    v8::TryCatch tc(load->isolate);
    onComplete(!load->failed, load->failureMessage, context);
  }
}

static bool ShouldParkWalk(const ModuleLoaderState& state, const AsyncGraphLoad& load) {
  return state.syncLoadDepth > 0 && load.seq < state.parkWalksBefore;
}

// A fetched body arrived on the isolate's JS thread: compile + register it,
// then walk its requests. Runs outside any V8 scope (CFRunLoop callout), so
// it enters the isolate the same way other cross-thread callbacks do.
static void AsyncGraphOnFetchCompleted(const std::shared_ptr<AsyncGraphLoad>& load,
                                       const std::string& url,
                                       const std::shared_ptr<ModuleFetchResult>& fetched,
                                       const std::shared_ptr<StreamTicket>& ticket) {
  // Dead loads leave their streamed compile to DrainStreamedCompilesForIsolate.
  if (load->dead.load(std::memory_order_acquire)) {
    return;
  }
  v8::Isolate* isolate = load->isolate;
  if (Runtime::GetRuntime(isolate) == nullptr) {
    // Isolate torn down between scheduling and execution.
    return;
  }

  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  if (auto* state = ModuleLoaderStateFor(isolate);
      state != nullptr && ShouldParkWalk(*state, *load)) {
    state->parkedWalks.emplace_back(
        [load, url, fetched, ticket]() { AsyncGraphOnFetchCompleted(load, url, fetched, ticket); });
    return;
  }
  std::unique_ptr<StreamedModuleCompile> streamed = TakeStreamedCompile(isolate, ticket.get());
  const bool streamedRan = streamed != nullptr && ticket->ran;
  v8::Local<v8::Context> context = load->context.Get(isolate);
  if (context.IsEmpty()) {
    return;
  }
  v8::Context::Scope context_scope(context);

  load->pendingFetches--;
  load->pendingHttpFetches--;

  const std::string key = CanonicalizeNormalizedHttpUrlKey(url);
  const bool isRoot = (key == load->rootKey);

  if (!load->failed) {
    if (!fetched->ok) {
      if (isRoot) {
        load->failed = true;
        load->failureMessage = fetched->failureReason;
      } else {
        TNS_DEBUG(Esm, "[graph][dep-fetch-fail] %s (left to sync resolver)",
                  fetched->failureReason.c_str());
      }
    } else if (fetched->kind == ModuleResponseKind::kJson) {
      // JSON compiles, instantiates and evaluates in one step and carries no
      // module requests, so there is nothing further to walk from here.
      load->fetchedCount++;
      v8::TryCatch tcJson(isolate);
      if (CompileJsonTextAsEsModule(isolate, context, fetched->body, key, url, std::string())
              .IsEmpty()) {
        std::string reason = DescribeCaughtError(isolate, context, tcJson);
        if (isRoot) {
          load->failed = true;
          load->failureMessage = "JSON module failed to compile: " + url;
          if (!reason.empty()) {
            load->failureMessage += " — " + reason;
          }
        } else {
          TNS_DEBUG(Esm, "[graph][dep-json-fail] %s %s (left to sync resolver)", url.c_str(),
                    reason.c_str());
        }
      } else {
        load->compiledCount++;
      }
    } else {
      load->fetchedCount++;
      v8::Local<v8::Module> mod;
      bool compiled = false;
      std::string compileError;
      {
        // This callback runs on to completion and a microtask checkpoint, so a
        // compile exception must be consumed here rather than left pending;
        // its text goes into the load's own failure channel instead.
        v8::TryCatch tcCompile(isolate);
        if (streamedRan) {
          compiled = CompileStreamedModuleRegisterOnly(isolate, context, *streamed,
                                                       std::move(fetched->body), ticket->ascii, key)
                         .ToLocal(&mod);
          streamed.reset();
        } else {
          compiled = CompileModuleForResolveRegisterOnly(isolate, context, fetched->body, key)
                         .ToLocal(&mod);
        }
        if (!compiled) {
          compileError = DescribeCaughtError(isolate, context, tcCompile);
        }
      }
      if (!compiled) {
        if (isRoot) {
          load->failed = true;
          load->failureMessage = "HTTP import compile failed: " + url;
          if (!compileError.empty()) {
            load->failureMessage += " — " + compileError;
          }
        } else {
          TNS_DEBUG(Esm, "[async-graph][dep-compile-fail] %s %s (left to sync resolver)",
                    url.c_str(), compileError.c_str());
        }
      } else {
        load->compiledCount++;
        AsyncGraphWalkModuleRequests(load, context, mod, key);
      }
    }
  }

  AsyncGraphMaybeComplete(load, context);
  // Promise jobs produced by onComplete (waiter resolution, TLA chains) run
  // now — mirrors how the sync loader's boot pump drains microtasks.
  isolate->PerformMicrotaskCheckpoint();
}

// A local edge below the off-thread thresholds (DispatchFileModuleJob): read +
// compile + register it inline, then keep walking. A compile failure is
// deliberately swallowed here: the walk is a discovery optimization, and the
// resolver (or LoadESModule, for the root) owns the error message for a module
// that will not compile. Leaving it unregistered is exactly what makes those
// paths run and report.
static void AsyncGraphCompileLocalModule(const std::shared_ptr<AsyncGraphLoad>& load,
                                         v8::Local<v8::Context> context,
                                         const ModuleResolution& resolution) {
  v8::Isolate* isolate = load->isolate;
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return;
  }
  const std::string& path = resolution.path;
  const std::string& key = resolution.key;

  v8::Local<v8::Module> mod;
  {
    v8::TryCatch tcCompile(isolate);
    bool compiled = false;
    try {
      compiled =
          tns::ModuleInternal::CompileFileEsModule(isolate, path, resolution.query).ToLocal(&mod);
    } catch (NativeScriptException& ex) {
      TNS_DEBUG(Esm, "[graph][local-compile-fail] %s %s (left to the resolver)", path.c_str(),
                ex.getMessage().c_str());
      return;
    } catch (nativescript::common::JsError& ex) {
      TNS_DEBUG(Esm, "[graph][local-compile-fail] %s %s (left to the resolver)", path.c_str(),
                ex.what());
      return;
    } catch (nativescript::common::Terminated&) {
      return;
    }
    if (!compiled) {
      TNS_DEBUG(Esm, "[graph][local-compile-fail] %s %s (left to the resolver)", path.c_str(),
                DescribeCaughtError(isolate, context, tcCompile).c_str());
      return;
    }
  }

  loader::SetRegisteredModule(isolate, key, mod, path);
  load->compiledCount++;
  AsyncGraphWalkModuleRequests(load, context, mod, key);
}

// Pool thread, inside the gate. Reads the source, then consumes the code cache
// or runs the streamed compile. Leaves `ran` false when neither happened, and
// the isolate thread then compiles `body` itself.
static void RunFileModuleJob(FileModuleJob& job) {
  job.readOk = nativescript::common::platform::ReadFile(job.canonicalPath, job.body);
  if (!job.readOk) {
    return;
  }
  job.ascii = IsAscii(job.body);
  FileModuleCompile& compile = *job.compile;
  if (job.mode == FileModuleJob::Mode::kConsume) {
    // V8 checks a cache against the source's length alone, so the bytes just
    // read must still be the ones dispatch chose the cache for.
    if (!nativescript::common::loader::SourceUnchanged(job.canonicalPath, job.cache->source)) {
      job.cache.reset();
      return;
    }
    std::optional<nativescript::common::loader::CodeCacheBytes> bytes =
        nativescript::common::loader::LoadCodeCache(*job.cache);
    if (!bytes) {
      return;
    }
    compile.consumeTask.reset(v8::ScriptCompiler::StartConsumingCodeCacheOnBackground(
        job.isolate, nativescript::common::loader::ToCachedData(std::move(*bytes))));
    if (compile.consumeTask != nullptr) {
      compile.consumeTask->Run();
      job.ran = true;
    }
    return;
  }
  // The stream skips a leading UTF-8 BOM that the full source string keeps,
  // which would shift every position the finalized module reports.
  if (compile.streamTask == nullptr || StartsWith(job.body, "\xEF\xBB\xBF")) {
    return;
  }
  std::unique_ptr<uint8_t[]> chunk(new uint8_t[job.body.size()]);
  memcpy(chunk.get(), job.body.data(), job.body.size());
  compile.feed->Feed(std::move(chunk), job.body.size());
  compile.streamTask->Run();
  job.ran = true;
}

static void OnFileModuleJobCompleted(const std::shared_ptr<FileModuleJob>& job);

// Isolate thread. Starts loading the file module `resolution` names on the
// StreamCompilePool and records the job under its key, or returns null when
// the file is to be compiled inline: too small to be worth the hop, not an
// .mjs file (other extensions go through the CommonJS reader), or no thread
// available.
static std::shared_ptr<FileModuleJob> DispatchFileModuleJob(v8::Isolate* isolate,
                                                            ModuleLoaderState& state,
                                                            const ModuleResolution& resolution) {
  const nativescript::common::LoaderConfig& config = loader::LoaderConfigFor(isolate);
  const std::string canonicalPath = CanonicalFilePath(resolution.path, config);
  if (canonicalPath.size() < 4 || canonicalPath.compare(canonicalPath.size() - 4, 4, ".mjs") != 0) {
    return nullptr;
  }
  const std::optional<nativescript::common::FileInfo> info =
      nativescript::common::platform::Stat(canonicalPath);
  if (!info || !info->isFile || info->size < kStreamingCompileThresholdBytes) {
    return nullptr;
  }
  std::optional<nativescript::common::loader::CodeCacheEntry> cache =
      nativescript::common::loader::CodeCacheEntryFor(
          canonicalPath, nativescript::common::loader::CodeCacheKind::kEsModule, *info, config);
  const bool freshCache = cache && nativescript::common::loader::HasFreshCodeCache(*cache);
  if (freshCache && info->size < kOffThreadCacheConsumeThresholdBytes) {
    return nullptr;
  }
  // Without a loop the completion could not be delivered, and the walk would
  // wait for it forever.
  auto* platform = NativeScriptPlatform::Instance();
  if (platform == nullptr || platform->LookupEventLoop(isolate) == nullptr) {
    return nullptr;
  }

  auto job = std::make_shared<FileModuleJob>();
  job->isolate = isolate;
  job->gate = state.streamGate;
  job->signal = state.fileJobSignal;
  job->path = resolution.path;
  job->canonicalPath = canonicalPath;
  job->key = resolution.key;
  job->query = resolution.query;
  job->cache = std::move(cache);

  auto compile = std::make_unique<FileModuleCompile>();
  if (freshCache) {
    job->mode = FileModuleJob::Mode::kConsume;
  } else {
    compile->feed = std::make_shared<StreamFeed>();
    compile->source = std::make_unique<v8::ScriptCompiler::StreamedSource>(
        std::make_unique<FeedSourceStream>(compile->feed),
        v8::ScriptCompiler::StreamedSource::UTF8);
    const auto options = RuntimeConfig.IsDebug ? v8::ScriptCompiler::kNoCompileOptions
                                               : v8::ScriptCompiler::kEagerCompile;
    // Null when V8 declines to stream; the read still moves off-thread.
    compile->streamTask.reset(v8::ScriptCompiler::StartStreaming(isolate, compile->source.get(),
                                                                 v8::ScriptType::kModule, options));
  }
  job->compile = compile.get();

  if (!job->gate->TryEnter()) {
    return nullptr;
  }
  job->id = state.nextFileJobId++;
  state.fileCompiles.emplace(job->id, std::move(compile));
  const bool posted = StreamCompilePool::Shared().Post([job]() mutable {
    const std::shared_ptr<StreamCompileGate> gate = job->gate;
    {
      // Teardown waits on the gate and nothing else, so everything the job
      // holds is released before Leave().
      const std::shared_ptr<FileModuleJob> jobRef = std::move(job);
      if (!gate->IsClosed()) {
        RunFileModuleJob(*jobRef);
        jobRef->ready.store(true, std::memory_order_release);
        // Posted before Leave(): teardown stops the event loop only after the
        // gate drains, so the isolate and its loop are still the job's own.
        auto* platform = NativeScriptPlatform::Instance();
        std::shared_ptr<EventLoop> loop =
            platform != nullptr ? platform->LookupEventLoop(jobRef->isolate) : nullptr;
        if (loop != nullptr) {
          loop->PostV8Task(std::make_unique<FetchCompletionTask>(
                               [jobRef]() { OnFileModuleJobCompleted(jobRef); }),
                           /*nestable=*/true, /*delaySeconds=*/0);
        }
        jobRef->signal->Notify();
      }
    }
    gate->Leave();
  });
  if (!posted) {
    state.fileCompiles.erase(job->id);
    job->gate->Leave();
    return nullptr;
  }
  state.fileJobs[job->key] = job;
  return job;
}

// Isolate thread, with the isolate entered and a HandleScope open; `job` has
// finished on the pool (`ready`). Compiles and registers its module, unless
// the key was invalidated meanwhile or something else registered it first.
// A compile failure is swallowed like the inline walk's: the resolver (or
// LoadESModule, for a root) compiles again and owns the error. Idempotent.
static void FinalizeFileModuleJob(v8::Isolate* isolate, v8::Local<v8::Context> context,
                                  ModuleLoaderState& state, FileModuleJob& job) {
  if (job.finalized) {
    return;
  }
  job.finalized = true;
  std::unique_ptr<FileModuleCompile> compile;
  auto compileIt = state.fileCompiles.find(job.id);
  if (compileIt != state.fileCompiles.end()) {
    compile = std::move(compileIt->second);
    state.fileCompiles.erase(compileIt);
  }
  auto jobIt = state.fileJobs.find(job.key);
  if (jobIt != state.fileJobs.end() && jobIt->second.get() == &job) {
    state.fileJobs.erase(jobIt);
  }
  if (job.superseded || compile == nullptr || !job.readOk) {
    return;
  }
  v8::Local<v8::Module> existing = loader::FindRegisteredModule(isolate, job.key);
  if (!existing.IsEmpty() && existing->GetStatus() != v8::Module::kErrored) {
    return;
  }

  v8::TryCatch tc(isolate);
  const std::string url =
      ReportedModuleUrl(job.canonicalPath + job.query, loader::LoaderConfigFor(isolate));
  v8::Local<v8::String> urlString;
  if (!v8::String::NewFromUtf8(isolate, url.c_str(), v8::NewStringType::kNormal)
           .ToLocal(&urlString)) {
    return;
  }
  v8::ScriptOrigin origin(urlString, 0, 0, false, -1, v8::Local<v8::Value>(), false, false, true);
  v8::Local<v8::String> sourceText;
  if (job.ascii) {
    auto* resource =
        new OwnedAsciiSource(std::move(job.body), isolate, Caches::Get(isolate)->getGateId());
    if (!v8::String::NewExternalOneByte(isolate, resource).ToLocal(&sourceText)) {
      delete resource;
      return;
    }
    resource->Charge();
  } else {
    sourceText = tns::ToV8String(isolate, job.body);
    job.body = std::string();
  }

  v8::Local<v8::Module> mod;
  bool compiled = false;
  bool cacheConsumed = false;
  if (job.ran && job.mode == FileModuleJob::Mode::kStream) {
    compiled = v8::ScriptCompiler::CompileModule(context, compile->source.get(), sourceText, origin)
                   .ToLocal(&mod);
  } else if (job.ran && job.mode == FileModuleJob::Mode::kConsume) {
    // V8 records the verdict in the Source's CachedData, so one is required
    // even though the task carries the bytes. A rejected cache falls back to a
    // full compile inside this call.
    v8::ScriptCompiler::Source source(sourceText, origin, new v8::ScriptCompiler::CachedData(),
                                      compile->consumeTask.release());
    compiled =
        v8::ScriptCompiler::CompileModule(isolate, &source, v8::ScriptCompiler::kConsumeCodeCache)
            .ToLocal(&mod);
    cacheConsumed = compiled && !source.GetCachedData()->rejected;
  } else {
    v8::ScriptCompiler::Source source(sourceText, origin);
    compiled = v8::ScriptCompiler::CompileModule(isolate, &source).ToLocal(&mod);
  }
  if (!compiled) {
    TNS_DEBUG(Esm, "[graph][file-job-compile-fail] %s %s (left to the resolver)",
              job.canonicalPath.c_str(), DescribeCaughtError(isolate, context, tc).c_str());
    return;
  }
  loader::SetRegisteredModule(isolate, job.key, mod, job.path);
  if (!cacheConsumed && job.cache && !Caches::IsTearingDown(isolate)) {
    nativescript::common::loader::QueueCodeCache(isolate, mod->GetUnboundModuleScript(),
                                                 std::move(*job.cache));
  }
}

// Isolate thread, isolate entered: the file module `key` that `load` waited
// on has been finalized. Continues the walk through it.
static void ContinueWalkAfterFileJob(v8::Isolate* isolate,
                                     const std::shared_ptr<AsyncGraphLoad>& load,
                                     const std::string& key) {
  if (load->dead.load(std::memory_order_acquire) || load->completed) {
    return;
  }
  auto* state = ModuleLoaderStateFor(isolate);
  if (state == nullptr) {
    return;
  }
  v8::HandleScope handle_scope(isolate);
  v8::Local<v8::Context> context = load->context.Get(isolate);
  if (context.IsEmpty()) {
    return;
  }
  v8::Context::Scope context_scope(context);
  load->pendingFetches--;
  if (!load->failed) {
    v8::Local<v8::Module> mod = loader::FindRegisteredModule(isolate, key);
    // Anything past kUninstantiated was linked by someone else, with its
    // closure already resolved.
    if (!mod.IsEmpty() && mod->GetStatus() == v8::Module::kUninstantiated) {
      load->compiledCount++;
      AsyncGraphWalkModuleRequests(load, context, mod, key);
    }
  }
  AsyncGraphMaybeComplete(load, context);
}

// Isolate thread, from the event loop or a synchronous wait's pump: the job's
// pool work is done. Finalizes it, then continues every walk waiting on it.
static void OnFileModuleJobCompleted(const std::shared_ptr<FileModuleJob>& job) {
  v8::Isolate* isolate = job->isolate;
  if (Runtime::GetRuntime(isolate) == nullptr) {
    return;
  }
  v8::Locker locker(isolate);
  v8::Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  auto* state = ModuleLoaderStateFor(isolate);
  // The gate tells this isolate's loader from a later one at the same address.
  if (state == nullptr || state->streamGate != job->gate) {
    return;
  }
  v8::Local<v8::Context> context = Caches::Get(isolate)->GetContext();
  if (context.IsEmpty()) {
    return;
  }
  v8::Context::Scope context_scope(context);
  FinalizeFileModuleJob(isolate, context, *state, *job);

  std::vector<std::shared_ptr<AsyncGraphLoad>> waiters = std::move(job->waiters);
  job->waiters.clear();
  for (const std::shared_ptr<AsyncGraphLoad>& load : waiters) {
    if (ShouldParkWalk(*state, *load)) {
      state->parkedWalks.emplace_back(
          [isolate, load, key = job->key]() { ContinueWalkAfterFileJob(isolate, load, key); });
      continue;
    }
    ContinueWalkAfterFileJob(isolate, load, job->key);
  }
}

// Isolate thread, as the outermost SyncModuleLoadScope exits: hands the walks
// parked during it back to the event loop, as nestable tasks like the
// completions they were parked from.
static void ReleaseParkedWalks(v8::Isolate* isolate, ModuleLoaderState& state) {
  if (state.parkedWalks.empty()) {
    return;
  }
  auto* platform = NativeScriptPlatform::Instance();
  std::shared_ptr<EventLoop> loop =
      platform != nullptr ? platform->LookupEventLoop(isolate) : nullptr;
  std::vector<std::function<void()>> parked = std::move(state.parkedWalks);
  state.parkedWalks.clear();
  if (loop == nullptr) {
    return;
  }
  for (std::function<void()>& walk : parked) {
    loop->PostV8Task(std::make_unique<FetchCompletionTask>([isolate, walk = std::move(walk)]() {
                       auto* current = ModuleLoaderStateFor(isolate);
                       if (current == nullptr) {
                         return;
                       }
                       // A scope opened since started after every parked walk.
                       if (current->syncLoadDepth > 0) {
                         current->parkedWalks.push_back(walk);
                         return;
                       }
                       walk();
                     }),
                     /*nestable=*/true, /*delaySeconds=*/0);
  }
}

// Enqueue one resolved edge into the walk frontier. JS thread only.
static void AsyncGraphEnqueue(const std::shared_ptr<AsyncGraphLoad>& load,
                              const ModuleResolution& resolution) {
  const bool isHttp = resolution.kind == ModuleResolution::Kind::kHttp;
  const std::string& target = isHttp ? resolution.url : resolution.path;
  // The key the resolver looks the module up by, so the walk registers every
  // module under it; a resolved URL is already spelled, so only its
  // vocabulary is applied.
  const std::string key = isHttp ? CanonicalizeNormalizedHttpUrlKey(target) : resolution.key;
  if (!load->visited.insert(key).second) {
    return;
  }

  v8::Isolate* isolate = load->isolate;
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return;
  }
  v8::Local<v8::Module> existing = loader::FindRegisteredModule(isolate, key);
  if (!existing.IsEmpty()) {
    if (existing->GetStatus() != v8::Module::kErrored) {
      if (existing->GetStatus() == v8::Module::kUninstantiated) {
        // Compiled but never linked (an earlier partial walk): its own
        // requests may not be registered yet — keep walking through it
        // without re-fetching.
        v8::Local<v8::Context> context = load->context.Get(isolate);
        if (!context.IsEmpty()) {
          AsyncGraphWalkModuleRequests(load, context, existing, key);
        }
      }
      return;  // instantiated/evaluated → its closure is already resolved
    }
    // Errored entry: drop and reload, mirroring LoadHttpModuleForUrl.
    RemoveModuleFromRegistry(isolate, key);
  }

  if (!isHttp) {
    // JSON carries no module requests, and it compiles through a different
    // path; there is nothing for the walk to discover in it.
    if (target.size() >= 5 && target.compare(target.size() - 5, 5, ".json") == 0) {
      return;
    }
    auto jobIt = moduleState->fileJobs.find(key);
    std::shared_ptr<FileModuleJob> job =
        jobIt != moduleState->fileJobs.end()
            ? jobIt->second
            : DispatchFileModuleJob(isolate, *moduleState, resolution);
    if (job != nullptr) {
      load->pendingFetches++;
      job->waiters.push_back(load);
      return;
    }
    v8::Local<v8::Context> context = load->context.Get(isolate);
    if (!context.IsEmpty()) {
      AsyncGraphCompileLocalModule(load, context, resolution);
    }
    return;
  }

  load->pendingFetches++;
  load->pendingHttpFetches++;
  std::shared_ptr<AsyncGraphLoad> loadRef = load;
  const std::string url = target;
  std::shared_ptr<StreamTicket> ticket = BeginStreamedCompile(isolate, *moduleState);
  FetchModuleBodyAsync(
      url, load->fetchDeadline, [loadRef, url, ticket](ModuleFetchResult result) {
        // Arbitrary thread. Hop to the isolate's home thread as a nestable v8
        // foreground task — thread-independent delivery, so an import() issued
        // from a background thread still lands on the isolate's own event loop,
        // and the boot pump's RunNestableV8Tasks can drain it with JS frames on
        // the stack. If the isolate died in between, drop everything — the
        // context Global was already Reset by the teardown hook, which runs
        // before the event loop shuts down, so a post dropped on this thread
        // destroys only inert state.
        if (loadRef->dead.load(std::memory_order_acquire)) {
          return;
        }
        auto* platform = NativeScriptPlatform::Instance();
        std::shared_ptr<EventLoop> loop =
            platform != nullptr ? platform->LookupEventLoop(loadRef->isolate) : nullptr;
        if (loop == nullptr) {
          return;
        }
        auto resultPtr = std::make_shared<ModuleFetchResult>(std::move(result));
        auto postCompletion = [loop, loadRef, url, resultPtr, ticket]() {
          loop->PostV8Task(
              std::make_unique<FetchCompletionTask>([loadRef, url, resultPtr, ticket]() {
                AsyncGraphOnFetchCompleted(loadRef, url, resultPtr, ticket);
              }),
              /*nestable=*/true, /*delaySeconds=*/0);
        };
        if (ticket != nullptr &&
            DispatchStreamedCompile(loadRef, ticket, resultPtr, postCompletion)) {
          return;
        }
        postCompletion();
      });
}

ModuleGraphRoot ModuleGraphRoot::FilePath(v8::Isolate* isolate, const std::string& path) {
  ModuleGraphRoot root;
  root.path = path;
  root.key = CanonicalFilePath(path, loader::LoaderConfigFor(isolate));
  return root;
}

ModuleGraphRoot ModuleGraphRoot::HttpUrl(const std::string& url) {
  ModuleGraphRoot root;
  root.http = true;
  root.url = url;
  return root;
}

// The walk's first edge, from what the caller holds. A file root that is not a
// regular file, or an http(s) root the URL parser rejects, stays kUnresolved:
// there is nothing to walk, and the caller's own load path reports why.
static ModuleResolution ResolutionForRoot(const ModuleGraphRoot& root) {
  ModuleResolution resolution;
  if (root.http) {
    resolution.specifier = root.url;
    const std::string httpUrl = NormalizeHttpModuleUrl(root.url);
    if (!httpUrl.empty()) {
      resolution.kind = ModuleResolution::Kind::kHttp;
      resolution.url = httpUrl;
    }
  } else {
    resolution.specifier = root.key;
    if (IsRegularFile(root.path)) {
      resolution.kind = ModuleResolution::Kind::kFile;
      resolution.path = root.path;
      resolution.key = root.key;
      resolution.query = root.query;
    }
  }
  return resolution;
}

static std::shared_ptr<AsyncGraphLoad> BeginModuleGraphLoad(
    v8::Isolate* isolate, v8::Local<v8::Context> context, const ModuleGraphRoot& root,
    ModuleFetchDeadline fetchDeadline,
    std::function<void(bool ok, const std::string& errorMessage, v8::Local<v8::Context> context)>
        onComplete) {
  const ModuleResolution rootResolution = ResolutionForRoot(root);
  auto load = std::make_shared<AsyncGraphLoad>();
  load->isolate = isolate;
  if (auto* state = ModuleLoaderStateFor(isolate)) {
    load->seq = state->nextWalkSeq++;
  }
  load->context.Reset(isolate, context);
  if (rootResolution.kind == ModuleResolution::Kind::kHttp) {
    load->rootKey = CanonicalizeNormalizedHttpUrlKey(rootResolution.url);
  } else {
    load->rootKey = root.http ? loader::RegistryKeyFor(isolate, root.url) : root.key;
  }
  load->startUs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 * 1000.0);
  load->fetchDeadline = fetchDeadline;
  load->onComplete = std::move(onComplete);

  AsyncGraphLoad::g_asyncGraphLoadsInFlightCounter().fetch_add(1, std::memory_order_acq_rel);
  RegisterAsyncGraphLoad(isolate, load);

  TNS_DEBUG(Esm, "[graph][start] root=%s key=%s", rootResolution.specifier.c_str(),
            load->rootKey.c_str());

  if (rootResolution.kind != ModuleResolution::Kind::kUnresolved) {
    AsyncGraphEnqueue(load, rootResolution);
  }
  // Nothing left pending (a graph of small local files finishes entirely
  // here): complete inline, so the pumped runner below never enters its wait
  // loop.
  AsyncGraphMaybeComplete(load, context);
  return load;
}

void StartModuleGraphLoad(
    v8::Isolate* isolate, v8::Local<v8::Context> context, const ModuleGraphRoot& root,
    ModuleFetchDeadline fetchDeadline,
    std::function<void(bool ok, const std::string& errorMessage, v8::Local<v8::Context> context)>
        onComplete) {
  BeginModuleGraphLoad(isolate, context, root, fetchDeadline, std::move(onComplete));
}

SyncModuleLoadScope::SyncModuleLoadScope(v8::Isolate* isolate) : isolate_(isolate) {
  if (auto* state = ModuleLoaderStateFor(isolate)) {
    if (state->syncLoadDepth++ == 0) {
      state->parkWalksBefore = state->nextWalkSeq;
    }
  }
}

SyncModuleLoadScope::~SyncModuleLoadScope() {
  auto* state = ModuleLoaderStateFor(isolate_);
  if (state != nullptr && --state->syncLoadDepth == 0) {
    ReleaseParkedWalks(isolate_, *state);
  }
}

bool RunModuleGraphLoadPumped(v8::Isolate* isolate, v8::Local<v8::Context> context,
                              const ModuleGraphRoot& root, double timeoutSeconds) {
  using nativescript::common::PumpMode;
  using nativescript::common::PumpResult;

  if (timeoutSeconds <= 0.0) {
    timeoutSeconds = 60.0;
  }
  // One deadline shared by the wait below and by every fetch attempt the walk
  // issues: attempts clamp to the time remaining and retries stop once no
  // budget is left, so a fetch can never still be running after this wait
  // has given up on it.
  const ModuleFetchDeadline deadline = nativescript::common::DeadlineAfterSeconds(timeoutSeconds);
  auto done = std::make_shared<bool>(false);
  SyncModuleLoadScope syncLoad(isolate);
  const std::shared_ptr<AsyncGraphLoad> load =
      BeginModuleGraphLoad(isolate, context, root, deadline,
                           [done](bool /*ok*/, const std::string& /*errorMessage*/,
                                  v8::Local<v8::Context>) { *done = true; });
  auto* moduleState = ModuleLoaderStateFor(isolate);
  const std::shared_ptr<FileJobSignal> fileJobSignal =
      moduleState != nullptr ? moduleState->fileJobSignal : nullptr;

  // Manual pump ("until either all is settled or UIApplicationMain is
  // called"). Fetch and file completions are nestable v8 foreground tasks on
  // the isolate's event loop. With an HTTP fetch outstanding the walk takes
  // runloop slices, which also service any other runloop-delivered work a
  // fetch indirectly depends on. While only background file loads are
  // outstanding it sleeps on their signal instead, which keeps timers, promise
  // jobs and other event-loop work out of a synchronous require(); the wait is
  // short because a background compile may be waiting on a GC it asked this
  // thread for, which also arrives as a nestable task. A landed file can
  // reveal HTTP edges, so the mode is chosen again whenever the other one's
  // condition flips. If UIApplicationMain takes over later, its runloop
  // services the remainder instead.
  //
  // Termination outranks completion: a walk that finished in the slice
  // termination began must still report failure, since success sends the
  // caller on to instantiate and evaluate the graph on an isolate V8 has been
  // told to stop.
  Runtime* runtime = Runtime::GetRuntime(isolate);
  std::shared_ptr<EventLoop> eventLoop = runtime != nullptr ? runtime->GetEventLoop() : nullptr;
  while (eventLoop != nullptr) {
    PumpResult result;
    if (load->pendingHttpFetches > 0 || fileJobSignal == nullptr) {
      result = eventLoop->PumpUntil(
          deadline,
          [&]() { return *done || (fileJobSignal != nullptr && load->pendingHttpFetches == 0); },
          PumpMode::kPlatformWork);
    } else {
      // Sampled before each drain, so a completion posted while the pump
      // drains ends the next wait at once.
      uint64_t seen = fileJobSignal->Generation();
      result = eventLoop->PumpUntil(
          deadline, [&]() { return *done || load->pendingHttpFetches > 0; },
          PumpMode::kNestableOnly,
          [&](int waitMs) {
            fileJobSignal->WaitForChange(seen, std::chrono::milliseconds(waitMs));
            seen = fileJobSignal->Generation();
          });
    }
    if (result == PumpResult::kTerminated) {
      TNS_DEBUG(Esm, "[graph][pumped] execution terminating, abandoning wait for %s",
                (root.http ? root.url : root.key).c_str());
      return false;
    }
    if (result == PumpResult::kDeadline || *done) {
      break;
    }
  }
  if (!*done) {
    TNS_DEBUG(Esm, "[graph][pumped][timeout] root=%s after %.1fs (sync loader takes over)",
              (root.http ? root.url : root.key).c_str(), timeoutSeconds);
  }
  return *done;
}

static void RejectAndClearInvalidatedModuleState(v8::Isolate* isolate,
                                                 v8::Local<v8::Context> context,
                                                 const std::string& registryKey);

// A file load in flight for `key` read the file before the module left the
// registry; its result must not be registered once it lands.
static void SupersedeFileModuleJob(v8::Isolate* isolate, const std::string& key) {
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return;
  }
  auto jobIt = moduleState->fileJobs.find(key);
  if (jobIt != moduleState->fileJobs.end()) {
    jobIt->second->superseded = true;
    moduleState->fileJobs.erase(jobIt);
  }
}

void RemoveModuleFromRegistry(v8::Isolate* isolate, const std::string& keyOrUrl) {
  if (isolate == nullptr) {
    return;
  }
  const std::string key = loader::RemoveModuleFromRegistry(isolate, keyOrUrl);
  SupersedeFileModuleJob(isolate, key);
  TNS_DEBUG(Esm, "[resolver][remove] raw=%s key=%s", keyOrUrl.c_str(), key.c_str());
}

void InvalidateModules(v8::Isolate* isolate, v8::Local<v8::Context> context,
                       const std::vector<std::string>& urls) {
  if (ModuleLoaderStateFor(isolate) == nullptr) {
    return;
  }
  loader::InvalidateModules(isolate, urls, [isolate, context](const std::string& key) {
    TNS_DEBUG(Registry, "invalidate %s key=%s",
              loader::IsModuleRegistered(isolate, key) ? "HIT " : "MISS", key.c_str());
    RejectAndClearInvalidatedModuleState(isolate, context, key);
    SupersedeFileModuleJob(isolate, key);
  });
}

static bool IsModuleEvaluationInProgress(v8::Module::Status status) {
  return status == v8::Module::kInstantiating || status == v8::Module::kEvaluating;
}

static void ResolveResolversWithModuleNamespace(
    v8::Isolate* isolate, v8::Local<v8::Context> context,
    std::vector<v8::Global<v8::Promise::Resolver>>& resolvers, v8::Local<v8::Module> module,
    const std::string& registryKey) {
  if (resolvers.empty()) {
    return;
  }

  if (module.IsEmpty() || module->GetStatus() != v8::Module::kEvaluated) {
    v8::Local<v8::String> errMsg =
        tns::ToV8String(isolate, ("Module did not finish evaluation: " + registryKey).c_str());
    v8::Local<v8::Value> errObj = v8::Exception::Error(errMsg);
    for (auto& resGlobal : resolvers) {
      v8::Local<v8::Promise::Resolver> resolver = resGlobal.Get(isolate);
      if (!resolver.IsEmpty()) {
        resolver->Reject(context, errObj).FromMaybe(false);
      }
      resGlobal.Reset();
    }
    return;
  }

  v8::Local<v8::Value> moduleNamespace = module->GetModuleNamespace();
  for (auto& resGlobal : resolvers) {
    v8::Local<v8::Promise::Resolver> resolver = resGlobal.Get(isolate);
    if (!resolver.IsEmpty()) {
      resolver->Resolve(context, moduleNamespace).FromMaybe(false);
    }
    resGlobal.Reset();
  }
}

static void RejectResolversWithReason(v8::Isolate* isolate, v8::Local<v8::Context> context,
                                      std::vector<v8::Global<v8::Promise::Resolver>>& resolvers,
                                      v8::Local<v8::Value> reason) {
  (void)isolate;
  if (resolvers.empty()) {
    return;
  }

  for (auto& resGlobal : resolvers) {
    v8::Local<v8::Promise::Resolver> resolver = resGlobal.Get(isolate);
    if (!resolver.IsEmpty()) {
      resolver->Reject(context, reason).FromMaybe(false);
    }
    resGlobal.Reset();
  }
}

static bool QueueHttpDynamicWaiterIfInFlight(v8::Isolate* isolate, const std::string& registryKey,
                                             v8::Local<v8::Module> module,
                                             v8::Local<v8::Promise::Resolver> resolver) {
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return false;
  }
  auto& modulesInFlight = moduleState->modulesInFlight;
  if (registryKey.empty() || module.IsEmpty() ||
      !IsModuleEvaluationInProgress(module->GetStatus()) ||
      modulesInFlight.find(registryKey) == modulesInFlight.end()) {
    return false;
  }

  moduleState->httpDynamicWaiters[registryKey].emplace_back(isolate, resolver);
  TNS_DEBUG(Esm, "[dyn-import][http-await] queued waiter for %s status=%s", registryKey.c_str(),
            ModuleStatusToString(module->GetStatus()));
  return true;
}

// Build a rejection reason that PRESERVES the underlying V8 exception text.
// InstantiateModule/Evaluate failures carry precise, actionable messages
// (e.g. "The requested module '<url>' does not provide an export named
// '<name>'"); rejecting with only a generic stage label ("Instantiation
// failed (http-loader)") swallows them and turns a one-line fix into a
// device-side debugging session. `tc` must be the TryCatch that was active
// around the failing call.
static v8::Local<v8::Value> BuildModuleFailureReason(v8::Isolate* isolate, v8::TryCatch& tc,
                                                     const char* stage,
                                                     const std::string& urlOrKey) {
  std::string message = std::string(stage) + ": " + urlOrKey;
  if (tc.HasCaught()) {
    v8::Local<v8::Message> excMessage = tc.Message();
    if (!excMessage.IsEmpty()) {
      v8::String::Utf8Value text(isolate, excMessage->Get());
      if (*text != nullptr && strlen(*text) > 0) {
        message += std::string(" — ") + *text;
      }
    } else {
      v8::Local<v8::Value> exception = tc.Exception();
      if (!exception.IsEmpty()) {
        v8::String::Utf8Value text(isolate, exception);
        if (*text != nullptr && strlen(*text) > 0) {
          message += std::string(" — ") + *text;
        }
      }
    }
  }
  TNS_DEBUG(Esm, "[dyn-import][failure] %s", message.c_str());
  return v8::Exception::Error(tns::ToV8String(isolate, message.c_str()));
}

static void ResolveHttpDynamicWaiters(v8::Isolate* isolate, v8::Local<v8::Context> context,
                                      const std::string& registryKey,
                                      v8::Local<v8::Module> module) {
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return;
  }
  // Settling a promise can run its reactions immediately: with the default
  // microtask policy, a Resolve/Reject issued from a plain platform task (no
  // JS on the stack) drains the queue as the API call unwinds. A reaction that
  // re-imports this URL would then see stale routing state and park on a
  // waiter list that was just flushed — a promise nothing would ever settle.
  // So every piece of state that can route a new import onto the waiter list
  // is cleared FIRST; a re-entrant import then takes the registry-hit path.
  std::vector<v8::Global<v8::Promise::Resolver>> resolvers;
  auto& httpDynamicWaiters = moduleState->httpDynamicWaiters;
  auto waitIt = httpDynamicWaiters.find(registryKey);
  if (waitIt != httpDynamicWaiters.end()) {
    resolvers.swap(waitIt->second);
    httpDynamicWaiters.erase(waitIt);
  }
  moduleState->modulesInFlight.erase(registryKey);

  ResolveResolversWithModuleNamespace(isolate, context, resolvers, module, registryKey);
}

static void RejectHttpDynamicWaiters(v8::Isolate* isolate, v8::Local<v8::Context> context,
                                     const std::string& registryKey, v8::Local<v8::Value> reason) {
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return;
  }
  // Cleared before rejecting, for the same reason as the resolve path: a
  // rejection handler that retries this URL must not join a flushed waiter
  // list.
  std::vector<v8::Global<v8::Promise::Resolver>> resolvers;
  auto& httpDynamicWaiters = moduleState->httpDynamicWaiters;
  auto waitIt = httpDynamicWaiters.find(registryKey);
  if (waitIt != httpDynamicWaiters.end()) {
    resolvers.swap(waitIt->second);
    httpDynamicWaiters.erase(waitIt);
  }
  moduleState->modulesInFlight.erase(registryKey);

  RejectResolversWithReason(isolate, context, resolvers, reason);
}

static void RejectResolversForInvalidation(
    v8::Isolate* isolate, v8::Local<v8::Context> context,
    std::vector<v8::Global<v8::Promise::Resolver>>& resolvers, const std::string& registryKey) {
  if (resolvers.empty()) {
    return;
  }

  std::string message = "Module invalidated during dev reload: " + registryKey;
  v8::Local<v8::Value> error = v8::Exception::Error(tns::ToV8String(isolate, message.c_str()));
  for (auto& resolverGlobal : resolvers) {
    v8::Local<v8::Promise::Resolver> resolver = resolverGlobal.Get(isolate);
    if (!resolver.IsEmpty()) {
      resolver->Reject(context, error).FromMaybe(false);
    }
    resolverGlobal.Reset();
  }
}

static void RejectAndClearInvalidatedModuleState(v8::Isolate* isolate,
                                                 v8::Local<v8::Context> context,
                                                 const std::string& registryKey) {
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return;
  }
  auto& httpDynamicWaiters = moduleState->httpDynamicWaiters;
  moduleState->modulesInFlight.erase(registryKey);

  auto dynamicWaitIt = httpDynamicWaiters.find(registryKey);
  if (dynamicWaitIt != httpDynamicWaiters.end()) {
    std::vector<v8::Global<v8::Promise::Resolver>> resolvers;
    resolvers.swap(dynamicWaitIt->second);
    httpDynamicWaiters.erase(dynamicWaitIt);
    RejectResolversForInvalidation(isolate, context, resolvers, registryKey);
  }

  TNS_DEBUG(Esm, "[resolver][invalidate-state] cleared in-flight state for %s",
            registryKey.c_str());
}

// Bulk await state + callbacks (non-capturing for V8 function compatibility)
struct BulkWaitState {
  size_t remaining;
  bool rejected;
  v8::Global<v8::Promise::Resolver> master;
};

static const char* ModuleStatusToString(v8::Module::Status status) {
  switch (status) {
    case v8::Module::kUninstantiated:
      return "Uninstantiated";
    case v8::Module::kInstantiating:
      return "Instantiating";
    case v8::Module::kInstantiated:
      return "Instantiated";
    case v8::Module::kEvaluating:
      return "Evaluating";
    case v8::Module::kEvaluated:
      return "Evaluated";
    case v8::Module::kErrored:
      return "Errored";
  }
  return "Unknown";
}

namespace {}  // namespace

// Compile a `.json` file as a synthetic ES module whose default export is
// the parsed JSON value. Handles registry insertion, eager evaluation, and
// the dual debug-vs-release error reporting that the rest of
// `ResolveModuleCallback` uses.
//
// Behaviour-preserving extraction from the inline `.json` branch in
// `ResolveModuleCallback` — keeps the calling site small enough to read
// the resolver's main flow without scrolling past 70 lines of JSON-only
// concerns.
// Wrap JSON source as an ES module with the object as its default export.
// Shared by the filesystem path and the HTTP path so a served JSON module and
// an imported .json file behave identically; `displayUrl` only names the
// module in stack traces. `filePath` is the file a file module was read from,
// empty for a served one.
static v8::MaybeLocal<v8::Module> CompileJsonTextAsEsModule(
    v8::Isolate* isolate, v8::Local<v8::Context> context, const std::string& jsonText,
    const std::string& registryKey, const std::string& displayUrl, const std::string& filePath) {
  if (ModuleLoaderStateFor(isolate) == nullptr) {
    return v8::MaybeLocal<v8::Module>();
  }

  // JSON modules are compiled eagerly to kEvaluated, so a registered entry is
  // complete and must be reused — recompiling would mint a second module
  // identity (and namespace) for the same source on every resolve.
  v8::Local<v8::Module> existing = loader::FindRegisteredModule(isolate, registryKey);
  if (!existing.IsEmpty()) {
    if (existing->GetStatus() == v8::Module::kEvaluated) {
      return v8::MaybeLocal<v8::Module>(existing);
    }
    RemoveModuleFromRegistry(isolate, registryKey);
  }

  TNS_DEBUG(Esm, "[json] wrapping %s", displayUrl.c_str());

  std::string moduleSource = "export default " + jsonText + ";";

  v8::Local<v8::String> sourceText = tns::ToV8String(isolate, moduleSource);
  const std::string& url = displayUrl;

  v8::Local<v8::String> urlString;
  if (!v8::String::NewFromUtf8(isolate, url.c_str(), v8::NewStringType::kNormal)
           .ToLocal(&urlString)) {
    isolate->ThrowException(v8::Exception::Error(
        tns::ToV8String(isolate, "Failed to create URL string for JSON module")));
    return v8::MaybeLocal<v8::Module>();
  }

  v8::ScriptOrigin origin(urlString, 0, 0, false, -1, v8::Local<v8::Value>(), false, false,
                          true /* is_module */);

  v8::ScriptCompiler::Source src(sourceText, origin);

  v8::Local<v8::Module> jsonModule;
  if (!v8::ScriptCompiler::CompileModule(isolate, &src).ToLocal(&jsonModule)) {
    isolate->ThrowException(
        v8::Exception::SyntaxError(tns::ToV8String(isolate, "Failed to compile JSON module")));
    return v8::MaybeLocal<v8::Module>();
  }

  // No imports inside this module, so instantiate directly
  if (!jsonModule->InstantiateModule(context, &ResolveModuleCallback).FromMaybe(false)) {
    return v8::MaybeLocal<v8::Module>();
  }

  // Evaluate immediately so namespace is populated
  v8::MaybeLocal<v8::Value> evalResult = jsonModule->Evaluate(context);
  if (evalResult.IsEmpty()) {
    return v8::MaybeLocal<v8::Module>();
  }

  loader::SetRegisteredModule(isolate, registryKey, jsonModule, filePath);
  return v8::MaybeLocal<v8::Module>(jsonModule);
}

// The filesystem entry point: read the file, then share the wrap.
static v8::MaybeLocal<v8::Module> CompileJsonAsEsModule(v8::Isolate* isolate,
                                                        v8::Local<v8::Context> context,
                                                        const std::string& absPath,
                                                        const std::string& registryKey) {
  const std::string jsonText = tns::ReadText(absPath);
  const std::string url = ReportedModuleUrl(registryKey, loader::LoaderConfigFor(isolate));
  return CompileJsonTextAsEsModule(isolate, context, jsonText, registryKey, url, absPath);
}

// The file module `resolution` names: its live registry entry, or the file
// compiled and registered now. Never instantiates or evaluates — a static
// import's resolver must not, and import() does both itself. On failure an
// exception is pending on the isolate.
static v8::MaybeLocal<v8::Module> LoadResolvedFileModule(v8::Isolate* isolate,
                                                         v8::Local<v8::Context> context,
                                                         const ModuleResolution& resolution) {
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return v8::MaybeLocal<v8::Module>();
  }
  const std::string& absPath = resolution.path;
  const std::string& registryKey = resolution.key;

  // JSON imports (import data from './foo.json' with { type: 'json' }).
  if (absPath.size() >= 5 && absPath.compare(absPath.size() - 5, 5, ".json") == 0) {
    return CompileJsonAsEsModule(isolate, context, absPath, registryKey);
  }

  // Reuse any live, non-errored registry entry. The resolver never evaluates,
  // so an unfinished entry (kUninstantiated / kInstantiating / kEvaluating)
  // simply rejoins the graph V8 is currently linking — that is how import
  // cycles terminate, the same way Node/Blink break them with the module-map
  // self-insert.
  v8::Local<v8::Module> existing = loader::FindRegisteredModule(isolate, registryKey);
  if (!existing.IsEmpty()) {
    if (existing->GetStatus() != v8::Module::kErrored) {
      TNS_DEBUG(Esm, "[resolver] cache hit %s (status=%s)", registryKey.c_str(),
                ModuleStatusToString(existing->GetStatus()));
      return v8::MaybeLocal<v8::Module>(existing);
    }
    RemoveModuleFromRegistry(isolate, registryKey);
  }

  // A background load of this module that has finished is finalized here.
  // One still running is not waited for: this may be V8's resolve callback,
  // which cannot pump the loop, and a compile on the pool can block on a GC
  // only this thread performs. The module is compiled inline instead, and the
  // job's result is dropped in favor of this registration when it lands.
  auto jobIt = moduleState->fileJobs.find(registryKey);
  if (jobIt != moduleState->fileJobs.end() &&
      jobIt->second->ready.load(std::memory_order_acquire)) {
    const std::shared_ptr<FileModuleJob> job = jobIt->second;
    FinalizeFileModuleJob(isolate, context, *moduleState, *job);
    v8::Local<v8::Module> mod = loader::FindRegisteredModule(isolate, registryKey);
    if (!mod.IsEmpty() && mod->GetStatus() != v8::Module::kErrored) {
      return v8::MaybeLocal<v8::Module>(mod);
    }
  }

  // Compile + register only. V8 is instantiating a static importer and
  // continues the graph walk by resolving this module's own requests next;
  // evaluating here would run dependencies in resolver order instead of the
  // spec's evaluation order.
  TNS_DEBUG(Esm, "[resolver] → compile-register %s", registryKey.c_str());
  try {
    v8::Local<v8::Module> mod;
    if (!tns::ModuleInternal::CompileFileEsModule(isolate, absPath, resolution.query)
             .ToLocal(&mod)) {
      // The compile exception is pending on the isolate; V8 fails the
      // importer's instantiation with it.
      return v8::MaybeLocal<v8::Module>();
    }
    loader::SetRegisteredModule(isolate, registryKey, mod, absPath);
    return v8::MaybeLocal<v8::Module>(mod);
  } catch (NativeScriptException& ex) {
    ex.ReThrowToV8(isolate);
    return v8::MaybeLocal<v8::Module>();
  } catch (nativescript::common::JsError& ex) {
    ex.ThrowToV8(isolate);
    return v8::MaybeLocal<v8::Module>();
  } catch (nativescript::common::Terminated& ex) {
    ex.ThrowToV8(isolate);
    return v8::MaybeLocal<v8::Module>();
  }
}

// Callback invoked by V8 to resolve `import X from 'specifier';`
v8::MaybeLocal<v8::Module> ResolveModuleCallback(v8::Local<v8::Context> context,
                                                 v8::Local<v8::String> specifier,
                                                 v8::Local<v8::FixedArray> import_assertions,
                                                 v8::Local<v8::Module> referrer) {
  v8::Isolate* isolate = v8::Isolate::GetCurrent();
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return v8::MaybeLocal<v8::Module>();
  }

  const std::optional<std::string> spec = ModuleSpecifierUtf8(isolate, specifier);
  if (!spec.has_value()) {
    isolate->ThrowException(
        v8::Exception::Error(tns::ToV8String(isolate, NulSpecifierMessage(isolate, specifier))));
    return v8::MaybeLocal<v8::Module>();
  }
  const std::string& rawSpec = *spec;
  if (rawSpec.empty()) {
    return v8::MaybeLocal<v8::Module>();
  }

  const std::string referrerKey = loader::FindKeyForModule(isolate, referrer);
  const ModuleResolution resolution = loader::ResolveModuleSpecifier(isolate, rawSpec, referrerKey);

  switch (resolution.kind) {
    case ModuleResolution::Kind::kBuiltin: {
      const std::string& name = resolution.specifier;
      v8::Local<v8::Module> builtin;
      if (NsBuiltinModules::GetModule(context, name).ToLocal(&builtin)) {
        return v8::MaybeLocal<v8::Module>(builtin);
      }
      if (!NsBuiltinModules::IsRegistered(name)) {
        isolate->ThrowException(v8::Exception::Error(
            tns::ToV8String(isolate, NsBuiltinModules::NotFoundMessage(name))));
      }
      return v8::MaybeLocal<v8::Module>();
    }
    case ModuleResolution::Kind::kHttp:
      // Security: HttpFetchModule gates remote module access centrally.
      return LoadHttpModuleForUrl(isolate, context, resolution.url);
    case ModuleResolution::Kind::kBlob:
    case ModuleResolution::Kind::kUnresolved: {
      // There is no file to read: report what failed to resolve.
      isolate->ThrowException(
          v8::Exception::Error(tns::ToV8String(isolate, UnresolvedModuleMessage(resolution))));
      return v8::MaybeLocal<v8::Module>();
    }
    case ModuleResolution::Kind::kFile:
      break;
  }
  return LoadResolvedFileModule(isolate, context, resolution);
}

// ────────────────────────────────────────────────────────────────────────────
// Completion tail for an HTTP dynamic import whose graph was loaded by the
// async pipeline (or that needs the legacy in-line load as a fallback).
// Assumes the caller has already marked `key` in-flight and queued at least
// one waiter in httpDynamicWaiters — every exit path below settles those
// waiters. `requestUrl` is the normalized (pre-canonicalization) request.
//
// When the phase-1 walk succeeded, LoadHttpModuleForUrl is a registry hit
// and InstantiateModule's resolver runs as a pure lookup; any URL the walk
// missed degrades to the legacy synchronous fetch inside the resolver.
static void FinishHttpDynamicImport(v8::Isolate* isolate, v8::Local<v8::Context> context,
                                    const std::string& key, const std::string& requestUrl) {
  if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
    auto* moduleState = ModuleLoaderStateFor(isolate);
    if (moduleState != nullptr && !loader::IsModuleRegistered(isolate, key)) {
      // The async walk was expected to have registered the root; falling
      // back to the synchronous loader here means the walk missed it.
      TNS_DEBUG(Esm, "[async-graph][fallback-sync-load] root missed walk: %s", key.c_str());
    }
  }
  // LoadHttpModuleForUrl throws the classifier's reason — which names the URL
  // and the cause (status, MIME or transport) — and returns empty. Catching it
  // here is what lets the rejection say any of that; leaving it pending on the
  // isolate would instead surface it at some unrelated later checkpoint.
  v8::MaybeLocal<v8::Module> modMaybe;
  v8::Local<v8::Value> loadFailureReason;
  {
    v8::TryCatch loadTc(isolate);
    modMaybe = LoadHttpModuleForUrl(isolate, context, requestUrl);
    if (modMaybe.IsEmpty()) {
      loadFailureReason =
          BuildModuleFailureReason(isolate, loadTc, "HTTP fetch/compile failed", requestUrl);
      loadTc.Reset();
    }
  }
  if (!modMaybe.IsEmpty()) {
    v8::Local<v8::Module> mod;
    if (modMaybe.ToLocal(&mod)) {
      if (mod->GetStatus() == v8::Module::kUninstantiated) {
        v8::TryCatch tcInstantiate(isolate);
        if (!mod->InstantiateModule(context, &ResolveModuleCallback).FromMaybe(false)) {
          RemoveModuleFromRegistry(isolate, key);
          RejectHttpDynamicWaiters(
              isolate, context, key,
              BuildModuleFailureReason(isolate, tcInstantiate, "Instantiation failed (http-loader)",
                                       requestUrl));
          return;
        }
      }

      if (IsModuleEvaluationInProgress(mod->GetStatus())) {
        TNS_DEBUG(Esm, "[dyn-import][http-loader] waiting on existing evaluation for %s status=%s",
                  key.c_str(), ModuleStatusToString(mod->GetStatus()));
        return;
      }

      // Evaluate once compiled so that namespace is valid for dynamic import resolution
      if (mod->GetStatus() != v8::Module::kEvaluated) {
        v8::Local<v8::Value> evalResult;
        {
          v8::TryCatch tcEvaluate(isolate);
          if (!mod->Evaluate(context).ToLocal(&evalResult)) {
            // Remove broken registration and reject
            RemoveModuleFromRegistry(isolate, key);
            RejectHttpDynamicWaiters(
                isolate, context, key,
                BuildModuleFailureReason(isolate, tcEvaluate, "Evaluation failed (http-loader)",
                                         requestUrl));
            return;
          }
        }
        // If Evaluate returned a Promise (top-level await), wait until it settles before
        // resolving
        if (!evalResult.IsEmpty() && evalResult->IsPromise()) {
          v8::Local<v8::Promise> p = evalResult.As<v8::Promise>();
          struct EvalWaitData2 {
            std::string key;
            v8::Global<v8::Context> ctx;
            v8::Global<v8::Module> mod;
          };
          auto* data2 = new EvalWaitData2{key, v8::Global<v8::Context>(isolate, context),
                                          v8::Global<v8::Module>(isolate, mod)};
          auto onFulfilled2 = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
            v8::Isolate* iso = info.GetIsolate();
            v8::HandleScope hs(iso);
            if (!info.Data()->IsExternal()) return;
            auto* d = static_cast<EvalWaitData2*>(
                info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
            v8::Local<v8::Context> ctx = d->ctx.Get(iso);
            std::string keyLocal = d->key;
            v8::Local<v8::Module> modLocal = d->mod.Get(iso);
            ResolveHttpDynamicWaiters(iso, ctx, keyLocal, modLocal);
            delete d;
          };
          auto onRejected2 = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
            v8::Isolate* iso = info.GetIsolate();
            v8::HandleScope hs(iso);
            if (!info.Data()->IsExternal()) return;
            auto* d = static_cast<EvalWaitData2*>(
                info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
            v8::Local<v8::Context> ctx = d->ctx.Get(iso);
            std::string keyLocal = d->key;
            v8::Local<v8::Value> reason = (info.Length() > 0)
                                              ? info[0]
                                              : v8::Exception::Error(tns::ToV8String(
                                                    iso, "Evaluation failed (http-loader TLA)"));
            if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
              v8::String::Utf8Value r(iso, reason);
              if (*r) {
                TNS_DEBUG(Esm, "[dyn-import][http-loader][tla] rejected: %s", *r);
              }
            }
            RejectHttpDynamicWaiters(iso, ctx, keyLocal, reason);
            delete d;
          };
          v8::Local<v8::FunctionTemplate> thenFulfillTpl2 = v8::FunctionTemplate::New(
              isolate, onFulfilled2,
              v8::External::New(isolate, data2, v8::kExternalPointerTypeTagDefault));
          v8::Local<v8::Function> thenFulfill2 =
              thenFulfillTpl2->GetFunction(context).ToLocalChecked();
          v8::Local<v8::FunctionTemplate> thenRejectTpl2 = v8::FunctionTemplate::New(
              isolate, onRejected2,
              v8::External::New(isolate, data2, v8::kExternalPointerTypeTagDefault));
          v8::Local<v8::Function> thenReject2 =
              thenRejectTpl2->GetFunction(context).ToLocalChecked();
          p->Then(context, thenFulfill2, thenReject2).ToLocalChecked();
          return;
        }
      }
      ResolveHttpDynamicWaiters(isolate, context, key, mod);
      return;
    }
  }
  // On fetch/compile miss: clean inflight and reject queued.
  if (loadFailureReason.IsEmpty()) {
    loadFailureReason =
        v8::Exception::Error(tns::ToV8String(isolate, "HTTP fetch/compile failed: " + requestUrl));
  }
  RejectHttpDynamicWaiters(isolate, context, key, loadFailureReason);
}

// The importer key an import() resolves against, from the resource name V8
// hands the host: the registry key a static import from the same module
// resolves against, so relative specifiers and import-map scopes match alike.
// A module's origin is its identity and never goes through the import map.
static std::string DynamicImportReferrerKey(v8::Isolate* isolate,
                                            v8::Local<v8::Value> resource_name) {
  if (resource_name.IsEmpty() || !resource_name->IsString()) {
    return std::string();
  }
  v8::String::Utf8Value resourceUtf8(isolate, resource_name);
  if (*resourceUtf8 == nullptr) {
    return std::string();
  }
  const std::string resourceName(*resourceUtf8);
  const std::string key = loader::RegistryKeyFor(isolate, resourceName);
  if (!NormalizeHttpModuleUrl(resourceName).empty() || loader::IsModuleRegistered(isolate, key)) {
    return key;
  }
  const ModuleResolution referrer = loader::ResolveModuleSpecifier(
      isolate, resourceName, std::string_view(), ImportMapLookup::kSkip);
  switch (referrer.kind) {
    case ModuleResolution::Kind::kFile:
      return referrer.key;
    case ModuleResolution::Kind::kHttp:
    case ModuleResolution::Kind::kBlob:
      return loader::RegistryKeyFor(isolate, referrer.url);
    case ModuleResolution::Kind::kBuiltin:
    case ModuleResolution::Kind::kUnresolved:
      break;
  }
  return key;
}

// Delivers `error` through an import() promise; on a terminating isolate,
// which can build no reason, the promise stays pending.
static void RejectWithJsError(v8::Isolate* isolate, v8::Local<v8::Context> context,
                              v8::Local<v8::Promise::Resolver> resolver,
                              const nativescript::common::JsError& error) {
  v8::Local<v8::Value> reason = error.ToV8(isolate);
  if (!reason.IsEmpty()) {
    resolver->Reject(context, reason).FromMaybe(false);
  }
}

// Rejects an import() promise with the error Terminated::ThrowToV8 builds
// while the termination is only requested; once V8 is terminating it builds
// none and the promise stays pending.
static void RejectWithTerminated(v8::Isolate* isolate, v8::Local<v8::Context> context,
                                 v8::Local<v8::Promise::Resolver> resolver,
                                 const nativescript::common::Terminated& terminated) {
  v8::Local<v8::Value> reason;
  {
    v8::TryCatch tc(isolate);
    terminated.ThrowToV8(isolate);
    if (tc.HasCaught() && !tc.HasTerminated()) {
      reason = tc.Exception();
    }
    tc.Reset();
  }
  if (!reason.IsEmpty()) {
    resolver->Reject(context, reason).FromMaybe(false);
  }
}

// Links and evaluates the file module `resolution` names once its graph walk
// has ended, and settles `resolver` with the outcome. The walk leaves JSON,
// and any module it could not compile, to the load below, which also replaces
// an errored registry entry; a compile failure is what the promise rejects
// with.
static void SettleFileDynamicImport(v8::Isolate* isolate, v8::Local<v8::Context> context,
                                    const ModuleResolution& resolution,
                                    v8::Local<v8::Promise::Resolver> resolver,
                                    const std::string& normalizedSpec) {
  v8::HandleScope handleScope(isolate);
  try {
    v8::TryCatch loadTc(isolate);
    v8::MaybeLocal<v8::Module> maybeModule = LoadResolvedFileModule(isolate, context, resolution);
    if (maybeModule.IsEmpty()) {
      if (loadTc.HasCaught()) {
        resolver->Reject(context, loadTc.Exception()).FromMaybe(false);
        return;
      }
      resolver
          ->Reject(context,
                   v8::Exception::Error(tns::ToV8String(
                       isolate, "Module resolution failed for dynamic import: " + normalizedSpec)))
          .FromMaybe(false);
      return;
    }

    v8::Local<v8::Module> module = maybeModule.ToLocalChecked();

    // If not yet instantiated/evaluated, do it now
    if (module->GetStatus() == v8::Module::kUninstantiated) {
      // Capture detailed V8 exception info if instantiation fails
      v8::TryCatch ictc(isolate);
      if (!module->InstantiateModule(context, &ResolveModuleCallback).FromMaybe(false)) {
        TNS_DEBUG(Esm, "[dyn-import] ✗ instantiate failed %s", normalizedSpec.c_str());
        // Include the spec and V8 exception message (when available) for improved diagnostics
        // upstream
        std::string msg = std::string("Failed to instantiate module: ") + normalizedSpec;
        if (ictc.HasCaught()) {
          std::string exStr = tns::ToString(isolate, ictc.Exception());
          if (!exStr.empty()) {
            msg.append(" — ");
            msg.append(exStr);
          }
        }
        resolver->Reject(context, v8::Exception::Error(tns::ToV8String(isolate, msg.c_str())))
            .FromMaybe(false);
        return;
      }
    }

    // Evaluate() even when V8 reports kEvaluated: a module whose top-level
    // await is still pending reports that too, and Evaluate() hands back its
    // existing top-level capability, so this import settles with the
    // in-flight evaluation rather than ahead of it.
    {
      v8::Local<v8::Value> evalResult;
      if (!module->Evaluate(context).ToLocal(&evalResult)) {
        TNS_DEBUG(Esm, "[dyn-import] ✗ evaluation failed %s", normalizedSpec.c_str());
        // Include the spec in the error message for improved diagnostics upstream
        std::string msg = std::string("Evaluation failed for module: ") + normalizedSpec;
        v8::Local<v8::Value> ex = v8::Exception::Error(tns::ToV8String(isolate, msg.c_str()));
        resolver->Reject(context, ex).FromMaybe(false);
        return;
      }
      // If top-level await returns a Promise, resolve only after it settles
      if (!evalResult.IsEmpty() && evalResult->IsPromise()) {
        v8::Local<v8::Promise> p = evalResult.As<v8::Promise>();
        struct DynEvalData {
          v8::Global<v8::Context> ctx;
          v8::Global<v8::Module> mod;
          v8::Global<v8::Promise::Resolver> res;
        };
        auto* d = new DynEvalData{v8::Global<v8::Context>(isolate, context),
                                  v8::Global<v8::Module>(isolate, module),
                                  v8::Global<v8::Promise::Resolver>(isolate, resolver)};
        auto onFulfilled = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
          v8::Isolate* iso = info.GetIsolate();
          v8::HandleScope hs(iso);
          if (!info.Data()->IsExternal()) return;
          auto* d = static_cast<DynEvalData*>(
              info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
          v8::Local<v8::Context> ctx = d->ctx.Get(iso);
          v8::Local<v8::Module> modLocal = d->mod.Get(iso);
          v8::Local<v8::Promise::Resolver> res = d->res.Get(iso);
          TNS_DEBUG(Esm, "[dyn-import][tla] fulfilled, resolving namespace");
          if (!res.IsEmpty()) res->Resolve(ctx, modLocal->GetModuleNamespace()).FromMaybe(false);
          delete d;
        };
        auto onRejected = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
          v8::Isolate* iso = info.GetIsolate();
          v8::HandleScope hs(iso);
          if (!info.Data()->IsExternal()) return;
          auto* d = static_cast<DynEvalData*>(
              info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
          v8::Local<v8::Context> ctx = d->ctx.Get(iso);
          v8::Local<v8::Promise::Resolver> res = d->res.Get(iso);
          v8::Local<v8::Value> reason =
              (info.Length() > 0)
                  ? info[0]
                  : v8::Exception::Error(tns::ToV8String(iso, "Evaluation failed (TLA)"));
          if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
            v8::String::Utf8Value r(iso, reason);
            if (*r) {
              TNS_DEBUG(Esm, "[dyn-import][tla] rejected: %s", *r);
            }
          }
          if (!res.IsEmpty()) res->Reject(ctx, reason).FromMaybe(false);
          delete d;
        };
        v8::Local<v8::FunctionTemplate> fulfillTpl = v8::FunctionTemplate::New(
            isolate, onFulfilled,
            v8::External::New(isolate, d, v8::kExternalPointerTypeTagDefault));
        v8::Local<v8::Function> fulfill = fulfillTpl->GetFunction(context).ToLocalChecked();
        v8::Local<v8::FunctionTemplate> rejectTpl = v8::FunctionTemplate::New(
            isolate, onRejected, v8::External::New(isolate, d, v8::kExternalPointerTypeTagDefault));
        v8::Local<v8::Function> reject = rejectTpl->GetFunction(context).ToLocalChecked();
        p->Then(context, fulfill, reject).ToLocalChecked();
        return;
      }
    }

    // Final verify before resolving for non-HTTP paths too.
    v8::Local<v8::Value> nsFinal = module->GetModuleNamespace();
    if (nsFinal->IsObject()) {
      v8::Local<v8::Object> o = nsFinal.As<v8::Object>();
      v8::TryCatch tc3(isolate);
      v8::Local<v8::Value> defVal;
      if (!o->Get(context, tns::ToV8String(isolate, "default")).ToLocal(&defVal)) {
        TNS_DEBUG(Esm, "[dyn-import][verify] ns.default threw after eval (generic) %s",
                  normalizedSpec.c_str());
        v8::Local<v8::Value> reason = tc3.HasCaught()
                                          ? tc3.Exception()
                                          : v8::Exception::Error(tns::ToV8String(
                                                isolate, "TDZ on default after eval (generic)"));
        tc3.Reset();
        resolver->Reject(context, reason).FromMaybe(false);
        return;
      }
    }

    // Resolving with the namespace reads `then` off it, because that is how a
    // promise adopts a thenable. In an import cycle that export can still be in
    // its temporal dead zone, so the read throws and Resolve reports failure —
    // which .Check() turned into a process abort triggered by ordinary user
    // code. Reject with whatever was thrown instead.
    {
      v8::TryCatch resolveTc(isolate);
      if (!resolver->Resolve(context, module->GetModuleNamespace()).FromMaybe(false)) {
        v8::Local<v8::Value> reason =
            resolveTc.HasCaught()
                ? resolveTc.Exception()
                : v8::Exception::Error(tns::ToV8String(
                      isolate,
                      std::string("Could not resolve the namespace of module: ") + normalizedSpec));
        resolveTc.Reset();
        resolver->Reject(context, reason).FromMaybe(false);
        return;
      }
    }
    TNS_DEBUG(Esm, "[dyn-import] ✓ resolved %s", normalizedSpec.c_str());
  } catch (NativeScriptException& ex) {
    TNS_DEBUG(Esm, "[dyn-import] ✗ native failed %s", normalizedSpec.c_str());
    // The failure is delivered through the returned promise, so it must not
    // also be left pending on the isolate: a pending exception makes the Reject
    // below fail, which is what the old .Check() aborted on. The TryCatch keeps
    // ReThrowToV8's exception in hand just long enough to reject with it.
    v8::Local<v8::Value> reason;
    {
      v8::TryCatch nativeTc(isolate);
      ex.ReThrowToV8(isolate);
      reason = nativeTc.HasCaught()
                   ? nativeTc.Exception()
                   : v8::Exception::Error(tns::ToV8String(
                         isolate, "Native error during dynamic import: " + ex.getMessage()));
      nativeTc.Reset();
    }
    resolver->Reject(context, reason).FromMaybe(false);
  } catch (nativescript::common::JsError& ex) {
    TNS_DEBUG(Esm, "[dyn-import] ✗ native failed %s", normalizedSpec.c_str());
    RejectWithJsError(isolate, context, resolver, ex);
  } catch (nativescript::common::Terminated& ex) {
    RejectWithTerminated(isolate, context, resolver, ex);
  }
}

// ────────────────────────────────────────────────────────────────────────────
// Dynamic import() host callback
v8::MaybeLocal<v8::Promise> ImportModuleDynamicallyCallback(
    v8::Local<v8::Context> context, v8::Local<v8::Data> host_defined_options,
    v8::Local<v8::Value> resource_name, v8::Local<v8::String> specifier,
    v8::Local<v8::FixedArray> import_assertions) {
  v8::Isolate* isolate = v8::Isolate::GetCurrent();
  auto* moduleState = ModuleLoaderStateFor(isolate);
  if (moduleState == nullptr) {
    return v8::MaybeLocal<v8::Promise>();
  }
  auto& modulesInFlight = moduleState->modulesInFlight;
  auto& httpDynamicWaiters = moduleState->httpDynamicWaiters;
  const std::optional<std::string> specUtf8 = ModuleSpecifierUtf8(isolate, specifier);
  if (!specUtf8.has_value()) {
    v8::EscapableHandleScope nulScope(isolate);
    v8::Local<v8::Promise::Resolver> nulResolver;
    if (!v8::Promise::Resolver::New(context).ToLocal(&nulResolver)) {
      return v8::MaybeLocal<v8::Promise>();
    }
    nulResolver
        ->Reject(context, v8::Exception::Error(
                              tns::ToV8String(isolate, NulSpecifierMessage(isolate, specifier))))
        .FromMaybe(false);
    return nulScope.Escape(nulResolver->GetPromise());
  }
  const std::string& rawSpec = *specUtf8;
  if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
    TNS_DEBUG(Esm, "[dyn-import] → %s", rawSpec.c_str());
    // Also log the referrer resource when available to correlate origin of dynamic imports
    v8::Local<v8::Value> resName = resource_name;
    if (!resName.IsEmpty() && resName->IsString()) {
      v8::String::Utf8Value rn(isolate, resName);
      if (*rn) {
        TNS_DEBUG(Esm, "[dyn-import][referrer] %s", *rn);
      }
    }
  }
  v8::EscapableHandleScope scope(isolate);
  v8::Local<v8::Promise::Resolver> resolver;
  if (!v8::Promise::Resolver::New(context).ToLocal(&resolver)) {
    return v8::MaybeLocal<v8::Promise>();
  }
  auto rejectWithMessage = [&](const std::string& message) {
    resolver->Reject(context, v8::Exception::Error(tns::ToV8String(isolate, message)))
        .FromMaybe(false);
    return scope.Escape(resolver->GetPromise());
  };

  if (rawSpec.empty()) {
    return rejectWithMessage("Module resolution failed for dynamic import: <empty>");
  }

  // The one resolution of this import(): the call a static import from the
  // importing module makes, with the same importer key. Everything below loads
  // what it names and never resolves the specifier again.
  const ModuleResolution resolution = loader::ResolveModuleSpecifier(
      isolate, rawSpec, DynamicImportReferrerKey(isolate, resource_name));
  if (!resolution.blocked.empty()) {
    return rejectWithMessage(UnresolvedModuleMessage(resolution));
  }
  if (resolution.specifier != rawSpec) {
    TNS_DEBUG(Esm, "[dyn-import][import-map] rewrite: %s -> %s", rawSpec.c_str(),
              resolution.specifier.c_str());
  }

  switch (resolution.kind) {
    case ModuleResolution::Kind::kBuiltin: {
      const std::string& name = resolution.specifier;
      v8::TryCatch tc(isolate);
      v8::Local<v8::Module> builtin;
      if (NsBuiltinModules::GetModule(context, name).ToLocal(&builtin)) {
        resolver->Resolve(context, builtin->GetModuleNamespace()).FromMaybe(false);
      } else {
        v8::Local<v8::Value> error = tc.HasCaught()
                                         ? tc.Exception()
                                         : v8::Exception::Error(tns::ToV8String(
                                               isolate, NsBuiltinModules::NotFoundMessage(name)));
        // Reject must not run with the exception still pending on the isolate.
        tc.Reset();
        resolver->Reject(context, error).FromMaybe(false);
      }
      return scope.Escape(resolver->GetPromise());
    }
    case ModuleResolution::Kind::kUnresolved:
      return rejectWithMessage(UnresolvedModuleMessage(resolution));
    case ModuleResolution::Kind::kHttp:
    case ModuleResolution::Kind::kBlob:
    case ModuleResolution::Kind::kFile:
      break;
  }

  // An http(s) or blob: module is keyed and fetched by its URL; a file module
  // is named in import()'s own failure messages by the specifier after
  // import-map rewriting.
  const std::string normalizedSpec =
      resolution.kind == ModuleResolution::Kind::kFile ? resolution.specifier : resolution.url;
  NSString* specStr = tns::ToNSString(normalizedSpec);

  try {
    // ── Blob URL support (e.g., blob:nativescript/<uuid>) ──
    // Also useful for HMR updates where we can load a blob URL
    // We retrieve the blob content from the global BLOB_STORE via URL.InternalAccessor.getData()
    // and compile/execute it as an ES module.
    if (resolution.kind == ModuleResolution::Kind::kBlob) {
      const std::string blobRegistryKey = loader::RegistryKeyFor(isolate, normalizedSpec);

      TNS_DEBUG(Esm, "[dyn-import][blob] trying blob URL %s key=%s", normalizedSpec.c_str(),
                blobRegistryKey.c_str());

      v8::Local<v8::Module> existing = loader::FindRegisteredModule(isolate, blobRegistryKey);
      if (!existing.IsEmpty()) {
        v8::Module::Status existingStatus = existing->GetStatus();
        TNS_DEBUG(Esm, "[dyn-import][blob-cache] hit %s status=%s", blobRegistryKey.c_str(),
                  ModuleStatusToString(existingStatus));

        if (existingStatus == v8::Module::kErrored) {
          RemoveModuleFromRegistry(isolate, blobRegistryKey);
        } else if (IsModuleEvaluationInProgress(existingStatus)) {
          modulesInFlight.insert(blobRegistryKey);
          httpDynamicWaiters[blobRegistryKey].emplace_back(isolate, resolver);
          TNS_DEBUG(Esm, "[dyn-import][blob-await] queued waiter for %s status=%s",
                    blobRegistryKey.c_str(), ModuleStatusToString(existingStatus));
          return scope.Escape(resolver->GetPromise());
        } else {
          resolver->Resolve(context, existing->GetModuleNamespace()).FromMaybe(false);
          return scope.Escape(resolver->GetPromise());
        }
      }

      if (modulesInFlight.find(blobRegistryKey) != modulesInFlight.end()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] coalesce in-flight %s", blobRegistryKey.c_str());
        httpDynamicWaiters[blobRegistryKey].emplace_back(isolate, resolver);
        return scope.Escape(resolver->GetPromise());
      }

      modulesInFlight.insert(blobRegistryKey);
      httpDynamicWaiters[blobRegistryKey].emplace_back(isolate, resolver);

      // Call URL.InternalAccessor.getData(url) to retrieve the blob data
      v8::TryCatch tc(isolate);
      v8::Local<v8::Object> globalObj = context->Global();

      // Get URL constructor
      v8::Local<v8::Value> urlCtorVal;
      if (!globalObj->Get(context, tns::ToV8String(isolate, "URL")).ToLocal(&urlCtorVal) ||
          !urlCtorVal->IsFunction()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] URL constructor not found");
        RejectHttpDynamicWaiters(
            isolate, context, blobRegistryKey,
            v8::Exception::Error(tns::ToV8String(isolate, "URL constructor not available")));
        return scope.Escape(resolver->GetPromise());
      }
      v8::Local<v8::Object> urlCtor = urlCtorVal.As<v8::Object>();

      // Get URL.InternalAccessor
      v8::Local<v8::Value> internalAccessorVal;
      if (!urlCtor->Get(context, tns::ToV8String(isolate, "InternalAccessor"))
               .ToLocal(&internalAccessorVal) ||
          !internalAccessorVal->IsObject()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] URL.InternalAccessor not found");
        RejectHttpDynamicWaiters(
            isolate, context, blobRegistryKey,
            v8::Exception::Error(tns::ToV8String(isolate, "URL.InternalAccessor not available")));
        return scope.Escape(resolver->GetPromise());
      }
      v8::Local<v8::Object> internalAccessor = internalAccessorVal.As<v8::Object>();

      // Get URL.InternalAccessor.getData function
      v8::Local<v8::Value> getDataVal;
      if (!internalAccessor->Get(context, tns::ToV8String(isolate, "getData"))
               .ToLocal(&getDataVal) ||
          !getDataVal->IsFunction()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] URL.InternalAccessor.getData not found");
        RejectHttpDynamicWaiters(isolate, context, blobRegistryKey,
                                 v8::Exception::Error(tns::ToV8String(
                                     isolate, "URL.InternalAccessor.getData not available")));
        return scope.Escape(resolver->GetPromise());
      }
      v8::Local<v8::Function> getDataFn = getDataVal.As<v8::Function>();

      // Call getData(url)
      v8::Local<v8::Value> urlArg = tns::ToV8String(isolate, normalizedSpec.c_str());
      v8::Local<v8::Value> blobDataVal;
      if (!getDataFn->Call(context, internalAccessor, 1, &urlArg).ToLocal(&blobDataVal) ||
          blobDataVal->IsNullOrUndefined()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] blob not found in BLOB_STORE: %s",
                  normalizedSpec.c_str());
        std::string msg = "Blob not found: " + normalizedSpec;
        RejectHttpDynamicWaiters(isolate, context, blobRegistryKey,
                                 v8::Exception::Error(tns::ToV8String(isolate, msg.c_str())));
        return scope.Escape(resolver->GetPromise());
      }

      // blobDataVal should be {blob: Blob, type: string, ext: string}
      // We need to get the text from the Blob
      if (!blobDataVal->IsObject()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] blob data is not an object");
        RejectHttpDynamicWaiters(
            isolate, context, blobRegistryKey,
            v8::Exception::Error(tns::ToV8String(isolate, "Invalid blob data")));
        return scope.Escape(resolver->GetPromise());
      }
      v8::Local<v8::Object> blobData = blobDataVal.As<v8::Object>();

      // Get the actual Blob object
      v8::Local<v8::Value> blobVal;
      if (!blobData->Get(context, tns::ToV8String(isolate, "blob")).ToLocal(&blobVal) ||
          !blobVal->IsObject()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] blob property not found");
        RejectHttpDynamicWaiters(
            isolate, context, blobRegistryKey,
            v8::Exception::Error(tns::ToV8String(isolate, "Blob object not found")));
        return scope.Escape(resolver->GetPromise());
      }
      v8::Local<v8::Object> blobObj = blobVal.As<v8::Object>();

      // Call blob.text() to get the source code as a Promise
      v8::Local<v8::Value> textFnVal;
      if (!blobObj->Get(context, tns::ToV8String(isolate, "text")).ToLocal(&textFnVal) ||
          !textFnVal->IsFunction()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] Blob.text() not available");
        RejectHttpDynamicWaiters(
            isolate, context, blobRegistryKey,
            v8::Exception::Error(tns::ToV8String(isolate, "Blob.text() not available")));
        return scope.Escape(resolver->GetPromise());
      }
      v8::Local<v8::Function> textFn = textFnVal.As<v8::Function>();

      // Keep the two failure modes distinct — a throw out of text() and a
      // return value that isn't awaitable — and carry the thrown value's text
      // into the rejection. Collapsing both into one opaque message loses the
      // only evidence of why a blob module would not load.
      v8::Local<v8::Value> textResultVal;
      std::string textFailure;
      {
        v8::TryCatch textTc(isolate);
        if (!textFn->Call(context, blobObj, 0, nullptr).ToLocal(&textResultVal)) {
          textFailure = "Blob.text() threw";
          if (textTc.HasCaught()) {
            v8::String::Utf8Value thrown(isolate, textTc.Exception());
            if (*thrown) {
              textFailure += std::string(": ") + *thrown;
            }
          }
        }
      }

      v8::Local<v8::Promise> textPromise;
      if (textFailure.empty() &&
          !AdoptThenable(isolate, context, textResultVal).ToLocal(&textPromise)) {
        textFailure = "Blob.text() did not return a thenable";
      }
      if (!textFailure.empty()) {
        TNS_DEBUG(Esm, "[dyn-import][blob] %s", textFailure.c_str());
        RejectHttpDynamicWaiters(isolate, context, blobRegistryKey,
                                 v8::Exception::Error(tns::ToV8String(isolate, textFailure)));
        return scope.Escape(resolver->GetPromise());
      }

      // Create data structure to pass to the callbacks.
      struct BlobImportData {
        v8::Global<v8::Context> ctx;
        std::string blobUrl;
        std::string registryKey;
      };
      auto* data = new BlobImportData{
          v8::Global<v8::Context>(isolate, context),
          normalizedSpec,
          blobRegistryKey,
      };

      // Success callback: compile and execute the module.
      auto onFulfilled = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
        v8::Isolate* iso = info.GetIsolate();
        v8::HandleScope hs(iso);
        if (!info.Data()->IsExternal()) return;
        auto* d = static_cast<BlobImportData*>(
            info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
        v8::Local<v8::Context> ctx = d->ctx.Get(iso);

        if (info.Length() < 1 || !info[0]->IsString()) {
          RejectHttpDynamicWaiters(
              iso, ctx, d->registryKey,
              v8::Exception::Error(tns::ToV8String(iso, "Blob text is not a string")));
          delete d;
          return;
        }

        v8::String::Utf8Value codeUtf8(iso, info[0]);
        std::string code = *codeUtf8 ? *codeUtf8 : "";

        TNS_DEBUG(Esm, "[dyn-import][blob] compiling blob module, code length=%zu", code.size());

        v8::Local<v8::Module> mod;
        bool compiled = false;
        std::string compileError;
        {
          // A pending exception would escape this callback into V8's promise
          // machinery; the waiters are this path's failure channel.
          v8::TryCatch tcCompile(iso);
          compiled = CompileModuleForResolveRegisterOnly(iso, ctx, code, d->blobUrl).ToLocal(&mod);
          if (!compiled) {
            compileError = DescribeCaughtError(iso, ctx, tcCompile);
          }
        }
        if (!compiled) {
          std::string msg = "Failed to compile blob module";
          if (!compileError.empty()) {
            msg += ": " + compileError;
          }
          RejectHttpDynamicWaiters(iso, ctx, d->registryKey,
                                   v8::Exception::Error(tns::ToV8String(iso, msg)));
          delete d;
          return;
        }

        if (mod->GetStatus() == v8::Module::kUninstantiated &&
            !mod->InstantiateModule(ctx, &ResolveModuleCallback).FromMaybe(false)) {
          RemoveModuleFromRegistry(iso, d->registryKey);
          RejectHttpDynamicWaiters(
              iso, ctx, d->registryKey,
              v8::Exception::Error(tns::ToV8String(iso, "Failed to instantiate blob module")));
          delete d;
          return;
        }

        if (IsModuleEvaluationInProgress(mod->GetStatus())) {
          TNS_DEBUG(Esm, "[dyn-import][blob] waiting on existing evaluation for %s status=%s",
                    d->registryKey.c_str(), ModuleStatusToString(mod->GetStatus()));
          delete d;
          return;
        }

        if (mod->GetStatus() != v8::Module::kEvaluated) {
          v8::Local<v8::Value> evalResult;
          if (!mod->Evaluate(ctx).ToLocal(&evalResult)) {
            RemoveModuleFromRegistry(iso, d->registryKey);
            RejectHttpDynamicWaiters(
                iso, ctx, d->registryKey,
                v8::Exception::Error(tns::ToV8String(iso, "Failed to evaluate blob module")));
            delete d;
            return;
          }

          if (!evalResult.IsEmpty() && evalResult->IsPromise()) {
            struct BlobEvalData {
              std::string registryKey;
              v8::Global<v8::Context> ctx;
              v8::Global<v8::Module> mod;
            };

            auto* evalData = new BlobEvalData{
                d->registryKey,
                v8::Global<v8::Context>(iso, ctx),
                v8::Global<v8::Module>(iso, mod),
            };

            auto onEvalFulfilled = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
              v8::Isolate* iso = info.GetIsolate();
              v8::HandleScope hs(iso);
              if (!info.Data()->IsExternal()) return;
              auto* d = static_cast<BlobEvalData*>(
                  info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
              v8::Local<v8::Context> ctx = d->ctx.Get(iso);
              v8::Local<v8::Module> mod = d->mod.Get(iso);
              ResolveHttpDynamicWaiters(iso, ctx, d->registryKey, mod);
              delete d;
            };

            auto onEvalRejected = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
              v8::Isolate* iso = info.GetIsolate();
              v8::HandleScope hs(iso);
              if (!info.Data()->IsExternal()) return;
              auto* d = static_cast<BlobEvalData*>(
                  info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
              v8::Local<v8::Context> ctx = d->ctx.Get(iso);
              v8::Local<v8::Value> reason =
                  info.Length() > 0
                      ? info[0]
                      : v8::Exception::Error(tns::ToV8String(iso, "Blob module evaluation failed"));
              RemoveModuleFromRegistry(iso, d->registryKey);
              RejectHttpDynamicWaiters(iso, ctx, d->registryKey, reason);
              delete d;
            };

            v8::Local<v8::Promise> evalPromise = evalResult.As<v8::Promise>();
            v8::Local<v8::Function> onEvalFulfilledFn =
                v8::Function::New(
                    ctx, onEvalFulfilled,
                    v8::External::New(iso, evalData, v8::kExternalPointerTypeTagDefault))
                    .ToLocalChecked();
            v8::Local<v8::Function> onEvalRejectedFn =
                v8::Function::New(
                    ctx, onEvalRejected,
                    v8::External::New(iso, evalData, v8::kExternalPointerTypeTagDefault))
                    .ToLocalChecked();
            evalPromise->Then(ctx, onEvalFulfilledFn, onEvalRejectedFn)
                .FromMaybe(v8::Local<v8::Promise>());
            delete d;
            return;
          }
        }

        ResolveHttpDynamicWaiters(iso, ctx, d->registryKey, mod);
        delete d;
      };

      // Error callback
      auto onRejected = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
        v8::Isolate* iso = info.GetIsolate();
        v8::HandleScope hs(iso);
        if (!info.Data()->IsExternal()) return;
        auto* d = static_cast<BlobImportData*>(
            info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
        v8::Local<v8::Context> ctx = d->ctx.Get(iso);
        v8::Local<v8::Value> reason =
            info.Length() > 0 ? info[0]
                              : v8::Exception::Error(tns::ToV8String(iso, "Blob text() failed"));
        RejectHttpDynamicWaiters(iso, ctx, d->registryKey, reason);
        delete d;
      };

      v8::Local<v8::Function> onFulfilledFn =
          v8::Function::New(context, onFulfilled,
                            v8::External::New(isolate, data, v8::kExternalPointerTypeTagDefault))
              .ToLocalChecked();
      v8::Local<v8::Function> onRejectedFn =
          v8::Function::New(context, onRejected,
                            v8::External::New(isolate, data, v8::kExternalPointerTypeTagDefault))
              .ToLocalChecked();

      textPromise->Then(context, onFulfilledFn, onRejectedFn).FromMaybe(v8::Local<v8::Promise>());

      return scope.Escape(resolver->GetPromise());
    }

    // If spec is an HTTP(S) URL, try HTTP fetch+compile directly
    // Security: HttpFetchModule gates remote module access centrally.
    if (resolution.kind == ModuleResolution::Kind::kHttp) {
      TNS_DEBUG(Esm, "[dyn-import][http-loader] trying URL %s", normalizedSpec.c_str());
      std::string key = CanonicalizeNormalizedHttpUrlKey(normalizedSpec);
      // Volatile pattern check: if the URL matches any configured volatile
      // pattern, evict the registered module so every import requests it
      // again (through the HTTP cache, which the server's headers govern).
      // The pattern list is policy and is supplied exclusively by the dev client via
      // ns:module `configureLoader({ volatilePatterns })` — the runtime
      // carries no framework or server URL vocabulary of its own. (Framework
      // strategies ship their own endpoints, e.g. Angular's `/@ng/component`
      // whose per-save `t` param would otherwise accumulate one stale
      // registry entry per save.)
      if (loader::IsVolatileModuleUrl(isolate, normalizedSpec) &&
          loader::IsModuleRegistered(isolate, key)) {
        TNS_DEBUG(Esm, "[dyn-import][http-cache] drop volatile %s", key.c_str());
        RemoveModuleFromRegistry(isolate, key);
      }
      // Coalesce concurrent dynamic imports for the same HTTP key
      auto inflight = modulesInFlight.find(key) != modulesInFlight.end();
      if (inflight) {
        TNS_DEBUG(Esm, "[dyn-import][http] coalesce in-flight %s", key.c_str());
        httpDynamicWaiters[key].emplace_back(isolate, resolver);
        return scope.Escape(resolver->GetPromise());
      }
      // If module was already compiled, resolve immediately
      {
        v8::Local<v8::Module> existing = loader::FindRegisteredModule(isolate, key);
        if (!existing.IsEmpty()) {
          // Verifies that an invalidation really did drop the entry.
          TNS_DEBUG(Registry, "dyn-cache HIT %s status=%s", key.c_str(),
                    ModuleStatusToString(existing->GetStatus()));
          if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
            TNS_DEBUG(Esm, "[dyn-import][http-cache] hit %s", key.c_str());
            TNS_DEBUG(Esm, "  ↳ status=%s", ModuleStatusToString(existing->GetStatus()));
          }
          v8::Module::Status st = existing->GetStatus();
          if (st == v8::Module::kErrored) {
            // Stale/broken entry; drop and refetch
            TNS_DEBUG(Esm, "[dyn-import][http-cache] dropping errored module for %s", key.c_str());
            RemoveModuleFromRegistry(isolate, key);
            // fall through to fetch/compile path below
          } else if (IsModuleEvaluationInProgress(st)) {
            if (QueueHttpDynamicWaiterIfInFlight(isolate, key, existing, resolver)) {
              return scope.Escape(resolver->GetPromise());
            }

            TNS_DEBUG(Esm, "[dyn-import][http-cache] avoiding re-entrant Evaluate for %s status=%s",
                      key.c_str(), ModuleStatusToString(st));
            resolver->Resolve(context, existing->GetModuleNamespace()).FromMaybe(false);
            return scope.Escape(resolver->GetPromise());
          } else {
            // Ensure dynamic import semantics: resolve only after evaluation
            if (st != v8::Module::kEvaluated) {
              // mark in-flight while we evaluate
              modulesInFlight.insert(key);
              TNS_DEBUG(Esm, "[dyn-import][http-cache] awaiting evaluation %s", key.c_str());
              httpDynamicWaiters[key].emplace_back(isolate, resolver);
              if (st == v8::Module::kUninstantiated) {
                v8::TryCatch tcInstantiate(isolate);
                if (!existing->InstantiateModule(context, &ResolveModuleCallback)
                         .FromMaybe(false)) {
                  RemoveModuleFromRegistry(isolate, key);
                  RejectHttpDynamicWaiters(
                      isolate, context, key,
                      BuildModuleFailureReason(isolate, tcInstantiate,
                                               "Instantiation failed (http-cache hit)", key));
                  return scope.Escape(resolver->GetPromise());
                }
              }

              if (IsModuleEvaluationInProgress(existing->GetStatus())) {
                return scope.Escape(resolver->GetPromise());
              }

              // Trigger evaluation. If TLA returns a Promise, attach then-handlers to resolve
              // waiters upon settle.
              v8::Local<v8::Value> evalResult;
              {
                v8::TryCatch tcEvaluate(isolate);
                if (!existing->Evaluate(context).ToLocal(&evalResult)) {
                  // Failed evaluation: reject all waiters and drop entry
                  RemoveModuleFromRegistry(isolate, key);
                  RejectHttpDynamicWaiters(
                      isolate, context, key,
                      BuildModuleFailureReason(isolate, tcEvaluate,
                                               "Evaluation failed (http-cache hit)", key));
                  return scope.Escape(resolver->GetPromise());
                }
              }
              // If Evaluate returned a Promise (top-level await), wait until it settles before
              // resolving waiters.
              if (!evalResult.IsEmpty() && evalResult->IsPromise()) {
                v8::Local<v8::Promise> p = evalResult.As<v8::Promise>();
                struct EvalWaitData {
                  std::string key;
                  v8::Global<v8::Context> ctx;
                  v8::Global<v8::Module> mod;
                };
                auto* data = new EvalWaitData{key, v8::Global<v8::Context>(isolate, context),
                                              v8::Global<v8::Module>(isolate, existing)};
                auto onFulfilled = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
                  v8::Isolate* iso = info.GetIsolate();
                  v8::HandleScope hs(iso);
                  if (!info.Data()->IsExternal()) return;
                  auto* d = static_cast<EvalWaitData*>(
                      info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
                  v8::Local<v8::Context> ctx = d->ctx.Get(iso);
                  std::string keyLocal = d->key;
                  v8::Local<v8::Module> modLocal = d->mod.Get(iso);
                  ResolveHttpDynamicWaiters(iso, ctx, keyLocal, modLocal);
                  delete d;
                };
                auto onRejected = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
                  v8::Isolate* iso = info.GetIsolate();
                  v8::HandleScope hs(iso);
                  if (!info.Data()->IsExternal()) return;
                  auto* d = static_cast<EvalWaitData*>(
                      info.Data().As<v8::External>()->Value(v8::kExternalPointerTypeTagDefault));
                  v8::Local<v8::Context> ctx = d->ctx.Get(iso);
                  std::string keyLocal = d->key;
                  v8::Local<v8::Value> reason =
                      (info.Length() > 0) ? info[0]
                                          : v8::Exception::Error(tns::ToV8String(
                                                iso, "Evaluation failed (http-cache TLA)"));
                  if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
                    v8::String::Utf8Value r(iso, reason);
                    if (*r) {
                      TNS_DEBUG(Esm, "[dyn-import][http-cache][tla] rejected: %s", *r);
                    }
                  }
                  RejectHttpDynamicWaiters(iso, ctx, keyLocal, reason);
                  delete d;
                };
                v8::Local<v8::FunctionTemplate> thenFulfillTpl = v8::FunctionTemplate::New(
                    isolate, onFulfilled,
                    v8::External::New(isolate, data, v8::kExternalPointerTypeTagDefault));
                v8::Local<v8::Function> thenFulfill =
                    thenFulfillTpl->GetFunction(context).ToLocalChecked();
                v8::Local<v8::FunctionTemplate> thenRejectTpl = v8::FunctionTemplate::New(
                    isolate, onRejected,
                    v8::External::New(isolate, data, v8::kExternalPointerTypeTagDefault));
                v8::Local<v8::Function> thenReject =
                    thenRejectTpl->GetFunction(context).ToLocalChecked();
                p->Then(context, thenFulfill, thenReject).ToLocalChecked();
                return scope.Escape(resolver->GetPromise());
              }
              // Successful sync evaluation path: resolve waiters now.
              ResolveHttpDynamicWaiters(isolate, context, key, existing);
              return scope.Escape(resolver->GetPromise());
            }
            // Always resolve with namespace for cached modules; JS side will read default
            resolver->Resolve(context, existing->GetModuleNamespace()).FromMaybe(false);
            return scope.Escape(resolver->GetPromise());
          }
        }
      }
      // mark in-flight before starting the async graph load
      modulesInFlight.insert(key);
      httpDynamicWaiters[key].emplace_back(isolate, resolver);
      // Confirms that after an invalidation the next dynamic import does NOT
      // reuse the cache and DOES go to the network.
      TNS_DEBUG(Registry, "dyn-cache FRESH-FETCH %s", key.c_str());
      // Async pipeline: fetch + compile the transitive closure off the JS
      // thread's critical path, then instantiate/evaluate and settle the
      // queued waiters from the walk's completion. The promise returns to JS
      // immediately — no synchronous fetch, no runloop pump.
      const std::string requestUrl = normalizedSpec;
      StartModuleGraphLoad(
          isolate, context, ModuleGraphRoot::HttpUrl(requestUrl), /*fetchDeadline=*/std::nullopt,
          [key, requestUrl, isolate](bool ok, const std::string& errorMessage,
                                     v8::Local<v8::Context> completionContext) {
            // JS thread; isolate entered and context scoped by the pipeline.
            v8::Isolate* iso = isolate;
            if (!ok) {
              RejectHttpDynamicWaiters(
                  iso, completionContext, key,
                  v8::Exception::Error(tns::ToV8String(iso, errorMessage.c_str())));
              return;
            }
            FinishHttpDynamicImport(iso, completionContext, key, requestUrl);
          });
      return scope.Escape(resolver->GetPromise());
    }

    // A file module. Discovery pre-pass, the same one the static path runs: it
    // loads modules of kStreamingCompileThresholdBytes or more off-thread, and
    // reaches the HTTP edges a local graph can have, which would otherwise
    // meet the resolver cold and fetch serially. A graph of small local files
    // settles inside this call, and the import is linked and evaluated before
    // it returns; otherwise that happens on the event loop once the walk ends.
    ModuleGraphRoot root;
    root.path = resolution.path;
    root.key = resolution.key;
    root.query = resolution.query;
    const uint64_t importId = moduleState->nextFileDynamicImportId++;
    moduleState->fileDynamicImports[importId].Reset(isolate, resolver);
    StartModuleGraphLoad(
        isolate, context, root,
        std::chrono::steady_clock::now() +
            std::chrono::duration_cast<std::chrono::steady_clock::duration>(
                std::chrono::duration<double>(tns::kModuleEvaluateDeadlineSeconds)),
        [isolate, importId, resolution, normalizedSpec](bool ok, const std::string& errorMessage,
                                                        v8::Local<v8::Context> completionContext) {
          auto* state = ModuleLoaderStateFor(isolate);
          if (state == nullptr) {
            return;
          }
          auto pending = state->fileDynamicImports.find(importId);
          if (pending == state->fileDynamicImports.end()) {
            return;
          }
          v8::HandleScope handleScope(isolate);
          v8::Local<v8::Promise::Resolver> pendingResolver = pending->second.Get(isolate);
          state->fileDynamicImports.erase(pending);
          if (!ok) {
            pendingResolver
                ->Reject(completionContext,
                         v8::Exception::Error(tns::ToV8String(isolate, errorMessage)))
                .FromMaybe(false);
            return;
          }
          SettleFileDynamicImport(isolate, completionContext, resolution, pendingResolver,
                                  normalizedSpec);
        });
  } catch (NativeScriptException& ex) {
    TNS_DEBUG(Esm, "[dyn-import] ✗ native failed %s", [specStr UTF8String]);
    // The failure is delivered through the returned promise, so it must not
    // also be left pending on the isolate: a pending exception makes the Reject
    // below fail, which is what the old .Check() aborted on. The TryCatch keeps
    // ReThrowToV8's exception in hand just long enough to reject with it.
    v8::Local<v8::Value> reason;
    {
      v8::TryCatch nativeTc(isolate);
      ex.ReThrowToV8(isolate);
      reason = nativeTc.HasCaught()
                   ? nativeTc.Exception()
                   : v8::Exception::Error(tns::ToV8String(
                         isolate, "Native error during dynamic import: " + ex.getMessage()));
      nativeTc.Reset();
    }
    resolver->Reject(context, reason).FromMaybe(false);
  } catch (nativescript::common::JsError& ex) {
    TNS_DEBUG(Esm, "[dyn-import] ✗ native failed %s", [specStr UTF8String]);
    RejectWithJsError(isolate, context, resolver, ex);
  } catch (nativescript::common::Terminated& ex) {
    RejectWithTerminated(isolate, context, resolver, ex);
  }

  return scope.Escape(resolver->GetPromise());
}

// ─────────────────────────────────────────────────────────────
// The `ns:module` dev surface
//
// The runtime's dev surface is deliberately small: it exposes
// *mechanism* only (resolution config, registry eviction, registry
// introspection). All HMR *policy* — boot orchestration,
// `import.meta.hot`, full reload, CSS apply, WebSocket protocol, worker
// teardown — lives in the JS dev client (`@nativescript/vite`).
// The surface is reachable exclusively through the `ns:module` builtin
// module (require / static import / import()); there is no global.

namespace {

// Sets the function name on the v8 Function for nicer stack traces and
// attaches it as a member of the `ns:module` binding object.
void InstallDevFunction(v8::Isolate* isolate, v8::Local<v8::Context> context,
                        v8::Local<v8::Object> target, const char* name,
                        v8::FunctionCallback callback) {
  v8::Local<v8::FunctionTemplate> fnTpl = v8::FunctionTemplate::New(isolate, callback);
  v8::Local<v8::Function> fn = fnTpl->GetFunction(context).ToLocalChecked();
  fn->SetName(tns::ToV8String(isolate, name));
  target->CreateDataProperty(context, tns::ToV8String(isolate, name), fn).Check();
}

// The only sections configureLoader understands. An unlisted key is a typo the
// caller hears about rather than a setting that silently does nothing.
constexpr const char* kLoaderConfigKeys[] = {"importMap", "volatilePatterns", "canonicalization"};

void ConfigureLoaderCallback(const v8::FunctionCallbackInfo<v8::Value>& info) {
  v8::Isolate* isolate = info.GetIsolate();
  v8::HandleScope scope(isolate);
  v8::Local<v8::Context> ctx = isolate->GetCurrentContext();

  auto throwTypeError = [&](const std::string& message) {
    isolate->ThrowException(v8::Exception::TypeError(tns::ToV8String(isolate, message)));
  };

  if (info.Length() < 1 || !info[0]->IsObject()) {
    throwTypeError("configureLoader expects a config object");
    return;
  }

  v8::Local<v8::Object> config = info[0].As<v8::Object>();

  // ── Validation phase ──────────────────────────────────────────────────────
  // Nothing below mutates the vocabulary. The whole config is checked first so
  // a rejected call leaves every section exactly as it was — the atomicity the
  // import map alone used to have, now covering the entire call.

  // Unknown top-level keys.
  v8::Local<v8::Array> configKeys;
  if (!config
           ->GetOwnPropertyNames(ctx, v8::PropertyFilter::ONLY_ENUMERABLE,
                                 v8::KeyConversionMode::kConvertToString)
           .ToLocal(&configKeys)) {
    return;  // pending exception
  }
  for (uint32_t i = 0; i < configKeys->Length(); i++) {
    v8::Local<v8::Value> keyVal;
    if (!configKeys->Get(ctx, i).ToLocal(&keyVal)) {
      return;
    }
    std::string key = tns::ToString(isolate, keyVal);
    bool known = false;
    for (const char* candidate : kLoaderConfigKeys) {
      if (key == candidate) {
        known = true;
        break;
      }
    }
    if (!known) {
      throwTypeError("configureLoader: unknown option '" + key + "'");
      return;
    }
  }

  // Reads `obj[key]` as an array of strings into `out`. `label` names the
  // section in any error. Returns false with an exception pending on a type
  // failure; `present` distinguishes "absent" from "present and valid".
  auto readStringArray = [&](v8::Local<v8::Object> obj, const char* key, const std::string& label,
                             std::vector<std::string>& out, bool* present) -> bool {
    *present = false;
    v8::Local<v8::Value> val;
    if (!obj->Get(ctx, tns::ToV8String(isolate, key)).ToLocal(&val)) {
      return false;
    }
    if (val->IsUndefined()) {
      return true;
    }
    if (!val->IsArray()) {
      throwTypeError("configureLoader: " + label + " must be an array of strings");
      return false;
    }
    v8::Local<v8::Array> arr = val.As<v8::Array>();
    for (uint32_t i = 0; i < arr->Length(); i++) {
      v8::Local<v8::Value> elem;
      if (!arr->Get(ctx, i).ToLocal(&elem)) {
        return false;
      }
      if (!elem->IsString()) {
        throwTypeError("configureLoader: " + label + "[" + std::to_string(i) +
                       "] must be a string");
        return false;
      }
      out.push_back(tns::ToString(isolate, elem));
    }
    *present = true;
    return true;
  };

  // importMap: an object or a JSON string. Parsed here, installed below.
  loader::ParsedImportMap parsedMap;
  bool haveImportMap = false;
  size_t importMapBytes = 0;
  v8::Local<v8::Value> importMapVal;
  if (!config->Get(ctx, tns::ToV8String(isolate, "importMap")).ToLocal(&importMapVal)) {
    return;
  }
  if (!importMapVal->IsUndefined()) {
    std::string jsonStr;
    if (importMapVal->IsString()) {
      jsonStr = tns::ToString(isolate, importMapVal);
    } else if (importMapVal->IsObject()) {
      // v8::JSON::Stringify, not the global JSON.stringify: the loader must
      // read the map the caller passed, and an app that has replaced or
      // patched the global would otherwise decide what the runtime resolves
      // through. The C++ entry point cannot be reached from JS at all.
      v8::Local<v8::String> serialized;
      v8::TryCatch stringifyTc(isolate);
      if (!v8::JSON::Stringify(ctx, importMapVal).ToLocal(&serialized)) {
        // A throwing `toJSON` or accessor on the caller's object is the
        // caller's error: it propagates as thrown rather than being reported
        // as a malformed import map.
        stringifyTc.ReThrow();
        return;
      }
      jsonStr = tns::ToString(isolate, serialized);
    }
    if (jsonStr.empty()) {
      throwTypeError("configureLoader: importMap must be an object or a JSON string");
      return;
    }
    std::string importMapError;
    if (!loader::ParseImportMap(isolate, jsonStr, &parsedMap, &importMapError)) {
      // The previous map is still installed: a rejected update changes
      // nothing, so a typo cannot empty a live session's vocabulary.
      throwTypeError("configureLoader: " + importMapError);
      return;
    }
    haveImportMap = true;
    importMapBytes = jsonStr.size();
  }

  // volatilePatterns: array of strings. Presence of the array decides, not its
  // contents — an empty one is explicit policy meaning "nothing is volatile any
  // more", the same rule canonicalization follows, and the only reading under
  // which a present section replaces its state wholesale.
  std::vector<std::string> patterns;
  bool havePatterns = false;
  if (!readStringArray(config, "volatilePatterns", "volatilePatterns", patterns, &havePatterns)) {
    return;
  }

  // canonicalization: { stripParams, forPathPrefixes, preserveQueryFor } — the
  // URL vocabulary CanonicalizeHttpUrlKey applies (see its doc block). Presence
  // of the object marks the vocabulary as configured, replacing the built-in
  // fallback entirely (empty arrays are honored as explicit policy).
  CanonicalizationConfig canon;
  bool haveCanon = false;
  v8::Local<v8::Value> canonVal;
  if (!config->Get(ctx, tns::ToV8String(isolate, "canonicalization")).ToLocal(&canonVal)) {
    return;
  }
  if (!canonVal->IsUndefined()) {
    if (!canonVal->IsObject()) {
      throwTypeError("configureLoader: canonicalization must be an object");
      return;
    }
    v8::Local<v8::Object> canonObj = canonVal.As<v8::Object>();
    bool ignored = false;
    if (!readStringArray(canonObj, "stripParams", "canonicalization.stripParams", canon.stripParams,
                         &ignored) ||
        !readStringArray(canonObj, "forPathPrefixes", "canonicalization.forPathPrefixes",
                         canon.devPathPrefixes, &ignored) ||
        !readStringArray(canonObj, "preserveQueryFor", "canonicalization.preserveQueryFor",
                         canon.preserveQueryPrefixes, &ignored)) {
      return;
    }
    haveCanon = true;
  }

  // ── Apply phase ───────────────────────────────────────────────────────────
  // Everything validated; from here nothing can fail on the caller's input.

  if (haveImportMap) {
    std::string installError;
    if (!loader::InstallImportMap(isolate, std::move(parsedMap), &installError)) {
      throwTypeError("configureLoader: " + installError);
      return;
    }
    TNS_DEBUG(Esm, "[ns:module configureLoader] import map set (%zu bytes)", importMapBytes);
  }

  if (havePatterns) {
    TNS_DEBUG(Esm, "[ns:module configureLoader] %zu volatile patterns set", patterns.size());
    loader::SetVolatilePatterns(isolate, std::move(patterns));
  }

  if (haveCanon) {
    loader::SetCanonicalizationConfig(isolate, std::move(canon));
  }
}

void InvalidateModulesCallback(const v8::FunctionCallbackInfo<v8::Value>& info) {
  v8::Isolate* isolate = info.GetIsolate();
  v8::HandleScope scope(isolate);
  v8::Local<v8::Context> ctx = isolate->GetCurrentContext();

  if (info.Length() < 1 || !info[0]->IsArray()) {
    isolate->ThrowException(v8::Exception::TypeError(
        tns::ToV8String(isolate, "invalidateModules expects an array of URL strings")));
    return;
  }

  v8::Local<v8::Array> urlsArray = info[0].As<v8::Array>();
  std::vector<std::string> urls;
  urls.reserve(urlsArray->Length());
  for (uint32_t index = 0; index < urlsArray->Length(); index++) {
    v8::Local<v8::Value> value;
    if (!urlsArray->Get(ctx, index).ToLocal(&value)) {
      return;
    }
    if (!value->IsString()) {
      isolate->ThrowException(v8::Exception::TypeError(tns::ToV8String(
          isolate, "invalidateModules: urls[" + std::to_string(index) + "] must be a string")));
      return;
    }
    urls.push_back(tns::ToString(isolate, value));
  }

  // Permanent observability: surface every URL the runtime is asked to
  // drop, plus a sample of currently-loaded module registry keys so we
  // can correlate "asked to evict X" against "actually had X loaded as
  // Y" when canonicalization differs (e.g. http://localhost vs
  // file:// or http:// with port). Verbose-gated since per-event
  // chatter is only useful while debugging an eviction mismatch.
  if (tns::LogCategoryEnabled(tns::LogCategory::Registry)) {
    TNS_DEBUG(Registry, "invalidate called urls.count=%zu", urls.size());
    size_t shown = 0;
    for (const auto& u : urls) {
      if (shown >= 32) break;
      TNS_DEBUG(Registry, "invalidate url[%zu]=%s", shown, u.c_str());
      shown++;
    }
    if (urls.size() > shown) {
      TNS_DEBUG(Registry, "invalidate (hidden %zu more URL(s))", urls.size() - shown);
    }
  }

  tns::InvalidateModules(isolate, ctx, urls);
}

void GetLoadedModuleUrlsCallback(const v8::FunctionCallbackInfo<v8::Value>& info) {
  v8::Isolate* isolate = info.GetIsolate();
  v8::HandleScope scope(isolate);
  v8::Local<v8::Context> ctx = isolate->GetCurrentContext();

  std::vector<std::string> urls = loader::GetLoadedModuleUrls(isolate);
  v8::Local<v8::Array> result = v8::Array::New(isolate, static_cast<int>(urls.size()));

  for (uint32_t index = 0; index < urls.size(); index++) {
    result->Set(ctx, index, tns::ToV8String(isolate, urls[index].c_str())).FromMaybe(false);
  }

  info.GetReturnValue().Set(result);
}

void SetHttpCacheEnabledCallback(const v8::FunctionCallbackInfo<v8::Value>& info) {
  v8::Isolate* isolate = info.GetIsolate();
  if (info.Length() < 1 || !info[0]->IsBoolean()) {
    isolate->ThrowException(v8::Exception::TypeError(
        tns::ToV8String(isolate, "setHttpCacheEnabled expects a boolean")));
    return;
  }
  tns::SetModuleHttpCacheEnabled(info[0]->BooleanValue(isolate));
}

void ClearHttpCacheCallback(const v8::FunctionCallbackInfo<v8::Value>& info) {
  const tns::CacheOpResult cleared = tns::ClearModuleHttpCache();
  if (!cleared.ok) {
    v8::Isolate* isolate = info.GetIsolate();
    isolate->ThrowException(v8::Exception::Error(tns::ToV8String(isolate, cleared.error)));
  }
}

}  // namespace

bool BuildNsModuleBinding(v8::Local<v8::Context> context, v8::Local<v8::Object> binding) {
  v8::Isolate* isolate = v8::Isolate::GetCurrent();

  InstallDevFunction(isolate, context, binding, "configureLoader", ConfigureLoaderCallback);
  InstallDevFunction(isolate, context, binding, "invalidateModules", InvalidateModulesCallback);
  InstallDevFunction(isolate, context, binding, "getLoadedModuleUrls", GetLoadedModuleUrlsCallback);
  InstallDevFunction(isolate, context, binding, "setHttpCacheEnabled", SetHttpCacheEnabledCallback);
  InstallDevFunction(isolate, context, binding, "clearHttpCache", ClearHttpCacheCallback);

  if (!ModuleInternal::InstallCreateRequireBinding(context, binding)) {
    return false;
  }

  if (RuntimeConfig.IsDebug) {
    // Debug-only diagnostic: expose the HTTP canonical-key function to JS so
    // the test harness can pin its identity behavior across cache-busters
    // and dev-endpoint query normalization.
    auto canonicalizeCb = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
      v8::Isolate* iso = info.GetIsolate();
      if (info.Length() < 1 || !info[0]->IsString()) {
        iso->ThrowException(v8::Exception::TypeError(
            tns::ToV8String(iso, "canonicalizeHttpUrlKey expects a URL string")));
        return;
      }
      std::string key = CanonicalizeHttpUrlKey(tns::ToString(iso, info[0]));
      info.GetReturnValue().Set(tns::ToV8String(iso, key.c_str()));
    };
    v8::Local<v8::Function> fn;
    if (v8::Function::New(context, canonicalizeCb).ToLocal(&fn)) {
      fn->SetName(tns::ToV8String(isolate, "canonicalizeHttpUrlKey"));
      if (!binding
               ->CreateDataProperty(context, tns::ToV8String(isolate, "canonicalizeHttpUrlKey"), fn)
               .FromMaybe(false)) {
        return false;
      }
    }

    // Debug-only diagnostic: the release allowlist rule, which debug builds
    // never apply to fetches. `url` is spelled as the loader spells the URL it
    // fetches, and `entries` goes through the same loading as the
    // `security.remoteModuleAllowlist` config array.
    auto allowlistCb = [](const v8::FunctionCallbackInfo<v8::Value>& info) {
      v8::Isolate* iso = info.GetIsolate();
      v8::Local<v8::Context> ctx = iso->GetCurrentContext();
      @autoreleasepool {
        NSMutableArray* entries = [NSMutableArray array];
        bool valid = info.Length() >= 2 && info[0]->IsString() && info[1]->IsArray();
        if (valid) {
          v8::Local<v8::Array> list = info[1].As<v8::Array>();
          for (uint32_t i = 0; valid && i < list->Length(); i++) {
            v8::Local<v8::Value> item;
            if (!list->Get(ctx, i).ToLocal(&item)) {
              return;  // the element getter threw
            }
            valid = item->IsString();
            if (valid) {
              [entries addObject:tns::ToNSString(iso, item)];
            }
          }
        }
        if (!valid) {
          iso->ThrowException(v8::Exception::TypeError(tns::ToV8String(
              iso, "remoteUrlMatchesAllowlist expects a URL string and an array of strings")));
          return;
        }
        const std::string raw = tns::ToString(iso, info[0]);
        const std::string url = NormalizeHttpModuleUrl(raw);
        info.GetReturnValue().Set(RemoteUrlAllowedByAllowlist(
            url.empty() ? raw : url, RemoteModuleAllowlistFromConfig(entries)));
      }
    };
    v8::Local<v8::Function> allowlistFn;
    if (v8::Function::New(context, allowlistCb).ToLocal(&allowlistFn)) {
      allowlistFn->SetName(tns::ToV8String(isolate, "remoteUrlMatchesAllowlist"));
      if (!binding
               ->CreateDataProperty(context, tns::ToV8String(isolate, "remoteUrlMatchesAllowlist"),
                                    allowlistFn)
               .FromMaybe(false)) {
        return false;
      }
    }
  }

  return true;
}

}  // namespace tns
