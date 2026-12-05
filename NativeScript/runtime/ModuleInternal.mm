#include "ModuleInternal.h"
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <cmath>
#include <cstring>
#include <deque>
#include <string>
#include "BuiltinLoader.h"
#include "Caches.h"
#include "EventLoop.h"
#include "Helpers.h"
#include "HttpLoader.h"
#include "ModuleInternalCallbacks.h"  // for ResolveModuleCallback
#include "ModuleUrl.h"
#include "NativeScriptException.h"
#include "NsBuiltinModules.h"
#include "Runtime.h"
#include "RuntimeConfig.h"
#include "napi/NapiModules.h"
#include "ns/JsError.h"

using namespace v8;

namespace tns {

// Helper function to check if a file path is an ES module (.mjs) but not a source map (.mjs.map)
bool IsESModule(const std::string& path) {
  return path.size() >= 4 && path.compare(path.size() - 4, 4, ".mjs") == 0 &&
         !(path.size() >= 8 && path.compare(path.size() - 8, 8, ".mjs.map") == 0);
}

// A package-style specifier: neither a path nor a scheme, so it may be claimed
// by a registry rather than resolved on disk.
static bool IsBareSpecifier(const std::string& specifier) {
  if (specifier.empty() || specifier[0] == '.' || specifier[0] == '/' ||
      specifier[0] == '~') {
    return false;
  }

  return specifier.find(':') == std::string::npos;
}

static std::string NormalizePath(const std::string& path);

// How an entry module's graph settles. For local modules the bound is a yield,
// not a timeout: only nestable V8 tasks can run while these JS frames are on
// the stack, so a TLA parked on a non-nestable foreground task can never settle
// in-pump — give it one short window, then return and let the real event loop
// finish it after the turn (the Node shape; EventLoopTests pins this). HTTP
// entries must settle in-pump — the dev client needs the rejection reason
// synchronously — so they get the full deadline and the runloop slices their
// transport needs.
static ModuleEvaluationOptions BootEntryEvaluationOptions(bool isHttpModule) {
  ModuleEvaluationOptions options;
  options.policy = ModuleEvaluationPolicy::kSyncPumping;
  options.deadlineSeconds = isHttpModule ? kModuleEvaluateDeadlineSeconds : 1.0;
  options.timeoutBehavior = isHttpModule ? ModuleEvaluationOptions::TimeoutBehavior::kThrow
                                         : ModuleEvaluationOptions::TimeoutBehavior::kReturnPending;
  options.pumpRunLoop = isHttpModule;
  return options;
}

// How a graph reached through require() settles. A pumping require must settle
// or throw — handing back a half-initialized namespace is what the strict
// policy exists to prevent — so it gets the full deadline. It never slices the
// Cocoa runloop: outside boot the loop belongs to the app, and re-entering
// arbitrary runloop sources from the middle of a require would run UI callbacks
// underneath JS frames.
static ModuleEvaluationOptions RequireEvaluationOptions(ModuleEvaluationPolicy policy) {
  ModuleEvaluationOptions options;
  options.policy = policy;
  if (policy == ModuleEvaluationPolicy::kSyncPumping) {
    options.deadlineSeconds = kModuleEvaluateDeadlineSeconds;
    options.timeoutBehavior = ModuleEvaluationOptions::TimeoutBehavior::kThrow;
    options.pumpRunLoop = false;
  }
  return options;
}

static bool IsHttpModulePath(const std::string& path) {
  return !NormalizeHttpModuleUrl(path).empty();
}

static std::string CanonicalizeModulePath(const std::string& path) {
  const std::string url = NormalizeHttpModuleUrl(path);
  if (!url.empty()) {
    return CanonicalizeNormalizedHttpUrlKey(url);
  }

  return NormalizePath(path);
}

// Normalize file system paths to a canonical representation so lookups in
// registry remain consistent regardless of how the path was provided.
static std::string NormalizePath(const std::string& path) {
  if (path.empty()) {
    return path;
  }

  NSString* nsPath = [NSString stringWithUTF8String:path.c_str()];
  if (nsPath == nil) {
    return path;
  }

  NSString* standardized = [nsPath stringByStandardizingPath];
  if (standardized == nil) {
    return path;
  }

  return std::string([standardized UTF8String]);
}

// Helper function to resolve main entry from package.json with proper extension handling
std::string ResolveMainEntryFromPackageJson(const std::string& baseDir) {
  // Get the main value from package.json
  id mainValue = Runtime::GetAppConfigValue("main");
  NSString* mainEntry = nil;

  if (mainValue && [mainValue isKindOfClass:[NSString class]]) {
    mainEntry = (NSString*)mainValue;
  } else {
    // Fallback to "index" if no main field found
    mainEntry = @"index";
  }

  // Try the main entry with different extensions
  NSString* basePath =
      [[NSString stringWithUTF8String:baseDir.c_str()] stringByAppendingPathComponent:mainEntry];

  // Check if file exists as-is
  if (tns::Exists([basePath fileSystemRepresentation])) {
    return std::string([basePath UTF8String]);
  }
  // Try with .js extension
  else if (tns::Exists(
               [[basePath stringByAppendingPathExtension:@"js"] fileSystemRepresentation])) {
    return std::string([[basePath stringByAppendingPathExtension:@"js"] UTF8String]);
  }
  // Try with .mjs extension
  else if (tns::Exists(
               [[basePath stringByAppendingPathExtension:@"mjs"] fileSystemRepresentation])) {
    return std::string([[basePath stringByAppendingPathExtension:@"mjs"] UTF8String]);
  } else {
    // If none found, default to .js (let the loading system handle the error)
    return std::string([[basePath stringByAppendingPathExtension:@"js"] UTF8String]);
  }
}

ModuleInternal::ModuleInternal(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> global = context->Global();
  TryCatch tc(isolate);
  Local<Value> result;
  if (!BuiltinLoader::RunBuiltin(context, BuiltinId::kRequireFactory).ToLocal(&result)) {
    if (tc.HasCaught()) {
      tns::LogError(isolate, tc);
    }
    Log(@"FATAL: Failed to run require factory script");
    return;
  }
  if (result.IsEmpty() || !result->IsFunction()) {
    Log(@"FATAL: Require factory script did not return a function");
    return;
  }

  this->requireFactoryFunction_ =
      std::make_unique<Persistent<v8::Function>>(isolate, result.As<v8::Function>());

  Local<FunctionTemplate> requireFuncTemplate = FunctionTemplate::New(
      isolate, RequireCallback, External::New(isolate, this, v8::kExternalPointerTypeTagDefault));
  this->requireFunction_ = std::make_unique<Persistent<v8::Function>>(
      isolate, requireFuncTemplate->GetFunction(context).ToLocalChecked());

  // Use shortened path for global require function to avoid V8 parsing issues
  std::string globalRequirePath = "/app";

  Local<v8::Function> globalRequire = GetRequireFunction(
      isolate, globalRequirePath, RequireEvaluationOptions(ModuleEvaluationPolicy::kSyncStrict));
  bool success =
      global->Set(context, tns::ToV8String(isolate, "require"), globalRequire).FromMaybe(false);
  if (!success) {
    Log(@"FATAL: Failed to set global require function");
  }
}

void ModuleInternal::RunModule(Isolate* isolate, std::string path) {
  // The app entry arrives as "./"; resolve it before deciding how to run it so
  // an ES module entry takes the module path instead of being require()d. A
  // required entry would evaluate under the strict policy, which refuses a
  // top-level-await graph outright — so this is what makes `import`/`export`,
  // and a TLA entry, legal in an app's main module. Resolved with the same
  // function the boot backstop's probe uses, so the evaluated module and the
  // probe agree on the registry key. A CommonJS entry keeps "./" and the
  // global-require route it has always taken.
  if (path == "./") {
    std::string mainEntry = ResolveMainEntryFromPackageJson(RuntimeConfig.ApplicationPath);
    if (IsESModule(mainEntry) || IsHttpModulePath(mainEntry)) {
      path = mainEntry;
    }
  }

  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  Local<Context> context = cache->GetContext();
  // The ES module branch compiles and links against isolate->GetCurrentContext(),
  // and a caller that enters the isolate through a fresh Isolate::Scope
  // (RunMainScript) has no current context: the one Runtime::Init entered was
  // popped with Init's own scope. The require branch never needed this because
  // Function::Call enters the context it is handed.
  Context::Scope context_scope(context);
  Local<Object> globalObject = context->Global();
  bool isHttpModule = IsHttpModulePath(path);
  // Ensure global.__dirname is defined so ESM/CommonJS shims relying on it work.
  {
    Local<Value> dirVal;
    bool hasDir = globalObject->Get(context, ToV8String(isolate, "__dirname")).ToLocal(&dirVal);
    if (!hasDir || dirVal->IsUndefined()) {
      bool setDir = globalObject
                        ->Set(context, ToV8String(isolate, "__dirname"),
                              ToV8String(isolate, RuntimeConfig.ApplicationPath))
                        .FromMaybe(false);
      if (!setDir) {
        Log(@"Warning: Failed to set __dirname on global object");
      }
    }
  }

  // ES module fast path
  if (IsESModule(path) || isHttpModule) {
    Local<Value> moduleNamespace;
    if (isHttpModule) {
      TNS_DEBUG(Esm, "run-module http-esm begin %s", NormalizeHttpModuleUrl(path).c_str());
    }
    try {
      // The entry runs before this thread's event loop does, so its graph can
      // only make progress from the pump inside LoadESModule.
      moduleNamespace =
          ModuleInternal::LoadESModule(isolate, path, BootEntryEvaluationOptions(isHttpModule));
    } catch (const NativeScriptException& ex) {
      Runtime* runtime = Runtime::GetRuntime(isolate);
      bool terminating = isolate->IsExecutionTerminating() ||
                         (runtime != nullptr && runtime->IsTerminationRequested());
      if (RuntimeConfig.IsDebug && !terminating) {
        Log(@"***** JavaScript exception occurred *****");
        Log(@"Error loading ES module: %s", path.c_str());
        Log(@"Exception: %s", ex.getMessage().c_str());
      }
      throw;
    } catch (const nativescript::common::JsError& ex) {
      if (RuntimeConfig.IsDebug) {
        Log(@"***** JavaScript exception occurred *****");
        Log(@"Error loading ES module: %s", path.c_str());
        Log(@"Exception: %s", ex.what());
      }
      throw;
    }
    if (moduleNamespace.IsEmpty()) {
      // `LoadESModule` returned an empty value without throwing. Provide a
      // directional hint; this is the only case with no actual reason text.
      throw NativeScriptException(
          std::string("ES module returned empty namespace for ") + path +
          " — likely a top-level await that never settled; check the device "
          "console for the matching [esm][evaluate][promise-timeout] entry.");
    }
    if (isHttpModule) {
      TNS_DEBUG(Esm, "run-module http-esm ok %s", NormalizeHttpModuleUrl(path).c_str());
    }
    return;
  }

  // For CommonJS modules (.js), use the traditional require() approach
  Local<Value> requireObj;
  bool success = globalObject->Get(context, ToV8String(isolate, "require")).ToLocal(&requireObj);
  if (!success || !requireObj->IsFunction()) {
    throw NativeScriptException("require function unavailable on globalThis");
  }
  Local<v8::Function> requireFunc = requireObj.As<v8::Function>();
  Local<Value> args[] = {ToV8String(isolate, path)};
  Local<Value> result;

  TryCatch tc(isolate);
  success = requireFunc->Call(context, globalObject, 1, args).ToLocal(&result);

  if (!success || tc.HasCaught()) {
    // A termination is caught like an exception but carries no error value;
    // naming it as the failure keeps it from being reported as one. All three
    // signals, as in the settle pump: a native frame between here and the
    // interrupted JS may have swallowed the sentinel on its way out.
    Runtime* runtime = Runtime::GetRuntime(isolate);
    if (tc.HasTerminated() || isolate->IsExecutionTerminating() ||
        (runtime != nullptr && runtime->IsTerminationRequested())) {
      throw NativeScriptException("Module evaluation interrupted by isolate termination: " + path);
    }
    if (RuntimeConfig.IsDebug) {
      Log(@"***** JavaScript exception occurred *****");
      Log(@"Error in require() call:");
      Log(@"  Requested module: '%s'", path.c_str());
      Log(@"  Called from: %s", RuntimeConfig.ApplicationPath.c_str());
      if (tc.HasCaught()) {
        tns::LogError(isolate, tc);
      }
    }
    // The TryCatch form captures the V8 exception, so a worker boundary can
    // re-arm it on the isolate (ReThrowToV8) and route it to worker.onerror.
    if (tc.HasCaught()) {
      throw NativeScriptException(isolate, tc, std::string("require() failed for module ") + path);
    }
    throw NativeScriptException(std::string("require() failed for module ") + path);
  }
}

void ModuleInternal::CreateRequireCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  if (info.Length() < 1 || !info[0]->IsString()) {
    isolate->ThrowException(Exception::TypeError(
        tns::ToV8String(isolate, "createRequire expects a base directory string")));
    return;
  }

  Runtime* runtime = Runtime::GetRuntime(isolate);
  ModuleInternal* moduleInternal = runtime != nullptr ? runtime->GetModuleInternal() : nullptr;
  if (moduleInternal == nullptr) {
    isolate->ThrowException(Exception::Error(tns::ToV8String(
        isolate, "createRequire is unavailable: this isolate has no module loader")));
    return;
  }

  std::string dirName = tns::ToString(isolate, info[0].As<v8::String>());
  const bool pumping = info.Length() > 1 && info[1]->BooleanValue(isolate);
  ModuleEvaluationOptions options = RequireEvaluationOptions(
      pumping ? ModuleEvaluationPolicy::kSyncPumping : ModuleEvaluationPolicy::kSyncStrict);

  // ns-module.js validates these at mint time and passes undefined for
  // anything the caller left out, so each present value simply overrides its
  // default. The numeric one is re-checked here regardless: this binding is a
  // boundary of its own, and a NaN or infinite deadline makes every deadline
  // comparison in the pump false, which is an unbounded pump rather than a
  // long one.
  if (info.Length() > 2 && info[2]->IsNumber()) {
    const double deadlineSeconds = info[2].As<v8::Number>()->Value();
    if (!std::isfinite(deadlineSeconds) || deadlineSeconds <= 0) {
      isolate->ThrowException(Exception::TypeError(tns::ToV8String(
          isolate, "createRequire: 'deadlineSeconds' must be a positive finite number")));
      return;
    }
    options.deadlineSeconds = deadlineSeconds;
  }
  if (info.Length() > 3 && info[3]->IsBoolean()) {
    options.timeoutBehavior = info[3]->BooleanValue(isolate)
                                  ? ModuleEvaluationOptions::TimeoutBehavior::kThrow
                                  : ModuleEvaluationOptions::TimeoutBehavior::kReturnPending;
  }
  if (info.Length() > 4 && info[4]->IsBoolean()) {
    options.pumpRunLoop = info[4]->BooleanValue(isolate);
  }

  info.GetReturnValue().Set(moduleInternal->GetRequireFunction(isolate, dirName, options));
}

bool ModuleInternal::InstallCreateRequireBinding(Local<Context> context, Local<Object> binding) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<v8::Function> fn;
  if (!v8::Function::New(context, ModuleInternal::CreateRequireCallback).ToLocal(&fn)) {
    return false;
  }
  fn->SetName(tns::ToV8String(isolate, "createRequire"));
  return binding->CreateDataProperty(context, tns::ToV8String(isolate, "createRequire"), fn)
      .FromMaybe(false);
}

Local<v8::Function> ModuleInternal::GetRequireFunction(Isolate* isolate, const std::string& dirName,
                                                       const ModuleEvaluationOptions& options) {
  Local<v8::Function> requireFuncFactory = requireFactoryFunction_->Get(isolate);
  Local<Context> context = isolate->GetCurrentContext();
  Local<v8::Function> requireInternalFunc = this->requireFunction_->Get(isolate);
  Local<Value> args[6]{
      requireInternalFunc,
      tns::ToV8String(isolate, dirName.c_str()),
      Integer::New(isolate, static_cast<int>(options.policy)),
      v8::Number::New(isolate, options.deadlineSeconds),
      v8::Boolean::New(isolate,
                       options.timeoutBehavior == ModuleEvaluationOptions::TimeoutBehavior::kThrow),
      v8::Boolean::New(isolate, options.pumpRunLoop)};

  Local<Value> result;
  Local<Object> thiz = Object::New(isolate);

  TryCatch tc(isolate);
  bool success = requireFuncFactory->Call(context, thiz, 6, args).ToLocal(&result);
  if (!success || tc.HasCaught()) {
    if (tc.HasCaught()) {
      tns::LogError(isolate, tc);
    }
    Log(@"FATAL: Failed to call require factory function");
    // A require that cannot exist must throw when called, in every build.
    result = v8::Function::New(context, [](const v8::FunctionCallbackInfo<v8::Value>& info) {
               info.GetIsolate()->ThrowException(v8::Exception::Error(
                   tns::ToV8String(info.GetIsolate(), "Require function unavailable")));
             }).ToLocalChecked();
  }

  if (result.IsEmpty() || !result->IsFunction()) {
    Log(@"FATAL: Require factory did not return a function");
    result = v8::Function::New(context, [](const v8::FunctionCallbackInfo<v8::Value>& info) {
               info.GetIsolate()->ThrowException(v8::Exception::Error(
                   tns::ToV8String(info.GetIsolate(), "Require function unavailable")));
             }).ToLocalChecked();
  }

  return result.As<v8::Function>();
}

// Node's `determineSpecificType` (lib/internal/errors.js), so an
// ERR_INVALID_ARG_TYPE-shaped message reads the same here as it does there.
// Deliberately side-effect free: no getter, no user `toString`, no `inspect`.
static std::string DescribeValueForTypeError(Isolate* isolate, Local<Value> value) {
  if (value.IsEmpty() || value->IsUndefined()) {
    return "undefined";
  }
  if (value->IsNull()) {
    return "null";
  }

  if (value->IsFunction()) {
    std::string name = tns::ToString(isolate, value.As<v8::Function>()->GetName());
    return name.empty() ? "an instance of Function" : "function " + name;
  }

  if (value->IsObject()) {
    std::string ctorName = tns::ToString(isolate, value.As<Object>()->GetConstructorName());
    return ctorName.empty() ? "an object" : "an instance of " + ctorName;
  }

  // A primitive: `type <typeof> (<value>)`.
  const char* typeName = "object";
  std::string rendered;
  if (value->IsBoolean()) {
    typeName = "boolean";
    rendered = value->IsTrue() ? "true" : "false";
  } else if (value->IsNumber()) {
    typeName = "number";
    double number = value.As<v8::Number>()->Value();
    // String(-0) is "0", but Node renders the sign, and losing it here would
    // hide exactly the distinction the message is meant to surface.
    rendered = (number == 0 && std::signbit(number)) ? "-0" : tns::ToString(isolate, value);
  } else if (value->IsBigInt()) {
    typeName = "bigint";
    rendered = tns::ToString(isolate, value) + "n";
  } else if (value->IsSymbol()) {
    typeName = "symbol";
    Local<Value> description = value.As<v8::Symbol>()->Description(isolate);
    rendered = "Symbol(" +
               (description->IsUndefined() ? std::string() : tns::ToString(isolate, description)) +
               ")";
  } else {
    rendered = tns::ToString(isolate, value);
  }

  if (rendered.size() > 28) {
    rendered = rendered.substr(0, 25) + "...";
  }
  return "type " + std::string(typeName) + " (" + rendered + ")";
}

void ModuleInternal::RequireCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();

  // Every path below assumes a string specifier — the builtin probe, the
  // http(s) guard and the filesystem resolution all read it — so reject a
  // non-string before any of them rather than casting one unchecked.
  if (info.Length() < 1 || !info[0]->IsString()) {
    Local<Value> received = info.Length() < 1 ? Local<Value>() : info[0];
    isolate->ThrowException(Exception::TypeError(
        tns::ToV8String(isolate, "The \"id\" argument must be of type string. Received " +
                                     DescribeValueForTypeError(isolate, received))));
    return;
  }

  // Builtin modules resolve before any path handling, so they can never be
  // shadowed by a file or a package, and an unknown one fails as a missing
  // builtin rather than as a missing file. Only prefixed specifiers get here:
  // a bare `util` still resolves through npm.
  {
    std::string specifier = tns::ToString(isolate, info[0].As<v8::String>());
    if (NsBuiltinModules::IsBuiltinScheme(specifier)) {
      Local<Context> context = isolate->GetCurrentContext();
      Local<Object> exports;
      if (NsBuiltinModules::GetExports(context, specifier).ToLocal(&exports)) {
        info.GetReturnValue().Set(exports);
      } else if (!NsBuiltinModules::IsRegistered(specifier)) {
        isolate->ThrowException(Exception::Error(
            tns::ToV8String(isolate, NsBuiltinModules::NotFoundMessage(specifier))));
      }
      return;
    }

    // Node-API addons claim a bare name only, so a path can never be diverted
    // into the addon registry, and builtins keep priority over both.
    if (IsBareSpecifier(specifier) && NapiModules::IsRegistered(specifier)) {
      Local<Context> context = isolate->GetCurrentContext();
      Local<Object> exports;
      if (NapiModules::GetExports(context, specifier).ToLocal(&exports)) {
        info.GetReturnValue().Set(exports);
      } else if (!isolate->HasPendingException()) {
        // The addon is registered but failed to initialize. Returning
        // undefined would hand the caller a module-shaped hole to trip over
        // later; the failure belongs at the require() call.
        isolate->ThrowException(Exception::Error(
            tns::ToV8String(isolate, "Failed to initialize Node-API module '" + specifier + "'")));
      }
      return;
    }
  }

  // Declare these outside try block so they're available in catch
  std::string moduleName;
  std::string callingModuleDirName;
  NSString* fullPath = nil;

  try {
    // Guard: URL-based modules must be loaded via dynamic import() in dev HTTP ESM mode.
    moduleName = tns::ToString(isolate, info[0]);
    if (!NormalizeHttpModuleUrl(moduleName).empty()) {
      std::string msg = std::string("NativeScript: require() of URL module is not supported: ") +
                        moduleName + ". Use dynamic import() instead.";
      throw NativeScriptException(msg.c_str());
    }
    ModuleInternal* moduleInternal = static_cast<ModuleInternal*>(
        info.Data().As<External>()->Value(v8::kExternalPointerTypeTagDefault));

    moduleName = tns::ToString(isolate, info[0].As<v8::String>());
    callingModuleDirName = tns::ToString(isolate, info[1].As<v8::String>());
    // The require factory forwards the options its require was minted with;
    // an absent policy is the strict default every ordinary require uses.
    ModuleEvaluationPolicy policy = ModuleEvaluationPolicy::kSyncStrict;
    if (info.Length() > 2 && info[2]->IsInt32() &&
        info[2].As<Int32>()->Value() == static_cast<int>(ModuleEvaluationPolicy::kSyncPumping)) {
      policy = ModuleEvaluationPolicy::kSyncPumping;
    }
    ModuleEvaluationOptions evaluationOptions = RequireEvaluationOptions(policy);
    if (info.Length() > 3 && info[3]->IsNumber()) {
      evaluationOptions.deadlineSeconds = info[3].As<v8::Number>()->Value();
    }
    if (info.Length() > 4 && info[4]->IsBoolean()) {
      evaluationOptions.timeoutBehavior =
          info[4]->BooleanValue(isolate) ? ModuleEvaluationOptions::TimeoutBehavior::kThrow
                                         : ModuleEvaluationOptions::TimeoutBehavior::kReturnPending;
    }
    if (info.Length() > 5 && info[5]->IsBoolean()) {
      evaluationOptions.pumpRunLoop = info[5]->BooleanValue(isolate);
    }

    // Expand shortened paths back to full paths for file resolution
    if (callingModuleDirName.length() > 0 && callingModuleDirName.substr(0, 4) == "/app") {
      std::string expandedPath = RuntimeConfig.ApplicationPath + callingModuleDirName.substr(4);
      callingModuleDirName = expandedPath;
    }

    // Special handling for "./" - resolve to main entry point from package.json
    if (moduleName == "./") {
      std::string mainEntryPath = ResolveMainEntryFromPackageJson(RuntimeConfig.ApplicationPath);
      fullPath = [NSString stringWithUTF8String:mainEntryPath.c_str()];
    } else if (moduleName.length() > 0 && moduleName[0] != '/') {
      if (moduleName[0] == '.') {
        NSString* callingDirNS = [NSString stringWithUTF8String:callingModuleDirName.c_str()];
        NSString* moduleNameNS = [NSString stringWithUTF8String:moduleName.c_str()];
        fullPath =
            [[callingDirNS stringByAppendingPathComponent:moduleNameNS] stringByStandardizingPath];
      } else if (moduleName[0] == '~') {
        // `~` is the app-root alias, so what follows it is a path relative to
        // the app root whether or not the caller wrote the separator.
        std::string relative = moduleName.substr(1);
        size_t firstSegment = relative.find_first_not_of('/');
        relative =
            firstSegment == std::string::npos ? std::string() : relative.substr(firstSegment);
        fullPath = [[NSString stringWithUTF8String:RuntimeConfig.ApplicationPath.c_str()]
            stringByAppendingPathComponent:[NSString stringWithUTF8String:relative.c_str()]];
      } else {
        // Default: resolve in tns_modules (shared folder override removed)
        NSString* tnsModulesPath =
            [[NSString stringWithUTF8String:RuntimeConfig.ApplicationPath.c_str()]
                stringByAppendingPathComponent:@"tns_modules"];
        fullPath = [tnsModulesPath
            stringByAppendingPathComponent:[NSString stringWithUTF8String:moduleName.c_str()]];

        const char* path1 = [fullPath fileSystemRepresentation];
        const char* path2 =
            [[fullPath stringByAppendingPathExtension:@"js"] fileSystemRepresentation];
        const char* path3 =
            [[fullPath stringByAppendingPathExtension:@"mjs"] fileSystemRepresentation];

        if (!tns::Exists(path1) && !tns::Exists(path2) && !tns::Exists(path3)) {
          fullPath = [tnsModulesPath stringByAppendingPathComponent:@"tns-core-modules"];
          fullPath = [fullPath
              stringByAppendingPathComponent:[NSString stringWithUTF8String:moduleName.c_str()]];
        }
      }
    } else {
      fullPath = [NSString stringWithUTF8String:moduleName.c_str()];
    }

    NSString* fileNameOnly = [fullPath lastPathComponent];
    NSString* pathOnly = [fullPath stringByDeletingLastPathComponent];

    bool isData = false;
    Local<Object> moduleObj = moduleInternal->LoadImpl(
        isolate, [fileNameOnly UTF8String], [pathOnly UTF8String], isData, evaluationOptions);

    if (moduleObj.IsEmpty()) {
      return;
    }

    if (isData) {
      // moduleObj is guaranteed to be non-empty here due to check above
      info.GetReturnValue().Set(moduleObj);
    } else {
      Local<Context> context = isolate->GetCurrentContext();
      Local<Value> exportsObj;
      bool success =
          moduleObj->Get(context, tns::ToV8String(isolate, "exports")).ToLocal(&exportsObj);
      if (success) {
        info.GetReturnValue().Set(exportsObj);
      } else {
        Log(@"Warning: Failed to get exports from module object");
      }
    }
  } catch (NativeScriptException& ex) {
    // Rethrown as-is. Wrapping it in a fresh Error erased the original's class
    // and identity, so `catch (e) { e instanceof TypeError }` — and any
    // reference comparison against a module's own exported error — silently
    // stopped working for anything thrown through a require().
    TNS_DEBUG(Esm, "[require][fail] module=%s from=%s resolved=%s: %s", moduleName.c_str(),
              callingModuleDirName.c_str(),
              fullPath != nil ? [fullPath UTF8String] : "<unresolved>", ex.getMessage().c_str());
    ex.ReThrowToV8(isolate);
  } catch (nativescript::common::JsError& ex) {
    TNS_DEBUG(Esm, "[require][fail] module=%s from=%s resolved=%s: %s", moduleName.c_str(),
              callingModuleDirName.c_str(),
              fullPath != nil ? [fullPath UTF8String] : "<unresolved>", ex.what());
    ex.ThrowToV8(isolate);
  } catch (nativescript::common::Terminated& ex) {
    ex.ThrowToV8(isolate);
  }
}

Local<Object> ModuleInternal::LoadImpl(Isolate* isolate, const std::string& moduleName,
                                       const std::string& baseDir, bool& isData,
                                       const ModuleEvaluationOptions& options) {
  // The specifier goes into the key verbatim. Stripping its extension made
  // './config.js' and './config.json' the same key, so whichever loaded first
  // answered for both. Specifier spellings that differ but resolve to one file
  // ('./x' and './x.js') still share a module: they meet again at the
  // resolved-path lookup below, which is the identity that matters.
  std::string cacheKey = baseDir + "*" + moduleName;
  auto it = this->loadedModules_.find(cacheKey);

  if (it != this->loadedModules_.end()) {
    return it->second->Get(isolate);
  }

  Local<Object> moduleObj;
  std::string path;

  try {
    path = this->ResolvePath(isolate, baseDir, moduleName);
  } catch (NativeScriptException& ex) {
    // Add context about the module resolution
    std::string contextMsg = "Failed to resolve module: '" + moduleName + "'";
    contextMsg += "\n  Base directory: " + baseDir;
    contextMsg += "\n  Module name: " + moduleName;
    contextMsg += "\n\nOriginal error:\n" + ex.getMessage();

    throw NativeScriptException(isolate, contextMsg, "Error");
  }

  if (path.empty()) {
    throw NativeScriptException(isolate, "Cannot find module '" + moduleName + "'", "Error");
  }

  NSString* pathStr = [NSString stringWithUTF8String:path.c_str()];
  NSString* extension = [pathStr pathExtension];

  if ([extension isEqualToString:@"json"]) {
    isData = true;
  }

  auto it2 = this->loadedModules_.find(path);
  if (it2 != this->loadedModules_.end()) {
    return it2->second->Get(isolate);
  }

  if ([extension isEqualToString:@"mjs"] || [extension isEqualToString:@"js"]) {
    moduleObj = this->LoadModule(isolate, path, cacheKey, options);
  } else if ([extension isEqualToString:@"json"]) {
    moduleObj = this->LoadData(isolate, path);
  } else {
    // Throw an error for unsupported file extension instead of crashing
    std::string errorMsg = "Unsupported file extension: " + std::string([extension UTF8String]);
    throw NativeScriptException(errorMsg);
  }

  return moduleObj;
}

static bool NamespaceHasOwn(Isolate* isolate, Local<Context> context, Local<Object> ns,
                            const char* name) {
  return ns->HasOwnProperty(context, tns::ToV8String(isolate, name)).FromMaybe(false);
}

// The live compiled module behind a registry key, or empty.
static Local<Module> RegisteredModuleForPath(Isolate* isolate, const std::string& canonicalPath) {
  auto* registryPtr = ModuleRegistryFor(isolate);
  if (registryPtr == nullptr) {
    return Local<Module>();
  }
  auto it = registryPtr->find(canonicalPath);
  if (it == registryPtr->end()) {
    return Local<Module>();
  }
  return it->second.Get(isolate);
}

// What `require()` of an ES module hands back, per Node's
// populateCJSExportsFromESM: an explicit `module.exports` export wins outright;
// a namespace with no default export, or one that already declares
// __esModule, passes through untouched; everything else gets the facade so
// transpiled consumers reading `_mod.__esModule ? _mod.default : _mod` find the
// default. Export names are arbitrary strings, hence the own-property probes.
static Local<Value> RequireExportsForNamespace(Isolate* isolate, Local<Context> context,
                                               Local<Object> ns, const std::string& canonicalPath) {
  TryCatch tc(isolate);

  if (NamespaceHasOwn(isolate, context, ns, "module.exports")) {
    Local<Value> moduleExports;
    if (!ns->Get(context, tns::ToV8String(isolate, "module.exports")).ToLocal(&moduleExports)) {
      throw NativeScriptException(isolate, tc,
                                  "Cannot read the 'module.exports' export of " + canonicalPath);
    }
    return moduleExports;
  }

  bool hasDefault = NamespaceHasOwn(isolate, context, ns, "default");
  bool hasEsModuleMarker = NamespaceHasOwn(isolate, context, ns, "__esModule");
  if (!hasDefault || hasEsModuleMarker) {
    return ns;
  }

  Local<Module> target = RegisteredModuleForPath(isolate, canonicalPath);
  if (target.IsEmpty()) {
    // The load that produced this namespace registered the module under this
    // very key, so a miss means the registry and the namespace disagree —
    // returning the bare namespace would drop __esModule and misroute every
    // transpiled consumer downstream.
    throw NativeScriptException(
        "require() cannot build the exports facade for " + canonicalPath +
        ": the module evaluated but is absent from the registry under its canonical key");
  }

  Local<Module> facade;
  if (!GetOrCreateRequireFacade(isolate, context, target, canonicalPath).ToLocal(&facade)) {
    throw NativeScriptException("Cannot build the require() exports facade for " + canonicalPath);
  }
  return facade->GetModuleNamespace();
}

Local<Object> ModuleInternal::LoadModule(Isolate* isolate, const std::string& modulePath,
                                         const std::string& cacheKey,
                                         const ModuleEvaluationOptions& options) {
  Local<Object> moduleObj = Object::New(isolate);
  Local<Object> exportsObj = Object::New(isolate);
  Local<Context> context = isolate->GetCurrentContext();
  bool success =
      moduleObj->Set(context, tns::ToV8String(isolate, "exports"), exportsObj).FromMaybe(false);
  if (!success) {
    Log(@"Warning: Failed to set exports property on module object");
  }

  const PropertyAttribute readOnlyFlags =
      static_cast<PropertyAttribute>(PropertyAttribute::DontDelete | PropertyAttribute::ReadOnly);

  Local<v8::String> fileName = tns::ToV8String(isolate, modulePath);
  success =
      moduleObj->DefineOwnProperty(context, tns::ToV8String(isolate, "id"), fileName, readOnlyFlags)
          .FromMaybe(false);
  if (!success) {
    Log(@"Warning: Failed to set id property on module object");
  }

  std::shared_ptr<Persistent<Object>> poModuleObj =
      std::make_shared<Persistent<Object>>(isolate, moduleObj);
  TempModule tempModule(this, modulePath, cacheKey, poModuleObj);

  // Compile/load the JavaScript/ESM source
  Local<Value> scriptValue = LoadScript(isolate, modulePath, options);

  if (scriptValue.IsEmpty()) {
    throw NativeScriptException(isolate, "Script loading failed for " + modulePath);
  }

  // Check if this is an ES module
  bool isESM = IsESModule(modulePath);

  if (isESM) {
    // For ES modules, the returned value is the namespace object

    if (scriptValue.IsEmpty()) {
      throw NativeScriptException(isolate, "ES module load returned empty value " + modulePath);
    }

    if (!scriptValue->IsObject()) {
      throw NativeScriptException(isolate, "Failed to load ES module " + modulePath);
    }

    Local<Value> esmExports = RequireExportsForNamespace(isolate, context, scriptValue.As<Object>(),
                                                         CanonicalizeModulePath(modulePath));

    bool succ =
        moduleObj->Set(context, tns::ToV8String(isolate, "exports"), esmExports).FromMaybe(false);
    if (!succ) {
      Log(@"Warning: Failed to set exports property after module execution");
    }

    tempModule.SaveToCache();
    return moduleObj;
  }

  // Check if this is the main application bundle (webpack-style IIFE)
  std::string appPath = RuntimeConfig.ApplicationPath;
  std::string bundlePath = appPath + "/bundle.js";

  if (modulePath == bundlePath) {
    // Main application bundle is a webpack-style IIFE that executes immediately
    // It doesn't return a function, so we just create an empty exports object
    tempModule.SaveToCache();
    return moduleObj;
  }

  // Classic CommonJS path – expect a factory function.
  if (!scriptValue->IsFunction()) {
    throw NativeScriptException(isolate,
                                "Expected module factory to be a function for " + modulePath);
  }
  v8::Local<v8::Function> moduleFunc = scriptValue.As<v8::Function>();

  {
    TryCatch tc(isolate);
    // moduleFunc = script->Run(context).ToLocalChecked().As<v8::Function>();
    if (tc.HasCaught()) {
      throw NativeScriptException(isolate, tc, "Error running script " + modulePath);
    }
  }

  std::string parentDir = [[[NSString stringWithUTF8String:modulePath.c_str()]
      stringByDeletingLastPathComponent] UTF8String];

  // Shorten the parentDir for GetRequireFunction to avoid V8 parsing issues with long paths
  std::string shortParentDir;
  if (parentDir.length() >= RuntimeConfig.ApplicationPath.length() &&
      parentDir.compare(0, RuntimeConfig.ApplicationPath.length(), RuntimeConfig.ApplicationPath) ==
          0) {
    shortParentDir = "/app" + parentDir.substr(RuntimeConfig.ApplicationPath.length());
  } else {
    // Fallback: use the entire path if it doesn't start with ApplicationPath
    shortParentDir = parentDir;
  }

  // A module's own require inherits the options it was loaded under, so a
  // pumping require stays pumping — with the same deadline and timeout
  // behavior — all the way down its dependency tree.
  Local<v8::Function> require = GetRequireFunction(isolate, shortParentDir, options);
  // Use full paths for __filename and __dirname to match module.id
  Local<Value> requireArgs[5]{moduleObj, exportsObj, require,
                              tns::ToV8String(isolate, modulePath.c_str()),
                              tns::ToV8String(isolate, parentDir.c_str())};

  success = moduleObj->Set(context, tns::ToV8String(isolate, "require"), require).FromMaybe(false);
  if (!success) {
    Log(@"Warning: Failed to set require property on module object");
  }

  {
    TryCatch tc(isolate);
    Local<Value> result;
    Local<Object> thiz = Object::New(isolate);

    success =
        moduleFunc->Call(context, thiz, sizeof(requireArgs) / sizeof(Local<Value>), requireArgs)
            .ToLocal(&result);
    if (!success || tc.HasCaught()) {
      Runtime* runtime = Runtime::GetRuntime(isolate);
      if (tc.HasTerminated() || isolate->IsExecutionTerminating() ||
          (runtime != nullptr && runtime->IsTerminationRequested())) {
        throw NativeScriptException("Module evaluation interrupted by isolate termination: " +
                                    modulePath);
      }
      throw NativeScriptException(isolate, tc, "Error calling module function");
    }
  }

  tempModule.SaveToCache();
  return moduleObj;
}

Local<Object> ModuleInternal::LoadData(Isolate* isolate, const std::string& modulePath) {
  Local<Object> json;

  std::string jsonData = tns::ReadText(modulePath);

  Local<v8::String> jsonStr = tns::ToV8String(isolate, jsonData);

  Local<Context> context = isolate->GetCurrentContext();
  TryCatch tc(isolate);
  MaybeLocal<Value> maybeValue = JSON::Parse(context, jsonStr);
  if (maybeValue.IsEmpty() || tc.HasCaught()) {
    std::string errMsg = "Cannot parse JSON file " + modulePath;
    throw NativeScriptException(isolate, tc, errMsg);
  }

  Local<Value> value = maybeValue.ToLocalChecked();
  if (!value->IsObject()) {
    std::string errMsg = "JSON is not valid, file=" + modulePath;
    throw NativeScriptException(errMsg);
  }

  json = value.As<Object>();

  this->loadedModules_.emplace(modulePath, std::make_shared<Persistent<Object>>(isolate, json));

  return json;
}

Local<Value> ModuleInternal::LoadScript(Isolate* isolate, const std::string& path,
                                        const ModuleEvaluationOptions& options) {
  std::string canonicalPath = NormalizePath(path);

  if (IsESModule(canonicalPath)) {
    // Treat all .mjs files as standard ES modules. require()'s default route
    // cannot wait: an async graph is refused rather than pumped.
    return ModuleInternal::LoadESModule(isolate, canonicalPath, options);
  }

  Local<Script> script = ModuleInternal::LoadClassicScript(isolate, canonicalPath);

  if (script.IsEmpty()) {
    throw NativeScriptException(isolate, "Classic script compilation failed for " + canonicalPath);
  }

  // run it and return the value with proper exception handling
  Local<Context> context = isolate->GetCurrentContext();
  TryCatch tc(isolate);
  Local<Value> result;

  if (!script->Run(context).ToLocal(&result)) {
    if (RuntimeConfig.IsDebug) {
      Log(@"***** JavaScript exception occurred *****");
      Log(@"Error executing script: %s", canonicalPath.c_str());
      if (tc.HasCaught()) {
        tns::LogError(isolate, tc);
      }
    }
    if (tc.HasCaught()) {
      throw NativeScriptException(isolate, tc, "Cannot execute script " + canonicalPath);
    }
    throw NativeScriptException(isolate, "Script execution failed for " + canonicalPath);
  }

  return result;
}

Local<Script> ModuleInternal::LoadClassicScript(Isolate* isolate, const std::string& path) {
  std::string canonicalPath = NormalizePath(path);

  // Ensure the resolved path maps to an actual regular file before attempting
  // to read/compile it.  This prevents `ReadModule` from aborting the process
  // when given a directory or non-existent path.
  struct stat st;
  if (stat(canonicalPath.c_str(), &st) != 0 || !S_ISREG(st.st_mode)) {
    throw NativeScriptException("Cannot find module " + canonicalPath);
  }

  auto context = isolate->GetCurrentContext();
  const std::string url = ReportedModuleUrl(canonicalPath);

  // wrap & cache lookup
  Local<v8::String> sourceText = ModuleInternal::WrapModuleContent(isolate, canonicalPath);
  auto* cacheData =
      ModuleInternal::LoadScriptCache(canonicalPath, ScriptCacheKind::kClassicScript, st.st_mtime);

  // note: is_module=false here
  Local<v8::String> urlString;
  if (!v8::String::NewFromUtf8(isolate, url.c_str(), NewStringType::kNormal).ToLocal(&urlString)) {
    throw NativeScriptException(isolate, "Failed to create URL string for script " + canonicalPath);
  }

  ScriptOrigin origin(urlString,
                      0,      // line offset
                      0,      // column offset
                      false,  // shared_cross_origin
                      -1,     // script_id
                      Local<Value>(),
                      false,  // is_opaque
                      false,  // is_wasm
                      false   // is_module
  );
  ScriptCompiler::Source source(sourceText, origin, cacheData);

  auto opts = cacheData ? ScriptCompiler::kConsumeCodeCache : ScriptCompiler::kNoCompileOptions;

  TryCatch tc(isolate);
  Local<Script> script;
  if (!ScriptCompiler::Compile(context, &source, opts).ToLocal(&script) || tc.HasCaught()) {
    if (RuntimeConfig.IsDebug) {
      Log(@"***** JavaScript exception occurred *****");
      Log(@"Error compiling classic script: %s", canonicalPath.c_str());
      if (tc.HasCaught()) {
        tns::LogError(isolate, tc);
      }
    }
    throw NativeScriptException(isolate, tc, "Cannot compile script " + canonicalPath);
  }

  // A rejected blob is stale; leaving it would cost a full compile per launch.
  if (cacheData == nullptr || source.GetCachedData()->rejected) {
    ModuleInternal::QueueScriptCache(isolate, script->GetUnboundScript(), canonicalPath,
                                     st.st_mtime);
  }

  return script;
}

MaybeLocal<Module> ModuleInternal::CompileFileEsModule(Isolate* isolate, const std::string& path,
                                                       const std::string& query) {
  std::string canonicalPath = NormalizePath(path);

  struct stat st;
  if (stat(canonicalPath.c_str(), &st) != 0 || !S_ISREG(st.st_mode)) {
    throw NativeScriptException("Cannot find module " + canonicalPath);
  }

  const std::string url = ReportedModuleUrl(canonicalPath + query);

  Local<v8::String> sourceText = ModuleInternal::WrapModuleContent(isolate, canonicalPath);
  auto* cacheData =
      ModuleInternal::LoadScriptCache(canonicalPath, ScriptCacheKind::kEsModule, st.st_mtime);

  Local<v8::String> urlString;
  if (!v8::String::NewFromUtf8(isolate, url.c_str(), NewStringType::kNormal).ToLocal(&urlString)) {
    throw NativeScriptException(isolate,
                                "Failed to create URL string for ES module " + canonicalPath);
  }

  ScriptOrigin origin(urlString, 0, 0, false, -1, Local<Value>(), false, false,
                      true  // ← is_module
  );
  ScriptCompiler::Source source(sourceText, origin, cacheData);

  Local<Module> module;
  MaybeLocal<Module> maybeMod = ScriptCompiler::CompileModule(
      isolate, &source,
      cacheData ? ScriptCompiler::kConsumeCodeCache : ScriptCompiler::kNoCompileOptions);
  if (!maybeMod.ToLocal(&module)) {
    return MaybeLocal<Module>();
  }

  if (cacheData == nullptr || source.GetCachedData()->rejected) {
    ModuleInternal::QueueScriptCache(isolate, module->GetUnboundModuleScript(), canonicalPath,
                                     st.st_mtime);
  }

  return maybeMod;
}

// The shared probe behind both entry-evaluation queries: a registry hit plus
// Evaluate(), which hands back the SAME capability promise rather than
// re-running anything, so it is cheap enough to call from a pump loop.
static MaybeLocal<Promise> EntryEvaluationPromise(Isolate* isolate, const std::string& path) {
  if (!IsESModule(path) && !IsHttpModulePath(path)) {
    return MaybeLocal<Promise>();
  }
  auto* registryPtr = ModuleRegistryFor(isolate);
  if (registryPtr == nullptr) {
    return MaybeLocal<Promise>();
  }
  std::string canonicalPath = CanonicalizeModulePath(path);
  auto it = registryPtr->find(canonicalPath);
  if (it == registryPtr->end()) {
    return MaybeLocal<Promise>();
  }
  Local<Module> mod = it->second.Get(isolate);
  // A TLA-parked module reports kEvaluated while its promise is still
  // pending, so the status is the gate to *having* a promise, never to its
  // state.
  if (mod.IsEmpty() || mod->GetStatus() != Module::kEvaluated) {
    return MaybeLocal<Promise>();
  }
  TryCatch tc(isolate);
  Local<Context> context = isolate->GetCurrentContext();
  Local<Value> result;
  if (!mod->Evaluate(context).ToLocal(&result) || !result->IsPromise()) {
    return MaybeLocal<Promise>();
  }
  return MaybeLocal<Promise>(result.As<Promise>());
}

MaybeLocal<Promise> ModuleInternal::PendingEntryEvaluation(Isolate* isolate,
                                                           const std::string& path) {
  Local<Promise> promise;
  if (!EntryEvaluationPromise(isolate, path).ToLocal(&promise)) {
    return MaybeLocal<Promise>();
  }
  if (promise->State() != Promise::kPending) {
    return MaybeLocal<Promise>();
  }
  return MaybeLocal<Promise>(promise);
}

EntryEvaluationState ModuleInternal::PollEntryEvaluation(Isolate* isolate, const std::string& path,
                                                         std::string* rejectionReason) {
  Local<Promise> promise;
  if (!EntryEvaluationPromise(isolate, path).ToLocal(&promise)) {
    return EntryEvaluationState::kNone;
  }
  switch (promise->State()) {
    case Promise::kPending:
      return EntryEvaluationState::kPending;
    case Promise::kFulfilled:
      return EntryEvaluationState::kFulfilled;
    case Promise::kRejected:
      break;
  }
  if (rejectionReason != nullptr) {
    Local<Value> reason = promise->Result();
    *rejectionReason = reason.IsEmpty() ? "<no reason>" : tns::ToString(isolate, reason);
  }
  return EntryEvaluationState::kRejected;
}

// Phase diagnostics for one module's trip through the loader.
static void LogEsmPhase(const std::string& canonicalPath, const char* phase, const char* status,
                        const char* classification = "", const char* extra = "") {
  if (classification && classification[0] != '\0') {
    if (extra && extra[0] != '\0') {
      TNS_DEBUG(Esm, "[%s][%s][%s] %s %s", phase, status, classification, canonicalPath.c_str(),
                extra);
    } else {
      TNS_DEBUG(Esm, "[%s][%s][%s] %s", phase, status, classification, canonicalPath.c_str());
    }
  } else {
    if (extra && extra[0] != '\0') {
      TNS_DEBUG(Esm, "[%s][%s] %s %s", phase, status, canonicalPath.c_str(), extra);
    } else {
      TNS_DEBUG(Esm, "[%s][%s] %s", phase, status, canonicalPath.c_str());
    }
  }
}

// `require()` cannot wait, so an async graph is refused rather than evaluated.
// Never evicts: the module is perfectly loadable through import().
[[noreturn]] static void ThrowAsyncGraphRefusal(const std::string& canonicalPath) {
  LogEsmPhase(canonicalPath, "evaluate", "refused", "async-graph");
  throw NativeScriptException("require() cannot load ES module '" + canonicalPath +
                              "': the module graph contains top-level await. Use import() or "
                              "createPumpingRequire from ns:module instead.");
}

// The pump advances the loop by running tasks and draining microtasks, and
// neither can happen re-entrantly: V8 ignores a microtask checkpoint while the
// isolate is already draining the queue, so a graph whose top-level await
// resumes through a promise reaction can never settle from here. Refused
// before evaluation, like the strict refusal, so the graph stays instantiated
// and import() can still load it.
[[noreturn]] static void ThrowMicrotaskPumpRefusal(const std::string& canonicalPath) {
  LogEsmPhase(canonicalPath, "evaluate", "refused", "microtask-context");
  throw NativeScriptException(
      "createPumpingRequire cannot settle module graph '" + canonicalPath +
      "' from inside a microtask (after an await or inside a promise callback): the event loop "
      "cannot be pumped re-entrantly. Call it from a task context, or use import().");
}

// Evicts the module and surfaces the rejection reason. Always throws — debug
// adds the modal and the detailed log, never recovery.
[[noreturn]] static void ThrowModuleEvaluationRejection(Isolate* isolate, Local<Promise> promise,
                                                        TryCatch& tc,
                                                        const std::string& canonicalPath) {
  RemoveModuleFromRegistry(isolate, canonicalPath);
  LogEsmPhase(canonicalPath, "evaluate", "promise-rejected");

  // Reason extraction runs in every build. A release build that can only say
  // "a module evaluation rejected", without naming which module or why, is a
  // release build that cannot be diagnosed; debug adds the modal and the
  // verbose log on top of this, never a different message.
  std::string errorMessage;
  std::string stackTrace;

  Local<Value> reason = promise->State() == Promise::kRejected ? promise->Result() : Local<Value>();
  if (!reason.IsEmpty()) {
    Local<Context> context = isolate->GetCurrentContext();
    if (reason->IsObject()) {
      Local<Object> errorObj = reason.As<Object>();

      Local<Value> messageVal;
      if (errorObj->Get(context, tns::ToV8String(isolate, "message")).ToLocal(&messageVal) &&
          messageVal->IsString()) {
        errorMessage = tns::ToString(isolate, messageVal);
      }

      Local<Value> stackVal;
      if (errorObj->Get(context, tns::ToV8String(isolate, "stack")).ToLocal(&stackVal) &&
          stackVal->IsString()) {
        stackTrace = ReplaceAll(tns::ToString(isolate, stackVal), RuntimeConfig.BaseDir, "");
      }
    } else {
      Local<v8::String> reasonStr;
      if (reason->ToString(context).ToLocal(&reasonStr)) {
        errorMessage = tns::ToString(isolate, reasonStr);
      }
    }
  }

  if (RuntimeConfig.IsDebug) {
    const std::string displayMessage =
        errorMessage.empty() ? "Module evaluation promise rejected" : errorMessage;
    Log(@"NativeScript encountered a fatal error: %s", displayMessage.c_str());
    if (!stackTrace.empty()) {
      Log(@"JavaScript stack trace:\n%s", stackTrace.c_str());
    }
    if (tc.HasCaught()) {
      tns::LogError(isolate, tc);
    }
    Log(@"***** End stack trace - Fix to continue *****");

    std::string modalStack = stackTrace.empty()
                                 ? tns::GetSmartStackTrace(isolate)
                                 : tns::RemapStackTraceIfAvailable(isolate, stackTrace);
    if (tns::LogCategoryEnabled(tns::LogCategory::Esm)) {
      std::string stackPreview =
          modalStack.size() > 240 ? modalStack.substr(0, 240) + "…" : modalStack;
      TNS_DEBUG(Esm, "[evaluate][promise-rejected:detail] path=%s message=%s stack=%s",
                canonicalPath.c_str(), displayMessage.c_str(), stackPreview.c_str());
    }
    NativeScriptException::ShowErrorModal(isolate, "Uncaught JavaScript Exception", displayMessage,
                                          modalStack);
    LogEsmPhase(canonicalPath, "evaluate", "promise-rejected-handled");
  }

  // One failure, carrying both halves, in both builds. The spliced text names
  // the module and the reason for boundaries that read a message; arming the
  // original reason first means the exception also carries the actual JS error,
  // so its class and its own properties survive to any boundary that re-arms it
  // through ReThrowToV8. Choosing one or the other would lose a boundary.
  std::string detail = "Module evaluation promise rejected: " + canonicalPath;
  if (!errorMessage.empty()) {
    detail += " — ";
    detail += errorMessage;
  }
  if (!tc.HasCaught() && !reason.IsEmpty()) {
    isolate->ThrowException(reason);
  }
  throw NativeScriptException(isolate, tc, detail);
}

MaybeLocal<Promise> EvaluateModuleGraph(Isolate* isolate, Local<Context> context,
                                        Local<Module> module, const std::string& canonicalPath,
                                        const ModuleEvaluationOptions& options) {
  if (options.policy == ModuleEvaluationPolicy::kSyncStrict) {
    if (module->IsGraphAsync()) {
      // Refusing before evaluation leaves the graph at kInstantiated, so a
      // later import() can still evaluate it, and keeps this diagnosis ahead
      // of whatever runtime error the graph would have produced first.
      ThrowAsyncGraphRefusal(canonicalPath);
    }
    if (module->GetStatus() == Module::kEvaluating) {
      // Re-entered through a cycle while the graph is still on the stack; its
      // namespace holds whatever has been initialized so far.
      return MaybeLocal<Promise>();
    }
  }

  if (options.policy == ModuleEvaluationPolicy::kSyncPumping && module->IsGraphAsync() &&
      MicrotasksScope::IsRunningMicrotasks(isolate)) {
    // Only an async graph needs the pump; a synchronous one settles on its own
    // and stays legal from anywhere. Entry modules also arrive here, but from
    // native at task level, so they never trip this.
    ThrowMicrotaskPumpRefusal(canonicalPath);
  }

  LogEsmPhase(canonicalPath, "evaluate", "begin");
  TryCatch tcEval(isolate);
  Local<Value> result;
  if (!module->Evaluate(context).ToLocal(&result)) {
    RemoveModuleFromRegistry(isolate, canonicalPath);
    // Same rule as the pump below: a termination outranks any failure detail,
    // and reading the TryCatch as an error would run JS on the dying isolate.
    Runtime* runtime = Runtime::GetRuntime(isolate);
    if (tcEval.HasTerminated() || isolate->IsExecutionTerminating() ||
        (runtime != nullptr && runtime->IsTerminationRequested())) {
      LogEsmPhase(canonicalPath, "evaluate", "terminated");
      throw NativeScriptException("Module evaluation interrupted by isolate termination: " +
                                  canonicalPath);
    }
    const char* classification = "unknown";
    if (tcEval.HasCaught()) {
      Local<Message> msg = tcEval.Message();
      if (!msg.IsEmpty()) {
        v8::String::Utf8Value w(isolate, msg->Get());
        if (*w) {
          std::string m(*w);
          if (m.find("is not defined") != std::string::npos)
            classification = "reference";
          else if (m.find("TypeError") != std::string::npos)
            classification = "type";
          else if (m.find("Cannot read properties") != std::string::npos)
            classification = "type-nullish";
        }
      }
    }
    LogEsmPhase(canonicalPath, "evaluate", "fail", classification);
    if (RuntimeConfig.IsDebug) {
      Log(@"***** JavaScript exception occurred *****");
      Log(@"Error evaluating ES module: %s", canonicalPath.c_str());
      if (tcEval.HasCaught()) {
        tns::LogError(isolate, tcEval);
      }
    }
    throw NativeScriptException(isolate, tcEval, "Cannot evaluate module " + canonicalPath);
  }
  LogEsmPhase(canonicalPath, "evaluate", "ok");

  if (!result->IsPromise()) {
    return MaybeLocal<Promise>();
  }
  LogEsmPhase(canonicalPath, "evaluate", "promise");
  Local<Promise> promise = result.As<Promise>();

  if (options.policy == ModuleEvaluationPolicy::kAsync) {
    return promise;
  }

  TryCatch promiseTc(isolate);

  if (options.policy == ModuleEvaluationPolicy::kSyncStrict) {
    Promise::PromiseState state = promise->State();
    if (state == Promise::kRejected) {
      ThrowModuleEvaluationRejection(isolate, promise, promiseTc, canonicalPath);
    }
    if (state == Promise::kPending) {
      // V8 guarantees a settled capability for a graph that reported
      // !IsGraphAsync, so reaching here means the graph classification and the
      // evaluation disagree — never paper over it with a half-initialized
      // namespace.
      throw NativeScriptException("ES module " + canonicalPath +
                                  " left its evaluation promise pending on a graph reported as "
                                  "synchronous");
    }
    LogEsmPhase(canonicalPath, "evaluate", "promise-resolved");
    return MaybeLocal<Promise>();
  }

  // Top-level await can depend on native async work such as fetch(), which requires
  // both V8 microtasks and the Cocoa run loop to advance. Returning early here would
  // let dynamic-import callers continue before the module finished evaluating.
  // An await whose resolution arrives as a v8 foreground task (e.g.
  // Atomics.waitAsync, streaming compilation) never settles from
  // checkpoints alone; JS frames are on the stack, so like the inspector
  // pause loops only nestable tasks may run here.
  Runtime* runtime = Runtime::GetRuntime(isolate);
  std::shared_ptr<EventLoop> eventLoop = runtime != nullptr ? runtime->GetEventLoop() : nullptr;

  auto pumpAsyncProgress = [&]() {
    if (eventLoop != nullptr) {
      eventLoop->RunNestableV8Tasks();
    }
    isolate->PerformMicrotaskCheckpoint();
    if (options.pumpRunLoop) {
      @autoreleasepool {
        NSRunLoop* runLoop =
            [NSThread isMainThread] ? [NSRunLoop mainRunLoop] : [NSRunLoop currentRunLoop];
        NSDate* sliceDeadline = [NSDate dateWithTimeIntervalSinceNow:0.01];
        [runLoop runMode:NSDefaultRunLoopMode beforeDate:sliceDeadline];
      }
      isolate->PerformMicrotaskCheckpoint();
    }
  };

  NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:options.deadlineSeconds];
  bool settled = false;

  // Termination outranks a settled result and a timeout alike. Handing back a
  // namespace would send the caller on to run more JS — enabling a queue,
  // draining messages — on an isolate V8 has already been told to stop, and
  // reporting a timeout would name a reason that is not the real one.
  //
  // Three signals are consulted: V8 only reports a termination it has already
  // materialized, which needs JS to run, and a graph parked on a promise
  // nothing settles never gives it any; one that materialized inside a
  // checkpoint lands in promiseTc. Message-only exception: building a V8
  // error on a terminating isolate is not allowed.
  auto throwIfTerminating = [&]() {
    if (!promiseTc.HasTerminated() && !isolate->IsExecutionTerminating() &&
        (runtime == nullptr || !runtime->IsTerminationRequested())) {
      return;
    }
    LogEsmPhase(canonicalPath, "evaluate", "terminated");
    // Probed, not consumed: only a still-pending promise leaves a
    // half-evaluated module in the registry. One that already settled is
    // complete, and evicting it would throw away a good entry for no reason
    // — the result simply goes unused.
    if (promise->State() == Promise::kPending) {
      RemoveModuleFromRegistry(isolate, canonicalPath);
    }
    throw NativeScriptException("Module evaluation interrupted by isolate termination: " +
                                canonicalPath);
  };

  // State is checked before the first pump: a synchronous graph's
  // evaluation promise is already settled when Evaluate() returns, so it
  // exits here without paying for a runloop slice.
  while (!promiseTc.HasCaught()) {
    throwIfTerminating();

    Promise::PromiseState state = promise->State();
    if (state != Promise::kPending) {
      settled = true;
      if (state == Promise::kRejected) {
        ThrowModuleEvaluationRejection(isolate, promise, promiseTc, canonicalPath);
      }
      LogEsmPhase(canonicalPath, "evaluate", "promise-resolved");
      break;
    }

    if ([deadline timeIntervalSinceNow] <= 0) {
      break;
    }

    pumpAsyncProgress();
    if (!options.pumpRunLoop) {
      usleep(1000);  // 1ms delay for non-HTTP top-level await polling
    }
  }

  // The loop leaves through its condition when a pump materializes the
  // termination, and through the deadline when the request arrived during the
  // final slice.
  throwIfTerminating();

  if (!settled && promise->State() == Promise::kPending) {
    LogEsmPhase(canonicalPath, "evaluate", "promise-timeout");
    if (options.timeoutBehavior == ModuleEvaluationOptions::TimeoutBehavior::kThrow) {
      RemoveModuleFromRegistry(isolate, canonicalPath);
      // Throw even in debug so the TLA timeout reason flows
      // through `ModuleInternal::RunModule`'s catch handler and
      // into the rejected promise the JS dev client observes —
      // a silent empty namespace here would surface only as a
      // generic "failed to import" with no clue that TLA had
      // timed out.
      if (RuntimeConfig.IsDebug) {
        Log(@"***** JavaScript exception occurred *****");
        Log(@"Top-level await timed out for ES module: %s", canonicalPath.c_str());
        Log(@"***** Debug mode - surfacing as exception so HMR dev session sees the reason *****");
      }

      throw NativeScriptException("Top-level await timed out for ES module " + canonicalPath);
    }
  }

  return MaybeLocal<Promise>();
}

// A pumped graph walk bails on a termination request but reports nothing;
// what follows it would compile, fetch synchronously or evaluate on an
// isolate that must not run anything more.
static void ThrowIfLoadInterruptedByTermination(Isolate* isolate,
                                                const std::string& canonicalPath) {
  Runtime* runtime = Runtime::GetRuntime(isolate);
  if (!isolate->IsExecutionTerminating() &&
      (runtime == nullptr || !runtime->IsTerminationRequested())) {
    return;
  }
  LogEsmPhase(canonicalPath, "load", "terminated");
  throw NativeScriptException("Module evaluation interrupted by isolate termination: " +
                              canonicalPath);
}

Local<Value> ModuleInternal::LoadESModule(Isolate* isolate, const std::string& path,
                                          const ModuleEvaluationOptions& options) {
  const std::string httpUrl = NormalizeHttpModuleUrl(path);
  bool isHttpModule = !httpUrl.empty();
  std::string canonicalPath =
      isHttpModule ? CanonicalizeNormalizedHttpUrlKey(httpUrl) : NormalizePath(path);
  std::string requestPath = isHttpModule ? httpUrl : canonicalPath;
  auto context = isolate->GetCurrentContext();
  SyncModuleLoadScope syncLoad(isolate);
  auto* registryPtr = ModuleRegistryFor(isolate);
  if (registryPtr == nullptr) {
    return Local<Value>();
  }
  auto& registry = *registryPtr;

  auto describeModuleStatus = [](Module::Status status) -> const char* {
    switch (status) {
      case Module::kUninstantiated:
        return "uninstantiated";
      case Module::kInstantiating:
        return "instantiating";
      case Module::kInstantiated:
        return "instantiated";
      case Module::kEvaluating:
        return "evaluating";
      case Module::kEvaluated:
        return "evaluated";
      case Module::kErrored:
        return "errored";
    }

    return "unknown";
  };

  Local<Module> reusedModule;
  auto existingIt = registry.find(canonicalPath);
  if (existingIt != registry.end()) {
    Local<Module> existing = existingIt->second.Get(isolate);
    if (existing.IsEmpty()) {
      TNS_DEBUG(Esm, "[cache] dropping empty registry entry %s", canonicalPath.c_str());
      RemoveModuleFromRegistry(isolate, canonicalPath);
    } else {
      Module::Status existingStatus = existing->GetStatus();
      TNS_DEBUG(Esm, "[cache] hit %s status=%s", canonicalPath.c_str(),
                describeModuleStatus(existingStatus));
      if (existingStatus == Module::kErrored) {
        RemoveModuleFromRegistry(isolate, canonicalPath);
      } else if (existingStatus == Module::kEvaluated) {
        // A top-level-await graph reports kEvaluated while its capability
        // promise is still pending, so the namespace here may be in its TDZ;
        // require() refuses the graph whatever the load order, matching Node.
        if (options.policy == ModuleEvaluationPolicy::kSyncStrict && existing->IsGraphAsync()) {
          ThrowAsyncGraphRefusal(canonicalPath);
        }
        return existing->GetModuleNamespace();
      } else if (existingStatus == Module::kUninstantiated ||
                 existingStatus == Module::kInstantiated) {
        // Recompiling would mint a second module identity while importers
        // still hold this one; reuse it and let InstantiateModule below
        // no-op (kInstantiated) or link it (kUninstantiated).
        reusedModule = existing;
      }
    }
  }

  auto logPhase = [&canonicalPath](const char* phase, const char* status,
                                   const char* classification = "", const char* extra = "") {
    LogEsmPhase(canonicalPath, phase, status, classification, extra);
  };
  Local<Module> module;
  if (!reusedModule.IsEmpty()) {
    logPhase("compile", "reuse-registry");
    module = reusedModule;
  } else if (isHttpModule) {
    logPhase("compile", "delegate-http");
    // Async-pipeline pre-pass: fetch + compile the entry's transitive
    // closure with concurrent background fetches, pumping this thread's
    // runloop until the graph settles (the "manual runloop until settled"
    // boot handoff for static HTTP entries). Afterwards the load below is a
    // registry hit and instantiation resolves as pure lookup. On timeout or
    // partial coverage the legacy synchronous path still owns correctness.
    RunModuleGraphLoadPumped(isolate, context, ModuleGraphRoot::HttpUrl(requestPath),
                             kModuleEvaluateDeadlineSeconds);
    ThrowIfLoadInterruptedByTermination(isolate, canonicalPath);
    MaybeLocal<Module> maybeMod = LoadHttpModuleForUrl(isolate, context, requestPath);
    if (!maybeMod.ToLocal(&module)) {
      logPhase("compile", "fail", "http-loader");
      throw NativeScriptException("Cannot load ES module " + canonicalPath);
    }
    logPhase("compile", "ok", "http-loader");

    if (module->GetStatus() == Module::kEvaluated) {
      return module->GetModuleNamespace();
    }
  } else {
    logPhase("compile", "begin");
    // Discovery pre-pass for local roots too: a local graph can reach HTTP
    // edges, and without this they hit the resolver cold and fetch serially,
    // one blocking request at a time. The walk compiles and registers the
    // whole closure up front, so instantiation resolves as pure lookup. A
    // graph of small local files settles inside the call; large ones load in
    // the background while this waits, running no timers or other JS.
    //
    // The deadline is the FETCH bound, independent of the evaluation policy's
    // settle window: a strict require refuses an async EVALUATION, not an
    // async fetch, so it legitimately waits here and then evaluates
    // synchronously.
    RunModuleGraphLoadPumped(isolate, context, ModuleGraphRoot::FilePath(canonicalPath),
                             kModuleEvaluateDeadlineSeconds);
    ThrowIfLoadInterruptedByTermination(isolate, canonicalPath);
    auto walkedIt = registry.find(canonicalPath);
    if (walkedIt != registry.end()) {
      Local<Module> walked = walkedIt->second.Get(isolate);
      if (!walked.IsEmpty() && walked->GetStatus() != Module::kErrored) {
        module = walked;
      }
    }

    if (module.IsEmpty()) {
      TryCatch tcCompile(isolate);
      MaybeLocal<Module> maybeMod = ModuleInternal::CompileFileEsModule(isolate, canonicalPath);

      if (!maybeMod.ToLocal(&module)) {
        // Attempt classification heuristics
        const char* classification = "unknown";
        if (tcCompile.HasCaught()) {
          Local<Message> msg = tcCompile.Message();
          if (!msg.IsEmpty()) {
            v8::String::Utf8Value w(isolate, msg->Get());
            if (*w) {
              std::string m(*w);
              if (m.find("Unexpected token") != std::string::npos ||
                  m.find("SyntaxError") != std::string::npos)
                classification = "syntax";
              else if (m.find("Cannot use import statement outside a module") != std::string::npos)
                classification = "not-a-module";
            }
          }
        }
        logPhase("compile", "fail", classification);
        if (RuntimeConfig.IsDebug) {
          Log(@"***** JavaScript exception occurred *****");
          Log(@"Error compiling ES module: %s", canonicalPath.c_str());
          if (tcCompile.HasCaught()) {
            tns::LogError(isolate, tcCompile);
          }
        }
        throw NativeScriptException(isolate, tcCompile,
                                    "Cannot compile ES module " + canonicalPath);
      }
    }
    logPhase("compile", "ok");

    // Register for resolution callback
    auto it = registry.find(canonicalPath);
    if (requestPath != canonicalPath || path != canonicalPath) {
      TNS_DEBUG(Esm, "[register] raw=%s request=%s canonical=%s existing=%s", path.c_str(),
                requestPath.c_str(), canonicalPath.c_str(), it != registry.end() ? "yes" : "no");
    }
    registry[canonicalPath].Reset(isolate, module);
    IndexModuleForIsolate(isolate, canonicalPath, module, canonicalPath);
  }

  // 5) Instantiate (link) with its own TryCatch
  logPhase("instantiate", "begin");
  {
    TryCatch tcLink(isolate);
    bool linked = module->InstantiateModule(context, &ResolveModuleCallback).FromMaybe(false);

    if (!linked) {
      RemoveModuleFromRegistry(isolate, canonicalPath);
      Runtime* runtime = Runtime::GetRuntime(isolate);
      if (tcLink.HasTerminated() || isolate->IsExecutionTerminating() ||
          (runtime != nullptr && runtime->IsTerminationRequested())) {
        logPhase("instantiate", "terminated");
        throw NativeScriptException("Module evaluation interrupted by isolate termination: " +
                                    canonicalPath);
      }
      const char* classification = "unknown";
      if (tcLink.HasCaught()) {
        Local<Message> msg = tcLink.Message();
        if (!msg.IsEmpty()) {
          v8::String::Utf8Value w(isolate, msg->Get());
          if (*w) {
            std::string m(*w);
            if (m.find("Cannot find module") != std::string::npos ||
                m.find("failed to resolve module specifier") != std::string::npos)
              classification = "resolve";
            else if (m.find("does not provide an export named") != std::string::npos)
              classification = "link-export";
          }
        }
      }
      logPhase("instantiate", "fail", classification);
      if (RuntimeConfig.IsDebug) {
        Log(@"***** JavaScript exception occurred *****");
        Log(@"Error instantiating module: %s", canonicalPath.c_str());
        if (tcLink.HasCaught()) {
          tns::LogError(isolate, tcLink);
        }
      }
      if (tcLink.HasCaught()) {
        throw NativeScriptException(isolate, tcLink, "Cannot instantiate module " + canonicalPath);
      }
      // V8 gave no exception object—throw plain text
      throw NativeScriptException(isolate, "Cannot instantiate module " + canonicalPath);
    }
  }
  logPhase("instantiate", "ok");

  // 6) Evaluate the graph under the caller's policy.
  EvaluateModuleGraph(isolate, context, module, canonicalPath, options);
  // 7) Return the namespace
  return module->GetModuleNamespace();
}

MaybeLocal<Value> ModuleInternal::RunScriptString(Isolate* isolate, Local<Context> context,
                                                  const std::string scriptString) {
  ScriptCompiler::CompileOptions options = ScriptCompiler::kNoCompileOptions;
  ScriptCompiler::Source source(tns::ToV8String(isolate, scriptString));
  TryCatch tc(isolate);

  // Handle script compilation safely
  Local<Script> script;
  if (!ScriptCompiler::Compile(context, &source, options).ToLocal(&script)) {
    // Compilation failed - return empty MaybeLocal to indicate failure
    return MaybeLocal<Value>();
  }

  MaybeLocal<Value> result = script->Run(context);
  return result;
}

void ModuleInternal::RunScript(Isolate* isolate, std::string script) {
  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  Local<Context> context = cache->GetContext();
  Local<Object> globalObject = context->Global();
  Local<Value> requireObj;
  bool success = globalObject->Get(context, ToV8String(isolate, "require")).ToLocal(&requireObj);
  if (!success || !requireObj->IsFunction()) {
    Log(@"Warning: Failed to get require function from global object in RunScript");
    return;
  }
  this->RunScriptString(isolate, context, script);
}

v8::Local<v8::String> ModuleInternal::WrapModuleContent(v8::Isolate* isolate,
                                                        const std::string& path) {
  // For classical scripts we wrap the source into the CommonJS factory function
  // but for ES modules (".mjs") we must leave the source intact so that the
  // V8 parser can recognise the "export"/"import" syntax. Wrapping an ES module
  // in a function expression would turn those top-level keywords into syntax
  // errors (e.g. `export *` → "Unexpected token '*'").

  // Check if this is an .mjs file but NOT a .mjs.map file
  if (IsESModule(path)) {
    // Read raw text without wrapping. A worker entry needs no preamble: module
    // scope nests inside global scope, so `self`, `postMessage`, `close`,
    // `importScripts` and `console` already resolve to the worker globals.
    // Declaring them instead shifted every stack line number by the length of
    // the preamble and made an entry with its own `const self` a SyntaxError.
    return tns::ToV8String(isolate, tns::ReadText(path));
  }

  // Check if this is the main application bundle (webpack-style IIFE)
  // Main bundles typically end with "bundle.js" and are in the app root
  std::string appPath = RuntimeConfig.ApplicationPath;
  std::string bundlePath = appPath + "/bundle.js";

  if (path == bundlePath) {
    // Main application bundle should not be wrapped in CommonJS factory
    // as it's typically a webpack-style IIFE that executes immediately
    std::string sourceText = tns::ReadText(path);
    return tns::ToV8String(isolate, sourceText);
  }

  // Worker .js files should use CommonJS wrapping like regular .js files
  // This ensures proper runtime context and global object setup

  return tns::ReadModule(isolate, path);
}

std::string ModuleInternal::ResolvePath(Isolate* isolate, const std::string& baseDir,
                                        const std::string& moduleName) {
  NSString* baseDirStr = [NSString stringWithUTF8String:baseDir.c_str()];
  NSString* moduleNameStr = [NSString stringWithUTF8String:moduleName.c_str()];
  NSString* fullPath =
      [[baseDirStr stringByAppendingPathComponent:moduleNameStr] stringByStandardizingPath];

  NSFileManager* fileManager = [NSFileManager defaultManager];
  BOOL isDirectory;
  BOOL exists = [fileManager fileExistsAtPath:fullPath isDirectory:&isDirectory];

  // If the exact path exists as a file (not directory), return it immediately
  if (exists == YES && isDirectory == NO) {
    return [fullPath UTF8String];
  }

  // Priority 1: Check for file with .js extension
  NSString* originalFullPath = fullPath;
  NSString* jsPath = [fullPath stringByAppendingPathExtension:@"js"];
  if ([fileManager fileExistsAtPath:jsPath isDirectory:&isDirectory] && isDirectory == NO) {
    return [jsPath UTF8String];
  }

  // Priority 2: Check for file with .mjs extension
  NSString* mjsPath = [originalFullPath stringByAppendingPathExtension:@"mjs"];
  if ([fileManager fileExistsAtPath:mjsPath isDirectory:&isDirectory] && isDirectory == NO) {
    return [mjsPath UTF8String];
  }

  // Priority 3: Only now check if it exists as a directory
  if (exists == YES && isDirectory == YES) {
    // For directories, check package.json first (Node.js always validates package.json if present)
    NSString* packageJson = [fullPath stringByAppendingPathComponent:@"package.json"];
    if ([fileManager fileExistsAtPath:packageJson]) {
      bool error = false;
      std::string entry = this->ResolvePathFromPackageJson([packageJson UTF8String], error);
      if (error) {
        throw NativeScriptException(
            isolate, "Unable to locate main entry in " + std::string([packageJson UTF8String]),
            "Error");
      }

      if (!entry.empty()) {
        return entry;
      }
    }

    // Fall back to index.js first, then index.mjs
    NSString* indexJsPath = [fullPath stringByAppendingPathComponent:@"index.js"];
    BOOL indexIsDir;
    if ([fileManager fileExistsAtPath:indexJsPath isDirectory:&indexIsDir] && indexIsDir == NO) {
      return [indexJsPath UTF8String];
    }

    NSString* indexMjsPath = [fullPath stringByAppendingPathComponent:@"index.mjs"];
    if ([fileManager fileExistsAtPath:indexMjsPath isDirectory:&indexIsDir] && indexIsDir == NO) {
      return [indexMjsPath UTF8String];
    }
  }

  if (exists == NO) {
    // Create a detailed error message with context
    std::string errorMsg = "Cannot find module '" + moduleName + "'";
    errorMsg += "\n  Base directory: " + baseDir;
    errorMsg += "\n  Attempted paths:";

    // Show the original path attempt
    NSString* originalPath =
        [[baseDirStr stringByAppendingPathComponent:moduleNameStr] stringByStandardizingPath];
    errorMsg += "\n    - " + std::string([originalPath UTF8String]);
    errorMsg +=
        "\n    - " + std::string([[originalPath stringByAppendingPathExtension:@"js"] UTF8String]);
    errorMsg +=
        "\n    - " + std::string([[originalPath stringByAppendingPathExtension:@"mjs"] UTF8String]);

    throw NativeScriptException(isolate, errorMsg, "Error");
  }

  if (isDirectory == NO) {
    return [fullPath UTF8String];
  }

  return [fullPath UTF8String];
}

std::string ModuleInternal::ResolvePathFromPackageJson(const std::string& packageJson,
                                                       bool& error) {
  NSString* packageJsonStr = [NSString stringWithUTF8String:packageJson.c_str()];

  NSFileManager* fileManager = [NSFileManager defaultManager];
  BOOL isDirectory;
  BOOL exists = [fileManager fileExistsAtPath:packageJsonStr isDirectory:&isDirectory];
  if (exists == NO || isDirectory == YES) {
    return std::string();
  }

  NSData* data = [NSData dataWithContentsOfFile:packageJsonStr];
  if (data == nil) {
    return std::string();
  }

  id json = [NSJSONSerialization JSONObjectWithData:data options:kNilOptions error:nil];
  if (![json isKindOfClass:[NSDictionary class]]) {
    error = true;
    return std::string();
  }

  // As in Node, a `main` that is not a string is ignored.
  id mainValue = [(NSDictionary*)json objectForKey:@"main"];
  NSString* main = [mainValue isKindOfClass:[NSString class]] ? (NSString*)mainValue : @"index";
  // The lookups below go through C strings, which would end the path at
  // U+0000; a lone surrogate has no UTF-8 form at all.
  const std::optional<std::string> mainUtf8 = tns::ToExactUtf8(main);
  if (!mainUtf8.has_value() || mainUtf8->find('\0') != std::string::npos) {
    error = true;
    return std::string();
  }

  NSString* baseDir = [packageJsonStr stringByDeletingLastPathComponent];
  NSString* basePath = [[baseDir stringByAppendingPathComponent:main] stringByStandardizingPath];

  // Check if file exists as-is (but only if it's a file, not directory)
  BOOL isFile;
  if ([fileManager fileExistsAtPath:basePath isDirectory:&isFile] && isFile == NO) {
    return std::string([basePath UTF8String]);
  }
  // Try with .js extension
  else if ([fileManager fileExistsAtPath:[basePath stringByAppendingPathExtension:@"js"]
                             isDirectory:&isFile] &&
           isFile == NO) {
    NSString* jsPath = [basePath stringByAppendingPathExtension:@"js"];
    return std::string([jsPath UTF8String]);
  }
  // Try with .mjs extension
  else if ([fileManager fileExistsAtPath:[basePath stringByAppendingPathExtension:@"mjs"]
                             isDirectory:&isFile] &&
           isFile == NO) {
    NSString* mjsPath = [basePath stringByAppendingPathExtension:@"mjs"];
    return std::string([mjsPath UTF8String]);
  }

  // Check if it's a directory and recurse
  exists = [fileManager fileExistsAtPath:basePath isDirectory:&isDirectory];

  if (exists == YES && isDirectory == YES) {
    // First check for nested package.json
    packageJsonStr = [basePath stringByAppendingPathComponent:@"package.json"];
    exists = [fileManager fileExistsAtPath:packageJsonStr isDirectory:&isDirectory];
    if (exists == YES && isDirectory == NO) {
      return this->ResolvePathFromPackageJson([packageJsonStr UTF8String], error);
    }

    // If no package.json, fall back to index.js then index.mjs
    NSString* indexJsPath = [basePath stringByAppendingPathComponent:@"index.js"];

    if (tns::Exists([indexJsPath fileSystemRepresentation])) {
      return std::string([indexJsPath UTF8String]);
    }

    NSString* indexMjsPath = [basePath stringByAppendingPathComponent:@"index.mjs"];

    if (tns::Exists([indexMjsPath fileSystemRepresentation])) {
      return std::string([indexMjsPath UTF8String]);
    }
  }

  // If none found, default to .js (let the loading system handle the error)
  return std::string([[basePath stringByAppendingPathExtension:@"js"] UTF8String]);
}

// The blob-kind suffix. `.cache` stays the classic-script name so an existing
// installed cache keeps working; module blobs take a name of their own.
static const char* ScriptCacheSuffix(bool isModule) { return isModule ? ".mcache" : ".cache"; }

std::string ModuleInternal::FreshScriptCachePath(const std::string& path, ScriptCacheKind kind,
                                                 time_t sourceModifiedTime) {
  if (RuntimeConfig.IsDebug) {
    return std::string();
  }
  std::string cachePath = ModuleInternal::GetCacheFileName(
      NormalizePath(path) + ScriptCacheSuffix(kind == ScriptCacheKind::kEsModule));
  // A blob is published stamped with its source's modification time, so a
  // differing time means the source changed after the blob was written.
  struct stat result;
  if (stat(cachePath.c_str(), &result) != 0 || result.st_mtime != sourceModifiedTime) {
    return std::string();
  }
  return cachePath;
}

ScriptCompiler::CachedData* ModuleInternal::LoadScriptCache(const std::string& path,
                                                            ScriptCacheKind kind,
                                                            time_t sourceModifiedTime) {
  const std::string cachePath = FreshScriptCachePath(path, kind, sourceModifiedTime);
  if (cachePath.empty()) {
    return nullptr;
  }
  long length = 0;
  uint8_t* data = tns::ReadBinary(cachePath, length);
  if (!data) {
    return nullptr;
  }
  return new ScriptCompiler::CachedData(data, (int)length, ScriptCompiler::CachedData::BufferOwned);
}

namespace {

struct PendingScriptCache {
  // Exactly one of the two is set.
  Global<UnboundModuleScript> module;
  Global<UnboundScript> script;
  std::string sourcePath;
  std::string cachePath;
  time_t sourceModifiedTime = 0;
};

// Per-isolate queue of code caches waiting to be created. Isolate thread only.
struct ScriptCacheQueue {
  ~ScriptCacheQueue() {
    if (backgroundObserver != nil) {
      [[NSNotificationCenter defaultCenter] removeObserver:backgroundObserver];
    }
  }
  std::deque<PendingScriptCache> pending;
  CFAbsoluteTime lastQueuedAt = 0;
  // A slice is posted to the event loop; at most one is outstanding.
  bool sliceScheduled = false;
  id backgroundObserver = nil;
};

// Quiet period after the last queued cache before creation starts, so a burst
// of loads (boot, a lazy route) finishes before any cache work competes with it.
constexpr double kScriptCacheQuietSeconds = 0.5;
// Gap between two creations, so each one is a short block of its own and the
// loop runs whatever else is due in between.
constexpr double kScriptCacheSliceGapMs = 16;

dispatch_queue_t ScriptCacheWriteQueue() {
  static dispatch_queue_t queue = dispatch_queue_create(
      "org.nativescript.script-cache-write",
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
  return queue;
}

// Creates one cache and hands the bytes to the write queue. Isolate thread.
void CreateAndWriteScriptCache(Isolate* isolate, PendingScriptCache& entry) {
  HandleScope handleScope(isolate);
  ScriptCompiler::CachedData* cache = nullptr;
  if (!entry.module.IsEmpty()) {
    cache = ScriptCompiler::CreateCodeCache(entry.module.Get(isolate));
  } else if (!entry.script.IsEmpty()) {
    cache = ScriptCompiler::CreateCodeCache(entry.script.Get(isolate));
  }
  entry.module.Reset();
  entry.script.Reset();
  // Null for a script V8 declines to serialize.
  if (cache == nullptr) {
    return;
  }
  // CreateCodeCache hands back a buffer allocated with new[]; the write
  // queue takes it over.
  const uint8_t* data = cache->data;
  const int length = cache->length;
  cache->buffer_policy = ScriptCompiler::CachedData::BufferNotOwned;
  delete cache;

  std::string sourcePath = entry.sourcePath;
  std::string cachePath = entry.cachePath;
  const time_t sourceModifiedTime = entry.sourceModifiedTime;
  dispatch_async(ScriptCacheWriteQueue(), ^{
    // The blob describes the source as it was read; one written for a source
    // that changed since would be stamped as matching the new file.
    struct stat st;
    if (stat(sourcePath.c_str(), &st) == 0 && st.st_mtime == sourceModifiedTime) {
      tns::WriteBinary(cachePath, data, length, sourceModifiedTime);
    }
    delete[] data;
  });
}

void ScheduleScriptCacheSlice(Isolate* isolate, double delayMs);

// One event-loop slice: creates a single cache once loading has been quiet
// for kScriptCacheQuietSeconds, then schedules the next.
void RunScriptCacheSlice(Isolate* isolate) {
  auto* queue = Caches::StateFor<ScriptCacheQueue>(isolate);
  if (queue == nullptr) {
    return;
  }
  queue->sliceScheduled = false;
  if (queue->pending.empty()) {
    return;
  }
  const double quietLeft =
      kScriptCacheQuietSeconds - (CFAbsoluteTimeGetCurrent() - queue->lastQueuedAt);
  if (quietLeft > 0) {
    ScheduleScriptCacheSlice(isolate, quietLeft * 1000.0);
    return;
  }
  PendingScriptCache entry = std::move(queue->pending.front());
  queue->pending.pop_front();
  CreateAndWriteScriptCache(isolate, entry);
  if (!queue->pending.empty()) {
    ScheduleScriptCacheSlice(isolate, kScriptCacheSliceGapMs);
  }
}

void ScheduleScriptCacheSlice(Isolate* isolate, double delayMs) {
  auto* queue = Caches::StateFor<ScriptCacheQueue>(isolate);
  Runtime* runtime = Runtime::GetRuntime(isolate);
  if (queue == nullptr || queue->sliceScheduled || runtime == nullptr ||
      runtime->GetEventLoop() == nullptr) {
    return;
  }
  queue->sliceScheduled = runtime->GetEventLoop()->PostInternalDelayed(
      [isolate]() { RunScriptCacheSlice(isolate); }, delayMs);
}

// Creates every queued cache now. Used when the app moves to the background,
// where the slices may never get to run.
void FlushScriptCaches(Isolate* isolate) {
  auto* queue = Caches::StateFor<ScriptCacheQueue>(isolate);
  if (queue == nullptr) {
    return;
  }
  while (!queue->pending.empty()) {
    PendingScriptCache entry = std::move(queue->pending.front());
    queue->pending.pop_front();
    CreateAndWriteScriptCache(isolate, entry);
  }
}

ScriptCacheQueue* ScriptCacheQueueFor(Isolate* isolate) {
  auto* queue = Caches::StateFor<ScriptCacheQueue>(isolate);
  if (queue == nullptr || queue->backgroundObserver != nil || ![NSThread isMainThread]) {
    return queue;
  }
  // Only the main isolate lives on the main thread, where UIKit delivers
  // this notification. The observer goes with the queue, before the isolate.
  Runtime* runtime = Runtime::GetRuntime(isolate);
  std::weak_ptr<EventLoop> weakLoop =
      runtime != nullptr ? runtime->GetEventLoop() : std::shared_ptr<EventLoop>();
  queue->backgroundObserver = [[NSNotificationCenter defaultCenter]
      addObserverForName:@"UIApplicationDidEnterBackgroundNotification"
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification* note) {
                if (auto loop = weakLoop.lock()) {
                  loop->PostInternal([isolate]() { FlushScriptCaches(isolate); });
                }
              }];
  return queue;
}

void QueuePendingScriptCache(Isolate* isolate, PendingScriptCache entry,
                             ModuleInternal::ScriptCacheKind kind) {
  if (RuntimeConfig.IsDebug) {
    return;
  }
  auto* queue = ScriptCacheQueueFor(isolate);
  if (queue == nullptr) {
    return;
  }
  entry.cachePath = ModuleInternal::GetCacheFileName(
      NormalizePath(entry.sourcePath) +
      ScriptCacheSuffix(kind == ModuleInternal::ScriptCacheKind::kEsModule));
  queue->pending.push_back(std::move(entry));
  queue->lastQueuedAt = CFAbsoluteTimeGetCurrent();
  ScheduleScriptCacheSlice(isolate, kScriptCacheQuietSeconds * 1000.0);
}

}  // namespace

void ModuleInternal::QueueScriptCache(Isolate* isolate, Local<UnboundModuleScript> script,
                                      const std::string& path, time_t sourceModifiedTime) {
  if (RuntimeConfig.IsDebug) {
    return;
  }
  PendingScriptCache entry;
  entry.module.Reset(isolate, script);
  entry.sourcePath = path;
  entry.sourceModifiedTime = sourceModifiedTime;
  QueuePendingScriptCache(isolate, std::move(entry), ScriptCacheKind::kEsModule);
}

void ModuleInternal::QueueScriptCache(Isolate* isolate, Local<UnboundScript> script,
                                      const std::string& path, time_t sourceModifiedTime) {
  if (RuntimeConfig.IsDebug) {
    return;
  }
  PendingScriptCache entry;
  entry.script.Reset(isolate, script);
  entry.sourcePath = path;
  entry.sourceModifiedTime = sourceModifiedTime;
  QueuePendingScriptCache(isolate, std::move(entry), ScriptCacheKind::kClassicScript);
}

std::string ModuleInternal::GetCacheFileName(const std::string& path) {
  std::string key;
  if (path.length() > RuntimeConfig.ApplicationPath.size() &&
      path.compare(0, RuntimeConfig.ApplicationPath.size(), RuntimeConfig.ApplicationPath) == 0) {
    key = path.substr(RuntimeConfig.ApplicationPath.size() + 1);
  } else {
    // Fallback: use the entire path if it doesn't start with ApplicationPath
    key = path;
  }
  std::replace(key.begin(), key.end(), '/', '-');

  NSArray* paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
  NSString* cachesPath = [paths objectAtIndex:0];
  NSString* result =
      [cachesPath stringByAppendingPathComponent:[NSString stringWithUTF8String:key.c_str()]];

  return [result UTF8String];
}

}  // namespace tns
