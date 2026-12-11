#include "NsBuiltinModules.h"

#include <vector>

#include "BuiltinLoader.h"
#include "Caches.h"
#include "Console.h"
#include "Helpers.h"
#include "Interop.h"
#include "LeakProbe.h"
#include "Messaging.h"
#include "NativeNamespaces.h"
#include "ObjectManager.h"
#include "Runtime.h"
#include "RuntimeConfig.h"
#include "StructuredSerialization.h"
#include "TextEncoding.h"
#include "URLImpl.h"
#include "URLSearchParamsImpl.h"
#include "Worker.h"
#include "WrapperLifetime.h"
#include "inspector/InspectorModule.h"
#include "ns/loader/NsModuleBinding.h"

using namespace v8;

namespace tns {

namespace {

constexpr const char* kNsPrefix = "ns:";
constexpr const char* kNodePrefix = "node:";

// Defined below, each next to the natives it gathers.
MaybeLocal<Object> NsModuleBinding(Local<Context> context);
MaybeLocal<Object> NsRuntimeBinding(Local<Context> context);
MaybeLocal<Object> NsUrlBinding(Local<Context> context);
MaybeLocal<Object> NsUtilBinding(Local<Context> context);
MaybeLocal<Object> NsWorkerThreadsBinding(Local<Context> context);

struct Registration {
  const char* specifier;
  BuiltinId builtin;
  // Natives the file receives as `binding`, null when it needs none (every
  // `node:` shim, which reaches its `ns:` module through require instead).
  BuiltinLoader::BindingFactory binding;
  // The internal tier (runtime/js/README.md): resolvable only through the
  // require builtins receive, never through the module system, so the file's
  // exports can carry capabilities app code must not reach.
  bool internalOnly = false;
};

// The public registry (docs/ns-builtin-modules.md) plus the internal tier.
// One specifier, one source file: a `node:` shim is its own builtin that
// requires the `ns:` module it adapts, so the two module objects stay
// distinct and the standard module never carries compatibility code.
constexpr Registration kRegistry[] = {
    {"ns:interop", BuiltinId::kNsInterop, Interop::NsInteropBinding},
    {"ns:inspector", BuiltinId::kNsInspector, v8_inspector::NsInspectorBinding},
    {"ns:interop/ios", BuiltinId::kNsInteropIos, Interop::NsInteropIosBinding},
    {"ns:module", BuiltinId::kNsModule, NsModuleBinding},
    {"ns:native", BuiltinId::kNsNative, NativeNamespaces::Binding},
    {"ns:runtime", BuiltinId::kNsRuntime, NsRuntimeBinding},
    {"ns:url", BuiltinId::kNsUrl, NsUrlBinding},
    {"ns:util", BuiltinId::kNsUtil, NsUtilBinding},
    {"ns:worker_threads", BuiltinId::kNsWorkerThreads, NsWorkerThreadsBinding},
    {"node:module", BuiltinId::kNodeModule, nullptr},
    {"node:url", BuiltinId::kNodeUrl, nullptr},
    {"node:util", BuiltinId::kNodeUtil, nullptr},
    {"node:worker_threads", BuiltinId::kNodeWorkerThreads,
     messaging::CreateBinding},
    {"internal/broadcast-channel", BuiltinId::kBroadcastChannel,
     messaging::CreateBinding, true},
    {"internal/dom-exception", BuiltinId::kDomException,
     serialization::DomExceptionBinding, true},
    {"internal/events", BuiltinId::kEvents, nullptr, true},
    {"internal/message-channel", BuiltinId::kMessageChannel,
     messaging::CreateBinding, true},
    {"internal/message-event", BuiltinId::kMessageEvent, nullptr, true},
    {"internal/worker-events", BuiltinId::kWorkerEvents, nullptr, true},
};

// Other spellings of a registered specifier. Every entry point resolves them
// to the canonical row before touching a cache, so each spelling yields the
// same exports object and the same ES module (one namespace object).
struct Alias {
  const char* specifier;
  const char* canonical;
};

constexpr Alias kAliases[] = {
    {"ns:interop/macos", "ns:interop/ios"},
    {"ns:interop/visionos", "ns:interop/ios"},
    {"ns:interop/tvos", "ns:interop/ios"},
};

std::string Canonicalize(const std::string& specifier) {
  for (const Alias& alias : kAliases) {
    if (specifier == alias.specifier) {
      return alias.canonical;
    }
  }
  return specifier;
}

// ns:runtime config keys. Each key defines its value domain and scope here;
// process-wide keys (see Helpers.h) affect every isolate, so writes are
// restricted to the main isolate. Remote-module security
// (`security.allowRemoteModules`, `security.remoteModuleAllowlist`) is
// deliberately not registered — it is boot-time nativescript.config only.
constexpr const char* kReleasedObjectPolicyKey = "releasedObjectPolicy";
constexpr const char* kDebugKey = "debug";
constexpr const char* kWrapperLifetimeWarningsKey = "wrapperLifetimeWarnings";
// Read-only: the lifetime mode is fixed at startup from the app config.
constexpr const char* kWrapperLifetimeModeKey = "wrapperLifetimeMode";
constexpr const char* kWrapperLifetimeScopeKey = "wrapperLifetimeScope";
constexpr const char* kWrapperLifetimeAllowShadowingKey =
    "wrapperLifetimeAllowShadowingNativeMembers";
constexpr const char* kWrapperLifetimeGuardsNativeMembersKey =
    "wrapperLifetimeGuardsNativeMembers";

void ThrowTypeError(Isolate* isolate, const std::string& message) {
  isolate->ThrowException(
      Exception::TypeError(tns::ToV8String(isolate, message)));
}

bool EnsureMainIsolateWrite(Isolate* isolate, const std::string& key) {
  if (Runtime::IsWorker()) {
    ThrowTypeError(isolate, "'" + key +
                                "' is process-wide and can only be set from the main "
                                "isolate");
    return false;
  }
  return true;
}

void SetConfigCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  if (info.Length() < 2 || !info[0]->IsString()) {
    ThrowTypeError(isolate, "setConfig expects (key: string, value)");
    return;
  }
  std::string key = tns::ToString(isolate, info[0]);
  if (key == kReleasedObjectPolicyKey) {
    if (!EnsureMainIsolateWrite(isolate, key)) {
      return;
    }
    std::string value =
        info[1]->IsString() ? tns::ToString(isolate, info[1]) : std::string();
    if (value == "report") {
      tns::SetReleasedObjectPolicy(tns::ReleasedObjectPolicy::kReport);
    } else if (value == "throw") {
      tns::SetReleasedObjectPolicy(tns::ReleasedObjectPolicy::kThrow);
    } else {
      ThrowTypeError(isolate, "'" + key + "' must be 'report' or 'throw'");
    }
    return;
  }
  if (key == kWrapperLifetimeModeKey || key == kWrapperLifetimeScopeKey ||
      key == kWrapperLifetimeAllowShadowingKey ||
      key == kWrapperLifetimeGuardsNativeMembersKey) {
    ThrowTypeError(
        isolate,
        "'" + key +
            "' is read-only; set \"wrapperLifetime\" in the app config");
    return;
  }
  if (key == kWrapperLifetimeWarningsKey) {
    if (!EnsureMainIsolateWrite(isolate, key)) {
      return;
    }
    if (!info[1]->IsBoolean()) {
      ThrowTypeError(isolate, "'" + key + "' must be a boolean");
      return;
    }
    tns::SetWrapperLifetimeWarnings(info[1]->IsTrue());
    return;
  }
  if (key == kDebugKey) {
    if (!EnsureMainIsolateWrite(isolate, key)) {
      return;
    }
    if (!info[1]->IsString()) {
      ThrowTypeError(
          isolate, "'" + key + "' must be a comma-separated category string (" +
                       tns::AllLogCategoryNames() +
                       "), or '' to disable tracing");
      return;
    }
    // The list replaces the whole mask, so a caller never has to know what was
    // already on to turn something off.
    std::string value = tns::ToString(isolate, info[1]);
    bool hadUnknown = false;
    uint32_t mask = tns::ParseLogCategories(value, &hadUnknown);
    tns::SetEnabledLogCategories(mask);
    if (hadUnknown) {
      Log("ns:runtime setConfig('debug', '%s'): ignoring unknown categories; "
          "valid "
          "categories are %s",
          value.c_str(), tns::AllLogCategoryNames().c_str());
    }
    return;
  }
  ThrowTypeError(isolate, "Unknown runtime config key: '" + key + "'");
}

void GetConfigCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  if (info.Length() < 1 || !info[0]->IsString()) {
    ThrowTypeError(isolate, "getConfig expects (key: string)");
    return;
  }
  std::string key = tns::ToString(isolate, info[0]);
  if (key == kReleasedObjectPolicyKey) {
    const char* value =
        tns::GetReleasedObjectPolicy() == tns::ReleasedObjectPolicy::kThrow
            ? "throw"
            : "report";
    info.GetReturnValue().Set(tns::ToV8String(isolate, value));
    return;
  }
  if (key == kDebugKey) {
    info.GetReturnValue().Set(
        tns::ToV8String(isolate, tns::EnabledLogCategoryNames()));
    return;
  }
  if (key == kWrapperLifetimeWarningsKey) {
    info.GetReturnValue().Set(tns::WrapperLifetimeWarningsEnabled());
    return;
  }
  if (key == kWrapperLifetimeModeKey) {
    info.GetReturnValue().Set(tns::ToV8String(
        isolate, tns::WrapperLifetimeModeName(tns::GetWrapperLifetimeMode())));
    return;
  }
  if (key == kWrapperLifetimeScopeKey) {
    info.GetReturnValue().Set(tns::ToV8String(
        isolate,
        tns::WrapperLifetimeScopeName(tns::GetWrapperLifetimeScope())));
    return;
  }
  if (key == kWrapperLifetimeAllowShadowingKey) {
    info.GetReturnValue().Set(tns::GetAllowShadowingNativeMembers());
    return;
  }
  if (key == kWrapperLifetimeGuardsNativeMembersKey) {
    info.GetReturnValue().Set(tns::GuardsNativeMembers());
    return;
  }
  ThrowTypeError(isolate, "Unknown runtime config key: '" + key + "'");
}

// Counters for the calling isolate; see ObjectManager::LifetimeStats.
void GetWrapperLifetimeStatsCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  Local<Context> context = isolate->GetCurrentContext();
  Local<Object> result = Object::New(isolate);
  tns::ObjectManager::LifetimeStats* stats =
      tns::ObjectManager::GetLifetimeStats(isolate);
  if (stats == nullptr) {
    info.GetReturnValue().Set(result);
    return;
  }
  const std::pair<const char*, uint64_t> fields[] = {
      {"resurrections", stats->resurrections},
      {"collected", stats->collected},
      {"releasedExplicitly", stats->releasedExplicitly},
      {"releasedAccesses", stats->releasedAccesses},
      {"stateLostCandidates", stats->stateLostCandidates},
      {"stateLostConfirmed", stats->stateLostConfirmed},
      {"promotions", stats->promotions},
      {"demotions", stats->demotions},
      {"queuedReleases", stats->queuedReleases},
      {"canaryStates", stats->canaryStates},
      {"canaryNativeDeaths", stats->canaryNativeDeaths},
      {"canaryInterceptedWrites", stats->canaryInterceptedWrites},
      {"canaryCachedNativeWrites", stats->canaryCachedNativeWrites},
  };
  for (const auto& [name, value] : fields) {
    result
        ->Set(context, tns::ToV8String(isolate, name),
              v8::Number::New(isolate, static_cast<double>(value)))
        .FromMaybe(false);
  }
  info.GetReturnValue().Set(result);
}

const Registration* Find(const std::string& specifier) {
  for (const Registration& registration : kRegistry) {
    if (specifier == registration.specifier) {
      return &registration;
    }
  }
  return nullptr;
}

bool HasPrefix(const std::string& specifier, const char* prefix) {
  return specifier.rfind(prefix, 0) == 0;
}

MaybeLocal<Object> NsModuleBinding(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> binding = Object::New(isolate);
  // The binding builder decides build-dependent membership; ns-module.js only
  // shapes and freezes whatever arrives.
  if (!nativescript::common::loader::BuildNsModuleBinding(
          context, binding, RuntimeConfig.IsDebug)) {
    return MaybeLocal<Object>();
  }
  return binding;
}

MaybeLocal<Object> NsRuntimeBinding(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> binding = Object::New(isolate);
  Local<v8::Function> setConfig, getConfig, getWrapperLifetimeStats;
  if (!v8::Function::New(context, SetConfigCallback).ToLocal(&setConfig) ||
      !v8::Function::New(context, GetConfigCallback).ToLocal(&getConfig) ||
      !v8::Function::New(context, GetWrapperLifetimeStatsCallback)
           .ToLocal(&getWrapperLifetimeStats) ||
      !binding->Set(context, tns::ToV8String(isolate, "setConfig"), setConfig)
           .FromMaybe(false) ||
      !binding->Set(context, tns::ToV8String(isolate, "getConfig"), getConfig)
           .FromMaybe(false) ||
      !binding
           ->Set(context, tns::ToV8String(isolate, "getWrapperLifetimeStats"),
                 getWrapperLifetimeStats)
           .FromMaybe(false)) {
    return MaybeLocal<Object>();
  }
  Interop::RegisterEscapeExceptionFunction(context, binding);
  Interop::RegisterExternalSizeFunctions(context, binding);
  if (!LeakProbe::RegisterFunctions(context, binding)) {
    return MaybeLocal<Object>();
  }
  return binding;
}

// URL and URLSearchParams for ns:url: the context's own, from the templates
// their Init installed, rather than whatever the globals name by the time the
// module is first required.
MaybeLocal<Object> NsUrlBinding(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> binding = Object::New(isolate);
  Local<v8::Function> url;
  Local<v8::Function> searchParams;
  if (!URLImpl::Constructor(context).ToLocal(&url) ||
      !URLSearchParamsImpl::Constructor(context).ToLocal(&searchParams) ||
      !binding->Set(context, tns::ToV8String(isolate, "URL"), url)
           .FromMaybe(false) ||
      !binding
           ->Set(context, tns::ToV8String(isolate, "URLSearchParams"),
                 searchParams)
           .FromMaybe(false) ||
      !nativescript::common::loader::BuildNsUrlBinding(context, binding)) {
    return MaybeLocal<Object>();
  }
  return binding;
}

// The Worker constructor for ns:worker_threads: the context's own, from the
// template Worker::Init installed, rather than whatever `globalThis.Worker`
// names by the time the module is first required.
MaybeLocal<Object> NsWorkerThreadsBinding(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> binding = Object::New(isolate);
  Local<v8::Function> worker;
  if (!Worker::Constructor(context).ToLocal(&worker) ||
      !binding->Set(context, tns::ToV8String(isolate, "Worker"), worker)
           .FromMaybe(false)) {
    return MaybeLocal<Object>();
  }
  return binding;
}

// TextEncoder / TextDecoder for ns:util, read straight out of the
// text-encoding builtin's per-isolate run, so the module's classes are the
// objects the globals of the same name expose.
void TextEncodingClassGetter(Local<v8::Name> property,
                             const PropertyCallbackInfo<Value>& info) {
  Local<Context> context = info.GetIsolate()->GetCurrentContext();
  Local<Object> exports;
  Local<Value> value;
  if (TextEncoding::GetExports(context).ToLocal(&exports) &&
      exports->Get(context, property).ToLocal(&value)) {
    info.GetReturnValue().Set(value);
  }
}

MaybeLocal<Object> NsUtilBinding(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> binding = Object::New(isolate);

  // The console formatter is built once per realm; ns:util re-exports that
  // instance instead of creating a second one.
  Console::InitInspect(context);
  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  if (cache->InspectFunc == nullptr) {
    return MaybeLocal<Object>();
  }
  if (!binding
           ->Set(context, tns::ToV8String(isolate, "inspect"),
                 cache->InspectFunc->Get(isolate))
           .FromMaybe(false)) {
    return MaybeLocal<Object>();
  }

  // Lazy so that requiring ns:util does not run the text-encoding builtin;
  // ns-util.js keeps the read inside its own getters to preserve that.
  for (const char* name : {"TextEncoder", "TextDecoder"}) {
    if (binding
            ->SetLazyDataProperty(context, tns::ToV8String(isolate, name),
                                  TextEncodingClassGetter)
            .IsNothing()) {
      return MaybeLocal<Object>();
    }
  }

  return binding;
}

// The exports a synthetic module re-exports by name, in the order used both
// when declaring the export names and when populating them.
MaybeLocal<v8::Array> ExportKeys(Local<Context> context,
                                 Local<Object> exports) {
  return exports->GetOwnPropertyNames(context, PropertyFilter::ONLY_ENUMERABLE,
                                      KeyConversionMode::kConvertToString);
}

MaybeLocal<Module> NoDependencies(Local<Context> context,
                                  Local<v8::String> specifier,
                                  Local<FixedArray> import_attributes,
                                  Local<Module> referrer) {
  // Synthetic modules never request anything.
  return MaybeLocal<Module>();
}

MaybeLocal<Value> PopulateSyntheticModule(Local<Context> context,
                                          Local<Module> module) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  // The specifier was handed to CreateSyntheticModule as the module name,
  // which is how these steps find the exports object again.
  std::string specifier = tns::ToString(isolate, module->GetResourceName());

  Local<Object> exports;
  if (!NsBuiltinModules::GetExports(context, specifier).ToLocal(&exports)) {
    return MaybeLocal<Value>();
  }

  Local<v8::String> defaultName = tns::ToV8String(isolate, "default");
  if (module->SetSyntheticModuleExport(isolate, defaultName, exports)
          .IsNothing()) {
    return MaybeLocal<Value>();
  }

  Local<v8::Array> keys;
  if (!ExportKeys(context, exports).ToLocal(&keys)) {
    return MaybeLocal<Value>();
  }
  for (uint32_t i = 0; i < keys->Length(); i++) {
    Local<Value> key;
    Local<Value> value;
    if (!keys->Get(context, i).ToLocal(&key) || !key->IsString()) {
      return MaybeLocal<Value>();
    }
    if (key.As<v8::String>()->StringEquals(defaultName)) {
      continue;
    }
    if (!exports->Get(context, key).ToLocal(&value) ||
        module->SetSyntheticModuleExport(isolate, key.As<v8::String>(), value)
            .IsNothing()) {
      return MaybeLocal<Value>();
    }
  }

  Local<Promise::Resolver> resolver;
  if (!Promise::Resolver::New(context).ToLocal(&resolver) ||
      !resolver->Resolve(context, v8::Undefined(isolate)).FromMaybe(false)) {
    return MaybeLocal<Value>();
  }
  return resolver->GetPromise();
}

}  // namespace

bool NsBuiltinModules::IsBuiltinScheme(const std::string& specifier) {
  return HasPrefix(specifier, kNsPrefix) || HasPrefix(specifier, kNodePrefix);
}

bool NsBuiltinModules::IsNsScheme(const std::string& specifier) {
  return HasPrefix(specifier, kNsPrefix);
}

bool NsBuiltinModules::IsRegistered(const std::string& specifier,
                                    bool includeInternal) {
  const Registration* registration = Find(Canonicalize(specifier));
  return registration != nullptr &&
         (includeInternal || !registration->internalOnly);
}

std::string NsBuiltinModules::NotFoundMessage(const std::string& specifier) {
  return "No such built-in module: " + specifier;
}

MaybeLocal<Object> NsBuiltinModules::GetExports(Local<Context> context,
                                                const std::string& requested) {
  const std::string specifier = Canonicalize(requested);
  const Registration* registration = Find(specifier);
  if (registration == nullptr) {
    return MaybeLocal<Object>();
  }

  Isolate* isolate = v8::Isolate::GetCurrent();
  std::shared_ptr<Caches> cache = Caches::Get(isolate);

  // A shim reaches its ns: module through the builtin require, so the graph is
  // walked while a module is still being built; a cycle would otherwise
  // recurse until the stack runs out.
  if (cache->BuiltinModulesInProgress.count(specifier) > 0) {
    isolate->ThrowException(Exception::Error(tns::ToV8String(
        isolate, "Circular require of built-in module: " + specifier)));
    return MaybeLocal<Object>();
  }
  cache->BuiltinModulesInProgress.emplace(specifier);

  TryCatch tc(isolate);
  Local<Object> exports;
  bool built = BuiltinLoader::GetExports(context, registration->builtin,
                                         registration->binding)
                   .ToLocal(&exports);
  cache->BuiltinModulesInProgress.erase(specifier);

  if (built) {
    return exports;
  }
  if (tc.HasCaught()) {
    tc.ReThrow();
    return MaybeLocal<Object>();
  }
  isolate->ThrowException(Exception::Error(tns::ToV8String(
      isolate, "Failed to initialize built-in module '" + specifier + "'")));
  return MaybeLocal<Object>();
}

MaybeLocal<Module> NsBuiltinModules::GetModule(Local<Context> context,
                                               const std::string& requested) {
  // A family of specifiers, not a registry entry: one module per namespace.
  if (NativeNamespaces::IsNamespaceSpecifier(requested)) {
    return NativeNamespaces::GetModule(context, requested);
  }
  const std::string specifier = Canonicalize(requested);
  // The module system is the app-facing entry point; the internal tier only
  // exists behind the require builtins receive.
  const Registration* registration = Find(specifier);
  if (registration == nullptr || registration->internalOnly) {
    return MaybeLocal<Module>();
  }

  Isolate* isolate = v8::Isolate::GetCurrent();
  std::shared_ptr<Caches> cache = Caches::Get(isolate);

  auto it = cache->BuiltinModules.find(specifier);
  if (it != cache->BuiltinModules.end()) {
    Local<Module> cached = it->second->Get(isolate);
    if (!cached.IsEmpty() && cached->GetStatus() != Module::kErrored) {
      return cached;
    }
    cache->BuiltinModules.erase(it);
  }

  Local<Object> exports;
  if (!GetExports(context, specifier).ToLocal(&exports)) {
    return MaybeLocal<Module>();
  }

  Local<v8::String> defaultName = tns::ToV8String(isolate, "default");
  std::vector<Local<v8::String>> exportNames{defaultName};
  Local<v8::Array> keys;
  if (!ExportKeys(context, exports).ToLocal(&keys)) {
    return MaybeLocal<Module>();
  }
  for (uint32_t i = 0; i < keys->Length(); i++) {
    Local<Value> key;
    if (!keys->Get(context, i).ToLocal(&key) || !key->IsString()) {
      return MaybeLocal<Module>();
    }
    if (!key.As<v8::String>()->StringEquals(defaultName)) {
      exportNames.push_back(key.As<v8::String>());
    }
  }

  Local<Module> module = Module::CreateSyntheticModule(
      isolate, tns::ToV8String(isolate, specifier),
      MemorySpan<const Local<v8::String>>(exportNames.data(),
                                          exportNames.size()),
      PopulateSyntheticModule);
  // No dependencies and no user code, so the module can be driven to its final
  // state here; importers then only ever see an evaluated module.
  if (!module->InstantiateModule(context, &NoDependencies).FromMaybe(false)) {
    return MaybeLocal<Module>();
  }
  if (module->Evaluate(context).IsEmpty()) {
    return MaybeLocal<Module>();
  }

  cache->BuiltinModules[specifier] =
      std::make_unique<Persistent<Module>>(isolate, module);
  return module;
}

Local<v8::Function> NsBuiltinModules::GetFormatFunc(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  if (cache->FormatFunc != nullptr) {
    return cache->FormatFunc->Get(isolate);
  }
  if (cache->FormatFuncUnavailable) {
    return Local<v8::Function>();
  }

  TryCatch tc(isolate);
  Local<Object> exports;
  Local<Value> format;
  if (!GetExports(context, "ns:util").ToLocal(&exports) ||
      !exports->Get(context, tns::ToV8String(isolate, "format"))
           .ToLocal(&format) ||
      !format->IsFunction()) {
    if (tc.HasCaught()) {
      tns::LogError(isolate, tc);
    }
    // One attempt per realm: a broken builtin must not make every log call
    // recompile it.
    cache->FormatFuncUnavailable = true;
    return Local<v8::Function>();
  }

  cache->FormatFunc = std::make_unique<Persistent<v8::Function>>(
      isolate, format.As<v8::Function>());
  return format.As<v8::Function>();
}

}  // namespace tns
