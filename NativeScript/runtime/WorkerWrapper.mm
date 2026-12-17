#include <Foundation/Foundation.h>
#include "Caches.h"
#include "Constants.h"
#include "DataWrapper.h"
#include "ErrorEvents.h"
#include "Helpers.h"
#include "ModuleUrl.h"
#include "ObjectManager.h"
#include "Runtime.h"
#include "RuntimeConfig.h"
#include "Worker.h"
#include "inspector/JsV8InspectorClient.h"
#include "inspector/WorkerInspectorClient.h"
#include "ns/loader/LoaderState.h"

using namespace v8;

namespace tns {

static NSOperationQueue* workers_ = nil;

__attribute__((constructor)) void staticInitMethod() {
  workers_ = [[NSOperationQueue alloc] init];
  workers_.maxConcurrentOperationCount = 100;
}

// Posts to the target runtime's internal lane from the worker thread. When
// async is false, blocks until the entry ran - or until it is destroyed
// unrun by a shutdown that raced the post, which must release the waiter too.
static void PostToLoop(const std::shared_ptr<EventLoop>& loop, std::function<void()> fn,
                       bool async) {
  if (async) {
    loop->PostInternal(std::move(fn));
    return;
  }
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  // signals when the LAST reference dies: after fn ran, or when Shutdown
  // clears the queue and destroys the entry without running it
  std::shared_ptr<void> completion(nullptr, [done](void*) { dispatch_semaphore_signal(done); });
  bool posted = loop->PostInternal([fn = std::move(fn), completion]() { fn(); });
  completion.reset();
  if (posted) {
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  }
}

// The `name` and `message` the parent rebuilds the worker's error from. They
// stay UTF-16 on the way, so both arrive exactly as thrown, embedded NULs and
// unpaired surrogates included.
struct ThrownErrorText {
  std::u16string name = u"Error";
  std::u16string message;
};

static std::u16string ToUtf16(Isolate* isolate, Local<v8::String> value) {
  std::u16string result(value->Length(), u'\0');
  value->WriteV2(isolate, 0, value->Length(), reinterpret_cast<uint16_t*>(result.data()));
  return result;
}

static Local<v8::String> FromUtf16(Isolate* isolate, const std::u16string& value) {
  return v8::String::NewFromTwoByte(isolate, reinterpret_cast<const uint16_t*>(value.data()),
                                    v8::NewStringType::kNormal, static_cast<int>(value.size()))
      .ToLocalChecked();
}

// Reads the text off the value the worker threw. An object's `name` and
// `message` are taken when they are strings, so an Error or a DOMException
// keeps both; anything else becomes an Error whose message is the value's
// string form. Either property may be a getter, and one that throws leaves the
// default in place.
static ThrownErrorText DescribeThrownValue(Isolate* isolate, Local<Context> context,
                                           Local<Value> thrown) {
  HandleScope handleScope(isolate);
  TryCatch tc(isolate);
  ThrownErrorText text;
  Local<v8::String> detail;
  if (thrown->ToDetailString(context).ToLocal(&detail)) {
    text.message = ToUtf16(isolate, detail);
  }
  if (!thrown->IsObject() || thrown->IsFunction()) {
    return text;
  }
  Local<Object> object = thrown.As<Object>();
  Local<Value> value;
  if (object->Get(context, tns::ToV8String(isolate, "name")).ToLocal(&value) && value->IsString()) {
    text.name = ToUtf16(isolate, value.As<v8::String>());
  }
  if (object->Get(context, tns::ToV8String(isolate, "message")).ToLocal(&value) &&
      value->IsString()) {
    text.message = ToUtf16(isolate, value.As<v8::String>());
  }
  return text;
}

WorkerWrapper::WorkerWrapper(
    v8::Isolate* mainIsolate,
    std::function<void(v8::Isolate*, v8::Local<v8::Object> thiz, std::shared_ptr<worker::Message>)>
        onMessage)
    : mainIsolate_(mainIsolate),
      workerIsolate_(nullptr),
      isRunning_(false),
      isClosing_(false),
      isTerminating_(false),
      isDisposed_(false),
      holders_(Holders::Parent),
      messagesEnabled_(false),
      onMessage_(onMessage),
      mainLoop_(Runtime::GetRuntime(mainIsolate)->GetEventLoop()),
      workerId_(nextId_.fetch_add(1, std::memory_order_relaxed) + 1),
      selfRef_(std::make_shared<std::atomic<WorkerWrapper*>>(this)) {}

WorkerWrapper::~WorkerWrapper() { this->selfRef_->store(nullptr, std::memory_order_release); }

const WrapperType WorkerWrapper::Type() { return WrapperType::Worker; }

const int WorkerWrapper::Id() { return this->workerId_; }

const bool WorkerWrapper::IsRunning() { return this->isRunning_; }

const bool WorkerWrapper::IsClosing() { return this->isClosing_; }

const bool WorkerWrapper::IsTerminating() { return this->isTerminating_; }

const int WorkerWrapper::WorkerId() { return this->workerId_; }

void WorkerWrapper::PublishIsolate(Isolate* isolate) {
  std::lock_guard<std::mutex> lock(this->workerIsolateMutex_);
  this->workerIsolate_ = isolate;
}

void WorkerWrapper::PostMessage(std::shared_ptr<worker::Message> message) {
  if (!this->isTerminating_ && !this->isClosing_) {
    this->queue_.Push(message);
  }
}

void WorkerWrapper::Start(std::shared_ptr<Persistent<Value>> poWorker, std::function<void()> func,
                          std::optional<int> qualityOfService) {
  this->poWorker_ = poWorker;
  // Set before the operation is queued: a worker that terminates inside its
  // entry script clears this flag from its own thread, and a store made after
  // queueing could land on top of that.
  this->isRunning_ = true;
  // Also before queueing: the operation's last act is to let go of the wrapper.
  this->holders_.store(Holders::Both, std::memory_order_release);

  NSBlockOperation* op = [NSBlockOperation blockOperationWithBlock:^{
    this->BackgroundLooper(func);
  }];

  if (qualityOfService.has_value()) {
    op.qualityOfService = static_cast<NSQualityOfService>(*qualityOfService);
  }

  [workers_ addOperation:op];
}

void WorkerWrapper::RootWorkerObject() {
  if (this->workerObjectRooted_ || this->poWorker_ == nullptr || this->poWorker_->IsEmpty() ||
      !this->poWorker_->IsWeak()) {
    return;
  }
  this->weakCallbackState_ = this->poWorker_->ClearWeak<ObjectWeakCallbackState>();
  this->workerObjectRooted_ = true;
}

void WorkerWrapper::UnrootWorkerObject() {
  if (!this->workerObjectRooted_) {
    return;
  }
  this->workerObjectRooted_ = false;
  ObjectWeakCallbackState* state = this->weakCallbackState_;
  this->weakCallbackState_ = nullptr;
  if (state == nullptr || this->poWorker_ == nullptr || this->poWorker_->IsEmpty()) {
    return;
  }
  this->poWorker_->SetWeak(state, ObjectManager::FinalizerCallback,
                           v8::WeakCallbackType::kFinalizer);
}

void WorkerWrapper::EndWrapperLifetime() {
  // The dispatch below runs listeners, and a listener may shut the runtime
  // down, whose teardown deletes this wrapper. Everything the dispatch needs is
  // read first, and the liveness token says afterwards whether `this` is still
  // there to unroot.
  Isolate* isolate = this->mainIsolate_;
  std::shared_ptr<std::atomic<WorkerWrapper*>> selfRef = this->selfRef_;
  Local<Value> worker = this->poWorker_ != nullptr ? this->poWorker_->Get(isolate) : Local<Value>();
  if (!worker.IsEmpty() && worker->IsObject()) {
    TryCatch tc(isolate);
    Worker::EmitEnded(isolate, worker.As<Object>());
    if (tc.HasCaught()) {
      Local<Value> error = tc.Exception();
      Log(@"%s", tns::ToString(isolate, error).c_str());
      isolate->ThrowException(error);
    }
  }
  if (selfRef->load(std::memory_order_acquire) == nullptr) {
    // Deleted during the dispatch; that teardown released the Worker object.
    return;
  }
  this->UnrootWorkerObject();
}

void WorkerWrapper::DrainPendingTasks() {
  // The drain source is armed (and can be signaled by a main-thread
  // PostMessage) before the worker's runtime exists, and the entry's module
  // graph load pumps this runloop while waiting on fetches. A fire that
  // arrives before the isolate is published has nothing to lock (a null
  // isolate crashes v8::Locker::Initialize); one that arrives during the entry
  // locks and then leaves at the messagesEnabled_ gate below, since the queue
  // is only enabled once the entry has finished evaluating. Either way the
  // messages stay queued for the explicit DrainPendingTasks() call after the
  // startup function returns.
  if (this->workerIsolate_ == nullptr) {
    return;
  }
  v8::Locker locker(this->workerIsolate_);
  Isolate::Scope isolate_scope(this->workerIsolate_);
  HandleScope handle_scope(this->workerIsolate_);

  // WHATWG parity: the implicit port's message queue starts disabled and is
  // enabled by Worker.mm once the entry script has finished evaluating
  // (including after a pending top-level await settles). Until then messages
  // stay buffered here; afterwards every message dispatches whether or not a
  // handler exists — a handler installed later misses earlier messages,
  // exactly as on the web.
  if (!this->messagesEnabled_.load(std::memory_order_acquire)) {
    return;
  }

  // Messages dispatch on the EventTarget backing the global scope's listener
  // methods rather than on globalThis, so app code replacing
  // globalThis.dispatchEvent cannot intercept delivery.
  auto cache = Caches::Get(this->workerIsolate_);
  if (cache->GlobalEventTarget == nullptr) {
    return;
  }
  Local<Object> globalTarget = cache->GlobalEventTarget->Get(this->workerIsolate_);
  if (globalTarget.IsEmpty()) {
    return;
  }

  std::vector<std::shared_ptr<worker::Message>> messages = this->queue_.PopAll();

  for (std::shared_ptr<worker::Message> message : messages) {
    if (this->isTerminating_ || this->isClosing_) {
      break;
    }
    TryCatch tc(this->workerIsolate_);
    this->onMessage_(this->workerIsolate_, globalTarget, message);

    if (tc.HasCaught()) {
      this->CallOnErrorHandlers(this->workerIsolate_, tc);
    }
  }

  if (this->isClosing_) {
    bool wasTerminating = this->isTerminating_.exchange(true);
    if (!wasTerminating) {
      this->queue_.Terminate();
      this->isRunning_ = false;
    }
  }
}

// Hands the parent isolate the end-of-worker notification: the `nsworkerended`
// dispatch and the unroot that makes the Worker object collectable again.
// Takes only primitives plus the liveness token, because the wrapper it acts on
// may already be gone by the time the parent's loop gets here -- and, when the
// parent is shutting down, the post is dropped and the parent's teardown
// cascade owns disposal instead.
static void PostThreadEndedNotification(Isolate* mainIsolate, std::weak_ptr<EventLoop> mainLoop,
                                        std::shared_ptr<std::atomic<WorkerWrapper*>> selfRef) {
  std::shared_ptr<EventLoop> loop = mainLoop.lock();
  if (loop == nullptr) {
    return;
  }
  PostToLoop(
      loop,
      [mainIsolate, selfRef]() {
        v8::Locker locker(mainIsolate);
        Isolate::Scope isolate_scope(mainIsolate);
        HandleScope handle_scope(mainIsolate);
        WorkerWrapper* self = selfRef->load(std::memory_order_acquire);
        if (self == nullptr) {
          return;
        }
        self->EndWrapperLifetime();
      },
      true);
}

void WorkerWrapper::BackgroundLooper(std::function<void()> func) {
  if (!this->isTerminating_) {
    CFRunLoopRef runLoop = CFRunLoopGetCurrent();
    this->queue_.Initialize(
        runLoop,
        [](void* info) {
          WorkerWrapper* w = static_cast<WorkerWrapper*>(info);
          w->DrainPendingTasks();
        },
        this);

    // Run-loop callouts get a pool from CFRunLoop. The boot phase runs before
    // the loop, where only the operation's pool would cover it, and that one
    // drains when the worker exits.
    @autoreleasepool {
      // Publishes the isolate itself, before it runs the entry script.
      func();

      this->DrainPendingTasks();
    }

    // Terminate()'s CFRunLoopStop only ends the activation running at that
    // moment: one that lands before the loop below is entered, or while a
    // callout runs a nested activation, is lost. So every activation checks
    // the flag on entry and at the start of every pass. The thread is pooled
    // and its run loop outlives this worker, so the observer is removed with
    // the worker.
    CFRunLoopObserverRef terminationObserver = CFRunLoopObserverCreateWithHandler(
        kCFAllocatorDefault, kCFRunLoopEntry | kCFRunLoopBeforeSources, true, 0,
        ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
          if (this->isTerminating_) {
            CFRunLoopStop(CFRunLoopGetCurrent());
          }
        });
    CFRunLoopAddObserver(runLoop, terminationObserver, kCFRunLoopCommonModes);

    // A terminate() that interrupted the entry, or the entry's own close(),
    // ends the worker here without a loop turn.
    if (!this->isTerminating_) {
      CFRunLoopRun();
    }

    CFRunLoopObserverInvalidate(terminationObserver);
    CFRelease(terminationObserver);
  }

  // The queue borrows this thread's run loop, so it lets go of it before the
  // thread leaves: a terminate() that made this thread skip the loop above
  // only reaches its own queue_.Terminate() later, possibly after the thread
  // and its run loop are gone. A second Terminate() finds nothing set.
  this->queue_.Terminate();

  // Withdrawn before the runtime and its isolate go away below. Terminate()
  // uses the isolate under this mutex, so a terminate that already read it has
  // finished with it by the time this returns, and a later one finds null.
  {
    std::lock_guard<std::mutex> lock(this->workerIsolateMutex_);
    this->workerIsolate_ = nullptr;
  }

  // The inspector must be gone before the Runtime (and with it the isolate)
  // is deleted below.
  this->DestroyInspector();

  // The callback closes over this wrapper, which may be deleted at the end of
  // this function, while V8 keeps the registration until the isolate is
  // disposed - and disposal can be deferred past that point.
  if (this->heapLimitIsolate_ != nullptr) {
    v8::Locker locker(this->heapLimitIsolate_);
    this->heapLimitIsolate_->RemoveNearHeapLimitCallback(WorkerWrapper::OnNearHeapLimit, 0);
    this->heapLimitIsolate_ = nullptr;
  }

  // Read before ReleaseFromWorkerThread below, after which `this` may be gone.
  Isolate* mainIsolate = this->mainIsolate_;
  std::weak_ptr<EventLoop> mainLoop = this->mainLoop_;
  std::shared_ptr<std::atomic<WorkerWrapper*>> selfRef = this->selfRef_;
  this->isDisposed_ = true;

  Runtime* runtime = Runtime::GetCurrentRuntime();
  if (runtime != nullptr) {
    // Removes this worker's Caches::Workers entry.
    delete runtime;
  } else {
    // Runtime was never created (worker terminated before initialization), so
    // the entry its destructor removes is removed here.
    Caches::Workers->Remove(this->workerId_);
  }

  // The registry entry is gone, so no other runtime's teardown can reach the
  // wrapper through it any more, and nothing on this thread needs it again.
  this->ReleaseFromWorkerThread();

  PostThreadEndedNotification(mainIsolate, mainLoop, selfRef);
}

bool WorkerWrapper::ReleaseFromParent() {
  Holders expected = Holders::Both;
  if (this->holders_.compare_exchange_strong(expected, Holders::WorkerThread,
                                             std::memory_order_acq_rel)) {
    return false;
  }
  // A failed exchange leaves the value found in `expected`. Anything but
  // Parent means the parent let go earlier and the worker thread still has it.
  return expected == Holders::Parent;
}

bool WorkerWrapper::HeldByParentOnly() const {
  return this->holders_.load(std::memory_order_acquire) == Holders::Parent;
}

void WorkerWrapper::ReleaseFromWorkerThread() {
  Holders expected = Holders::Both;
  if (!this->holders_.compare_exchange_strong(expected, Holders::Parent,
                                              std::memory_order_acq_rel) &&
      expected == Holders::WorkerThread) {
    delete this;
  }
}

void WorkerWrapper::EnableMessageQueue() {
  this->messagesEnabled_.store(true, std::memory_order_release);
  this->queue_.Signal();
}

void WorkerWrapper::Close() { this->isClosing_ = true; }

void WorkerWrapper::Terminate() {
  // set terminating to true atomically
  bool wasTerminating = this->isTerminating_.exchange(true);
  if (!wasTerminating) {
    {
      // Held across the use, not just the read: the worker thread withdraws
      // the isolate under the same mutex before deleting its runtime.
      std::lock_guard<std::mutex> lock(this->workerIsolateMutex_);
      if (this->workerIsolate_ != nullptr) {
        // Flagged before the request so a pump that is between iterations sees
        // it on its next check, rather than only once V8 has some JS to
        // interrupt — which a parked graph never provides.
        if (Runtime* workerRuntime = Runtime::GetRuntime(this->workerIsolate_)) {
          workerRuntime->RequestTermination();
        }
        this->workerIsolate_->TerminateExecution();
      }
    }
    {
      // A worker paused at a breakpoint sits in the inspector's nested pause
      // loop, not in the CFRunLoop — kick it loose so TerminateExecution and
      // the runloop stop below can take effect.
      std::lock_guard<std::mutex> lock(this->inspectorMutex_);
      if (this->inspector_ != nullptr) {
        this->inspector_->NotifyTerminating();
      }
    }
    this->queue_.Terminate();
    this->isRunning_ = false;
  }
}

void WorkerWrapper::WatchHeapLimit(Isolate* isolate, const std::string& scriptPath,
                                   std::optional<size_t> maxOldGenerationSizeBytes) {
  this->heapLimitIsolate_ = isolate;
  this->heapLimitSource_ = scriptPath.empty() ? "Worker" : scriptPath;
  this->heapLimitMessage_ = "Worker JS heap out of memory";
  if (maxOldGenerationSizeBytes.has_value()) {
    this->heapLimitMessage_ +=
        " (maxOldGenerationSizeMb: " + std::to_string(*maxOldGenerationSizeBytes / (1024 * 1024)) +
        ")";
  }
  isolate->AddNearHeapLimitCallback(WorkerWrapper::OnNearHeapLimit, this);
}

size_t WorkerWrapper::OnNearHeapLimit(void* data, size_t current_heap_limit,
                                      size_t initial_heap_limit) {
  auto* worker = static_cast<WorkerWrapper*>(data);

  // Node's allowance: raising the limit lets the in-progress GC finish instead
  // of aborting the process, and the isolate is being torn down anyway. The
  // same raised limit has to come back on every later invocation, because
  // returning a lower one is fatal to V8.
  constexpr size_t kHeapLimitAllowance = 16 * 1024 * 1024;
  size_t raisedLimit = current_heap_limit + kHeapLimitAllowance;

  if (worker->heapLimitExceeded_.exchange(true, std::memory_order_acq_rel)) {
    return raisedLimit;
  }

  // Marshals strings onto the parent's loop and touches no V8 handle, which is
  // the only kind of reporting allowed from inside a GC.
  worker->PassUncaughtExceptionFromWorkerToMain(worker->heapLimitMessage_, worker->heapLimitSource_,
                                                "", 0, true);

  // Terminate() only reaches a published isolate, and this callback is armed
  // before publication: a cap small enough can be hit while Runtime::Init is
  // still evaluating builtins. Ask the isolate this callback belongs to
  // directly, so the GC that is running finishes and whatever JS is on the
  // stack unwinds either way.
  if (Runtime* runtime = Runtime::GetRuntime(worker->heapLimitIsolate_)) {
    runtime->RequestTermination();
  }
  worker->heapLimitIsolate_->TerminateExecution();
  worker->Terminate();

  return raisedLimit;
}

void WorkerWrapper::CreateInspector(Isolate* isolate, const std::string& scriptPath) {
  if (!RuntimeConfig.IsDebug) {
    return;
  }

  v8_inspector::JsV8InspectorClient* root = v8_inspector::JsV8InspectorClient::GetInstance();
  if (root == nullptr) {
    return;
  }

  // Same url scheme the module loader reports in Debugger.scriptParsed.
  std::string url =
      ReportedModuleUrl(scriptPath, nativescript::common::loader::LoaderConfigFor(isolate));

  auto* client =
      new v8_inspector::WorkerInspectorClient(this->workerId_, isolate, CFRunLoopGetCurrent(), url);
  {
    std::lock_guard<std::mutex> lock(this->inspectorMutex_);
    this->inspector_ = client;
  }

  // Only register once the client is fully constructed: registration makes
  // it reachable from the socket thread.
  root->RegisterWorkerTarget(this->workerId_, client);
}

void WorkerWrapper::DestroyInspector() {
  v8_inspector::WorkerInspectorClient* client = nullptr;
  {
    std::lock_guard<std::mutex> lock(this->inspectorMutex_);
    client = this->inspector_;
    this->inspector_ = nullptr;
  }

  if (client == nullptr) {
    return;
  }

  // Unregister first: after this returns no other thread can reach the
  // client (routing holds the registry lock while pushing messages).
  v8_inspector::JsV8InspectorClient* root = v8_inspector::JsV8InspectorClient::GetInstance();
  if (root != nullptr) {
    root->UnregisterWorkerTarget(this->workerId_);
  }

  delete client;
}

void WorkerWrapper::CallOnErrorHandlers(Isolate* isolate, TryCatch& tc) {
  // A termination is not an error: a dying worker reports nothing, and a
  // TryCatch that caught one holds no exception value to hand a handler.
  if (this->isTerminating_ || tc.HasTerminated()) {
    return;
  }
  Local<Context> context = Caches::Get(isolate)->GetContext();
  Local<Object> global = context->Global();

  Local<Value> onErrorVal;
  if (global->Get(context, tns::ToV8String(isolate, "onerror")).ToLocal(&onErrorVal) &&
      !onErrorVal.IsEmpty() && onErrorVal->IsFunction()) {
    Local<Value> args[1] = {tc.Exception()};
    Local<Value> result;
    TryCatch innerTc(isolate);
    bool called = onErrorVal.As<v8::Function>()
                      ->Call(context, v8::Undefined(isolate), 1, args)
                      .ToLocal(&result);
    if (called && !result.IsEmpty() && result->BooleanValue(isolate)) {
      // Truthy return means handled, which is where the web stops propagation.
      return;
    }
    if (!called && innerTc.HasCaught()) {
      // The handler itself threw; that error is what the parent should see.
      this->PassUncaughtExceptionFromWorkerToMain(context, innerTc);
      return;
    }
  }

  // Unhandled at the worker scope — including when there is no scope handler
  // at all — so it becomes the parent's error event.
  this->PassUncaughtExceptionFromWorkerToMain(context, tc);
}

void WorkerWrapper::ReportEntryEvaluationRejection(Isolate* isolate, Local<Context> context,
                                                   Local<Value> reason) {
  if (this->isTerminating_) {
    return;
  }
  Local<Object> global = context->Global();

  Local<Value> onErrorVal;
  if (global->Get(context, tns::ToV8String(isolate, "onerror")).ToLocal(&onErrorVal) &&
      !onErrorVal.IsEmpty() && onErrorVal->IsFunction()) {
    Local<Value> args[1] = {reason};
    Local<Value> result;
    TryCatch innerTc(isolate);
    bool called = onErrorVal.As<v8::Function>()
                      ->Call(context, v8::Undefined(isolate), 1, args)
                      .ToLocal(&result);
    if (called && !result.IsEmpty() && result->BooleanValue(isolate)) {
      // Truthy return means handled, which is where the web stops propagation.
      return;
    }
    if (!called && innerTc.HasCaught()) {
      // The handler itself threw; that error is what the parent should see.
      this->PassUncaughtExceptionFromWorkerToMain(context, innerTc);
      return;
    }
  }

  // Unhandled at the worker scope, so it becomes the parent's error event.
  // One emptiness test up front: every read below — the string conversion as
  // much as the stack lookup — needs a real handle, and only the stack read
  // used to be guarded.
  std::string message = "<no reason>";
  std::string stackTrace;
  std::string source;
  int lineNumber = 0;
  if (!reason.IsEmpty()) {
    message = tns::ToString(isolate, reason);
    if (reason->IsObject()) {
      // `stack` may be an accessor that throws; that only costs the stack.
      TryCatch stackTc(isolate);
      Local<Object> reasonObj = reason.As<Object>();
      Local<Value> stackVal;
      if (reasonObj->Get(context, tns::ToV8String(isolate, "stack")).ToLocal(&stackVal) &&
          !stackVal->IsUndefined()) {
        stackTrace = tns::ToString(isolate, stackVal);
      }
    }
  }
  this->PassUncaughtExceptionFromWorkerToMain(message, source, stackTrace, lineNumber, true,
                                              reason);
}

void WorkerWrapper::PassUncaughtExceptionFromWorkerToMain(Local<Context> context, TryCatch& tc,
                                                          bool async) {
  // Same rule as CallOnErrorHandlers. The string overload stays open: the
  // paths that report a failure and then terminate the worker themselves (a
  // missing entry, the heap cap) go through it before they set the flag.
  if (this->isTerminating_ || tc.HasTerminated()) {
    return;
  }
  Isolate* workerIsolate = v8::Isolate::GetCurrent();
  int lineNumber = 0;
  std::string message = "";
  std::string src = "";

  // Check if we have a proper V8 message (for syntax errors, etc.)
  if (!tc.Message().IsEmpty()) {
    bool success = tc.Message()->GetLineNumber(context).To(&lineNumber);
    if (success) {
      message = tns::ToString(workerIsolate, tc.Message()->Get());
      Local<Value> source;
      success = tc.Message()->GetScriptResourceName()->ToString(context).ToLocal(&source);
      if (success) {
        src = tns::ToString(workerIsolate, source);
      }
    }
  }

  // If we couldn't get message info from tc.Message(), extract from the exception itself
  if (message.empty() && !tc.Exception().IsEmpty()) {
    message = tns::ToString(workerIsolate, tc.Exception());
    src = "Worker script";
    lineNumber = 1;
  }

  std::string stackTrace = "";

  {
    // `stack` may be an accessor. One that throws only costs the stack: caught
    // here, its exception cannot replace the one `tc` holds.
    TryCatch stackTc(workerIsolate);
    Local<Value> stackTraceVal = tc.StackTrace(context).FromMaybe(Local<Value>());
    if (!stackTraceVal.IsEmpty()) {
      Local<v8::String> stackTraceStr =
          stackTraceVal->ToDetailString(context).FromMaybe(Local<v8::String>());
      if (!stackTraceStr.IsEmpty()) {
        stackTrace = tns::ToString(workerIsolate, stackTraceStr);
      }
    }
  }

  this->ForwardErrorPayloadToMain(message, src, stackTrace, lineNumber, async, tc.Exception());
}

void WorkerWrapper::PassUncaughtExceptionFromWorkerToMain(const std::string& message,
                                                          const std::string& source,
                                                          const std::string& stackTrace,
                                                          int lineNumber, bool async,
                                                          Local<Value> thrown) {
  this->ForwardErrorPayloadToMain(message, source, stackTrace, lineNumber, async, thrown);
}

void WorkerWrapper::PassUncaughtRejectionToMain(const std::string& message,
                                                const std::string& source,
                                                const std::string& stackTrace, int lineNumber,
                                                bool async, Local<Value> thrown) {
  if (this->isTerminating_ || this->isDisposed_) {
    return;
  }
  this->ForwardErrorPayloadToMain(message, source, stackTrace, lineNumber, async, thrown);
}

void WorkerWrapper::ForwardErrorPayloadToMain(const std::string& message, const std::string& source,
                                              const std::string& stackTrace, int lineNumber,
                                              bool async, Local<Value> thrown) {
  std::shared_ptr<EventLoop> loop = mainLoop_.lock();
  if (loop == nullptr) {
    return;
  }
  // Read here, on the worker's isolate. A report with no thrown value, such
  // as the heap-limit one made from inside a GC, touches no V8 handle.
  std::optional<ThrownErrorText> thrownText;
  if (!thrown.IsEmpty()) {
    Isolate* workerIsolate = v8::Isolate::GetCurrent();
    thrownText =
        DescribeThrownValue(workerIsolate, Caches::Get(workerIsolate)->GetContext(), thrown);
  }
  // The task runs later, on the parent's loop, and this wrapper may be gone by
  // then: a worker that reports and terminates is disposed on its own thread,
  // after which the parent's finalizer deletes the wrapper as soon as the
  // Worker object is collected. So the task captures what it needs by value.
  // The shared_ptr keeps the persistent itself alive; an emptied handle means
  // the Worker object is gone and there is nothing left to report to.
  Isolate* mainIsolate = mainIsolate_;
  std::shared_ptr<Persistent<Value>> poWorker = poWorker_;
  PostToLoop(
      loop,
      [mainIsolate, poWorker, message, source, stackTrace, lineNumber, thrownText]() {
        v8::Locker locker(mainIsolate);
        Isolate::Scope isolate_scope(mainIsolate);
        HandleScope handle_scope(mainIsolate);
        Local<Value> worker = poWorker->Get(mainIsolate);
        if (worker.IsEmpty() || !worker->IsObject()) {
          return;
        }

        // Without a thrown value, the error is an Error carrying the report's
        // message.
        Local<v8::String> errorName = thrownText ? FromUtf16(mainIsolate, thrownText->name)
                                                 : tns::ToV8String(mainIsolate, "Error");
        Local<v8::String> errorMessage = thrownText ? FromUtf16(mainIsolate, thrownText->message)
                                                    : tns::ToV8String(mainIsolate, message);

        TryCatch tc(mainIsolate);
        Local<Value> error;
        (void)Worker::EmitError(mainIsolate, worker.As<Object>(), message, source, stackTrace,
                                lineNumber, errorName, errorMessage)
            .ToLocal(&error);
        if (tc.HasCaught()) {
          Local<Value> thrown = tc.Exception();
          Log(@"%s", tns::ToString(mainIsolate, thrown).c_str());
          mainIsolate->ThrowException(thrown);
          return;
        }
        if (!error.IsEmpty() && error->IsUndefined()) {
          // A handler took ownership of it.
          return;
        }
        // HTML: an error the Worker object leaves unhandled is reported to the
        // parent's global scope.
        if (error.IsEmpty() ||
            !ErrorEvents::DispatchError(mainIsolate, error, message, stackTrace)) {
          Log(@"Unhandled error in worker %s:%d: %s\n%s", source.c_str(), lineNumber,
              message.c_str(), stackTrace.c_str());
        }
      },
      async);
}

std::atomic<int> WorkerWrapper::nextId_(0);

}  // namespace tns
