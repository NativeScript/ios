#include "ClassBuilder.h"
#include <Foundation/Foundation.h>
#include <objc/message.h>
#include <algorithm>
#include <functional>
#include <numeric>
#include <optional>
#include <set>
#include <sstream>
#include <unordered_set>
#include "ArgConverter.h"
#include "BuiltinLoader.h"
#include "Caches.h"
#include "ExternalMemory.h"
#include "FFICall.h"
#include "FastEnumerationAdapter.h"
#include "Helpers.h"
#include "Interop.h"
#include "MetadataBuilder.h"
#include "NativeScriptException.h"
#include "ObjectManager.h"
#include "Runtime.h"
#include "TNSDerivedClass.h"
#include "WrapperLifetime.h"
#include "WrapperLifetimeCanary.h"

using namespace v8;

namespace tns {

namespace {
// Worker-created named classes must not claim process-global objc names:
// verbatim names are the main isolate's contract (storyboards,
// NSClassFromString and other name-based native lookups), and a worker
// winning the registration race for one would nondeterministically demote the
// main isolate's class to a collision suffix.
void ScopeClassNameToIsolate(std::string& name, int isolateId) {
  if (!name.empty() && Runtime::IsWorker()) {
    name += '_';
    name += std::to_string(isolateId);
  }
}

// The classes an isolate gave the -retain/-release pair that protects and
// unprotects an instance's wrapper. The pair looks the wrapper up in that
// isolate only, so another isolate's wrapper of the same instance is never
// unprotected by it.
struct RetainTrackedClasses {
  std::unordered_set<void*> classes;
};

void ThrowTypeError(Isolate* isolate, const std::string& message) {
  isolate->ThrowException(Exception::TypeError(tns::ToV8String(isolate, message)));
}

struct ESClassState {
  // Classes registered from plain ES `class X extends Native {}` constructors.
  robin_hood::unordered_set<Class> classes;
  // The ES class each class wrapped so far belongs to (nil for none), so an object's first wrap
  // costs one lookup. A negative entry stays valid: ES classes are always new classes, so no
  // class seen before one was registered can ever descend from it.
  robin_hood::unordered_map<Class, Class> esClassOf;
  robin_hood::unordered_map<Class, Global<v8::Function>> constructors;
  Global<Object> objectPrototype;
  // Handles every construction would otherwise create again.
  Global<Symbol> argsSymbol;
  Global<Symbol> nativeSymbol;
  Global<v8::String> selectorKey;
  Global<v8::String> argsKey;
  robin_hood::unordered_map<SEL, Global<v8::String>> selectorNames;
  robin_hood::unordered_map<const MethodMeta*, std::vector<Global<v8::String>>> tokenKeys;
  // Per ES class, the offset of kConstructedIvar in its instances, -1 for none.
  robin_hood::unordered_map<Class, ptrdiff_t> constructedOffsets;
};

// Set once an instance's constructor has bound it. An ivar, not wrapper state: the native object
// can outlive its JS object, and the next one must not run the constructor again.
constexpr const char* kConstructedIvar = "__nsConstructed";

uint8_t* ConstructedFlag(ESClassState* state, Class esClass, id object) {
  auto offset = state->constructedOffsets.find(esClass);
  if (offset == state->constructedOffsets.end()) {
    Ivar ivar = class_getInstanceVariable(esClass, kConstructedIvar);
    offset = state->constructedOffsets.emplace(esClass, ivar != nullptr ? ivar_getOffset(ivar) : -1)
                 .first;
  }
  if (offset->second < 0) {
    return nullptr;
  }
  return static_cast<uint8_t*>((__bridge void*)object) + offset->second;
}

Local<v8::String> CachedString(Isolate* isolate, Global<v8::String>& slot, const char* text) {
  if (slot.IsEmpty()) {
    slot.Reset(isolate, tns::ToV8String(isolate, text));
  }
  return slot.Get(isolate);
}

// API-registry symbols: shared by every context of an isolate, and unreachable through JS's
// Symbol.for, so interop.initializer is the only way to obtain them.
Local<Symbol> CachedApiSymbol(Isolate* isolate, Global<Symbol>* slot, const char* name) {
  if (slot == nullptr) {
    return Symbol::ForApi(isolate, tns::ToV8String(isolate, name));
  }
  if (slot->IsEmpty()) {
    slot->Reset(isolate, Symbol::ForApi(isolate, tns::ToV8String(isolate, name)));
  }
  return slot->Get(isolate);
}

Local<Symbol> InitializerArgsSymbol(Isolate* isolate) {
  ESClassState* state = Caches::StateFor<ESClassState>(isolate);
  return CachedApiSymbol(isolate, state != nullptr ? &state->argsSymbol : nullptr,
                         "interop.initializer.args");
}

Local<Symbol> InitializerNativeSymbol(Isolate* isolate) {
  ESClassState* state = Caches::StateFor<ESClassState>(isolate);
  return CachedApiSymbol(isolate, state != nullptr ? &state->nativeSymbol : nullptr,
                         "interop.initializer.native");
}

struct InitializerHook {
  InitializerHook(Isolate* isolate, const MethodMeta* meta, Class hookClass)
      : isolateWrapper(isolate), meta(meta), hookClass(hookClass) {}
  IsolateWrapper isolateWrapper;
  const MethodMeta* meta;
  // The class the hook is installed on. Its subclasses inherit the hook, so this, not the
  // receiver's class, is what the original implementation is looked up above.
  Class hookClass;
};

// A construction Objective-C started, waiting for the constructor's super(...) to claim it.
struct NativeConstruction {
  id self;
  Class klass;
  // Null when adopting an object an initializer without a hook already initialized.
  const InitializerHook* hook;
  ffi_cif* cif;
  void** argValues;
  Local<Object> info;
  Local<Value> prefill;
  bool consumed = false;
  bool initRan = false;
  id result = nil;
  // The error super(...) threw because the initializer answered nil, which the hook answers
  // with nil too, unreported.
  Global<Value> nilError;
};

// An initializer and the constructor it triggers run synchronously on one thread, so neither
// list is ever read from another thread.
thread_local std::vector<id> objectsUnderInit;
thread_local std::vector<NativeConstruction*> nativeConstructions;

bool IsUnderInit(id object) {
  return std::find(objectsUnderInit.begin(), objectsUnderInit.end(), object) !=
         objectsUnderInit.end();
}

class UnderInitScope {
 public:
  explicit UnderInitScope(id object) { objectsUnderInit.push_back(object); }
  ~UnderInitScope() { objectsUnderInit.pop_back(); }
};

class NativeConstructionScope {
 public:
  explicit NativeConstructionScope(NativeConstruction* construction) {
    nativeConstructions.push_back(construction);
  }
  ~NativeConstructionScope() { nativeConstructions.pop_back(); }
};

// The ES class object belongs to: its own class, or the one a runtime-created dynamic subclass
// (KVO's NSKVONotifying_*) was made from. Nothing else can subclass a class the runtime
// registered, so the first one found walking up is it.
Class FindESClass(Isolate* isolate, id object) {
  ESClassState* state = Caches::StateFor<ESClassState>(isolate);
  if (state == nullptr) {
    return nil;
  }
  Class objectClass = object_getClass(object);
  auto memo = state->esClassOf.find(objectClass);
  if (memo != state->esClassOf.end()) {
    return memo->second;
  }

  Class esClass = nil;
  for (Class klass = objectClass; klass != nil; klass = class_getSuperclass(klass)) {
    if (state->classes.count(klass) != 0) {
      esClass = klass;
      break;
    }
  }
  state->esClassOf.emplace(objectClass, esClass);
  return esClass;
}

void CallSuperInitializer(ffi_cif* cif, void* retValue, void** argValues, Class hookClass) {
  SEL selector = *static_cast<SEL*>(argValues[1]);
  IMP imp = class_getMethodImplementation(class_getSuperclass(hookClass), selector);
  ffi_call(cif, FFI_FN(imp), retValue, argValues);
}

// The initializer's arguments as JS values, without the trailing NSError** an error-out
// initializer takes: neither constructor tokens nor JS callers ever see it.
std::vector<Local<Value>> NativeInitializerArgs(Local<Context> context, const MethodMeta* meta,
                                                void** argValues) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  int count = meta->encodings()->count - 1;
  if (meta->hasErrorOutParameter()) {
    count--;
  }
  std::vector<Local<Value>> args;
  const TypeEncoding* typeEncoding = meta->encodings()->first();
  for (int i = 0; i < count; i++) {
    typeEncoding = typeEncoding->next();
    BaseCall call(static_cast<uint8_t*>(argValues[i + 2]));
    Local<Value> value = Interop::GetResult(context, typeEncoding, &call, true);
    args.push_back(value.IsEmpty() ? Local<Value>(v8::Undefined(isolate)) : value);
  }
  return args;
}

Local<Object> NewInitializerInfo(Local<Context> context, ESClassState* state, SEL selector,
                                 std::vector<Local<Value>> args) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Value> selectorValue = v8::Null(isolate);
  if (selector != nullptr) {
    auto name = state->selectorNames.find(selector);
    if (name == state->selectorNames.end()) {
      name = state->selectorNames
                 .emplace(selector, Global<v8::String>(
                                        isolate, tns::ToV8String(isolate, sel_getName(selector))))
                 .first;
    }
    selectorValue = name->second.Get(isolate);
  }
  Local<Object> info = Object::New(isolate);
  bool success =
      info->CreateDataProperty(context, CachedString(isolate, state->selectorKey, "selector"),
                               selectorValue)
          .FromMaybe(false) &&
      info->CreateDataProperty(context, CachedString(isolate, state->argsKey, "args"),
                               v8::Array::New(isolate, args.data(), args.size()))
          .FromMaybe(false) &&
      info->SetIntegrityLevel(context, IntegrityLevel::kFrozen).FromMaybe(false);
  tns::Assert(success, isolate);
  return info;
}

Local<Object> NewTokensObject(Local<Context> context, ESClassState* state, const MethodMeta* meta,
                              const std::vector<Local<Value>>& args) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  auto keys = state->tokenKeys.find(meta);
  if (keys == state->tokenKeys.end()) {
    std::vector<Global<v8::String>> tokenKeys;
    for (const std::string& token : ArgConverter::ConstructorTokens(meta)) {
      tokenKeys.emplace_back(isolate, tns::ToV8String(isolate, token));
    }
    keys = state->tokenKeys.emplace(meta, std::move(tokenKeys)).first;
  }
  Local<Object> tokensObject = Object::New(isolate);
  // Every token is a key, even a parameterless initializer's (initWithEmpty -> { empty }), so a
  // copy of this object names the same initializer.
  for (size_t i = 0; i < keys->second.size(); i++) {
    Local<Value> value = i < args.size() ? args[i] : Local<Value>(v8::Undefined(isolate));
    tns::Assert(tokensObject->CreateDataProperty(context, keys->second[i].Get(isolate), value)
                    .FromMaybe(false),
                isolate);
  }
  return tokensObject;
}

// The class an ES class's initializers end up in: the superclass of the first ES class above
// its native (or legacy) base, which is where that class's hooks pass through to.
Class InitializerSuperclass(ESClassState* state, Class klass) {
  Class root = klass;
  for (Class c = class_getSuperclass(klass); c != nil && state->classes.count(c) != 0;
       c = class_getSuperclass(c)) {
    root = c;
  }
  return class_getSuperclass(root);
}

// An object literal or a spread of one; a class instance passed straight to super(...) is the
// positional form this contract replaces.
bool IsOptionsObject(Isolate* isolate, ESClassState* state, Local<Value> value) {
  // Native wrappers and struct objects are built from templates with an internal field.
  if (!value->IsObject() || value->IsFunction() || value->IsArray() || value->IsProxy() ||
      value.As<Object>()->InternalFieldCount() > 0) {
    return false;
  }
  if (state->objectPrototype.IsEmpty()) {
    state->objectPrototype.Reset(isolate, Object::New(isolate)->GetPrototype().As<Object>());
  }
  Local<Value> prototype = value.As<Object>()->GetPrototype();
  return prototype->IsNull() || prototype->StrictEquals(state->objectPrototype.Get(isolate));
}

void InitializerHookCallback(ffi_cif* cif, void* retValue, void** argValues, void* userData) {
  InitializerHook* hook = static_cast<InitializerHook*>(userData);
  id self = *static_cast<const id*>(argValues[0]);
  if (IsUnderInit(self)) {
    CallSuperInitializer(cif, retValue, argValues, hook->hookClass);
    return;
  }

  Isolate* isolate = hook->isolateWrapper.Isolate();
  // Declared before all V8 scopes: an ObjC exception must never unwind through a live V8 scope.
  NSException* __strong pendingThrow = nil;
  id result = nil;
  {
    IsolatePin pin = hook->isolateWrapper.Pin();
    if (!pin || !hook->isolateWrapper.IsAlive()) {
      CallSuperInitializer(cif, retValue, argValues, hook->hookClass);
      return;
    }
    v8::Locker locker(isolate);
    if (!hook->isolateWrapper.IsValid()) {
      CallSuperInitializer(cif, retValue, argValues, hook->hookClass);
      return;
    }
    Isolate::Scope isolate_scope(isolate);
    HandleScope handle_scope(isolate);
    std::shared_ptr<Caches> cache = Caches::Get(isolate);
    Local<Context> context = cache->GetContext();
    Context::Scope context_scope(context);

    ESClassState* state = Caches::StateFor<ESClassState>(isolate);
    Class klass = FindESClass(isolate, self);
    if (state == nullptr || klass == nil) {
      CallSuperInitializer(cif, retValue, argValues, hook->hookClass);
      return;
    }
    auto ctorIt = state->constructors.find(klass);
    if (ctorIt == state->constructors.end()) {
      CallSuperInitializer(cif, retValue, argValues, hook->hookClass);
      return;
    }
    Local<v8::Function> ctor = ctorIt->second.Get(isolate);

    std::vector<Local<Value>> args = NativeInitializerArgs(context, hook->meta, argValues);
    Local<Object> info = NewInitializerInfo(context, state, hook->meta->selector(), args);
    // Frozen: super(...) forwards Objective-C's own arguments while this object is passed on
    // unchanged, so an edit in place would be silently dropped. A replacement object is honored.
    Local<Object> prefill = NewTokensObject(context, state, hook->meta, args);
    tns::Assert(prefill->SetIntegrityLevel(context, IntegrityLevel::kFrozen).FromMaybe(false),
                isolate);
    Local<Object> options = Object::New(isolate);
    tns::Assert(options->CreateDataProperty(context, InitializerNativeSymbol(isolate), info)
                        .FromMaybe(false) &&
                    options->CreateDataProperty(context, InitializerArgsSymbol(isolate), prefill)
                        .FromMaybe(false),
                isolate);

    NativeConstruction construction{self, klass, hook, cif, argValues, info, prefill};
    bool constructed = false;
    {
      TryCatch tc(isolate);
      NativeConstructionScope scope(&construction);
      Local<Value> optionsValue = options;
      Local<Value> instance;
      constructed = ctor->CallAsConstructor(context, 1, &optionsValue).ToLocal(&instance);
      if (!constructed && tc.HasCaught() && !construction.nilError.IsEmpty() &&
          tc.Exception()->StrictEquals(construction.nilError.Get(isolate))) {
        tc.Reset();
      } else if (!constructed) {
        pendingThrow = ArgConverter::HandleBoundaryException(context, tc);
      } else if (!construction.consumed) {
        Local<Value> error = Exception::Error(tns::ToV8String(
            isolate, std::string("The constructor of ") + class_getName(klass) +
                         " finished without calling super(...), so " +
                         sel_getName(hook->meta->selector()) +
                         " never ran and the instance Objective-C allocated was discarded."));
        NativeScriptException::ReportToJsHandlersAndLog(isolate, error,
                                                        Exception::CreateMessage(isolate, error));
      }
    }

    if (constructed && construction.consumed && construction.result != nil) {
      result = construction.result;
    } else if (construction.initRan) {
      // The caller's reference; a JS instance bound to the object holds its own.
      [construction.result release];
    } else {
      // Never initialized: give back the caller's allocation, as a failing initializer does.
      [self release];
    }
  }  // all V8 scopes destruct here

  if (pendingThrow != nil) {
    @throw pendingThrow;
  }
  *static_cast<id*>(retValue) = result;
}

}  // namespace

static std::vector<const MethodMeta*> HookableInitializers(Isolate* isolate, Class nativeBase);
// Set by NativeClass on the class it decorates. A private symbol is an own property only, so a
// decorated base does not mark its undecorated subclasses.
static Local<v8::Private> NativeClassMark(Isolate* isolate) {
  return v8::Private::ForApi(isolate, tns::ToV8String(isolate, "tns::NativeClassDecorated"));
}

// NativeClass({ ios: { protocols, exposedMethods } }) on the class it decorates. Private, so code
// in the class body cannot set them.
static Local<v8::Private> NativeClassProtocols(Isolate* isolate) {
  return v8::Private::ForApi(isolate, tns::ToV8String(isolate, "tns::NativeClassProtocols"));
}

static Local<v8::Private> NativeClassExposedMethods(Isolate* isolate) {
  return v8::Private::ForApi(isolate, tns::ToV8String(isolate, "tns::NativeClassExposedMethods"));
}

// NativeClass({ name }). Own only: a subclass does not register under its base's name.
static Local<v8::Private> NativeClassName(Isolate* isolate) {
  return v8::Private::ForApi(isolate, tns::ToV8String(isolate, "tns::NativeClassName"));
}

static void WarnToConsole(Local<Context> context, const std::string& message) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  TryCatch tc(isolate);
  Local<Value> console;
  Local<Value> warn;
  if (context->Global()->Get(context, tns::ToV8String(isolate, "console")).ToLocal(&console) &&
      console->IsObject() &&
      console.As<Object>()->Get(context, tns::ToV8String(isolate, "warn")).ToLocal(&warn) &&
      warn->IsFunction()) {
    Local<Value> argv[] = {tns::ToV8String(isolate, message)};
    if (!warn.As<v8::Function>()->Call(context, console, 1, argv).IsEmpty()) {
      return;
    }
  }
  Log(@"%s", message.c_str());
}

static std::string ClassNameForMessage(Isolate* isolate, Local<v8::Function> ctorFunc) {
  std::string name = tns::ToString(isolate, ctorFunc->GetName());
  return name.empty() ? "<anonymous>" : name;
}

// Every native ES subclass must be decorated with NativeClass, so tooling can find it and the
// runtime knows it at definition time. An undecorated one still registers, with a warning.
static void WarnIfNotDecorated(Local<Context> context, Local<v8::Function> ctorFunc,
                               std::vector<std::string>& warnings) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  bool decorated = false;
  if (ctorFunc->HasPrivate(context, NativeClassMark(isolate)).To(&decorated) && decorated) {
    return;
  }
  warnings.push_back("NativeClass: class \"" + ClassNameForMessage(isolate, ctorFunc) +
                     "\" extends a native class but is not decorated with NativeClass. "
                     "Every native subclass must be: add @NativeClass, imported from "
                     "\"ns:interop\", to its declaration.");
}

// Set on a constructor while EnsureExtendedClass registers it. Registration runs JS (static
// getters, accessors on the prototype), and a use of the class from there would otherwise
// register a second, suffixed class for the same constructor.
class RegistrationInProgress {
 public:
  RegistrationInProgress(Local<Context> context, Local<v8::Function> ctorFunc)
      : context_(context), ctorFunc_(ctorFunc), key_(Key(v8::Isolate::GetCurrent())) {
    Isolate* isolate = v8::Isolate::GetCurrent();
    bool registering = false;
    if (ctorFunc->HasPrivate(context, key_).To(&registering) && registering) {
      std::string message = "NativeClass: class \"" + ClassNameForMessage(isolate, ctorFunc) +
                            "\" was used by code that runs while it is being registered (a "
                            "static getter, or an accessor on its prototype).";
      throw NativeScriptException(isolate, Exception::TypeError(tns::ToV8String(isolate, message)),
                                  message);
    }
    ctorFunc->SetPrivate(context, key_, v8::True(isolate)).FromMaybe(false);
  }
  ~RegistrationInProgress() { ctorFunc_->DeletePrivate(context_, key_).FromMaybe(false); }
  RegistrationInProgress(const RegistrationInProgress&) = delete;
  RegistrationInProgress& operator=(const RegistrationInProgress&) = delete;

 private:
  static Local<v8::Private> Key(Isolate* isolate) {
    return v8::Private::ForApi(isolate, tns::ToV8String(isolate, "tns::NativeClassRegistering"));
  }
  Local<Context> context_;
  Local<v8::Function> ctorFunc_;
  Local<v8::Private> key_;
};

static NativeScriptException TypeErrorException(Isolate* isolate, const std::string& message) {
  return NativeScriptException(isolate, Exception::TypeError(tns::ToV8String(isolate, message)),
                               message);
}

// The types GetTypeEncodingType accepts: an interop.types type, a class, a protocol, a native
// object or a pointer type.
static bool TryGetTypeEncodingType(Isolate* isolate, Local<Value> value,
                                   BinaryTypeEncodingType* type) {
  BaseDataWrapper* wrapper = tns::GetValue(isolate, value);
  if (wrapper == nullptr) {
    return false;
  }
  switch (wrapper->Type()) {
    case WrapperType::ObjCClass:
    case WrapperType::ObjCProtocol:
    case WrapperType::ObjCObject:
      *type = BinaryTypeEncodingType::IdEncoding;
      return true;
    case WrapperType::Primitive:
      *type = static_cast<PrimitiveDataWrapper*>(wrapper)->TypeEncoding()->type;
      return true;
    case WrapperType::PointerType:
      *type = BinaryTypeEncodingType::PointerEncoding;
      return true;
    default:
      return false;
  }
}

static std::string DescribeForMessage(Isolate* isolate, Local<Value> value) {
  if (value->IsFunction()) {
    std::string name = tns::ToString(isolate, value.As<v8::Function>()->GetName());
    return name.empty() ? "an anonymous function" : name;
  }
  if (value->IsNullOrUndefined()) {
    return value->IsNull() ? "null" : "undefined";
  }
  return std::string("a value of type ") + tns::ToString(isolate, value->TypeOf(isolate)).c_str();
}

// What ExposeDynamicMethods would otherwise reject with an abort, as a TypeError naming the class
// and the entry, before anything is registered with the Objective-C runtime. Reads run JS (getters
// on the entries), so the caller holds a TryCatch and `false` means one of them threw. Each entry
// of `exposedMethods`, a map the caller built, is replaced with a plain copy of what was validated,
// so installing it runs no JS.
static bool ValidateIosClassOptions(Local<Context> context, const std::string& className,
                                    Local<Object> exposedMethods, Local<v8::Array> protocols) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  for (uint32_t i = 0; i < protocols->Length(); i++) {
    Local<Value> element;
    if (!protocols->Get(context, i).ToLocal(&element)) {
      return false;
    }
    BaseDataWrapper* wrapper = element->IsFunction() ? tns::GetValue(isolate, element) : nullptr;
    if (wrapper == nullptr || wrapper->Type() != WrapperType::ObjCProtocol) {
      throw TypeErrorException(isolate, "NativeClass: class \"" + className + "\" lists " +
                                            DescribeForMessage(isolate, element) +
                                            " among its protocols, which is not an "
                                            "Objective-C protocol.");
    }
  }

  Local<v8::Array> names;
  if (!exposedMethods->GetOwnPropertyNames(context).ToLocal(&names)) {
    return false;
  }
  Local<v8::String> returnsKey = tns::ToV8String(isolate, "returns");
  Local<v8::String> paramsKey = tns::ToV8String(isolate, "params");
  const char* typeExpected = ": expected an interop.types type, a class or a protocol.";
  for (uint32_t i = 0; i < names->Length(); i++) {
    Local<Value> name;
    Local<Value> entry;
    if (!names->Get(context, i).ToLocal(&name) ||
        !exposedMethods->Get(context, name).ToLocal(&entry)) {
      return false;
    }
    std::string method = "NativeClass: exposed method \"" + tns::ToString(isolate, name) +
                         "\" of class \"" + className + "\"";
    if (!entry->IsObject()) {
      throw TypeErrorException(isolate, method + " must be an object { returns, params }.");
    }
    Local<Value> returns;
    Local<Value> params;
    if (!entry.As<Object>()->Get(context, returnsKey).ToLocal(&returns) ||
        !entry.As<Object>()->Get(context, paramsKey).ToLocal(&params)) {
      return false;
    }
    BinaryTypeEncodingType type;
    if (!TryGetTypeEncodingType(isolate, returns, &type)) {
      throw TypeErrorException(isolate, method + " has an invalid `returns`" + typeExpected);
    }
    if (!params->IsNullOrUndefined() && !params->IsArray()) {
      throw TypeErrorException(isolate, method + " has an invalid `params`: expected an array.");
    }
    // More params than colons is allowed: target-action selectors such as "tap" take the sender.
    std::string selector = tns::ToString(isolate, name);
    size_t colons = std::count(selector.begin(), selector.end(), ':');
    uint32_t paramCount = params->IsArray() ? params.As<v8::Array>()->Length() : 0;
    if (paramCount < colons) {
      throw TypeErrorException(isolate,
                               method + " lists " + std::to_string(paramCount) +
                                   " `params` for a selector with " + std::to_string(colons) +
                                   (colons == 1 ? " colon" : " colons") + ": give one per colon.");
    }
    // The installed callback counts its arguments in a uint8_t.
    if (paramCount > UINT8_MAX) {
      throw TypeErrorException(isolate, method + " lists " + std::to_string(paramCount) +
                                            " `params`; at most " + std::to_string(UINT8_MAX) +
                                            " are supported.");
    }
    Local<v8::Array> resolvedParams = v8::Array::New(isolate, paramCount);
    for (uint32_t p = 0; p < paramCount; p++) {
      Local<Value> param;
      if (!params.As<v8::Array>()->Get(context, p).ToLocal(&param)) {
        return false;
      }
      if (!TryGetTypeEncodingType(isolate, param, &type)) {
        throw TypeErrorException(
            isolate, method + " has an invalid `params[" + std::to_string(p) + "]`" + typeExpected);
      }
      if (type == BinaryTypeEncodingType::VoidEncoding) {
        throw TypeErrorException(isolate, method + " has `void` as `params[" + std::to_string(p) +
                                              "]`, which only a return type can be.");
      }
      resolvedParams->CreateDataProperty(context, p, param).FromMaybe(false);
    }
    if (name->IsName()) {
      Local<Object> resolved = Object::New(isolate);
      resolved->CreateDataProperty(context, returnsKey, returns).FromMaybe(false);
      resolved->CreateDataProperty(context, paramsKey, resolvedParams).FromMaybe(false);
      exposedMethods->CreateDataProperty(context, name.As<v8::Name>(), resolved).FromMaybe(false);
    }
  }
  return true;
}

struct IosClassOption {
  Local<v8::Private> key;   // where NativeClass stores the option
  const char* staticName;   // the deprecated static carrying the same value
  const char* optionName;   // its key under NativeClass({ ios })
  const char* description;  // what it declares, for the warnings
  const char* example;      // the option's shape, for the warnings
};

// A class option gathered from this class and every class it extends, base first so a subclass's
// entries win. Each level contributes its NativeClass option or, without one, its own static: a
// subclass overriding a method declared by a base still finds its signature. The static is
// deprecated; the class being registered is warned about its own. Reads run JS (static getters),
// so the caller holds a TryCatch and an empty result means one of them threw.
static MaybeLocal<Object> CollectIosClassOption(Local<Context> context,
                                                Local<v8::Function> ctorFunc,
                                                const IosClassOption& option, bool isArray,
                                                std::vector<std::string>& warnings) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::String> staticName = tns::ToV8String(isolate, option.staticName);

  std::vector<Local<Object>> levels;
  for (Local<Value> current = ctorFunc; current->IsFunction();
       current = current.As<Object>()->GetPrototype()) {
    levels.push_back(current.As<Object>());
  }

  Local<Object> result = isArray ? Local<Object>(v8::Array::New(isolate)) : Object::New(isolate);
  uint32_t length = 0;
  for (auto it = levels.rbegin(); it != levels.rend(); ++it) {
    Local<Object> level = *it;
    bool hasOption = level->HasPrivate(context, option.key).FromMaybe(false);
    bool hasStatic = false;
    if (!level->HasOwnProperty(context, staticName).To(&hasStatic)) {
      return MaybeLocal<Object>();
    }

    if (level == ctorFunc && hasStatic) {
      std::string name = ClassNameForMessage(isolate, ctorFunc);
      std::string ios = std::string("NativeClass({ ios: { ") + option.optionName;
      warnings.push_back(hasOption ? "NativeClass: class \"" + name + "\" has a static " +
                                         option.staticName + ", which is ignored because " + ios +
                                         " } }) sets its " + option.description + ". Remove it."
                                   : "NativeClass: class \"" + name + "\" declares its " +
                                         option.description + " as a static " + option.staticName +
                                         ", which is deprecated. Pass " + "them as " + ios + ": " +
                                         option.example + " } }) instead.");
    }

    Local<Value> value;
    if (hasOption) {
      if (!level->GetPrivate(context, option.key).ToLocal(&value)) {
        return MaybeLocal<Object>();
      }
    } else if (!hasStatic) {
      continue;
    } else if (!level->Get(context, staticName).ToLocal(&value)) {
      return MaybeLocal<Object>();
    }

    // Defined, not assigned: a "__proto__" entry stays an own key of the result.
    if (isArray) {
      if (!value->IsArray()) {
        continue;
      }
      Local<v8::Array> entries = value.As<v8::Array>();
      for (uint32_t i = 0; i < entries->Length(); i++) {
        Local<Value> entry;
        if (!entries->Get(context, i).ToLocal(&entry)) {
          return MaybeLocal<Object>();
        }
        result->CreateDataProperty(context, length++, entry).FromMaybe(false);
      }
    } else if (value->IsObject()) {
      Local<v8::Array> names;
      if (!value.As<Object>()->GetOwnPropertyNames(context).ToLocal(&names)) {
        return MaybeLocal<Object>();
      }
      for (uint32_t i = 0; i < names->Length(); i++) {
        Local<Value> name;
        Local<v8::String> key;
        Local<Value> entry;
        if (!names->Get(context, i).ToLocal(&name) || !name->ToString(context).ToLocal(&key) ||
            !value.As<Object>()->Get(context, key).ToLocal(&entry)) {
          return MaybeLocal<Object>();
        }
        result->CreateDataProperty(context, key, entry).FromMaybe(false);
      }
    }
  }
  return result;
}

static void ThrowIfOverridesInitializer(Local<Context> context, Class nativeBase,
                                        Local<Object> implementationObject,
                                        const std::string& className);

Local<FunctionTemplate> ClassBuilder::GetExtendFunction(Isolate* isolate,
                                                        const InterfaceMeta* interfaceMeta) {
  CacheItem* item = new CacheItem(interfaceMeta, nullptr);
  Caches::Get(isolate)->registerCacheBoundObject(item);
  Local<External> ext = External::New(isolate, item, v8::kExternalPointerTypeTagDefault);
  return FunctionTemplate::New(isolate, ClassBuilder::ExtendCallback, ext);
}

void ClassBuilder::ExtendCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();

  if (!info.This()->IsFunction()) {
    ThrowTypeError(isolate, "extend() must be called on a native class constructor");
    return;
  }
  Local<v8::Function> baseFunc = info.This().As<v8::Function>();
  std::string baseClassName = tns::ToString(isolate, baseFunc->GetName());
  if (info.Length() == 0 || !info[0]->IsObject()) {
    ThrowTypeError(isolate, baseClassName +
                                ".extend() expects an object with the class's members as its "
                                "first argument");
    return;
  }
  if (info.Length() > 1 && !info[1]->IsNullOrUndefined() && !info[1]->IsObject()) {
    ThrowTypeError(isolate, baseClassName +
                                ".extend() expects an object with the native class options "
                                "(name, protocols, exposedMethods) as its second argument");
    return;
  }

  try {
    Local<Context> context = isolate->GetCurrentContext();
    CacheItem* item = static_cast<CacheItem*>(
        info.Data().As<External>()->Value(v8::kExternalPointerTypeTagDefault));

    Local<Object> implementationObject = info[0].As<Object>();

    BaseDataWrapper* baseWrapper = tns::GetValue(isolate, baseFunc);
    if (baseWrapper != nullptr && baseWrapper->Type() == WrapperType::ObjCClass) {
      ObjCClassWrapper* classWrapper = static_cast<ObjCClassWrapper*>(baseWrapper);
      if (classWrapper->ExtendedClass()) {
        throw NativeScriptException("Cannot extend an already extended class");
      }
    }

    Local<Object> nativeSignature;
    std::string staticClassName;
    if (info.Length() > 1 && info[1]->IsObject()) {
      nativeSignature = info[1].As<Object>();
      Local<Value> explicitClassName;
      if (!nativeSignature->Get(context, tns::ToV8String(isolate, "name"))
               .ToLocal(&explicitClassName)) {
        return;
      }
      if (!explicitClassName.IsEmpty() && !explicitClassName->IsNullOrUndefined()) {
        staticClassName = tns::ToString(isolate, explicitClassName);
      }
    }
    auto cache = Caches::Get(isolate);
    auto isolateId = cache->getGateId();

    Local<v8::Function> baseCtorFunc =
        cache->CtorFuncs.find(item->meta_->name())->second->Get(isolate);
    Local<Value> baseProto;
    bool success =
        baseCtorFunc->Get(context, tns::ToV8String(isolate, "prototype")).ToLocal(&baseProto);
    tns::Assert(success, isolate);

    // Probed before the native class is registered, so a refusal leaves no class
    // holding the requested name. The original prototype goes back right away:
    // member discovery below reads through it. A refused change comes back as
    // Nothing with no exception pending. Not for a Proxy: GetPrototype() does not
    // reach its target, so the restore would drop the target's prototype.
    Local<Value> originalProto = implementationObject->GetPrototype();
    if (!implementationObject->IsProxy() &&
        (!implementationObject->SetPrototype(context, baseProto).FromMaybe(false) ||
         !implementationObject->SetPrototype(context, originalProto).FromMaybe(false))) {
      ThrowTypeError(isolate, baseClassName +
                                  ".extend() could not set the prototype of its first argument, "
                                  "which must be an extensible object");
      return;
    }

    ScopeClassNameToIsolate(staticClassName, isolateId);
    Class extendedClass = ClassBuilder::GetExtendedClass(baseClassName, staticClassName, isolateId);
    tns::Assert(extendedClass != nil, isolate);
    class_addProtocol(extendedClass, @protocol(TNSDerivedClass));
    class_addProtocol(object_getClass(extendedClass), @protocol(TNSDerivedClass));
    WrapperLifetimeCanary::InstallDeallocHook(extendedClass);

    if (!nativeSignature.IsEmpty()) {
      ClassBuilder::ExposeDynamicMembers(context, extendedClass, implementationObject,
                                         nativeSignature);
    } else {
      ClassBuilder::ExposeDynamicMethods(context, extendedClass, Local<Value>(), Local<Value>(),
                                         implementationObject);
    }

    CacheItem* cacheItem = new CacheItem(nullptr, extendedClass);
    Caches::Get(isolate)->registerCacheBoundObject(cacheItem);
    Local<External> ext = External::New(isolate, cacheItem, v8::kExternalPointerTypeTagDefault);
    Local<FunctionTemplate> extendedClassCtorFuncTemplate =
        FunctionTemplate::New(isolate, ExtendedClassConstructorCallback, ext);
    extendedClassCtorFuncTemplate->InstanceTemplate()->SetInternalFieldCount(1);
    WrapperLifetimeCanary::ConfigureInstanceTemplate(
        extendedClassCtorFuncTemplate->InstanceTemplate(), CanaryKind::kExtended);

    Local<v8::Function> extendClassCtorFunc;
    if (!extendedClassCtorFuncTemplate->GetFunction(context).ToLocal(&extendClassCtorFunc)) {
      tns::Assert(false, isolate);
    }

    if (!implementationObject->SetPrototype(context, baseProto).FromMaybe(false)) {
      ThrowTypeError(isolate, baseClassName +
                                  ".extend() could not set the prototype of its first argument, "
                                  "which must be an extensible object");
      return;
    }
    Local<v8::Function> superGetter;
    if (!FunctionTemplate::New(isolate, SuperAccessorGetterCallback, ext)
             ->GetFunction(context)
             .ToLocal(&superGetter)) {
      tns::Assert(false, isolate);
    }
    // Must be a function-backed accessor: it needs the receiver, and
    // PropertyCallbackInfo no longer exposes it (Holder() is this object, not
    // the instance that inherits from it).
    implementationObject->SetAccessorProperty(tns::ToV8String(isolate, "super"), superGetter);

    extendClassCtorFunc->SetName(tns::ToV8String(isolate, class_getName(extendedClass)));
    Local<Value> extendFuncPrototypeValue;
    success = extendClassCtorFunc->Get(context, tns::ToV8String(isolate, "prototype"))
                  .ToLocal(&extendFuncPrototypeValue);
    tns::Assert(success && extendFuncPrototypeValue->IsObject(), isolate);
    Local<Object> extendFuncPrototype = extendFuncPrototypeValue.As<Object>();
    if (!extendFuncPrototype->SetPrototype(context, implementationObject).To(&success) ||
        !success) {
      tns::Assert(false, isolate);
    }

    if (!extendClassCtorFunc->SetPrototype(context, baseCtorFunc).To(&success) || !success) {
      tns::Assert(false, isolate);
    }

    std::string extendedClassName = class_getName(extendedClass);
    ObjCClassWrapper* wrapper = new ObjCClassWrapper(extendedClass, true);
    tns::SetValue(isolate, extendClassCtorFunc, wrapper);

    auto extendedPersistent =
        std::make_unique<Persistent<v8::Function>>(isolate, extendClassCtorFunc);
    extendedPersistent->SetWrapperClassId(Constants::ClassTypes::DataWrapper);
    cache->CtorFuncs.emplace(extendedClassName, std::move(extendedPersistent));
    cache->ClassPrototypes.emplace(
        extendedClassName, std::make_unique<Persistent<Object>>(isolate, extendFuncPrototype));

    info.GetReturnValue().Set(extendClassCtorFunc);
  } catch (NativeScriptException& ex) {
    ex.ReThrowToV8(isolate);
  }
}

void ClassBuilder::ExtendedClassConstructorCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  Local<Context> context = isolate->GetCurrentContext();

  try {
    CacheItem* item = static_cast<CacheItem*>(
        info.Data().As<External>()->Value(v8::kExternalPointerTypeTagDefault));
    bool esDerived = false;
    Class klass =
        ClassBuilder::ResolveConstructedClass(context, info.NewTarget(), item->data_, &esDerived);

    ArgConverter::ConstructObject(context, info, klass, nullptr, CanaryKind::kExtended, esDerived);
  } catch (NativeScriptException& ex) {
    ex.ReThrowToV8(isolate);
  }
}

void ClassBuilder::RegisterBaseTypeScriptExtendsFunction(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  auto cache = Caches::Get(isolate);
  if (cache->OriginalExtendsFunc.get() != nullptr) {
    return;
  }

  Local<Value> extendsFunc;
  tns::Assert(BuiltinLoader::RunBuiltin(context, BuiltinId::kClassExtends).ToLocal(&extendsFunc) &&
                  extendsFunc->IsFunction(),
              isolate);

  cache->OriginalExtendsFunc =
      std::make_unique<Persistent<v8::Function>>(isolate, extendsFunc.As<v8::Function>());
}

void ClassBuilder::RegisterNativeTypeScriptExtendsFunction(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> global = context->Global();

  Local<v8::Function> extendsFunc =
      v8::Function::New(context, [](const FunctionCallbackInfo<Value>& info) {
        Isolate* isolate = info.GetIsolate();
        IsolateWrapper isolateWrapper(isolate);
        tns::Assert(info.Length() == 2, isolate);
        Local<Context> context = isolate->GetCurrentContext();

        auto cache = Caches::Get(isolate);
        BaseDataWrapper* wrapper =
            info[1]->IsObject() ? tns::GetValue(isolate, info[1].As<Object>()) : nullptr;
        if (wrapper == nullptr || wrapper->Type() != WrapperType::ObjCClass) {
          // Not a native class: the base __extends function's inheritance.
          Persistent<v8::Function>* poExtendsFunc = cache->OriginalExtendsFunc.get();
          tns::Assert(poExtendsFunc != nullptr, isolate);
          Local<v8::Function> originalExtendsFunc = poExtendsFunc->Get(isolate);
          Local<Value> args[] = {info[0], info[1]};
          (void)originalExtendsFunc->Call(context, context->Global(), 2, args);
          return;
        }

        ObjCClassWrapper* classWrapper = static_cast<ObjCClassWrapper*>(wrapper);
        Class baseClass = classWrapper->Klass();
        std::string baseClassName = class_getName(baseClass);

        if (!info[0]->IsFunction()) {
          ThrowTypeError(isolate,
                         "__extends() expects a constructor function to extend " + baseClassName);
          return;
        }
        Local<v8::Function> extendedClassCtorFunc = info[0].As<v8::Function>();
        std::string extendedClassName = tns::ToString(isolate, extendedClassCtorFunc->GetName());

        auto isolateId = cache->getGateId();
        ScopeClassNameToIsolate(extendedClassName, isolateId);
        __block Class extendedClass =
            ClassBuilder::GetExtendedClass(baseClassName, extendedClassName, isolateId);
        tns::Assert(extendedClass != nil, isolate);
        class_addProtocol(extendedClass, @protocol(TNSDerivedClass));
        class_addProtocol(object_getClass(extendedClass), @protocol(TNSDerivedClass));
        WrapperLifetimeCanary::InstallDeallocHook(extendedClass);

        extendedClassName = class_getName(extendedClass);

        tns::SetValue(isolate, extendedClassCtorFunc, new ObjCClassWrapper(extendedClass, true));

        const Meta* baseMeta = ArgConverter::FindMeta(baseClass);
        const InterfaceMeta* interfaceMeta = static_cast<const InterfaceMeta*>(baseMeta);
        Local<v8::Function> baseCtorFunc =
            cache->CtorFuncs.find(interfaceMeta->name())->second->Get(isolate);

        tns::Assert(extendedClassCtorFunc->SetPrototype(context, baseCtorFunc).ToChecked(),
                    isolate);

        Local<v8::String> prototypeProp = tns::ToV8String(isolate, "prototype");

        Local<Value> extendedClassCtorFuncPrototypeValue;
        bool success = extendedClassCtorFunc->Get(context, prototypeProp)
                           .ToLocal(&extendedClassCtorFuncPrototypeValue);
        tns::Assert(success && extendedClassCtorFuncPrototypeValue->IsObject(), isolate);
        Local<Object> extendedClassCtorFuncPrototype =
            extendedClassCtorFuncPrototypeValue.As<Object>();

        Local<Value> prototypePropValue;
        success = baseCtorFunc->Get(context, prototypeProp).ToLocal(&prototypePropValue);
        tns::Assert(success && prototypePropValue->IsObject(), isolate);

        success =
            extendedClassCtorFuncPrototype->SetPrototype(context, prototypePropValue.As<Object>())
                .FromMaybe(false);
        tns::Assert(success, isolate);

        cache->ClassPrototypes.emplace(
            extendedClassName,
            std::make_unique<Persistent<Object>>(isolate, extendedClassCtorFuncPrototype));

        Persistent<v8::Function>* poExtendedClassCtorFunc =
            new Persistent<v8::Function>(isolate, extendedClassCtorFunc);
        poExtendedClassCtorFunc->SetWrapperClassId(Constants::ClassTypes::DataWrapper);

        cache->CtorFuncs.emplace(extendedClassName, poExtendedClassCtorFunc);

        IMP newInitialize = imp_implementationWithBlock(^(id self) {
          // +initialize runs on whichever thread first messages the class.
          IsolatePin pin = isolateWrapper.Pin();
          if (!pin || !isolateWrapper.IsAlive()) {
            return;
          }
          v8::Locker locker(isolate);
          if (!isolateWrapper.IsValid()) {
            return;
          }
          Isolate::Scope isolate_scope(isolate);
          HandleScope handle_scope(isolate);
          Local<Context> context = Caches::Get(isolate)->GetContext();
          // +initialize can fire with no JS on the stack (UIApplicationMain runs unlocked, outside
          // any context), and context-less V8 APIs read the entered context.
          Context::Scope context_scope(context);
          Local<v8::Function> extendedClassCtorFunc = poExtendedClassCtorFunc->Get(isolate);

          Local<Value> exposedMethods;
          bool success =
              extendedClassCtorFunc->Get(context, tns::ToV8String(isolate, "ObjCExposedMethods"))
                  .ToLocal(&exposedMethods);
          tns::Assert(success, isolate);

          Local<Value> implementationObject;
          success = extendedClassCtorFunc->Get(context, tns::ToV8String(isolate, "prototype"))
                        .ToLocal(&implementationObject);
          tns::Assert(success, isolate);

          if (implementationObject.IsEmpty() || exposedMethods.IsEmpty()) {
            return;
          }

          Local<Value> exposedProtocols;
          success = extendedClassCtorFunc->Get(context, tns::ToV8String(isolate, "ObjCProtocols"))
                        .ToLocal(&exposedProtocols);
          tns::Assert(success, isolate);

          ClassBuilder::ExposeDynamicMethods(context, extendedClass, exposedMethods,
                                             exposedProtocols, implementationObject.As<Object>());
        });
        class_addMethod(object_getClass(extendedClass), @selector(initialize), newInitialize,
                        "v@:");

        ClassBuilder::SwizzleRetainRelease(isolate, extendedClass);

        info.GetReturnValue().SetUndefined();
      }).ToLocalChecked();

  PropertyAttribute flags = static_cast<PropertyAttribute>(PropertyAttribute::DontDelete);
  bool success =
      global->DefineOwnProperty(context, tns::ToV8String(isolate, "__extends"), extendsFunc, flags)
          .FromMaybe(false);
  tns::Assert(success, isolate);
}

// Brings the wrapper of `self` in sync with its retain count: reconciles a wrapper whose
// ownership ObjectManager tracks, else protects or unprotects it, as `protect` says or, without
// it, as the current count says. The caller holds the isolate's lock and is inside it.
static void SyncGcProtection(Isolate* isolate, Caches* cache, id self,
                             std::optional<bool> protect) {
  auto it = cache->Instances.find(self);
  if (it == cache->Instances.end() || it->second == nullptr) {
    return;
  }
  HandleScope handle_scope(isolate);
  BaseDataWrapper* wrapper = tns::GetValue(isolate, it->second->Get(isolate));
  if (wrapper == nullptr || wrapper->Type() != WrapperType::ObjCObject) {
    return;
  }
  ObjCDataWrapper* objcWrapper = static_cast<ObjCDataWrapper*>(wrapper);
  if (objcWrapper->OwnershipState() != nullptr) {
    ObjectManager::ReconcileOwnership(isolate, objcWrapper);
  } else if (protect.value_or([self retainCount] > 1)) {
    objcWrapper->GcProtect();
  } else {
    objcWrapper->GcUnprotect();
  }
}

// Syncs the GC protection of self's JS object directly when this thread is already inside its
// isolate and holds the lock, as for native code called from JS. That skips the liveness check,
// the Locker, the isolate scope and the thread check the general path needs. Returns false when
// this thread is not inside the isolate, so the caller takes that path.
static bool SyncGcProtectionInIsolate(const IsolateWrapper& isolateWrapper, Isolate* isolate,
                                      id self, bool protect) {
  if (Isolate::TryGetCurrent() != isolate || !v8::Locker::IsLocked(isolate) ||
      !isolateWrapper.BelongsTo(isolate)) {
    return false;
  }
  void* raw = isolate->GetData(tns::Constants::CACHES_ISOLATE_SLOT);
  if (raw == nullptr) {
    return true;
  }
  Caches* cache = reinterpret_cast<std::shared_ptr<Caches>*>(raw)->get();
  if (!cache->IsTearingDown()) {
    SyncGcProtection(isolate, cache, self, protect);
  }
  return true;
}

// The general path, for a thread outside the isolate. On the isolate's runtime thread it syncs
// inline; elsewhere it posts to the runtime's loop, which by the time the task runs may have seen
// other retains and releases, so the task follows the count then. Off the runtime thread it reads
// nothing of the isolate or the runtime, either of which a teardown may be freeing: a loop that
// shut down drops the post.
static void SyncGcProtectionOutsideIsolate(const IsolateWrapper& isolateWrapper, Isolate* isolate,
                                           const std::weak_ptr<EventLoop>& weakLoop, id self) {
  void* weakSelf = (__bridge void*)self;
  auto sync = [isolateWrapper, weakSelf, isolate]() {
    v8::Locker locker(isolate);
    if (!isolateWrapper.IsValid()) {
      return;
    }
    Isolate::Scope isolate_scope(isolate);
    SyncGcProtection(isolate, isolateWrapper.GetCache().get(), (id)weakSelf, std::nullopt);
  };
  Runtime* current = Runtime::GetCurrentRuntime();
  if (current != nullptr && current->GetIsolate() == isolate && isolateWrapper.BelongsTo(isolate)) {
    sync();
  } else if (std::shared_ptr<EventLoop> loop = weakLoop.lock()) {
    // bare entry: the closure does its own Locker ceremony
    loop->PostInternalBare(sync);
  }
}

void ClassBuilder::SwizzleRetainRelease(Isolate* isolate, Class extendedClass) {
  // The rooted and canary lifetime modes read native ownership from retain
  // counts when a major collection starts, so they need no swizzle.
  if (GetWrapperLifetimeMode() != WrapperLifetimeMode::kResurrecting) {
    return;
  }
  IsolateWrapper isolateWrapper(isolate);
  Runtime* runtime = Runtime::GetRuntime(isolate);
  std::weak_ptr<EventLoop> weakLoop =
      runtime != nullptr ? runtime->GetEventLoop() : std::shared_ptr<EventLoop>();

  /// We swizzle the retain and release methods for the following reason:
  /// When we instantiate a native class via a JavaScript call we add it to the object
  /// instances map thus incrementing the retainCount by 1. Then, when the native object is
  /// referenced somewhere else its count will become more than 1. Since we want to keep the
  /// corresponding JavaScript object alive even if it is not used anywhere, we call GcProtect
  /// on it. Whenever the native object is released so that its retainCount is 1 (the object
  /// instances map), we unprotect the corresponding JavaScript object in order to make both
  /// of them destroyable/GC-able. When the JavaScript object is GC-ed we release the native
  /// counterpart as well.
  id (*retain)(id, SEL) = (id (*)(id, SEL))FindNotOverridenMethod(extendedClass, @selector(retain));
  IMP newRetain = imp_implementationWithBlock(^id(id self) {
    // Only the 1 -> 2 transition changes anything, so other counts skip the isolate checks.
    if ([self retainCount] != 1) {
      return retain(self, @selector(retain));
    }
    // After the retain: reconciling reads the new retain count.
    id result = retain(self, @selector(retain));
    if (!SyncGcProtectionInIsolate(isolateWrapper, isolate, self, true)) {
      SyncGcProtectionOutsideIsolate(isolateWrapper, isolate, weakLoop, self);
    }
    return result;
  });
  class_addMethod(extendedClass, @selector(retain), newRetain, "@@:");

  void (*release)(id, SEL) =
      (void (*)(id, SEL))FindNotOverridenMethod(extendedClass, @selector(release));
  IMP newRelease = imp_implementationWithBlock(^(id self) {
    // Only the 2 -> 1 transition changes anything, so other counts skip the isolate checks.
    if ([self retainCount] != 2) {
      release(self, @selector(release));
      return;
    }
    // After the release: reconciling reads the new retain count, and the
    // Instances entry still holds the object.
    release(self, @selector(release));
    if (!SyncGcProtectionInIsolate(isolateWrapper, isolate, self, false)) {
      SyncGcProtectionOutsideIsolate(isolateWrapper, isolate, weakLoop, self);
    }
  });
  class_addMethod(extendedClass, @selector(release), newRelease, "v@:");
  if (auto* tracked = Caches::StateFor<RetainTrackedClasses>(isolate)) {
    tracked->classes.insert((__bridge void*)extendedClass);
  }
}

void ClassBuilder::RegisterNativeClassFunction(Local<Context> context, Local<Object> binding) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::Function> registerFunc =
      v8::Function::New(context, [](const FunctionCallbackInfo<Value>& info) {
        Isolate* isolate = info.GetIsolate();
        Local<Context> context = isolate->GetCurrentContext();

        if (info.Length() < 1 || !info[0]->IsFunction()) {
          info.GetReturnValue().Set(false);
          return;
        }

        // Eager registration exists so the class answers to its source name
        // (storyboards, NSClassFromString, UIApplicationMain). A worker's
        // classes are isolate-suffixed, so there is no name to claim and the
        // request is dropped; the class still registers lazily on first use.
        if (Runtime::IsWorker()) {
          info.GetReturnValue().Set(false);
          return;
        }

        try {
          Local<v8::Function> ctorFunc = info[0].As<v8::Function>();
          Class klass = ClassBuilder::EnsureExtendedClass(context, ctorFunc);
          if (klass == nil) {
            throw TypeErrorException(isolate, "NativeClass: class \"" +
                                                  ClassNameForMessage(isolate, ctorFunc) +
                                                  "\" does not extend an Objective-C class.");
          }
          info.GetReturnValue().Set(true);
        } catch (NativeScriptException& ex) {
          ex.ReThrowToV8(isolate);
        }
      }).ToLocalChecked();

  Local<v8::Function> markFunc =
      v8::Function::New(context, [](const FunctionCallbackInfo<Value>& info) {
        Isolate* isolate = info.GetIsolate();
        if (info.Length() < 1 || !info[0]->IsFunction()) {
          return;
        }
        Local<Context> context = isolate->GetCurrentContext();
        Local<v8::Function> target = info[0].As<v8::Function>();
        target->SetPrivate(context, NativeClassMark(isolate), v8::True(isolate)).FromMaybe(false);
        if (info.Length() > 1 && info[1]->IsArray()) {
          target->SetPrivate(context, NativeClassProtocols(isolate), info[1]).FromMaybe(false);
        }
        if (info.Length() > 2 && info[2]->IsObject()) {
          target->SetPrivate(context, NativeClassExposedMethods(isolate), info[2]).FromMaybe(false);
        }
        if (info.Length() > 3 && info[3]->IsString()) {
          target->SetPrivate(context, NativeClassName(isolate), info[3]).FromMaybe(false);
        }
      }).ToLocalChecked();

  bool success =
      binding->Set(context, tns::ToV8String(isolate, "registerNativeClass"), registerFunc)
          .FromMaybe(false) &&
      binding->Set(context, tns::ToV8String(isolate, "markNativeClass"), markFunc).FromMaybe(false);
  tns::Assert(success, isolate);
}

Class ClassBuilder::EnsureExtendedClass(Local<Context> context, Local<v8::Function> ctorFunc) {
  Isolate* isolate = v8::Isolate::GetCurrent();

  // Already registered (or a native/extended constructor that carries a class wrapper)
  BaseDataWrapper* existingWrapper = tns::GetValue(isolate, ctorFunc);
  if (existingWrapper != nullptr) {
    if (existingWrapper->Type() == WrapperType::ObjCClass) {
      return static_cast<ObjCClassWrapper*>(existingWrapper)->Klass();
    }
    return nil;
  }

  Local<Value> parentValue = ctorFunc->GetPrototype();
  if (parentValue.IsEmpty() || !parentValue->IsFunction()) {
    return nil;
  }

  // The parent is native, legacy `.extend()`-created, already registered, or an
  // ES class that is registered here first so it can be this class's superclass.
  Class baseClass = ClassBuilder::EnsureExtendedClass(context, parentValue.As<v8::Function>());
  if (baseClass == nil) {
    return nil;
  }
  // The parent's registration runs JS (its warnings' console.warn), which may have registered
  // this class.
  existingWrapper = tns::GetValue(isolate, ctorFunc);
  if (existingWrapper != nullptr) {
    return existingWrapper->Type() == WrapperType::ObjCClass
               ? static_cast<ObjCClassWrapper*>(existingWrapper)->Klass()
               : nil;
  }

  auto cache = Caches::Get(isolate);
  auto isolateId = cache->getGateId();

  std::string baseClassName = class_getName(baseClass);

  BaseDataWrapper* parentWrapper = tns::GetValue(isolate, parentValue);
  bool parentIsESClass = parentWrapper != nullptr &&
                         parentWrapper->Type() == WrapperType::ObjCClass &&
                         static_cast<ObjCClassWrapper*>(parentWrapper)->ESDerivedClass();

  RegistrationInProgress registering(context, ctorFunc);
  std::string nameForMessage = ClassNameForMessage(isolate, ctorFunc);

  // Everything that runs JS or can fail happens before the class pair is registered, so a
  // failure leaves no Objective-C class behind.
  std::vector<std::string> warnings;
  Local<Object> implementationObject;
  std::string className;
  Local<Object> exposedMethods;
  Local<Object> exposedProtocols;
  Local<Object> implementations;
  {
    TryCatch tc(isolate);
    Local<Value> prototypeValue;
    if (!ctorFunc->Get(context, tns::ToV8String(isolate, "prototype")).ToLocal(&prototypeValue)) {
      throw NativeScriptException(isolate, tc, "Cannot register class " + nameForMessage);
    }
    if (!prototypeValue->IsObject()) {
      throw TypeErrorException(
          isolate, "NativeClass: class \"" + nameForMessage + "\" has no prototype object.");
    }
    implementationObject = prototypeValue.As<Object>();

    Class nativeBase = class_conformsToProtocol(baseClass, @protocol(TNSDerivedClass))
                           ? ClassBuilder::FindNativeClass(baseClass)
                           : baseClass;
    ThrowIfOverridesInitializer(context, nativeBase, implementationObject,
                                tns::ToString(isolate, ctorFunc->GetName()));
    WarnIfNotDecorated(context, ctorFunc, warnings);

    Local<Value> explicitName;
    if (!ctorFunc->GetPrivate(context, NativeClassName(isolate)).ToLocal(&explicitName) ||
        !CollectIosClassOption(context, ctorFunc,
                               {NativeClassExposedMethods(isolate), "ObjCExposedMethods",
                                "exposedMethods", "exposed methods", "{ ... }"},
                               false, warnings)
             .ToLocal(&exposedMethods) ||
        !CollectIosClassOption(
             context, ctorFunc,
             {NativeClassProtocols(isolate), "ObjCProtocols", "protocols", "protocols", "[...]"},
             true, warnings)
             .ToLocal(&exposedProtocols) ||
        !ValidateIosClassOptions(context, nameForMessage, exposedMethods,
                                 exposedProtocols.As<v8::Array>()) ||
        !ClassBuilder::ResolveExposedImplementations(context, baseClass, exposedMethods,
                                                     implementationObject)
             .ToLocal(&implementations)) {
      throw NativeScriptException(isolate, tc, "Cannot register class " + nameForMessage);
    }
    if (!explicitName.IsEmpty() && explicitName->IsString()) {
      className = tns::ToString(isolate, explicitName);
    }
  }
  if (className.empty()) {
    className = tns::ToString(isolate, ctorFunc->GetName());
  }

  ScopeClassNameToIsolate(className, isolateId);
  Class extendedClass = ClassBuilder::GetExtendedClass(
      baseClassName, className, isolateId, parentIsESClass ? nullptr : kConstructedIvar);
  tns::Assert(extendedClass != nil, isolate);
  class_addProtocol(extendedClass, @protocol(TNSDerivedClass));
  class_addProtocol(object_getClass(extendedClass), @protocol(TNSDerivedClass));
  // Once per hierarchy: a JS-defined base already carries the hook, and its subclasses inherit
  // it.
  if (!class_conformsToProtocol(baseClass, @protocol(TNSDerivedClass))) {
    WrapperLifetimeCanary::InstallDeallocHook(extendedClass);
  }

  ClassBuilder::ExposeDynamicMethods(context, extendedClass, exposedMethods, exposedProtocols,
                                     implementationObject, implementations);

  tns::SetValue(isolate, ctorFunc, new ObjCClassWrapper(extendedClass, true, true));

  std::string extendedClassName = class_getName(extendedClass);

  auto extendedPersistent = std::make_unique<Persistent<v8::Function>>(isolate, ctorFunc);
  extendedPersistent->SetWrapperClassId(Constants::ClassTypes::DataWrapper);
  cache->CtorFuncs.emplace(extendedClassName, std::move(extendedPersistent));
  if (ESClassState* esClasses = Caches::StateFor<ESClassState>(isolate)) {
    esClasses->classes.insert(extendedClass);
    esClasses->esClassOf[extendedClass] = extendedClass;
    esClasses->constructors.emplace(extendedClass, Global<v8::Function>(isolate, ctorFunc));
  }

  cache->ClassPrototypes.emplace(
      extendedClassName, std::make_unique<Persistent<Object>>(isolate, implementationObject));

  ClassBuilder::SwizzleRetainRelease(isolate, extendedClass);

  // Installed once, on the first ES class above the native (or legacy) base; ES subclasses
  // inherit the hooks and construct through them.
  if (!parentIsESClass) {
    ClassBuilder::InstallInitializerHooks(isolate, extendedClass);
  }

  // Last: a console.warn handler that uses the class finds it registered.
  for (const std::string& warning : warnings) {
    WarnToConsole(context, warning);
  }

  return extendedClass;
}

bool ClassBuilder::MayBeESClass(Local<Value> function) {
  return !function.IsEmpty() && function->IsFunction() &&
         function.As<v8::Function>()->ScriptId() != UnboundScript::kNoScriptId;
}

Class ClassBuilder::ResolveConstructedClass(Local<Context> context, Local<Value> newTarget,
                                            Class fallback, bool* esDerived) {
  if (esDerived != nullptr) {
    *esDerived = false;
  }
  Isolate* isolate = v8::Isolate::GetCurrent();
  if (!newTarget.IsEmpty() && newTarget->IsProxy()) {
    newTarget = tns::UnwrapProxyOrThrow(isolate, newTarget);
  }
  if (!MayBeESClass(newTarget)) {
    return fallback;
  }

  Local<v8::Function> newTargetFunc = newTarget.As<v8::Function>();

  BaseDataWrapper* wrapper = tns::GetValue(isolate, newTargetFunc);
  if (wrapper == nullptr) {
    if (ClassBuilder::EnsureExtendedClass(context, newTargetFunc) == nil) {
      return fallback;
    }
    wrapper = tns::GetValue(isolate, newTargetFunc);
  }
  if (wrapper == nullptr || wrapper->Type() != WrapperType::ObjCClass) {
    return fallback;
  }
  ObjCClassWrapper* classWrapper = static_cast<ObjCClassWrapper*>(wrapper);
  if (esDerived != nullptr) {
    *esDerived = classWrapper->ESDerivedClass();
  }
  return classWrapper->Klass();
}

void ClassBuilder::ConstructESObject(Local<Context> context,
                                     const FunctionCallbackInfo<Value>& info, Class klass,
                                     CanaryKind thisKind) {
  Isolate* isolate = info.GetIsolate();
  auto cache = Caches::Get(isolate);

  Local<Object> options;
  ESClassState* state = Caches::StateFor<ESClassState>(isolate);
  if (state == nullptr) {
    throw NativeScriptException("The runtime is shutting down");
  }

  if (info.Length() > 0 && !(info.Length() == 1 && info[0]->IsUndefined())) {
    if (info.Length() > 1 || !IsOptionsObject(isolate, state, info[0])) {
      throw NativeScriptException(
          std::string("super(...) in ") + class_getName(klass) +
          " takes no arguments or a single options object; choose the initializer with "
          "super({ [interop.initializer.args]: { frame } }). Positional arguments are not "
          "supported.");
    }
    options = info[0].As<Object>();
  }

  Local<Value> selection;
  Local<Value> nativeInfo;
  if (!options.IsEmpty()) {
    TryCatch tc(isolate);
    if (!options->Get(context, InitializerArgsSymbol(isolate)).ToLocal(&selection) ||
        !options->Get(context, InitializerNativeSymbol(isolate)).ToLocal(&nativeInfo)) {
      throw NativeScriptException(isolate, tc, "Cannot read the super(...) options");
    }
  }
  bool hasSelection = !selection.IsEmpty() && !selection->IsUndefined();
  bool hasNativeInfo = !nativeInfo.IsEmpty() && !nativeInfo->IsUndefined();

  NativeConstruction* construction = nullptr;
  if (!nativeConstructions.empty()) {
    NativeConstruction* top = nativeConstructions.back();
    if (!top->consumed && top->klass == klass &&
        (!hasNativeInfo || nativeInfo->StrictEquals(top->info))) {
      construction = top;
    }
  }
  if (construction == nullptr && hasNativeInfo) {
    throw TypeErrorException(
        isolate, "[interop.initializer.native] belongs to the construction Objective-C started; it "
                 "cannot be passed on to another one.");
  }

  if (construction == nullptr && !options.IsEmpty() && !hasSelection) {
    std::vector<Local<Value>> unused;
    const MethodMeta* lookalike =
        ArgConverter::FindInitializerByTokens(context, klass, options, unused, false);
    if (lookalike != nullptr && strlen(lookalike->constructorTokens()) > 0) {
      throw NativeScriptException(
          std::string("super({ ... }) does not choose an initializer by its keys. To run ") +
          lookalike->selectorAsString() +
          ", pass them as super({ [interop.initializer.args]: { ... } }).");
    }
  }

  id self = construction != nullptr ? construction->self : [klass alloc];
  if (construction != nullptr) {
    construction->consumed = true;
  }
  if (ArgConverter::FindCachedInstance(isolate, cache, self) != nullptr) {
    if (construction == nullptr) {
      [self release];
    }
    throw NativeScriptException(
        std::string("This ") + class_getName(klass) +
        " instance already has a JS object; it cannot be constructed twice.");
  }

  // Bound before any initializer runs: overrides it calls find `self` in Instances and so see
  // the instance under construction.
  CanaryKind kind = thisKind;
  Local<Object> thiz = ArgConverter::ThisForCanaryKind(context, info, info.This(), self, &kind);
  ObjCDataWrapper* wrapper = new ObjCDataWrapper(self);
  tns::SetValue(isolate, thiz, wrapper);
  std::shared_ptr<Persistent<Value>> poThiz = ObjectManager::Register(context, thiz);
  cache->Instances.emplace(self, poThiz);
  auto unbind = [&](id object) {
    cache->Instances.erase(object);
    tns::SetValue(isolate, thiz, nullptr);
    delete wrapper;
  };

  id result = self;
  bool adopting = construction != nullptr && construction->hook == nullptr;
  if (!adopting) {
    // Once an initializer raised, who owns `self` is unknowable; leaking it beats an
    // over-release.
    bool initRaised = false;
    try {
      UnderInitScope underInit(self);
      @try {
        // Sent straight to the implementation the hooks pass through to: going through
        // objc_msgSend would land in the hook only to be forwarded there again.
        Class superclass = construction != nullptr
                               ? class_getSuperclass(construction->hook->hookClass)
                               : InitializerSuperclass(state, klass);
        if (construction != nullptr &&
            (!hasSelection || selection->StrictEquals(construction->prefill))) {
          // The initializer Objective-C sent, with its own arguments.
          SEL selector = *static_cast<SEL*>(construction->argValues[1]);
          ffi_arg returned = 0;
          ffi_call(construction->cif, FFI_FN(class_getMethodImplementation(superclass, selector)),
                   &returned, construction->argValues);
          result = reinterpret_cast<id>(static_cast<uintptr_t>(returned));
        } else if (!hasSelection) {
          struct objc_super sup = {self, superclass};
          result = reinterpret_cast<id (*)(struct objc_super*, SEL)>(objc_msgSendSuper)(
              &sup, @selector(init));
        } else {
          if (!selection->IsObject() || selection.As<Object>()->InternalFieldCount() > 0) {
            throw NativeScriptException(
                "[interop.initializer.args] must be an object of initializer tokens, e.g. "
                "{ frame }.");
          }
          std::vector<Local<Value>> args;
          const MethodMeta* initializer = ArgConverter::FindInitializerByTokens(
              context, klass, selection.As<Object>(), args, true);
          V8VectorArgs vectorArgs(args);
          void* errorOut = nullptr;
          const MethodMeta* sent = construction != nullptr ? construction->hook->meta : nullptr;
          if (sent != nullptr && sent->hasErrorOutParameter()) {
            // The caller's NSError**, which no JS value can stand for.
            errorOut = *static_cast<void**>(construction->argValues[sent->encodings()->count]);
          }
          result = Interop::CallInitializer(context, initializer, self, klass, vectorArgs,
                                            superclass, errorOut);
        }
      } @catch (NSException* e) {
        initRaised = true;
        Interop::ThrowAsJSError(e);
      }
    } catch (NativeScriptException&) {
      unbind(self);
      if (initRaised) {
        if (construction != nullptr) {
          construction->initRan = true;
        }
      } else if (construction == nullptr) {
        // Never initialized. A hook gives back its caller's allocation itself.
        [self release];
      }
      throw;
    }
    if (construction != nullptr) {
      construction->initRan = true;
    }
  }

  if (result == nil) {
    unbind(self);
    std::string message =
        std::string("The initializer of ") + class_getName(klass) + " returned nil.";
    Local<Value> error = Exception::Error(tns::ToV8String(isolate, message));
    if (construction != nullptr) {
      construction->nilError.Reset(isolate, error);
    }
    throw NativeScriptException(isolate, error, message);
  }

  if (result != self) {
    cache->Instances.erase(self);
    auto existing = ArgConverter::FindCachedInstance(isolate, cache, result);
    if (existing != nullptr) {
      // An initializer that answered with an already wrapped object (a singleton, a cached
      // instance): that object is the result of super(...).
      tns::SetValue(isolate, thiz, nullptr);
      delete wrapper;
      if (construction != nullptr) {
        construction->result = result;
      } else {
        [result release];
      }
      info.GetReturnValue().Set(existing->Get(isolate));
      return;
    }
    delete wrapper;
    wrapper = new ObjCDataWrapper(result);
    Local<Object> resultThis = ArgConverter::ThisForCanaryKind(context, info, thiz, result, &kind);
    if (resultThis != thiz) {
      tns::SetValue(isolate, thiz, nullptr);
      thiz = resultThis;
      poThiz = ObjectManager::Register(context, thiz);
    }
    tns::SetValue(isolate, thiz, wrapper);
    cache->Instances.emplace(result, poThiz);
  }

  if (construction != nullptr) {
    // The Instances entry needs its own reference; the caller keeps the one the initializer
    // returned (or, when adopting, the one it already held).
    [result retain];
    construction->result = result;
  }

  // An initializer can answer with an existing object whose release is still waiting (see
  // ArgConverter::CreateJsWrapper); the entry already holds a reference of its own.
  if (ObjectManager::TakeDeferredRelease(isolate, result)) {
    [result release];
    // Only releases of objects that first reached JS on the runtime's thread are ever queued.
    wrapper->SetBornOnRuntimeThread();
  }
  // Native owners an adopted or substituted object already had are past the 1 -> 2 retain that
  // protects the wrapper.
  ObjectManager::ProtectIfNativelyRetained(isolate, result, wrapper);
  WrapperLifetime::Adopt(isolate, wrapper, poThiz, result, kind);
  ExternalMemory::ChargeEstimatedSize(isolate, thiz);

  // An adopted instance counts as constructed once its constructor returns
  // (TryAdoptNativeInstance).
  if (Class esClass = adopting ? nil : FindESClass(isolate, result)) {
    if (uint8_t* constructedFlag = ConstructedFlag(state, esClass, result)) {
      *constructedFlag = 1;
    }
  }
}

ClassBuilder::Adoption ClassBuilder::TryAdoptNativeInstance(Local<Context> context, id target,
                                                            Local<Value>& result) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  // Runs for every object's first wrap; set lookups keep that path flat.
  Class klass = FindESClass(isolate, target);
  if (klass == nil || IsUnderInit(target)) {
    return Adoption::kNotApplicable;
  }
  for (NativeConstruction* construction : nativeConstructions) {
    if (construction->self == target) {
      return Adoption::kNotApplicable;
    }
  }

  ESClassState* state = Caches::StateFor<ESClassState>(isolate);
  if (state == nullptr) {
    return Adoption::kNotApplicable;
  }
  uint8_t* constructedFlag = ConstructedFlag(state, klass, target);
  if (constructedFlag != nullptr && *constructedFlag != 0) {
    return Adoption::kConstructed;
  }
  auto ctorIt = state->constructors.find(klass);
  if (ctorIt == state->constructors.end()) {
    return Adoption::kNotApplicable;
  }
  Local<v8::Function> ctor = ctorIt->second.Get(isolate);

  Local<Object> info = NewInitializerInfo(context, state, nullptr, {});
  Local<Object> options = Object::New(isolate);
  tns::Assert(
      options->CreateDataProperty(context, InitializerNativeSymbol(isolate), info).FromMaybe(false),
      isolate);

  NativeConstruction construction{target, klass, nullptr, nullptr, nullptr, info, Local<Value>()};
  bool threw = false;
  {
    // Runs wherever an object first crosses into JS, including inside callbacks from native
    // code, where nothing could catch a rethrow: a failing constructor is reported instead.
    TryCatch tc(isolate);
    NativeConstructionScope scope(&construction);
    Local<Value> optionsValue = options;
    Local<Value> instance;
    if (!ctor->CallAsConstructor(context, 1, &optionsValue).ToLocal(&instance)) {
      threw = true;
      if (tc.HasCaught()) {
        NativeScriptException::ReportToJsHandlersAndLog(isolate, tc.Exception(), tc.Message());
        tc.Reset();
      }
    }
  }

  if (!construction.consumed && !threw) {
    Local<Value> error = Exception::Error(tns::ToV8String(
        isolate, std::string("The constructor of ") + class_getName(klass) +
                     " finished without calling super(...), so the instance Objective-C "
                     "created reaches JS unconstructed."));
    NativeScriptException::ReportToJsHandlersAndLog(isolate, error,
                                                    Exception::CreateMessage(isolate, error));
    return Adoption::kNotApplicable;
  }
  auto cached = ArgConverter::FindCachedInstance(isolate, Caches::Get(isolate), target);
  if (cached == nullptr) {
    return Adoption::kNotApplicable;
  }
  result = cached->Get(isolate);
  if (constructedFlag != nullptr && !threw) {
    *constructedFlag = 1;
  }
  return Adoption::kAdopted;
}

void ClassBuilder::RegisterInitializerSymbols(Local<Context> context, Local<Object> interop) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> initializer = Object::New(isolate);
  bool success =
      initializer->Set(context, tns::ToV8String(isolate, "args"), InitializerArgsSymbol(isolate))
          .FromMaybe(false) &&
      initializer
          ->Set(context, tns::ToV8String(isolate, "native"), InitializerNativeSymbol(isolate))
          .FromMaybe(false) &&
      initializer->SetIntegrityLevel(context, IntegrityLevel::kFrozen).FromMaybe(false) &&
      interop->Set(context, tns::ToV8String(isolate, "initializer"), initializer).FromMaybe(false);
  tns::Assert(success, isolate);
}

// Initializers the metadata lists for nativeBase's chain that nativeBase actually implements;
// optional protocol initializers it does not implement must not start answering
// respondsToSelector: on a subclass. Variadic ones cannot be forwarded by a fixed-signature
// hook.
static std::vector<const MethodMeta*> HookableInitializers(Isolate* isolate, Class nativeBase) {
  std::vector<const MethodMeta*> result;
  const Meta* meta = ArgConverter::FindMeta(nativeBase);
  if (meta == nullptr || meta->type() != MetaType::Interface) {
    return result;
  }
  auto cache = Caches::Get(isolate);
  std::set<SEL> seen;
  for (const InterfaceMeta* interfaceMeta = static_cast<const InterfaceMeta*>(meta);
       interfaceMeta != nullptr; interfaceMeta = interfaceMeta->baseMeta()) {
    for (const MethodMeta* initializer : ArgConverter::GetInitializers(
             cache.get(), objc_getClass(interfaceMeta->name()), interfaceMeta)) {
      SEL selector = initializer->selector();
      if (initializer->isVariadic() || !seen.insert(selector).second ||
          class_getInstanceMethod(nativeBase, selector) == nullptr) {
        continue;
      }
      result.push_back(initializer);
    }
  }
  return result;
}

void ClassBuilder::InstallInitializerHooks(Isolate* isolate, Class extendedClass) {
  Class nativeBase = class_getSuperclass(extendedClass);
  for (const MethodMeta* initializer : HookableInitializers(isolate, nativeBase)) {
    SEL selector = initializer->selector();
    InitializerHook* hook = new InitializerHook(isolate, initializer, extendedClass);
    IMP imp =
        Interop::CreateMethod(2, initializer->encodings()->count - 1,
                              initializer->encodings()->first(), InitializerHookCallback, hook);
    // The implemented method's own type string: exact for every signature, where one
    // rebuilt from metadata cannot express all of them.
    Method method = class_getInstanceMethod(nativeBase, selector);
    class_addMethod(extendedClass, selector, imp, method_getTypeEncoding(method));
  }
}

// The constructor runs for every initializer, so a JS method of the same name would replace the
// hook that runs it, and so would one exposed under the initializer's selector.
static void ThrowIfOverridesInitializer(Local<Context> context, Class nativeBase,
                                        Local<Object> implementationObject,
                                        const std::string& className) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  for (const MethodMeta* initializer : HookableInitializers(isolate, nativeBase)) {
    std::string selector = initializer->selectorAsString();
    for (const std::string& name : {std::string(initializer->jsName()), selector}) {
      bool own = false;
      if (!implementationObject->HasOwnProperty(context, tns::ToV8String(isolate, name)).To(&own) ||
          !own) {
        continue;
      }
      throw NativeScriptException(
          "Class " + className + " defines " + name + "(), which overrides the initializer " +
          selector +
          ". A class extending a native type runs its constructor for every initializer: move "
          "this logic to the constructor, and choose the super initializer with "
          "super({ [interop.initializer.args]: { ... } }).");
    }
  }
}

void ClassBuilder::ExposeDynamicMembers(v8::Local<v8::Context> context, Class extendedClass,
                                        Local<Object> implementationObject,
                                        Local<Object> nativeSignature) {
  Isolate* isolate = v8::Isolate::GetCurrent();

  Local<Value> exposedMethods;
  bool success = nativeSignature->Get(context, tns::ToV8String(isolate, "exposedMethods"))
                     .ToLocal(&exposedMethods);
  tns::Assert(success, isolate);

  Local<Value> exposedProtocols;
  success = nativeSignature->Get(context, tns::ToV8String(isolate, "protocols"))
                .ToLocal(&exposedProtocols);
  tns::Assert(success, isolate);

  ClassBuilder::ExposeDynamicMethods(context, extendedClass, exposedMethods, exposedProtocols,
                                     implementationObject);
}

std::string ClassBuilder::GetTypeEncoding(const TypeEncoding* typeEncoding, bool* encodable,
                                          bool expandStructures, bool expandPointedToStructures) {
  BinaryTypeEncodingType type = typeEncoding->type;
  switch (type) {
    case BinaryTypeEncodingType::VoidEncoding: {
      return @encode(void);
    }
    case BinaryTypeEncodingType::BoolEncoding: {
      return @encode(bool);
    }
    case BinaryTypeEncodingType::UnicharEncoding:
    case BinaryTypeEncodingType::UShortEncoding: {
      return @encode(ushort);
    }
    case BinaryTypeEncodingType::ShortEncoding: {
      return @encode(short);
    }
    case BinaryTypeEncodingType::UIntEncoding: {
      return @encode(uint);
    }
    case BinaryTypeEncodingType::IntEncoding: {
      return @encode(int);
    }
#if defined(__LP64__)
    case BinaryTypeEncodingType::ULongEncoding: {
      return @encode(uint64_t);
    }
    case BinaryTypeEncodingType::LongEncoding: {
      return @encode(int64_t);
    }
#else
    case BinaryTypeEncodingType::ULongEncoding: {
      return @encode(uint32_t);
    }
    case BinaryTypeEncodingType::LongEncoding: {
      return @encode(int32_t);
    }
#endif
    case BinaryTypeEncodingType::ULongLongEncoding: {
      return @encode(unsigned long long);
    }
    case BinaryTypeEncodingType::LongLongEncoding: {
      return @encode(long long);
    }
    case BinaryTypeEncodingType::UCharEncoding: {
      return @encode(unsigned char);
    }
    case BinaryTypeEncodingType::CharEncoding: {
      return @encode(char);
    }
    case BinaryTypeEncodingType::FloatEncoding: {
      return @encode(float);
    }
    case BinaryTypeEncodingType::DoubleEncoding: {
      return @encode(double);
    }
    case BinaryTypeEncodingType::CStringEncoding: {
      return @encode(char*);
    }
    case BinaryTypeEncodingType::ClassEncoding: {
      return @encode(Class);
    }
    case BinaryTypeEncodingType::SelectorEncoding: {
      return @encode(SEL);
    }
    case BinaryTypeEncodingType::BlockEncoding: {
      return @encode(dispatch_block_t);
    }
    case BinaryTypeEncodingType::StructDeclarationReference: {
      const char* structName = typeEncoding->details.declarationReference.name.valuePtr();
      if (!expandStructures) {
        return std::string("{") + structName + "}";
      }
      const Meta* meta = ArgConverter::GetMeta(structName);
      if (encodable != nullptr && (meta == nullptr || meta->type() != MetaType::Struct)) {
        *encodable = false;
        return "";
      }
      tns::Assert(meta != nullptr && meta->type() == MetaType::Struct);
      const StructMeta* structMeta = static_cast<const StructMeta*>(meta);
      const TypeEncoding* fieldEncoding = structMeta->fieldsEncodings()->first();

      std::stringstream ss;
      ss << "{" << structName << "=";
      for (int i = 0; i < structMeta->fieldsCount(); i++) {
        ss << GetTypeEncoding(fieldEncoding, encodable, true, false);
        fieldEncoding = fieldEncoding->next();
      }
      ss << "}";
      return ss.str();
    }
    case BinaryTypeEncodingType::PointerEncoding: {
      std::stringstream ss;
      ss << "^";
      const TypeEncoding* innerType = typeEncoding->details.pointer.getInnerType();
      ss << GetTypeEncoding(innerType, encodable, expandPointedToStructures, false);
      return ss.str();
    }
    case BinaryTypeEncodingType::ConstantArrayEncoding: {
      const TypeEncoding* innerType = typeEncoding->details.constantArray.getInnerType();
      std::stringstream ss;
      ss << "[";
      ss << typeEncoding->details.constantArray.size
         << GetTypeEncoding(innerType, encodable, expandStructures, false);
      ss << "]";
      return ss.str();
    }
    case BinaryTypeEncodingType::IncompleteArrayEncoding: {
      const TypeEncoding* innerType = typeEncoding->details.incompleteArray.getInnerType();
      std::stringstream ss;
      ss << "^";
      ss << GetTypeEncoding(innerType, encodable, expandStructures, false);
      return ss.str();
    }
    case BinaryTypeEncodingType::FunctionPointerEncoding: {
      return "^?";
    }
    case BinaryTypeEncodingType::ProtocolEncoding:
    case BinaryTypeEncodingType::InterfaceDeclarationReference:
    case BinaryTypeEncodingType::InterfaceIndexReference:
    case BinaryTypeEncodingType::InstanceTypeEncoding:
    case BinaryTypeEncodingType::IdEncoding: {
      return "@";
    }

    default:
      // TODO: Handle the other possible types
      if (encodable != nullptr) {
        *encodable = false;
        return "";
      }
      tns::Assert(false);
      return "";
  }
}

std::string ClassBuilder::GetTypeEncoding(const TypeEncoding* typeEncoding, int argsCount,
                                          bool* encodable) {
  std::stringstream compilerEncoding;
  compilerEncoding << GetTypeEncoding(typeEncoding, encodable);
  compilerEncoding << "@:";  // id self, SEL _cmd

  for (int i = 0; i < argsCount; i++) {
    typeEncoding = typeEncoding->next();
    compilerEncoding << GetTypeEncoding(typeEncoding, encodable);
  }

  return compilerEncoding.str();
}

std::string ClassBuilder::GetAccessorTypeEncoding(const TypeEncoding* typeEncoding, int argsCount,
                                                  const char* fallback) {
  bool encodable = true;
  std::string encoding = GetTypeEncoding(typeEncoding, argsCount, &encodable);
  return encodable ? encoding : fallback;
}

BinaryTypeEncodingType ClassBuilder::GetTypeEncodingType(Isolate* isolate, Local<Value> value) {
  BinaryTypeEncodingType type = BinaryTypeEncodingType::VoidEncoding;
  tns::Assert(TryGetTypeEncodingType(isolate, value, &type), isolate);
  return type;
}

MaybeLocal<Object> ClassBuilder::ResolveExposedImplementations(Local<Context> context,
                                                               Class superclass,
                                                               Local<Value> exposedMethods,
                                                               Local<Object> implementationObject) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  // Without a prototype, a "__proto__" selector stays an own key and reads run no JS.
  Local<Object> result = Object::New(isolate, v8::Null(isolate), nullptr, nullptr, 0);
  bool inheritsJsClass = class_conformsToProtocol(superclass, @protocol(TNSDerivedClass));

  if (!exposedMethods.IsEmpty() && exposedMethods->IsObject()) {
    Local<v8::Array> names;
    if (!exposedMethods.As<Object>()->GetOwnPropertyNames(context).ToLocal(&names)) {
      return MaybeLocal<Object>();
    }
    for (uint32_t i = 0; i < names->Length(); i++) {
      Local<Value> name;
      if (!names->Get(context, i).ToLocal(&name)) {
        return MaybeLocal<Object>();
      }
      if (!name->IsName()) {
        continue;
      }
      Local<v8::Name> key = name.As<v8::Name>();
      bool own = !inheritsJsClass;
      if (!own && !implementationObject->HasOwnProperty(context, key).To(&own)) {
        return MaybeLocal<Object>();
      }
      // A subclass of a JS-defined class installs a selector it only inherits in JS when no
      // superclass implements it, and only a JS function: a native prototype's method would
      // call back into this selector.
      if (!own && class_respondsToSelector(
                      superclass, sel_registerName(tns::ToString(isolate, name).c_str()))) {
        continue;
      }
      Local<Value> method;
      if (!implementationObject->Get(context, key).ToLocal(&method)) {
        return MaybeLocal<Object>();
      }
      if (!own && (!method->IsFunction() ||
                   method.As<v8::Function>()->ScriptId() == UnboundScript::kNoScriptId)) {
        continue;
      }
      result->CreateDataProperty(context, key, method).FromMaybe(false);
    }
  }

  // An inherited iterator only when no superclass enumerates natively: NSArray's prototype
  // iterator, or a JS superclass's, already backs that enumeration.
  Local<v8::Symbol> iterator = Symbol::GetIterator(isolate);
  bool ownsIterator = false;
  if (!implementationObject->HasOwnProperty(context, iterator).To(&ownsIterator)) {
    return MaybeLocal<Object>();
  }
  bool inheritsEnumeration =
      class_respondsToSelector(superclass, @selector(countByEnumeratingWithState:objects:count:));
  if (ownsIterator || !inheritsEnumeration) {
    Local<Value> method;
    if (!implementationObject->Get(context, iterator).ToLocal(&method)) {
      return MaybeLocal<Object>();
    }
    result->CreateDataProperty(context, iterator, method).FromMaybe(false);
  }
  return result;
}

void ClassBuilder::ExposeDynamicMethods(Local<Context> context, Class extendedClass,
                                        Local<Value> exposedMethods, Local<Value> exposedProtocols,
                                        Local<Object> implementationObject,
                                        Local<Object> implementations) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  // A read that threw stays pending for the caller.
  if (implementations.IsEmpty() &&
      !ResolveExposedImplementations(context, class_getSuperclass(extendedClass), exposedMethods,
                                     implementationObject)
           .ToLocal(&implementations)) {
    return;
  }
  auto resolvedImplementation = [&](Local<v8::Name> key, Local<Value>& method) {
    bool found = false;
    return implementations->HasOwnProperty(context, key).To(&found) && found &&
           implementations->Get(context, key).ToLocal(&method);
  };
  // The methods native code calls: exposed ones, and those implementing a
  // native class's or protocol's method.
  std::vector<std::string> nativeCalled;
  // A subclass of a JS-defined class inherits its parent's implementations through the
  // Objective-C hierarchy; installing what it only inherits in JS would duplicate them.
  bool inheritsJsClass =
      class_conformsToProtocol(class_getSuperclass(extendedClass), @protocol(TNSDerivedClass));
  // What a subclass of a JS-defined class must install itself although it only inherits the JS
  // method: a selector it exposes, or a method of a protocol it adds, that no superclass
  // implements. Only a JS function: a native prototype's method would call back into this
  // selector.
  Class superclass = class_getSuperclass(extendedClass);
  auto inheritedImplementation = [&](Local<v8::Name> key, SEL selector) -> Local<v8::Function> {
    Local<Value> method;
    if (class_respondsToSelector(superclass, selector) ||
        !implementationObject->Get(context, key).ToLocal(&method) || !method->IsFunction() ||
        method.As<v8::Function>()->ScriptId() == UnboundScript::kNoScriptId) {
      return Local<v8::Function>();
    }
    return method.As<v8::Function>();
  };
  std::vector<const ProtocolMeta*> protocols;
  std::vector<const ProtocolMeta*> addedProtocols;
  if (!exposedProtocols.IsEmpty() && exposedProtocols->IsArray()) {
    Local<v8::Array> protocolsArray = exposedProtocols.As<v8::Array>();
    for (uint32_t i = 0; i < protocolsArray->Length(); i++) {
      Local<Value> element;
      bool success = protocolsArray->Get(context, i).ToLocal(&element);
      tns::Assert(success && !element.IsEmpty() && element->IsFunction(), isolate);

      Local<v8::Function> protoObj = element.As<v8::Function>();
      BaseDataWrapper* wrapper = tns::GetValue(isolate, protoObj);
      tns::Assert(wrapper && wrapper->Type() == WrapperType::ObjCProtocol, isolate);
      ObjCProtocolWrapper* protoWrapper = static_cast<ObjCProtocolWrapper*>(wrapper);
      Protocol* proto = protoWrapper->Proto();
      if (proto != nil && !class_conformsToProtocol(extendedClass, proto)) {
        class_addProtocol(extendedClass, proto);
        class_addProtocol(object_getClass(extendedClass), proto);
      }

      protocols.push_back(protoWrapper->ProtoMeta());
      if (inheritsJsClass && proto != nil && protoWrapper->ProtoMeta() != nullptr &&
          !class_conformsToProtocol(superclass, proto)) {
        addedProtocols.push_back(protoWrapper->ProtoMeta());
      }
    }
  }

  if (!exposedMethods.IsEmpty() && exposedMethods->IsObject()) {
    Local<v8::Array> methodNames;
    if (!exposedMethods.As<Object>()->GetOwnPropertyNames(context).ToLocal(&methodNames)) {
      tns::Assert(false, isolate);
    }

    for (int i = 0; i < methodNames->Length(); i++) {
      Local<Value> methodName;
      bool success = methodNames->Get(context, i).ToLocal(&methodName);
      tns::Assert(success, isolate);

      if (!methodName->IsName()) {
        continue;
      }

      Local<Value> method;
      if (!resolvedImplementation(methodName.As<v8::Name>(), method)) {
        continue;
      }

      Local<Value> methodSignature;
      success = exposedMethods.As<Object>()->Get(context, methodName).ToLocal(&methodSignature);
      tns::Assert(success && methodSignature->IsObject(), isolate);

      if (method.IsEmpty() || !method->IsFunction()) {
        Log(@"No implementation found for exposed method \"%s\"",
            tns::ToString(isolate, methodName).c_str());
        continue;
      }

      Local<Value> returnsVal;
      success = methodSignature.As<Object>()
                    ->Get(context, tns::ToV8String(isolate, "returns"))
                    .ToLocal(&returnsVal);
      tns::Assert(success, isolate);

      Local<Value> paramsVal;
      success = methodSignature.As<Object>()
                    ->Get(context, tns::ToV8String(isolate, "params"))
                    .ToLocal(&paramsVal);
      tns::Assert(success, isolate);

      if (returnsVal.IsEmpty() || !returnsVal->IsObject()) {
        // Incorrect exposedMethods definition: missing returns property
        tns::Assert(false, isolate);
      }

      int argsCount = 0;
      if (!paramsVal.IsEmpty() && paramsVal->IsArray()) {
        argsCount = paramsVal.As<v8::Array>()->Length();
      }

      BinaryTypeEncodingType returnType = GetTypeEncodingType(isolate, returnsVal);

      std::string methodNameStr = tns::ToString(isolate, methodName);
      SEL selector = sel_registerName(methodNameStr.c_str());
      nativeCalled.push_back(methodNameStr);

      // TODO: Investigate and maybe find a way to free this
      // Currently this is added to the meta cache by the Interop::CreateMethod
      // but when the isolate dies we might need to free it? Or maybe this is cached throughout all
      // isolates
      TypeEncoding* typeEncoding =
          reinterpret_cast<TypeEncoding*>(calloc((argsCount + 1), sizeof(TypeEncoding)));
      typeEncoding->type = returnType;

      if (!paramsVal.IsEmpty() && paramsVal->IsArray()) {
        Local<v8::Array> params = paramsVal.As<v8::Array>();
        TypeEncoding* next = typeEncoding;
        for (int i = 0; i < params->Length(); i++) {
          next = const_cast<TypeEncoding*>(next->next());
          Local<Value> param;
          success = params->Get(context, i).ToLocal(&param);
          tns::Assert(success, isolate);

          next->type = GetTypeEncodingType(isolate, param);
        }
      }

      std::shared_ptr<Persistent<Value>> poCallback =
          std::make_shared<Persistent<Value>>(isolate, method);
      MethodCallbackWrapper* userData = new MethodCallbackWrapper(
          isolate, poCallback, 2, argsCount, typeEncoding,
          ArgConverter::ReturnOwnership(selector, nullptr),
          Interop::ConsumedObjectArgumentIndex(selector, typeEncoding, argsCount));
      IMP methodBody =
          Interop::CreateMethod(2, argsCount, typeEncoding, ArgConverter::MethodCallback, userData);
      std::string typeInfo = GetTypeEncoding(typeEncoding, argsCount);
      IMP installed = WrapperLifetimeCanary::WrapDealloc(selector, methodBody);
      if (installed != methodBody) {
        // Replaces the canary dealloc hook the class already carries.
        class_replaceMethod(extendedClass, selector, installed, typeInfo.c_str());
      } else {
        tns::Assert(class_addMethod(extendedClass, selector, methodBody, typeInfo.c_str()),
                    isolate);
      }
    }
  }

  const Meta* m = ArgConverter::FindMeta(extendedClass);
  if (m == nullptr) {
    MetadataBuilder::GuardNativeCalledMethods(context, implementationObject, nativeCalled, false);
    return;
  }

  const BaseClassMeta* extendedClassMeta = static_cast<const BaseClassMeta*>(m);

  auto installMetaMethod = [&](const MethodMeta* methodMeta, Local<Value> method) {
    std::shared_ptr<Persistent<Value>> poCallback =
        std::make_shared<Persistent<Value>>(isolate, method);
    const TypeEncoding* typeEncoding = methodMeta->encodings()->first();
    uint8_t argsCount = methodMeta->encodings()->count - 1;
    SEL selector = methodMeta->selector();
    MethodCallbackWrapper* userData = new MethodCallbackWrapper(
        isolate, poCallback, 2, argsCount, typeEncoding,
        ArgConverter::ReturnOwnership(selector, methodMeta),
        Interop::ConsumedObjectArgumentIndex(selector, typeEncoding, argsCount));
    IMP methodBody =
        Interop::CreateMethod(2, argsCount, typeEncoding, ArgConverter::MethodCallback, userData);
    std::string typeInfo = GetTypeEncoding(typeEncoding, argsCount);
    class_replaceMethod(extendedClass, selector,
                        WrapperLifetimeCanary::WrapDealloc(selector, methodBody), typeInfo.c_str());
  };

  Local<v8::Array> propertyNames;

  Local<Value> symbolIterator;
  bool ownsIterator =
      implementationObject->HasOwnProperty(context, Symbol::GetIterator(isolate)).FromMaybe(false);
  resolvedImplementation(Symbol::GetIterator(isolate), symbolIterator);

  if (!symbolIterator.IsEmpty() && symbolIterator->IsFunction()) {
    Local<v8::Function> symbolIteratorFunc = symbolIterator.As<v8::Function>();

    class_addProtocol(extendedClass, @protocol(NSFastEnumeration));
    class_addProtocol(object_getClass(extendedClass), @protocol(NSFastEnumeration));

    Persistent<v8::Function>* poIteratorFunc =
        new Persistent<v8::Function>(isolate, symbolIteratorFunc);
    IMP imp = imp_implementationWithBlock(^NSUInteger(id self, NSFastEnumerationState* state,
                                                      __unsafe_unretained id buffer[],
                                                      NSUInteger length) {
      return tns::FastEnumerationAdapter(isolate, self, state, buffer, length, poIteratorFunc);
    });

    struct objc_method_description fastEnumerationMethodDescription = protocol_getMethodDescription(
        @protocol(NSFastEnumeration), @selector(countByEnumeratingWithState:objects:count:), YES,
        YES);
    tns::Assert(
        class_addMethod(extendedClass, @selector(countByEnumeratingWithState:objects:count:), imp,
                        fastEnumerationMethodDescription.types),
        isolate);
  }

  // Use ALL_PROPERTIES so that non-enumerable members are picked up too - methods and accessors
  // declared with ES class syntax are non-enumerable, unlike the plain object literals passed to
  // the legacy `.extend()` API.
  PropertyFilter propertyFilter =
      static_cast<PropertyFilter>(PropertyFilter::ALL_PROPERTIES | PropertyFilter::SKIP_SYMBOLS);
  tns::Assert(
      implementationObject->GetOwnPropertyNames(context, propertyFilter).ToLocal(&propertyNames),
      isolate);
  for (uint32_t i = 0; i < propertyNames->Length(); i++) {
    Local<Value> key;
    bool success = propertyNames->Get(context, i).ToLocal(&key);
    tns::Assert(success, isolate);
    if (!key->IsName()) {
      continue;
    }

    std::string methodName = tns::ToString(isolate, key);

    if (methodName == "constructor") {
      continue;
    }

    Local<Value> propertyDescriptor;
    tns::Assert(implementationObject->GetOwnPropertyDescriptor(context, key.As<v8::Name>())
                    .ToLocal(&propertyDescriptor),
                isolate);
    if (propertyDescriptor.IsEmpty() || propertyDescriptor->IsNullOrUndefined()) {
      continue;
    }

    Local<Value> getter;
    success = propertyDescriptor.As<Object>()
                  ->Get(context, tns::ToV8String(isolate, "get"))
                  .ToLocal(&getter);
    tns::Assert(success, isolate);

    Local<Value> setter;
    success = propertyDescriptor.As<Object>()
                  ->Get(context, tns::ToV8String(isolate, "set"))
                  .ToLocal(&setter);
    tns::Assert(success, isolate);

    Local<Value> method;
    if ((!getter.IsEmpty() || !setter.IsEmpty()) &&
        (getter->IsFunction() || setter->IsFunction())) {
      // A method an earlier pass over this prototype turned into an accessor
      // pair: +initialize also runs for a subclass that does not implement it.
      method = MetadataBuilder::GuardedNativeCalledMethod(context, getter);
      if (method.IsEmpty()) {
        std::vector<const PropertyMeta*> propertyMetas;
        VisitProperties(methodName, extendedClassMeta, propertyMetas, protocols);
        ExposeProperties(isolate, extendedClass, propertyMetas, getter, setter);
        continue;
      }
    } else {
      success = propertyDescriptor.As<Object>()
                    ->Get(context, tns::ToV8String(isolate, "value"))
                    .ToLocal(&method);
      tns::Assert(success, isolate);
    }

    if (method.IsEmpty() || !method->IsFunction()) {
      continue;
    }

    std::vector<const MethodMeta*> methodMetas;
    VisitMethods(extendedClass, methodName, extendedClassMeta, methodMetas, protocols);
    if (!methodMetas.empty()) {
      nativeCalled.push_back(methodName);
    }

    for (const MethodMeta* methodMeta : methodMetas) {
      installMetaMethod(methodMeta, method);
    }
  }

  // Methods of a protocol this class adds that only a JS-defined base implements, as an
  // ordinary method its native superclass never exposed.
  std::set<const ProtocolMeta*> visitedProtocols;
  std::function<void(const ProtocolMeta*)> installInherited = [&](const ProtocolMeta* meta) {
    if (!visitedProtocols.insert(meta).second) {
      return;
    }
    for (auto it = meta->instanceMethods->begin(); it != meta->instanceMethods->end(); it++) {
      const MethodMeta* methodMeta = (*it).valuePtr();
      Local<v8::String> key = tns::ToV8String(isolate, methodMeta->jsName());
      bool own = false;
      if (methodMeta->isInitializer() ||
          (implementationObject->HasOwnProperty(context, key).To(&own) && own) ||
          ImplementsItself(extendedClass, methodMeta->selector())) {
        continue;
      }
      Local<v8::Function> method = inheritedImplementation(key, methodMeta->selector());
      if (!method.IsEmpty()) {
        installMetaMethod(methodMeta, method);
      }
    }
    for (auto it = meta->protocols->begin(); it != meta->protocols->end(); it++) {
      const Meta* base = ArgConverter::GetMeta((*it).valuePtr());
      if (base != nullptr && base->type() == MetaType::ProtocolType) {
        installInherited(static_cast<const ProtocolMeta*>(base));
      }
    }
  };
  for (const ProtocolMeta* protocolMeta : addedProtocols) {
    installInherited(protocolMeta);
  }

  MetadataBuilder::GuardNativeCalledMethods(
      context, implementationObject, nativeCalled,
      ownsIterator && !symbolIterator.IsEmpty() && symbolIterator->IsFunction());
}

void ClassBuilder::VisitProperties(std::string propertyName, const BaseClassMeta* meta,
                                   std::vector<const PropertyMeta*>& propertyMetas,
                                   std::vector<const ProtocolMeta*> exposedProtocols) {
  for (auto it = meta->instanceProps->begin(); it != meta->instanceProps->end(); it++) {
    const PropertyMeta* propertyMeta = (*it).valuePtr();
    if (propertyMeta->jsName() == propertyName &&
        std::find(propertyMetas.begin(), propertyMetas.end(), propertyMeta) ==
            propertyMetas.end()) {
      propertyMetas.push_back(propertyMeta);
    }
  }

  for (auto protoIt = meta->protocols->begin(); protoIt != meta->protocols->end(); protoIt++) {
    const char* protocolName = (*protoIt).valuePtr();
    const Meta* m = ArgConverter::GetMeta(protocolName);
    if (!m) {
      continue;
    }
    const ProtocolMeta* protocolMeta = static_cast<const ProtocolMeta*>(m);
    VisitProperties(propertyName, protocolMeta, propertyMetas, exposedProtocols);
  }

  for (auto it = exposedProtocols.begin(); it != exposedProtocols.end(); it++) {
    const ProtocolMeta* protocolMeta = *it;
    VisitProperties(propertyName, protocolMeta, propertyMetas, std::vector<const ProtocolMeta*>());
  }

  if (meta->type() == MetaType::Interface) {
    const InterfaceMeta* interfaceMeta = static_cast<const InterfaceMeta*>(meta);
    const BaseClassMeta* baseMeta = interfaceMeta->baseMeta();
    if (baseMeta != nullptr) {
      VisitProperties(propertyName, baseMeta, propertyMetas, exposedProtocols);
    }
  }
}

void ClassBuilder::VisitMethods(Class extendedClass, std::string methodName,
                                const BaseClassMeta* meta,
                                std::vector<const MethodMeta*>& methodMetas,
                                std::vector<const ProtocolMeta*> exposedProtocols) {
  for (auto it = meta->instanceMethods->begin(); it != meta->instanceMethods->end(); it++) {
    const MethodMeta* methodMeta = (*it).valuePtr();
    if (methodMeta->jsName() == methodName) {
      if (std::find(methodMetas.begin(), methodMetas.end(), methodMeta) == methodMetas.end()) {
        methodMetas.push_back(methodMeta);
      }
    }
  }

  for (auto protoIt = meta->protocols->begin(); protoIt != meta->protocols->end(); protoIt++) {
    const char* protocolName = (*protoIt).valuePtr();
    const Meta* m = ArgConverter::GetMeta(protocolName);
    if (!m) {
      continue;
    }
    const ProtocolMeta* protocolMeta = static_cast<const ProtocolMeta*>(m);
    VisitMethods(extendedClass, methodName, protocolMeta, methodMetas, exposedProtocols);
  }

  for (auto it = exposedProtocols.begin(); it != exposedProtocols.end(); it++) {
    const ProtocolMeta* protocolMeta = *it;
    VisitMethods(extendedClass, methodName, protocolMeta, methodMetas,
                 std::vector<const ProtocolMeta*>());
  }

  if (meta->type() == MetaType::Interface) {
    const InterfaceMeta* interfaceMeta = static_cast<const InterfaceMeta*>(meta);
    const BaseClassMeta* baseMeta = interfaceMeta->baseMeta();
    if (baseMeta != nullptr) {
      VisitMethods(extendedClass, methodName, interfaceMeta->baseMeta(), methodMetas,
                   exposedProtocols);
    }
  }
}

// Reads the class's own method list: class_getInstanceMethod asks the class to
// resolve a selector nothing implements, which initializes a class that is
// still being built.
bool ClassBuilder::ImplementsItself(Class klass, SEL selector) {
  unsigned int count = 0;
  Method* methods = class_copyMethodList(klass, &count);
  bool found = false;
  for (unsigned int i = 0; i < count && !found; i++) {
    found = method_getName(methods[i]) == selector;
  }
  free(methods);
  return found;
}

void ClassBuilder::ExposeProperties(Isolate* isolate, Class extendedClass,
                                    std::vector<const PropertyMeta*> propertyMetas,
                                    Local<Value> getter, Local<Value> setter) {
  for (int j = 0; j < propertyMetas.size(); j++) {
    const PropertyMeta* propertyMeta = propertyMetas[j];
    std::string propertyName = propertyMeta->name();

    // An accessor the class already implements itself came from an earlier
    // metadata entry or exposedMethods; class_addMethod would refuse it.
    bool hasGetter = !getter.IsEmpty() && getter->IsFunction() && propertyMeta->hasGetter() &&
                     !ImplementsItself(extendedClass, propertyMeta->getter()->selector());
    bool hasSetter = !setter.IsEmpty() && setter->IsFunction() && propertyMeta->hasSetter() &&
                     !ImplementsItself(extendedClass, propertyMeta->setter()->selector());

    if (hasGetter) {
      std::shared_ptr<Persistent<v8::Function>> poGetterFunc =
          std::make_shared<Persistent<v8::Function>>(isolate, getter.As<v8::Function>());
      PropertyCallbackContext* userData =
          new PropertyCallbackContext(isolate, poGetterFunc, propertyMeta);

      FFIMethodCallback getterCallback = [](ffi_cif* cif, void* retValue, void** argValues,
                                            void* userData) {
        PropertyCallbackContext* context = static_cast<PropertyCallbackContext*>(userData);
        Isolate* isolate = context->isolateWrapper_.Isolate();
        // Scopes-before-@throw: a branded escape is captured and @thrown only
        // after every V8 scope in the inner block has destructed.
        NSException* __strong pendingThrow = nil;
        {
          // Validity is checked before and again after taking the Locker, for
          // the reasons given in ArgConverter::MethodCallback.
          IsolatePin pin = context->isolateWrapper_.Pin();
          if (!pin || !context->isolateWrapper_.IsAlive()) {
            memset(retValue, 0, cif->rtype->size);
            return;
          }
          v8::Locker locker(isolate);
          if (!context->isolateWrapper_.IsValid()) {
            memset(retValue, 0, cif->rtype->size);
            return;
          }
          Isolate::Scope isolate_scope(isolate);
          HandleScope handle_scope(isolate);
          Local<v8::Function> getterFunc = context->callback_->Get(isolate);
          Local<Value> res;

          Local<Context> v8Context = Caches::Get(isolate)->GetContext();
          Context::Scope context_scope(v8Context);
          NativeCallbackSelf receiver(v8Context, *static_cast<const id*>(argValues[0]));
          TryCatch tc(isolate);
          if (!getterFunc->Call(v8Context, receiver.Get(), 0, nullptr).ToLocal(&res)) {
            NSException* ex = ArgConverter::HandleBoundaryException(v8Context, tc);
            if (ex != nil) {
              pendingThrow = ex;
            }
            // Default getter result on a JS throw: zeroed return buffer.
            memset(retValue, 0, cif->rtype->size);
          } else {
            const MethodMeta* getterMeta = context->meta_->getter();
            const TypeEncoding* typeEncoding = getterMeta->encodings()->first();
            bool writtenUnowned =
                ArgConverter::SetValue(v8Context, retValue, cif->rtype->size, res, typeEncoding);
            ArgConverter::RetainOwnedResult(
                ArgConverter::ReturnOwnership(*static_cast<SEL*>(argValues[1]), getterMeta),
                argValues, retValue, writtenUnowned);
          }
        }
        if (pendingThrow != nil) {
          @throw pendingThrow;
        }
      };
      const TypeEncoding* typeEncoding = propertyMeta->getter()->encodings()->first();
      IMP impGetter = Interop::CreateMethod(2, 0, typeEncoding, getterCallback, userData);
      std::string types = GetAccessorTypeEncoding(typeEncoding, 0, "@@:");

      class_addMethod(extendedClass, propertyMeta->getter()->selector(), impGetter, types.c_str());
    }

    if (hasSetter) {
      std::shared_ptr<Persistent<v8::Function>> poSetterFunc =
          std::make_shared<Persistent<v8::Function>>(isolate, setter.As<v8::Function>());
      PropertyCallbackContext* userData =
          new PropertyCallbackContext(isolate, poSetterFunc, propertyMeta);

      FFIMethodCallback setterCallback = [](ffi_cif* cif, void* retValue, void** argValues,
                                            void* userData) {
        PropertyCallbackContext* context = static_cast<PropertyCallbackContext*>(userData);
        Isolate* isolate = context->isolateWrapper_.Isolate();
        NSException* __strong pendingThrow = nil;
        {
          IsolatePin pin = context->isolateWrapper_.Pin();
          if (!pin || !context->isolateWrapper_.IsAlive()) {
            return;
          }
          v8::Locker locker(isolate);
          if (!context->isolateWrapper_.IsValid()) {
            return;
          }
          Isolate::Scope isolate_scope(isolate);
          HandleScope handle_scope(isolate);
          Local<v8::Function> setterFunc = context->callback_->Get(isolate);
          Local<Value> res;

          Local<Context> v8Context = Caches::Get(isolate)->GetContext();
          Context::Scope context_scope(v8Context);
          NativeCallbackSelf receiver(v8Context, *static_cast<const id*>(argValues[0]));

          uint8_t* argBuffer = (uint8_t*)argValues[2];
          const TypeEncoding* typeEncoding = context->meta_->setter()->encodings()->first()->next();
          BaseCall call(argBuffer);
          Local<Value> jsWrapper = Interop::GetResult(v8Context, typeEncoding, &call, true);
          Local<Value> params[1] = {jsWrapper};

          TryCatch tc(isolate);
          if (!setterFunc->Call(v8Context, receiver.Get(), 1, params).ToLocal(&res)) {
            NSException* ex = ArgConverter::HandleBoundaryException(v8Context, tc);
            if (ex != nil) {
              pendingThrow = ex;
            }
            // Setter returns void; nothing to write on a JS throw.
          }
        }
        if (pendingThrow != nil) {
          @throw pendingThrow;
        }
      };

      const TypeEncoding* typeEncoding = propertyMeta->setter()->encodings()->first();
      IMP impSetter = Interop::CreateMethod(2, 1, typeEncoding, setterCallback, userData);
      std::string types = GetAccessorTypeEncoding(typeEncoding, 1, "v@:@");

      class_addMethod(extendedClass, propertyMeta->setter()->selector(), impSetter, types.c_str());
    }
  }
}

void ClassBuilder::SuperAccessorGetterCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  Local<Context> context = isolate->GetCurrentContext();
  // Copying the implementation object or the class prototype (Object.assign,
  // spread) reads `super` with a receiver that is no native instance: like the
  // other native accessors, it reads undefined.
  Local<Value> target = tns::UnwrapProxy(info.This());
  if (target.IsEmpty() || !target->IsObject() || target.As<Object>()->InternalFieldCount() < 1) {
    return;
  }
  // Field 0 holds the object that carries the wrapper, never another alias,
  // so resolving an alias takes one step.
  Local<Object> receiver = tns::SuperAliasReceiver(target.As<Object>());
  if (receiver.IsEmpty()) {
    receiver = target.As<Object>();
  }

  // Resolved from the class that owns this accessor, not from the receiver: an ES subclass of a
  // legacy class puts more prototypes between the instance and the implementation object.
  CacheItem* item = static_cast<CacheItem*>(
      info.Data().As<External>()->Value(v8::kExternalPointerTypeTagDefault));
  auto cache = Caches::Get(isolate);
  auto it = cache->ClassPrototypes.find(std::string_view(class_getName(item->data_)));
  if (it == cache->ClassPrototypes.end()) {
    return;
  }
  Local<Value> implementationObject = it->second->Get(isolate)->GetPrototype();
  if (!implementationObject->IsObject()) {
    return;
  }

  // An alias owns no wrapper, so it is not registered with ObjectManager.
  Local<Object> superValue = ArgConverter::NewEmptyInstance(context, cache->EmptyObjCtorFunc.get());
  superValue->SetPrototype(context, implementationObject.As<Object>()->GetPrototype()).ToChecked();
  superValue->SetInternalField(0, receiver);
  superValue->SetInternalField(1, tns::ToV8String(isolate, "super"));

  info.GetReturnValue().Set(superValue);
}

Class ClassBuilder::FindNativeClass(Class klass) {
  // Every native call on an extended instance asks this, and a class's superclass chain never
  // changes once registered, so the walk runs once per class. Per thread, so the hot path takes
  // no lock.
  thread_local robin_hood::unordered_map<Class, Class> nativeClasses;
  auto it = nativeClasses.find(klass);
  if (it != nativeClasses.end()) {
    return it->second;
  }
  // Walks the whole chain: key-value observing puts a subclass that does not
  // conform below the JS class, and class_conformsToProtocol does not look at
  // superclasses.
  Class native = klass;
  for (Class cls = klass; cls != nil; cls = class_getSuperclass(cls)) {
    if (class_conformsToProtocol(cls, @protocol(TNSDerivedClass))) {
      native = class_getSuperclass(cls);
    }
  }
  nativeClasses.emplace(klass, native);
  return native;
}

bool ClassBuilder::TracksNativeRetains(Isolate* isolate, Class klass) {
  RetainTrackedClasses* tracked = Caches::ExistingStateFor<RetainTrackedClasses>(isolate);
  if (tracked == nullptr || tracked->classes.empty()) {
    return false;
  }
  for (; klass != nil; klass = class_getSuperclass(klass)) {
    if (tracked->classes.count((__bridge void*)klass) != 0) {
      return true;
    }
  }
  return false;
}

IMP ClassBuilder::FindNotOverridenMethod(Class klass, SEL method) {
  return class_getMethodImplementation(FindNativeClass(klass), method);
}

std::atomic<unsigned long long> ClassBuilder::classNameCounter_{0};

}  // namespace tns
