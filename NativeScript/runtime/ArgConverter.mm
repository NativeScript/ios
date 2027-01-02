#include "ArgConverter.h"
#include <Foundation/Foundation.h>
#include <algorithm>
#include <optional>
#include <set>
#include <sstream>
#include "ClassBuilder.h"
#include "DictionaryAdapter.h"
#include "ExternalMemory.h"
#include "Helpers.h"
#include "Interop.h"
#include "NSExceptionSupport.h"
#include "NativeScriptException.h"
#include "ObjectManager.h"
#include "Runtime.h"
#include "WrapperLifetime.h"
#include "WrapperLifetimeCanary.h"

using namespace v8;
using namespace std;

namespace tns {

namespace {

// -allowsWeakReference answers NO once deallocation has begun, and for the
// rare classes that refuse weak references altogether. Runs before `obj` has
// a cached wrapper, so nothing here may be a message a JS class implements:
// it would re-enter MethodCallback for the same object.
bool IsDeallocating(id obj) {
  static SEL allowsWeakReference = sel_registerName("allowsWeakReference");
  Class nativeClass = ClassBuilder::FindNativeClass(object_getClass(obj));
  // class_getMethodImplementation answers the forwarding IMP for a selector
  // the class lacks.
  if (!class_respondsToSelector(nativeClass, allowsWeakReference)) {
    return false;
  }
  IMP imp = class_getMethodImplementation(nativeClass, allowsWeakReference);
  return !((BOOL (*)(id, SEL))imp)(obj, allowsWeakReference);
}

// Clang's method family rule: optional leading underscores, then the family
// name, then the end of the selector's first piece or anything but a
// lowercase letter.
bool InMethodFamily(SEL selector, const char* family) {
  const char* name = sel_getName(selector);
  while (*name == '_') {
    name++;
  }
  size_t length = strlen(family);
  return strncmp(name, family, length) == 0 && (name[length] < 'a' || name[length] > 'z');
}

bool IsKVOSubclassOf(Class klass, Class base) {
  static const char prefix[] = "NSKVONotifying_";
  return class_getSuperclass(klass) == base &&
         strncmp(class_getName(klass), prefix, sizeof(prefix) - 1) == 0;
}

// Whether a JS call of a native method on `target` runs the implementation of
// the native class below its JS classes instead of messaging the object, which
// would run a JS override again when that override is what makes the call.
bool CallsNativeBase(Isolate* isolate, id target, SEL selector) {
  Class targetClass = object_getClass(target);
  Class nativeClass = ClassBuilder::FindNativeClass(targetClass);
  if (nativeClass == targetClass) {
    return false;
  }
  auto cache = Caches::Get(isolate);
  auto isJsClass = [&cache](Class klass) {
    return cache->ClassPrototypes.find(std::string_view(class_getName(klass))) !=
           cache->ClassPrototypes.end();
  };
  if (isJsClass(targetClass)) {
    return true;
  }
  // An instance of a subclass made at run time, as key-value observing does.
  // That subclass has overrides of its own (the setters that notify), so the
  // object is still messaged unless the message would reach a JS override.
  for (Class klass = class_getSuperclass(targetClass); klass != nil && klass != nativeClass;
       klass = class_getSuperclass(klass)) {
    if (isJsClass(klass)) {
      return class_getMethodImplementation(klass, selector) !=
             class_getMethodImplementation(nativeClass, selector);
    }
  }
  return false;
}

// Canary mode: constructors of wrappers that carry the canary handlers, per
// CanaryKind (kNone has none).
struct CanaryWrapperConstructors {
  static constexpr size_t kKinds = 3;
  // The empty instance's, for canaries.
  std::unique_ptr<Persistent<v8::Function>> emptyInstance[kKinds];
  // Shaped like a native class constructor's instances, whose template is
  // configured for one kind only (WrapperLifetimeCanary::NativeInstancesKind).
  std::unique_ptr<Persistent<v8::Function>> constructedInstance[kKinds];
};

}  // namespace

NativeCallbackSelf::NativeCallbackSelf(Local<Context> context, id self)
    : isolate_(v8::Isolate::GetCurrent()) {
  auto cache = Caches::Get(isolate_);
  auto it = cache->Instances.find(self);
  if (it != cache->Instances.end() && it->second->IsEmpty()) {
    // A dead wrapper whose release is queued (WrapperLifetime): rebuild below.
    cache->Instances.erase(it);
    it = cache->Instances.end();
  }
  if (it != cache->Instances.end()) {
    receiver_ = it->second->Get(isolate_).As<Object>();
    WrapperLifetime::EscapeValue(isolate_, receiver_);
  } else {
    receiver_ = ArgConverter::WrapNativeCallbackSelf(context, self, &borrowed_);
  }
}

// The object is gone once the native call returns, so a borrowed receiver JS
// kept must read as released.
NativeCallbackSelf::~NativeCallbackSelf() {
  if (borrowed_ != nullptr && tns::GetValue(isolate_, receiver_) == borrowed_) {
    tns::MarkReleased(isolate_, receiver_, tns::ReleasedReason::kDeallocated);
    delete borrowed_;
  }
}

void ArgConverter::Init(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  auto cache = Caches::Get(isolate);
  cache->EmptyObjCtorFunc = std::make_unique<Persistent<v8::Function>>(
      isolate, ArgConverter::CreateEmptyInstanceFunction(context, CanaryKind::kNone));
  if (GetWrapperLifetimeMode() != WrapperLifetimeMode::kCanary) {
    return;
  }
  CanaryWrapperConstructors* canary = Caches::StateFor<CanaryWrapperConstructors>(isolate);
  if (canary == nullptr) {
    return;
  }
  for (CanaryKind kind : {CanaryKind::kPlain, CanaryKind::kExtended}) {
    size_t index = static_cast<size_t>(kind);
    canary->emptyInstance[index] = std::make_unique<Persistent<v8::Function>>(
        isolate, ArgConverter::CreateEmptyInstanceFunction(context, kind));
    Local<FunctionTemplate> constructedTemplate = FunctionTemplate::New(isolate);
    constructedTemplate->InstanceTemplate()->SetInternalFieldCount(1);
    WrapperLifetimeCanary::ConfigureInstanceTemplate(constructedTemplate->InstanceTemplate(), kind);
    Local<v8::Function> constructedFunc;
    tns::Assert(constructedTemplate->GetFunction(context).ToLocal(&constructedFunc), isolate);
    canary->constructedInstance[index] =
        std::make_unique<Persistent<v8::Function>>(isolate, constructedFunc);
  }
}

Persistent<v8::Function>* ArgConverter::EmptyInstanceFunction(Isolate* isolate, CanaryKind kind) {
  if (kind != CanaryKind::kNone) {
    CanaryWrapperConstructors* canary =
        Caches::ExistingStateFor<CanaryWrapperConstructors>(isolate);
    size_t index = static_cast<size_t>(kind);
    tns::Assert(canary != nullptr && canary->emptyInstance[index] != nullptr, isolate);
    return canary->emptyInstance[index].get();
  }
  return Caches::Get(isolate)->EmptyObjCtorFunc.get();
}

[[noreturn]] static void ThrowInvalidReceiver(Isolate* isolate, Class klass, const MethodMeta* meta,
                                              const std::string& receiverDescription) {
  const char* selectorStr = meta ? meta->selectorAsString() : "<unknown>";
  std::string jsNameStr = meta ? meta->jsName().str() : "<unknown>";
  const char* classNameStr = klass ? class_getName(klass) : "<unknown>";
  std::string message = std::string("Cannot call method '") + jsNameStr + "' on " +
                        receiverDescription + " (class: " + classNameStr +
                        ", selector: " + selectorStr + ").";
  throw NativeScriptException(isolate, v8::Exception::TypeError(tns::ToV8String(isolate, message)),
                              message);
}

Local<Value> ArgConverter::Invoke(Local<Context> context, Class klass, Local<Object> receiver,
                                  V8Args& args, const MethodMeta* meta, bool isMethodCallback) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  id target = nil;
  Class allocKlass = nil;
  bool instanceMethod = !receiver.IsEmpty();
  WrapperLifetime::DrainAtCallEntry(isolate);
  if (instanceMethod) {
    BaseDataWrapper* wrapper = tns::GetValue(isolate, receiver);
    WrapperLifetime::Escape(wrapper);

    if (wrapper == nullptr) {
      tns::ReleasedReason releasedReason = tns::GetReleasedReason(receiver);
      if (releasedReason != tns::ReleasedReason::kNone) {
        std::string jsNameStr = meta ? meta->jsName().str() : "<unknown>";
        tns::ThrowReleasedObject(isolate, releasedReason,
                                 std::string("method '") + jsNameStr + "' receiver");
      }
      ThrowInvalidReceiver(isolate, klass, meta,
                           receiver->InternalFieldCount() > 0
                               ? "a receiver that has no native object"
                               : "a receiver that is not a native object");
    }

    if (wrapper->Type() == WrapperType::ObjCAllocObject) {
      ObjCAllocDataWrapper* allocWrapper = static_cast<ObjCAllocDataWrapper*>(wrapper);
      allocKlass = allocWrapper->Klass();
    } else if (wrapper->Type() == WrapperType::ObjCObject) {
      ObjCDataWrapper* objcWrapper = static_cast<ObjCDataWrapper*>(wrapper);
      target = objcWrapper->Data();
      if (target == nil && objcWrapper->IsAdapterClaim()) {
        std::string jsNameStr = meta ? meta->jsName().str() : "<unknown>";
        tns::ThrowReleasedObject(isolate, tns::ReleasedReason::kNone,
                                 std::string("method '") + jsNameStr + "' receiver");
      }
    } else {
      ThrowInvalidReceiver(isolate, klass, meta,
                           "a receiver that is not a native object instance (wrapper type " +
                               std::to_string((int)wrapper->Type()) + ")");
    }
  }

  if (args.Length() != meta->encodings().count - 1) {
    // Arguments number mismatch -> search for a possible method overload in the class hierarchy
    std::string methodName = meta->jsName().str();
    std::string className = class_getName(klass);
    MemberType type = instanceMethod ? MemberType::InstanceMethod : MemberType::StaticMethod;
    std::vector<const MethodMeta*> overloads;
    ArgConverter::FindMethodOverloads(klass, methodName, type, overloads);
    if (overloads.size() > 0) {
      for (auto it = overloads.begin(); it != overloads.end(); it++) {
        const MethodMeta* methodMeta = (*it);
        if (args.Length() == methodMeta->encodings().count - 1) {
          meta = methodMeta;
          break;
        }
      }
    }
  }

  int argsCount = meta->encodings().count - 1;
  if ((!meta->hasErrorOutParameter() && args.Length() != argsCount) ||
      (meta->hasErrorOutParameter() && args.Length() != argsCount &&
       args.Length() != argsCount - 1)) {
    std::ostringstream errorStream;
    errorStream << "Actual arguments count: \"" << argsCount << ". Expected: \"" << args.Length()
                << "\".";
    std::string errorMessage = errorStream.str();
    throw NativeScriptException(errorMessage);
  }

  bool callSuper =
      isMethodCallback && target != nil && CallsNativeBase(isolate, target, meta->selector());

  if (allocKlass != nil) {
    // The +1 belongs to the initializer invoked below, which consumes it. If
    // converting the arguments throws, CallFunction releases it instead.
    target = [allocKlass alloc];
  }

  ObjCMethodCall methodCall(context, meta, target, klass, args, callSuper, allocKlass != nil);
  return Interop::CallFunction(methodCall);
}

Local<Value> ArgConverter::ConvertArgument(Local<Context> context, BaseDataWrapper* wrapper,
                                           const std::vector<std::string>& additionalProtocols) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  if (wrapper == nullptr) {
    return Null(isolate);
  }

  Local<Value> result = CreateJsWrapper(context, wrapper, Local<Object>(), additionalProtocols);
  return result;
}

Local<Private> ArgConverter::GetEscapeExceptionBrand(Isolate* isolate) {
  auto cache = Caches::Get(isolate);
  // Caches::Get never returns null — after isolate removal it returns a dummy
  // cache, which reads as tearing down — so the flag is the real liveness check
  // before touching V8 state.
  if (cache == nullptr || cache->IsTearingDown()) {
    return Local<Private>();
  }
  if (cache->EscapeExceptionBrand == nullptr) {
    Local<Private> brand =
        Private::New(isolate, tns::ToV8String(isolate, "interop.escapeException"));
    cache->EscapeExceptionBrand = std::make_unique<Persistent<Private>>(isolate, brand);
  }
  return cache->EscapeExceptionBrand->Get(isolate);
}

// Builds the combined JS stack string attached to an escaped exception via the
// associated object: the origin (propagation) stack of the wrapping error and
// the escape-site stack, each under a labeled section. Empty or duplicate
// sections are omitted; returns nil when nothing is available.
static NSString* BuildCombinedJSStack(const std::string& origin, const std::string& escape) {
  NSMutableArray<NSString*>* parts = [NSMutableArray array];
  if (!origin.empty()) {
    [parts addObject:[NSString stringWithFormat:@"JS stack:\n%@", tns::ToNSString(origin)]];
  }
  if (!escape.empty() && escape != origin) {
    [parts addObject:[NSString stringWithFormat:@"Escaped at:\n%@", tns::ToNSString(escape)]];
  }
  if (parts.count == 0) {
    return nil;
  }
  return [parts componentsJoinedByString:@"\n\n"];
}

id ArgConverter::ExtractEscapedException(Local<Context> context, Local<Value> value) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  if (value.IsEmpty() || !value->IsObject()) {
    return nil;
  }
  Local<Private> brand = GetEscapeExceptionBrand(isolate);
  if (brand.IsEmpty()) {
    return nil;
  }
  Local<Object> obj = value.As<Object>();
  Maybe<bool> hasBrand = obj->HasPrivate(context, brand);
  if (hasBrand.IsNothing() || !hasBrand.FromJust()) {
    return nil;
  }
  Local<Value> payloadVal;
  if (!obj->GetPrivate(context, brand).ToLocal(&payloadVal) || !payloadVal->IsObject()) {
    return nil;
  }
  Local<Object> payload = payloadVal.As<Object>();

  auto readString = [&](const char* key, const std::string& fallback) -> std::string {
    Local<Value> v;
    if (payload->Get(context, tns::ToV8String(isolate, key)).ToLocal(&v) && !v.IsEmpty() &&
        v->IsString()) {
      return tns::ToString(isolate, v);
    }
    return fallback;
  };

  // The escape-site stack always travels with the payload; the origin stack is
  // the wrapping error's own `.stack`, carried when present.
  std::string escapeStack = readString("escapeStack", "");

  // Original NSException carried through unchanged when present.
  Local<Value> nativeExc;
  if (payload->Get(context, tns::ToV8String(isolate, "nativeException")).ToLocal(&nativeExc) &&
      nativeExc->IsObject()) {
    BaseDataWrapper* wrapper = tns::GetValue(isolate, nativeExc);
    if (wrapper != nullptr && wrapper->Type() == WrapperType::ObjCObject) {
      id data = static_cast<ObjCDataWrapper*>(wrapper)->Data();
      if ([data isKindOfClass:[NSException class]]) {
        // Attach the JS stack WITHOUT mutating the original exception's identity
        // or userInfo — the round-trip contract requires the very same object to
        // reach the native @catch. The category accessor surfaces it uniformly.
        std::string originStack = readString("stack", "");
        NSString* combined = BuildCombinedJSStack(originStack, escapeStack);
        if (combined != nil) {
          tns::SetJSStackOnException((NSException*)data, combined);
        }
        return (NSException*)data;
      }
    }
  }

  // Otherwise synthesize an NSException from the branded name/message/stack.
  std::string name = readString("name", "NativeScriptException");
  std::string message = readString("message", "");
  std::string stack = readString("stack", "");

  NSString* reasonText = tns::ToNSString(message);
  if (!stack.empty()) {
    // Put the JS stack in the reason too so it shows up in native crash logs.
    reasonText = [reasonText stringByAppendingFormat:@"\n%@", tns::ToNSString(stack)];
  }
  NSMutableDictionary* userInfo = [NSMutableDictionary dictionary];
  if (!stack.empty()) {
    userInfo[TNSJavaScriptStackTraceKey] = tns::ToNSString(stack);
  }
  // Carry the escape-site stack separately only when it adds information beyond
  // the origin stack.
  if (!escapeStack.empty() && escapeStack != stack) {
    userInfo[TNSJavaScriptEscapeStackTraceKey] = tns::ToNSString(escapeStack);
  }
  NSException* synthesized = [NSException exceptionWithName:tns::ToNSString(name)
                                                     reason:reasonText
                                                   userInfo:userInfo.count ? userInfo : nil];
  // Attach the combined stack via associated object so the category accessor is
  // uniform across synthesized and rethrown-original exceptions.
  NSString* combined = BuildCombinedJSStack(stack, escapeStack);
  if (combined != nil) {
    tns::SetJSStackOnException(synthesized, combined);
  }
  return synthesized;
}

id ArgConverter::HandleBoundaryException(Local<Context> context, TryCatch& tc) {
  if (!tc.HasCaught()) {
    return nil;
  }
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Value> exception = tc.Exception();

  id escaped = ExtractEscapedException(context, exception);
  if (escaped != nil) {
    // Branded escape: convert to an ObjC throw. Clear the V8 exception; the
    // caller @throws this AFTER closing all V8 scopes.
    tc.Reset();
    return escaped;
  }

  // Unbranded: report exactly once through the uncaught path (error-event
  // dispatch + shims + log; honors uncaughtErrorPolicy). This is the
  // path for the Assert-hardened sites that today never reach the message
  // listener at all.
  Local<v8::Message> message = tc.Message();
  NativeScriptException::ReportToJsHandlersAndLog(isolate, exception, message);
  tc.Reset();

  // uncaughtErrorPolicy "throw": the report above runs synchronously here (still
  // under the boundary's live V8 scopes). Under the "throw" policy it deposited
  // the NSException into the per-isolate slot; claim it and hand it back so the
  // caller @throws it AFTER closing every V8 scope (same scopes-before-@throw
  // discipline as a branded escape) — a native @try/@catch around the boundary
  // then catches it, matching Android. Under the default "report" policy nothing
  // is deposited and this is nil.
  id policyThrow = NativeScriptException::ClaimPendingPolicyThrow(isolate);
  if (policyThrow != nil) {
    return policyThrow;
  }
  return nil;
}

void ArgConverter::MethodCallback(ffi_cif* cif, void* retValue, void** argValues, void* userData) {
  MethodCallbackWrapper* data = static_cast<MethodCallbackWrapper*>(userData);
  // Owned by this call, which gives it up on every path unless it answers it.
  id consumedArgument =
      data->consumedArgumentIndex_ < 0
          ? nil
          : *static_cast<id*>(argValues[data->initialParamIndex_ + data->consumedArgumentIndex_]);

  Isolate* isolate = data->isolateWrapper_.Isolate();

  // Declared before all V8 scopes: an ObjC exception must never unwind through a
  // live V8 scope (Locker/HandleScope/Context::Scope). A branded escape caught
  // below is captured here and @thrown only after the inner block closes every
  // V8 scope.
  NSException* __strong pendingThrow = nil;

  {
    // Outlives the Locker: a runtime torn down while this thread waits for the
    // lock cannot dispose the isolate before the wait is over. Free when this
    // thread has already entered the isolate.
    IsolatePin pin = data->isolateWrapper_.Pin();
    if (!pin || !data->isolateWrapper_.IsAlive()) {
      memset(retValue, 0, cif->rtype->size);
      [consumedArgument release];
      return;
    }

    v8::Locker locker(isolate);
    // Checked again with the isolate locked: a runtime being destroyed holds
    // this lock while it removes its caches, so the check above can pass and
    // the lock then be granted only once the context is gone. ~Runtime drops
    // the isolate from the live registry before it takes the lock, which is
    // what makes this second look reliable.
    if (!data->isolateWrapper_.IsValid()) {
      memset(retValue, 0, cif->rtype->size);
      [consumedArgument release];
      return;
    }
    Isolate::Scope isolate_scope(isolate);
    HandleScope handle_scope(isolate);
    std::shared_ptr<Caches> cache = Caches::Get(isolate);

    Local<Context> context = cache->GetContext();
    Context::Scope context_scope(context);
    std::shared_ptr<Persistent<Value>> poCallback = data->callback_;

    bool hasErrorOutParameter = false;

    constexpr int kInlineArgs = 8;
    Local<Value> inlineArgs[kInlineArgs];
    std::vector<Local<Value>> heapArgs;
    Local<Value>* argv = inlineArgs;
    if (data->paramsCount_ > kInlineArgs) {
      heapArgs.resize(data->paramsCount_);
      argv = heapArgs.data();
    }
    int argc = 0;
    const TypeEncoding* typeEncoding = data->typeEncoding_;
    for (int i = 0; i < data->paramsCount_; i++) {
      typeEncoding = typeEncoding->next();
      if (i == data->paramsCount_ - 1 && ArgConverter::IsErrorOutParameter(typeEncoding)) {
        hasErrorOutParameter = true;
        // No need to provide the NSError** parameter to the javascript callback
        continue;
      }

      int argIndex = i + data->initialParamIndex_;

      uint8_t* argBuffer = (uint8_t*)argValues[argIndex];
      BaseCall call(argBuffer);
      Local<Value> jsWrapper = Interop::GetResult(context, typeEncoding, &call, true);

      argv[argc++] = jsWrapper.IsEmpty() ? v8::Undefined(isolate).As<Value>() : jsWrapper;
    }

    // Blocks and C function pointers have no receiver.
    std::optional<NativeCallbackSelf> receiver;
    if (data->initialParamIndex_ > 1) {
      receiver.emplace(context, *static_cast<const id*>(argValues[0]));
    }
    Local<Object> thiz = receiver ? receiver->Get() : context->Global();

    Local<Value> result;
    Local<v8::Function> callback = poCallback->Get(isolate).As<v8::Function>();

    bool success = false;
    if (hasErrorOutParameter) {
      // We don't want the global error handler (NativeScriptException::OnUncaughtError) to be
      // called for javascript exceptions occuring inside methods that have NSError* parameters.
      // Those js errors will be marshalled to NSError* and sent directly to the calling native
      // code. The v8::TryCatch statement prevents the global handler to be called.
      TryCatch tc(isolate);
      success = callback->Call(context, thiz, argc, argv).ToLocal(&result);
      if (!success && tc.HasCaught()) {
        // A branded escapeException follows the @throw path even here, taking
        // precedence over NSError-out marshaling.
        NSException* escaped = ExtractEscapedException(context, tc.Exception());
        if (escaped != nil) {
          pendingThrow = escaped;
        } else {
          Local<Value> exception = tc.Exception();
          std::string message = tns::ToString(isolate, exception);

          int errorParamIndex = data->initialParamIndex_ + data->paramsCount_ - 1;
          void* errorParam = argValues[errorParamIndex];
          NSError* __strong** outPtr = static_cast<NSError * __strong**>(errorParam);
          if (outPtr && *outPtr) {
            NSError* error =
                [NSError errorWithDomain:@"TNSErrorDomain"
                                    code:164
                                userInfo:@{@"TNSJavaScriptError" : tns::ToNSString(message)}];
            **static_cast<NSError * __strong**>(outPtr) = error;
          }
        }
      }
    } else {
      TryCatch tc(isolate);
      success = callback->Call(context, thiz, argc, argv).ToLocal(&result);
      if (!success && tc.HasCaught()) {
        NSException* escaped = ExtractEscapedException(context, tc.Exception());
        if (escaped != nil) {
          pendingThrow = escaped;
        } else {
          // Unbranded: re-throw so the pending exception surfaces to V8's message
          // listener exactly once (OnUncaughtError), preserving existing behavior.
          tc.ReThrow();
        }
      }
    }

    // uncaughtErrorPolicy "throw" boundary claim (best-effort). Unlike the
    // HandleBoundaryException sites (property accessors, DictionaryAdapter),
    // which report the throw SYNCHRONOUSLY within their own frame and can
    // therefore claim the deposit here, this path uses tc.ReThrow(): the
    // unbranded exception is surfaced to V8 as pending and only reported when it
    // reaches an uncaught V8 Invoke boundary UP THE STACK (or is caught in JS
    // first). Empirically (verified with instrumentation over the suite,
    // including a native-origin NSOperationQueue-invoked block) the message
    // listener does NOT run during `tc`'s teardown, so under the "throw" policy
    // nothing has been deposited by the time we reach this point and this claim
    // is a no-op — those errors are instead handled by the deferred clean-frame
    // fallback. The claim is kept as a defensive hook (harmless when the slot is
    // empty; identity-checked so it can never steal an unrelated deposit) and to
    // mirror the boundary discipline. Under the default "report" policy nothing
    // is ever deposited. The NSError-out branch neither reports nor deposits.
    // Skip when a branded escape already set pendingThrow.
    if (pendingThrow == nil) {
      pendingThrow = NativeScriptException::ClaimPendingPolicyThrow(isolate);
    }

    if (pendingThrow == nil) {
      if (!success) {
        memset(retValue, 0, cif->rtype->size);
      } else {
        bool writtenUnowned = ArgConverter::SetValue(context, retValue, cif->rtype->size, result,
                                                     data->typeEncoding_);
        ArgConverter::RetainOwnedResult(data->returnOwnership_, argValues, retValue, writtenUnowned,
                                        consumedArgument);
      }
    } else {
      memset(retValue, 0, cif->rtype->size);
    }

    // A wrapper JS made for the consumed argument holds a reference of its own.
    if (consumedArgument != nil && !(Interop::IsObjectEncoding(data->typeEncoding_) &&
                                     *static_cast<id*>(retValue) == consumedArgument)) {
      [consumedArgument release];
    }
  }  // all V8 scopes destruct here

  if (pendingThrow != nil) {
    @throw pendingThrow;
  }
}

// An owned result SetValue wrote at +0 gets a reference of its own, except a
// receiver answered in place of itself: that is the reference the caller
// passed in. The receiver is never released when another object is answered
// instead: a super initializer that substituted it already did, and nothing
// here can tell that case apart.
void ArgConverter::RetainOwnedResult(NativeReturnOwnership ownership, void** argValues,
                                     void* retValue, bool writtenUnowned, id consumedArgument) {
  if (ownership == NativeReturnOwnership::Unowned || !writtenUnowned) {
    return;
  }

  id returned = *static_cast<id*>(retValue);
  if (returned == nil || returned == consumedArgument ||
      (ownership == NativeReturnOwnership::ReplacesReceiver &&
       returned == *static_cast<id*>(argValues[0]))) {
    return;
  }

  [returned retain];
}

NativeReturnOwnership ArgConverter::ReturnOwnership(SEL selector, const MethodMeta* meta) {
  bool isInitializer = meta != nullptr ? meta->isInitializer() : InMethodFamily(selector, "init");
  if (Interop::ConsumesReceiver(selector, isInitializer)) {
    return NativeReturnOwnership::ReplacesReceiver;
  }

  bool owned = meta != nullptr
                   ? meta->ownsReturnedCocoaObject()
                   : InMethodFamily(selector, "copy") || InMethodFamily(selector, "mutableCopy") ||
                         InMethodFamily(selector, "new") || Interop::ReturnsRetained(selector);
  return owned ? NativeReturnOwnership::Owned : NativeReturnOwnership::Unowned;
}

bool ArgConverter::SetValue(Local<Context> context, void* retValue, size_t returnSize,
                            Local<Value> value, const TypeEncoding* typeEncoding) {
  if (typeEncoding->type == BinaryTypeEncodingType::VoidEncoding) {
    return false;
  }

  // Runs inside an ffi closure, where a C++ throw cannot propagate; a revoked
  // proxy returns nil. libffi sizes the return slot to at least ffi_arg even
  // for narrower types, and the full slot must be written.
  Local<Value> original = value;
  value = tns::UnwrapProxy(value);
  if (value.IsEmpty() || value->IsNullOrUndefined()) {
    memset(retValue, 0, std::max(returnSize, sizeof(ffi_arg)));
    return false;
  }

  Isolate* isolate = v8::Isolate::GetCurrent();

  // TODO: Refactor this to reuse some existing logic in Interop::SetFFIParams
  BinaryTypeEncodingType type = typeEncoding->type;

  if (tns::IsBool(value)) {
    bool boolValue = value.As<v8::Boolean>()->Value();
    *(ffi_arg*)retValue = (bool)boolValue;
    return false;
  } else if (tns::IsNumber(value)) {
    double numValue = tns::ToNumber(isolate, value);
    switch (type) {
      case BinaryTypeEncodingType::UShortEncoding: {
        *static_cast<unsigned short*>(retValue) = (unsigned short)numValue;
        return false;
      }
      case BinaryTypeEncodingType::ShortEncoding: {
        *static_cast<short*>(retValue) = (short)numValue;
        return false;
      }
      case BinaryTypeEncodingType::UIntEncoding: {
        *static_cast<unsigned int*>(retValue) = (unsigned int)numValue;
        return false;
      }
      case BinaryTypeEncodingType::IntEncoding: {
        *static_cast<int*>(retValue) = (int)numValue;
        return false;
      }
      case BinaryTypeEncodingType::ULongEncoding: {
        *static_cast<unsigned long*>(retValue) = (unsigned long)numValue;
        return false;
      }
      case BinaryTypeEncodingType::LongEncoding: {
        *static_cast<long*>(retValue) = (long)numValue;
        return false;
      }
      case BinaryTypeEncodingType::ULongLongEncoding: {
        *static_cast<unsigned long long*>(retValue) = (unsigned long long)numValue;
        return false;
      }
      case BinaryTypeEncodingType::LongLongEncoding: {
        *static_cast<long long*>(retValue) = (long long)numValue;
        return false;
      }
      case BinaryTypeEncodingType::FloatEncoding: {
        *static_cast<float*>(retValue) = (float)numValue;
        return false;
      }
      case BinaryTypeEncodingType::DoubleEncoding: {
        *static_cast<double*>(retValue) = numValue;
        return false;
      }
      default:
        return false;
    }
  } else if (value->IsString()) {
    if (type == BinaryTypeEncodingType::IdEncoding || typeEncoding->isInterfaceReference()) {
      id data = tns::ToNSString(isolate, value);
      // this feels wrong but follows the other CFBridgingRetain calls
      // and also solves a leak
      auto ref = CFBridgingRetain(data);
      *(CFTypeRef*)retValue = ref;
      CFRelease(ref);
      return true;
    }
  } else if (value->IsObject()) {
    if (typeEncoding->isInterfaceReference() ||
        type == BinaryTypeEncodingType::InstanceTypeEncoding ||
        type == BinaryTypeEncodingType::IdEncoding) {
      id data = nil;
      BaseDataWrapper* baseWrapper = tns::GetValueForMarshalling(isolate, value, &data);
      if (baseWrapper != nullptr && baseWrapper->Type() == WrapperType::ObjCObject) {
        WrapperLifetime::Escape(static_cast<ObjCDataWrapper*>(baseWrapper));
        memset(retValue, 0, sizeof(id));
        *static_cast<id __strong*>(retValue) = data;
        return true;
      } else {
        // Native code receives this value outside any JS frame, so a released
        // wrapper is reported (never thrown) and returned as nil.
        tns::ReleasedReason releasedReason = tns::GetReleasedReason(value);
        if (releasedReason != tns::ReleasedReason::kNone) {
          tns::ReportReleasedObject(isolate, value, releasedReason, "method return value", false);
          memset(retValue, 0, sizeof(id));
          return false;
        }
        id adapter = [[DictionaryAdapter alloc]
            initWithJSObject:tns::ProxyReadSource(original, value).As<Object>()
                     isolate:isolate];
        memset(retValue, 0, sizeof(id));
        *static_cast<id __strong*>(retValue) = adapter;
        // CFAutorelease(adapter);
        return false;
      }
    } else if (type == BinaryTypeEncodingType::StructDeclarationReference) {
      BaseDataWrapper* baseWrapper = tns::GetValue(isolate, value);
      if (baseWrapper == nullptr) {
        const StructInfo& structInfo = FFICall::GetStructInfo(typeEncoding);
        Interop::InitializeStruct(context, retValue, structInfo.Fields(), value);
        return false;
      } else if (baseWrapper->Type() == WrapperType::Struct) {
        StructWrapper* structWrapper = static_cast<StructWrapper*>(baseWrapper);
        size_t size = structWrapper->StructInfo().FFIType()->size;
        void* data = structWrapper->Data();
        memcpy(retValue, data, size);
        return false;
      }
    }
  }

  // TODO: Handle other return types, i.e. assign the retValue parameter from the v8 result
  tns::Assert(false, isolate);
  return false;
}

Local<Object> ArgConverter::ThisForCanaryKind(Local<Context> context,
                                              const FunctionCallbackInfo<Value>& info,
                                              Local<Object> thiz, id object, CanaryKind* kind) {
  CanaryKind objectKind = WrapperLifetimeCanary::KindOf(object);
  if (objectKind == CanaryKind::kNone || objectKind == *kind) {
    return thiz;
  }
  // A canary needs handlers `this` was built without: returning another
  // object makes it the result of `new`, and `this` after super().
  Isolate* isolate = v8::Isolate::GetCurrent();
  CanaryWrapperConstructors* canary = Caches::StateFor<CanaryWrapperConstructors>(isolate);
  size_t index = static_cast<size_t>(objectKind);
  tns::Assert(canary != nullptr && canary->constructedInstance[index] != nullptr, isolate);
  Local<Object> replacement = NewEmptyInstance(context, canary->constructedInstance[index].get());
  bool success;
  if (!replacement->SetPrototype(context, thiz->GetPrototype()).To(&success) || !success) {
    tns::Assert(false, isolate);
  }
  info.GetReturnValue().Set(replacement);
  *kind = objectKind;
  return replacement;
}

void ArgConverter::ConstructObject(Local<Context> context, const FunctionCallbackInfo<Value>& info,
                                   Class klass, const InterfaceMeta* interfaceMeta,
                                   CanaryKind thisKind, bool esDerivedNewTarget) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  tns::Assert(klass != nullptr, isolate);
  WrapperLifetime::DrainAtCallEntry(isolate);

  if (esDerivedNewTarget) {
    ClassBuilder::ConstructESObject(context, info, klass, thisKind);
    return;
  }

  id result = nil;
  // A Caches::Instances entry owns exactly one reference to the object it maps
  // (ObjectManager::DisposeValue gives it back, and ClassBuilder's swizzled
  // retain/release read a retainCount of 1 as "only the map holds this"), so
  // this function must hand the entry a +1 and no more. Tracks whether `result`
  // already carries one: the alloc/init paths do, a pointer handed in from JS
  // does not. Constructing from a pointer is non-consuming — interop.handleof
  // hands out a retain-neutral address, and a +1 reaches JS as an Unmanaged to
  // be claimed with takeRetainedValue — so that path takes its own reference.
  bool resultIsOwned = false;

  if (info.Length() == 1) {
    BaseDataWrapper* wrapper = tns::GetValue(isolate, info[0]);
    if (wrapper != nullptr && wrapper->Type() == WrapperType::Pointer) {
      PointerWrapper* pointerWrapper = static_cast<PointerWrapper*>(wrapper);
      result = (__bridge id)pointerWrapper->Data();
    }
  }

  if (result == nil && interfaceMeta == nullptr) {
    const Meta* meta = ArgConverter::FindMeta(klass);
    if (meta != nullptr && meta->type() == MetaType::Interface) {
      interfaceMeta = static_cast<const InterfaceMeta*>(meta);
    }
  }

  if (result == nil && interfaceMeta != nullptr && info.Length() > 0) {
    std::vector<Local<Value>> args;
    const MethodMeta* initializer =
        ArgConverter::FindInitializer(context, klass, interfaceMeta, info, args);
    result = [klass alloc];

    V8VectorArgs vectorArgs(args);
    result = Interop::CallInitializer(context, initializer, result, klass, vectorArgs);
    resultIsOwned = true;
  }

  if (result == nil) {
    result = [[klass alloc] init];
    resultIsOwned = true;
  }

  auto cache = Caches::Get(isolate);
  auto poInstance = ArgConverter::FindCachedInstance(isolate, cache, result);
  if (poInstance != nullptr) {
    // Read before the release below: when it drops a DictionaryAdapter's last
    // reference, the adapter's -dealloc resets this handle.
    Local<Value> cached = poInstance->Get(isolate);
    // An initializer that answered with an already wrapped object (a singleton,
    // a tagged pointer, a cached cluster instance) leaves us holding a +1 the
    // existing entry has no use for.
    if (Interop::ReleasesCachedOwnedReturn(resultIsOwned, OwnedReturnReceiver::AllocatedForCall)) {
      [result release];
    }
    info.GetReturnValue().Set(cached);
  } else {
    ObjCDataWrapper* wrapper = new ObjCDataWrapper(result);
    Local<Context> context = cache->GetContext();
    CanaryKind kind = thisKind;
    Local<Object> thiz = ThisForCanaryKind(context, info, info.This(), result, &kind);
    tns::SetValue(isolate, thiz, wrapper);
    std::shared_ptr<Persistent<Value>> poThiz = ObjectManager::Register(context, thiz);
    cache->Instances.emplace(result, poThiz);
    // An initializer can answer with an existing object whose release is still
    // waiting (see CreateJsWrapper).
    bool tookOver = ObjectManager::TakeDeferredRelease(isolate, result);
    if (tookOver && resultIsOwned) {
      [result release];
    } else if (!tookOver && !resultIsOwned) {
      [result retain];
    }
    if (tookOver) {
      // Only releases of objects that first reached JS on the runtime's
      // thread are ever queued.
      wrapper->SetBornOnRuntimeThread();
      ObjectManager::ProtectIfNativelyRetained(isolate, result, wrapper);
    }
    WrapperLifetime::Adopt(isolate, wrapper, poThiz, result, kind);
    ExternalMemory::ChargeEstimatedSize(isolate, thiz);
  }
}

const MethodMeta* ArgConverter::FindInitializer(Local<Context> context, Class klass,
                                                const InterfaceMeta* interfaceMeta,
                                                const FunctionCallbackInfo<Value>& info,
                                                std::vector<Local<Value>>& args) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  std::vector<const MethodMeta*> candidates;
  args = tns::ArgsToVector(info);
  std::vector<Local<Value>> initializerArgs;
  std::string constructorTokens;
  if (info.Length() == 1 && info[0]->IsObject() && tns::GetValue(isolate, info[0]) == nullptr) {
    Local<Value> initializer = tns::UnwrapProxyOrThrow(isolate, info[0]);
    initializerArgs = GetInitializerArgs(tns::ProxyReadSource(info[0], initializer).As<Object>(),
                                         constructorTokens);
  }

  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  bool found = false;
  do {
    std::vector<const MethodMeta*> initializers =
        ArgConverter::GetInitializers(cache.get(), klass, interfaceMeta);
    for (const MethodMeta* candidate : initializers) {
      if (constructorTokens != "") {
        const char* expectedTokens = candidate->constructorTokens();
        if (strcmp(expectedTokens, constructorTokens.c_str()) == 0) {
          candidates.clear();
          candidates.push_back(candidate);
          args = initializerArgs;
          found = true;
          break;
        }
      }

      if (ArgConverter::CanInvoke(context, candidate, info)) {
        candidates.push_back(candidate);
      }
    }

    if (found) {
      break;
    }

    interfaceMeta = interfaceMeta->baseMeta();
  } while (interfaceMeta);

  if (candidates.size() == 0) {
    throw NativeScriptException("No initializer found that matches constructor invocation.");
  } else if (candidates.size() > 1) {
    if (info.Length() == 0) {
      auto it = std::find_if(candidates.begin(), candidates.end(), [](const MethodMeta* c) -> bool {
        return strcmp(c->name(), "init") == 0;
      });
      if (it != candidates.end()) {
        return (*it);
      }
    }

    std::stringstream ss;
    ss << "More than one initializer found that matches constructor invocation:";
    for (int i = 0; i < candidates.size(); i++) {
      ss << " ";
      ss << candidates[i]->selectorAsString();
    }
    std::string errorMessage = ss.str();
    throw NativeScriptException(errorMessage);
  }

  return candidates[0];
}

bool ArgConverter::CanInvoke(Local<Context> context, const MethodMeta* candidate,
                             const FunctionCallbackInfo<Value>& info) {
  if (candidate->encodings().count - 1 != info.Length()) {
    return false;
  }

  if (info.Length() == 0) {
    return true;
  }

  const TypeEncoding* typeEncoding = candidate->encodings().first();
  for (int i = 0; i < info.Length(); i++) {
    typeEncoding = typeEncoding->next();
    Local<Value> arg = info[i];

    if (!CanInvoke(context, typeEncoding, arg)) {
      return false;
    }
  }

  return true;
}

bool ArgConverter::CanInvoke(Local<Context> context, const TypeEncoding* typeEncoding,
                             Local<Value> arg) {
  // A revoked proxy matches anything so marshalling reports it as such.
  arg = tns::UnwrapProxy(arg);
  if (arg.IsEmpty() || arg->IsNullOrUndefined()) {
    return true;
  }

  Isolate* isolate = v8::Isolate::GetCurrent();
  if (typeEncoding->isInterfaceReference()) {
    const char* name = typeEncoding->interfaceName();
    if (strcmp(name, "NSNumber") == 0 && tns::IsNumber(arg)) {
      return true;
    }

    if (strcmp(name, "NSString") == 0 && tns::IsString(arg)) {
      return true;
    }

    if (strcmp(name, "NSArray") == 0 && arg->IsArray()) {
      return true;
    }

    if (BaseDataWrapper* wrapper = tns::GetValue(isolate, arg)) {
      if (wrapper->Type() == WrapperType::ObjCObject) {
        ObjCDataWrapper* objcWrapper = static_cast<ObjCDataWrapper*>(wrapper);
        Class candidateClass = objc_getClass(name);
        if (candidateClass != nil && [objcWrapper->Data() isKindOfClass:candidateClass]) {
          return true;
        }
      }
    }
  }

  if (typeEncoding->type == BinaryTypeEncodingType::StructDeclarationReference) {
    return arg->IsObject();
  }

  if (tns::IsBool(arg)) {
    return typeEncoding->type == BinaryTypeEncodingType::BoolEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::IdEncoding;
  }

  if (tns::IsNumber(arg)) {
    return typeEncoding->type == BinaryTypeEncodingType::IdEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::UShortEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::ShortEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::UIntEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::IntEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::ULongEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::LongEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::ULongLongEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::LongLongEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::FloatEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::DoubleEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::UCharEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::CharEncoding;
  }

  if (tns::IsString(arg)) {
    return typeEncoding->type == BinaryTypeEncodingType::SelectorEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::UnicharEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::IdEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::CStringEncoding;
  }

  if (arg->IsFunction()) {
    return typeEncoding->type == BinaryTypeEncodingType::BlockEncoding ||
           typeEncoding->type == BinaryTypeEncodingType::ProtocolEncoding;
  }

  if (arg->IsArrayBuffer() || arg->IsArrayBufferView() || arg->IsSharedArrayBuffer()) {
    return typeEncoding->type == BinaryTypeEncodingType::IncompleteArrayEncoding;
  }

  return false;
}

std::vector<Local<Value>> ArgConverter::GetInitializerArgs(Local<Object> obj,
                                                           std::string& constructorTokens) {
  std::vector<Local<Value>> args;
  constructorTokens = "";
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Context> context = tns::GetCreationContextOrCurrent(isolate, obj);
  Local<v8::Array> properties;
  TryCatch tc(isolate);
  if (!obj->GetOwnPropertyNames(context).ToLocal(&properties)) {
    throw NativeScriptException(isolate, tc, "Cannot read initializer object");
  }
  std::stringstream ss;
  for (uint32_t i = 0; i < properties->Length(); i++) {
    Local<Value> propertyName;
    if (properties->Get(context, i).ToLocal(&propertyName)) {
      std::string name = tns::ToString(isolate, propertyName);
      ss << name << ":";
      Local<Value> propertyValue;
      if (!obj->Get(context, propertyName).ToLocal(&propertyValue)) {
        throw NativeScriptException(isolate, tc, "Cannot read initializer object");
      }
      args.push_back(propertyValue);
    }
  }
  constructorTokens = ss.str();

  return args;
}

Local<Value> ArgConverter::CreateJsWrapper(Local<Context> context, BaseDataWrapper* wrapper,
                                           Local<Object> receiver,
                                           const std::vector<std::string>& additionalProtocols) {
  Isolate* isolate = v8::Isolate::GetCurrent();

  if (wrapper == nullptr) {
    return Null(isolate);
  }

  // Struct objects come from Interop::StructToValue or a struct constructor,
  // never from here: their shape and lifetime are per struct type.
  tns::Assert(wrapper->Type() != WrapperType::Struct, isolate);

  if (wrapper->Type() == WrapperType::ObjCAllocObject) {
    ObjCAllocDataWrapper* allocDataWrapper = static_cast<ObjCAllocDataWrapper*>(wrapper);
    Class klass = allocDataWrapper->Klass();

    std::shared_ptr<Persistent<Value>> poValue = CreateEmptyObject(context, CanaryKind::kNone);
    receiver = poValue->Get(isolate).As<Object>();

    const Meta* meta = FindMeta(klass);
    if (meta != nullptr) {
      auto cache = Caches::Get(isolate);
      KnownUnknownClassPair pair(objc_getClass(meta->name()));
      std::vector<std::string> emptyProtocols;
      cache->ObjectCtorInitializer(context, static_cast<const BaseClassMeta*>(meta), pair,
                                   emptyProtocols);
      auto it = cache->Prototypes.find(meta);
      if (it != cache->Prototypes.end()) {
        Local<Value> prototype = it->second->Get(isolate);
        bool success;
        if (!receiver->SetPrototype(context, prototype).To(&success) || !success) {
          tns::Assert(false, isolate);
        }
      }
    }

    tns::SetValue(isolate, receiver, wrapper);

    return receiver;
  }

  id target = nil;
  const TypeEncoding* typeEncoding = nullptr;
  if (wrapper->Type() == WrapperType::ObjCObject) {
    ObjCDataWrapper* dataWrapper = static_cast<ObjCDataWrapper*>(wrapper);
    target = dataWrapper->Data();
    typeEncoding = dataWrapper->TypeEncoding();
  }

  if (target == nil) {
    return Null(isolate);
  }

  auto cache = Caches::Get(isolate);
  if (receiver.IsEmpty()) {
    auto it = cache->Instances.find(target);
    if (it != cache->Instances.end() && it->second->IsEmpty()) {
      // The wrapper died and its release is still queued (WrapperLifetime);
      // the queue entry keeps its own retain, so a new wrapper starts over.
      cache->Instances.erase(it);
      it = cache->Instances.end();
    }
    if (it != cache->Instances.end()) {
      receiver = it->second->Get(isolate).As<Object>();
      WrapperLifetime::EscapeValue(isolate, receiver);
    } else {
      Local<Value> adopted;
      ClassBuilder::Adoption adoption =
          ClassBuilder::TryAdoptNativeInstance(context, target, adopted);
      if (adoption == ClassBuilder::Adoption::kAdopted) {
        return adopted;
      }
      CanaryKind kind = WrapperLifetimeCanary::KindOf(target);
      std::shared_ptr<Persistent<Value>> poValue = CreateEmptyObject(context, kind);
      receiver = poValue->Get(isolate).As<Object>();
      tns::SetValue(isolate, receiver, wrapper);
      cache->Instances.emplace(target, poValue);
      // An extended class reads its retain count to decide whether native
      // code owns the object, so a pending release is taken over, not stacked.
      bool tookOver = ObjectManager::TakeDeferredRelease(isolate, target);
      if (!tookOver) {
        [target retain];
      }
      if (wrapper->Type() == WrapperType::ObjCObject &&
          (tookOver || adoption == ClassBuilder::Adoption::kConstructed)) {
        ObjCDataWrapper* objcWrapper = static_cast<ObjCDataWrapper*>(wrapper);
        if (tookOver) {
          objcWrapper->SetBornOnRuntimeThread();
        }
        // A rebuilt wrapper's object can have native owners past the 1 -> 2
        // retain that protects it.
        ObjectManager::ProtectIfNativelyRetained(isolate, target, objcWrapper);
      }
      if (wrapper->Type() == WrapperType::ObjCObject) {
        WrapperLifetime::Adopt(isolate, static_cast<ObjCDataWrapper*>(wrapper), poValue, target,
                               kind);
      }
    }
  } else {
    tns::SetValue(isolate, receiver, wrapper);
  }

  Class klass = [target class];
  const Meta* meta = FindMeta(klass, typeEncoding);
  if (meta != nullptr) {
    auto it = cache->ClassPrototypes.find(std::string_view(object_getClassName(target)));
    // A key-value observed object is an instance of a notifying subclass,
    // which has no prototype of its own.
    if (it == cache->ClassPrototypes.end() && IsKVOSubclassOf(object_getClass(target), klass)) {
      it = cache->ClassPrototypes.find(std::string_view(class_getName(klass)));
    }
    if (it != cache->ClassPrototypes.end()) {
      // for debugging rlv cell handling:
      // NSString* message = [NSString stringWithFormat:@"ArgConverter::CreateJsWrapper FindMeta:
      // class {%@}", NSStringFromClass(klass)]; Log(@"%@", message);
      Local<Value> prototype = it->second->Get(isolate);
      bool success;
      if (!receiver->SetPrototype(context, prototype).To(&success) || !success) {
        tns::Assert(false, isolate);
      }
    } else {
      Class knownClass = objc_getClass(meta->name());
      KnownUnknownClassPair pair(knownClass, klass);
      Local<FunctionTemplate> ctorFuncTemplate = cache->ObjectCtorInitializer(
          context, static_cast<const BaseClassMeta*>(meta), pair, additionalProtocols);
      Local<v8::Function> ctorFunc;
      bool success = ctorFuncTemplate->GetFunction(context).ToLocal(&ctorFunc);
      tns::Assert(success, isolate);

      Local<Value> prototypeValue;
      success =
          ctorFunc->Get(context, tns::ToV8String(isolate, "prototype")).ToLocal(&prototypeValue);
      tns::Assert(success, isolate);
      Local<Object> prototype = prototypeValue.As<Object>();

      if (!receiver->SetPrototype(context, prototype).To(&success) || !success) {
        tns::Assert(false, isolate);
      }
    }
  }

  Class metaClass = object_getClass(target);
  if (class_isMetaClass(metaClass)) {
    if (tns::GetValue(isolate, receiver) == nullptr) {
      ObjCClassWrapper* wrapper = new ObjCClassWrapper(klass);
      tns::SetValue(isolate, receiver, wrapper);
    }
  }

  return receiver;
}

std::shared_ptr<Persistent<Value>> ArgConverter::FindCachedInstance(
    Isolate* isolate, const std::shared_ptr<Caches>& cache, id target) {
  auto it = cache->Instances.find(target);
  if (it == cache->Instances.end()) {
    return nullptr;
  }
  if (it->second->IsEmpty()) {
    // A dead wrapper whose release is queued (WrapperLifetime).
    cache->Instances.erase(it);
    return nullptr;
  }

  BaseDataWrapper* wrapper = tns::GetValue(isolate, it->second->Get(isolate));
  WrapperLifetime::Escape(wrapper);
  if (wrapper != nullptr && wrapper->Type() == WrapperType::ObjCObject) {
    Class expected = static_cast<ObjCDataWrapper*>(wrapper)->Klass();
    // A KVO-style isa swizzle replaces the class in place but keeps -class
    // answering the original, and a wrapper made while the object was
    // key-value observed recorded the notifying subclass, which the object
    // leaves when its last observer goes. So only an address that now belongs
    // to a different object fails all three comparisons. Dropping such an
    // entry turns a wrapper that would otherwise be handed out with the wrong
    // prototype into a plain cache miss, which rebuilds it correctly.
    Class current = object_getClass(target);
    if (expected != nil && current != expected && [target class] != expected &&
        !IsKVOSubclassOf(expected, current)) {
      cache->Instances.erase(it);
      return nullptr;
    }
  }

  return it->second;
}

Local<Object> ArgConverter::WrapCallbackSelf(Local<Context> context, id self) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  auto cache = Caches::Get(isolate);
  auto it = cache->Instances.find(self);
  if (it != cache->Instances.end() && it->second->IsEmpty()) {
    // A dead wrapper whose release is queued (WrapperLifetime).
    cache->Instances.erase(it);
    it = cache->Instances.end();
  }
  if (it != cache->Instances.end()) {
    Local<Object> existing = it->second->Get(isolate).As<Object>();
    WrapperLifetime::EscapeValue(isolate, existing);
    return existing;
  }
  ObjCDataWrapper* wrapper = new ObjCDataWrapper(self);
  Local<Object> result = CreateJsWrapper(context, wrapper, Local<Object>()).As<Object>();
  tns::DeleteWrapperIfUnused(isolate, result, wrapper);
  return result;
}

const Meta* ArgConverter::FindMeta(Class klass, const TypeEncoding* typeEncoding) {
  if (typeEncoding != nullptr && typeEncoding->isInterfaceReference()) {
    const char* name = typeEncoding->interfaceName();
    const Meta* result = GetMeta(name);
    if (result != nullptr && result->type() == MetaType::Interface) {
      return result;
    }
  }

  std::string origClassName = class_getName(klass);
  const Meta* meta = Caches::Metadata->Get(origClassName);
  if (meta != nullptr) {
    return meta;
  }

  std::string className = origClassName;

  while (true) {
    const Meta* result = GetMeta(className);
    if (result != nullptr && result->type() == MetaType::Interface) {
      Caches::Metadata->Insert(origClassName, result);
      return result;
    }

    klass = class_getSuperclass(klass);
    if (klass == nullptr) {
      break;
    }

    className = class_getName(klass);
  }

  return nullptr;
}

const Meta* ArgConverter::GetMeta(const std::string& name) {
  bool found;
  const Meta* meta = Caches::Metadata->Get(name, found);
  if (meta != nullptr || found) {
    return meta;
  }

  const GlobalTable<GlobalTableType::ByJsName>* globalTable = MetaFile::instance()->globalTableJs();
  const Meta* result = globalTable->findMeta(name.c_str(), false /** onlyIfAvailable **/);

  if (result == nullptr) {
    const GlobalTable<GlobalTableType::ByNativeName>* globalTableInterfaceNames =
        MetaFile::instance()->globalTableNativeInterfaces();
    result = globalTableInterfaceNames->findMeta(name.c_str(), false /** onlyIfAvailable **/);

    if (result == nullptr) {
      const GlobalTable<GlobalTableType::ByNativeName>* globalTableProtocolNames =
          MetaFile::instance()->globalTableNativeProtocols();
      result = globalTableProtocolNames->findMeta(name.c_str(), false /** onlyIfAvailable **/);
    }
  }

  Caches::Metadata->Insert(name, result);

  return result;
}

const ProtocolMeta* ArgConverter::FindProtocolMeta(Protocol* protocol) {
  std::string protocolName = protocol_getName(protocol);
  const Meta* meta = ArgConverter::GetMeta(protocolName);
  if (meta != nullptr && meta->type() != MetaType::ProtocolType) {
    std::string newProtocolName = protocolName + "Protocol";

    size_t protocolIndex = 2;
    while (objc_getProtocol(newProtocolName.c_str())) {
      newProtocolName = protocolName + "Protocol" + std::to_string(protocolIndex++);
    }

    meta = ArgConverter::GetMeta(newProtocolName);
  }

  if (meta == nullptr) {
    return nullptr;
  }

  tns::Assert(meta->type() == MetaType::ProtocolType);
  const ProtocolMeta* protocolMeta = static_cast<const ProtocolMeta*>(meta);
  return protocolMeta;
}

Local<Object> ArgConverter::WrapNativeCallbackSelf(Local<Context> context, id self,
                                                   ObjCDataWrapper** borrowed) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  auto cache = Caches::Get(isolate);
  ObjCDataWrapper* wrapper = new ObjCDataWrapper(self);

  if (IsDeallocating(self)) {
    // Called from -dealloc: a retain cannot keep the object alive, so the
    // wrapper is neither cached nor owning, and the caller detaches it.
    wrapper->MarkBorrowed();
    // Its writes reach the object's JS state through the canary handlers.
    CanaryKind kind = WrapperLifetimeCanary::KindOf(self);
    Local<Object> receiver = NewEmptyInstance(context, EmptyInstanceFunction(isolate, kind));
    CreateJsWrapper(context, wrapper, receiver);
    WrapperLifetimeCanary::Hydrate(isolate, receiver, kind);
    *borrowed = wrapper;
    return receiver;
  }

  Local<Object> result = CreateJsWrapper(context, wrapper, Local<Object>()).As<Object>();
  if (tns::DeleteWrapperIfUnused(isolate, result, wrapper)) {
    return result;
  }
  // Native code usually still holds the object (it is mid-initialization or
  // owned by whoever called in), and its JS state must outlive this call: the
  // handle stays strong until the Instances entry is the object's only owner.
  // A wrapper a lifetime mode roots or makes a canary keeps the mode's own
  // lifetime instead.
  if (wrapper->LifetimeState() != nullptr) {
    if (ObjectWeakCallbackState* state = WrapperLifetime::Relinquish(wrapper)) {
      ObjectManager::ManageOwnership(isolate, wrapper, state);
    }
    return result;
  }
  auto it = cache->Instances.find(self);
  if (it != cache->Instances.end() && it->second->IsWeak()) {
    ObjectManager::ManageOwnership(isolate, wrapper,
                                   it->second->ClearWeak<ObjectWeakCallbackState>());
  }
  return result;
}

std::shared_ptr<Persistent<Value>> ArgConverter::CreateEmptyObject(Local<Context> context,
                                                                   CanaryKind kind) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Persistent<v8::Function>* ctorFunc = EmptyInstanceFunction(isolate, kind);
  tns::Assert(ctorFunc != nullptr, isolate);
  return ArgConverter::CreateEmptyInstance(context, ctorFunc);
}

Local<Object> ArgConverter::NewEmptyInstance(Local<Context> context,
                                             Persistent<v8::Function>* ctorFunc) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::Function> emptyCtorFunc = ctorFunc->Get(isolate);
  Local<Value> value;
  if (!emptyCtorFunc->CallAsConstructor(context, 0, nullptr).ToLocal(&value) || value.IsEmpty() ||
      !value->IsObject()) {
    tns::Assert(false, isolate);
  }
  return value.As<Object>();
}

std::shared_ptr<Persistent<Value>> ArgConverter::CreateEmptyInstance(
    Local<Context> context, Persistent<v8::Function>* ctorFunc) {
  Local<Object> result = NewEmptyInstance(context, ctorFunc);
  return ObjectManager::Register(context, result);
}

Local<v8::Function> ArgConverter::CreateEmptyInstanceFunction(Local<Context> context,
                                                              CanaryKind kind) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<FunctionTemplate> emptyInstanceCtorFuncTemplate = FunctionTemplate::New(isolate, nullptr);
  Local<ObjectTemplate> instanceTemplate = emptyInstanceCtorFuncTemplate->InstanceTemplate();
  instanceTemplate->SetInternalFieldCount(2);

  instanceTemplate->SetHandler(IndexedPropertyHandlerConfiguration(IndexedPropertyGetterCallback,
                                                                   IndexedPropertySetterCallback));
  WrapperLifetimeCanary::ConfigureInstanceTemplate(instanceTemplate, kind);

  Local<v8::Function> emptyInstanceCtorFunc;
  if (!emptyInstanceCtorFuncTemplate->GetFunction(context).ToLocal(&emptyInstanceCtorFunc)) {
    tns::Assert(false, isolate);
  }
  return emptyInstanceCtorFunc;
}

Intercepted ArgConverter::IndexedPropertyGetterCallback(uint32_t index,
                                                        const PropertyCallbackInfo<Value>& args) {
  Local<Object> thiz = args.Holder();
  Isolate* isolate = args.GetIsolate();
  BaseDataWrapper* wrapper = tns::GetValue(isolate, thiz);
  if (wrapper == nullptr || wrapper->Type() != WrapperType::ObjCObject) {
    return v8::Intercepted::kNo;
  }

  ObjCDataWrapper* objcDataWrapper = static_cast<ObjCDataWrapper*>(wrapper);
  id target = objcDataWrapper->Data();
  // Treat anything that can report a count and return elements by index as
  // indexable, not just NSArray (e.g. PHFetchResult, NSOrderedSet).
  if (![target respondsToSelector:@selector(count)] ||
      ![target respondsToSelector:@selector(objectAtIndex:)]) {
    return v8::Intercepted::kNo;
  }

  if (index >= [target count]) {
    return v8::Intercepted::kNo;
  }

  id obj = [target objectAtIndex:index];

  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  auto it = cache->Instances.find(obj);
  if (it != cache->Instances.end() && !it->second->IsEmpty()) {
    Local<Value> existing = it->second->Get(isolate);
    WrapperLifetime::EscapeValue(isolate, existing);
    args.GetReturnValue().Set(existing);
    return v8::Intercepted::kYes;
  }

  if (obj == nil || obj == [NSNull null]) {
    args.GetReturnValue().SetNull();
    return v8::Intercepted::kYes;
  }

  if ([obj isKindOfClass:[@YES class]]) {
    args.GetReturnValue().Set([obj boolValue]);
    return v8::Intercepted::kYes;
  }

  if ([obj isKindOfClass:[NSDate class]]) {
    Local<Context> context = isolate->GetCurrentContext();
    double time = [obj timeIntervalSince1970] * 1000.0;
    Local<Value> date;
    if (Date::New(context, time).ToLocal(&date)) {
      args.GetReturnValue().Set(date);
      return v8::Intercepted::kYes;
    }

    std::ostringstream errorStream;
    errorStream << "Unable to convert " << [obj description] << " to a Date object";
    std::string errorMessage = errorStream.str();
    Local<Value> error = Exception::Error(tns::ToV8String(isolate, errorMessage));
    isolate->ThrowException(error);
    return v8::Intercepted::kYes;
  }

  if ([obj isKindOfClass:[NSString class]]) {
    NSString* nativeStr = (NSString*)obj;
    args.GetReturnValue().Set(tns::ToV8String(isolate, nativeStr));
    return v8::Intercepted::kYes;
  }

  if ([obj isKindOfClass:[NSNumber class]] && ![obj isKindOfClass:[NSDecimalNumber class]]) {
    double value = [obj doubleValue];
    args.GetReturnValue().Set(value);
    return v8::Intercepted::kYes;
  }

  Local<Context> context = isolate->GetCurrentContext();
  auto newWrapper = new ObjCDataWrapper(obj);
  Local<Value> result = ArgConverter::ConvertArgument(context, newWrapper);
  tns::DeleteWrapperIfUnused(isolate, result, newWrapper);
  args.GetReturnValue().Set(result);
  return v8::Intercepted::kYes;
}

Intercepted ArgConverter::IndexedPropertySetterCallback(
    uint32_t index, Local<Value> value, const PropertyCallbackInfo<v8::Boolean>& args) {
  Local<Object> thiz = args.Holder();
  Isolate* isolate = args.GetIsolate();
  BaseDataWrapper* wrapper = tns::GetValue(isolate, thiz);
  if (wrapper == nullptr || wrapper->Type() != WrapperType::ObjCObject) {
    return v8::Intercepted::kNo;
  }

  ObjCDataWrapper* objcDataWrapper = static_cast<ObjCDataWrapper*>(wrapper);
  id target = objcDataWrapper->Data();
  if (![target isKindOfClass:[NSMutableArray class]]) {
    // Indexed assignment is only supported for NSMutableArray. Other indexable
    // collections (e.g. NSOrderedSet, PHFetchResult) reject the write so it can't be
    // silently dropped into an unreachable JS property on the wrapper. NSArray is
    // excluded from the throw and falls through to a silent no-op.
    if ([target respondsToSelector:@selector(count)] &&
        [target respondsToSelector:@selector(objectAtIndex:)] &&
        ![target isKindOfClass:[NSArray class]]) {
      isolate->ThrowException(Exception::TypeError(
          tns::ToV8String(isolate, "Indexed assignment is only supported for NSMutableArray")));
      return v8::Intercepted::kYes;
    }
    return v8::Intercepted::kNo;
  }

  NSMutableArray* array = (NSMutableArray*)target;
  if (index >= [array count]) {
    return v8::Intercepted::kNo;
  }

  id item = nil;
  BaseDataWrapper* itemWrapper = tns::GetValueForMarshalling(isolate, value, &item);
  if (itemWrapper == nullptr || itemWrapper->Type() != WrapperType::ObjCObject) {
    return v8::Intercepted::kNo;
  }

  [target replaceObjectAtIndex:index withObject:item];
  // Not intercepted: the native write is done, but V8 must still perform
  // the ordinary store, which is what the old void-returning callback did
  // by falling through without setting a return value.
  return v8::Intercepted::kNo;
}

void ArgConverter::FindMethodOverloads(Class klass, std::string methodName, MemberType type,
                                       std::vector<const MethodMeta*>& overloads) {
  const Meta* meta = ArgConverter::FindMeta(klass);
  if (klass == nullptr || meta == nullptr || meta->type() != MetaType::Interface) {
    return;
  }

  const InterfaceMeta* interfaceMeta = static_cast<const InterfaceMeta*>(meta);
  MembersCollection members = interfaceMeta->members(methodName.c_str(), methodName.length(), type,
                                                     true, true, ProtocolMetas());
  for (auto it = members.begin(); it != members.end(); it++) {
    const MethodMeta* methodMeta = static_cast<const MethodMeta*>(*it);
    overloads.push_back(methodMeta);
  }

  if (interfaceMeta->baseName() != nullptr) {
    Class baseClass = objc_getClass(interfaceMeta->baseName());
    ArgConverter::FindMethodOverloads(baseClass, methodName, type, overloads);
  }
}

bool ArgConverter::IsErrorOutParameter(const TypeEncoding* typeEncoding) {
  if (typeEncoding->type != BinaryTypeEncodingType::PointerEncoding) {
    return false;
  }

  const TypeEncoding* innerTypeEncoding = typeEncoding->details.pointer.getInnerType();
  if (!innerTypeEncoding->isInterfaceReference()) {
    return false;
  }

  const char* name = innerTypeEncoding->interfaceName();
  if (name == nullptr) {
    return false;
  }

  return strcmp(name, "NSError") == 0;
}

std::vector<const MethodMeta*> ArgConverter::GetInitializers(Caches* cache, Class klass,
                                                             const InterfaceMeta* interfaceMeta) {
  auto it = cache->Initializers.find(interfaceMeta);
  if (it != cache->Initializers.end()) {
    return it->second;
  }

  KnownUnknownClassPair klasses(klass);
  std::vector<const MethodMeta*> initializers =
      interfaceMeta->initializersWithProtocols(klasses, ProtocolMetas());

  cache->Initializers.emplace(interfaceMeta, initializers);

  return initializers;
}

std::vector<std::string> ArgConverter::ConstructorTokens(const MethodMeta* meta) {
  std::vector<std::string> tokens;
  std::string token;
  for (const char* c = meta->constructorTokens(); *c != '\0'; c++) {
    if (*c == ':') {
      tokens.push_back(token);
      token.clear();
    } else {
      token += *c;
    }
  }
  return tokens;
}

static std::string FormatTokens(const std::vector<std::string>& tokens) {
  if (tokens.empty()) {
    return "{}";
  }
  std::string result = "{ ";
  for (size_t i = 0; i < tokens.size(); i++) {
    result += (i > 0 ? ", " : "") + tokens[i];
  }
  return result + " }";
}

namespace {

// The initializers a class implements, indexed by SortedTokensKey of their constructor
// tokens, so matching super(...) options never rescans metadata.
struct InitializerTokenTable {
  struct Entry {
    const MethodMeta* meta;
    std::vector<std::string> tokens;
  };
  std::vector<Entry> entries;
  robin_hood::unordered_map<std::string, std::vector<size_t>> bySortedTokens;
};

struct InitializerTokenTablesState {
  robin_hood::unordered_map<Class, std::unique_ptr<InitializerTokenTable>> tables;
};

// Length-prefixed: JS keys may contain any character, so no separator alone keeps
// { 'a:b': x } from colliding with { a, b }.
std::string SortedTokensKey(std::vector<std::string> tokens) {
  std::sort(tokens.begin(), tokens.end());
  std::string key;
  for (const std::string& token : tokens) {
    key += std::to_string(token.size());
    key += ':';
    key += token;
  }
  return key;
}

const InitializerTokenTable* GetInitializerTokenTable(Isolate* isolate, Class klass) {
  InitializerTokenTablesState* state = Caches::StateFor<InitializerTokenTablesState>(isolate);
  if (state == nullptr) {
    return nullptr;
  }
  auto it = state->tables.find(klass);
  if (it != state->tables.end()) {
    return it->second.get();
  }

  auto table = std::make_unique<InitializerTokenTable>();
  const Meta* meta = ArgConverter::FindMeta(klass);
  if (meta != nullptr && meta->type() == MetaType::Interface) {
    auto cache = Caches::Get(isolate);
    std::set<SEL> seen;
    for (const InterfaceMeta* interfaceMeta = static_cast<const InterfaceMeta*>(meta);
         interfaceMeta != nullptr; interfaceMeta = interfaceMeta->baseMeta()) {
      for (const MethodMeta* candidate : ArgConverter::GetInitializers(
               cache.get(), objc_getClass(interfaceMeta->name()), interfaceMeta)) {
        SEL selector = candidate->selector();
        if (candidate->isVariadic() || !seen.insert(selector).second ||
            ![klass instancesRespondToSelector:selector]) {
          continue;
        }
        std::vector<std::string> tokens = ArgConverter::ConstructorTokens(candidate);
        table->bySortedTokens[SortedTokensKey(tokens)].push_back(table->entries.size());
        table->entries.push_back({candidate, std::move(tokens)});
      }
    }
  }
  const InitializerTokenTable* result = table.get();
  state->tables.emplace(klass, std::move(table));
  return result;
}

}  // namespace

const MethodMeta* ArgConverter::FindInitializerByTokens(Local<Context> context, Class klass,
                                                        Local<Object> tokens,
                                                        std::vector<Local<Value>>& args,
                                                        bool throwIfMissing) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::Array> names;
  {
    TryCatch tc(isolate);
    if (!tokens->GetOwnPropertyNames(context).ToLocal(&names)) {
      throw NativeScriptException(isolate, tc, "Cannot read initializer tokens");
    }
  }
  std::vector<std::string> keys;
  for (uint32_t i = 0; i < names->Length(); i++) {
    Local<Value> name;
    if (names->Get(context, i).ToLocal(&name)) {
      keys.push_back(tns::ToString(isolate, name));
    }
  }

  const InitializerTokenTable* table = GetInitializerTokenTable(isolate, klass);
  std::vector<const InitializerTokenTable::Entry*> matches;
  const InitializerTokenTable::Entry* sameOrder = nullptr;
  if (table != nullptr) {
    auto found = table->bySortedTokens.find(SortedTokensKey(keys));
    if (found != table->bySortedTokens.end()) {
      for (size_t index : found->second) {
        const InitializerTokenTable::Entry* entry = &table->entries[index];
        matches.push_back(entry);
        if (sameOrder == nullptr && entry->tokens == keys) {
          sameOrder = entry;
        }
      }
    }
  }

  const InitializerTokenTable::Entry* match = nullptr;
  if (matches.size() == 1) {
    match = matches[0];
  } else if (matches.size() > 1 && sameOrder != nullptr) {
    match = sameOrder;
  }

  if (match == nullptr) {
    if (!throwIfMissing) {
      return nullptr;
    }
    std::stringstream ss;
    if (matches.size() > 1) {
      ss << "More than one initializer of " << class_getName(klass) << " takes "
         << FormatTokens(keys) << ":";
      for (const InitializerTokenTable::Entry* candidate : matches) {
        ss << " " << candidate->meta->selectorAsString();
      }
      ss << ". List the keys in the order of the one to run.";
    } else {
      ss << "No initializer of " << class_getName(klass) << " takes " << FormatTokens(keys)
         << ". Available:";
      if (table != nullptr) {
        for (size_t i = 0; i < table->entries.size(); i++) {
          ss << (i > 0 ? ", " : " ") << FormatTokens(table->entries[i].tokens);
        }
      }
    }
    throw NativeScriptException(ss.str());
  }

  args.clear();
  // A parameterless initializer still has a token (initWithEmpty -> { empty }), so the values
  // passed are bounded by the parameters, not the tokens.
  const MethodMeta* initializer = match->meta;
  size_t paramsCount =
      initializer->encodings().count - 1 - (initializer->hasErrorOutParameter() ? 1 : 0);
  const std::vector<std::string>& matchTokens = match->tokens;
  TryCatch tc(isolate);
  for (size_t i = 0; i < matchTokens.size() && i < paramsCount; i++) {
    Local<Value> value;
    if (!tokens->Get(context, tns::ToV8String(isolate, matchTokens[i])).ToLocal(&value)) {
      throw NativeScriptException(isolate, tc, "Cannot read initializer tokens");
    }
    args.push_back(value);
  }
  if (initializer->hasErrorOutParameter()) {
    // The NSError** an error-out initializer takes: never exposed as a token.
    args.push_back(v8::Null(isolate));
  }
  return initializer;
}

}  // namespace tns
