#include "ModuleInternal.h"
#include <string>
#include <tuple>
#include "ArgConverter.h"
#include "Caches.h"
#include "Helpers.h"
#include "RuntimeConfig.h"
#include "ns/JsError.h"
#include "ns/loader/Boot.h"
#include "ns/loader/CommonJs.h"
#include "ns/loader/LoaderState.h"
#include "ns/loader/RequireResolver.h"

using namespace v8;

namespace tns {

namespace loader = nativescript::common::loader;

ModuleInternal::ModuleInternal(Local<Context> context) { loader::InstallCommonJs(context); }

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

std::string ModuleInternal::ResolveMainEntry(Isolate* isolate) {
  loader::PackageJsonCache packages;
  const loader::RequireResolution resolution =
      loader::ResolveMainEntry(loader::LoaderConfigFor(isolate), packages);
  if (resolution.kind != loader::RequireResolution::Kind::kFile) {
    throw loader::RequireError(isolate, resolution);
  }
  return resolution.path;
}

loader::BootResult ModuleInternal::RunMainModule(Isolate* isolate, const std::string& mainEntry,
                                                 const loader::BootOptions& options) {
  Local<Context> context = Caches::Get(isolate)->GetContext();
  Context::Scope context_scope(context);
  DefineGlobalDirname(isolate, context);
  return loader::RunMainEntry(context, mainEntry, options);
}

MaybeLocal<Promise> ModuleInternal::RunModule(Isolate* isolate, std::string path) {
  Local<Context> context = Caches::Get(isolate)->GetContext();
  // A caller that enters the isolate through a fresh Isolate::Scope has no
  // current context.
  Context::Scope context_scope(context);
  DefineGlobalDirname(isolate, context);
  if (loader::IsEsModuleEntry(path)) {
    return loader::RunEsModuleEntry(context, path);
  }
  return loader::RunCommonJsEntry(context, path);
}

id ModuleInternal::RunScript(Isolate* isolate, const std::string& script) {
  Local<Context> context = Caches::Get(isolate)->GetContext();
  // The host's call enters the isolate through a fresh Isolate::Scope, which
  // has no current context.
  Context::Scope context_scope(context);
  DefineGlobalDirname(isolate, context);
  TryCatch tc(isolate);
  try {
    Local<Value> require = loader::RequireFunctionFor(
        context, loader::LoaderConfigFor(isolate).appRoot,
        loader::ModuleEvaluationOptions::Require(loader::ModuleEvaluationPolicy::kSyncStrict));
    Local<v8::String> parameter = ToV8String(isolate, "require");
    ScriptCompiler::Source source(ToV8String(isolate, script));
    Local<v8::Function> function;
    if (ScriptCompiler::CompileFunction(context, &source, 1, &parameter).ToLocal(&function)) {
      std::ignore = function->Call(context, context->Global(), 1, &require);
    }
  } catch (const nativescript::common::JsError& ex) {
    ex.ThrowToV8(isolate);
  } catch (const nativescript::common::Terminated&) {
    return nil;
  }
  if (tc.HasTerminated()) {
    return nil;
  }
  return ArgConverter::HandleBoundaryException(context, tc);
}

}  // namespace tns
