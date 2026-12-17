#include <Foundation/Foundation.h>
#include <notify.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <tuple>

#include "src/debug/debug-interface.h"
#include "src/inspector/v8-console-message.h"
#include "src/inspector/v8-debugger.h"
#include "src/inspector/v8-inspector-impl.h"
#include "src/inspector/v8-inspector-session-impl.h"
#include "src/inspector/v8-runtime-agent-impl.h"
#include "src/inspector/v8-stack-trace-impl.h"

#include "ns/JsError.h"
#include "ns/loader/LoaderState.h"

#include "Caches.h"
#include "Helpers.h"
#include "HttpLoader.h"
#include "InspectorServer.h"
#include "JsV8InspectorClient.h"
#include "ModuleUrl.h"
#include "NativeScriptException.h"
#include "NativeScriptPlatform.h"
#include "RuntimeConfig.h"
#include "WorkerInspectorClient.h"
#include "include/libplatform/libplatform.h"
#include "third_party/json.hpp"
#include "utils.h"

using namespace v8;
using json = nlohmann::json;

namespace v8_inspector {

namespace {
// Build an 8-bit `StringView` directly over a `std::string`'s storage.
// V8 inspector messages on this side are ASCII/UTF-8 JSON, so the
// previous `std::string -> std::vector<uint16_t> -> StringView` path
// inflated each byte to two and then handed it to a 16-bit constructor.
// Going straight through the 8-bit constructor avoids that doubling AND
// dodges the libc++ deprecation that prompted the inspector's
// `UChar = uint16_t -> char16_t` switch.
StringView Make8BitStringView(const std::string& value) {
  return StringView(reinterpret_cast<const uint8_t*>(value.data()), value.size());
}

// Scheme advertised to the frontend for source maps the runtime can serve.
// Chrome DevTools never loads `file:` (or `data:`/`devtools:`) resources
// through the target -- PageResourceLoader routes those to the frontend host
// machine, which cannot see files on the device. Any other scheme is fetched
// with Network.loadNetworkResource, which we answer from disk.
constexpr const char* kSourceMapScheme = "nsruntime://";

// A disk path as a URL path: the way back decodes escapes, so a literal '%'
// (and anything else outside the path characters) must be escaped.
std::string EncodeUrlPath(const std::string& path) {
  static constexpr char kHex[] = "0123456789ABCDEF";
  std::string out;
  out.reserve(path.size());
  for (const char ch : path) {
    const auto c = static_cast<unsigned char>(ch);
    if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
        (c != 0 && strchr("-._~/!$&'()*+,;=:@", c) != nullptr)) {
      out += ch;
    } else {
      out += '%';
      out += kHex[c >> 4];
      out += kHex[c & 0xF];
    }
  }
  return out;
}

// Opt-out via nativescript.config.ts (serialized into the bundled
// package.json): `ios: { disableSourceMapURLRewrite: true }`, or the same key
// at the top level.
bool ShouldRewriteSourceMapURLs() {
  static bool disabled = []() {
    id ios = tns::Runtime::GetAppConfigValue("ios");
    id value = [ios isKindOfClass:[NSDictionary class]] ? ios[@"disableSourceMapURLRewrite"] : nil;
    if (value == nil) {
      value = tns::Runtime::GetAppConfigValue("disableSourceMapURLRewrite");
    }
    return value != nil && [value boolValue];
  }();
  return !disabled;
}

// Rewrites the sourceMapURL of outgoing Debugger.scriptParsed /
// Debugger.scriptFailedToParse events from a file url (or a url relative to
// the script's file url) to an absolute nsruntime:// url, so DevTools
// requests the map through the target instead of the frontend host.
std::string MaybeRewriteSourceMapURL(const std::string& message,
                                     const nativescript::common::LoaderConfig& config) {
  if (!ShouldRewriteSourceMapURLs()) {
    return message;
  }

  if (message.find("\"Debugger.scriptParsed\"") == std::string::npos &&
      message.find("\"Debugger.scriptFailedToParse\"") == std::string::npos) {
    return message;
  }

  auto parsed = json::parse(message, nullptr, false);
  if (parsed.is_discarded() || !parsed.contains("params")) {
    return message;
  }

  auto& params = parsed["params"];
  std::string sourceMapURL = params.value("sourceMapURL", "");
  if (sourceMapURL.empty() || sourceMapURL.rfind("data:", 0) == 0 ||
      sourceMapURL.rfind("http:", 0) == 0 || sourceMapURL.rfind("https:", 0) == 0 ||
      sourceMapURL.rfind(kSourceMapScheme, 0) == 0) {
    return message;
  }

  std::optional<std::string> path;
  if (sourceMapURL.rfind("file://", 0) == 0 || sourceMapURL.rfind("app:", 0) == 0) {
    path = tns::OriginToPath(sourceMapURL, config);
  } else if (sourceMapURL[0] == '/') {
    path = tns::OriginToPath("file://" + sourceMapURL, config);
  } else {
    // Relative to the script url, e.g. "bundle.js.map".
    const std::optional<std::string> scriptPath =
        tns::OriginToPath(params.value("url", ""), config);
    if (scriptPath) {
      path = tns::CanonicalFilePath(
          scriptPath->substr(0, scriptPath->rfind('/') + 1) + sourceMapURL, config);
    }
  }

  if (!path || path->empty()) {
    return message;
  }

  // Spelled as the script's own origin is (file:///app/... for an app file),
  // which does not change between installs. An app: origin has no file path
  // to carry, so the map's real path stands in.
  const std::string origin = tns::ReportedModuleUrl(*path, config);
  params["sourceMapURL"] = origin.rfind("file://", 0) == 0
                               ? kSourceMapScheme + origin.substr(strlen("file://"))
                               : kSourceMapScheme + EncodeUrlPath(*path);
  return parsed.dump();
}

// Echo the flat-protocol sessionId so the frontend routes the reply to the
// right (worker) session; root-session messages carry none.
json WithSessionId(json message, const std::string& sessionId) {
  if (!sessionId.empty()) {
    message["sessionId"] = sessionId;
  }
  return message;
}

// The IO stream helpers below follow Chromium (base::IsStringUTF8,
// base::TruncateUTF8ToByteSize, DevToolsStreamFile) so IO.read behaves the
// same as in Chrome for every client.

// Length of the well-formed UTF-8 sequence starting at data[i] (no overlongs,
// surrogates or code points past U+10FFFF), or 0 if it is ill-formed or cut
// off at `length`.
size_t DecodeUtf8(const uint8_t* data, size_t i, size_t length, uint32_t& codePoint) {
  uint8_t lead = data[i];
  if (lead < 0x80) {
    codePoint = lead;
    return 1;
  }
  if (lead < 0xC2 || lead > 0xF4) {
    return 0;
  }
  static constexpr uint32_t kMinCodePoint[] = {0, 0, 0x80, 0x800, 0x10000};
  size_t count = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2;
  uint32_t min = kMinCodePoint[count];
  codePoint = lead & (0x7F >> count);
  if (length - i < count) {
    return 0;
  }
  for (size_t k = 1; k < count; ++k) {
    uint8_t trail = data[i + k];
    if ((trail & 0xC0) != 0x80) {
      return 0;
    }
    codePoint = (codePoint << 6) | (trail & 0x3F);
  }
  if (codePoint < min || codePoint > 0x10FFFF || (codePoint >= 0xD800 && codePoint <= 0xDFFF)) {
    return 0;
  }
  return count;
}

// base::IsValidCharacter: excludes noncharacters as well as surrogates.
bool IsValidCharacter(uint32_t c) {
  return c < 0xD800 || (c >= 0xE000 && c < 0xFDD0) ||
         (c > 0xFDEF && c <= 0x10FFFF && (c & 0xFFFE) != 0xFFFE);
}

bool IsStringUTF8(const std::string& value) {
  const auto* data = reinterpret_cast<const uint8_t*>(value.data());
  for (size_t i = 0; i < value.size();) {
    uint32_t codePoint;
    size_t count = DecodeUtf8(data, i, value.size(), codePoint);
    if (count == 0 || !IsValidCharacter(codePoint)) {
      return false;
    }
    i += count;
  }
  return true;
}

// base::TruncateUTF8ToByteSize: the length of the longest prefix of
// data[0, length) that ends right after a valid character, or 0 if none does.
size_t TruncateUTF8ToByteSize(const uint8_t* data, size_t length) {
  for (size_t i = length; i-- > 0;) {
    uint32_t codePoint;
    size_t count = DecodeUtf8(data, i, length, codePoint);
    if (count != 0 && IsValidCharacter(codePoint)) {
      return i + count;
    }
  }
  return 0;
}

// CDP integers are int32: Chromium's protocol bindings reject anything else,
// though an integral double such as 5.0 still counts.
bool GetInt32(const json& value, long long& out) {
  if (!value.is_number()) {
    return false;
  }
  double number = value.get<double>();
  if (number != std::trunc(number) || number < INT32_MIN || number > INT32_MAX) {
    return false;
  }
  out = static_cast<long long>(number);
  return true;
}

// Network.setCacheDisabled's required boolean `cacheDisabled`, if present.
std::optional<bool> SetCacheDisabledParam(const json& message) {
  if (!message.is_object() || !message.contains("params") || !message["params"].is_object()) {
    return std::nullopt;
  }
  const json& params = message["params"];
  if (!params.contains("cacheDisabled") || !params["cacheDisabled"].is_boolean()) {
    return std::nullopt;
  }
  return params["cacheDisabled"].get<bool>();
}
}  // namespace

#define NOTIFICATION(name)                                 \
  [[NSString stringWithFormat:@"%@:NativeScript.Debug.%s", \
                              [[NSBundle mainBundle] bundleIdentifier], name] UTF8String]

#define LOG_DEBUGGER_PORT(port)                                                      \
  Log(@"NativeScript debugger has opened inspector socket on port %d for %@.", port, \
      [[NSBundle mainBundle] bundleIdentifier])

JsV8InspectorClient::JsV8InspectorClient(tns::Runtime* runtime)
    : runtime_(runtime),
      isolate_(runtime_->GetIsolate()),
      isolateWrapper_(isolate_),
      loaderConfig_(nativescript::common::loader::CaptureLoaderConfig(isolate_)),
      eventLoop_(runtime_->GetEventLoop()) {
  instance_ = this;
}

JsV8InspectorClient* JsV8InspectorClient::GetInstance() { return instance_; }

void JsV8InspectorClient::enableInspector(int argc, char** argv) {
  int waitForDebuggerSubscription;
  notify_register_dispatch(
      NOTIFICATION("WaitForDebugger"), &waitForDebuggerSubscription, dispatch_get_main_queue(),
      ^(int token) {
        this->StartDebuggerWait();
      });

  int attachRequestSubscription;
  notify_register_dispatch(
      NOTIFICATION("AttachRequest"), &attachRequestSubscription, dispatch_get_main_queue(),
      ^(int token) {
        // The CLI re-posts AttachRequest (every few seconds until it sees the
        // port, and again per debug session); answer each with the same port.
        if (this->listenPort_ == 0) {
          this->listenPort_ = InspectorServer::Init(
              [this](uint64_t connectionId, std::function<void(const std::string&)> sender) {
                this->onFrontendConnected(connectionId, sender);
              },
              [this](uint64_t connectionId) { this->onFrontendDisconnected(connectionId); },
              [this](uint64_t connectionId, const std::string& message) {
                this->onFrontendMessageReceived(connectionId, message);
              });
        }

        LOG_DEBUGGER_PORT(this->listenPort_);
        notify_post(NOTIFICATION("ReadyForAttach"));
      });

  notify_post(NOTIFICATION("AppLaunching"));

  for (int i = 1; i < argc; i++) {
    BOOL startListening = NO;
    BOOL shouldWaitForDebugger = NO;

    if (strcmp(argv[i], "--nativescript-debug-brk") == 0) {
      shouldWaitForDebugger = YES;
    } else if (strcmp(argv[i], "--nativescript-debug-start") == 0) {
      startListening = YES;
    }

    if (startListening || shouldWaitForDebugger) {
      notify_post(NOTIFICATION("AttachRequest"));
      if (shouldWaitForDebugger) {
        notify_post(NOTIFICATION("WaitForDebugger"));
      }

      break;
    }
  }

  CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
  notify_cancel(waitForDebuggerSubscription);

  while (this->IsWaitingForDebugger()) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
  }
  bool pauseBeforeApp;
  {
    std::lock_guard<std::mutex> lock(this->debuggerWaitMutex_);
    pauseBeforeApp = this->debuggerWait_.pauseBeforeApp;
  }
  if (pauseBeforeApp) {
    this->PauseBeforeApp();
  }
}

void JsV8InspectorClient::StartDebuggerWait() {
  {
    std::lock_guard<std::mutex> lock(this->debuggerWaitMutex_);
    if (this->debuggerWait_.waiting) {
      return;
    }
    this->debuggerWait_.waiting = true;
    for (uint64_t connectionId : this->debuggerWait_.connected) {
      this->HoldForDebuggerLocked(connectionId);
    }
  }
  NSLog(@"NativeScript waiting for debugger.");

  uint64_t waitNs = InspectorTimeoutNs("NS_INSPECTOR_DEBUG_BRK_WAIT_MS", 30000);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, waitNs), dispatch_get_main_queue(), ^{
    std::lock_guard<std::mutex> lock(this->debuggerWaitMutex_);
    this->debuggerWait_.deadlinePassed = true;
    if (this->debuggerWait_.waiting && this->debuggerWait_.holders.empty()) {
      this->debuggerWait_.waiting = false;
      NSLog(@"NativeScript waiting for debugger timeout elapsed. Continuing execution.");
    }
  });
}

bool JsV8InspectorClient::IsWaitingForDebugger() {
  std::lock_guard<std::mutex> lock(this->debuggerWaitMutex_);
  return this->debuggerWait_.waiting;
}

void JsV8InspectorClient::HoldForDebuggerLocked(uint64_t connectionId) {
  this->debuggerWait_.holders.insert(connectionId);
  // For frontends that never send Runtime.runIfWaitingForDebugger: long enough
  // to enable the debugger.
  uint64_t holdNs = InspectorTimeoutNs("NS_INSPECTOR_DEBUG_BRK_HOLD_MS", 3000);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, holdNs), dispatch_get_main_queue(), ^{
    // One that left is not ready; its queued disconnect stops the hold.
    std::lock_guard<std::mutex> lock(this->debuggerWaitMutex_);
    if (this->debuggerWait_.connected.count(connectionId) != 0) {
      this->StopHoldingLocked(connectionId, true);
    }
  });
}

void JsV8InspectorClient::StopHolding(uint64_t connectionId, bool ready) {
  std::lock_guard<std::mutex> lock(this->debuggerWaitMutex_);
  this->StopHoldingLocked(connectionId, ready);
}

void JsV8InspectorClient::StopHoldingLocked(uint64_t connectionId, bool ready) {
  DebuggerWait& wait = this->debuggerWait_;
  if (!wait.waiting || wait.holders.erase(connectionId) == 0) {
    return;
  }
  wait.anyReady |= ready;
  if (!wait.holders.empty()) {
    return;
  }
  if (wait.anyReady) {
    wait.waiting = false;
    wait.pauseBeforeApp = true;
  } else if (wait.deadlinePassed) {
    wait.waiting = false;
    NSLog(@"NativeScript waiting for debugger timeout elapsed. Continuing execution.");
  }
}

void JsV8InspectorClient::onFrontendConnected(uint64_t connectionId,
                                              std::function<void(const std::string&)> sender) {
  {
    std::lock_guard<std::mutex> lock(this->debuggerWaitMutex_);
    this->debuggerWait_.connected.insert(connectionId);
    // Past the deadline the wait only lets earlier frontends finish.
    if (this->debuggerWait_.waiting && !this->debuggerWait_.deadlinePassed) {
      this->HoldForDebuggerLocked(connectionId);
    }
  }
  {
    std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
    this->targetStates_[connectionId] = TargetState();
  }
  this->Enqueue({connectionId, InspectorQueue::Item::Kind::kConnect});

  // Last: a broadcast can use the sender at once, and its failure disconnects
  // the frontend, which must come after all of the above.
  {
    std::lock_guard<std::mutex> lock(this->frontendsMutex_);
    this->frontends_[connectionId] = std::move(sender);
  }
}

void JsV8InspectorClient::onFrontendDisconnected(uint64_t connectionId) {
  // Workers drop the frontend's sessions; their remaining output for it is
  // dropped by SendToConnection.
  {
    std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
    this->targetStates_.erase(connectionId);
    for (auto& entry : this->workerTargets_) {
      entry.second.client->PushDisconnect(connectionId);
    }
  }
  {
    std::lock_guard<std::mutex> lock(this->frontendsMutex_);
    this->frontends_.erase(connectionId);
  }
  {
    std::lock_guard<std::mutex> lock(this->debuggerWaitMutex_);
    this->debuggerWait_.connected.erase(connectionId);
  }

  // Resource stream handles only have meaning to the frontend that opened
  // them, so drop any streams it never closed via IO.close.
  {
    std::lock_guard<std::mutex> lock(this->resourceStreamsMutex_);
    for (auto it = this->resourceStreams_.begin(); it != this->resourceStreams_.end();) {
      if (it->second.connectionId == connectionId) {
        it = this->resourceStreams_.erase(it);
      } else {
        ++it;
      }
    }
  }

  // Its Network.setCacheDisabled lasts only as long as the connection.
  tns::SetModuleHttpCacheDisabledBy(connectionId, false);

  // Free the process-global trace controller for other frontends.
  {
    std::lock_guard<std::mutex> lock(this->tracingMutex_);
    if (this->tracingOwner_ == connectionId) {
      this->tracingOwner_ = 0;
      tracing_agent_->stopAndDiscard();
    }
  }

  this->Enqueue({connectionId, InspectorQueue::Item::Kind::kDisconnect});
}

void JsV8InspectorClient::onFrontendMessageReceived(uint64_t connectionId,
                                                    const std::string& message) {
  // Single parse, on the socket thread, used for routing and fast paths.
  auto parsed = json::parse(message, nullptr, false);
  std::string sessionId;
  std::string method;
  long long msgId = -1;
  if (!parsed.is_discarded() && parsed.is_object()) {
    if (parsed.contains("sessionId") && parsed["sessionId"].is_string()) {
      sessionId = parsed["sessionId"].get<std::string>();
    }
    if (parsed.contains("method") && parsed["method"].is_string()) {
      method = parsed["method"].get<std::string>();
    }
    if (parsed.contains("id") && parsed["id"].is_number()) {
      msgId = parsed["id"].get<long long>();
    }
  }

  // Network.loadNetworkResource and IO.read/IO.close are filesystem-only and
  // session-agnostic (DevTools sends them on whichever session owns the
  // script whose source map it wants). Serve them right here so they work
  // for any session — even while the main isolate is paused.
  if (method == "Network.loadNetworkResource") {
    std::string url;
    if (parsed.contains("params") && parsed["params"].contains("url") &&
        parsed["params"]["url"].is_string()) {
      url = parsed["params"]["url"].get<std::string>();
    }
    this->HandleLoadNetworkResource(connectionId, static_cast<int>(msgId), url, sessionId);
    return;
  }

  if (method == "IO.read" || method == "IO.close") {
    std::string handle;
    std::optional<long long> offset;
    std::optional<long long> size;
    bool validParams = true;
    if (parsed.contains("params") && parsed["params"].is_object()) {
      const auto& params = parsed["params"];
      if (params.contains("handle")) {
        validParams &= params["handle"].is_string();
        if (params["handle"].is_string()) {
          handle = params["handle"].get<std::string>();
        }
      }
      for (auto [name, value] : {std::pair{"offset", &offset}, std::pair{"size", &size}}) {
        if (params.contains(name)) {
          long long parsedValue = 0;
          validParams &= GetInt32(params[name], parsedValue);
          *value = parsedValue;
        }
      }
    }

    if (!validParams) {
      json error = {{"id", msgId},
                    {"error", {{"code", -32602}, {"message", "Invalid parameters"}}}};
      this->SendToConnection(connectionId, WithSessionId(error, sessionId).dump());
    } else if (method == "IO.read") {
      this->HandleIORead(connectionId, static_cast<int>(msgId), handle, offset, size, sessionId);
    } else {
      this->HandleIOClose(connectionId, static_cast<int>(msgId), handle, sessionId);
    }
    return;
  }

  // The module HTTP cache is process-wide, so these take effect here, from
  // any session and while any isolate is paused. A main-session message then
  // goes on to the JS Network domain handler as usual, which answers it;
  // DispatchPastJsDomains answers it when there is none. Worker sessions
  // have no JS domain handlers, so they are answered here. A sessionId that
  // names no worker of this frontend changes nothing and is left to
  // RouteToWorker's "Session not found". A clear that failed is answered here
  // for every session, since the domain handler cannot tell.
  if ((method == "Network.setCacheDisabled" || method == "Network.clearBrowserCache") &&
      (sessionId.empty() || this->HasWorkerSession(connectionId, sessionId))) {
    const std::optional<bool> cacheDisabled = SetCacheDisabledParam(parsed);
    const bool valid = method == "Network.clearBrowserCache" || cacheDisabled.has_value();
    if (method == "Network.clearBrowserCache") {
      const tns::CacheOpResult cleared = tns::ClearModuleHttpCache();
      if (!cleared.ok) {
        if (msgId >= 0) {
          json error = {{"id", msgId}, {"error", {{"code", -32000}, {"message", cleared.error}}}};
          this->SendRawToConnection(connectionId, WithSessionId(error, sessionId).dump());
        }
        return;
      }
    } else if (valid) {
      tns::SetModuleHttpCacheDisabledBy(connectionId, *cacheDisabled);
    }
    if (!sessionId.empty()) {
      if (msgId >= 0) {
        json reply = valid ? json{{"id", msgId}, {"result", json::object()}}
                           : json{{"id", msgId},
                                  {"error", {{"code", -32602}, {"message", "Invalid parameters"}}}};
        this->SendRawToConnection(connectionId, WithSessionId(reply, sessionId).dump());
      }
      return;
    }
  }

  // The Tracing domain never touches the isolate, so it is answered here
  // instead of on the main-thread message queue: flushing a large trace to the
  // frontend must not wait for (or block) JS. The dataCollected chunks are
  // pre-serialized by the trace writer and cannot carry a sessionId without
  // re-parsing them, so only the main session is served; V8 traces the whole
  // process anyway. The controller is process-global too, so one frontend
  // owns it from Tracing.start until its Tracing.end or disconnect.
  if (sessionId.empty() && method == "Tracing.start") {
    std::vector<std::string> categories;
    double bufferSizeInKb = 0;

    const json* traceConfig = nullptr;
    if (parsed.contains("params") && parsed["params"].is_object()) {
      const auto& params = parsed["params"];
      if (params.contains("traceConfig") && params["traceConfig"].is_object()) {
        traceConfig = &params["traceConfig"];
      } else if (params.contains("categories") && params["categories"].is_array()) {
        // deprecated flat format
        traceConfig = &params;
      }
    }

    if (traceConfig != nullptr) {
      const char* categoriesKey =
          traceConfig->contains("includedCategories") ? "includedCategories" : "categories";
      if (traceConfig->contains(categoriesKey) && (*traceConfig)[categoriesKey].is_array()) {
        for (const auto& category : (*traceConfig)[categoriesKey]) {
          if (category.is_string()) {
            categories.push_back(category.get<std::string>());
          }
        }
      }
      if (traceConfig->contains("traceBufferSizeInKb") &&
          (*traceConfig)["traceBufferSizeInKb"].is_number()) {
        bufferSizeInKb = (*traceConfig)["traceBufferSizeInKb"].get<double>();
      }
    }

    json reply = {{"id", msgId}};
    {
      std::lock_guard<std::mutex> lock(this->tracingMutex_);
      if (this->tracingOwner_ == 0 && tracing_agent_->start(categories, bufferSizeInKb)) {
        this->tracingOwner_ = connectionId;
        reply["result"] = json::object();
      } else {
        reply["error"] = {{"code", -32000}, {"message", "Tracing is already started"}};
      }
    }
    this->SendRawToConnection(connectionId, reply.dump());
    return;
  }

  if (sessionId.empty() && method == "Tracing.end") {
    tns::inspector::TracingAgentImpl::Result trace;
    bool ended;
    {
      std::lock_guard<std::mutex> lock(this->tracingMutex_);
      ended = this->tracingOwner_ == connectionId && tracing_agent_->end(trace);
      if (ended) {
        this->tracingOwner_ = 0;
      }
    }
    if (!ended) {
      json error = {{"id", msgId},
                    {"error", {{"code", -32000}, {"message", "Tracing is not started"}}}};
      this->SendRawToConnection(connectionId, error.dump());
      return;
    }

    // The ack must reach the frontend before the events it asked for.
    json ack = {{"id", msgId}, {"result", json::object()}};
    this->SendRawToConnection(connectionId, ack.dump());
    for (const auto& traceMessage : trace.messages) {
      this->SendRawToConnection(connectionId, traceMessage);
    }
    json complete = {{"method", "Tracing.tracingComplete"},
                     {"params", {{"dataLossOccurred", trace.dataLossOccurred}}}};
    this->SendRawToConnection(connectionId, complete.dump());
    return;
  }

  // Messages carrying a sessionId belong to a worker target (flat-session
  // protocol); route them to the worker's own thread.
  if (!sessionId.empty()) {
    this->RouteToWorker(connectionId, sessionId, method, msgId, message);
    return;
  }

  this->Enqueue(InspectorQueue::Message(connectionId, method, message));
}

void JsV8InspectorClient::Enqueue(InspectorQueue::Item item) {
  // The runtime is gone, and nothing will drain the queue again.
  if (eventLoop_->IsStopped()) {
    return;
  }

  bool interrupting = item.interrupting;
  this->messages_.Push(std::move(item));
  this->ScheduleMessageDrain();

  // Whichever comes first dispatches it: the drain, or JS that keeps the
  // runtime thread too busy to drain.
  if (interrupting) {
    tns::IsolatePin pin = isolateWrapper_.Pin();
    if (!pin) {
      return;
    }
    isolate_->RequestInterrupt(
        [](Isolate* isolate, void* data) {
          auto* client = static_cast<JsV8InspectorClient*>(data);
          for (const auto& item : client->messages_.TakeInterrupting()) {
            if (item.kind == InspectorQueue::Item::Kind::kConnect) {
              client->sessions_->Connect(client->inspector_.get(), item.connectionId);
            } else {
              client->sessions_->Dispatch(item.connectionId, item.method, item.message);
            }
          }
        },
        this);
  }
}

void JsV8InspectorClient::ScheduleMessageDrain() {
  // Bare: the drain must not wait for the Locker when a pause on another
  // thread will pump the queue anyway.
  if (this->drainScheduled_.exchange(true)) {
    return;
  }
  eventLoop_->PostInternalBare([this]() { this->DrainMessages(); });
}

void JsV8InspectorClient::DrainMessages() {
  // Before taking anything: what arrives from here on schedules a new drain.
  this->drainScheduled_ = false;
  // A command can spin the runloop; what arrives meanwhile waits for it.
  if (this->draining_) {
    return;
  }
  this->draining_ = true;
  // Also when a native exception from evaluated code unwinds the drain.
  std::unique_ptr<bool, void (*)(bool*)> drained(&this->draining_,
                                                 [](bool* draining) { *draining = false; });

  InspectorQueue::Item item;
  while (true) {
    // A running pause loop pumps the queue itself, and schedules a drain once
    // it has exited for anything that arrives after its last pump.
    if (runningPauseLoop_) {
      break;
    }
    v8::Locker locker(isolate_);
    // The Locker may have been lost to a thread that paused and then let go
    // of it, e.g. in a native call evaluated while paused.
    if (runningPauseLoop_) {
      break;
    }
    sessions_->DestroyClosed();
    if (!this->messages_.Take(item)) {
      break;
    }
    this->HandleQueued(item);
  }
}

void JsV8InspectorClient::HandleQueued(const InspectorQueue::Item& item) {
  switch (item.kind) {
    case InspectorQueue::Item::Kind::kConnect:
      sessions_->Connect(inspector_.get(), item.connectionId);
      break;
    case InspectorQueue::Item::Kind::kDisconnect:
      for (auto& entry : this->jsDomainEnablers_) {
        entry.second.erase(item.connectionId);
      }
      for (auto& entry : this->rememberedEnables_) {
        entry.second.erase(item.connectionId);
      }
      for (auto& entry : this->jsDomainLastCommands_) {
        entry.second.erase(item.connectionId);
      }
      for (auto it = this->pendingJsReplies_.begin(); it != this->pendingJsReplies_.end();) {
        it = it->second.connectionId == item.connectionId ? this->pendingJsReplies_.erase(it)
                                                           : std::next(it);
      }
      sessions_->Disconnect(item.connectionId);
      // After the session: a hook that pauses must not hold the app for a
      // frontend that is gone.
      this->NotifyJsDomainsClosed(item.connectionId);
      this->StopHolding(item.connectionId, false);
      break;
    case InspectorQueue::Item::Kind::kMessage:
      this->DispatchFrontendMessage(item.connectionId, item.message);
      break;
  }
}

bool JsV8InspectorClient::HasWorkerSession(uint64_t connectionId, const std::string& sessionId) {
  std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
  return this->targetStates_.count(connectionId) != 0 && this->workerTargets_.count(sessionId) != 0;
}

void JsV8InspectorClient::RouteToWorker(uint64_t connectionId, const std::string& sessionId,
                                        const std::string& method, long long msgId,
                                        const std::string& message) {
  std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
  // The worker was already told this frontend disconnected; a message now
  // would recreate its session.
  if (this->targetStates_.count(connectionId) == 0) {
    return;
  }

  auto it = this->workerTargets_.find(sessionId);
  if (it == this->workerTargets_.end()) {
    // The worker died (Target.detachedFromTarget was sent) or never existed.
    if (msgId >= 0) {
      json error = {{"id", msgId},
                    {"sessionId", sessionId},
                    {"error", {{"code", -32001}, {"message", "Session not found"}}}};
      this->SendRawToConnection(connectionId, error.dump());
    }
    return;
  }

  // The worker isolate is guaranteed alive while we hold the registry lock
  // (teardown unregisters before disposing it).
  it->second.client->PushMessage(connectionId, method, message);
}

void JsV8InspectorClient::init() {
  if (inspector_ != nullptr) {
    return;
  }

  Isolate* isolate = isolate_;

  Local<Context> context = isolate->GetEnteredOrMicrotaskContext();

  inspector_ = V8Inspector::create(isolate, this);

  // Named so the DevTools console context selector has a label for the main
  // isolate alongside the worker contexts (which are named by script url).
  static const std::string mainContextName = "main";
  inspector_->contextCreated(v8_inspector::V8ContextInfo(
      context, JsV8InspectorClient::contextGroupId, Make8BitStringView(mainContextName)));

  context_.Reset(isolate, context);

  sessions_ = std::make_unique<InspectorSessions>(
      isolate, JsV8InspectorClient::contextGroupId,
      [this](uint64_t connectionId, const std::string& message) {
        this->SendToConnection(connectionId, message);
      });

  tracing_agent_.reset(new tns::inspector::TracingAgentImpl());
}

void JsV8InspectorClient::connect(int argc, char** argv) { this->enableInspector(argc, argv); }

void JsV8InspectorClient::runMessageLoopOnPause(int contextGroupId) {
  if (runningPauseLoop_) {
    return;
  }
  runningPauseLoop_ = true;
  pauseTerminated_ = false;
  sessions_->PauseStarted();

  bool shouldWait = false;
  while (!pauseTerminated_) {
    InspectorQueue::Item item;
    if (this->messages_.Take(item)) {
      // A disconnect here may end the pause: once no frontend has the
      // debugger enabled, V8 calls quitMessageLoopOnPause.
      this->HandleQueued(item);
      shouldWait = false;
    } else {
      shouldWait = true;
    }

    // JS frames are on the stack, so only nestable v8 foreground tasks may
    // run; everything else fires from its own wakeup after resume. Lookup,
    // never create: a create here could mint a registry entry for an isolate
    // whose runtime is already gone
    auto eventLoop = tns::NativeScriptPlatform::Instance()->LookupEventLoop(isolate_);
    if (eventLoop != nullptr) {
      // A task's microtask checkpoint would run promise callbacks while
      // paused.
      Isolate::SuppressMicrotaskExecutionScope noMicrotasks(isolate_);
      eventLoop->RunNestableV8Tasks();
    }
    if (shouldWait && !pauseTerminated_) {
      this->messages_.Wait();
    }
  }

  sessions_->PauseEnded();
  runningPauseLoop_ = false;
  this->ScheduleMessageDrain();
}

void JsV8InspectorClient::quitMessageLoopOnPause() { pauseTerminated_ = true; }

// V8 stamps console messages and exceptions with it; its default is 0.
double JsV8InspectorClient::currentTimeMS() {
  return std::chrono::duration<double, std::milli>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

void JsV8InspectorClient::SendToConnection(uint64_t connectionId, const std::string& message) {
  this->SendRawToConnection(connectionId, MaybeRewriteSourceMapURL(message, *loaderConfig_));
}

void JsV8InspectorClient::SendRawToConnection(uint64_t connectionId, const std::string& message) {
  std::function<void(const std::string&)> sender;
  {
    std::lock_guard<std::mutex> lock(this->frontendsMutex_);
    auto it = this->frontends_.find(connectionId);
    if (it == this->frontends_.end()) {
      return;
    }
    sender = it->second;
  }
  sender(message);
}

void JsV8InspectorClient::SendToAll(const std::string& message) {
  std::vector<std::function<void(const std::string&)>> senders;
  {
    std::lock_guard<std::mutex> lock(this->frontendsMutex_);
    for (const auto& entry : this->frontends_) {
      senders.push_back(entry.second);
    }
  }
  for (const auto& sender : senders) {
    sender(message);
  }
}

void JsV8InspectorClient::DispatchFrontendMessage(uint64_t connectionId,
                                                  const std::string& message) {
  // The frontend disconnected (or is disconnecting) after sending this.
  if (!sessions_->Has(connectionId)) {
    return;
  }

  auto json_message = json::parse(message, nullptr, false);
  if (json_message.is_discarded() || !json_message.is_object() ||
      !json_message.contains("method") || !json_message["method"].is_string()) {
    NSLog(@"Inspector failed to parse incoming message: %s", message.c_str());
    return;
  }
  std::string method = json_message["method"];

  // Note: the Tracing domain is handled in onFrontendMessageReceived, so it
  // never waits on the message queue or for the isolate.

  Isolate* isolate = isolate_;
  Isolate::Scope isolate_scope(isolate);
  v8::HandleScope handle_scope(isolate);
  Local<Context> context = tns::Caches::Get(isolate)->GetContext();
  // Conversions below (tns::ToString on a non-string, JSON::Parse/Stringify)
  // reach V8 APIs that read the entered context; without one they dereference
  // an empty Local<Context>.
  Context::Scope context_scope(context);
  bool success;

  // livesync uses the inspector socket for HMR/LiveSync...
  if (method == "Page.reload") {
    success = tns::LiveSync(this->isolate_);
    if (!success) {
      NSLog(@"LiveSync failed");
    }
    // todo: should we return here, or is it OK to pass onto a possible Page.reload domain handler?
  }

  // Note: Network.loadNetworkResource and IO.read/IO.close are handled
  // earlier, in onFrontendMessageReceived, so they also work for worker
  // sessions and while this (main) isolate is paused.

  // Chrome DevTools discovers worker targets through the Target domain: its
  // ChildTargetManager sends Target.setAutoAttach {flatten: true} right
  // after connecting and expects Target.attachedToTarget events for every
  // worker. V8's inspector doesn't implement this embedder domain.
  if (method == "Target.setAutoAttach") {
    bool autoAttach = json_message.contains("params") &&
                      json_message["params"].contains("autoAttach") &&
                      json_message["params"]["autoAttach"].is_boolean() &&
                      json_message["params"]["autoAttach"].get<bool>();

    json response = {{"id", json_message["id"]}, {"result", json::object()}};
    this->SendRawToConnection(connectionId, response.dump());

    std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
    auto it = this->targetStates_.find(connectionId);
    if (it != this->targetStates_.end()) {
      it->second.autoAttach = autoAttach;
      if (autoAttach) {
        this->AnnounceWorkerTargetsLocked(connectionId, it->second);
      }
    }
    return;
  }

  // Ack the rest of the Target methods DevTools may send so they don't
  // produce method-not-found errors from the V8 session.
  if (method == "Target.setDiscoverTargets" || method == "Target.setRemoteLocations" ||
      method == "Target.detachFromTarget") {
    json response = {{"id", json_message["id"]}, {"result", json::object()}};
    this->SendRawToConnection(connectionId, response.dump());
    return;
  }

  // parse incoming message as JSON
  Local<Value> arg;
  success = v8::JSON::Parse(context, tns::ToV8String(isolate, message)).ToLocal(&arg);

  // stop processing invalid messages
  if (!success) {
    NSLog(@"Inspector failed to parse incoming message: %s", message.c_str());
    // ignore failures to parse.
    return;
  }

  // ns:inspector sees every command V8 does not implement first, and answers
  // or passes it on; __registerDomainDispatcher handlers come after it.
  if (!this->jsDomainRouter_.IsEmpty() && arg->IsObject() &&
      !V8InspectorSession::canDispatchMethod(Make8BitStringView(method))) {
    size_t dot = method.find('.');
    std::string domain = method.substr(0, dot);
    std::string command = dot == std::string::npos ? std::string() : method.substr(dot + 1);
    // The legacy dispatcher no longer hears from this frontend, whoever
    // answers. Before the router runs: a listener may pause, and an enable
    // the frontend sends meanwhile must stand.
    if (command == "disable") {
      this->jsDomainEnablers_[domain].erase(connectionId);
    }
    if (this->DispatchToJsDomain(connectionId, context, arg.As<Object>(), domain, command,
                                 message)) {
      return;
    }
    // A handler may have paused, and the frontend left meanwhile.
    if (!sessions_->Has(connectionId)) {
      return;
    }
  }

  this->DispatchPastJsDomains(connectionId, message, json_message, arg, context, true);
}

void JsV8InspectorClient::PassOnFromJsDomain(uint64_t connectionId, const std::string& message) {
  if (!sessions_->Has(connectionId)) {
    return;
  }
  auto json_message = json::parse(message, nullptr, false);
  if (json_message.is_discarded() || !json_message.is_object() ||
      !json_message.contains("method") || !json_message["method"].is_string()) {
    return;
  }
  Isolate* isolate = isolate_;
  HandleScope handle_scope(isolate);
  Local<Context> context = tns::Caches::Get(isolate)->GetContext();
  Context::Scope context_scope(context);
  Local<Value> arg;
  if (!v8::JSON::Parse(context, tns::ToV8String(isolate, message)).ToLocal(&arg)) {
    return;
  }
  // Called from JS: running microtasks here would run them in the middle of
  // its caller.
  this->DispatchPastJsDomains(connectionId, message, json_message, arg, context, false);
}

void JsV8InspectorClient::DispatchPastJsDomains(uint64_t connectionId, const std::string& message,
                                                json json_message, Local<Value> arg,
                                                Local<Context> context, bool checkpoint) {
  Isolate* isolate = isolate_;
  std::string method = json_message["method"];
  size_t dot = method.find('.');
  std::string domain = method.substr(0, dot);
  std::string command = dot == std::string::npos ? std::string() : method.substr(dot + 1);
  bool success;
  // An enable a disable sent meanwhile overtook, which must leave no trace.
  bool overtaken = false;

  // Pass incoming message to a registerd domain handler if any
  if (!arg.IsEmpty() && arg->IsObject()) {
    // Counted before the handler is looked up: the lookup may run a getter
    // that loads ns:inspector and pauses, and a disable the frontend sends
    // meanwhile must win over this enable.
    bool jsDomain = !V8InspectorSession::canDispatchMethod(Make8BitStringView(method));
    bool counting = command == "enable" && jsDomain;
    // A disable forgets the frontend's enables before any handler code runs:
    // that code may load ns:inspector, which takes over whatever enables it
    // finds.
    bool forgotten = false;
    uint64_t commandMark = 0;
    if (jsDomain && (counting || command == "disable")) {
      commandMark = ++this->lastEnablerGeneration_;
      this->jsDomainLastCommands_[domain][connectionId] = commandMark;
    }
    if (command == "disable" && jsDomain) {
      forgotten = this->rememberedEnables_[domain].erase(connectionId) != 0;
      this->jsDomainEnablers_[domain].erase(connectionId);
    }
    uint64_t generation = 0;
    if (counting) {
      auto& enablers = this->jsDomainEnablers_[domain];
      auto it = enablers.find(connectionId);
      if (it == enablers.end()) {
        it = enablers.emplace(connectionId, JsDomainEnabler{++this->lastEnablerGeneration_}).first;
      }
      it->second.unanswered++;
      generation = it->second.generation;
    }

    Local<Object> domainDebugger;
    Local<Object> argObject = arg.As<Object>();
    Local<v8::Function> domainMethodFunc =
        v8_inspector::GetDebuggerFunctionFromObject(context, argObject, domainDebugger);

    bool hasHandler = !domainMethodFunc.IsEmpty() && domainMethodFunc->IsFunction();
    bool enabling = counting && hasHandler;
    if (counting && !hasHandler) {
      overtaken = !this->SettleJsDomainEnable(context, domain, connectionId, generation, false);
    }

    if (hasHandler && command == "disable") {
      if (!this->jsDomainEnablers_[domain].empty()) {
        json response = {{"id", json_message["id"]}, {"result", json::object()}};
        this->SendRawToConnection(connectionId, response.dump());
        return;
      }
    }

    int64_t handlerId = 0;
    if (hasHandler) {
      handlerId = ++this->lastJsRequestId_;
      this->pendingJsReplies_[handlerId] = {connectionId, json_message["id"],
                                            enabling ? domain : std::string(), generation};
      argObject
          ->Set(context, tns::ToV8String(isolate, "id"),
                v8::Number::New(isolate, static_cast<double>(handlerId)))
          .Check();
    }

    Local<Value> result;
    std::optional<std::string> thrownMessage;
    success = this->CallDomainHandlerFunction(context, domainMethodFunc, argObject, domainDebugger,
                                              result, thrownMessage);

    if (success) {
      auto returnString =
          GetReturnMessageFromDomainHandlerResult(result, json_message["id"]);

      // Otherwise the handler answers later, and that answer settles it. A
      // handler that already answered through __inspectorSendEvent was
      // settled and replied to there.
      if (returnString.size() > 0 && this->pendingJsReplies_.erase(handlerId) != 0) {
        if (enabling) {
          this->SettleJsDomainEnable(context, domain, connectionId, generation, true);
        }
        this->SendToConnection(connectionId, returnString);
      }
      return;
    }
    bool pending = this->pendingJsReplies_.erase(handlerId) != 0;
    if (enabling && pending) {
      this->SettleJsDomainEnable(context, domain, connectionId, generation, false);
    }
    // A legacy disable that failed leaves the enable it forgot, unless the
    // frontend sent another enable or disable while the handler ran. The
    // handler may have loaded ns:inspector, whose router then takes it.
    if (forgotten && hasHandler) {
      auto commands = this->jsDomainLastCommands_.find(domain);
      if (commands != this->jsDomainLastCommands_.end()) {
        auto last = commands->second.find(connectionId);
        if (last != commands->second.end() && last->second == commandMark) {
          if (this->jsDomainRouter_.IsEmpty()) {
            this->rememberedEnables_[domain].insert(connectionId);
          } else if (sessions_->Has(connectionId)) {
            this->NotifyJsDomainEnabled(context, connectionId, domain);
          }
        }
      }
    }

    // The handler owns the command, so V8, which does not know the domain,
    // must not answer it instead.
    if (thrownMessage.has_value()) {
      if (pending) {
        json error = {{"id", json_message["id"]},
                      {"error", {{"code", -32000}, {"message", *thrownMessage}}}};
        this->SendRawToConnection(connectionId, error.dump());
      }
      return;
    }
  }

  // An enable no legacy handler took: kept for ns:inspector until it loads,
  // and from then recorded by its router, which passed it on unanswered. A
  // disable forgot it before any handler code ran.
  if (command == "enable" && !overtaken &&
      !V8InspectorSession::canDispatchMethod(Make8BitStringView(method))) {
    if (!this->jsDomainRouter_.IsEmpty()) {
      if (sessions_->Has(connectionId)) {
        this->NotifyJsDomainEnabled(context, connectionId, domain);
      }
    } else {
      this->rememberedEnables_[domain].insert(connectionId);
    }
  }

  // Applied in onFrontendMessageReceived. V8 does not know the Network domain
  // and would answer method-not-found.
  if (method == "Network.setCacheDisabled" || method == "Network.clearBrowserCache") {
    if (!json_message.contains("id")) {
      return;
    }
    const bool valid =
        method == "Network.clearBrowserCache" || SetCacheDisabledParam(json_message).has_value();
    json reply = valid ? json{{"id", json_message["id"]}, {"result", json::object()}}
                       : json{{"id", json_message["id"]},
                              {"error", {{"code", -32602}, {"message", "Invalid parameters"}}}};
    this->SendRawToConnection(connectionId, reply.dump());
    return;
  }

  // if no handler handled the message successfully, fall-through to the default V8 implementation
  sessions_->Dispatch(connectionId, method, message);

  // Follows the frontend's setup commands, Debugger.enable among them.
  if (method == "Runtime.runIfWaitingForDebugger") {
    this->StopHolding(connectionId, true);
  }

  // Runs what the command queued. Not while paused, as in Chrome: it would
  // also run the app's own promise callbacks in the middle of paused JS.
  if (checkpoint && !runningPauseLoop_) {
    isolate->PerformMicrotaskCheckpoint();
  }
}

JsV8InspectorClient* JsV8InspectorClient::ForIsolate(Isolate* isolate) {
  JsV8InspectorClient* client = instance_;
  return client != nullptr && client->isolateWrapper_.BelongsTo(isolate) ? client : nullptr;
}

std::vector<std::pair<std::string, uint64_t>> JsV8InspectorClient::SetJsDomainRouter(
    Local<Object> router) {
  this->jsDomainRouter_.Reset(isolate_, router);
  std::set<std::pair<std::string, uint64_t>> enabled;
  for (const auto& entry : this->rememberedEnables_) {
    for (uint64_t connectionId : entry.second) {
      enabled.emplace(entry.first, connectionId);
    }
  }
  this->rememberedEnables_.clear();
  // A legacy enable is never remembered; one still unanswered tells the
  // router once it succeeds.
  for (const auto& entry : this->jsDomainEnablers_) {
    for (const auto& enabler : entry.second) {
      if (enabler.second.succeeded) {
        enabled.emplace(entry.first, enabler.first);
      }
    }
  }
  std::vector<std::pair<std::string, uint64_t>> result;
  for (const auto& entry : enabled) {
    if (sessions_->Has(entry.second)) {
      result.push_back(entry);
    }
  }
  return result;
}

bool JsV8InspectorClient::IsRuntimeDomain(const std::string& name) {
  // The runtime answers these before any JS domain is asked.
  static const char* kNativeDomains[] = {"IO", "Target", "Tracing"};
  bool native = std::any_of(std::begin(kNativeDomains), std::end(kNativeDomains),
                            [&](const char* domain) { return name == domain; });
  return native || V8InspectorSession::canDispatchMethod(Make8BitStringView(name + ".enable"));
}

std::vector<uint64_t> JsV8InspectorClient::Connections() {
  std::vector<uint64_t> connections;
  std::lock_guard<std::mutex> lock(this->frontendsMutex_);
  for (const auto& entry : this->frontends_) {
    if (sessions_->Has(entry.first)) {
      connections.push_back(entry.first);
    }
  }
  return connections;
}

V8InspectorSession* JsV8InspectorClient::SessionFor(uint64_t connectionId) {
  return sessions_->Find(connectionId);
}

uint64_t JsV8InspectorClient::AddSubtype(Local<Object> prototype, const std::string& subtype,
                                         Local<Value> describe) {
  Subtype entry;
  entry.id = ++this->lastSubtypeId_;
  entry.prototype.Reset(isolate_, prototype);
  entry.name = subtype;
  if (describe->IsFunction()) {
    entry.describe.Reset(isolate_, describe.As<Function>());
  }
  this->subtypes_.push_back(std::move(entry));
  return this->lastSubtypeId_;
}

void JsV8InspectorClient::RemoveSubtype(uint64_t id) {
  auto it = std::find_if(this->subtypes_.begin(), this->subtypes_.end(),
                         [id](const Subtype& entry) { return entry.id == id; });
  if (it != this->subtypes_.end()) {
    this->subtypes_.erase(it);
  }
}

namespace {

// The own data property `name` of `object`, read without running JS: no
// Proxy trap and no getter (a native accessor such as a function's
// `prototype` reads as data).
bool OwnDataProperty(Local<Context> context, Local<Object> object, Local<String> name,
                     Local<Value>* value) {
  if (object->IsProxy() || !object->HasRealNamedProperty(context, name).FromMaybe(false)) {
    return false;
  }
  Local<Value> descriptor;
  Local<Value> result;
  Local<String> valueKey = tns::ToV8String(Isolate::GetCurrent(), "value");
  // The descriptor V8 builds holds `value` as an own data property exactly
  // when the property is a data property.
  if (!object->GetOwnPropertyDescriptor(context, name).ToLocal(&descriptor) ||
      !descriptor->IsObject() ||
      !descriptor.As<Object>()->HasRealNamedProperty(context, valueKey).FromMaybe(false) ||
      !descriptor.As<Object>()->Get(context, valueKey).ToLocal(&result)) {
    return false;
  }
  *value = result;
  return true;
}

// Whether `object` is the `prototype` of its own `constructor`. Runs no JS.
bool IsConstructorPrototype(Isolate* isolate, Local<Context> context, Local<Object> object) {
  TryCatch tc(isolate);
  Local<Value> constructor;
  Local<Value> prototype;
  return OwnDataProperty(context, object, tns::ToV8String(isolate, "constructor"), &constructor) &&
         constructor->IsFunction() &&
         OwnDataProperty(context, constructor.As<Object>(), tns::ToV8String(isolate, "prototype"),
                         &prototype) &&
         prototype == object;
}

}  // namespace

const JsV8InspectorClient::Subtype* JsV8InspectorClient::MatchSubtype(Local<Value> value,
                                                                      Local<Object>* instance) {
  if (this->subtypes_.empty() || !value->IsObject()) {
    return nullptr;
  }
  // GetTarget and GetPrototype read the objects' internal slots, so no trap
  // runs; GetPrototype of a Proxy in the chain is null.
  Local<Value> current = value;
  while (current->IsProxy()) {
    current = current.As<Proxy>()->GetTarget();
    if (!current->IsObject()) {
      return nullptr;
    }
  }
  Local<Object> object = current.As<Object>();
  const Subtype* match = nullptr;
  for (Local<Value> level = object->GetPrototype(); match == nullptr && level->IsObject();
       level = level.As<Object>()->GetPrototype()) {
    for (auto it = this->subtypes_.rbegin(); it != this->subtypes_.rend(); ++it) {
      if (it->prototype == level) {
        match = &*it;
        break;
      }
    }
  }
  // As in Chrome, a class's prototype is not one of its instances, though a
  // registered prototype is on its chain.
  Local<Context> context = isolate_->GetCurrentContext();
  if (match == nullptr || context.IsEmpty() || IsConstructorPrototype(isolate_, context, object)) {
    return nullptr;
  }
  *instance = object;
  return match;
}

std::unique_ptr<StringBuffer> JsV8InspectorClient::valueSubtype(Local<Value> value) {
  HandleScope scope(isolate_);
  Local<Object> instance;
  const Subtype* subtype = MatchSubtype(value, &instance);
  if (subtype == nullptr) {
    return nullptr;
  }
  return StringBuffer::create(Make8BitStringView(subtype->name));
}

std::unique_ptr<StringBuffer> JsV8InspectorClient::descriptionForValueSubtype(
    Local<Context> context, Local<Value> value) {
  HandleScope scope(isolate_);
  Local<Object> instance;
  const Subtype* subtype = MatchSubtype(value, &instance);
  if (subtype == nullptr) {
    return nullptr;
  }
  Isolate* isolate = isolate_;
  Local<Value> description;
  if (!subtype->describe.IsEmpty() && !this->describing_ && !isolate->IsExecutionTerminating()) {
    Local<Function> describe = subtype->describe.Get(isolate);
    // As in Chrome, where labels are native, building a remote object never
    // pauses: no breakpoint, `debugger` statement or exception pause inside
    // describe. Exception pauses are switched off the way V8's own silent
    // evaluation does it; DisableBreakScope does not cover them.
    V8Debugger* debugger = reinterpret_cast<V8InspectorImpl*>(inspector_.get())->debugger();
    std::optional<v8::debug::ExceptionBreakState> pauseOnExceptions;
    if (debugger->enabled() &&
        debugger->getPauseOnExceptionsState() != v8::debug::NoBreakOnException) {
      pauseOnExceptions = debugger->getPauseOnExceptionsState();
      debugger->setPauseOnExceptionsState(v8::debug::NoBreakOnException);
    }
    this->describing_ = true;
    {
      v8::debug::DisableBreakScope noBreaks(isolate);
      TryCatch tc(isolate);
      MicrotasksScope microtasks(context, MicrotasksScope::kDoNotRunMicrotasks);
      Local<Value> args[] = {instance};
      if (!describe->Call(context, Undefined(isolate), 1, args).ToLocal(&description)) {
        description = Local<Value>();
      }
    }
    this->describing_ = false;
    // setPauseOnExceptionsState requires an enabled debugger.
    if (pauseOnExceptions.has_value() && debugger->enabled()) {
      debugger->setPauseOnExceptionsState(*pauseOnExceptions);
    }
  }
  // The frontend reads a node's description as `name#id.class` and shows
  // only the start of a long one.
  constexpr int kMaxDescription = 1000;
  Local<String> text;
  if (!description.IsEmpty() && description->IsString() &&
      description.As<String>()->Length() > 0) {
    text = description.As<String>();
  } else {
    text = instance->GetConstructorName();
  }
  int length = std::min(text->Length(), kMaxDescription);
  std::vector<uint16_t> buffer(static_cast<size_t>(length));
  text->WriteV2(isolate, 0, length, buffer.data());
  if (length < text->Length() && length > 0 && buffer.back() >= 0xD800 && buffer.back() <= 0xDBFF) {
    buffer.pop_back();
  }
  return StringBuffer::create(StringView(buffer.data(), buffer.size()));
}

bool JsV8InspectorClient::DispatchToJsDomain(uint64_t connectionId, Local<Context> context,
                                             Local<Object> message, const std::string& domain,
                                             const std::string& command, const std::string& raw) {
  if (this->jsDomainRouter_.IsEmpty()) {
    return false;
  }
  Isolate* isolate = isolate_;
  Local<Object> router = this->jsDomainRouter_.Get(isolate);
  Local<Value> dispatch;
  Local<Value> id;
  Local<Value> params;
  if (!router->Get(context, tns::ToV8String(isolate, "dispatch")).ToLocal(&dispatch) ||
      !dispatch->IsFunction() ||
      !message->Get(context, tns::ToV8String(isolate, "id")).ToLocal(&id) ||
      !message->Get(context, tns::ToV8String(isolate, "params")).ToLocal(&params)) {
    return false;
  }

  Local<Value> args[] = {Number::New(isolate, static_cast<double>(connectionId)), id,
                         tns::ToV8String(isolate, domain), tns::ToV8String(isolate, command),
                         params, tns::ToV8String(isolate, raw)};
  TryCatch tc(isolate);
  Local<Value> handled;
  bool called = dispatch.As<v8::Function>()->Call(context, router, 6, args).ToLocal(&handled);
  if (tc.HasCaught() && !tc.HasTerminated()) {
    tns::LogError(isolate, tc);
  }
  bool answered = !called || handled->BooleanValue(isolate);
  // An async handler answers from a microtask. Not while paused: that would
  // also run the app's own promise callbacks in the middle of paused JS. A
  // command passed on gets its checkpoint after the rest of the dispatch.
  if (answered && !runningPauseLoop_) {
    isolate->PerformMicrotaskCheckpoint();
  }
  return answered;
}

bool JsV8InspectorClient::SettleJsDomainEnable(Local<Context> context, const std::string& domain,
                                               uint64_t connectionId, uint64_t generation,
                                               bool succeeded) {
  auto domainIt = this->jsDomainEnablers_.find(domain);
  if (domainIt == this->jsDomainEnablers_.end()) {
    return false;
  }
  auto it = domainIt->second.find(connectionId);
  if (it == domainIt->second.end() || it->second.generation != generation) {
    return false;
  }
  it->second.unanswered--;
  it->second.succeeded = it->second.succeeded || succeeded;
  if (it->second.unanswered == 0 && !it->second.succeeded) {
    domainIt->second.erase(it);
    return true;
  }
  // Looking the handler up (a getter) or running it, or a nested enable
  // during a pause in it, may have loaded ns:inspector, whose router then
  // missed this enable. Telling it again is harmless.
  if (succeeded && !this->jsDomainRouter_.IsEmpty() && sessions_->Has(connectionId)) {
    this->NotifyJsDomainEnabled(context, connectionId, domain);
  }
  return true;
}

void JsV8InspectorClient::NotifyJsDomainEnabled(Local<Context> context, uint64_t connectionId,
                                                const std::string& domain) {
  Isolate* isolate = isolate_;
  Local<Object> router = this->jsDomainRouter_.Get(isolate);
  Local<Value> enabled;
  if (!router->Get(context, tns::ToV8String(isolate, "enabled")).ToLocal(&enabled) ||
      !enabled->IsFunction()) {
    return;
  }
  Local<Value> args[] = {Number::New(isolate, static_cast<double>(connectionId)),
                         tns::ToV8String(isolate, domain)};
  TryCatch tc(isolate);
  std::ignore = enabled.As<v8::Function>()->Call(context, router, 2, args);
  if (tc.HasCaught() && !tc.HasTerminated()) {
    tns::LogError(isolate, tc);
  }
}

void JsV8InspectorClient::NotifyJsDomainsClosed(uint64_t connectionId) {
  if (this->jsDomainRouter_.IsEmpty()) {
    return;
  }
  Isolate* isolate = isolate_;
  Isolate::Scope isolate_scope(isolate);
  HandleScope handle_scope(isolate);
  Local<Context> context = tns::Caches::Get(isolate)->GetContext();
  Context::Scope context_scope(context);
  Local<Object> router = this->jsDomainRouter_.Get(isolate);
  Local<Value> closed;
  if (!router->Get(context, tns::ToV8String(isolate, "closed")).ToLocal(&closed) ||
      !closed->IsFunction()) {
    return;
  }
  Local<Value> args[] = {Number::New(isolate, static_cast<double>(connectionId))};
  TryCatch tc(isolate);
  std::ignore = closed.As<v8::Function>()->Call(context, router, 1, args);
  if (tc.HasCaught() && !tc.HasTerminated()) {
    tns::LogError(isolate, tc);
  }
  if (!runningPauseLoop_) {
    isolate->PerformMicrotaskCheckpoint();
  }
}

void JsV8InspectorClient::HandleLoadNetworkResource(uint64_t connectionId, int msgId,
                                                    const std::string& url,
                                                    const std::string& sessionId) {
  // DevTools percent-encodes the URLs it requests, while a legacy origin, and
  // a source map URL rewritten from one, spell their path verbatim: try both
  // readings.
  std::vector<std::string> candidates;
  const bool sourceMap = url.rfind(kSourceMapScheme, 0) == 0;
  if (sourceMap || url.rfind("file://", 0) == 0) {
    const std::string fileUrl = sourceMap ? "file://" + url.substr(strlen(kSourceMapScheme)) : url;
    std::optional<std::string> verbatim = tns::OriginToPath(fileUrl, *loaderConfig_);
    if (verbatim) {
      candidates.push_back(*verbatim);
    }
    std::optional<std::string> decoded = tns::FileUrlToPath(fileUrl, *loaderConfig_);
    if (decoded && (!verbatim || *decoded != *verbatim)) {
      candidates.push_back(*decoded);
    }
  } else if (url.rfind("app:", 0) == 0) {
    std::optional<std::string> path = tns::OriginToPath(url, *loaderConfig_);
    if (path) {
      candidates.push_back(*path);
    }
  } else {
    // Reply with a protocol error (not success:false) so DevTools falls back
    // to loading the resource from the frontend host, which is the
    // pre-existing behavior for http(s) urls.
    json error = {{"id", msgId},
                  {"error", {{"code", -32000}, {"message", "Unsupported URL scheme"}}}};
    this->SendToConnection(connectionId, WithSessionId(error, sessionId).dump());
    return;
  }

  std::string content;
  bool loaded = false;
  for (const std::string& candidate : candidates) {
    @autoreleasepool {
      NSData* data =
          [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:candidate.c_str()]];
      if (data != nil) {
        content.assign(static_cast<const char*>(data.bytes), data.length);
        loaded = true;
      }
    }
    if (loaded) {
      break;
    }
  }

  json resource;
  if (loaded) {
    // The headers an HTTP server would send for the file. With
    // Content-Length, js-debug stops reading at the exact byte count and
    // sends IO.close itself; without it, it never closes the stream.
    json headers = {{"Content-Length", std::to_string(content.size())},
                    {"Content-Type", "application/json"}};
    bool binary = !IsStringUTF8(content);
    std::string handle;
    {
      std::lock_guard<std::mutex> lock(this->resourceStreamsMutex_);
      handle = "ns-network-resource-" + std::to_string(++lastStreamId_);
      resourceStreams_[handle] = {connectionId, std::move(content), binary, 0};
    }
    resource = {{"success", true},
                {"httpStatusCode", 200},
                {"headers", std::move(headers)},
                {"stream", handle}};
  } else {
    resource = {{"success", false},
                {"netError", -6},
                {"netErrorName", "net::ERR_FILE_NOT_FOUND"},
                {"httpStatusCode", 404}};
  }

  json response = {{"id", msgId}, {"result", {{"resource", resource}}}};
  this->SendToConnection(connectionId, WithSessionId(response, sessionId).dump());
}

void JsV8InspectorClient::HandleIORead(uint64_t connectionId, int msgId, const std::string& handle,
                                       std::optional<long long> offset,
                                       std::optional<long long> size,
                                       const std::string& sessionId) {
  auto sendError = [&](const char* message) {
    json error = {{"id", msgId}, {"error", {{"code", -32602}, {"message", message}}}};
    this->SendToConnection(connectionId, WithSessionId(error, sessionId).dump());
  };

  // Chromium defaults to 10 MB; smaller chunks keep socket frames (UTF-16 on
  // the wire) and peak memory down on device.
  constexpr long long kDefaultChunkSize = 1024 * 1024;
  long long maxSize = size.value_or(kDefaultChunkSize);
  if (maxSize <= 0) {
    sendError("Invalid max read size");
    return;
  }

  json result;
  {
    std::lock_guard<std::mutex> lock(this->resourceStreamsMutex_);
    auto it = resourceStreams_.find(handle);
    if (it == resourceStreams_.end() || it->second.connectionId != connectionId) {
      sendError("Invalid stream handle");
      return;
    }

    ResourceStream& stream = it->second;
    // A missing or negative offset continues from the previous read.
    size_t position = offset.value_or(-1) >= 0 ? static_cast<size_t>(*offset) : stream.lastReadPos;

    if (position >= stream.data.size()) {
      // DevTools ignores any data sent alongside eof, so it only comes on the
      // read after the last bytes.
      result = {{"data", ""}, {"eof", true}, {"base64Encoded", stream.binary}};
    } else {
      const auto* bytes = reinterpret_cast<const uint8_t*>(stream.data.data()) + position;
      size_t count = std::min(static_cast<size_t>(maxSize), stream.data.size() - position);
      // Don't end a sufficiently large chunk inside a UTF-8 character: js-debug
      // decodes every chunk on its own and advances its offset by the decoded
      // length, so a split character is both garbled and skews that offset.
      if (count > 6 && (bytes[count - 1] & 0x80) != 0) {
        size_t truncated = TruncateUTF8ToByteSize(bytes, count);
        // Nothing valid to cut at means binary data; leave it as is.
        if (truncated != 0) {
          count = truncated;
        }
      }
      stream.lastReadPos = position + count;

      // A read that starts inside a character, or one of 6 bytes or fewer, can
      // cut a character at an end. Chromium's JSON encoder would drop those
      // bytes; sending that one chunk as base64 keeps them.
      bool wholeCharacters =
          (bytes[0] & 0xC0) != 0x80 && TruncateUTF8ToByteSize(bytes, count) == count;
      if (stream.binary || !wholeCharacters) {
        NSData* chunk = [NSData dataWithBytes:bytes length:count];
        NSString* encoded = [chunk base64EncodedStringWithOptions:0];
        result = {{"data", [encoded UTF8String]}, {"eof", false}, {"base64Encoded", true}};
      } else {
        result = {{"data", std::string(reinterpret_cast<const char*>(bytes), count)},
                  {"eof", false},
                  {"base64Encoded", false}};
      }
    }
  }

  json response = {{"id", msgId}, {"result", result}};
  // Raw: a reply is never a Debugger.scriptParsed whose sourceMapURL needs
  // rewriting.
  this->SendRawToConnection(connectionId, WithSessionId(response, sessionId).dump());
}

void JsV8InspectorClient::HandleIOClose(uint64_t connectionId, int msgId, const std::string& handle,
                                        const std::string& sessionId) {
  bool closed;
  {
    std::lock_guard<std::mutex> lock(this->resourceStreamsMutex_);
    auto it = resourceStreams_.find(handle);
    closed = it != resourceStreams_.end() && it->second.connectionId == connectionId;
    if (closed) {
      resourceStreams_.erase(it);
    }
  }
  json response = closed
                      ? json{{"id", msgId}, {"result", json::object()}}
                      : json{{"id", msgId},
                             {"error", {{"code", -32602}, {"message", "Invalid stream handle"}}}};
  this->SendToConnection(connectionId, WithSessionId(response, sessionId).dump());
}

void JsV8InspectorClient::SendAttachedToTarget(uint64_t connectionId,
                                               WorkerInspectorClient* client) {
  json attached = {{"method", "Target.attachedToTarget"},
                   {"params",
                    {{"sessionId", client->SessionId()},
                     {"targetInfo",
                      {{"targetId", client->TargetId()},
                       {"type", "worker"},
                       {"title", client->Url()},
                       {"url", client->Url()},
                       {"attached", true},
                       {"canAccessOpener", false}}},
                     {"waitingForDebugger", false}}}};
  this->SendRawToConnection(connectionId, attached.dump());
}

void JsV8InspectorClient::RegisterWorkerTarget(int workerId, WorkerInspectorClient* client) {
  std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
  this->workerTargets_.emplace(client->SessionId(), WorkerTarget{workerId, client});

  for (auto& entry : this->targetStates_) {
    if (entry.second.autoAttach) {
      entry.second.announced.insert(client->SessionId());
      this->SendAttachedToTarget(entry.first, client);
    }
  }
}

void JsV8InspectorClient::UnregisterWorkerTarget(int workerId) {
  std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
  for (auto it = this->workerTargets_.begin(); it != this->workerTargets_.end(); ++it) {
    if (it->second.workerId != workerId) {
      continue;
    }

    const std::string& sessionId = it->second.client->SessionId();
    json detached = {
        {"method", "Target.detachedFromTarget"},
        {"params", {{"sessionId", sessionId}, {"targetId", it->second.client->TargetId()}}}};
    std::string detachedMessage = detached.dump();
    for (auto& entry : this->targetStates_) {
      if (entry.second.announced.erase(sessionId) != 0) {
        this->SendRawToConnection(entry.first, detachedMessage);
      }
    }

    this->workerTargets_.erase(it);
    return;
  }
}

void JsV8InspectorClient::AnnounceWorkerTargetsLocked(uint64_t connectionId, TargetState& state) {
  for (auto& entry : this->workerTargets_) {
    if (state.announced.insert(entry.first).second) {
      this->SendAttachedToTarget(connectionId, entry.second.client);
    }
  }
}

void JsV8InspectorClient::DispatchInterruptingInWorker(int workerId) {
  WorkerInspectorClient* client = nullptr;
  {
    std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
    for (auto& entry : this->workerTargets_) {
      if (entry.second.workerId == workerId) {
        client = entry.second.client;
        break;
      }
    }
  }

  // Stays alive for the call: its destructor needs the Locker this thread
  // holds.
  if (client != nullptr) {
    client->DispatchInterrupting();
  }
}

Local<Context> JsV8InspectorClient::ensureDefaultContextInGroup(int contextGroupId) {
  return context_.Get(isolate_);
}

void JsV8InspectorClient::installAdditionalCommandLineAPI(Local<Context> context,
                                                          Local<Object> commandLineAPI) {
  InstallConsoleRequire(context, commandLineAPI);
}

void JsV8InspectorClient::PauseBeforeApp() {
  Isolate* isolate = isolate_;
  v8::Locker locker(isolate);
  Isolate::Scope isolate_scope(isolate);
  HandleScope handle_scope(isolate);
  Local<Context> context = tns::Caches::Get(isolate)->GetContext();
  Context::Scope context_scope(context);

  // A scheduled pause would not stop at the evaluation of the main module. A
  // script of our own also stops before any app code has run, while its
  // breakpoints can still be set.
  ScriptOrigin origin(tns::ToV8String(isolate, "nativescript-debug-brk.js"));
  Local<Script> script;
  if (Script::Compile(context, tns::ToV8String(isolate, "debugger;"), &origin).ToLocal(&script)) {
    std::ignore = script->Run(context);
  }
}

// Inspector modules are optional tooling: a top-level await that rejects
// after registerModules returned is logged, like a failure before it.
static void InspectorModulesRejected(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  if (isolate->IsExecutionTerminating()) {
    return;
  }
  TryCatch tc(isolate);
  std::string reason = info.Length() > 0 ? tns::ToString(isolate, info[0]) : std::string();
  Log(@"Inspector modules failed to load: %s", reason.c_str());
}

void JsV8InspectorClient::registerModules() {
  Isolate* isolate = isolate_;
  Local<Context> context = isolate->GetEnteredOrMicrotaskContext();
  Local<Object> global = context->Global();
  Local<Object> inspectorObject = Object::New(isolate);

  assert(global->Set(context, tns::ToV8String(isolate, "__inspector"), inspectorObject)
             .FromMaybe(false));
  Local<v8::Function> func;
  bool success = v8::Function::New(context, registerDomainDispatcherCallback).ToLocal(&func);
  assert(success &&
         global->Set(context, tns::ToV8String(isolate, "__registerDomainDispatcher"), func)
             .FromMaybe(false));

  Local<External> data = External::New(isolate, this, v8::kExternalPointerTypeTagDefault);
  success = v8::Function::New(context, inspectorSendEventCallback, data).ToLocal(&func);
  assert(success && global->Set(context, tns::ToV8String(isolate, "__inspectorSendEvent"), func)
                        .FromMaybe(false));

  success = v8::Function::New(context, inspectorTimestampCallback).ToLocal(&func);
  assert(success && global->Set(context, tns::ToV8String(isolate, "__inspectorTimestamp"), func)
                        .FromMaybe(false));

  {
    v8::Locker locker(isolate);
    TryCatch tc(isolate);

    // Check for ES module (.mjs) first, then fallback to CommonJS (.js)
    NSString* appPath = [NSString stringWithUTF8String:RuntimeConfig.ApplicationPath.c_str()];
    NSString* mjsPath =
        [[appPath stringByAppendingPathComponent:@"tns_modules/inspector_modules.mjs"]
            stringByStandardizingPath];
    NSString* jsPath = [[appPath stringByAppendingPathComponent:@"tns_modules/inspector_modules.js"]
        stringByStandardizingPath];

    std::string modulePath;
    if ([[NSFileManager defaultManager] fileExistsAtPath:mjsPath]) {
      modulePath = [mjsPath UTF8String];
    } else if ([[NSFileManager defaultManager] fileExistsAtPath:jsPath]) {
      modulePath = [jsPath UTF8String];
    } else {
      // No inspector modules found, skip loading
      return;
    }

    try {
      Local<Promise> pendingEntry;
      Local<v8::Function> onRejected;
      if (runtime_->RunModule(modulePath).ToLocal(&pendingEntry) &&
          v8::Function::New(context, InspectorModulesRejected).ToLocal(&onRejected)) {
        std::ignore = pendingEntry->Catch(context, onRejected);
      }
    } catch (tns::NativeScriptException& ex) {
      // Inspector modules are optional tooling; a failure must not take the
      // app down, but it must be visible.
      Log(@"Inspector modules failed to load: %s", ex.getMessage().c_str());
    } catch (nativescript::common::JsError& ex) {
      Log(@"Inspector modules failed to load: %s", ex.what());
    } catch (nativescript::common::Terminated&) {
    }
    // FIXME: This triggers some DCHECK failures, due to the entered v8::Context in
    // Runtime::init().
  }
}

void JsV8InspectorClient::registerDomainDispatcherCallback(
    const FunctionCallbackInfo<Value>& args) {
  Isolate* isolate = args.GetIsolate();
  std::string domain = tns::ToString(isolate, args[0].As<v8::String>());
  auto it = Domains.find(domain);
  if (it == Domains.end()) {
    Local<v8::Function> domainCtorFunc = args[1].As<v8::Function>();
    Local<Context> context = isolate->GetCurrentContext();
    Local<Value> ctorArgs[0];
    Local<Value> domainInstance;
    bool success = domainCtorFunc->CallAsConstructor(context, 0, ctorArgs).ToLocal(&domainInstance);
    assert(success && domainInstance->IsObject());

    Local<Object> domainObj = domainInstance.As<Object>();
    Persistent<Object>* poDomainObj = new Persistent<Object>(isolate, domainObj);
    Domains.emplace(domain, poDomainObj);
  }
}

void JsV8InspectorClient::inspectorSendEventCallback(const FunctionCallbackInfo<Value>& args) {
  Local<External> data = args.Data().As<External>();
  v8_inspector::JsV8InspectorClient* client = static_cast<v8_inspector::JsV8InspectorClient*>(
      data->Value(v8::kExternalPointerTypeTagDefault));
  Isolate* isolate = args.GetIsolate();
  Local<v8::String> arg = args[0].As<v8::String>();
  std::string message = tns::ToString(isolate, arg);

  // A reply the handler sends later carries the id it was given, which says
  // which frontend asked. Events carry a method and no id.
  if (message.find("\"id\"") != std::string::npos) {
    auto parsed = json::parse(message, nullptr, false);
    if (!parsed.is_discarded() && parsed.is_object() && parsed.contains("id") &&
        !parsed.contains("method")) {
      auto it = parsed["id"].is_number_integer()
                    ? client->pendingJsReplies_.find(parsed["id"].get<int64_t>())
                    : client->pendingJsReplies_.end();
      // Nobody else's reply to see: the frontend left, or was answered.
      if (it == client->pendingJsReplies_.end()) {
        return;
      }
      parsed["id"] = it->second.id;
      PendingJsReply pending = std::move(it->second);
      client->pendingJsReplies_.erase(it);
      // Erased first: settling may call into the router's JS.
      if (!pending.enableDomain.empty()) {
        client->SettleJsDomainEnable(isolate->GetCurrentContext(), pending.enableDomain,
                                     pending.connectionId, pending.enableGeneration,
                                     !parsed.contains("error"));
      }
      client->SendToConnection(pending.connectionId, parsed.dump());
      return;
    }
  }

  // The JS domains are shared by every frontend and emit events even before
  // any of them sent <Domain>.enable, so every frontend gets them.
  client->SendToAll(message);
}

void JsV8InspectorClient::inspectorTimestampCallback(const FunctionCallbackInfo<Value>& args) {
  double timestamp = std::chrono::seconds(std::chrono::seconds(std::time(NULL))).count();
  args.GetReturnValue().Set(timestamp);
}

void JsV8InspectorClient::consoleLog(v8::Isolate* isolate, ConsoleAPIType method,
                                     const std::vector<v8::Local<v8::Value>>& args) {
  // Note, here we access private API
  auto* impl = reinterpret_cast<v8_inspector::V8InspectorImpl*>(inspector_.get());

  if (impl->isolate() != isolate) {
    // Logging from a worker isolate: forward to that worker's own inspector.
    // We're on the worker's thread here (console.* runs where it's called),
    // which is also the only thread that deletes the client — so the pointer
    // obtained under the registry lock stays valid for the call.
    tns::Runtime* runtime = tns::Runtime::GetRuntime(isolate);
    if (runtime == nullptr) {
      return;
    }

    WorkerInspectorClient* client = nullptr;
    {
      std::lock_guard<std::mutex> lock(this->workerTargetsMutex_);
      for (auto& entry : this->workerTargets_) {
        if (entry.second.workerId == runtime->WorkerId()) {
          client = entry.second.client;
          break;
        }
      }
    }

    if (client != nullptr) {
      client->consoleLog(method, args);
    }
    return;
  }

  v8::Local<v8::StackTrace> stack =
      v8::StackTrace::CurrentStackTrace(isolate, 1, v8::StackTrace::StackTraceOptions::kDetailed);
  std::unique_ptr<V8StackTraceImpl> stackImpl = impl->debugger()->createStackTrace(stack);

  v8::Local<v8::Context> context = context_.Get(isolate);
  const int contextId = V8ContextInfo::executionContextId(context);

  std::unique_ptr<v8_inspector::V8ConsoleMessage> msg =
      v8_inspector::V8ConsoleMessage::createForConsoleAPI(
          context, contextId, contextGroupId, impl, currentTimeMS(), method,
          {args.data(), args.size()}, String16{}, std::move(stackImpl));

  // Going through the message storage both reports to enabled sessions and
  // keeps the message for replay on Runtime.enable, so anything logged
  // before the frontend attaches shows up as console history.
  impl->ensureConsoleMessageStorage(contextGroupId)->addMessage(std::move(msg));
}

bool JsV8InspectorClient::CallDomainHandlerFunction(Local<Context> context,
                                                    Local<Function> domainMethodFunc,
                                                    const Local<Object>& arg,
                                                    Local<Object>& domainDebugger,
                                                    Local<Value>& result,
                                                    std::optional<std::string>& thrownMessage) {
  if (domainMethodFunc.IsEmpty() || !domainMethodFunc->IsFunction()) {
    return false;
  }

  bool success;
  Isolate* isolate = this->isolate_;
  TryCatch tc(isolate);

  Local<Value> params;
  success = arg.As<Object>()->Get(context, tns::ToV8String(isolate, "params")).ToLocal(&params);

  if (!success) {
    return false;
  }

  Local<Value> args[2] = {params, arg};
  success = domainMethodFunc->Call(context, domainDebugger, 2, args).ToLocal(&result);

  if (tc.HasCaught()) {
    std::string error = tns::ToString(isolate, tc.Message()->Get());

    // backwards compatibility
    if (error.find("may be enabled at a time") != std::string::npos) {
      // not returning false here because we are catching bogus errors from core...
      // Uncaught Error: One XXX may be enabled at a time...
      result = v8::Boolean::New(isolate, true);
      return true;
    }

    // log any other errors - they are caught, but still make them visible to the user.
    tns::LogError(isolate, tc);

    // The error's message, as Chromium reports a failed command; the whole
    // text for anything else that was thrown.
    if (!tc.HasTerminated()) {
      Local<Value> exception = tc.Exception();
      TryCatch messageTc(isolate);
      Local<Value> message;
      if (exception->IsNativeError() &&
          exception.As<Object>()->Get(context, tns::ToV8String(isolate, "message")).ToLocal(&message) &&
          message->IsString()) {
        thrownMessage = tns::ToString(isolate, message);
      } else if (exception->ToString(context).ToLocal(&message)) {
        thrownMessage = tns::ToString(isolate, message);
      }
      if (!thrownMessage.has_value()) {
        thrownMessage = std::string();
      }
    }

    return false;
  }

  return success;
}

std::string JsV8InspectorClient::GetReturnMessageFromDomainHandlerResult(
    const Local<Value>& result, const json& requestId) {
  if (result.IsEmpty() ||
      !(result->IsBoolean() || result->IsObject() || result->IsNullOrUndefined())) {
    return "";
  }

  Isolate* isolate = this->isolate_;

  if (!result->IsObject()) {
    // if there return value is a "true" boolean or undefined/null we send back an "ack" response
    // with an empty result object
    if (result->IsNullOrUndefined() || result->BooleanValue(isolate_)) {
      return json{{"id", requestId}, {"result", json::object()}}.dump();
    }

    return "";
  }

  Local<Context> context = tns::Caches::Get(isolate)->GetContext();
  Local<Object> resObject = result.As<v8::Object>();
  Local<Value> stringified;

  // already a { result: ... } object, or only the result part
  bool whole = resObject->Has(context, tns::ToV8String(isolate, "result")).ToChecked();
  Context::Scope context_scope(context);
  if (!JSON::Stringify(context, result).ToLocal(&stringified)) {
    return "";
  }
  std::string text = tns::ToString(isolate, stringified);
  if (!whole) {
    return "{\"id\":" + requestId.dump() + ",\"result\":" + text + "}";
  }

  // It may carry the id the handler was given, and may be frozen, so the
  // frontend's own goes into a copy.
  auto reply = json::parse(text, nullptr, false);
  if (reply.is_discarded() || !reply.is_object()) {
    return "";
  }
  reply["id"] = requestId;
  return reply.dump();
}

std::map<std::string, Persistent<Object>*> JsV8InspectorClient::Domains;

JsV8InspectorClient* JsV8InspectorClient::instance_ = nullptr;

}  // namespace v8_inspector
