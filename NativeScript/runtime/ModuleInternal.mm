#include "ModuleInternal.h"
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <cmath>
#include <cstring>
#include <string>
#include "BuiltinLoader.h"
#include "Caches.h"
#include "Helpers.h"
#include "ModuleUrl.h"
#include "NativeScriptException.h"
#include "NsBuiltinModules.h"
#include "Runtime.h"
#include "RuntimeConfig.h"
#include "napi/NapiModules.h"
#include "ns/JsError.h"
#include "ns/loader/Boot.h"
#include "ns/loader/Evaluate.h"
#include "ns/loader/FileCompile.h"
#include "ns/loader/LoaderState.h"
#include "ns/loader/Transitional.h"

using namespace v8;

namespace tns {

namespace loader = nativescript::common::loader;

// A package-style specifier: neither a path nor a scheme, so it may be claimed
// by a registry rather than resolved on disk.
static bool IsBareSpecifier(const std::string& specifier) {
  if (specifier.empty() || specifier[0] == '.' || specifier[0] == '/' ||
      specifier[0] == '~') {
    return false;
  }

  return specifier.find(':') == std::string::npos;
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
      isolate, globalRequirePath,
      loader::ModuleEvaluationOptions::Require(loader::ModuleEvaluationPolicy::kSyncStrict));
  bool success =
      global->Set(context, tns::ToV8String(isolate, "require"), globalRequire).FromMaybe(false);
  if (!success) {
    Log(@"FATAL: Failed to set global require function");
  }
}

// ES module and CommonJS shims read global.__dirname.
static void DefineGlobalDirname(Isolate* isolate, Local<Context> context) {
  Local<Object> globalObject = context->Global();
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

loader::BootResult ModuleInternal::RunMainModule(Isolate* isolate,
                                                 const loader::BootOptions& options) {
  Local<Context> context = Caches::Get(isolate)->GetContext();
  Context::Scope context_scope(context);
  DefineGlobalDirname(isolate, context);
  const std::string mainEntry = ResolveMainEntryFromPackageJson(RuntimeConfig.ApplicationPath);
  if (loader::IsEsModuleEntry(mainEntry)) {
    return loader::RunMainEntry(context, mainEntry, options);
  }
  // A CommonJS entry keeps "./" and the global require's resolution of it.
  RunModule(isolate, "./");
  loader::BootResult result;
  result.outcome = loader::HoldBoot(context, options);
  return result;
}

MaybeLocal<Promise> ModuleInternal::RunModule(Isolate* isolate, std::string path) {
  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  Local<Context> context = cache->GetContext();
  // A caller that enters the isolate through a fresh Isolate::Scope has no
  // current context, and the ES module branch needs one.
  Context::Scope context_scope(context);
  Local<Object> globalObject = context->Global();
  DefineGlobalDirname(isolate, context);

  if (loader::IsEsModuleEntry(path)) {
    return loader::RunEsModuleEntry(context, path);
  }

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
    // signals: a native frame between here and the interrupted JS may have
    // swallowed the sentinel on its way out.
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
  return MaybeLocal<Promise>();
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
  loader::ModuleEvaluationOptions options = loader::ModuleEvaluationOptions::Require(
      pumping ? loader::ModuleEvaluationPolicy::kSyncPumping
              : loader::ModuleEvaluationPolicy::kSyncStrict);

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
    options.timeoutBehavior =
        info[3]->BooleanValue(isolate)
            ? loader::ModuleEvaluationOptions::TimeoutBehavior::kThrow
            : loader::ModuleEvaluationOptions::TimeoutBehavior::kReturnPending;
  }
  if (info.Length() > 4 && info[4]->IsBoolean()) {
    options.pumpPlatformWork = info[4]->BooleanValue(isolate);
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

Local<v8::Function> ModuleInternal::GetRequireFunction(
    Isolate* isolate, const std::string& dirName, const loader::ModuleEvaluationOptions& options) {
  Local<v8::Function> requireFuncFactory = requireFactoryFunction_->Get(isolate);
  Local<Context> context = isolate->GetCurrentContext();
  Local<v8::Function> requireInternalFunc = this->requireFunction_->Get(isolate);
  Local<Value> args[6]{
      requireInternalFunc,
      tns::ToV8String(isolate, dirName.c_str()),
      Integer::New(isolate, static_cast<int>(options.policy)),
      v8::Number::New(isolate, options.deadlineSeconds),
      v8::Boolean::New(isolate, options.timeoutBehavior ==
                                    loader::ModuleEvaluationOptions::TimeoutBehavior::kThrow),
      v8::Boolean::New(isolate, options.pumpPlatformWork)};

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
    loader::ModuleEvaluationPolicy policy = loader::ModuleEvaluationPolicy::kSyncStrict;
    if (info.Length() > 2 && info[2]->IsInt32() &&
        info[2].As<Int32>()->Value() ==
            static_cast<int>(loader::ModuleEvaluationPolicy::kSyncPumping)) {
      policy = loader::ModuleEvaluationPolicy::kSyncPumping;
    }
    loader::ModuleEvaluationOptions evaluationOptions =
        loader::ModuleEvaluationOptions::Require(policy);
    if (info.Length() > 3 && info[3]->IsNumber()) {
      evaluationOptions.deadlineSeconds = info[3].As<v8::Number>()->Value();
    }
    if (info.Length() > 4 && info[4]->IsBoolean()) {
      evaluationOptions.timeoutBehavior =
          info[4]->BooleanValue(isolate)
              ? loader::ModuleEvaluationOptions::TimeoutBehavior::kThrow
              : loader::ModuleEvaluationOptions::TimeoutBehavior::kReturnPending;
    }
    if (info.Length() > 5 && info[5]->IsBoolean()) {
      evaluationOptions.pumpPlatformWork = info[5]->BooleanValue(isolate);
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
                                       const loader::ModuleEvaluationOptions& options) {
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

Local<Object> ModuleInternal::LoadModule(Isolate* isolate, const std::string& modulePath,
                                         const std::string& cacheKey,
                                         const loader::ModuleEvaluationOptions& options) {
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

  if (loader::IsEsModuleEntry(modulePath)) {
    Local<Value> esmExports = loader::RequireEsModule(context, modulePath, options);
    if (!moduleObj->Set(context, tns::ToV8String(isolate, "exports"), esmExports)
             .FromMaybe(false)) {
      Log(@"Warning: Failed to set exports property after module execution");
    }
    tempModule.SaveToCache();
    return moduleObj;
  }

  Local<Value> scriptValue = LoadScript(isolate, modulePath);
  if (scriptValue.IsEmpty()) {
    throw NativeScriptException(isolate, "Script loading failed for " + modulePath);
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

Local<Value> ModuleInternal::LoadScript(Isolate* isolate, const std::string& path) {
  std::string canonicalPath = CanonicalFilePath(path, loader::LoaderConfigFor(isolate));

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

// The CommonJS function wrapper for `path`, or none: an ES module keeps its
// top-level import/export syntax, and the app's bundle.js is a webpack-style
// IIFE that runs as it is.
static loader::SourceWrap ClassicScriptWrap(const std::string& path) {
  if (loader::IsEsModuleEntry(path) || path == RuntimeConfig.ApplicationPath + "/bundle.js") {
    return {};
  }
  return {"(function(module, exports, require, __filename, __dirname) { ", "\n})"};
}

Local<Script> ModuleInternal::LoadClassicScript(Isolate* isolate, const std::string& path) {
  const nativescript::common::LoaderConfig& config = loader::LoaderConfigFor(isolate);
  std::string canonicalPath = CanonicalFilePath(path, config);
  auto context = isolate->GetCurrentContext();
  const std::string url = ReportedModuleUrl(canonicalPath, config);

  TryCatch tc(isolate);
  Local<Script> script;
  if (!nativescript::common::loader::CompileFileClassicScript(isolate, context, canonicalPath, url,
                                                              ClassicScriptWrap(canonicalPath))
           .ToLocal(&script) ||
      tc.HasCaught()) {
    if (RuntimeConfig.IsDebug) {
      Log(@"***** JavaScript exception occurred *****");
      Log(@"Error compiling classic script: %s", canonicalPath.c_str());
      if (tc.HasCaught()) {
        tns::LogError(isolate, tc);
      }
    }
    throw NativeScriptException(isolate, tc, "Cannot compile script " + canonicalPath);
  }
  return script;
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

MaybeLocal<Value> ModuleInternal::RequireFileForImport(Local<Context> context,
                                                       const std::string& path) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  EscapableHandleScope scope(isolate);
  try {
    // The path is canonical and names an existing file, so it skips
    // ResolvePath; any extension loads as a CommonJS script.
    Local<Object> moduleObj;
    auto it = this->loadedModules_.find(path);
    if (it != this->loadedModules_.end()) {
      moduleObj = it->second->Get(isolate);
    } else {
      moduleObj = this->LoadModule(
          isolate, path, path,
          loader::ModuleEvaluationOptions::Require(loader::ModuleEvaluationPolicy::kSyncStrict));
    }
    Local<Value> exports;
    if (!moduleObj->Get(context, tns::ToV8String(isolate, "exports")).ToLocal(&exports)) {
      return MaybeLocal<Value>();
    }
    return scope.Escape(exports);
  } catch (NativeScriptException& ex) {
    ex.ReThrowToV8(isolate);
  } catch (nativescript::common::JsError& ex) {
    ex.ThrowToV8(isolate);
  } catch (nativescript::common::Terminated& ex) {
    ex.ThrowToV8(isolate);
  }
  return MaybeLocal<Value>();
}

}  // namespace tns

namespace nativescript::common::platform {

v8::MaybeLocal<v8::Value> RequireFileForImport(v8::Local<v8::Context> context,
                                               const std::string& path) {
  v8::Isolate* isolate = v8::Isolate::GetCurrent();
  tns::Runtime* runtime = tns::Runtime::GetRuntime(isolate);
  tns::ModuleInternal* moduleInternal = runtime != nullptr ? runtime->GetModuleInternal() : nullptr;
  if (moduleInternal == nullptr) {
    isolate->ThrowException(v8::Exception::Error(
        tns::ToV8String(isolate, "Cannot load " + path + ": this isolate has no module loader")));
    return v8::MaybeLocal<v8::Value>();
  }
  return moduleInternal->RequireFileForImport(context, path);
}

bool InstallCreateRequireBinding(v8::Local<v8::Context> context, v8::Local<v8::Object> binding) {
  return tns::ModuleInternal::InstallCreateRequireBinding(context, binding);
}

}  // namespace nativescript::common::platform
