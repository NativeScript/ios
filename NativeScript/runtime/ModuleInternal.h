#ifndef ModuleInternal_h
#define ModuleInternal_h

#include "Common.h"
#include "ns/loader/Boot.h"
#include "ns/loader/EvaluationPolicy.h"
#include "robin_hood.h"

namespace tns {

// The app's main entry, resolved from package.json's `main` (with the usual
// extension probing).
std::string ResolveMainEntryFromPackageJson(const std::string& baseDir);

class ModuleInternal {
 public:
  ModuleInternal(v8::Local<v8::Context> context);
  // Boots the app's main entry, package.json's `main`: an ES module through
  // loader::RunMainEntry, a CommonJS one through require() and then
  // loader::HoldBoot, both under `options`. Throws NativeScriptException,
  // JsError or Terminated when the entry fails.
  nativescript::common::loader::BootResult RunMainModule(
      v8::Isolate* isolate,
      const nativescript::common::loader::BootOptions& options);
  // Runs a worker's or a tool's entry module at `path`. Returns the entry's
  // evaluation promise while an ES module's top-level await is still running,
  // for the caller to settle on its loop; empty otherwise. Throws
  // NativeScriptException, JsError or Terminated when the entry fails.
  v8::MaybeLocal<v8::Promise> RunModule(v8::Isolate* isolate, std::string path);
  void RunScript(v8::Isolate* isolate, std::string script);
  static v8::Local<v8::Value> LoadScript(v8::Isolate* isolate,
                                         const std::string& path);
  // Installs `createRequire` on the `ns:module` binding object. Kept here
  // rather than with the dev-loader members because it hands out the very
  // require the CommonJS loader builds for every module.
  static bool InstallCreateRequireBinding(v8::Local<v8::Context> context,
                                          v8::Local<v8::Object> binding);
  // module.exports of the CommonJS file at the canonical `path`, through
  // require()'s cache: a module still loading gives its exports so far. Empty,
  // with an exception pending, when it cannot be loaded or throws.
  v8::MaybeLocal<v8::Value> RequireFileForImport(v8::Local<v8::Context> context,
                                                 const std::string& path);

 private:
  static void RequireCallback(const v8::FunctionCallbackInfo<v8::Value>& info);
  static void CreateRequireCallback(
      const v8::FunctionCallbackInfo<v8::Value>& info);
  // A require bound to `dirName`, whose ES module loads evaluate under
  // `options`. The options ride along as trailing arguments to the require
  // factory, so nothing about them is ambient — and they are resolved once at
  // mint time, never per require() call.
  v8::Local<v8::Function> GetRequireFunction(
      v8::Isolate* isolate, const std::string& dirName,
      const nativescript::common::loader::ModuleEvaluationOptions& options);
  v8::Local<v8::Object> LoadImpl(
      v8::Isolate* isolate, const std::string& moduleName,
      const std::string& baseDir, bool& isData,
      const nativescript::common::loader::ModuleEvaluationOptions& options);
  // Compile (and cache) a classic script; returns the compiled Script handle.
  static v8::Local<v8::Script> LoadClassicScript(v8::Isolate* isolate,
                                                 const std::string& path);

  v8::Local<v8::Object> LoadModule(
      v8::Isolate* isolate, const std::string& modulePath,
      const std::string& cacheKey,
      const nativescript::common::loader::ModuleEvaluationOptions& options);
  v8::Local<v8::Object> LoadData(v8::Isolate* isolate,
                                 const std::string& modulePath);
  std::string ResolvePath(v8::Isolate* isolate, const std::string& baseDir,
                          const std::string& moduleName);
  std::string ResolvePathFromPackageJson(const std::string& packageJson,
                                         bool& error);
  v8::MaybeLocal<v8::Value> RunScriptString(v8::Isolate* isolate,
                                            v8::Local<v8::Context> context,
                                            const std::string script);

  std::unique_ptr<v8::Persistent<v8::Function>> requireFunction_;
  std::unique_ptr<v8::Persistent<v8::Function>> requireFactoryFunction_;
  robin_hood::unordered_map<std::string,
                            std::shared_ptr<v8::Persistent<v8::Object>>>
      loadedModules_;

  struct TempModule {
   public:
    TempModule(ModuleInternal* module, std::string modulePath,
               std::string cacheKey,
               std::shared_ptr<v8::Persistent<v8::Object>> poModuleObj)
        : module_(module),
          dispose_(true),
          modulePath_(modulePath),
          cacheKey_(cacheKey) {
      module->loadedModules_.emplace(modulePath, poModuleObj);
      module->loadedModules_.emplace(cacheKey, poModuleObj);
    }

    ~TempModule() {
      if (this->dispose_) {
        this->module_->loadedModules_.erase(modulePath_);
        this->module_->loadedModules_.erase(cacheKey_);
      }
    }

    void SaveToCache() { this->dispose_ = false; }

   private:
    ModuleInternal* module_;
    bool dispose_;
    std::string modulePath_;
    std::string cacheKey_;
  };
};

}  // namespace tns

#endif /* ModuleInternal_h */
