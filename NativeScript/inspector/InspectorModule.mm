#include "InspectorModule.h"

#include <mach/mach_time.h>

#include <chrono>
#include <memory>
#include <string>
#include <vector>

#include "Helpers.h"
#include "JsV8InspectorClient.h"
#include "include/inspector/Runtime.h"
#include "utils.h"
#include "third_party/inspector_protocol/crdtp/json.h"

using namespace v8;

namespace v8_inspector {

namespace {

StringView Make8BitStringView(const std::string& value) {
  return StringView(reinterpret_cast<const uint8_t*>(value.data()), value.size());
}

// V8 reads an 8-bit StringView as Latin-1, so text that may hold any
// character goes in as UTF-16.
std::vector<uint16_t> Utf16Units(Isolate* isolate, Local<Value> value) {
  std::vector<uint16_t> units;
  Local<v8::String> text;
  if (value->ToString(isolate->GetCurrentContext()).ToLocal(&text)) {
    units.resize(text->Length());
    text->WriteV2(isolate, 0, text->Length(), units.data());
  }
  return units;
}

void ThrowError(Isolate* isolate, const std::string& message) {
  isolate->ThrowException(Exception::Error(tns::ToV8String(isolate, message)));
}

JsV8InspectorClient* ClientOrThrow(Isolate* isolate) {
  JsV8InspectorClient* client = JsV8InspectorClient::ForIsolate(isolate);
  if (client == nullptr) {
    ThrowError(isolate, "The inspector is not available");
  }
  return client;
}

// The session of the frontend the first argument names, or null with an
// exception set.
V8InspectorSession* SessionOrThrow(const FunctionCallbackInfo<Value>& info,
                                   JsV8InspectorClient* client) {
  Isolate* isolate = info.GetIsolate();
  if (info.Length() < 1 || !info[0]->IsNumber()) {
    ThrowError(isolate, "Invalid session");
    return nullptr;
  }
  auto connectionId = static_cast<uint64_t>(info[0].As<Number>()->Value());
  V8InspectorSession* session = client->SessionFor(connectionId);
  if (session == nullptr) {
    ThrowError(isolate, "The session is closed");
  }
  return session;
}

// A protocol object as the JSON value a frontend would receive. V8 only
// serializes them to CBOR.
template <typename T>
MaybeLocal<Value> ToValue(Local<Context> context, const T& object) {
  std::vector<uint8_t> cbor;
  object.AppendSerialized(&cbor);
  std::string json;
  if (!v8_crdtp::json::ConvertCBORToJSON(v8_crdtp::SpanFrom(cbor), &json).ok()) {
    return MaybeLocal<Value>();
  }
  return JSON::Parse(context, tns::ToV8String(Isolate::GetCurrent(), json));
}

class FunctionInspectable final : public V8InspectorSession::Inspectable {
 public:
  FunctionInspectable(Isolate* isolate, Local<Function> getter)
      : isolate_(isolate), getter_(isolate, getter) {}

  Local<Value> get(Local<Context> context) override {
    EscapableHandleScope scope(isolate_);
    TryCatch tc(isolate_);
    Local<Value> value;
    if (!getter_.Get(isolate_)->Call(context, Undefined(isolate_), 0, nullptr).ToLocal(&value)) {
      return scope.Escape(Undefined(isolate_).As<Value>());
    }
    return scope.Escape(value);
  }

 private:
  Isolate* isolate_;
  Global<Function> getter_;
};

// Returns [domain, connectionId] pairs: the frontends that enabled a domain
// before the router was attached.
void AttachCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = ClientOrThrow(isolate);
  if (client == nullptr) {
    return;
  }
  if (info.Length() < 1 || !info[0]->IsObject()) {
    ThrowError(isolate, "attach expects a router");
    return;
  }
  std::vector<std::pair<std::string, uint64_t>> enabled =
      client->SetJsDomainRouter(info[0].As<Object>());
  // Array::New with elements defines them, so no inherited indexed setter
  // runs.
  std::vector<Local<Value>> pairs;
  pairs.reserve(enabled.size());
  for (const auto& entry : enabled) {
    Local<Value> pair[] = {tns::ToV8String(isolate, entry.first),
                           Number::New(isolate, static_cast<double>(entry.second))};
    pairs.push_back(Array::New(isolate, pair, 2));
  }
  info.GetReturnValue().Set(Array::New(isolate, pairs.data(), pairs.size()));
}

// Throws for a domain the runtime implements, with or without a client.
void CheckDomainCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  std::string name = tns::ToString(isolate, info[0]);
  if (JsV8InspectorClient::IsRuntimeDomain(name)) {
    ThrowError(isolate, "The " + name + " domain is implemented by the runtime");
  }
}

// passOn(connectionId, message): continues a command past ns:inspector.
void PassOnCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = JsV8InspectorClient::ForIsolate(isolate);
  if (client == nullptr || info.Length() < 2 || !info[0]->IsNumber() || !info[1]->IsString()) {
    return;
  }
  auto connectionId = static_cast<uint64_t>(info[0].As<Number>()->Value());
  client->PassOnFromJsDomain(connectionId, tns::ToString(isolate, info[1]));
}

// addSubtype(prototype, subtype, describe | undefined) -> id; 0 without a
// client. ns:inspector has validated the arguments.
void AddSubtypeCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = JsV8InspectorClient::ForIsolate(isolate);
  if (client == nullptr || info.Length() < 3 || !info[0]->IsObject() || !info[1]->IsString()) {
    info.GetReturnValue().Set(0);
    return;
  }
  uint64_t id =
      client->AddSubtype(info[0].As<Object>(), tns::ToString(isolate, info[1]), info[2]);
  info.GetReturnValue().Set(Number::New(isolate, static_cast<double>(id)));
}

void RemoveSubtypeCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = JsV8InspectorClient::ForIsolate(isolate);
  if (client == nullptr || info.Length() < 1 || !info[0]->IsNumber()) {
    return;
  }
  client->RemoveSubtype(static_cast<uint64_t>(info[0].As<Number>()->Value()));
}

void ConnectionsCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  Local<Context> context = isolate->GetCurrentContext();
  std::vector<uint64_t> connections;
  if (JsV8InspectorClient* client = JsV8InspectorClient::ForIsolate(isolate)) {
    connections = client->Connections();
  }
  Local<Array> result = Array::New(isolate, static_cast<int>(connections.size()));
  for (size_t i = 0; i < connections.size(); i++) {
    result
        ->Set(context, static_cast<uint32_t>(i),
              Number::New(isolate, static_cast<double>(connections[i])))
        .Check();
  }
  info.GetReturnValue().Set(result);
}

void SendCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = JsV8InspectorClient::ForIsolate(isolate);
  if (client == nullptr || info.Length() < 2 || !info[0]->IsNumber() || !info[1]->IsString()) {
    return;
  }
  auto connectionId = static_cast<uint64_t>(info[0].As<Number>()->Value());
  client->SendRawToConnection(connectionId, tns::ToString(isolate, info[1]));
}

void WrapObjectCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = ClientOrThrow(isolate);
  if (client == nullptr) {
    return;
  }
  V8InspectorSession* session = SessionOrThrow(info, client);
  if (session == nullptr) {
    return;
  }
  Local<Context> context = isolate->GetCurrentContext();
  std::vector<uint16_t> group = info.Length() > 2 && info[2]->IsString()
                                    ? Utf16Units(isolate, info[2])
                                    : std::vector<uint16_t>();
  bool preview = info.Length() > 3 && info[3]->BooleanValue(isolate);
  std::unique_ptr<protocol::Runtime::API::RemoteObject> remote =
      session->wrapObject(context, info[1], StringView(group.data(), group.size()), preview);
  if (remote == nullptr) {
    ThrowError(isolate, "The value cannot be wrapped");
    return;
  }
  Local<Value> result;
  if (!ToValue(context, *remote).ToLocal(&result)) {
    if (!isolate->IsExecutionTerminating()) {
      ThrowError(isolate, "The value cannot be wrapped");
    }
    return;
  }
  info.GetReturnValue().Set(result);
}

void UnwrapObjectCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = ClientOrThrow(isolate);
  if (client == nullptr) {
    return;
  }
  V8InspectorSession* session = SessionOrThrow(info, client);
  if (session == nullptr) {
    return;
  }
  if (info.Length() < 2 || !info[1]->IsString()) {
    ThrowError(isolate, "Invalid remote object id");
    return;
  }
  std::string objectId = tns::ToString(isolate, info[1]);
  std::unique_ptr<StringBuffer> error;
  Local<Value> value;
  Local<Context> context;
  if (!session->unwrapObject(&error, Make8BitStringView(objectId), &value, &context, nullptr)) {
    std::string message = error != nullptr ? ToStdString(error->string()) : std::string();
    ThrowError(isolate, message.empty() ? "Could not find object with given id" : message);
    return;
  }
  info.GetReturnValue().Set(value);
}

void ReleaseObjectGroupCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = ClientOrThrow(isolate);
  if (client == nullptr) {
    return;
  }
  V8InspectorSession* session = SessionOrThrow(info, client);
  if (session == nullptr) {
    return;
  }
  std::vector<uint16_t> group = Utf16Units(isolate, info[1]);
  session->releaseObjectGroup(StringView(group.data(), group.size()));
}

void AddInspectedObjectCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = ClientOrThrow(isolate);
  if (client == nullptr) {
    return;
  }
  V8InspectorSession* session = SessionOrThrow(info, client);
  if (session == nullptr) {
    return;
  }
  if (info.Length() < 2 || !info[1]->IsFunction()) {
    isolate->ThrowException(Exception::TypeError(
        tns::ToV8String(isolate, "addInspectedObject expects a function")));
    return;
  }
  session->addInspectedObject(
      std::make_unique<FunctionInspectable>(isolate, info[1].As<Function>()));
}

void CaptureStackTraceCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  JsV8InspectorClient* client = JsV8InspectorClient::ForIsolate(isolate);
  if (client == nullptr) {
    return;
  }
  std::unique_ptr<V8StackTrace> trace = client->Inspector()->captureStackTrace(true);
  if (trace == nullptr || trace->isEmpty()) {
    return;
  }
  Local<Value> result;
  if (ToValue(isolate->GetCurrentContext(), *trace->buildInspectorObject(0)).ToLocal(&result)) {
    info.GetReturnValue().Set(result);
  }
}

// Network.MonotonicTime: seconds on the clock the platform's TimeTicks, and
// with them trace events, use on Darwin.
void MonotonicTimeCallback(const FunctionCallbackInfo<Value>& info) {
  static mach_timebase_info_data_t timebase = [] {
    mach_timebase_info_data_t value;
    mach_timebase_info(&value);
    return value;
  }();
  double nanoseconds =
      static_cast<double>(mach_absolute_time()) * timebase.numer / timebase.denom;
  info.GetReturnValue().Set(nanoseconds / 1e9);
}

// Network.TimeSinceEpoch: seconds, fractional.
void WallTimeCallback(const FunctionCallbackInfo<Value>& info) {
  info.GetReturnValue().Set(std::chrono::duration<double>(
                                std::chrono::system_clock::now().time_since_epoch())
                                .count());
}

void LogErrorCallback(const FunctionCallbackInfo<Value>& info) {
  Log(@"ns:inspector: %s", tns::ToString(info.GetIsolate(), info[0]).c_str());
}

}  // namespace

MaybeLocal<Object> NsInspectorBinding(Local<Context> context) {
  Isolate* isolate = Isolate::GetCurrent();
  Local<Object> binding = Object::New(isolate);
  bool available = JsV8InspectorClient::ForIsolate(isolate) != nullptr;
  if (!binding
           ->Set(context, tns::ToV8String(isolate, "available"), v8::Boolean::New(isolate, available))
           .FromMaybe(false)) {
    return MaybeLocal<Object>();
  }

  const std::pair<const char*, FunctionCallback> natives[] = {
      {"attach", AttachCallback},
      {"checkDomain", CheckDomainCallback},
      {"passOn", PassOnCallback},
      {"addSubtype", AddSubtypeCallback},
      {"removeSubtype", RemoveSubtypeCallback},
      {"connections", ConnectionsCallback},
      {"send", SendCallback},
      {"wrapObject", WrapObjectCallback},
      {"unwrapObject", UnwrapObjectCallback},
      {"releaseObjectGroup", ReleaseObjectGroupCallback},
      {"addInspectedObject", AddInspectedObjectCallback},
      {"captureStackTrace", CaptureStackTraceCallback},
      {"monotonicTime", MonotonicTimeCallback},
      {"wallTime", WallTimeCallback},
      {"logError", LogErrorCallback},
  };
  for (const auto& native : natives) {
    Local<Function> function;
    if (!Function::New(context, native.second).ToLocal(&function) ||
        !binding->Set(context, tns::ToV8String(isolate, native.first), function).FromMaybe(false)) {
      return MaybeLocal<Object>();
    }
  }
  return binding;
}

}  // namespace v8_inspector
