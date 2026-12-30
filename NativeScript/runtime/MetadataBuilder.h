#ifndef MetadataBuilder_h
#define MetadataBuilder_h

#include <objc/runtime.h>

#include "ClassBuilder.h"
#include "Common.h"
#include "DataWrapper.h"
#include "Metadata.h"
#include "libffi.h"
#include "robin_hood.h"

namespace tns {

struct NativeSetter;
struct NativeSetters;

class MetadataBuilder {
 public:
  static void RegisterConstantsOnGlobalObject(
      v8::Isolate* isolate, v8::Local<v8::ObjectTemplate> globalTemplate,
      bool isWorkerThread);
  static v8::Local<v8::FunctionTemplate> GetOrCreateConstructorFunctionTemplate(
      v8::Local<v8::Context> context, const BaseClassMeta* meta,
      KnownUnknownClassPair pair,
      const std::vector<std::string>& additionalProtocols =
          std::vector<std::string>());
  static v8::Local<v8::Function> GetOrCreateStructCtorFunction(
      v8::Local<v8::Context> context, const StructInfo& structInfo);
  // See Caches::StructInstanceFactory.
  static v8::Local<v8::Object> NewStructInstance(v8::Local<v8::Context> context,
                                                 const StructInfo& structInfo,
                                                 void* data,
                                                 StructStorage storage,
                                                 v8::Local<v8::Object> parent);
  // Canary mode: the setter of `owner`'s native property `property`, when
  // `owner` is a native class's prototype still holding the accessor pair it
  // was built with for `property`, which has a setter; null otherwise. The
  // caller establishes that `owner` is where a receiver's prototype chain
  // finds `property`. The result stays valid for the isolate's lifetime.
  static NativeSetter* FindNativeSetter(v8::Isolate* isolate,
                                        v8::Local<v8::Context> context,
                                        v8::Local<v8::Object> owner,
                                        v8::Local<v8::Name> property);
  // Runs `setter` on `receiver`, as the property's accessor would, and
  // returns true; false, having run nothing, once JS has assigned or defined
  // the property on its prototype since FindNativeSetter.
  static bool RunNativeSetter(v8::Isolate* isolate, NativeSetter* setter,
                              v8::Local<v8::Object> receiver,
                              v8::Local<v8::Value> value);
  // Where the native member guard is on (GuardsNativeMembers): turns each
  // of `names`, and Symbol.iterator with `iterator`, an own method of
  // `prototype`, a prototype level of a JS-extended class, that native code
  // calls through the function the class captured, into an accessor pair
  // whose getter returns that same function, so reads and `super` loads
  // resolve as before. Assigning the name on a native object throws.
  static void GuardNativeCalledMethods(v8::Local<v8::Context> context,
                                       v8::Local<v8::Object> prototype,
                                       const std::vector<std::string>& names,
                                       bool iterator);
  // The method behind an accessor pair GuardNativeCalledMethods installed,
  // given its getter; empty for any other value.
  static v8::Local<v8::Value> GuardedNativeCalledMethod(
      v8::Local<v8::Context> context, v8::Local<v8::Value> getter);
  // The JS value `meta` stands for: its class or protocol constructor, C
  // function, struct constructor, evaluated JS code or the current value of a
  // native variable. Every binding is cached, so callers get the same object
  // for the same entry whether they reached it through the global object, an
  // ns:native namespace or resolve(); a native variable is read again on every
  // call instead. Empty when a function's or variable's native symbol is
  // missing from the process; `undefined` when no constructor could be made.
  // A class constructor is returned even when the class itself is missing.
  // Callers check `meta->isAvailable()` first.
  static v8::Local<v8::Value> ResolveMetaValue(v8::Local<v8::Context> context,
                                               const Meta* meta);

 private:
  // The binding of an object whose static type adds protocols to `meta`: a
  // template inheriting from the class's own binding with the protocols'
  // extra members, cached per class and protocol set. Never published as the
  // class's constructor.
  static v8::Local<v8::FunctionTemplate> GetOrCreateProtocolBindingTemplate(
      v8::Local<v8::Context> context, const BaseClassMeta* meta,
      KnownUnknownClassPair pair,
      const std::vector<std::string>& additionalProtocols);
  static v8::Local<v8::FunctionTemplate>
  GetOrCreateConstructorFunctionTemplateInternal(
      v8::Local<v8::Context> context, const BaseClassMeta* meta,
      KnownUnknownClassPair pair,
      robin_hood::unordered_map<std::string, uint8_t>& instanceMembers,
      robin_hood::unordered_map<std::string, uint8_t>& staticMembers,
      const std::vector<std::string>& additionalProtocols =
          std::vector<std::string>());
  static v8::Intercepted GlobalPropertyGetter(
      v8::Local<v8::Name> property,
      const v8::PropertyCallbackInfo<v8::Value>& info);
  static void ClassConstructorCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void AllocCallback(const v8::FunctionCallbackInfo<v8::Value>& info);
  static void MethodCallback(const v8::FunctionCallbackInfo<v8::Value>& info);
  static void InstanceMethodCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void CFunctionCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void PropertyGetterCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void PropertySetterCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void PropertyNameGetterCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void PropertyNameSetterCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void StructConstructorCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void StructEqualsCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void StructFieldGetterCallback(
      v8::Local<v8::Name> property,
      const v8::PropertyCallbackInfo<v8::Value>& info);
  static void StructFieldSetterCallback(
      v8::Local<v8::Name> property, v8::Local<v8::Value> value,
      const v8::PropertyCallbackInfo<v8::Boolean>& info);
  static StructWrapper* AttachStructStorage(v8::Isolate* isolate,
                                            v8::Local<v8::Object> instance,
                                            const StructInfo& structInfo,
                                            void* data, StructStorage storage);
  static v8::Local<v8::FunctionTemplate> CreateStructCtorTemplate(
      v8::Isolate* isolate, StructTypeWrapper* typeWrapper);
  static v8::Local<v8::FunctionTemplate> GetOrCreateStructCtorTemplate(
      v8::Local<v8::Context> context, const StructInfo& structInfo);
  static void ToStringFunctionCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static std::pair<ffi_type*, void*> GetStructData(
      v8::Local<v8::Context> context, v8::Local<v8::Object> initializer,
      const StructInfo& structInfo);

  static v8::Local<v8::Value> InvokeMethod(v8::Local<v8::Context> context,
                                           const MethodMeta* meta,
                                           v8::Local<v8::Object> receiver,
                                           V8Args& args, Class klass,
                                           bool isMethodCallback);
  static void RegisterAllocMethod(
      v8::Isolate* isolate, v8::Local<v8::FunctionTemplate> ctorFuncTemplate,
      const InterfaceMeta* interfaceMeta);
  // `guarded`, when given, records the JS name of each method installed.
  static void RegisterInstanceMethods(
      v8::Local<v8::Context> context,
      v8::Local<v8::FunctionTemplate> ctorFuncTemplate,
      const BaseClassMeta* meta, KnownUnknownClassPair pair,
      robin_hood::unordered_map<std::string, uint8_t>& names,
      std::vector<std::string>* guarded = nullptr);
  // `setters`, when given, records each accessor pair installed.
  static void RegisterInstanceProperties(
      v8::Local<v8::Context> context,
      v8::Local<v8::FunctionTemplate> ctorFuncTemplate,
      const BaseClassMeta* meta, std::string className,
      KnownUnknownClassPair pair,
      robin_hood::unordered_map<std::string, uint8_t>& names,
      NativeSetters* setters = nullptr);
  static void RegisterInstanceProtocols(
      v8::Local<v8::Context> context,
      v8::Local<v8::FunctionTemplate> ctorFuncTemplate,
      const BaseClassMeta* meta, std::string className,
      KnownUnknownClassPair pair,
      robin_hood::unordered_map<std::string, uint8_t>& names,
      NativeSetters* setters = nullptr,
      std::vector<std::string>* guarded = nullptr);
  static void RegisterAdditionalProtocols(
      v8::Local<v8::Context> context,
      v8::Local<v8::FunctionTemplate> ctorFuncTemplate,
      KnownUnknownClassPair pair,
      const std::vector<std::string>& additionalProtocols,
      robin_hood::unordered_map<std::string, uint8_t>& names,
      std::vector<std::string>* guarded = nullptr);
  static void RegisterStaticMethods(
      v8::Local<v8::Context> context, v8::Local<v8::Function> ctorFunc,
      const BaseClassMeta* meta, KnownUnknownClassPair pair,
      robin_hood::unordered_map<std::string, uint8_t>& names);
  static void RegisterStaticProperties(
      v8::Local<v8::Context> context, v8::Local<v8::Function> ctorFunc,
      const BaseClassMeta* meta, const std::string className,
      KnownUnknownClassPair pair,
      robin_hood::unordered_map<std::string, uint8_t>& names);
  static void RegisterStaticProtocols(
      v8::Local<v8::Context> context, v8::Local<v8::Function> ctorFunc,
      const BaseClassMeta* meta, const std::string className,
      KnownUnknownClassPair pair,
      robin_hood::unordered_map<std::string, uint8_t>& names);
  static void DefineFunctionLengthProperty(v8::Local<v8::Context> context,
                                           const SignatureEncodings& encodings,
                                           v8::Local<v8::Function> func);

  static v8::Intercepted SwizzledInstanceMethodCallback(
      v8::Local<v8::Name> property, v8::Local<v8::Value> value,
      const v8::PropertyCallbackInfo<v8::Boolean>& info);
  static v8::Intercepted SwizzledPropertyCallback(
      v8::Local<v8::Name> property, const v8::PropertyDescriptor& desc,
      const v8::PropertyCallbackInfo<v8::Boolean>& info);

  struct GlobalHandlerContext {
    GlobalHandlerContext(bool isWorkerThread)
        : isWorkerThread_(isWorkerThread) {}
    bool isWorkerThread_;
    // Name currently being defined as a real own property on the global from
    // inside GlobalPropertyGetter. CreateDataProperty performs a lookup that
    // re-enters the (kNonMasking) interceptor before the property exists, so
    // the getter must decline for this name to avoid infinite recursion.
    std::string definingProperty_;
  };

  template <class T>
  struct CacheItem {
    CacheItem(const T* meta, const std::string className,
              void* userData = nullptr)
        : meta_(meta), className_(className), userData_(userData) {
      static_assert(std::is_base_of<MetaHeader, T>::value,
                    "Derived not derived from MetaHeader");
    }
    const T* meta_;
    const std::string className_;
    void* userData_;
    // Set while the class is only assumed to implement the property's getter.
    bool getterIsAssumed_ = false;

    // Metadata can describe classes that are not loaded yet, so a nil
    // lookup is retried on the next call instead of being cached.
    Class ResolveClass() {
      if (this->klass_ == nil && !this->className_.empty()) {
        this->klass_ = objc_getClass(this->className_.c_str());
      }
      return this->klass_;
    }

   private:
    Class klass_ = nil;
  };

  friend struct NativeSetter;
  friend struct NativeSetters;

  // Whether the receiver implements a getter with getterIsAssumed_ set. An
  // empty receiver is the class side, `klass`.
  static bool ImplementsAssumedGetter(v8::Isolate* isolate,
                                      CacheItem<PropertyMeta>* item,
                                      v8::Local<v8::Object> receiver,
                                      Class klass);
  static void SetNativeProperty(v8::Isolate* isolate,
                                CacheItem<PropertyMeta>* item,
                                v8::Local<v8::Object> receiver,
                                v8::Local<v8::Value> value);
};

}  // namespace tns

#endif /* MetadataBuilder_h */
