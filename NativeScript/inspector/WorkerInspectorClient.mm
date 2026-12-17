#include "WorkerInspectorClient.h"

#include <chrono>

#include "src/inspector/v8-inspector-impl.h"
#include "src/inspector/v8-inspector-session-impl.h"
#include "src/inspector/v8-runtime-agent-impl.h"
#include "src/inspector/v8-stack-trace-impl.h"

#include "Caches.h"
#include "Helpers.h"
#include "JsV8InspectorClient.h"
#include "NativeScriptPlatform.h"
#include "include/libplatform/libplatform.h"
#include "utils.h"

using namespace v8;

namespace v8_inspector {

namespace {
StringView Make8BitStringView(const std::string& value) {
  return StringView(reinterpret_cast<const uint8_t*>(value.data()), value.size());
}
}  // namespace

WorkerInspectorClient::WorkerInspectorClient(int workerId, Isolate* isolate,
                                             CFRunLoopRef workerLoop, const std::string& url)
    : workerId_(workerId),
      sessionId_("NS_WORKER_" + std::to_string(workerId)),
      targetId_("ns-worker-" + std::to_string(workerId)),
      url_(url),
      isolate_(isolate),
      workerLoop_(workerLoop) {
  CFRunLoopSourceContext sourceContext = {
      0, this,
      0, 0,
      0, 0,
      0, 0,
      0, [](void* info) {
                                            static_cast<WorkerInspectorClient*>(info)
                                                ->DrainIncoming(); }};
  source_ = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceContext);
  CFRunLoopAddSource(workerLoop_, source_, kCFRunLoopCommonModes);

  v8::Locker locker(isolate_);
  Isolate::Scope isolate_scope(isolate_);
  HandleScope handle_scope(isolate_);
  Local<Context> context = tns::Caches::Get(isolate_)->GetContext();

  inspector_ = V8Inspector::create(isolate_, this);
  // Name the context after the worker script: the DevTools console context
  // selector labels entries with the context's name (or its origin as a
  // fallback) — with neither set the dropdown rows are blank and
  // unselectable.
  V8ContextInfo contextInfo(context, contextGroupId, Make8BitStringView(url_));
  contextInfo.origin = Make8BitStringView(url_);
  inspector_->contextCreated(contextInfo);
  context_.Reset(isolate_, context);

  sessions_ = std::make_unique<InspectorSessions>(
      isolate_, contextGroupId, [this](uint64_t connectionId, const std::string& message) {
        this->SendWrapped(connectionId, message);
      });
}

WorkerInspectorClient::~WorkerInspectorClient() {
  dying_ = true;

  if (source_ != nullptr) {
    CFRunLoopRemoveSource(workerLoop_, source_, kCFRunLoopCommonModes);
    CFRunLoopSourceInvalidate(source_);
    CFRelease(source_);
    source_ = nullptr;
  }

  v8::Locker locker(isolate_);
  Isolate::Scope isolate_scope(isolate_);
  HandleScope handle_scope(isolate_);
  sessions_.reset();
  inspector_.reset();
  context_.Reset();
}

void WorkerInspectorClient::PushMessage(uint64_t connectionId, const std::string& method,
                                        const std::string& message) {
  InspectorQueue::Item item = InspectorQueue::Message(connectionId, method, message);
  bool interrupting = item.interrupting;
  this->PushIncoming(std::move(item));
  if (!interrupting) {
    return;
  }

  isolate_->RequestInterrupt(
      [](Isolate* isolate, void* data) {
        // The client may be gone by now, so it is looked up instead of being
        // captured.
        int workerId = static_cast<int>(reinterpret_cast<intptr_t>(data));
        JsV8InspectorClient* root = JsV8InspectorClient::GetInstance();
        if (root != nullptr) {
          root->DispatchInterruptingInWorker(workerId);
        }
      },
      reinterpret_cast<void*>(static_cast<intptr_t>(workerId_)));
}

void WorkerInspectorClient::PushDisconnect(uint64_t connectionId) {
  this->PushIncoming({connectionId, InspectorQueue::Item::Kind::kDisconnect});
}

void WorkerInspectorClient::PushIncoming(InspectorQueue::Item item) {
  if (dying_) {
    return;
  }
  incoming_.Push(std::move(item));
  this->WakeWorker();
}

void WorkerInspectorClient::WakeWorker() {
  if (source_ != nullptr && CFRunLoopSourceIsValid(source_)) {
    CFRunLoopSourceSignal(source_);
    CFRunLoopWakeUp(workerLoop_);
  }
}

void WorkerInspectorClient::DrainIncoming() {
  InspectorQueue::Item item;
  while (!dying_) {
    // A pause loop pumps the queue itself, and wakes the drain when it exits.
    if (runningPauseLoop_) {
      return;
    }
    v8::Locker locker(isolate_);
    if (runningPauseLoop_) {
      return;
    }
    sessions_->DestroyClosed();
    if (!incoming_.Take(item)) {
      return;
    }
    this->HandleIncoming(item);
  }
}

void WorkerInspectorClient::DispatchInterrupting() {
  for (const auto& item : incoming_.TakeInterrupting()) {
    sessions_->Connect(inspector_.get(), item.connectionId);
    sessions_->Dispatch(item.connectionId, item.method, item.message);
  }
}

void WorkerInspectorClient::HandleIncoming(const InspectorQueue::Item& item) {
  if (item.kind == InspectorQueue::Item::Kind::kDisconnect) {
    sessions_->Disconnect(item.connectionId);
    return;
  }

  sessions_->Connect(inspector_.get(), item.connectionId);
  sessions_->Dispatch(item.connectionId, item.method, item.message);

  // Not while paused; see JsV8InspectorClient::DispatchPastJsDomains.
  if (runningPauseLoop_) {
    return;
  }
  Isolate::Scope isolate_scope(isolate_);
  HandleScope handle_scope(isolate_);
  isolate_->PerformMicrotaskCheckpoint();
}

void WorkerInspectorClient::runMessageLoopOnPause(int contextGroupId) {
  if (runningPauseLoop_ || dying_) {
    return;
  }
  runningPauseLoop_ = true;
  pauseTerminated_ = false;
  sessions_->PauseStarted();

  while (!pauseTerminated_ && !dying_) {
    InspectorQueue::Item item;
    bool shouldWait = !incoming_.Take(item);
    if (!shouldWait) {
      this->HandleIncoming(item);
    }

    // JS frames are on the stack, so only nestable v8 foreground tasks may
    // run; everything else fires from its own wakeup after resume. Lookup,
    // never create: a create here could mint a registry entry for an isolate
    // whose runtime is already gone
    auto eventLoop = tns::NativeScriptPlatform::Instance()->LookupEventLoop(isolate_);
    if (eventLoop != nullptr) {
      // A task's microtask checkpoint would run promise callbacks while
      // paused.
      v8::Isolate::SuppressMicrotaskExecutionScope noMicrotasks(isolate_);
      eventLoop->RunNestableV8Tasks();
    }
    if (shouldWait && !pauseTerminated_ && !dying_) {
      incoming_.Wait();
    }
  }

  sessions_->PauseEnded();
  runningPauseLoop_ = false;
  this->WakeWorker();
}

void WorkerInspectorClient::quitMessageLoopOnPause() { pauseTerminated_ = true; }

double WorkerInspectorClient::currentTimeMS() {
  return std::chrono::duration<double, std::milli>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

void WorkerInspectorClient::NotifyTerminating() {
  dying_ = true;
  pauseTerminated_ = true;
  incoming_.Wake();
}

void WorkerInspectorClient::SendWrapped(uint64_t connectionId, const std::string& message) {
  if (message.empty() || message[0] != '{') {
    return;
  }

  // Flat-session protocol: tag everything this session emits with its
  // sessionId so the frontend routes it to the right child target.
  std::string wrapped;
  wrapped.reserve(message.size() + sessionId_.size() + 16);
  wrapped += "{\"sessionId\":\"";
  wrapped += sessionId_;
  wrapped += "\"";
  if (message.size() > 2) {
    wrapped += ",";
  }
  wrapped.append(message, 1, std::string::npos);

  JsV8InspectorClient* root = JsV8InspectorClient::GetInstance();
  if (root != nullptr) {
    root->SendToConnection(connectionId, wrapped);
  }
}

void WorkerInspectorClient::consoleLog(ConsoleAPIType method,
                                       const std::vector<Local<Value>>& args) {
  if (inspector_ == nullptr) {
    return;
  }

  // Note, here we access private API (mirrors JsV8InspectorClient::consoleLog)
  auto* impl = reinterpret_cast<V8InspectorImpl*>(inspector_.get());

  Local<StackTrace> stack =
      StackTrace::CurrentStackTrace(isolate_, 1, StackTrace::StackTraceOptions::kDetailed);
  std::unique_ptr<V8StackTraceImpl> stackImpl = impl->debugger()->createStackTrace(stack);

  Local<Context> context = context_.Get(isolate_);
  const int contextId = V8ContextInfo::executionContextId(context);

  std::unique_ptr<V8ConsoleMessage> msg = V8ConsoleMessage::createForConsoleAPI(
      context, contextId, contextGroupId, impl, currentTimeMS(), method, {args.data(), args.size()},
      String16{}, std::move(stackImpl));

  // Going through the message storage both reports to the sessions whose
  // frontend has enabled the Runtime agent AND keeps the message for replay
  // on Runtime.enable. Workers log most of their output (module top-level,
  // early onmessage work) before DevTools attaches and enables the session;
  // delivering straight to the runtime agent would silently drop all of it.
  impl->ensureConsoleMessageStorage(contextGroupId)->addMessage(std::move(msg));
}

Local<Context> WorkerInspectorClient::ensureDefaultContextInGroup(int contextGroupId) {
  return context_.Get(isolate_);
}

void WorkerInspectorClient::installAdditionalCommandLineAPI(Local<Context> context,
                                                            Local<Object> commandLineAPI) {
  InstallConsoleRequire(context, commandLineAPI);
}

}  // namespace v8_inspector
