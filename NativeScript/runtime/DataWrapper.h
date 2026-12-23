#ifndef DataWrapper_h
#define DataWrapper_h

#include <objc/runtime.h>

#include <atomic>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>

#include "Common.h"
#include "ConcurrentQueue.h"
#include "ExternalMemory.h"
#include "Metadata.h"
#include "UnfairLock.h"
#include "libffi.h"

namespace v8_inspector {
class WorkerInspectorClient;
}

namespace tns {

// Whether the calling thread is the one `isolate`'s runtime runs on (its event
// loop's thread). JS can also run on other threads, any that take the
// isolate's Locker. Several runtimes may share a thread. Defined in Runtime.mm.
bool OnRuntimeThreadOf(v8::Isolate* isolate);

class PrimitiveDataWrapper;
struct ObjectWeakCallbackState;
class EventLoop;

enum class WrapperType {
  Base = 1 << 0,
  Primitive = 1 << 1,
  Enum = 1 << 2,
  Struct = 1 << 3,
  StructType = 1 << 4,
  ObjCAllocObject = 1 << 5,
  ObjCObject = 1 << 6,
  ObjCClass = 1 << 7,
  ObjCProtocol = 1 << 8,
  Function = 1 << 9,
  AnonymousFunction = 1 << 10,
  Block = 1 << 11,
  Reference = 1 << 12,
  ReferenceType = 1 << 13,
  Pointer = 1 << 14,
  PointerType = 1 << 15,
  FunctionReference = 1 << 16,
  FunctionReferenceType = 1 << 17,
  ExtVector = 1 << 18,
  Worker = 1 << 19,
  UnmanagedType = 1 << 20,
};

struct V8Args {
 public:
  virtual v8::Local<v8::Value> operator[](int i) const = 0;
  virtual size_t Length() const = 0;
};

struct V8FunctionCallbackArgs : public V8Args {
 public:
  V8FunctionCallbackArgs(const v8::FunctionCallbackInfo<v8::Value>& info)
      : info_(info), length_(info.Length()) {}

  // Exactly `length` arguments: the ones past info.Length() read as
  // undefined, and the ones past `length` are dropped.
  V8FunctionCallbackArgs(const v8::FunctionCallbackInfo<v8::Value>& info,
                         size_t length)
      : info_(info), length_(length) {}

  v8::Local<v8::Value> operator[](int i) const override {
    return this->info_[i];
  }

  size_t Length() const override { return this->length_; }

 private:
  const v8::FunctionCallbackInfo<v8::Value>& info_;
  size_t length_;
};

struct V8VectorArgs : public V8Args {
 public:
  V8VectorArgs(const std::vector<v8::Local<v8::Value>>& args) : args_(args) {}

  v8::Local<v8::Value> operator[](int i) const override {
    return this->args_[i];
  }

  size_t Length() const override { return this->args_.size(); }

 private:
  const std::vector<v8::Local<v8::Value>>& args_;
};

struct V8SimpleValueArgs : public V8Args {
 public:
  V8SimpleValueArgs(v8::Local<v8::Value>& value) : value_(value) {}

  v8::Local<v8::Value> operator[](int i) const override { return this->value_; }

  size_t Length() const override { return 1; }

 private:
  v8::Local<v8::Value>& value_;
};

struct V8EmptyValueArgs : public V8Args {
 public:
  v8::Local<v8::Value> operator[](int i) const override {
    return v8::Local<v8::Value>();
  }

  size_t Length() const override { return 0; }
};

struct StructField {
 public:
  StructField(ptrdiff_t offset, ffi_type* ffiType, std::string name,
              const TypeEncoding* encoding)
      : offset_(offset), ffiType_(ffiType), name_(name), encoding_(encoding) {}

  ptrdiff_t Offset() const { return this->offset_; }

  ffi_type* FFIType() const { return this->ffiType_; }

  const std::string& Name() const { return this->name_; }

  const TypeEncoding* Encoding() const { return this->encoding_; }

 private:
  ptrdiff_t offset_;
  ffi_type* ffiType_;
  std::string name_;
  const TypeEncoding* encoding_;
};

// Owned by FFICall's process-wide struct-info cache and immutable once
// built, so every consumer (wrappers, call sites) holds a pointer or
// reference into that cache instead of a copy. Non-copyable to keep it that
// way: a copy would make the wrappers' pointers dangle.
struct StructInfo {
 public:
  StructInfo(std::string name, ffi_type* ffiType,
             std::vector<StructField> fields)
      : name_(std::move(name)), ffiType_(ffiType), fields_(std::move(fields)) {}

  StructInfo(const StructInfo&) = delete;
  StructInfo& operator=(const StructInfo&) = delete;

  const std::string& Name() const { return this->name_; }

  ffi_type* FFIType() const { return this->ffiType_; }

  const std::vector<StructField>& Fields() const { return this->fields_; }

 private:
  std::string name_;
  ffi_type* ffiType_;
  std::vector<StructField> fields_;
};

class BaseDataWrapper {
 public:
  BaseDataWrapper() : gcProtected_(false) {}

  virtual ~BaseDataWrapper() = default;

  const virtual WrapperType Type() { return WrapperType::Base; }

  bool IsGcProtected() { return this->gcProtected_; }

  void GcProtect() { this->gcProtected_ = true; }

  void GcUnprotect() { this->gcProtected_ = false; }

  ExternalMemoryCharge* ExternalCharge() { return this->externalCharge_.get(); }

  void SetExternalCharge(std::unique_ptr<ExternalMemoryCharge> charge) {
    this->externalCharge_ = std::move(charge);
  }

 private:
  bool gcProtected_;
  std::unique_ptr<ExternalMemoryCharge> externalCharge_;
};

class EnumDataWrapper : public BaseDataWrapper {
 public:
  EnumDataWrapper(std::string jsCode)
      : jsCode_(jsCode), hasCachedValue_(false), cachedValue_(0) {}

  const WrapperType Type() { return WrapperType::Enum; }

  std::string JSCode() { return jsCode_; }

  // Numeric value memoized by Interop::WriteValue so the enum's JS snippet is
  // compiled and evaluated at most once per wrapper.
  bool HasCachedValue() const { return hasCachedValue_; }
  double CachedValue() const { return cachedValue_; }
  void SetCachedValue(double value) {
    cachedValue_ = value;
    hasCachedValue_ = true;
  }

 private:
  std::string jsCode_;
  bool hasCachedValue_;
  double cachedValue_;
};

class PointerTypeWrapper : public BaseDataWrapper {
 public:
  const WrapperType Type() { return WrapperType::PointerType; }
};

class PointerWrapper : public BaseDataWrapper {
 public:
  PointerWrapper(void* data) : data_(data), isAdopted_(false) {}

  const WrapperType Type() { return WrapperType::Pointer; }

  void* Data() const { return this->data_; }

  void SetData(void* data) { this->data_ = data; }

  bool IsAdopted() const { return this->isAdopted_; }

  void SetAdopted(bool value) { this->isAdopted_ = value; }

 private:
  void* data_;
  bool isAdopted_;
};

class ReferenceTypeWrapper : public BaseDataWrapper {
 public:
  const WrapperType Type() { return WrapperType::ReferenceType; }
};

class ReferenceWrapper : public BaseDataWrapper {
 public:
  ReferenceWrapper(BaseDataWrapper* typeWrapper,
                   v8::Persistent<v8::Value>* value)
      : typeWrapper_(typeWrapper),
        value_(value),
        encoding_(nullptr),
        data_(nullptr),
        disposeData_(false) {}

  ~ReferenceWrapper() {
    if (this->value_ != nullptr) {
      value_->Reset();
      delete value_;
    }

    if (this->data_ != nullptr && this->disposeData_) {
      std::free(this->data_);
    }
  }

  const WrapperType Type() { return WrapperType::Reference; }

  BaseDataWrapper* TypeWrapper() { return this->typeWrapper_; }

  v8::Persistent<v8::Value>* Value() { return this->value_; }

  void SetValue(v8::Persistent<v8::Value>* value) {
    if (this->value_ != nullptr) {
      this->value_->Reset();
    }
    this->value_ = value;
  }

  const TypeEncoding* Encoding() { return this->encoding_; }

  void SetEncoding(const TypeEncoding* encoding) { this->encoding_ = encoding; }

  void* Data() const { return this->data_; }

  void SetData(void* data, bool disposeData = false) {
    if (this->data_ != nullptr && this->disposeData_) {
      std::free(this->data_);
    }
    this->data_ = data;
    this->disposeData_ = disposeData;
  }

 private:
  BaseDataWrapper* typeWrapper_;
  v8::Persistent<v8::Value>* value_;
  const TypeEncoding* encoding_;
  void* data_;
  bool disposeData_;
};

class PrimitiveDataWrapper : public BaseDataWrapper {
 public:
  PrimitiveDataWrapper(size_t size, const TypeEncoding* typeEncoding,
                       bool autoDeleteEncoding)
      : size_(size),
        typeEncoding_(typeEncoding),
        autoDeleteEncoding_(autoDeleteEncoding) {}
  ~PrimitiveDataWrapper() {
    if (autoDeleteEncoding_) {
      std::free((struct TypeEncoding*)typeEncoding_);
    }
  }

  const WrapperType Type() { return WrapperType::Primitive; }

  size_t Size() { return this->size_; }

  const TypeEncoding* TypeEncoding() { return this->typeEncoding_; }

 private:
  size_t size_;
  const struct TypeEncoding* typeEncoding_;
  bool autoDeleteEncoding_;
};

class StructTypeWrapper : public BaseDataWrapper {
 public:
  StructTypeWrapper(const struct StructInfo& structInfo)
      : structInfo_(&structInfo) {}

  const WrapperType Type() { return WrapperType::StructType; }

  const struct StructInfo& StructInfo() const { return *this->structInfo_; }

 private:
  const struct StructInfo* structInfo_;
};

enum class StructStorage {
  // The struct object owns a copy of the bytes.
  kCopy,
  // The struct object aliases bytes owned by whatever its parent field holds.
  kAlias,
};

// Constructed in place at the start of the ArrayBuffer backing store held in
// kStorageField (followed by the bytes, for kCopy) and destroyed by the store's
// deleter, so struct objects need no finalizer. V8 may run that deleter on a
// background thread, and never runs it at process exit: the destructor must
// not touch V8 or the isolate, and nothing may depend on it running. That
// ArrayBuffer must never reach JS (copy the bytes instead): a detach or
// transfer would pull the wrapper out from under the struct object.
class StructWrapper : public StructTypeWrapper {
 public:
  // Internal fields of a struct object after the wrapper (field 0). The parent
  // field holds whatever keeps aliased bytes alive: a view's parent struct
  // object, or the Pointer object a pointer-backed struct was built over. From
  // kFirstViewField on, one slot per struct-typed field caches its view.
  static constexpr int kParentField = 1;
  static constexpr int kStorageField = 2;
  static constexpr int kFirstViewField = 3;

  StructWrapper(const struct StructInfo& structInfo, void* data)
      : StructTypeWrapper(structInfo), data_(data) {}

  const WrapperType Type() { return WrapperType::Struct; }

  void* Data() const { return this->data_; }

 private:
  void* data_;
};

class ObjCAllocDataWrapper : public BaseDataWrapper {
 public:
  ObjCAllocDataWrapper(Class klass) : klass_(klass) {}

  const WrapperType Type() { return WrapperType::ObjCAllocObject; }

  Class Klass() { return this->klass_; }

 private:
  Class klass_;
};

class UnmanagedTypeWrapper : public BaseDataWrapper {
 public:
  UnmanagedTypeWrapper(uint8_t* data, const TypeEncoding* typeEncoding)
      : data_(data), typeEncoding_(typeEncoding), valueTaken_(false) {}

  const WrapperType Type() { return WrapperType::UnmanagedType; }

  uint8_t* Data() {
    this->valueTaken_ = true;
    return this->data_;
  }

  const TypeEncoding* TypeEncoding() { return this->typeEncoding_; }

  bool ValueTaken() { return this->valueTaken_; }

 private:
  uint8_t* data_;
  const tns::TypeEncoding* typeEncoding_;
  bool valueTaken_;
};

class ObjCDataWrapper : public BaseDataWrapper {
 public:
  ObjCDataWrapper(id data, const TypeEncoding* typeEncoding = nullptr)
      : bornOnRuntimeThread_(OnRuntimeThreadOf(v8::Isolate::TryGetCurrent())),
        data_(data),
        typeEncoding_(typeEncoding),
        klass_(object_getClass(data)) {}
  ~ObjCDataWrapper();

  const WrapperType Type() { return WrapperType::ObjCObject; }

  // A claim borrows its adapter. Weak loading atomically retains a live
  // adapter until the autorelease pool drains, or returns nil once its last
  // release has started, including while -dealloc waits for another isolate.
  id Data() { return adapterClaim_ ? objc_loadWeak(&data_) : data_; }

  // The adapter owns its claim, including after isolate teardown. Retirement
  // of the JS object must neither release the adapter nor free the claim.
  bool IsAdapterClaim() { return adapterClaim_; }
  void MarkAdapterClaim() {
    id adapter = data_;
    data_ = nil;
    objc_storeWeak(&data_, adapter);
    adapterClaim_ = true;
  }

  // Whether the object first reached JS on its runtime's thread, the stand-in
  // for "belongs to that thread": its native release must happen there too.
  bool BornOnRuntimeThread() { return this->bornOnRuntimeThread_; }
  void SetBornOnRuntimeThread() { this->bornOnRuntimeThread_ = true; }

  const TypeEncoding* TypeEncoding() { return this->typeEncoding_; }

  // The class Data() had when this wrapper was built. Data() alone cannot tell
  // whether the wrapper still describes the object living at that address, so
  // anything keyed on the raw pointer needs this to detect a recycled slot.
  Class Klass() { return this->klass_; }

  // Set for a wrapper whose handle ObjectManager::ReconcileOwnership keeps
  // strong while native code also retains the object, and weak once the
  // Instances entry is its only owner. The handle's finalizer state, needed to
  // re-arm it after a strong period.
  ObjectWeakCallbackState* OwnershipState() { return this->ownershipState_; }
  void SetOwnershipState(ObjectWeakCallbackState* state) { this->ownershipState_ = state; }

  // Registration state of a wrapper adopted by WrapperLifetime; null otherwise.
  // A wrapper has at most one of OwnershipState and LifetimeState.
  ObjectWeakCallbackState* LifetimeState() { return this->lifetimeState_; }
  void SetLifetimeState(ObjectWeakCallbackState* state) {
    this->lifetimeState_ = state;
  }

  // A wrapper that holds no reference to its object (one made for an object
  // already deallocating), so nothing may release on its behalf.
  bool IsBorrowed() { return this->borrowed_; }
  void MarkBorrowed() { this->borrowed_ = true; }

  // Retains on Data() held by interop.bufferFromData buffers. Those buffers
  // are JS's as much as the wrapper is, so ExternalMemory does not count them
  // as native owners. Each buffer's deleter decrements the count from
  // whichever thread frees it, possibly after this wrapper is gone, hence the
  // shared counter.
  std::shared_ptr<std::atomic<uint32_t>> BufferRetains() {
    if (this->bufferRetains_ == nullptr) {
      this->bufferRetains_ = std::make_shared<std::atomic<uint32_t>>(0);
    }
    return this->bufferRetains_;
  }
  uint32_t BufferRetainCount() const {
    return this->bufferRetains_ != nullptr
               ? this->bufferRetains_->load(std::memory_order_acquire)
               : 0;
  }

 private:
  bool adapterClaim_ = false;
  bool borrowed_ = false;
  bool bornOnRuntimeThread_;
  ObjectWeakCallbackState* ownershipState_ = nullptr;
  ObjectWeakCallbackState* lifetimeState_ = nullptr;
  std::shared_ptr<std::atomic<uint32_t>> bufferRetains_;
  id data_;
  const tns::TypeEncoding* typeEncoding_;
  Class klass_;
};

class ObjCClassWrapper : public BaseDataWrapper {
 public:
  ObjCClassWrapper(Class klazz, bool extendedClass = false,
                   bool esDerivedClass = false)
      : klass_(klazz),
        extendedClass_(extendedClass),
        esDerivedClass_(esDerivedClass) {}

  const WrapperType Type() { return WrapperType::ObjCClass; }

  Class Klass() { return this->klass_; }

  bool ExtendedClass() { return this->extendedClass_; }

  // true when the class was registered lazily from a plain ES `class X extends
  // NativeBase {}` constructor (see ClassBuilder::EnsureExtendedClass)
  bool ESDerivedClass() { return this->esDerivedClass_; }

 private:
  Class klass_;
  bool extendedClass_;
  bool esDerivedClass_;
};

class ObjCProtocolWrapper : public BaseDataWrapper {
 public:
  ObjCProtocolWrapper(Protocol* proto, const ProtocolMeta* protoMeta)
      : proto_(proto), protoMeta_(protoMeta) {}

  const WrapperType Type() { return WrapperType::ObjCProtocol; }

  Protocol* Proto() { return this->proto_; }

  const ProtocolMeta* ProtoMeta() { return this->protoMeta_; }

 private:
  Protocol* proto_;
  const ProtocolMeta* protoMeta_;
};

class FunctionWrapper : public BaseDataWrapper {
 public:
  FunctionWrapper(const FunctionMeta* meta) : meta_(meta) {}

  const WrapperType Type() { return WrapperType::Function; }

  const FunctionMeta* Meta() { return this->meta_; }

 private:
  const FunctionMeta* meta_;
};

class AnonymousFunctionWrapper : public BaseDataWrapper {
 public:
  AnonymousFunctionWrapper(void* functionPointer,
                           const TypeEncoding* parametersEncoding,
                           size_t parametersCount)
      : data_(functionPointer), parametersEncoding_(parametersEncoding) {}

  const WrapperType Type() { return WrapperType::AnonymousFunction; }

  void* Data() { return this->data_; }

  const TypeEncoding* ParametersEncoding() { return this->parametersEncoding_; }

 private:
  void* data_;
  const TypeEncoding* parametersEncoding_;
};

class BlockWrapper : public BaseDataWrapper {
 public:
  BlockWrapper(void* block, const TypeEncoding* typeEncoding, bool ownsBlock)
      : block_(block),
        typeEncoding_(typeEncoding),
        ownsBlock_(ownsBlock),
        bornOnRuntimeThread_(OnRuntimeThreadOf(v8::Isolate::TryGetCurrent())) {}

  const WrapperType Type() { return WrapperType::Block; }

  // Raw access is for wrappers that own a native block. A borrowed JS block
  // must be retained while the mutex excludes its dispose helper.
  void* Block() { return this->block_; }
  void* RetainBlock();
  // The borrowed JS block's address, or null once its disposal has started.
  const void* LiveBlock();
  void ClearBlock() {
    std::lock_guard<UnfairMutex> lock(blockMutex_);
    block_ = nullptr;
  }

  const TypeEncoding* Encodings() { return this->typeEncoding_; }

  bool OwnsBlock() { return this->ownsBlock_; }

  // See ObjCDataWrapper::BornOnRuntimeThread.
  bool BornOnRuntimeThread() { return this->bornOnRuntimeThread_; }

 private:
  void* block_;
  const TypeEncoding* typeEncoding_;
  UnfairMutex blockMutex_;
  bool ownsBlock_;
  bool bornOnRuntimeThread_;
};

class FunctionReferenceTypeWrapper : public BaseDataWrapper {
 public:
  const WrapperType Type() { return WrapperType::FunctionReferenceType; }
};

class FunctionReferenceWrapper : public BaseDataWrapper {
 public:
  FunctionReferenceWrapper(std::shared_ptr<v8::Persistent<v8::Value>> function)
      : function_(function), data_(nullptr), encoding_(nullptr) {}

  const WrapperType Type() { return WrapperType::FunctionReference; }

  std::shared_ptr<v8::Persistent<v8::Value>> Function() {
    return this->function_;
  }

  void* Data() const { return this->data_; }

  const TypeEncoding* Encoding() const { return this->encoding_; }

  void SetData(void* data, const TypeEncoding* encoding = nullptr) {
    this->data_ = data;
    this->encoding_ = encoding;
  }

 private:
  std::shared_ptr<v8::Persistent<v8::Value>> function_;
  void* data_;
  const TypeEncoding* encoding_;
};

class ExtVectorWrapper : public BaseDataWrapper {
 public:
  ExtVectorWrapper(void* data, ffi_type* ffiType,
                   const TypeEncoding* innerTypeEncoding,
                   const TypeEncoding* typeEncoding)
      : data_(data),
        ffiType_(ffiType),
        innerTypeEncoding_(innerTypeEncoding),
        typeEncoding_(typeEncoding) {}

  const WrapperType Type() { return WrapperType::ExtVector; }

  void* Data() { return this->data_; }

  ffi_type* FFIType() { return this->ffiType_; }

  const TypeEncoding* InnerTypeEncoding() { return this->innerTypeEncoding_; }
  const TypeEncoding* TypeEncoding() { return this->typeEncoding_; }

 private:
  void* data_;
  ffi_type* ffiType_;
  const struct TypeEncoding* innerTypeEncoding_;
  const struct TypeEncoding* typeEncoding_;
};

class WorkerWrapper : public BaseDataWrapper {
 public:
  WorkerWrapper(v8::Isolate* mainIsolate,
                std::function<void(v8::Isolate*, v8::Local<v8::Object> thiz,
                                   std::shared_ptr<worker::Message>)>
                    onMessage);

  // Debugger support (no-ops in release builds). CreateInspector runs on the
  // worker thread after the worker Runtime is initialized; DestroyInspector
  // runs on the worker thread during teardown, before the Runtime is deleted.
  void CreateInspector(v8::Isolate* isolate, const std::string& scriptPath);
  void DestroyInspector();

  // `func` runs on the worker thread: it creates the worker's runtime, hands
  // the isolate to PublishIsolate once the runtime is initialized, and runs
  // the entry script.
  void Start(std::shared_ptr<v8::Persistent<v8::Value>> poWorker,
             std::function<void()> func,
             std::optional<int> qualityOfService = std::nullopt);
  // Worker thread, once the runtime is initialized and before the entry script
  // runs. From here Terminate() reaches V8: it interrupts whatever JS the
  // worker runs, the entry script included, and flags the module pumps so a
  // parked graph stops waiting. A terminate() that landed earlier is honored by
  // the caller checking IsTerminating() right after this, before any app code.
  void PublishIsolate(v8::Isolate* isolate);
  // Both reporters take the isolate from their caller, which is running on
  // it: they are reachable while the entry script is still evaluating.
  void CallOnErrorHandlers(v8::Isolate* isolate, v8::TryCatch& tc);
  // Reports a rejected entry-evaluation promise. A rejection carries a reason
  // rather than a TryCatch, so it cannot go through CallOnErrorHandlers, but it
  // follows the same web order: the worker scope's `onerror` first, then — only
  // if that did not handle it — the parent's Worker error event.
  void ReportEntryEvaluationRejection(v8::Isolate* isolate,
                                      v8::Local<v8::Context> context,
                                      v8::Local<v8::Value> reason);
  void PassUncaughtExceptionFromWorkerToMain(v8::Local<v8::Context> context,
                                             v8::TryCatch& tc,
                                             bool async = true);
  // Overload to pass a pre-built error payload when a TryCatch isn't available.
  // `thrown` is the value the worker threw, when there is one: its name and
  // message are read here, on the worker's isolate, for the parent to rebuild
  // the error from. Without it the parent's error is an Error carrying
  // `message`. Only strings cross to the parent's isolate.
  void PassUncaughtExceptionFromWorkerToMain(
      const std::string& message, const std::string& source,
      const std::string& stackTrace, int lineNumber, bool async = true,
      v8::Local<v8::Value> thrown = v8::Local<v8::Value>());
  // Forwards a drained unhandled promise rejection to the main isolate's
  // worker.onerror, guarded against teardown. Shares marshaling with the
  // exception overload above.
  void PassUncaughtRejectionToMain(
      const std::string& message, const std::string& source,
      const std::string& stackTrace, int lineNumber, bool async = true,
      v8::Local<v8::Value> thrown = v8::Local<v8::Value>());
  void PostMessage(std::shared_ptr<worker::Message> message);
  // WHATWG parity: the worker's implicit port message queue starts disabled;
  // Worker.mm calls this once the entry script has finished evaluating
  // (including after a pending top-level await settles). From then on every
  // buffered and future message dispatches whether or not a handler exists —
  // a handler installed later (e.g. from a timer) misses earlier messages,
  // exactly as on the web.
  void EnableMessageQueue();
  void Close();
  void Terminate();

  // Arms the near-heap-limit callback on the worker's own isolate. Runs on the
  // worker thread right after the isolate exists; without it an isolate that
  // reaches its heap cap aborts the whole process instead of surfacing as an
  // error on the parent's Worker object. `maxOldGenerationSizeBytes` is only
  // used to name the cap in the message forwarded to the parent.
  void WatchHeapLimit(v8::Isolate* isolate, const std::string& scriptPath,
                      std::optional<size_t> maxOldGenerationSizeBytes);
  // The JS Worker object is a GC root from a successful start until the worker
  // ends, so a running worker is reachable the way a browser's is rather than
  // depending on its finalizer to keep it. Both of these run on the main
  // isolate's thread only -- they re-arm that isolate's global handle -- and
  // the unroot is idempotent, so an end reached by more than one path re-arms
  // the finalizer once.
  void RootWorkerObject();
  void UnrootWorkerObject();
  // Dispatches the end-of-worker event and unroots. Main isolate's thread,
  // with the isolate entered and locked by the caller.
  void EndWrapperLifetime();

  ~WorkerWrapper();

  const WrapperType Type();
  const int Id();
  const bool IsRunning();
  const bool IsClosing();
  // Set by Terminate() from any thread, by the near-heap-limit callback, and by
  // the worker thread itself once a close() takes effect. One-way.
  const bool IsTerminating();
  const int WorkerId();
  const inline v8::Isolate* GetMainIsolate() { return mainIsolate_; }
  // The only route from the worker thread to the parent: see mainLoop_.
  std::weak_ptr<EventLoop> MainLoop() const { return mainLoop_; }

  // Deletion is decided by who still holds the wrapper. The parent's Worker
  // object holds it from construction; Start() adds the worker thread. Each
  // side lets go exactly once, with a compare-and-swap out of Holders::Both,
  // so exactly one of them finds itself the last holder and deletes.
  //
  // Parent's thread, during the final disposal of the parent isolate. Returns
  // true when the worker thread is already done with the wrapper (or never
  // had it), which leaves the delete to the caller; false when the worker
  // thread still uses it and deletes it when it ends.
  bool ReleaseFromParent();
  // Parent's thread, from the Worker object's finalizer. True when the worker
  // thread is done with the wrapper (or never had it), so the caller may
  // delete; nothing changes when false.
  bool HeldByParentOnly() const;
  // Worker thread, as its last touch of the wrapper and after it removed the
  // wrapper's Caches::Workers entry. Deletes the wrapper when the parent has
  // already let go; otherwise the parent may delete it from here on.
  void ReleaseFromWorkerThread();

 private:
  enum class Holders : uint8_t { Parent, Both, WorkerThread };

  v8::Isolate* mainIsolate_;
  // Written by the worker thread only: published by PublishIsolate once the
  // worker's runtime is initialized and before its entry script runs,
  // withdrawn before the runtime is deleted. Any other thread reads and uses
  // it under workerIsolateMutex_. Null while the runtime is being set up, so a
  // Terminate() in that window cannot interrupt the builtins Runtime::Init
  // evaluates; the startup function checks the terminating flag right after
  // publishing instead.
  v8::Isolate* workerIsolate_;
  std::mutex workerIsolateMutex_;
  std::atomic<bool> isRunning_;
  std::atomic<bool> isClosing_;
  std::atomic<bool> isTerminating_;
  // The worker thread has started tearing down. Worker thread only; who
  // deletes the wrapper is holders_, not this.
  std::atomic<bool> isDisposed_;
  std::atomic<Holders> holders_;
  // False until the entry script has finished evaluating (EnableMessageQueue);
  // DrainPendingTasks leaves the queue untouched while disabled.
  std::atomic<bool> messagesEnabled_;
  std::function<void(v8::Isolate*, v8::Local<v8::Object> thiz,
                     std::shared_ptr<worker::Message>)>
      onMessage_;
  std::shared_ptr<v8::Persistent<v8::Value>> poWorker_;
  // The parent's event loop, taken on the parent's thread at construction.
  // Every worker-thread post to the parent goes through it and never through
  // the parent isolate: the parent runtime may be mid-teardown or its isolate
  // already disposed when the post runs, whereas a loop that has shut down
  // drops the post, and an expired pointer means the parent is gone entirely.
  std::weak_ptr<EventLoop> mainLoop_;
  ConcurrentQueue queue_;
  static std::atomic<int> nextId_;
  int workerId_;
  // Owned by the worker thread; inspectorMutex_ makes Terminate() (main
  // thread) and DestroyInspector() (worker thread) agree on liveness.
  v8_inspector::WorkerInspectorClient* inspector_ = nullptr;
  std::mutex inspectorMutex_;
  // The isolate the near-heap-limit callback is armed on. Worker thread only.
  // Kept apart from workerIsolate_ because the callback is armed before the
  // isolate is published and can fire during Runtime::Init, and because
  // removing a callback V8 never had registered is fatal: non-null here means
  // exactly "armed, remove at teardown".
  v8::Isolate* heapLimitIsolate_ = nullptr;
  std::string heapLimitMessage_;
  std::string heapLimitSource_;
  std::atomic<bool> heapLimitExceeded_{false};

  // Runs on the worker thread from inside a GC, where no JS may run and no
  // handle may be created.
  static size_t OnNearHeapLimit(void* data, size_t current_heap_limit,
                                size_t initial_heap_limit);
  // Parked while the Worker object is rooted, so the unroot can re-arm the very
  // finalizer ObjectManager::Register installed. Main isolate's thread only.
  ObjectWeakCallbackState* weakCallbackState_ = nullptr;
  bool workerObjectRooted_ = false;
  // Cleared by the destructor, so a task posted from the worker thread can tell
  // whether this wrapper still exists once it reaches the main isolate. The
  // parent deletes the wrapper with that isolate locked, which is what the task
  // takes before reading this. The worker thread only deletes it after the
  // parent's final disposal, which follows the shutdown of the loop such a
  // task would run on.
  std::shared_ptr<std::atomic<WorkerWrapper*>> selfRef_;

  void BackgroundLooper(std::function<void()> func);
  void DrainPendingTasks();
  void ForwardErrorPayloadToMain(const std::string& message,
                                 const std::string& source,
                                 const std::string& stackTrace, int lineNumber,
                                 bool async, v8::Local<v8::Value> thrown);
};

}  // namespace tns

#endif /* DataWrapper_h */
