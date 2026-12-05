#include "InspectorSessions.h"

#include "Caches.h"
#include "src/debug/debug-interface.h"
#include "utils.h"

using namespace v8;

namespace v8_inspector {

namespace {
StringView Make8BitStringView(const std::string& value) {
  return StringView(reinterpret_cast<const uint8_t*>(value.data()), value.size());
}

// Finds an isolate's sessions from the V8 callbacks, which carry no data.
struct SessionsSlot {
  InspectorSessions* sessions = nullptr;
};

constexpr const char* kDisableDebugger = "{\"id\":0,\"method\":\"Debugger.disable\"}";
}  // namespace

class InspectorSessions::Channel final : public V8Inspector::Channel {
 public:
  Channel(const Output& output, uint64_t connectionId)
      : output_(output), connectionId_(connectionId) {}

  void sendResponse(int callId, std::unique_ptr<StringBuffer> message) override {
    output_(connectionId_, ToStdString(message->string()));
  }

  void sendNotification(std::unique_ptr<StringBuffer> message) override {
    output_(connectionId_, ToStdString(message->string()));
  }

  void flushProtocolNotifications() override {}

 private:
  const Output& output_;
  uint64_t connectionId_;
};

InspectorSessions::InspectorSessions(Isolate* isolate, int contextGroupId, Output output)
    : isolate_(isolate), contextGroupId_(contextGroupId), output_(std::move(output)) {
  auto* slot = tns::Caches::IsTearingDown(isolate_) ? nullptr
                                                    : tns::Caches::StateFor<SessionsSlot>(isolate_);
  if (slot != nullptr) {
    slot->sessions = this;
    isolate_->AddBeforeCallEnteredCallback(OnCallEntered);
    isolate_->AddCallCompletedCallback(OnCallCompleted);
    isolate_->AddMicrotasksCompletedCallback(OnMicrotasksCompleted, this);
  }
}

InspectorSessions::~InspectorSessions() {
  if (auto* slot = tns::Caches::ExistingStateFor<SessionsSlot>(isolate_)) {
    slot->sessions = nullptr;
  }
  isolate_->RemoveBeforeCallEnteredCallback(OnCallEntered);
  isolate_->RemoveCallCompletedCallback(OnCallCompleted);
  isolate_->RemoveMicrotasksCompletedCallback(OnMicrotasksCompleted, this);
  this->DisconnectAll();
}

void InspectorSessions::OnCallEntered(Isolate* isolate) {
  auto* slot = tns::Caches::ExistingStateFor<SessionsSlot>(isolate);
  if (slot == nullptr || slot->sessions == nullptr || slot->sessions->paused_) {
    return;
  }
  for (const auto& entry : slot->sessions->sessions_) {
    if (entry.second->pausePending) {
      v8::debug::SetBreakOnNextFunctionCall(isolate);
      return;
    }
  }
}

void InspectorSessions::OnCallCompleted(Isolate* isolate) {
  auto* slot = tns::Caches::ExistingStateFor<SessionsSlot>(isolate);
  if (slot != nullptr && slot->sessions != nullptr) {
    slot->sessions->FinishStep();
  }
}

void InspectorSessions::OnMicrotasksCompleted(Isolate* isolate, void* data) {
  static_cast<InspectorSessions*>(data)->FinishStep();
}

void InspectorSessions::FinishStep() {
  if (!stepping_ || paused_) {
    return;
  }
  HandleScope handle_scope(isolate_);
  if (StackTrace::CurrentStackTrace(isolate_, 1)->GetFrameCount() != 0) {
    return;
  }
  stepping_ = false;
  v8::debug::ClearStepping(isolate_);
  auto it = sessions_.find(stepper_);
  if (it != sessions_.end() && it->second->debuggerEnabled && !it->second->closing) {
    it->second->pausePending = true;
  }
}

void InspectorSessions::TrackPause(uint64_t connectionId, Session* session,
                                   const std::string& method) {
  if (method == "Debugger.enable") {
    session->debuggerEnabled = true;
  } else if (method == "Debugger.disable") {
    session->debuggerEnabled = false;
    session->pausePending = false;
  } else if (method == "Debugger.setSkipAllPauses" || method == "Debugger.setBreakpointsActive") {
    // Either can cancel the pause.
    session->pausePending = false;
  } else if (method == "Debugger.pause") {
    session->pausePending = session->debuggerEnabled && !paused_;
  } else if (paused_ && (method == "Debugger.stepInto" || method == "Debugger.stepOver" ||
                         method == "Debugger.stepOut")) {
    stepping_ = true;
    // Like V8, whose step over or into a return pauses in the next function
    // called.
    stepper_ = method == "Debugger.stepOut" ? 0 : connectionId;
  } else if (paused_ && (method == "Debugger.resume" || method == "Debugger.continueToLocation" ||
                         method == "Debugger.restartFrame")) {
    // The pause goes on after a step only if V8 rejected it.
    stepping_ = false;
    stepper_ = 0;
  }
}

void InspectorSessions::Connect(V8Inspector* inspector, uint64_t connectionId) {
  if (sessions_.count(connectionId) != 0) {
    return;
  }

  Isolate::Scope isolate_scope(isolate_);
  HandleScope handle_scope(isolate_);

  auto entry = std::make_unique<Session>();
  entry->channel = std::make_unique<Channel>(output_, connectionId);
  entry->session =
      inspector->connect(contextGroupId_, entry->channel.get(), {}, V8Inspector::kFullyTrusted);
  sessions_.emplace(connectionId, std::move(entry));
}

void InspectorSessions::Dispatch(uint64_t connectionId, const std::string& method,
                                 const std::string& message) {
  auto it = sessions_.find(connectionId);
  if (it == sessions_.end() || it->second->closing) {
    return;
  }

  Session* session = it->second.get();
  // Before the dispatch, which can pause.
  this->TrackPause(connectionId, session, method);
  this->DispatchTo(session, message);
  if (session->closing && session->dispatchDepth == 0 && !paused_) {
    this->Destroy(connectionId);
  }
}

void InspectorSessions::DispatchTo(Session* session, const std::string& message) {
  Isolate::Scope isolate_scope(isolate_);
  HandleScope handle_scope(isolate_);

  // Destroy never runs while this is above zero, so `session` stays valid
  // across the call even if the frontend disconnects inside it.
  session->dispatchDepth++;
  session->session->dispatchProtocolMessage(Make8BitStringView(message));
  session->dispatchDepth--;
}

void InspectorSessions::Disconnect(uint64_t connectionId) {
  auto it = sessions_.find(connectionId);
  if (it == sessions_.end()) {
    return;
  }

  Session* session = it->second.get();
  if (session->dispatchDepth == 0 && !paused_) {
    this->Destroy(connectionId);
    return;
  }

  if (!session->closing) {
    session->closing = true;
    session->debuggerEnabled = false;
    session->pausePending = false;
    this->DispatchTo(session, kDisableDebugger);
  }
}

void InspectorSessions::PauseStarted() {
  paused_ = true;
  stepping_ = false;
  stepper_ = 0;
  for (auto& entry : sessions_) {
    entry.second->pausePending = false;
  }
}

void InspectorSessions::PauseEnded() { paused_ = false; }

void InspectorSessions::DestroyClosed() {
  if (paused_) {
    return;
  }
  for (auto it = sessions_.begin(); it != sessions_.end();) {
    uint64_t connectionId = it->first;
    bool destroy = it->second->closing && it->second->dispatchDepth == 0;
    ++it;
    if (destroy) {
      this->Destroy(connectionId);
    }
  }
}

void InspectorSessions::DisconnectAll() {
  while (!sessions_.empty()) {
    this->Destroy(sessions_.begin()->first);
  }
}

bool InspectorSessions::Has(uint64_t connectionId) const {
  auto it = sessions_.find(connectionId);
  return it != sessions_.end() && !it->second->closing;
}

V8InspectorSession* InspectorSessions::Find(uint64_t connectionId) const {
  auto it = sessions_.find(connectionId);
  return it != sessions_.end() && !it->second->closing ? it->second->session.get() : nullptr;
}

void InspectorSessions::Destroy(uint64_t connectionId) {
  auto node = sessions_.extract(connectionId);
  if (node.empty()) {
    return;
  }

  Isolate::Scope isolate_scope(isolate_);
  HandleScope handle_scope(isolate_);
  // The session uses its channel until its destructor returns.
  node.mapped()->session.reset();
  node.mapped()->channel.reset();
}

}  // namespace v8_inspector
