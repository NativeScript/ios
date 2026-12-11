#ifndef ClassBuilder_h
#define ClassBuilder_h

#include <string>
#include <vector>

#include "Common.h"
#include "IsolateWrapper.h"
#include "Metadata.h"
#include "WrapperLifetimeCanary.h"

namespace tns {

struct PropertyCallbackContext {
 public:
  PropertyCallbackContext(
      v8::Isolate* isolate,
      std::shared_ptr<v8::Persistent<v8::Function>> callback,
      const PropertyMeta* meta)
      : isolateWrapper_(isolate), callback_(callback), meta_(meta) {}
  IsolateWrapper isolateWrapper_;
  std::shared_ptr<v8::Persistent<v8::Function>> callback_;
  const PropertyMeta* meta_;
};

class ClassBuilder {
 public:
  static v8::Local<v8::FunctionTemplate> GetExtendFunction(
      v8::Isolate* isolate, const InterfaceMeta* interfaceMeta);
  // `flagIvar`, when given, names a one-byte ivar the class gets before it is
  // registered.
  static Class GetExtendedClass(const std::string& baseClassName,
                                const std::string& staticClassName,
                                int isolateId, const char* flagIvar = nullptr);

  static void RegisterBaseTypeScriptExtendsFunction(
      v8::Local<v8::Context> context);
  static void RegisterNativeTypeScriptExtendsFunction(
      v8::Local<v8::Context> context);
  // Clears `*encodable` instead of asserting when a type has no compiler
  // encoding the runtime can reproduce.
  static std::string GetTypeEncoding(const TypeEncoding* typeEncoding,
                                     int argsCount, bool* encodable = nullptr);
  // A JS-implemented property accessor's encoding, or `fallback` when its
  // types have no compiler encoding the runtime can reproduce.
  static std::string GetAccessorTypeEncoding(const TypeEncoding* typeEncoding,
                                             int argsCount,
                                             const char* fallback);
  // `klass` or its nearest superclass not defined from JS: the superclass of
  // the rootmost JS-defined class in its chain. A JS `super.method()` reaching
  // a native method dispatches here, as every JS-defined class in between
  // would call back into JS and recurse.
  static Class FindNativeClass(Class klass);
  // Whether instances of `klass` run a -retain/-release pair that protects
  // and unprotects their wrapper in `isolate`: one this isolate installed, on
  // `klass` or a class it inherits from.
  static bool TracksNativeRetains(v8::Isolate* isolate, Class klass);
  // The implementation of `method` from FindNativeClass(klass).
  static IMP FindNotOverridenMethod(Class klass, SEL method);
  // Whether `klass`, not one of its superclasses, implements `selector`.
  static bool ImplementsItself(Class klass, SEL selector);

  // Defines `registerNativeClass(ctor)` on the ns:interop binding, used by
  // NativeClass({ eager: true }). No-ops on worker isolates, whose class names
  // are isolate-suffixed and so cannot answer name-based native lookups.
  static void RegisterNativeClassFunction(v8::Local<v8::Context> context,
                                          v8::Local<v8::Object> binding);

  // Lazily registers an Objective-C subclass for a plain ES
  // `class X extends Base {}` constructor function, registering a JS-defined
  // Base first so the Objective-C hierarchy mirrors the JS one. Returns the
  // registered class, or nil when ctorFunc is not part of a native inheritance
  // chain. Idempotent: subsequent calls return the cached class from the ctor's
  // ObjCClassWrapper.
  static Class EnsureExtendedClass(v8::Local<v8::Context> context,
                                   v8::Local<v8::Function> ctorFunc);

  // Resolves the Objective-C class that should be instantiated for a construct
  // call, honoring `new.target` so that plain ES subclasses of native classes
  // get their own registered class. Sets *esDerived when that class is one, so
  // the construct path need not look new.target up again.
  static Class ResolveConstructedClass(v8::Local<v8::Context> context,
                                       v8::Local<v8::Value> newTarget,
                                       Class fallback,
                                       bool* esDerived = nullptr);

  // False for constructors the runtime builds from templates (native classes,
  // `.extend()`), which have no script and so can never be ES classes. Lets hot
  // paths skip the wrapper lookup on a function, which is a private-symbol
  // read.
  static bool MayBeESClass(v8::Local<v8::Value> function);

  // The native end of super(...) for an ES class. Binds info.This() to the
  // object being initialized before the initializer runs, so overrides the
  // initializer calls see the instance under construction:
  // - inside an initializer hook (Objective-C started the construction), the
  //   object already exists and the initializer the caller sent runs unless
  //   the constructor names another in [interop.initializer.args];
  // - when adopting an object first seen after an initializer that has no
  //   hook, the object is bound as is and no initializer runs;
  // - otherwise (`new X(...)`), klass is allocated and initialized with the
  //   initializer [interop.initializer.args] names, or `init`.
  // `thisKind`: the canary handlers info.This() was built with, as for
  // ArgConverter::ConstructObject.
  static void ConstructESObject(v8::Local<v8::Context> context,
                                const v8::FunctionCallbackInfo<v8::Value>& info,
                                Class klass, CanaryKind thisKind);

  enum class Adoption {
    // Not an instance of an ES class: wrap it as usual.
    kNotApplicable,
    // The constructor ran for it, and `result` is its JS object.
    kAdopted,
    // An ES instance constructed before, whose JS object is gone: wrap it as
    // usual, without running the constructor again.
    kConstructed,
  };

  // Runs the ES constructor for an instance of an ES class that reaches JS
  // without having been constructed, i.e. one initialized through an
  // initializer the metadata does not list and so has no hook.
  static Adoption TryAdoptNativeInstance(v8::Local<v8::Context> context,
                                         id target,
                                         v8::Local<v8::Value>& result);

  // Defines `initializer` ({ args, native }) on the ns:interop binding.
  static void RegisterInitializerSymbols(v8::Local<v8::Context> context,
                                         v8::Local<v8::Object> interop);

 private:
  static std::atomic<unsigned long long> classNameCounter_;

  static void ExtendCallback(const v8::FunctionCallbackInfo<v8::Value>& info);
  static void SuperAccessorGetterCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  static void ExtendedClassConstructorCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);

  static void SwizzleRetainRelease(v8::Isolate* isolate, Class extendedClass);
  static void InstallInitializerHooks(v8::Isolate* isolate,
                                      Class extendedClass);
  // `implementations`: ResolveExposedImplementations' result, read before the
  // class was published; resolved here when empty.
  static void ExposeDynamicMethods(
      v8::Local<v8::Context> context, Class extendedClass,
      v8::Local<v8::Value> exposedMethods,
      v8::Local<v8::Value> exposedProtocols,
      v8::Local<v8::Object> implementationObject,
      v8::Local<v8::Object> implementations = v8::Local<v8::Object>());
  // The JS functions ExposeDynamicMethods installs for the exposed selectors
  // and the iterator of a class extending `superclass`. Reads run JS (getters
  // on the prototype); empty when one threw.
  static v8::MaybeLocal<v8::Object> ResolveExposedImplementations(
      v8::Local<v8::Context> context, Class superclass,
      v8::Local<v8::Value> exposedMethods,
      v8::Local<v8::Object> implementationObject);
  static void ExposeDynamicMembers(v8::Local<v8::Context> context,
                                   Class extendedClass,
                                   v8::Local<v8::Object> implementationObject,
                                   v8::Local<v8::Object> nativeSignature);
  static void VisitMethods(Class extendedClass, std::string methodName,
                           const BaseClassMeta* meta,
                           std::vector<const MethodMeta*>& methodMetas,
                           std::vector<const ProtocolMeta*> exposedProtocols);
  static void VisitProperties(
      std::string propertyName, const BaseClassMeta* meta,
      std::vector<const PropertyMeta*>& propertyMetas,
      std::vector<const ProtocolMeta*> exposedProtocols);
  static void ExposeProperties(v8::Isolate* isolate, Class extendedClass,
                               std::vector<const PropertyMeta*> propertyMetas,
                               v8::Local<v8::Value> getter,
                               v8::Local<v8::Value> setter);
  // Follows clang: a struct behind a pointer is expanded only when that
  // pointer is the outermost type, otherwise it is named only ("{Name}"),
  // which also bounds self-referential structs.
  static std::string GetTypeEncoding(const TypeEncoding* typeEncoding,
                                     bool* encodable,
                                     bool expandStructures = true,
                                     bool expandPointedToStructures = true);
  static BinaryTypeEncodingType GetTypeEncodingType(v8::Isolate* isolate,
                                                    v8::Local<v8::Value> value);

  struct CacheItem {
   public:
    CacheItem(const InterfaceMeta* meta, id data) : meta_(meta), data_(data) {}
    const InterfaceMeta* meta_;
    id data_;
  };
};

}  // namespace tns

#endif /* ClassBuilder_h */
