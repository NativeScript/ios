// ModuleInternalCallbacks.h
#pragma once
#include <v8.h>

#include <string>

namespace tns {

// The require(esm) exports facade: a synthetic source-text module that
// re-exports everything from `target` and adds `__esModule = true`, so
// transpiled CJS consumers (`_mod.__esModule ? _mod.default : _mod`) pick up a
// real ESM default export through require(). Re-exports keep the target's live
// bindings and enumerability, which a copied object would not. Returns the
// facade instantiated and evaluated; the caller takes GetModuleNamespace().
// One facade per target module, cached by the core until the target stops
// being the module registered under its key.
v8::MaybeLocal<v8::Module> GetOrCreateRequireFacade(
    v8::Isolate* isolate, v8::Local<v8::Context> context,
    v8::Local<v8::Module> target, const std::string& targetCanonicalPath);

// ─────────────────────────────────────────────────────────────
// The `ns:module` builtin binding
//
// Populates the native half of the `ns:module` builtin module — the one
// namespace carrying every JS-callable dev primitive that any tooling can
// depend on. Called from NsBuiltinModules::BuildBinding the first time a
// realm resolves `ns:module` (via require, static import, or import());
// ns-module.js shapes and freezes the exports.
//
// `ns:module` members:
//   - configureLoader(config)         (import map + volatile patterns +
//                                      canonicalization vocabulary, applied to
//                                      the calling isolate)
//   - invalidateModules(urls)         (registry + cache eviction)
//   - getLoadedModuleUrls()           (registry introspection)
//   - setHttpCacheEnabled(enabled)    (process-wide HTTP cache switch)
//   - clearHttpCache()                (empties the process-wide HTTP cache)
//   - createRequire(baseDir, pumping) (a require bound to baseDir; the JS half
//                                      in ns-module.js validates the caller's
//                                      filename/URL and splits the two
//                                      exported flavors)
//   - canonicalizeHttpUrlKey(url)     (debug builds only; test diagnostic)
//   - remoteUrlMatchesAllowlist(url, entries)
//                                     (debug builds only; test diagnostic)
//
// Worker teardown across HMR cycles is userland: the dev client intercepts
// the global `Worker` constructor and terminates tracked instances
// (worker.terminate() cascades to nested workers via Runtime::~Runtime).
//
// Returns false (with an exception pending or a failed Set) when the
// binding could not be populated.
bool BuildNsModuleBinding(v8::Local<v8::Context> context,
                          v8::Local<v8::Object> binding);

}  // namespace tns
