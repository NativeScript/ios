#include "NativeNamespaces.h"

#include <objc/runtime.h>

#include <memory>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "ArgConverter.h"
#include "Caches.h"
#include "Helpers.h"
#include "Metadata.h"
#include "MetadataBuilder.h"

using namespace v8;

namespace tns {

namespace {

constexpr std::string_view kPrefix = "ns:native/";
// The Apple family is one metadata universe: every spelling resolves against
// the running target's metadata.
constexpr std::string_view kPlatform = "ios";
constexpr std::string_view kPlatformAliases[] = {"ios", "visionos", "tvos", "macos"};
constexpr std::string_view kSharedPlatform = "shared";

enum class NamespaceKind {
  // One of this platform's namespaces.
  kPlatform,
  // `ns:native/shared/<library>`: a cross-platform library a plugin declares,
  // resolved against this platform's metadata.
  kShared,
  // Another platform's namespace, where every name is absent.
  kOtherPlatform,
};

struct Namespace {
  // Canonical: the platform segment is the family's single spelling.
  std::string specifier;
  std::string module;
  NamespaceKind kind;

  // Filled by ResolveMembership. A namespace whose module the metadata lacks
  // has no `own` module, and nothing resolves in it.
  const ModuleMeta* own = nullptr;
  // The modules whose declarations the namespace exports: its own and every
  // module it re-exports.
  std::unordered_set<const ModuleMeta*> members;
  // Metadata from a generator that records no re-exports: any module counts.
  bool anyModule = false;
};

struct ParsedSpecifier {
  Namespace ns;
  std::string symbol;
};

std::vector<std::string_view> SplitSegments(std::string_view rest) {
  std::vector<std::string_view> segments;
  size_t start = 0;
  while (true) {
    size_t slash = rest.find('/', start);
    segments.push_back(rest.substr(start, slash == std::string_view::npos ? slash : slash - start));
    if (slash == std::string_view::npos) {
      return segments;
    }
    start = slash + 1;
  }
}

// Parses `ns:native/<platform>/<namespace>`, or with `withSymbol` the resolve()
// form `ns:native/<platform>/<namespace>/<Name>`. On failure returns false with
// `error` set.
bool ParseSpecifier(const std::string& specifier, bool withSymbol, ParsedSpecifier& out,
                    std::string& error) {
  std::string_view view(specifier);
  if (view.substr(0, kPrefix.size()) != kPrefix) {
    error = "'" + specifier + "' is not an ns:native specifier";
    return false;
  }
  std::vector<std::string_view> segments = SplitSegments(view.substr(kPrefix.size()));
  bool anyEmpty = false;
  for (std::string_view segment : segments) {
    anyEmpty = anyEmpty || segment.empty();
  }

  size_t expected = withSymbol ? 3 : 2;
  if (!anyEmpty && segments.size() == 3 && !withSymbol) {
    error = "'" + specifier + "' names a single symbol: import its namespace 'ns:native/" +
            std::string(segments[0]) + "/" + std::string(segments[1]) + "', or call resolve('" +
            specifier + "') from 'ns:native'";
    return false;
  }
  if (anyEmpty || segments.size() != expected) {
    error = withSymbol ? "resolve() expects 'ns:native/<platform>/<namespace>/<Name>', got '" +
                             specifier + "'"
                       : "'" + specifier +
                             "' is not a native namespace: name one, as in "
                             "'ns:native/<platform>/<namespace>' (for example "
                             "'ns:native/ios/UIKit')";
    return false;
  }

  std::string_view platform = segments[0];
  NamespaceKind kind = NamespaceKind::kOtherPlatform;
  for (std::string_view alias : kPlatformAliases) {
    if (platform == alias) {
      platform = kPlatform;
      kind = NamespaceKind::kPlatform;
      break;
    }
  }
  if (platform == kSharedPlatform) {
    kind = NamespaceKind::kShared;
  }

  out.ns.module = std::string(segments[1]);
  out.ns.kind = kind;
  out.ns.specifier = std::string(kPrefix) + std::string(platform) + "/" + out.ns.module;
  out.symbol = withSymbol ? std::string(segments[2]) : std::string();
  return true;
}

void ResolveMembership(Namespace& ns) {
  if (ns.kind == NamespaceKind::kOtherPlatform) {
    return;
  }
  std::unordered_map<std::string_view, const ModuleMeta*> modulesByName;
  for (const PtrTo<ModuleMeta>& module : MetaFile::instance()->topLevelModulesTable()->modules) {
    modulesByName.emplace(module.value().getName(), module.valuePtr());
  }
  auto own = modulesByName.find(ns.module);
  if (own == modulesByName.end()) {
    return;
  }
  ns.own = own->second;
  ns.members.insert(ns.own);
  if (!ns.own->hasReexports()) {
    ns.anyModule = true;
    return;
  }
  for (const String& name : ns.own->reexports()) {
    auto member = modulesByName.find(name.valuePtr());
    if (member != modulesByName.end()) {
      ns.members.insert(member->second);
    }
  }
}

// The metadata entry `name` stands for in `ns`, or null when the namespace
// doesn't export it. One name can be declared by several modules; the
// namespace's own declaration wins over a re-exported one. Entries the
// running OS version lacks count only when `includeUnavailable` is set.
const Meta* FindMeta(const Namespace& ns, const std::string& name,
                     bool includeUnavailable = false) {
  if (ns.own == nullptr) {
    return nullptr;
  }
  const GlobalTable<GlobalTableType::ByJsName>* table = MetaFile::instance()->globalTableJs();
  const Meta* meta = table->findMetaWhere(name.c_str(), [&](const Meta* candidate) {
    return (includeUnavailable || candidate->isAvailable()) &&
           candidate->topLevelModule() == ns.own;
  });
  if (meta != nullptr) {
    return meta;
  }
  return table->findMetaWhere(name.c_str(), [&](const Meta* candidate) {
    return (includeUnavailable || candidate->isAvailable()) &&
           (ns.anyModule || ns.members.count(candidate->topLevelModule()) > 0);
  });
}

std::string AbsentMessage(const Namespace& ns, const std::string& name, bool missingSymbol) {
  if (ns.kind == NamespaceKind::kOtherPlatform) {
    return "'" + name + "' from '" + ns.specifier + "' is not available on " +
           std::string(kPlatform);
  }
  if (ns.own == nullptr) {
    return "'" + ns.specifier + "' is not a namespace in this app's metadata";
  }
  if (missingSymbol) {
    return "'" + name + "' from '" + ns.specifier +
           "' is in this app's metadata but missing at runtime (a newer OS, or a library the "
           "app doesn't link)";
  }
  // Metadata lookups compare C strings.
  if (name.find('\0') == std::string::npos) {
    if (FindMeta(ns, name, /*includeUnavailable*/ true) != nullptr) {
      return "'" + name + "' from '" + ns.specifier + "' is not available on this OS version";
    }
    if (ArgConverter::GetMeta(name) != nullptr) {
      return "'" + name + "' is not exported by '" + ns.specifier + "'";
    }
  }
  return "'" + name + "' from '" + ns.specifier +
         "' is not in this app's metadata (excluded, or unavailable on this target)";
}

// The value `name` resolves to in `ns`; empty when absent, with
// `missingSymbol` set when the namespace exports the name but the process
// lacks its native symbol. `memoizable` is false for native variables, whose
// value is read on every access.
Local<Value> Materialize(Local<Context> context, const Namespace& ns, const std::string& name,
                         bool& memoizable, bool* missingSymbol = nullptr) {
  memoizable = false;
  if (missingSymbol != nullptr) {
    *missingSymbol = false;
  }
  // Metadata lookups compare C strings.
  if (name.find('\0') != std::string::npos) {
    return Local<Value>();
  }
  const Meta* meta = FindMeta(ns, name);
  if (meta == nullptr) {
    return Local<Value>();
  }
  Local<Value> value = MetadataBuilder::ResolveMetaValue(context, meta);
  // After ResolveMetaValue, which loads the class's framework if it has to.
  bool classMissing = meta->type() == MetaType::Interface && objc_getClass(meta->name()) == nil;
  if (value.IsEmpty() || classMissing || (value->IsUndefined() && meta->type() != MetaType::Var)) {
    if (missingSymbol != nullptr) {
      *missingSymbol = true;
    }
    return Local<Value>();
  }
  memoizable = meta->type() != MetaType::Var;
  return value;
}

struct NativeNamespaceState {
  Global<ObjectTemplate> namespaceTemplate;
  // Keyed by canonical specifier. Namespace objects point at their
  // description through internal field 0, so descriptions live as long as
  // the state.
  std::unordered_map<std::string, std::unique_ptr<Namespace>> namespaces;
  std::unordered_map<std::string, Global<Object>> objects;
  std::unordered_map<std::string, Global<Module>> modules;
  // The (namespace, name) being memoized as an own property of its namespace
  // object: defining it re-enters the interceptors before the property exists.
  const Namespace* memoizing = nullptr;
  std::string memoizingName;
};

const Namespace* GetNamespace(NativeNamespaceState* state, const Namespace& parsed) {
  auto it = state->namespaces.find(parsed.specifier);
  if (it != state->namespaces.end()) {
    return it->second.get();
  }
  auto description = std::make_unique<Namespace>(parsed);
  ResolveMembership(*description);
  const Namespace* result = description.get();
  state->namespaces.emplace(parsed.specifier, std::move(description));
  return result;
}

const Namespace* NamespaceOf(Local<Object> holder) {
  return static_cast<const Namespace*>(
      holder->GetAlignedPointerFromInternalField(0, v8::kEmbedderDataTypeTagDefault));
}

bool IsMemoizing(NativeNamespaceState* state, const Namespace* ns, Local<v8::Name> property) {
  if (state == nullptr || state->memoizing != ns || !property->IsString()) {
    return false;
  }
  return tns::ToString(v8::Isolate::GetCurrent(), property) == state->memoizingName;
}

Intercepted NamespaceGetter(Local<v8::Name> property, const PropertyCallbackInfo<Value>& info) {
  if (!property->IsString()) {
    return Intercepted::kNo;
  }
  Isolate* isolate = info.GetIsolate();
  Local<Object> holder = info.Holder();
  const Namespace* ns = NamespaceOf(holder);
  NativeNamespaceState* state = Caches::StateFor<NativeNamespaceState>(isolate);
  if (ns == nullptr || state == nullptr || IsMemoizing(state, ns, property)) {
    return Intercepted::kNo;
  }

  std::string name = tns::ToString(isolate, property);
  Local<Context> context = isolate->GetCurrentContext();
  bool memoizable = false;
  Local<Value> value;
  {
    TryCatch tc(isolate);
    value = Materialize(context, *ns, name, memoizable);
    if (tc.HasCaught()) {
      tc.ReThrow();
      return Intercepted::kYes;
    }
  }
  if (value.IsEmpty()) {
    return Intercepted::kNo;
  }

  if (memoizable) {
    // A real own property, which the kNonMasking interceptor never sees again.
    TryCatch tc(isolate);
    state->memoizing = ns;
    state->memoizingName = name;
    (void)holder->DefineOwnProperty(
        context, property, value, static_cast<PropertyAttribute>(ReadOnly | DontEnum | DontDelete));
    state->memoizing = nullptr;
    state->memoizingName.clear();
  }
  info.GetReturnValue().Set(value);
  return Intercepted::kYes;
}

// Both the setter and the definer: V8 routes a define of a new property
// through the setter interceptor too, so the memoizing define passes both.
Intercepted Reject(const std::string& name, const char* verb,
                   const PropertyCallbackInfo<v8::Boolean>& info) {
  Isolate* isolate = info.GetIsolate();
  info.GetReturnValue().Set(false);
  if (info.ShouldThrowOnError()) {
    const Namespace* ns = NamespaceOf(info.Holder());
    std::string specifier = ns != nullptr ? ns->specifier : "ns:native";
    isolate->ThrowException(Exception::TypeError(
        tns::ToV8String(isolate, std::string("Cannot ") + verb + " '" + name + "' on '" +
                                     specifier + "': ns:native namespaces are read-only")));
  }
  return Intercepted::kYes;
}

Intercepted RejectWrite(Local<v8::Name> property, const PropertyCallbackInfo<v8::Boolean>& info) {
  Isolate* isolate = info.GetIsolate();
  if (IsMemoizing(Caches::StateFor<NativeNamespaceState>(isolate), NamespaceOf(info.Holder()),
                  property)) {
    return Intercepted::kNo;
  }
  return Reject(property->IsString() ? tns::ToString(isolate, property) : "a symbol", "define",
                info);
}

Intercepted NamespaceSetter(Local<v8::Name> property, Local<Value> value,
                            const PropertyCallbackInfo<v8::Boolean>& info) {
  return RejectWrite(property, info);
}

Intercepted NamespaceDefiner(Local<v8::Name> property, const PropertyDescriptor& desc,
                             const PropertyCallbackInfo<v8::Boolean>& info) {
  return RejectWrite(property, info);
}

// A member nothing has read yet is no own property, so V8 would report its
// deletion as done.
Intercepted NamespaceDeleter(Local<v8::Name> property,
                             const PropertyCallbackInfo<v8::Boolean>& info) {
  if (!property->IsString()) {
    return Intercepted::kNo;
  }
  Isolate* isolate = info.GetIsolate();
  const Namespace* ns = NamespaceOf(info.Holder());
  if (ns == nullptr) {
    return Intercepted::kNo;
  }
  std::string name = tns::ToString(isolate, property);
  bool memoizable = false;
  if (Materialize(isolate->GetCurrentContext(), *ns, name, memoizable).IsEmpty()) {
    return Intercepted::kNo;
  }
  return Reject(name, "delete", info);
}

Intercepted IndexedSetter(uint32_t index, Local<Value> value,
                          const PropertyCallbackInfo<v8::Boolean>& info) {
  return Reject(std::to_string(index), "define", info);
}

Intercepted IndexedDefiner(uint32_t index, const PropertyDescriptor& desc,
                           const PropertyCallbackInfo<v8::Boolean>& info) {
  return Reject(std::to_string(index), "define", info);
}

// `in` and hasOwnProperty: present exactly when a read finds a value.
Intercepted NamespaceQuery(Local<v8::Name> property, const PropertyCallbackInfo<Integer>& info) {
  if (!property->IsString()) {
    return Intercepted::kNo;
  }
  Isolate* isolate = info.GetIsolate();
  const Namespace* ns = NamespaceOf(info.Holder());
  NativeNamespaceState* state = Caches::StateFor<NativeNamespaceState>(isolate);
  if (ns == nullptr || IsMemoizing(state, ns, property)) {
    return Intercepted::kNo;
  }
  bool memoizable = false;
  if (Materialize(isolate->GetCurrentContext(), *ns, tns::ToString(isolate, property), memoizable)
          .IsEmpty()) {
    return Intercepted::kNo;
  }
  info.GetReturnValue().Set(static_cast<int32_t>(ReadOnly | DontEnum | DontDelete));
  return Intercepted::kYes;
}

MaybeLocal<Object> GetOrCreateNamespace(Local<Context> context, const Namespace& parsed) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  NativeNamespaceState* state = Caches::StateFor<NativeNamespaceState>(isolate);
  if (state == nullptr) {
    return MaybeLocal<Object>();
  }
  auto it = state->objects.find(parsed.specifier);
  if (it != state->objects.end()) {
    return it->second.Get(isolate);
  }

  if (state->namespaceTemplate.IsEmpty()) {
    Local<v8::FunctionTemplate> constructor = v8::FunctionTemplate::New(isolate);
    Local<ObjectTemplate> tmpl = constructor->InstanceTemplate();
    tmpl->SetInternalFieldCount(1);
    tmpl->SetHandler(NamedPropertyHandlerConfiguration(
        NamespaceGetter, NamespaceSetter, NamespaceQuery, NamespaceDeleter, nullptr,
        NamespaceDefiner, nullptr, Local<Value>(), PropertyHandlerFlags::kNonMasking));
    tmpl->SetHandler(IndexedPropertyHandlerConfiguration(
        nullptr, IndexedSetter, static_cast<IndexedPropertyQueryCallback>(nullptr), nullptr,
        nullptr, IndexedDefiner, static_cast<IndexedPropertyDescriptorCallback>(nullptr)));
    // kNonMasking: the interceptor only answers for names the prototype
    // chain lacks, so the chain must stay Object.prototype.
    tmpl->SetImmutableProto();
    // Instances inherit the constructor's `prototype`. V8 makes that a fresh
    // extensible object, and anything written to it would shadow every
    // member nothing has read yet, so point it at Object.prototype before
    // the first instance exists.
    Local<v8::Function> function;
    Local<Value> objectPrototype = v8::Object::New(isolate)->GetPrototype();
    if (!constructor->GetFunction(context).ToLocal(&function) ||
        function->Set(context, tns::ToV8String(isolate, "prototype"), objectPrototype)
            .IsNothing()) {
      return MaybeLocal<Object>();
    }
    state->namespaceTemplate.Reset(isolate, tmpl);
  }

  Local<Object> object;
  if (!state->namespaceTemplate.Get(isolate)->NewInstance(context).ToLocal(&object)) {
    return MaybeLocal<Object>();
  }
  const Namespace* description = GetNamespace(state, parsed);
  object->SetAlignedPointerInInternalField(0, const_cast<Namespace*>(description),
                                           v8::kEmbedderDataTypeTagDefault);
  state->objects.emplace(parsed.specifier, Global<Object>(isolate, object));
  return object;
}

bool ArgumentSpecifier(const FunctionCallbackInfo<Value>& info, const char* function,
                       std::string& specifier) {
  Isolate* isolate = info.GetIsolate();
  if (info.Length() < 1 || !info[0]->IsString()) {
    isolate->ThrowException(Exception::TypeError(tns::ToV8String(
        isolate, std::string(function) + "() expects an ns:native specifier string")));
    return false;
  }
  specifier = tns::ToString(isolate, info[0]);
  return true;
}

void NamespaceCallback(const FunctionCallbackInfo<Value>& info) {
  Isolate* isolate = info.GetIsolate();
  std::string specifier;
  if (!ArgumentSpecifier(info, "namespace", specifier)) {
    return;
  }
  ParsedSpecifier parsed;
  std::string error;
  if (!ParseSpecifier(specifier, false, parsed, error)) {
    isolate->ThrowException(Exception::TypeError(tns::ToV8String(isolate, error)));
    return;
  }
  Local<Object> object;
  if (GetOrCreateNamespace(isolate->GetCurrentContext(), parsed.ns).ToLocal(&object)) {
    info.GetReturnValue().Set(object);
  }
}

void Resolve(const FunctionCallbackInfo<Value>& info, bool throwIfAbsent) {
  Isolate* isolate = info.GetIsolate();
  std::string specifier;
  if (!ArgumentSpecifier(info, throwIfAbsent ? "resolve" : "tryResolve", specifier)) {
    return;
  }
  ParsedSpecifier parsed;
  std::string error;
  if (!ParseSpecifier(specifier, true, parsed, error)) {
    isolate->ThrowException(Exception::TypeError(tns::ToV8String(isolate, error)));
    return;
  }
  NativeNamespaceState* state = Caches::StateFor<NativeNamespaceState>(isolate);
  if (state == nullptr) {
    return;
  }
  const Namespace& ns = *GetNamespace(state, parsed.ns);
  bool memoizable = false;
  bool missingSymbol = false;
  Local<Value> value;
  {
    TryCatch tc(isolate);
    value =
        Materialize(isolate->GetCurrentContext(), ns, parsed.symbol, memoizable, &missingSymbol);
    if (tc.HasCaught()) {
      tc.ReThrow();
      return;
    }
  }
  if (!value.IsEmpty()) {
    info.GetReturnValue().Set(value);
    return;
  }
  if (throwIfAbsent) {
    isolate->ThrowException(Exception::Error(
        tns::ToV8String(isolate, AbsentMessage(ns, parsed.symbol, missingSymbol))));
  }
}

void ResolveCallback(const FunctionCallbackInfo<Value>& info) { Resolve(info, true); }

void TryResolveCallback(const FunctionCallbackInfo<Value>& info) { Resolve(info, false); }

MaybeLocal<Module> NoDependencies(Local<Context> context, Local<v8::String> specifier,
                                  Local<FixedArray> import_attributes, Local<Module> referrer) {
  return MaybeLocal<Module>();
}

MaybeLocal<Value> EvaluateNamespaceModule(Local<Context> context, Local<Module> module) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  std::string specifier = tns::ToString(isolate, module->GetResourceName());
  ParsedSpecifier parsed;
  std::string error;
  if (!ParseSpecifier(specifier, false, parsed, error)) {
    isolate->ThrowException(Exception::Error(tns::ToV8String(isolate, error)));
    return MaybeLocal<Value>();
  }
  Local<Object> object;
  if (!GetOrCreateNamespace(context, parsed.ns).ToLocal(&object) ||
      module->SetSyntheticModuleExport(isolate, tns::ToV8String(isolate, "default"), object)
          .IsNothing()) {
    return MaybeLocal<Value>();
  }
  Local<Promise::Resolver> resolver;
  if (!Promise::Resolver::New(context).ToLocal(&resolver) ||
      !resolver->Resolve(context, v8::Undefined(isolate)).FromMaybe(false)) {
    return MaybeLocal<Value>();
  }
  return resolver->GetPromise();
}

}  // namespace

bool NativeNamespaces::IsNamespaceSpecifier(const std::string& specifier) {
  return std::string_view(specifier).substr(0, kPrefix.size()) == kPrefix;
}

MaybeLocal<Module> NativeNamespaces::GetModule(Local<Context> context,
                                               const std::string& specifier) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  ParsedSpecifier parsed;
  std::string error;
  if (!ParseSpecifier(specifier, false, parsed, error)) {
    isolate->ThrowException(Exception::Error(tns::ToV8String(isolate, error)));
    return MaybeLocal<Module>();
  }
  NativeNamespaceState* state = Caches::StateFor<NativeNamespaceState>(isolate);
  if (state == nullptr) {
    return MaybeLocal<Module>();
  }
  const std::string& canonical = parsed.ns.specifier;
  auto it = state->modules.find(canonical);
  if (it != state->modules.end()) {
    Local<Module> cached = it->second.Get(isolate);
    if (cached->GetStatus() != Module::kErrored) {
      return cached;
    }
    state->modules.erase(it);
  }

  Local<v8::String> exportNames[] = {tns::ToV8String(isolate, "default")};
  Local<Module> module = Module::CreateSyntheticModule(
      isolate, tns::ToV8String(isolate, canonical),
      MemorySpan<const Local<v8::String>>(exportNames, 1), EvaluateNamespaceModule);
  // No dependencies and no user code: importers only ever see it evaluated.
  if (!module->InstantiateModule(context, &NoDependencies).FromMaybe(false) ||
      module->Evaluate(context).IsEmpty()) {
    return MaybeLocal<Module>();
  }
  state->modules.emplace(canonical, Global<Module>(isolate, module));
  return module;
}

MaybeLocal<Object> NativeNamespaces::Binding(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  Local<Object> binding = Object::New(isolate);
  struct Entry {
    const char* name;
    FunctionCallback callback;
  };
  constexpr Entry kEntries[] = {
      {"namespace", NamespaceCallback},
      {"resolve", ResolveCallback},
      {"tryResolve", TryResolveCallback},
  };
  for (const Entry& entry : kEntries) {
    Local<v8::Function> function;
    Local<v8::String> name = tns::ToV8String(isolate, entry.name);
    if (!v8::Function::New(context, entry.callback, Local<Value>(), 1, ConstructorBehavior::kThrow)
             .ToLocal(&function)) {
      return MaybeLocal<Object>();
    }
    function->SetName(name);
    if (!binding->CreateDataProperty(context, name, function).FromMaybe(false)) {
      return MaybeLocal<Object>();
    }
  }
  return binding;
}

}  // namespace tns
