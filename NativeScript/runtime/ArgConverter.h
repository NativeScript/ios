#ifndef ArgConverter_h
#define ArgConverter_h

#include <vector>

#include "Caches.h"
#include "Common.h"
#include "DataWrapper.h"
#include "IsolateWrapper.h"
#include "WrapperLifetimeCanary.h"
#include "libffi.h"

namespace tns {

class ArgConverter;

// What native callers of a JS-implemented method own of the object it answers.
enum class NativeReturnOwnership : uint8_t {
  Unowned,
  // A +1; the receiver stays the caller's.
  Owned,
  // A +1 in place of the receiver, whose reference the caller passed in.
  ReplacesReceiver,
};

struct MethodCallbackWrapper {
 public:
  MethodCallbackWrapper(
      v8::Isolate* isolate, std::shared_ptr<v8::Persistent<v8::Value>> callback,
      const uint8_t initialParamIndex, const uint8_t paramsCount,
      const TypeEncoding* typeEncoding,
      NativeReturnOwnership returnOwnership = NativeReturnOwnership::Unowned,
      int8_t consumedArgumentIndex = -1)
      : isolateWrapper_(isolate),
        callback_(callback),
        initialParamIndex_(initialParamIndex),
        paramsCount_(paramsCount),
        typeEncoding_(typeEncoding),
        returnOwnership_(returnOwnership),
        consumedArgumentIndex_(consumedArgumentIndex) {}
  IsolateWrapper isolateWrapper_;
  std::shared_ptr<v8::Persistent<v8::Value>> callback_;
  const uint8_t initialParamIndex_;
  const uint8_t paramsCount_;
  const TypeEncoding* typeEncoding_;
  const NativeReturnOwnership returnOwnership_;
  // Interop::ConsumedObjectArgumentIndex of the implemented method.
  const int8_t consumedArgumentIndex_;
};

class ArgConverter {
 public:
  static void Init(v8::Local<v8::Context> context);
  static v8::Local<v8::Value> Invoke(v8::Local<v8::Context> context,
                                     Class klass,
                                     v8::Local<v8::Object> receiver,
                                     V8Args& args, const MethodMeta* meta,
                                     bool isMethodCallback);
  static v8::Local<v8::Value> ConvertArgument(
      v8::Local<v8::Context> context, BaseDataWrapper* wrapper,
      const std::vector<std::string>& additionalProtocols =
          std::vector<std::string>());
  static v8::Local<v8::Value> CreateJsWrapper(
      v8::Local<v8::Context> context, BaseDataWrapper* wrapper,
      v8::Local<v8::Object> receiver,
      const std::vector<std::string>& additionalProtocols =
          std::vector<std::string>());
  // `kind`: the canary handlers the object carries
  // (WrapperLifetimeCanary::KindOf).
  static std::shared_ptr<v8::Persistent<v8::Value>> CreateEmptyObject(
      v8::Local<v8::Context> context, CanaryKind kind);
  // The constructor NewEmptyInstance takes: EmptyObjCtorFunc for kNone, or its
  // counterpart carrying `kind`'s canary handlers.
  static v8::Persistent<v8::Function>* EmptyInstanceFunction(
      v8::Isolate* isolate, CanaryKind kind);
  // CreateEmptyObject's object without the ObjectManager registration, for an
  // object whose collection has nothing to dispose.
  static v8::Local<v8::Object> NewEmptyInstance(
      v8::Local<v8::Context> context, v8::Persistent<v8::Function>* ctorFunc);
  // The JS `this` for native code calling a JS-implemented method on an
  // object JS has no wrapper for yet. For an object already deallocating it
  // is a borrowed wrapper, stored in `borrowed`, that the caller must detach
  // and delete once the call returns.
  static v8::Local<v8::Object> WrapNativeCallbackSelf(
      v8::Local<v8::Context> context, id self, ObjCDataWrapper** borrowed);
  static const Meta* FindMeta(Class klass,
                              const TypeEncoding* typeEncoding = nullptr);
  // Looks up the JS wrapper cached for `target` in Caches::Instances, dropping
  // the entry and reporting a miss when it no longer describes the object at
  // that address. Every read of Instances that hands the wrapper straight back
  // to JS must go through here: entries are keyed on the raw pointer, so an
  // entry that outlived its object would otherwise alias whatever allocation
  // recycled the address and give it a foreign prototype.
  static std::shared_ptr<v8::Persistent<v8::Value>> FindCachedInstance(
      v8::Isolate* isolate, const std::shared_ptr<Caches>& cache, id target);
  // The JS `this` for a native call into a JS-implemented member: the object's
  // wrapper, built when it has none.
  static v8::Local<v8::Object> WrapCallbackSelf(v8::Local<v8::Context> context,
                                                id self);
  static const Meta* GetMeta(const std::string& name);
  static const ProtocolMeta* FindProtocolMeta(Protocol* protocol);
  static void MethodCallback(ffi_cif* cif, void* retValue, void** argValues,
                             void* userData);
  // For a JS implementation of the instance method `selector`; `meta` is null
  // for methods the metadata does not describe, which are classified by
  // their selector's method family.
  static NativeReturnOwnership ReturnOwnership(SEL selector,
                                               const MethodMeta* meta);
  // Gives the native caller of a JS implementation the reference it owns of
  // the object SetValue wrote into retValue; `writtenUnowned` is what
  // SetValue answered. `consumedArgument`, an argument the method took over,
  // already carries that reference when it is the result.
  static void RetainOwnedResult(NativeReturnOwnership ownership,
                                void** argValues, void* retValue,
                                bool writtenUnowned, id consumedArgument = nil);
  // returnSize is the ABI size of the return slot (cif->rtype->size); an
  // empty, null or undefined value zeroes all of it. Answers whether it wrote
  // an object the caller does not own: a wrapped object, or a string made
  // for an id or interface slot. A plain JS object is written as a new
  // DictionaryAdapter the caller owns.
  static bool SetValue(v8::Local<v8::Context> context, void* retValue,
                       size_t returnSize, v8::Local<v8::Value> value,
                       const TypeEncoding* typeEncoding);
  // Returns (lazily creating) the per-isolate interop.escapeException brand
  // private stored in Caches. Empty handle if the isolate cache is invalid.
  static v8::Local<v8::Private> GetEscapeExceptionBrand(v8::Isolate* isolate);
  // If `value` carries the escapeException brand, returns the NSException to
  // throw (typed `id` so this header is usable from the pure-C++ TUs that
  // include it) — the original wrapped NSException when present, otherwise one
  // synthesized from the branded name/message/stack payload. Returns nil when
  // `value` is not branded. Never reports; the caller decides what to do.
  static id ExtractEscapedException(v8::Local<v8::Context> context,
                                    v8::Local<v8::Value> value);
  // Shared JS<->native boundary helper. Reads tc.Exception(): if it carries
  // the escapeException brand, returns the NSException (as `id`) the caller
  // must @throw AFTER closing every live V8 scope (Locker/HandleScope/
  // Context::Scope). Otherwise reports the exception exactly once through the
  // uncaught path (error-event dispatch + shims + log) and returns nil, so the
  // caller returns its defined default. Resets `tc` in both cases.
  static id HandleBoundaryException(v8::Local<v8::Context> context,
                                    v8::TryCatch& tc);
  // `thisKind`: the canary handlers the constructor's instance template
  // carries (WrapperLifetimeCanary::ConfigureInstanceTemplate). A canary whose
  // kind differs gets a new object, returned in place of `this`.
  static void ConstructObject(v8::Local<v8::Context> context,
                              const v8::FunctionCallbackInfo<v8::Value>& info,
                              Class klass, const InterfaceMeta* interfaceMeta,
                              CanaryKind thisKind,
                              bool esDerivedNewTarget = false);
  // `thiz`, or, when `object`'s canary kind needs handlers `thiz` was built
  // without (its template's kind is `*kind`), a new object with its prototype
  // that becomes the construct call's result. Updates `*kind` to the result's.
  static v8::Local<v8::Object> ThisForCanaryKind(
      v8::Local<v8::Context> context,
      const v8::FunctionCallbackInfo<v8::Value>& info,
      v8::Local<v8::Object> thiz, id object, CanaryKind* kind);
  static std::vector<const MethodMeta*> GetInitializers(
      Caches* cache, Class klass, const InterfaceMeta* interfaceMeta);
  // An initializer's constructor tokens in selector order, e.g. { "int",
  // "andInt" } for initWithInt:andInt:, empty for init.
  static std::vector<std::string> ConstructorTokens(const MethodMeta* meta);
  // The initializer klass implements whose constructor tokens are exactly the
  // own keys of `tokens`, in any order; key order only breaks a tie between
  // initializers taking the same set. Fills args in selector order. Returns
  // nullptr when none matches, or throws listing the available token sets when
  // throwIfMissing.
  static const MethodMeta* FindInitializerByTokens(
      v8::Local<v8::Context> context, Class klass, v8::Local<v8::Object> tokens,
      std::vector<v8::Local<v8::Value>>& args, bool throwIfMissing);

 private:
  static v8::Local<v8::Function> CreateEmptyInstanceFunction(
      v8::Local<v8::Context> context, CanaryKind kind);
  static std::shared_ptr<v8::Persistent<v8::Value>> CreateEmptyInstance(
      v8::Local<v8::Context> context, v8::Persistent<v8::Function>* ctorFunc);
  static void FindMethodOverloads(Class klass, std::string methodName,
                                  MemberType type,
                                  std::vector<const MethodMeta*>& overloads);
  static const MethodMeta* FindInitializer(
      v8::Local<v8::Context> context, Class klass,
      const InterfaceMeta* interfaceMeta,
      const v8::FunctionCallbackInfo<v8::Value>& info,
      std::vector<v8::Local<v8::Value>>& args);
  static bool CanInvoke(v8::Local<v8::Context> context,
                        const TypeEncoding* typeEncoding,
                        v8::Local<v8::Value> arg);
  static bool CanInvoke(v8::Local<v8::Context> context,
                        const MethodMeta* candidate,
                        const v8::FunctionCallbackInfo<v8::Value>& info);
  static std::vector<v8::Local<v8::Value>> GetInitializerArgs(
      v8::Local<v8::Object> obj, std::string& constructorTokens);
  static v8::Intercepted IndexedPropertyGetterCallback(
      uint32_t index, const v8::PropertyCallbackInfo<v8::Value>& args);
  static v8::Intercepted IndexedPropertySetterCallback(
      uint32_t index, v8::Local<v8::Value> value,
      const v8::PropertyCallbackInfo<v8::Boolean>& args);
  static bool IsErrorOutParameter(const TypeEncoding* typeEncoding);
  static void MethodCallbackInternal(ffi_cif* cif, void* retValue,
                                     void** argValues, void* userData);
};

// The JS receiver for a native-to-JS callback on `self`: the cached wrapper,
// or a new one (borrowed and detached on scope exit when `self` is in
// -dealloc). Live only inside the callback's V8 scopes, and destroyed before
// anything is @thrown out of the callback.
class NativeCallbackSelf {
 public:
  NativeCallbackSelf(v8::Local<v8::Context> context, id self);
  ~NativeCallbackSelf();
  NativeCallbackSelf(const NativeCallbackSelf&) = delete;
  NativeCallbackSelf& operator=(const NativeCallbackSelf&) = delete;
  v8::Local<v8::Object> Get() const { return receiver_; }

 private:
  v8::Isolate* isolate_;
  v8::Local<v8::Object> receiver_;
  ObjCDataWrapper* borrowed_ = nullptr;
};

}  // namespace tns

#endif /* ArgConverter_h */
