#include "Helpers.h"
#include <Foundation/Foundation.h>
#include <cxxabi.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/loader.h>
#include <mach/machine.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <uuid/uuid.h>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <mutex>
#include <optional>
#include <sstream>
#include <vector>
#include "Caches.h"
#include "Checks.h"
#include "ErrorEvents.h"
#include "NativeScriptException.h"
#include "ObjectManager.h"
#include "Runtime.h"
#include "RuntimeConfig.h"

using namespace v8;

std::u16string tns::ToUtf16String(Isolate* isolate, const Local<Value>& value) {
  // Read the V8 string's native UTF-16 buffer directly instead of round-tripping
  // through UTF-8, which corrupts lone surrogates (replaced with U+FFFD) and is
  // slower. This also drops the deprecated std::codecvt_utf8_utf16.
  if (value.IsEmpty()) {
    return std::u16string();
  }

  if (value->IsStringObject()) {
    Local<v8::String> obj = value.As<StringObject>()->ValueOf();
    return tns::ToUtf16String(isolate, obj);
  }

  Local<v8::String> str;
  if (!value->ToString(isolate->GetCurrentContext()).ToLocal(&str)) {
    return std::u16string();
  }

  v8::String::ValueView result(isolate, str);
  if (result.is_one_byte()) {
    // A one-byte V8 string is Latin-1, so widening each byte is the conversion.
    const uint8_t* data = result.data8();
    return std::u16string(data, data + result.length());
  }

  return std::u16string((const char16_t*)result.data16(), result.length());
}

bool tns::Exists(const char* fullPath) {
  struct stat statbuf;
  mode_t mode = S_IFDIR | S_IFREG;
  if (stat(fullPath, &statbuf) == 0) {
    return (statbuf.st_mode & S_IFMT) & mode;
  }

  return false;
}

Local<v8::String> tns::ReadModule(Isolate* isolate, const std::string& filePath) {
  struct stat finfo;

  int file = open(filePath.c_str(), O_RDONLY);
  if (file < 0) {
    throw NativeScriptException(isolate, "Cannot read module " + filePath);
  }

  fstat(file, &finfo);
  long length = finfo.st_size;

  char* newBuffer = new char[length + 128];
  strcpy(newBuffer,
         "(function(module, exports, require, __filename, __dirname) { ");  // 61 Characters
  read(file, &newBuffer[61], length);
  close(file);
  length += 61;

  // Add the closing "\n})"
  newBuffer[length] = 10;
  ++length;
  newBuffer[length] = '}';
  ++length;
  newBuffer[length] = ')';
  ++length;
  newBuffer[length] = 0;

  Local<v8::String> str =
      v8::String::NewFromUtf8(isolate, newBuffer, NewStringType::kNormal, (int)length)
          .ToLocalChecked();
  delete[] newBuffer;

  return str;
}

// The file readers below run on the main thread and on every worker's thread
// at once (workers load shared modules and their code caches while starting),
// so each call reads into storage of its own; no scratch buffer is shared.

std::string tns::ReadText(const std::string& filePath) {
  FILE* file = fopen(filePath.c_str(), "rb");
  if (file == nullptr) {
    tns::Assert(false);
  }

  fseek(file, 0, SEEK_END);
  long length = ftell(file);
  rewind(file);

  std::string result;
  if (length > 0) {
    result.resize(length);
    size_t readBytes = fread(result.data(), 1, length, file);
    result.resize(readBytes);
  }
  fclose(file);

  return result;
}

uint8_t* tns::ReadBinary(const std::string& path, long& length) {
  length = 0;
  FILE* file = fopen(path.c_str(), "rb");
  if (!file) {
    return nullptr;
  }

  fseek(file, 0, SEEK_END);
  long fileLength = ftell(file);
  rewind(file);
  if (fileLength <= 0) {
    fclose(file);
    return nullptr;
  }

  uint8_t* data = new uint8_t[fileLength];
  size_t readBytes = fread(data, sizeof(uint8_t), fileLength, file);
  fclose(file);
  if (readBytes != static_cast<size_t>(fileLength)) {
    delete[] data;
    return nullptr;
  }

  length = fileLength;
  return data;
}

bool tns::WriteBinary(const std::string& path, const void* data, long length,
                      time_t modificationTime) {
  // Written to a private temp file in the same directory, then renamed over the
  // target: rename is atomic on the local file system, so a concurrent reader
  // of `path` never observes a truncated or half-written file, and two writers
  // racing on the same path leave whichever complete file landed last.
  std::string tmpTemplate = path + ".XXXXXX";
  std::vector<char> tmpPath(tmpTemplate.begin(), tmpTemplate.end());
  tmpPath.push_back('\0');
  int fd = mkstemp(tmpPath.data());
  if (fd < 0) {
    return false;
  }

  bool ok = true;
  const uint8_t* cursor = static_cast<const uint8_t*>(data);
  long remaining = length;
  while (remaining > 0) {
    ssize_t written = write(fd, cursor, remaining);
    if (written < 0) {
      if (errno == EINTR) {
        continue;
      }
      ok = false;
      break;
    }
    cursor += written;
    remaining -= written;
  }

  if (ok && modificationTime >= 0) {
    struct timespec times[2];
    times[0].tv_sec = time(nullptr);
    times[0].tv_nsec = 0;
    times[1].tv_sec = modificationTime;
    times[1].tv_nsec = 0;
    ok = futimens(fd, times) == 0;
  }

  close(fd);

  if (ok && rename(tmpPath.data(), path.c_str()) != 0) {
    ok = false;
  }
  if (!ok) {
    unlink(tmpPath.data());
  }

  return ok;
}

Local<Value> tns::UnwrapProxyOrThrow(Isolate* isolate, Local<Value> value) {
  if (value.IsEmpty() || !value->IsProxy()) {
    return value;
  }
  Local<Value> target = tns::UnwrapProxy(value);
  if (target.IsEmpty()) {
    std::string message = "Cannot pass a revoked Proxy to native code";
    throw NativeScriptException(
        isolate, v8::Exception::TypeError(tns::ToV8String(isolate, message)), message);
  }
  return target;
}

Local<Value> tns::ProxyReadSource(Local<Value> original, Local<Value> target) {
  if (original.IsEmpty() || !original->IsProxy() || target.IsEmpty() || !target->IsObject()) {
    return target;
  }
  if (target->IsArray()) {
    return original;
  }
  if (target->IsFunction() || target->IsMap() || target->IsSet() || target->IsWeakMap() ||
      target->IsWeakSet() || target->IsArrayBuffer() || target->IsArrayBufferView() ||
      target->IsSharedArrayBuffer() || target->IsDate() || target->IsRegExp() ||
      target->IsStringObject() || target->IsNumberObject() || target->IsBooleanObject() ||
      target->IsBigIntObject() || target->IsSymbolObject() || target->IsPromise() ||
      target.As<Object>()->InternalFieldCount() > 0) {
    return target;
  }
  return original;
}

Local<Context> tns::GetCreationContextOrCurrent(Isolate* isolate, const Local<Object>& obj) {
  Local<Context> context;
  if (obj->GetCreationContext(isolate).ToLocal(&context)) {
    return context;
  }
  context = isolate->GetCurrentContext();
  if (context.IsEmpty()) {
    context = Caches::Get(isolate)->GetContext();
  }
  return context;
}

void tns::SetPrivateValue(const Local<Object>& obj, const Local<v8::String>& propName,
                          const Local<Value>& value) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Context> context = tns::GetCreationContextOrCurrent(isolate, obj);
  Local<Private> privateKey = Private::ForApi(isolate, propName);

  bool success = false;
  if (!obj->SetPrivate(context, privateKey, value).To(&success) || !success) {
    tns::Assert(false, isolate);
  }
}

Local<Value> tns::GetPrivateValue(const Local<Object>& obj, const Local<v8::String>& propName) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Context> context = tns::GetCreationContextOrCurrent(isolate, obj);
  Local<Private> privateKey = Private::ForApi(isolate, propName);

  Maybe<bool> hasPrivate = obj->HasPrivate(context, privateKey);

  tns::Assert(!hasPrivate.IsNothing(), isolate);

  if (!hasPrivate.FromMaybe(false)) {
    return Local<Value>();
  }

  v8::Locker locker(isolate);
  Local<Value> result;
  if (!obj->GetPrivate(context, privateKey).ToLocal(&result)) {
    tns::Assert(false, isolate);
  }

  return result;
}

bool tns::DeleteWrapperIfUnused(Isolate* isolate, const Local<Value>& obj, BaseDataWrapper* value) {
  if (GetValue(isolate, obj) != value) {
    delete value;
    return true;
  }
  return false;
}

void tns::SetValue(Isolate* isolate, const Local<Object>& val, BaseDataWrapper* value) {
  if (val.IsEmpty() || val->IsNullOrUndefined()) {
    return;
  }

  // Wrapper state lives on the Proxy target so that it is found by the same
  // identity GetValue resolves to.
  Local<Value> target = tns::UnwrapProxy(val);
  if (target.IsEmpty()) {
    return;
  }
  Local<Object> obj = target.As<Object>();

  Local<External> ext = External::New(isolate, value, v8::kExternalPointerTypeTagDefault);

  if (obj->InternalFieldCount() > 0) {
    obj->SetInternalField(0, ext);
  } else {
    tns::SetPrivateValue(obj, tns::ToV8String(isolate, "metadata"), ext);
  }
}

Local<Object> tns::SuperAliasReceiver(const Local<Object>& obj) {
  if (obj->InternalFieldCount() < 2) {
    return Local<Object>();
  }
  Local<Value> marker = obj->GetInternalField(1).As<v8::Value>();
  if (marker.IsEmpty() || !marker->IsString()) {
    return Local<Object>();
  }
  Local<Value> receiver = obj->GetInternalField(0).As<v8::Value>();
  if (receiver.IsEmpty() || !receiver->IsObject() || receiver->IsExternal()) {
    return Local<Object>();
  }
  return receiver.As<Object>();
}

tns::BaseDataWrapper* tns::GetValue(Isolate* isolate, const Local<Value>& val) {
  if (val.IsEmpty() || val->IsNullOrUndefined() || !val->IsObject()) {
    return nullptr;
  }

  Local<Object> obj = val.As<Object>();
  if (obj->IsProxy()) {
    Local<Value> target = tns::UnwrapProxy(obj);
    if (target.IsEmpty()) {
      return nullptr;
    }
    obj = target.As<Object>();
  }
  if (obj->InternalFieldCount() > 0) {
    Local<Value> field = obj->GetInternalField(0).As<v8::Value>();
    if (field.IsEmpty() || field->IsNullOrUndefined()) {
      return nullptr;
    }
    if (!field->IsExternal()) {
      Local<Object> receiver = SuperAliasReceiver(obj);
      return receiver.IsEmpty() ? nullptr : GetValue(isolate, receiver);
    }

    return static_cast<BaseDataWrapper*>(
        field.As<External>()->Value(v8::kExternalPointerTypeTagDefault));
  }

  Local<Value> metadataProp = tns::GetPrivateValue(obj, tns::ToV8String(isolate, "metadata"));
  if (metadataProp.IsEmpty() || metadataProp->IsNullOrUndefined() || !metadataProp->IsExternal()) {
    return nullptr;
  }

  return static_cast<BaseDataWrapper*>(
      metadataProp.As<External>()->Value(v8::kExternalPointerTypeTagDefault));
}

tns::BaseDataWrapper* tns::GetValueForMarshalling(Isolate* isolate, const Local<Value>& val) {
  BaseDataWrapper* wrapper = tns::GetValue(isolate, val);
  if (wrapper != nullptr && wrapper->Type() == WrapperType::ObjCObject &&
      static_cast<ObjCDataWrapper*>(wrapper)->IsAdapterClaim() &&
      static_cast<ObjCDataWrapper*>(wrapper)->Data() == nil) {
    // Detached but not freed: the dying adapter owns its claim. With the slot
    // empty, the replacement attaches its own and is found by later marshals.
    tns::DeleteValue(isolate, val);
    return nullptr;
  }
  return wrapper;
}

namespace {

std::atomic<int> releasedObjectPolicy_{static_cast<int>(tns::ReleasedObjectPolicy::kReport)};

struct ReleasedAccessReport {
  v8::Isolate* isolate;
  v8::Global<v8::Value> error;
  std::string operation;
};

// Runs on the isolate's microtask queue: dispatching from the touch site
// itself would run arbitrary app JS in the middle of an interop marshal.
void DispatchReleasedAccessMicrotask(void* data) {
  std::unique_ptr<ReleasedAccessReport> report(static_cast<ReleasedAccessReport*>(data));
  v8::Isolate* isolate = report->isolate;
  v8::HandleScope scope(isolate);
  tns::ErrorEvents::DispatchReleasedNativeAccess(isolate, report->error.Get(isolate),
                                                 report->operation);
}

}  // namespace

tns::ReleasedObjectPolicy tns::GetReleasedObjectPolicy() {
  return static_cast<ReleasedObjectPolicy>(releasedObjectPolicy_.load(std::memory_order_relaxed));
}

void tns::SetReleasedObjectPolicy(ReleasedObjectPolicy policy) {
  releasedObjectPolicy_.store(static_cast<int>(policy), std::memory_order_relaxed);
}

namespace {

// Index-aligned with tns::LogCategory; the only place a category name lives.
constexpr const char* kLogCategoryNames[] = {"esm", "fetch", "registry"};
constexpr size_t kLogCategoryCount = static_cast<size_t>(tns::LogCategory::kCount);
static_assert(sizeof(kLogCategoryNames) / sizeof(kLogCategoryNames[0]) == kLogCategoryCount,
              "every LogCategory needs exactly one name");

#if TNS_HAVE_OS_LOG
// One os_log_t per category, created once: Console.app and `log stream` can
// then filter by subsystem/category without parsing message text.
os_log_t LogHandleFor(tns::LogCategory category) {
  static os_log_t handles[kLogCategoryCount];
  static std::once_flag handlesInit;
  std::call_once(handlesInit, []() {
    for (size_t i = 0; i < kLogCategoryCount; ++i) {
      handles[i] = os_log_create("org.nativescript.runtime", kLogCategoryNames[i]);
    }
  });
  return handles[static_cast<size_t>(category)];
}
#endif

void WriteDebugLine(tns::LogCategory category, const char* message) {
  const char* name = tns::LogCategoryName(category);
#if TNS_HAVE_OS_LOG
  os_log(LogHandleFor(category), "[%{public}s] %{public}s", name, message);
#else
  Log("[%s] %s", name, message);
#endif
}

std::string TrimAsciiSpace(const std::string& value) {
  size_t begin = value.find_first_not_of(" \t");
  if (begin == std::string::npos) {
    return std::string();
  }
  size_t end = value.find_last_not_of(" \t");
  return value.substr(begin, end - begin + 1);
}

}  // namespace

const char* tns::LogCategoryName(LogCategory category) {
  size_t index = static_cast<size_t>(category);
  return index < kLogCategoryCount ? kLogCategoryNames[index] : "unknown";
}

std::string tns::AllLogCategoryNames() {
  std::string names;
  for (size_t i = 0; i < kLogCategoryCount; ++i) {
    if (!names.empty()) {
      names += ",";
    }
    names += kLogCategoryNames[i];
  }
  return names;
}

uint32_t tns::ParseLogCategories(const std::string& list, bool* hadUnknown) {
  if (hadUnknown != nullptr) {
    *hadUnknown = false;
  }

  uint32_t mask = 0;
  size_t start = 0;
  while (start <= list.size()) {
    size_t comma = list.find(',', start);
    size_t length = comma == std::string::npos ? std::string::npos : comma - start;
    std::string name = TrimAsciiSpace(list.substr(start, length));

    if (!name.empty()) {
      bool matched = false;
      for (size_t i = 0; i < kLogCategoryCount; ++i) {
        if (name == kLogCategoryNames[i]) {
          mask |= 1u << i;
          matched = true;
          break;
        }
      }
      if (!matched && hadUnknown != nullptr) {
        *hadUnknown = true;
      }
    }

    if (comma == std::string::npos) {
      break;
    }
    start = comma + 1;
  }
  return mask;
}

std::string tns::EnabledLogCategoryNames() {
  uint32_t mask = g_enabledLogCategories.load(std::memory_order_relaxed);
  std::string names;
  for (size_t i = 0; i < kLogCategoryCount; ++i) {
    if ((mask & (1u << i)) == 0) {
      continue;
    }
    if (!names.empty()) {
      names += ",";
    }
    names += kLogCategoryNames[i];
  }
  return names;
}

void tns::SetEnabledLogCategories(uint32_t mask) {
  g_enabledLogCategories.store(mask, std::memory_order_relaxed);
}

void tns::InitializeLogCategoriesFromEnvironment() {
  const char* value = getenv("NS_DEBUG");
  if (value == nullptr || *value == '\0') {
    return;
  }

  bool hadUnknown = false;
  SetEnabledLogCategories(ParseLogCategories(value, &hadUnknown));
  if (hadUnknown) {
    Log("NS_DEBUG: ignoring unknown categories in '%s'; valid categories are %s", value,
        AllLogCategoryNames().c_str());
  }
}

bool tns::IsDevNull(int fd) {
  struct stat target;
  struct stat devNull;
  return fstat(fd, &target) == 0 && stat("/dev/null", &devNull) == 0 &&
         S_ISCHR(target.st_mode) && target.st_rdev == devNull.st_rdev;
}

// A console attached to the app would show the headers, so they also need stdout
// to go nowhere, as it does when the CLI launches the app.
int tns::LogFormat() {
  if (RuntimeConfig.ApplicationPath.empty()) {
    return 0;
  }

  static const int format = [] {
    id value = Runtime::GetAppConfigValue("logFormat");
    if (![value isKindOfClass:[NSNumber class]] || !IsDevNull(STDOUT_FILENO)) {
      return 0;
    }
    return std::clamp([value intValue], 0, kNewestLogFormat);
  }();
  return format;
}

uint32_t tns::NextLogMessageId() {
  static std::atomic<uint32_t> lastMessageId{0};
  return lastMessageId.fetch_add(1, std::memory_order_relaxed) + 1;
}

void tns::EmitDebugLog(LogCategory category, const char* format, ...) {
  va_list ap;
  va_start(ap, format);

  char stackBuffer[1024];
  va_list apCopy;
  va_copy(apCopy, ap);
  int needed = vsnprintf(stackBuffer, sizeof(stackBuffer), format, apCopy);
  va_end(apCopy);

  if (needed < 0) {
    va_end(ap);
    return;
  }

  if (static_cast<size_t>(needed) < sizeof(stackBuffer)) {
    WriteDebugLine(category, stackBuffer);
  } else {
    std::vector<char> heapBuffer(static_cast<size_t>(needed) + 1);
    vsnprintf(heapBuffer.data(), heapBuffer.size(), format, ap);
    WriteDebugLine(category, heapBuffer.data());
  }

  va_end(ap);
}

const char* tns::ReleasedReasonMessage(ReleasedReason reason) {
  switch (reason) {
    case tns::ReleasedReason::kCollected:
      return "The native object was released when its wrapper was garbage collected";
    case tns::ReleasedReason::kExplicit:
      return "The native object was released by __releaseNativeCounterpart";
    case tns::ReleasedReason::kTeardown:
      return "The native object was released at runtime teardown";
    case tns::ReleasedReason::kDeallocated:
      return "The native object was deallocated after lending this receiver to JS from -dealloc";
    case tns::ReleasedReason::kNone:
      break;
  }
  return "The native object has been released or is not a valid native object";
}

namespace {

// Shared by GetValueOrReport and ReportReleasedObject: one message format, one
// event, one deduplication marker.
bool ApplyReleasedObjectPolicy(Isolate* isolate, const Local<Value>& val, const char* text,
                               const char* operation, bool canThrow) {
  if (tns::ObjectManager::LifetimeStats* stats = tns::ObjectManager::GetLifetimeStats(isolate)) {
    stats->releasedAccesses++;
  }
  std::string message = std::string(text) + " (" + operation + ")";

  if (canThrow && tns::GetReleasedObjectPolicy() == tns::ReleasedObjectPolicy::kThrow) {
    isolate->ThrowException(v8::Exception::ReferenceError(tns::ToV8String(isolate, message)));
    return false;
  }

  Local<Context> context = isolate->GetCurrentContext();
  std::optional<Context::Scope> contextScope;
  if (context.IsEmpty() && val->IsObject()) {
    // Collection adapters convert elements from native callbacks that may not
    // have entered a context.
    context = tns::GetCreationContextOrCurrent(isolate, val.As<Object>());
    if (!context.IsEmpty()) {
      contextScope.emplace(context);
    }
  }
  if (context.IsEmpty()) {
    return true;
  }
  if (val->IsObject()) {
    // One report per husk object: a released buffer touched in a tight loop
    // must not flood the event queue.
    Local<Private> reported =
        Private::ForApi(isolate, tns::ToV8String(isolate, "ns:releasedAccessReported"));
    Local<Object> obj = val.As<Object>();
    if (obj->HasPrivate(context, reported).FromMaybe(false)) {
      return true;
    }
    obj->SetPrivate(context, reported, v8::True(isolate)).FromMaybe(false);
  }

  // The error is created here so its stack names the touch site.
  Local<Value> error = v8::Exception::ReferenceError(tns::ToV8String(isolate, message));
  auto* report =
      new ReleasedAccessReport{isolate, v8::Global<v8::Value>(isolate, error), operation};
  isolate->EnqueueMicrotask(DispatchReleasedAccessMicrotask, report);
  return true;
}

std::atomic<int> wrapperLifetimeWarnings_{-1};

}  // namespace

tns::BaseDataWrapper* tns::GetValueOrReport(Isolate* isolate, const Local<Value>& val,
                                            const char* operation) {
  BaseDataWrapper* wrapper = tns::GetValueForMarshalling(isolate, val);
  if (wrapper != nullptr) {
    return wrapper;
  }
  ApplyReleasedObjectPolicy(isolate, val, ReleasedReasonMessage(GetReleasedReason(val)), operation,
                            true);
  return nullptr;
}

namespace {

constexpr int kReleasedReasonCount = static_cast<int>(tns::ReleasedReason::kDeallocated);

struct ReleasedMarkers {
  v8::Eternal<v8::Symbol> reasons[kReleasedReasonCount];
};

}  // namespace

void tns::InitReleasedMarkers(Isolate* isolate) {
  ReleasedMarkers* markers = Caches::StateFor<ReleasedMarkers>(isolate);
  if (markers == nullptr) {
    return;
  }
  for (int i = 0; i < kReleasedReasonCount; i++) {
    if (markers->reasons[i].IsEmpty()) {
      markers->reasons[i].Set(isolate,
                              v8::Symbol::New(isolate, tns::ToV8String(isolate, "ns:released")));
    }
  }
}

void tns::MarkReleased(Isolate* isolate, const Local<Object>& obj, ReleasedReason reason) {
  Local<Value> target = tns::UnwrapProxy(obj);
  // Read without the validity check: teardown marks after InvalidateIsolate.
  ReleasedMarkers* markers = Caches::ExistingStateFor<ReleasedMarkers>(isolate);
  int index = static_cast<int>(reason) - 1;
  if (markers != nullptr && index >= 0 && index < kReleasedReasonCount &&
      !markers->reasons[index].IsEmpty() && !target.IsEmpty() && target->IsObject() &&
      target.As<Object>()->InternalFieldCount() > 0) {
    target.As<Object>()->SetInternalField(0, markers->reasons[index].Get(isolate));
    return;
  }
  // Wrappers kept in the `metadata` private have no field for the marker; they
  // are only cleared, and read as plain objects afterwards.
  tns::DeleteValue(isolate, obj);
}

tns::ReleasedReason tns::GetReleasedReason(const Local<Value>& val) {
  Local<Value> target = tns::UnwrapProxy(val);
  if (target.IsEmpty() || !target->IsObject()) {
    return ReleasedReason::kNone;
  }
  Local<Object> obj = target.As<Object>();
  if (obj->InternalFieldCount() < 1) {
    return ReleasedReason::kNone;
  }
  Local<Value> field = obj->GetInternalField(0).As<v8::Value>();
  if (field.IsEmpty()) {
    return ReleasedReason::kNone;
  }
  if (field->IsObject()) {
    Local<Object> receiver = SuperAliasReceiver(obj);
    return receiver.IsEmpty() ? ReleasedReason::kNone : GetReleasedReason(receiver);
  }
  if (!field->IsSymbol()) {
    return ReleasedReason::kNone;
  }
  Isolate* isolate = v8::Isolate::GetCurrent();
  ReleasedMarkers* markers = Caches::ExistingStateFor<ReleasedMarkers>(isolate);
  if (markers == nullptr) {
    return ReleasedReason::kNone;
  }
  for (int i = 0; i < kReleasedReasonCount; i++) {
    if (!markers->reasons[i].IsEmpty() && markers->reasons[i].Get(isolate) == field) {
      return static_cast<ReleasedReason>(i + 1);
    }
  }
  return ReleasedReason::kNone;
}

void tns::ThrowReleasedObject(Isolate* isolate, ReleasedReason reason,
                              const std::string& operation) {
  if (tns::ObjectManager::LifetimeStats* stats = tns::ObjectManager::GetLifetimeStats(isolate)) {
    stats->releasedAccesses++;
  }
  std::string message = std::string(ReleasedReasonMessage(reason)) + " (" + operation + ")";
  throw NativeScriptException(
      isolate, v8::Exception::ReferenceError(tns::ToV8String(isolate, message)), message);
}

bool tns::ReportReleasedObject(Isolate* isolate, const Local<Value>& val, ReleasedReason reason,
                               const char* operation, bool canThrow) {
  return ApplyReleasedObjectPolicy(isolate, val, ReleasedReasonMessage(reason), operation,
                                   canThrow);
}

bool tns::WrapperLifetimeWarningsEnabled() {
  int value = wrapperLifetimeWarnings_.load(std::memory_order_relaxed);
  if (value >= 0) {
    return value != 0;
  }
  bool enabled = RuntimeConfig.IsDebug;
  id config = Runtime::GetAppConfigValue("wrapperLifetime");
  if ([config isKindOfClass:[NSDictionary class]]) {
    id warnings = ((NSDictionary*)config)[@"warnings"];
    if ([warnings isKindOfClass:[NSNumber class]]) {
      enabled = [warnings boolValue];
    }
  }
  int expected = -1;
  wrapperLifetimeWarnings_.compare_exchange_strong(expected, enabled ? 1 : 0,
                                                   std::memory_order_relaxed);
  return wrapperLifetimeWarnings_.load(std::memory_order_relaxed) != 0;
}

void tns::SetWrapperLifetimeWarnings(bool enabled) {
  wrapperLifetimeWarnings_.store(enabled ? 1 : 0, std::memory_order_relaxed);
}

void tns::DeleteValue(Isolate* isolate, const Local<Value>& val) {
  Local<Value> target = tns::UnwrapProxy(val);
  if (target.IsEmpty() || target->IsNullOrUndefined() || !target->IsObject()) {
    return;
  }

  Local<Object> obj = target.As<Object>();
  if (obj->InternalFieldCount() > 0) {
    obj->SetInternalField(0, v8::Undefined(isolate));
    return;
  }

  Local<v8::String> metadataKey = tns::ToV8String(isolate, "metadata");
  Local<Value> metadataProp = tns::GetPrivateValue(obj, metadataKey);
  if (metadataProp.IsEmpty() || metadataProp->IsNullOrUndefined() || !metadataProp->IsExternal()) {
    return;
  }

  Local<Context> context = tns::GetCreationContextOrCurrent(isolate, obj);
  Local<Private> privateKey = Private::ForApi(isolate, metadataKey);

  bool success = obj->DeletePrivate(context, privateKey).FromMaybe(false);
  tns::Assert(success, isolate);
}

std::vector<Local<Value>> tns::ArgsToVector(const FunctionCallbackInfo<Value>& info) {
  std::vector<Local<Value>> args;
  args.reserve(info.Length());
  for (int i = 0; i < info.Length(); i++) {
    args.push_back(info[i]);
  }
  return args;
}

bool tns::IsArrayOrArrayLike(Isolate* isolate, const Local<Value>& value) {
  Local<Value> target = tns::UnwrapProxy(value);
  if (target.IsEmpty()) {
    return false;
  }

  if (target->IsArray()) {
    return true;
  }

  if (!target->IsObject()) {
    return false;
  }

  Local<Object> obj = target.As<Object>();
  Local<Context> context = tns::GetCreationContextOrCurrent(isolate, obj);
  return obj->Has(context, ToV8String(isolate, "length")).FromMaybe(false);
}

void* tns::TryGetBufferFromArrayBuffer(const v8::Local<v8::Value>& value, bool& isArrayBuffer) {
  isArrayBuffer = false;

  if (value.IsEmpty() ||
      (!value->IsArrayBuffer() && !value->IsArrayBufferView() && !value->IsSharedArrayBuffer())) {
    return nullptr;
  }

  std::shared_ptr<BackingStore> backingStore;
  size_t byteOffset = 0;
  if (value->IsArrayBufferView()) {
    isArrayBuffer = true;
    auto view = value.As<ArrayBufferView>();
    byteOffset = view->ByteOffset();
    auto buffer = view->Buffer();
    if (!buffer.IsEmpty()) {
      backingStore = buffer->GetBackingStore();
    }
  } else if (value->IsArrayBuffer()) {
    isArrayBuffer = true;
    backingStore = value.As<ArrayBuffer>()->GetBackingStore();
  } else if (value->IsSharedArrayBuffer()) {
    isArrayBuffer = true;
    backingStore = value.As<SharedArrayBuffer>()->GetBackingStore();
  }

  if (!backingStore) {
    return nullptr;
  }

  uint8_t* data = static_cast<uint8_t*>(backingStore->Data());
  if (data == nullptr) {
    return nullptr;
  }

  return data + byteOffset;
}

struct LockAndCV {
  std::mutex m;
  std::condition_variable cv;
};

void tns::ExecuteOnRunLoop(CFRunLoopRef queue, void (^func)(void), bool async) {
  if (!async) {
    bool __block finished = false;
    auto v = new LockAndCV;
    std::unique_lock<std::mutex> lock(v->m);
    CFRunLoopPerformBlock(queue, kCFRunLoopCommonModes, ^(void) {
      func();
      {
        std::unique_lock lk(v->m);
        finished = true;
      }
      v->cv.notify_all();
    });
    CFRunLoopWakeUp(queue);
    while (!finished) {
      v->cv.wait(lock);
    }
    delete v;
  } else {
    CFRunLoopPerformBlock(queue, kCFRunLoopCommonModes, func);
    CFRunLoopWakeUp(queue);
  }
}

void tns::ExecuteOnDispatchQueue(dispatch_queue_t queue, std::function<void()> func, bool async) {
  if (async) {
    dispatch_async(queue, ^(void) {
      func();
    });
  } else {
    dispatch_sync(queue, ^(void) {
      func();
    });
  }
}

void tns::ExecuteOnMainThread(std::function<void()> func, bool async) {
  if (async) {
    dispatch_async(dispatch_get_main_queue(), ^(void) {
      func();
    });
  } else {
    dispatch_sync(dispatch_get_main_queue(), ^(void) {
      func();
    });
  }
}

void tns::LogError(Isolate* isolate, TryCatch& tc) {
  if (!tc.HasCaught()) {
    return;
  }

  Log(@"Native stack trace:");
  LogBacktrace();

  Local<Value> stack;
  Local<Context> context = isolate->GetCurrentContext();
  bool success = tc.StackTrace(context).ToLocal(&stack);
  if (!success || stack.IsEmpty()) {
    return;
  }

  Local<v8::String> stackV8Str;
  success = stack->ToDetailString(context).ToLocal(&stackV8Str);
  if (!success || stackV8Str.IsEmpty()) {
    return;
  }

  std::string stackTraceStr = tns::ToString(isolate, stackV8Str);
  stackTraceStr = ReplaceAll(stackTraceStr, RuntimeConfig.BaseDir, "");

  Log(@"JavaScript error:");
  Log(@"%s", stackTraceStr.c_str());
}

std::string tns::GetNativeWrapperHint(Isolate* isolate, const Local<Value>& value) {
  BaseDataWrapper* wrapper = tns::GetValue(isolate, value);
  if (wrapper == nullptr) {
    return std::string();
  }

  switch (wrapper->Type()) {
    case WrapperType::ObjCObject: {
      id data = static_cast<ObjCDataWrapper*>(wrapper)->Data();
      return data != nil ? std::string(object_getClassName(data)) : "ObjCObject";
    }
    case WrapperType::ObjCClass: {
      Class klass = static_cast<ObjCClassWrapper*>(wrapper)->Klass();
      return klass != nil ? "class " + std::string(class_getName(klass)) : "ObjCClass";
    }
    case WrapperType::ObjCProtocol: {
      Protocol* proto = static_cast<ObjCProtocolWrapper*>(wrapper)->Proto();
      return proto != nil ? "protocol " + std::string(protocol_getName(proto)) : "ObjCProtocol";
    }
    case WrapperType::Pointer:
      return "Pointer";
    case WrapperType::Block:
      return "Block";
    case WrapperType::Function:
      return "NativeFunction";
    default:
      // Remaining wrapper kinds (structs, references, enums, ...) format fine
      // through the ordinary object path.
      return std::string();
  }
}

std::string tns::ReplaceAll(const std::string source, std::string find, std::string replacement) {
  std::string result = source;
  size_t pos = result.find(find);
  while (pos != std::string::npos) {
    result.replace(pos, find.size(), replacement);
    pos = result.find(find, pos + replacement.size());
  }

  return result;
}

namespace {

const char* ImageArch(const struct mach_header* header) {
  switch (header->cputype) {
    case CPU_TYPE_ARM64:
      return (header->cpusubtype & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E ? "arm64e" : "arm64";
    case CPU_TYPE_X86_64:
      return "x86_64";
    default:
      return "?";
  }
}

// Same spelling as `dwarfdump --uuid`, so a log line can be matched to its dSYM by eye.
std::string ImageUUID(const struct mach_header* header) {
  if (header->magic != MH_MAGIC_64) {
    return "?";
  }
  const uint8_t* cursor = reinterpret_cast<const uint8_t*>(header) + sizeof(struct mach_header_64);
  for (uint32_t i = 0; i < header->ncmds; i++) {
    const struct load_command* command = reinterpret_cast<const struct load_command*>(cursor);
    if (command->cmd == LC_UUID) {
      uuid_string_t uuid;
      uuid_unparse_upper(reinterpret_cast<const struct uuid_command*>(command)->uuid, uuid);
      return uuid;
    }
    cursor += command->cmdsize;
  }
  return "?";
}

const char* ImageName(const char* path) {
  const char* slash = strrchr(path, '/');
  return slash != nullptr ? slash + 1 : path;
}

}  // namespace

// Frames use the crash-report layout (`image address load_address + offset`) and end with
// the images' load addresses and UUIDs, so `atos` can resolve them against the dSYM. The
// symbol name is only dladdr's nearest exported symbol: the release framework has no local
// symbols, so for internal functions it names the wrong function.
void tns::LogBacktrace(int skip) {
  void* callstack[128];
  const int nMaxFrames = sizeof(callstack) / sizeof(callstack[0]);
  const int addressWidth = int(2 + sizeof(void*) * 2);
  char buf[1024];
  int nFrames = backtrace(callstack, nMaxFrames);
  char** symbols = backtrace_symbols(callstack, nFrames);
  std::vector<Dl_info> images;

  for (int i = skip; i < nFrames; i++) {
    Dl_info info;
    if (!dladdr(callstack[i], &info) || info.dli_fbase == nullptr || info.dli_fname == nullptr) {
      snprintf(buf, sizeof(buf), "%-3d %*p %s\n", i, addressWidth, callstack[i],
               symbols != nullptr ? symbols[i] : "");
      Log(@"%s", buf);
      continue;
    }

    bool seen = false;
    for (const Dl_info& image : images) {
      seen = seen || image.dli_fbase == info.dli_fbase;
    }
    if (!seen) {
      images.push_back(info);
    }

    int written = snprintf(buf, sizeof(buf), "%-3d %-30s %*p %p + %zu", i,
                           ImageName(info.dli_fname), addressWidth, callstack[i], info.dli_fbase,
                           size_t((char*)callstack[i] - (char*)info.dli_fbase));
    if (info.dli_sname != nullptr && written > 0 && size_t(written) < sizeof(buf)) {
      char* demangled = nullptr;
      int status = -1;
      if (info.dli_sname[0] == '_') {
        demangled = abi::__cxa_demangle(info.dli_sname, nullptr, nullptr, &status);
      }
      snprintf(buf + written, sizeof(buf) - written, " %s + %zd",
               status == 0 ? demangled : info.dli_sname,
               (char*)callstack[i] - (char*)info.dli_saddr);
      free(demangled);
    }
    Log(@"%s\n", buf);
  }
  free(symbols);
  if (nFrames == nMaxFrames) {
    Log(@"[truncated]");
  }

  if (!images.empty()) {
    Log(@"Binary images:");
    for (const Dl_info& image : images) {
      const struct mach_header* header = static_cast<const struct mach_header*>(image.dli_fbase);
      snprintf(buf, sizeof(buf), "%p %s %s <%s> %s\n", image.dli_fbase, ImageName(image.dli_fname),
               ImageArch(header), ImageUUID(header).c_str(), image.dli_fname);
      Log(@"%s", buf);
    }
  }
}

const std::string tns::GetStackTrace(Isolate* isolate) {
  Local<StackTrace> stack =
      StackTrace::CurrentStackTrace(isolate, 10, StackTrace::StackTraceOptions::kDetailed);
  int framesCount = stack->GetFrameCount();
  std::stringstream ss;
  for (int i = 0; i < framesCount; i++) {
    Local<StackFrame> frame = stack->GetFrame(isolate, i);
    ss << BuildStacktraceFrameMessage(isolate, frame) << std::endl;
  }
  return ss.str();
}

const std::string tns::GetCurrentScriptUrl(Isolate* isolate) {
  Local<StackTrace> stack =
      StackTrace::CurrentStackTrace(isolate, 1, StackTrace::StackTraceOptions::kDetailed);
  int framesCount = stack->GetFrameCount();
  if (framesCount > 0) {
    Local<StackFrame> frame = stack->GetFrame(isolate, 0);
    return tns::BuildStacktraceFrameLocationPart(isolate, frame);
  }

  return "";
}

std::string tns::RemapStackTraceIfAvailable(Isolate* isolate, const std::string& stackTrace) {
  if (stackTrace.empty()) {
    return stackTrace;
  }
  if (isolate == nullptr) {
    return stackTrace;
  }

  v8::Locker locker(isolate);
  Isolate::Scope isolateScope(isolate);
  HandleScope handleScope(isolate);
  Local<Context> context = Caches::Get(isolate)->GetContext();
  if (context.IsEmpty()) {
    return stackTrace;
  }
  Context::Scope contextScope(context);
  Local<Object> global = context->Global();
  Local<Value> remapFnVal;
  bool hasRemap =
      global->Get(context, tns::ToV8String(isolate, "__ns_remapStack")).ToLocal(&remapFnVal);
  if (hasRemap && remapFnVal->IsFunction()) {
    Local<v8::Function> remapFn = remapFnVal.As<v8::Function>();
    Local<Value> args[] = {tns::ToV8String(isolate, stackTrace)};
    Local<Value> remapped;
    if (remapFn->Call(context, global, 1, args).ToLocal(&remapped) && remapped->IsString()) {
      return tns::ToString(isolate, remapped.As<v8::String>());
    }
  }
  return stackTrace;
}

std::string tns::GetSmartStackTrace(Isolate* isolate, v8::TryCatch* tryCatch,
                                    v8::Local<v8::Value> exception) {
  std::string stack;
  Local<Context> context = isolate->GetCurrentContext();

  // 1) Prefer exception.stack when provided
  if (!exception.IsEmpty()) {
    if (exception->IsObject()) {
      Local<Object> excObj = exception.As<Object>();
      Local<Value> stackVal;
      if (excObj->Get(context, tns::ToV8String(isolate, "stack")).ToLocal(&stackVal) &&
          stackVal->IsString()) {
        stack = tns::ToString(isolate, stackVal.As<v8::String>());
      }
    }

    // Fallback to v8::Exception::GetStackTrace on the exception value
    if (stack.empty()) {
      Local<StackTrace> v8Stack = v8::Exception::GetStackTrace(exception);
      if (!v8Stack.IsEmpty()) {
        int framesCount = v8Stack->GetFrameCount();
        std::stringstream ss;
        for (int i = 0; i < framesCount; i++) {
          Local<StackFrame> frame = v8Stack->GetFrame(isolate, i);
          ss << BuildStacktraceFrameMessage(isolate, frame) << std::endl;
        }
        stack = ss.str();
      }
    }
  }

  // 2) TryCatch-provided stack if available
  if (stack.empty() && tryCatch != nullptr) {
    Local<Value> stackVal;
    if (tryCatch->StackTrace(context).ToLocal(&stackVal) && stackVal->IsString()) {
      stack = tns::ToString(isolate, stackVal.As<v8::String>());
    } else {
      Local<Message> message = tryCatch->Message();
      if (!message.IsEmpty()) {
        Local<StackTrace> v8Stack = message->GetStackTrace();
        if (!v8Stack.IsEmpty()) {
          int framesCount = v8Stack->GetFrameCount();
          std::stringstream ss;
          for (int i = 0; i < framesCount; i++) {
            Local<StackFrame> frame = v8Stack->GetFrame(isolate, i);
            ss << BuildStacktraceFrameMessage(isolate, frame) << std::endl;
          }
          stack = ss.str();
        }
      }
    }
  }

  // 3) Finally, current stack if still empty
  if (stack.empty()) {
    stack = tns::GetStackTrace(isolate);
  }

  return stack;
}

const std::string tns::BuildStacktraceFrameLocationPart(Isolate* isolate, Local<StackFrame> frame) {
  std::stringstream ss;

  Local<v8::String> scriptName = frame->GetScriptNameOrSourceURL();
  std::string scriptNameStr = tns::ToString(isolate, scriptName);
  scriptNameStr = tns::ReplaceAll(scriptNameStr, RuntimeConfig.BaseDir, "");

  if (scriptNameStr.length() < 1) {
    ss << "VM";
  } else {
    ss << scriptNameStr << ":" << frame->GetLineNumber() << ":" << frame->GetColumn();
  }

  std::string stringResult = ss.str();

  return stringResult;
}

const std::string tns::BuildStacktraceFrameMessage(Isolate* isolate, Local<StackFrame> frame) {
  std::stringstream ss;

  Local<v8::String> functionName = frame->GetFunctionName();
  std::string functionNameStr = tns::ToString(isolate, functionName);
  if (functionNameStr.empty()) {
    functionNameStr = "<anonymous>";
  }

  if (frame->IsConstructor()) {
    ss << "at new " << functionNameStr << " ("
       << tns::BuildStacktraceFrameLocationPart(isolate, frame) << ")";
  } else if (frame->IsEval()) {
    ss << "eval at " << BuildStacktraceFrameLocationPart(isolate, frame) << std::endl;
  } else {
    ss << "at " << functionNameStr << " (" << tns::BuildStacktraceFrameLocationPart(isolate, frame)
       << ")";
  }

  std::string stringResult = ss.str();

  return stringResult;
}

bool tns::LiveSync(Isolate* isolate) {
  v8::Locker locker(isolate);
  Isolate::Scope isolate_scope(isolate);
  HandleScope handle_scope(isolate);
  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  Local<Context> context = cache->GetContext();
  Local<Object> global = context->Global();
  Local<Value> value;
  bool success = global->Get(context, tns::ToV8String(isolate, "__onLiveSync")).ToLocal(&value);
  if (!success || value.IsEmpty() || !value->IsFunction()) {
    return false;
  }

  Local<v8::Function> liveSyncFunc = value.As<v8::Function>();
  Local<Value> args[0];
  Local<Value> result;

  TryCatch tc(isolate);
  success = liveSyncFunc->Call(context, v8::Undefined(isolate), 0, args).ToLocal(&result);
  if (!success || tc.HasCaught()) {
    if (tc.HasCaught()) {
      tns::LogError(isolate, tc);
    }
    return false;
  }

  return true;
}

void tns::Fatal(const char* location, const std::string& message) {
  // A check failing while this reports (say, inside the JS stack walk) must
  // not recurse.
  static thread_local bool reporting = false;
  if (reporting) {
    abort();
  }
  reporting = true;

  Log(@"====== Fatal error ======");
  Log(@"Location: %s", location != nullptr ? location : "<unknown location>");
  Log(@"Message: %s", message.c_str());
  Log(@"Native stack trace:");
  LogBacktrace();

  // Reading the JS stack needs the isolate entered on this thread.
  if (Isolate* isolate = v8::Isolate::TryGetCurrent()) {
    HandleScope handleScope(isolate);
    Log(@"JavaScript stack trace:");
    std::string stack = tns::GetStackTrace(isolate);
    Log(@"%s", stack.c_str());
  }

  // abort(), not assert(): this must stop the process whether or not NDEBUG
  // is defined.
  abort();
}

void tns::Assert(bool condition, Isolate* isolate, std::string const& reason, const char* file,
                 int line) {
  (void)isolate;
  if (condition) [[likely]] {
    return;
  }
  std::string location =
      std::string(file != nullptr ? file : "<unknown location>") + ":" + std::to_string(line);
  tns::Fatal(location.c_str(), reason.empty() ? "assertion failed" : reason);
}

namespace tns {
Local<v8::FunctionTemplate> NewFunctionTemplate(v8::Isolate* isolate, v8::FunctionCallback callback,
                                                Local<v8::Value> data,
                                                Local<v8::Signature> signature,
                                                v8::ConstructorBehavior behavior,
                                                v8::SideEffectType side_effect_type,
                                                const v8::CFunction* c_function) {
  return v8::FunctionTemplate::New(isolate, callback, data, signature, 0, behavior,
                                   side_effect_type, c_function);
}
void SetMethod(Local<v8::Context> context, Local<v8::Object> that, const char* name,
               v8::FunctionCallback callback, Local<v8::Value> data) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::Function> function =
      NewFunctionTemplate(isolate, callback, data, Local<v8::Signature>(),
                          v8::ConstructorBehavior::kThrow, v8::SideEffectType::kHasSideEffect)
          ->GetFunction(context)
          .ToLocalChecked();
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->Set(context, name_string, function).Check();
  function->SetName(name_string);  // NODE_SET_METHOD() compatibility.
}
void SetMethod(v8::Isolate* isolate, v8::Local<v8::Template> that, const char* name,
               v8::FunctionCallback callback, Local<v8::Value> data) {
  Local<v8::FunctionTemplate> t =
      NewFunctionTemplate(isolate, callback, data, Local<v8::Signature>(),
                          v8::ConstructorBehavior::kThrow, v8::SideEffectType::kHasSideEffect);
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->Set(name_string, t);
}
void SetFastMethod(Isolate* isolate, Local<Template> that, const char* name,
                   v8::FunctionCallback slow_callback, const v8::CFunction* c_function,
                   Local<v8::Value> data) {
  Local<v8::FunctionTemplate> t = NewFunctionTemplate(
      isolate, slow_callback, data, Local<v8::Signature>(), v8::ConstructorBehavior::kThrow,
      v8::SideEffectType::kHasSideEffect, c_function);
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->Set(name_string, t);
}
void SetFastMethod(Local<v8::Context> context, Local<v8::Object> that, const char* name,
                   v8::FunctionCallback slow_callback, const v8::CFunction* c_function,
                   Local<v8::Value> data) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::Function> function =
      NewFunctionTemplate(isolate, slow_callback, data, Local<v8::Signature>(),
                          v8::ConstructorBehavior::kThrow, v8::SideEffectType::kHasSideEffect,
                          c_function)
          ->GetFunction(context)
          .ToLocalChecked();
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->Set(context, name_string, function).Check();
}
void SetFastMethodNoSideEffect(Local<v8::Context> context, Local<v8::Object> that, const char* name,
                               v8::FunctionCallback slow_callback, const v8::CFunction* c_function,
                               Local<v8::Value> data) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::Function> function =
      NewFunctionTemplate(isolate, slow_callback, data, Local<v8::Signature>(),
                          v8::ConstructorBehavior::kThrow, v8::SideEffectType::kHasNoSideEffect,
                          c_function)
          ->GetFunction(context)
          .ToLocalChecked();
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->Set(context, name_string, function).Check();
}
void SetFastMethodNoSideEffect(Isolate* isolate, Local<Template> that, const char* name,
                               v8::FunctionCallback slow_callback, const v8::CFunction* c_function,
                               Local<v8::Value> data) {
  Local<v8::FunctionTemplate> t = NewFunctionTemplate(
      isolate, slow_callback, data, Local<v8::Signature>(), v8::ConstructorBehavior::kThrow,
      v8::SideEffectType::kHasNoSideEffect, c_function);
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->Set(name_string, t);
}
void SetMethodNoSideEffect(Local<v8::Context> context, Local<v8::Object> that, const char* name,
                           v8::FunctionCallback callback, Local<v8::Value> data) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::Function> function =
      NewFunctionTemplate(isolate, callback, data, Local<v8::Signature>(),
                          v8::ConstructorBehavior::kThrow, v8::SideEffectType::kHasNoSideEffect)
          ->GetFunction(context)
          .ToLocalChecked();
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->Set(context, name_string, function).Check();
  function->SetName(name_string);  // NODE_SET_METHOD() compatibility.
}
void SetMethodNoSideEffect(Isolate* isolate, Local<v8::Template> that, const char* name,
                           v8::FunctionCallback callback, Local<v8::Value> data) {
  Local<v8::FunctionTemplate> t =
      NewFunctionTemplate(isolate, callback, data, Local<v8::Signature>(),
                          v8::ConstructorBehavior::kThrow, v8::SideEffectType::kHasNoSideEffect);
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->Set(name_string, t);
}
void SetProtoMethod(v8::Isolate* isolate, Local<v8::FunctionTemplate> that, const char* name,
                    v8::FunctionCallback callback, Local<v8::Value> data) {
  Local<v8::Signature> signature = v8::Signature::New(isolate, that);
  Local<v8::FunctionTemplate> t =
      NewFunctionTemplate(isolate, callback, data, signature, v8::ConstructorBehavior::kThrow,
                          v8::SideEffectType::kHasSideEffect);
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->PrototypeTemplate()->Set(name_string, t);
  t->SetClassName(name_string);  // NODE_SET_PROTOTYPE_METHOD() compatibility.
}
void SetProtoMethodNoSideEffect(v8::Isolate* isolate, Local<v8::FunctionTemplate> that,
                                const char* name, v8::FunctionCallback callback,
                                Local<v8::Value> data) {
  Local<v8::Signature> signature = v8::Signature::New(isolate, that);
  Local<v8::FunctionTemplate> t =
      NewFunctionTemplate(isolate, callback, data, signature, v8::ConstructorBehavior::kThrow,
                          v8::SideEffectType::kHasNoSideEffect);
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->PrototypeTemplate()->Set(name_string, t);
  t->SetClassName(name_string);  // NODE_SET_PROTOTYPE_METHOD() compatibility.
}
void SetInstanceMethod(v8::Isolate* isolate, Local<v8::FunctionTemplate> that, const char* name,
                       v8::FunctionCallback callback, Local<v8::Value> data) {
  Local<v8::Signature> signature = v8::Signature::New(isolate, that);
  Local<v8::FunctionTemplate> t =
      NewFunctionTemplate(isolate, callback, data, signature, v8::ConstructorBehavior::kThrow,
                          v8::SideEffectType::kHasSideEffect);
  // kInternalized strings are created in the old space.
  const v8::NewStringType type = v8::NewStringType::kInternalized;
  Local<v8::String> name_string = v8::String::NewFromUtf8(isolate, name, type).ToLocalChecked();
  that->InstanceTemplate()->Set(name_string, t);
  t->SetClassName(name_string);
}
void SetConstructorFunction(Local<v8::Context> context, Local<v8::Object> that, const char* name,
                            Local<v8::FunctionTemplate> tmpl, SetConstructorFunctionFlag flag) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  SetConstructorFunction(context, that, tns::OneByteString(isolate, name), tmpl, flag);
}
void SetConstructorFunction(Local<Context> context, Local<Object> that, Local<v8::String> name,
                            Local<FunctionTemplate> tmpl, SetConstructorFunctionFlag flag) {
  if (flag == SetConstructorFunctionFlag::SET_CLASS_NAME) tmpl->SetClassName(name);
  that->Set(context, name, tmpl->GetFunction(context).ToLocalChecked()).Check();
}
void SetConstructorFunction(Isolate* isolate, Local<Template> that, const char* name,
                            Local<FunctionTemplate> tmpl, SetConstructorFunctionFlag flag) {
  SetConstructorFunction(isolate, that, OneByteString(isolate, name), tmpl, flag);
}
void SetConstructorFunction(Isolate* isolate, Local<Template> that, Local<v8::String> name,
                            Local<FunctionTemplate> tmpl, SetConstructorFunctionFlag flag) {
  if (flag == SetConstructorFunctionFlag::SET_CLASS_NAME) tmpl->SetClassName(name);
  that->Set(name, tmpl);
}
};  // namespace tns
