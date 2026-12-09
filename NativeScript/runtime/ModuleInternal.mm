#include "ModuleInternal.h"
#include <string>
#include "Caches.h"
#include "Helpers.h"
#include "RuntimeConfig.h"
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

}  // namespace tns
