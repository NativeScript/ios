#ifndef ModuleInternal_h
#define ModuleInternal_h

#include "Common.h"
#include "ns/loader/Boot.h"

namespace tns {

class ModuleInternal {
 public:
  // Installs the global require (loader::InstallCommonJs) on `context`.
  ModuleInternal(v8::Local<v8::Context> context);
  // The app's main entry: the app root resolved as a package directory
  // (loader::ResolveMainEntry). Throws JsError when nothing is found.
  std::string ResolveMainEntry(v8::Isolate* isolate);
  // Boots `mainEntry`, ES module or CommonJS, through loader::RunMainEntry
  // under `options`. Throws JsError or Terminated when the entry fails.
  nativescript::common::loader::BootResult RunMainModule(
      v8::Isolate* isolate, const std::string& mainEntry,
      const nativescript::common::loader::BootOptions& options);
  // Runs a worker's or a tool's entry module at the absolute `path` (or an
  // http(s) URL). Returns the entry's evaluation promise while an ES module's
  // top-level await is still running, for the caller to settle on its loop;
  // empty otherwise. Throws JsError or Terminated when the entry fails.
  v8::MaybeLocal<v8::Promise> RunModule(v8::Isolate* isolate, std::string path);
  void RunScript(v8::Isolate* isolate, std::string script);

 private:
  v8::MaybeLocal<v8::Value> RunScriptString(v8::Isolate* isolate,
                                            v8::Local<v8::Context> context,
                                            const std::string script);
};

}  // namespace tns

#endif /* ModuleInternal_h */
