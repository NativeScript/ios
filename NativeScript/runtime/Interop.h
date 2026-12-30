#ifndef Interop_h
#define Interop_h

#include <CoreFoundation/CFBase.h>
#include <objc/message.h>

#include "Common.h"
#include "DataWrapper.h"
#include "FFICall.h"
#include "Metadata.h"
#include "libffi.h"

namespace tns {

typedef void (*FFIMethodCallback)(ffi_cif* cif, void* retValue,
                                  void** argValues, void* userData);

// The receiver of a call that returns an object, as far as releasing an owned
// result that already has a wrapper is concerned.
enum class OwnedReturnReceiver : uint8_t {
  // A class method or a C function.
  None,
  // An instance method that leaves its receiver to the caller.
  Kept,
  // An initializer or NS_REPLACES_RECEIVER method sent to a receiver that
  // existed before the call.
  Consumed,
  // An initializer or NS_REPLACES_RECEIVER method sent to a receiver the
  // runtime allocated for this call.
  AllocatedForCall,
};

struct MethodCall {
  MethodCall(v8::Local<v8::Context> context, bool isPrimitiveFunction,
             void* functionPointer, const TypeEncoding* typeEncoding,
             V8Args& args, id target, Class clazz, SEL selector, bool callSuper,
             MetaType metaType, bool provideErrorOutParameter,
             bool ownsReturnedObject, bool returnsUnmanaged, bool isInitializer)
      : context_(context),
        isPrimitiveFunction_(isPrimitiveFunction),
        functionPointer_(functionPointer),
        typeEncoding_(typeEncoding),
        args_(args),
        target_(target),
        clazz_(clazz),
        selector_(selector),
        callSuper_(callSuper),
        metaType_(metaType),
        provideErrorOutParameter_(provideErrorOutParameter),
        ownsReturnedObject_(ownsReturnedObject),
        returnsUnmanaged_(returnsUnmanaged),
        isInitializer_(isInitializer) {}

  v8::Local<v8::Context> context_;
  bool isPrimitiveFunction_;
  void* functionPointer_;
  const TypeEncoding* typeEncoding_;
  V8Args& args_;
  id target_;
  Class clazz_;
  SEL selector_;
  bool callSuper_;
  MetaType metaType_;
  bool provideErrorOutParameter_;
  bool ownsReturnedObject_;
  bool returnsUnmanaged_;
  bool isInitializer_;
  // The receiver was allocated for this call (`X.alloc().init…()`), so the +1
  // an initializer returns is new rather than the receiver's own passing
  // through.
  bool receiverAllocatedForCall_ = false;
};

struct CMethodCall : MethodCall {
  CMethodCall(v8::Local<v8::Context> context, void* functionPointer,
              const TypeEncoding* typeEncoding, V8Args& args,
              bool ownsReturnedObject, bool returnsUnmanaged)
      : MethodCall(context, true, functionPointer, typeEncoding, args, nil, nil,
                   nil, false, MetaType::Undefined, false, ownsReturnedObject,
                   returnsUnmanaged, false) {}
};

struct ObjCMethodCall : public MethodCall {
  ObjCMethodCall(v8::Local<v8::Context> context, const MethodMeta* meta,
                 id target, Class clazz, V8Args& args, bool callSuper,
                 bool receiverAllocatedForCall = false)
      : MethodCall(context, false,
                   callSuper ? (void*)objc_msgSendSuper : (void*)objc_msgSend,
                   meta->encodings().first(), args, target, clazz,
                   meta->selector(), callSuper, meta->type(),
                   meta->hasErrorOutParameter() &&
                       args.Length() < meta->encodings().count - 1,
                   meta->ownsReturnedCocoaObject(), false,
                   meta->isInitializer()) {
    receiverAllocatedForCall_ = receiverAllocatedForCall;
  }
};

class Interop {
 public:
  // The natives behind ns:interop and ns:interop/ios (runtime/js/ns-interop.js,
  // ns-interop-ios.js), built when the module is first resolved.
  static v8::MaybeLocal<v8::Object> NsInteropBinding(
      v8::Local<v8::Context> context);
  static v8::MaybeLocal<v8::Object> NsInteropIosBinding(
      v8::Local<v8::Context> context);
  // ns:runtime members; `target` is that module's binding.
  static void RegisterExternalSizeFunctions(v8::Local<v8::Context> context,
                                            v8::Local<v8::Object> target);
  static void RegisterEscapeExceptionFunction(v8::Local<v8::Context> context,
                                              v8::Local<v8::Object> target);
  static IMP CreateMethod(const uint8_t initialParamIndex,
                          const uint8_t argsCount,
                          const TypeEncoding* typeEncoding,
                          FFIMethodCallback callback, void* userData);
  // Throws the NSException `exception` as a NativeScriptException carrying a JS
  // Error with its name, reason and the wrapped exception as `nativeException`.
  [[noreturn]] static void ThrowAsJSError(id exception);
  // With superclass, the initializer is sent to target as a super send to
  // that class instead of through objc_msgSend, and target stays the caller's
  // to release when the arguments cannot be converted; otherwise it is
  // released then, as the initializer would have consumed it. `errorOut`, an
  // NSError**, replaces the trailing argument of an error-out initializer.
  static id CallInitializer(v8::Local<v8::Context> context,
                            const MethodMeta* methodMeta, id target,
                            Class clazz, V8Args& args, Class superclass = nil,
                            void* errorOut = nullptr);
  static v8::Local<v8::Value> CallFunction(ObjCMethodCall& methodCall);
  static v8::Local<v8::Value> CallFunction(CMethodCall& methodCall);
  // Whether a method answers in place of its receiver, consuming the caller's
  // reference to it: the init family, and NS_REPLACES_RECEIVER methods, which
  // the metadata does not record.
  static bool ConsumesReceiver(SEL selector, bool isInitializer);
  // Whether a method takes over the caller's reference to its argument at
  // `index`, counted from the first after the selector: NS_RELEASES_ARGUMENT
  // parameters, which the metadata does not record.
  static bool ConsumesArgument(SEL selector, int index);
  // The index ConsumesArgument names for `selector` when that parameter is an
  // object, else -1. `typeEncoding` is the signature's return type, followed
  // by its `paramsCount` parameter types.
  static int ConsumedObjectArgumentIndex(SEL selector,
                                         const TypeEncoding* typeEncoding,
                                         int paramsCount);
  static bool IsObjectEncoding(const TypeEncoding* typeEncoding);
  // Whether a method outside the copy, mutableCopy and new families answers
  // an object its caller owns (NS_RETURNS_RETAINED), for implementations the
  // metadata does not describe.
  static bool ReturnsRetained(SEL selector);
  // Whether the +1 of an owned object or block result is the caller's to
  // drop once the runtime holds what it keeps: an Instances entry and a
  // native block's wrapper hold references of their own, and a primitive or
  // the JS function a block was made for keeps none.
  static bool ReleasesCachedOwnedReturn(bool ownsReturnedObject,
                                        OwnedReturnReceiver receiver);
  static v8::Local<v8::Value> GetResultByType(
      v8::Local<v8::Context> context, BaseDataWrapper* typeWrapper,
      BaseCall* call,
      v8::Local<v8::Object> parentStruct = v8::Local<v8::Object>());
  // A non-empty `parentStruct` makes a struct-typed result a view into the
  // parent's buffer (`call` points at the field) instead of a copy. The
  // default `ownedReturnReceiver` never releases an owned result found already
  // wrapped.
  static v8::Local<v8::Value> GetResult(
      v8::Local<v8::Context> context, const TypeEncoding* typeEncoding,
      BaseCall* call, bool marshalToPrimitive,
      v8::Local<v8::Object> parentStruct = v8::Local<v8::Object>(),
      bool isStructMember = false, bool ownsReturnedObject = false,
      bool returnsUnmanaged = false, bool isInitializer = false,
      OwnedReturnReceiver ownedReturnReceiver = OwnedReturnReceiver::Consumed);
  static void SetStructPropertyValue(v8::Local<v8::Context> context,
                                     StructWrapper* wrapper,
                                     const StructField& field,
                                     v8::Local<v8::Value> value);
  // Sign-extended for a signed type, so that its first bytes are the value as a
  // field of the declared type.
  static uint64_t ReadBitfield(const void* structData,
                               const StructField& field);
  static void WriteBitfield(void* structData, const StructField& field,
                            uint64_t value);
  static void InitializeStruct(v8::Local<v8::Context> context, void* destBuffer,
                               const std::vector<StructField>& fields,
                               v8::Local<v8::Value> inititalizer);
  static void WriteTypeValue(v8::Local<v8::Context> context,
                             BaseDataWrapper* typeWrapper, void* dest,
                             v8::Local<v8::Value> arg);
  static void WriteValue(v8::Local<v8::Context> context,
                         const TypeEncoding* typeEncoding, void* dest,
                         v8::Local<v8::Value> arg,
                         FFICall* callOwner = nullptr);
  static id ToObject(v8::Local<v8::Context> context, v8::Local<v8::Value> arg);
  // Visits every block made for this isolate's JS functions whose disposal has
  // not started, with the function it calls and holds strongly. The caller
  // holds the isolate's Locker.
  static void ForEachJSBlock(v8::Isolate* isolate, void* context,
                             void (*visit)(void* context, const void* block,
                                           v8::Local<v8::Value> callback));
  // Empties the list ForEachJSBlock walks. Under the Locker, when no JS runs
  // in the isolate any more and before its Caches goes away.
  static void ForgetJSBlocks(v8::Isolate* isolate);
  // What the `descriptor` field of every JS block, of any isolate, points to.
  static const void* JSBlockDescriptorAddress();
  static v8::Local<v8::Value> GetPrimitiveReturnType(
      v8::Local<v8::Context> context, BinaryTypeEncodingType type,
      BaseCall* call);
  // Must run before the class_replaceMethod that swizzles `selector`; returns
  // the selector the original implementation is re-added under.
  static SEL RegisterSwizzledSelector(SEL selector);

 private:
  static std::pair<IMP, ffi_closure*> CreateMethodInternal(
      const uint8_t initialParamIndex, const uint8_t argsCount,
      const TypeEncoding* typeEncoding, FFIMethodCallback callback,
      void* userData);
  static CFTypeRef CreateBlock(const uint8_t initialParamIndex,
                               const uint8_t argsCount,
                               const TypeEncoding* typeEncoding,
                               FFIMethodCallback callback, void* userData);
  template <typename T>
  static void SetStructValue(v8::Local<v8::Value> value, void* dest);
  static void InitializeStructField(v8::Local<v8::Context> context, void* dest,
                                    const TypeEncoding* encoding,
                                    v8::Local<v8::Value> value);
  static constexpr const char* kPointerFieldTypeError =
      "A pointer field accepts a Pointer, a Reference, a struct, an "
      "ArrayBuffer or null";
  // False for a value a pointer field cannot hold.
  static bool WritePointerField(v8::Local<v8::Context> context,
                                const TypeEncoding* encoding, void* dest,
                                v8::Local<v8::Value> value);
  static bool GetPrimitiveTypes(v8::Local<v8::Context> context,
                                v8::Local<v8::Object>* cTypes,
                                v8::Local<v8::Object>* appleTypes);
  static v8::Local<v8::Object> CreateInteropType(v8::Local<v8::Context> context,
                                                 const std::string& name,
                                                 PrimitiveDataWrapper* wrapper,
                                                 bool autoDelete = true);
  static void RegisterBufferFromDataFunction(v8::Local<v8::Context> context,
                                             v8::Local<v8::Object> interop);
  static void RegisterStringFromCString(v8::Local<v8::Context> context,
                                        v8::Local<v8::Object> interop);
  static void RegisterHandleOfFunction(v8::Local<v8::Context> context,
                                       v8::Local<v8::Object> interop);
  static void RegisterAllocFunction(v8::Local<v8::Context> context,
                                    v8::Local<v8::Object> interop);
  static void RegisterFreeFunction(v8::Local<v8::Context> context,
                                   v8::Local<v8::Object> interop);
  static void RegisterAdoptFunction(v8::Local<v8::Context> context,
                                    v8::Local<v8::Object> interop);
  static void RegisterSizeOfFunction(v8::Local<v8::Context> context,
                                     v8::Local<v8::Object> interop);
  static void SetFFIParams(v8::Local<v8::Context> context,
                           const TypeEncoding* typeEncoding, FFICall* call,
                           const int argsCount, const int initialParameterIndex,
                           V8Args& args);
  static bool isRefTypeEqual(const TypeEncoding* typeEncoding,
                             const char* clazz);
  static v8::Local<v8::Array> ToArray(v8::Local<v8::Object> object);
  static v8::Local<v8::Value> StructToValue(v8::Local<v8::Context> context,
                                            void* result,
                                            const StructInfo& structInfo,
                                            v8::Local<v8::Object> parentStruct);
  static const TypeEncoding* CreateEncoding(BinaryTypeEncodingType type);
  static v8::Local<v8::Value> HandleOf(v8::Local<v8::Context> context,
                                       v8::Local<v8::Value> value);
  static v8::Local<v8::Value> CallFunctionInternal(MethodCall& methodCall);
  static bool IsNumbericType(BinaryTypeEncodingType type);
  static v8::Local<v8::Object> GetInteropType(v8::Local<v8::Context> context,
                                              BinaryTypeEncodingType type);
  static std::vector<std::string> GetAdditionalProtocols(
      const TypeEncoding* typeEncoding);
  // The `__NativeScript__`-prefixed twin of `selector`, or nullptr when no
  // class has had `selector` swizzled.
  static SEL GetSwizzledMethodSelector(SEL selector);

  template <typename T>
  static inline void SetValue(void* dest, T value) {
    if (std::is_same<T, SEL>::value) {
      memcpy(dest, &value, sizeof(SEL*));
    } else {
      *static_cast<T*>(dest) = value;
    }
  }

  template <typename T>
  static void SetNumericValue(void* dest, double value) {
    if (value < std::numeric_limits<T>::lowest()) {
      Interop::SetValue(dest, std::numeric_limits<T>::lowest());
    } else if (value > std::numeric_limits<T>::max()) {
      Interop::SetValue(dest, std::numeric_limits<T>::max());
    } else {
      Interop::SetValue(dest, (T)value);
    }
  }

  typedef struct JSBlock {
    typedef struct {
      uintptr_t reserved;
      uintptr_t size;
      void (*copy)(struct JSBlock*, const struct JSBlock*);
      void (*dispose)(struct JSBlock*);
    } JSBlockDescriptor;

    enum {
      BLOCK_NEEDS_FREE = (1 << 24),        // runtime
      BLOCK_HAS_COPY_DISPOSE = (1 << 25),  // compiler
    };

    void* isa;
    volatile int32_t flags;  // contains ref count
    int32_t reserved;
    const void* invoke;
    JSBlockDescriptor* descriptor;
    void* userData;
    ffi_closure* ffiClosure;
    // The wrapper caching this block on the JS function it was built from. It
    // is owned here rather than through that function: the cache slot lives in
    // a V8 heap that can be torn down (a worker isolate) while the block is
    // still referenced by native code.
    BlockWrapper* blockWrapper;

    static JSBlockDescriptor kJSBlockDescriptor;
  } JSBlock;

  friend class BlockWrapper;
  // Called with the wrapper's mutex held, before its dispose can clear and
  // free the cached block. Block_copy cannot reject a deallocating block.
  static bool TryRetainJSBlock(JSBlock* block);
  static bool IsLiveJSBlock(const JSBlock* block);
};

}  // namespace tns

#endif /* Interop_h */
