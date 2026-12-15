#include "DefinitionWriter.h"

#include <clang/AST/DeclObjC.h>

#include <algorithm>
#include <iterator>
#include <memory>
#include <set>

#include "Meta/NameRetrieverVisitor.h"
#include "Meta/Utils.h"
#include "Utils/StringUtils.h"

namespace TypeScript {
using namespace Meta;

static std::unordered_set<std::string> hiddenMethods = {
    "retain",        "release", "autorelease",
    "allocWithZone", "zone",    "countByEnumeratingWithStateObjectsCount"};

// Text placed inside a /* */ comment: a type may carry its own comment
// (`any /* Protocol */`), whose terminator would end the enclosing one.
static std::string insideBlockComment(std::string text) {
  for (size_t at = text.find("*/"); at != std::string::npos;
       at = text.find("*/", at)) {
    text.replace(at, 2, "* /");
  }
  return text;
}

static std::unordered_set<std::string> bannedIdentifiers = {"function",
                                                            "arguments", "in"};

// Names a static member can't take when it moves into a namespace as a
// `function`, `var` or `const`.
static std::unordered_set<std::string> reservedWords = {
    "arguments", "await",      "break",     "case",    "catch",      "class",
    "const",     "continue",   "debugger",  "default", "delete",     "do",
    "else",      "enum",       "eval",      "export",  "extends",    "false",
    "finally",   "for",        "function",  "if",      "implements", "import",
    "in",        "instanceof", "interface", "let",     "new",        "null",
    "package",   "private",    "protected", "public",  "return",     "static",
    "super",     "switch",     "this",      "throw",   "true",       "try",
    "typeof",    "var",        "void",      "while",   "with",       "yield"};

// Names a type alias can't take, besides the reserved words.
static std::unordered_set<std::string> predefinedTypeNames = {
    "any",    "bigint", "boolean", "never",     "number",
    "object", "string", "symbol",  "undefined", "unknown"};

static const char* nativeModulePrefix = "ns:native/ios/";

static std::string moduleFileName(const std::string& module) {
  return "ns!" + module + ".d.ts";
}

static std::string globalFileName(const std::string& module) {
  return "global!" + module + ".d.ts";
}

static std::string topLevelModuleName(const std::string& fullModuleName) {
  return fullModuleName.substr(0, fullModuleName.find('.'));
}

static std::string topLevelModuleName(const ::Meta::Meta& meta) {
  return meta.module->getTopLevelModule()->getFullModuleName();
}

// The names a `declare module` block imports from other modules, each bound
// to a local name that doesn't shadow one the block's module declares.
class ImportSet {
 public:
  std::string add(const std::string& module, const std::string& name,
                  const std::unordered_set<std::string>& declaredNames) {
    std::string& local = _byModule[module][name];
    if (local.empty()) {
      std::string candidate = name;
      for (int i = 0;
           candidate == "interop" || declaredNames.count(candidate) ||
           _locals.count(candidate);
           i++) {
        candidate = module + "_" + name + (i ? std::to_string(i) : "");
      }
      _locals.insert(candidate);
      local = candidate;
    }
    return local;
  }

  void collectModules(std::set<std::string>& modules) const {
    for (auto& module : _byModule) {
      modules.insert(module.first);
    }
  }

  void write(std::ostream& output) const {
    for (auto& module : _byModule) {
      output << "import { ";
      bool first = true;
      for (auto& name : module.second) {
        output << (first ? "" : ", ") << name.first;
        if (name.second != name.first) {
          output << " as " << name.second;
        }
        first = false;
      }
      output << " } from \"" << nativeModulePrefix << module.first << "\";"
             << std::endl;
    }
  }

 private:
  std::map<std::string, std::map<std::string, std::string>> _byModule;
  std::unordered_set<std::string> _locals;
};

// Members a module's categories add to a class another module declares,
// written into the category module's file as a block of the class's module.
struct AugmentedClass {
  std::string typeParameters;
  std::ostringstream instanceMembers;
  std::ostringstream staticMembers;
};

struct Augmentation {
  ImportSet imports;
  std::map<std::string, AugmentedClass> classes;
};

struct DefinitionWriter::ModuleSet {
  std::map<std::string, clang::Module*> modules;
  std::unordered_map<std::string, std::unordered_set<std::string>> ownNames;
  std::map<std::string, std::string> bodies;
  std::map<std::string, ImportSet> bodyImports;
  std::map<std::string, std::vector<std::string>> reexportLines;
  // module -> (name, declaring module) for names two of the modules it
  // re-exports declare, which `export *` alone leaves ambiguous
  std::map<std::string, std::map<std::string, std::string>> explicitReexports;
  // category module -> class module -> members
  std::map<std::string, std::map<std::string, Augmentation>> augmentations;
  // class -> member name (prefixed `static ` for static members) -> the
  // member as the class declares it
  std::unordered_map<::Meta::InterfaceMeta*,
                     std::unordered_map<std::string, std::string>>
      declaredMembers;
};

struct DefinitionWriter::ModuleScope {
  std::string module;
  const std::unordered_set<std::string>* ownNames;
  // Null renders every reference by its declared name and records nothing.
  ImportSet* imports;
};

DefinitionWriter::ModuleScope* DefinitionWriter::_scope = nullptr;

template <class T>
class ValueOverride {
 public:
  ValueOverride(T& slot, T value) : _slot(slot), _previous(slot) {
    _slot = value;
  }
  ~ValueOverride() { _slot = _previous; }

 private:
  T& _slot;
  T _previous;
};

bool DefinitionWriter::applyManualChanges = false;

const char* DefinitionWriter::declareKeyword() {
  return _scope ? "export " : "declare ";
}

const char* DefinitionWriter::exportKeyword() {
  return _scope ? "export " : "";
}

// `UIEvent` and `AudioBuffer` collide with DOM globals, so the global output
// renames them; inside a `declare module` block they keep their names.
bool DefinitionWriter::renamesForGlobalScope() {
  return DefinitionWriter::applyManualChanges && !_scope;
}

std::string DefinitionWriter::globalName(const ::Meta::Meta& meta) {
  if (DefinitionWriter::applyManualChanges) {
    if (meta.jsName == "AudioBuffer") {
      return "_AudioBuffer";
    } else if (meta.jsName == "UIEvent") {
      return "_UIEvent";
    }
  }
  return meta.jsName;
}

static std::string sanitizeParameterName(const std::string& parameterName) {
  if (bannedIdentifiers.find(parameterName) != bannedIdentifiers.end()) {
    return "_" + parameterName;
  } else {
    return parameterName;
  }
}

static std::string getTypeParametersStringOrEmpty(
    const clang::ObjCInterfaceDecl* interfaceDecl) {
  std::ostringstream output;
  if (clang::ObjCTypeParamList* typeParameters =
          interfaceDecl->getTypeParamListAsWritten()) {
    if (typeParameters->size()) {
      output << "<";
      for (unsigned i = 0; i < typeParameters->size(); i++) {
        clang::ObjCTypeParamDecl* typeParam = *(typeParameters->begin() + i);
        output << typeParam->getNameAsString();
        if (i < typeParameters->size() - 1) {
          output << ", ";
        }
      }
      output << ">";
    }
  }

  return output.str();
}

// A subclass can declare an initializer it inherits unavailable
// (NS_UNAVAILABLE), which drops it from that subclass's metadata entirely, so
// whether the class still answers to it is decided by the declaration nearest
// to the class.
static bool isInheritedInitializerUnavailable(const InterfaceMeta* meta,
                                              const MethodMeta* method) {
  const auto* interfaceDecl =
      clang::dyn_cast_or_null<clang::ObjCInterfaceDecl>(meta->declaration);
  const auto* methodDecl =
      clang::dyn_cast_or_null<clang::ObjCMethodDecl>(method->declaration);
  if (interfaceDecl == nullptr || methodDecl == nullptr) {
    return false;
  }
  const clang::ObjCMethodDecl* nearest =
      interfaceDecl->lookupInstanceMethod(methodDecl->getSelector());
  if (nearest == nullptr) {
    return false;
  }
  if (nearest->hasAttr<clang::UnavailableAttr>()) {
    return true;
  }
  for (const auto* availability :
       nearest->specific_attrs<clang::AvailabilityAttr>()) {
    if (availability->getPlatform()->getName() == "ios" &&
        availability->getUnavailable()) {
      return true;
    }
  }
  return false;
}

static std::vector<std::string> getTypeParameterNames(
    const clang::ObjCInterfaceDecl* interfaceDecl) {
  std::vector<std::string> params;
  if (clang::ObjCTypeParamList* typeParameters =
          interfaceDecl->getTypeParamListAsWritten()) {
    if (typeParameters->size()) {
      for (unsigned i = 0; i < typeParameters->size(); i++) {
        clang::ObjCTypeParamDecl* typeParam = *(typeParameters->begin() + i);
        params.push_back(typeParam->getNameAsString());
      }
    }
  }
  return params;
}

std::string DefinitionWriter::getTypeArgumentsStringOrEmpty(
    const clang::ObjCObjectType* objectType) {
  std::ostringstream output;
  llvm::ArrayRef<clang::QualType> typeArgs = objectType->getTypeArgsAsWritten();
  if (!typeArgs.empty()) {
    output << "<";
    for (unsigned i = 0; i < typeArgs.size(); i++) {
      output << tsifyType(*_typeFactory.create(typeArgs[i]));
      if (i < typeArgs.size() - 1) {
        output << ", ";
      }
    }
    output << ">";
  } else {
    /* Fill implicit id parameters in similar cases:
     * @interface MyInterface<ObjectType1, ObjectType2>
     * @interface MyDerivedInterface : MyInterface
     */
    if (clang::ObjCTypeParamList* typeParameters =
            objectType->getInterface()->getTypeParamListAsWritten()) {
      if (typeParameters->size()) {
        output << "<";
        for (unsigned i = 0; i < typeParameters->size(); i++) {
          output << localizeReference("NSObject", "ObjectiveC");
          if (i < typeParameters->size() - 1) {
            output << ", ";
          }
        }
        output << ">";
      }
    }
  }

  return output.str();
}

void DefinitionWriter::forEachClassMember(
    InterfaceMeta* meta,
    const std::function<void(const ClassMember&)>& callback,
    std::vector<std::string>* initializerTokenTypesOut) {
  CompoundMemberMap<MethodMeta> compoundStaticMethods;
  for (MethodMeta* method : meta->staticMethods) {
    compoundStaticMethods.emplace(method->jsName, std::make_pair(meta, method));
  }

  CompoundMemberMap<MethodMeta> compoundInstanceMethods;
  for (MethodMeta* method : meta->instanceMethods) {
    compoundInstanceMethods.emplace(method->jsName,
                                    std::make_pair(meta, method));
  }

  CompoundMemberMap<PropertyMeta> baseClassInstanceProperties;
  CompoundMemberMap<PropertyMeta> ownInstanceProperties;
  for (PropertyMeta* property : meta->instanceProperties) {
    if (ownInstanceProperties.find(property->jsName) ==
        ownInstanceProperties.end()) {
      ownInstanceProperties.emplace(property->jsName,
                                    std::make_pair(meta, property));
    }
  }

  CompoundMemberMap<PropertyMeta> baseClassStaticProperties;
  CompoundMemberMap<PropertyMeta> ownStaticProperties;
  for (PropertyMeta* property : meta->staticProperties) {
    if (ownStaticProperties.find(property->jsName) ==
        ownStaticProperties.end()) {
      ownStaticProperties.emplace(property->jsName,
                                  std::make_pair(meta, property));
    }
  }

  std::unordered_set<ProtocolMeta*> inheritedProtocols;

  CompoundMemberMap<MethodMeta> inheritedStaticMethods;
  getInheritedMembersRecursive(meta, &inheritedStaticMethods, nullptr, nullptr,
                               nullptr);
  for (auto& methodPair : inheritedStaticMethods) {
    MethodMeta* method = methodPair.second.second;
    if (!method->signature[0]->stripNullability()->is(TypeInstancetype)) {
      continue;
    }
    if (compoundStaticMethods.find(method->jsName) !=
        compoundStaticMethods.end()) {
      continue;
    }
    compoundStaticMethods.emplace(methodPair);
  }

  CompoundMemberMap<PropertyMeta> protocolInheritedStaticProperties;
  CompoundMemberMap<PropertyMeta> protocolInheritedInstanceProperties;
  std::unordered_set<ProtocolMeta*> protocols;
  for (ProtocolMeta* protocol : meta->protocols) {
    getProtocolMembersRecursive(
        protocol, &compoundStaticMethods, &compoundInstanceMethods,
        &protocolInheritedStaticProperties,
        &protocolInheritedInstanceProperties, protocols);
  }

  std::unordered_set<ProtocolMeta*> immediateProtocols;
  for (auto protocol : protocols) {
    if (inheritedProtocols.find(protocol) == inheritedProtocols.end()) {
      immediateProtocols.insert(protocol);
    }
  }

  auto propertyKind = [](PropertyMeta* property) {
    return clang::cast<clang::ObjCPropertyDecl>(property->declaration)
                   ->isClassProperty()
               ? ClassMember::StaticProperty
               : ClassMember::Instance;
  };

  for (auto& methodPair : compoundStaticMethods) {
    if (ownStaticProperties.find(methodPair.first) !=
        ownStaticProperties.end()) {
      continue;
    }

    MethodMeta* method = methodPair.second.second;
    BaseClassMeta* owner = methodPair.second.first;
    callback({ClassMember::StaticMethod, method, owner, true,
              [&]() {
                std::string output =
                    writeMethod(methodPair, meta, immediateProtocols);
                return output.empty() ? output : "static " + output;
              },
              [&]() {
                return _docSet.getCommentFor(method, owner).toString("\t");
              }});
  }

  auto propertyMember = [&](PropertyMeta* propertyMeta, BaseClassMeta* owner,
                            const CompoundMemberMap<PropertyMeta>& base) {
    callback(
        {propertyKind(propertyMeta), propertyMeta, owner, true,
         [&]() { return propertyLine(propertyMeta, owner, meta, base); },
         [&]() {
           return _docSet.getCommentFor(propertyMeta, owner).toString("\t");
         }});
  };

  for (auto& propertyPair : ownInstanceProperties) {
    BaseClassMeta* owner = propertyPair.second.first;
    PropertyMeta* propertyMeta = propertyPair.second.second;

    if (owner == meta) {
      propertyMember(propertyMeta, owner, baseClassInstanceProperties);
    }
  }

  for (auto& propertyPair : ownStaticProperties) {
    BaseClassMeta* owner = propertyPair.second.first;
    PropertyMeta* propertyMeta = propertyPair.second.second;

    if (owner == meta) {
      propertyMember(propertyMeta, owner, baseClassInstanceProperties);
    }
  }

  for (auto& propertyPair : protocolInheritedInstanceProperties) {
    BaseClassMeta* owner = propertyPair.second.first;
    PropertyMeta* propertyMeta = propertyPair.second.second;

    bool isDuplicated = ownInstanceProperties.find(propertyMeta->jsName) !=
                        ownInstanceProperties.end();
    if (immediateProtocols.find(reinterpret_cast<ProtocolMeta*>(owner)) !=
            immediateProtocols.end() &&
        !isDuplicated) {
      propertyMember(propertyMeta, owner, baseClassInstanceProperties);
    }
  }

  for (auto& propertyPair : protocolInheritedStaticProperties) {
    BaseClassMeta* owner = propertyPair.second.first;
    PropertyMeta* propertyMeta = propertyPair.second.second;
    propertyMember(propertyMeta, owner, baseClassStaticProperties);
  }

  auto objectAtIndexedSubscript =
      compoundInstanceMethods.find("objectAtIndexedSubscript");
  if (objectAtIndexedSubscript != compoundInstanceMethods.end()) {
    MethodMeta* method = objectAtIndexedSubscript->second.second;
    callback({ClassMember::Pinned, method,
              objectAtIndexedSubscript->second.first, false,
              [&]() {
                return "[index: number]: " +
                       computeMethodReturnType(method->signature[0], meta,
                                               true) +
                       ";";
              },
              []() { return std::string(); }});
  }

  if (compoundInstanceMethods.find("countByEnumeratingWithStateObjectsCount") !=
      compoundInstanceMethods.end()) {
    callback(
        {ClassMember::Pinned, nullptr, meta, false,
         []() { return std::string("[Symbol.iterator](): Iterator<any>;"); },
         []() { return std::string(); }});
  }

  // Every initializer the class answers to, inherited ones included: a class
  // that declares any constructor hides all of its base class's in TypeScript.
  CompoundMemberMap<MethodMeta> initializers;
  for (auto& methodPair : compoundInstanceMethods) {
    if (methodPair.second.second->getFlags(MethodIsInitializer)) {
      initializers.insert(methodPair);
    }
  }
  CompoundMemberMap<MethodMeta> inheritedInstanceMethods;
  getInheritedMembersRecursive(meta, nullptr, &inheritedInstanceMethods,
                               nullptr, nullptr);
  for (auto& methodPair : inheritedInstanceMethods) {
    MethodMeta* method = methodPair.second.second;
    if (!method->getFlags(MethodIsInitializer) ||
        initializers.find(methodPair.first) != initializers.end() ||
        isInheritedInitializerUnavailable(meta, method)) {
      continue;
    }
    initializers.insert(methodPair);
  }

  // Initializers whose tokens coincide (one with an NSError** out parameter and
  // one without) are the same overload in TypeScript, so each shape is written
  // once.
  std::vector<std::string> initializerTokenTypes;
  for (auto& methodPair : initializers) {
    std::string tokenType = writeInitializerTokens(methodPair.second.second);
    if (std::find(initializerTokenTypes.begin(), initializerTokenTypes.end(),
                  tokenType) != initializerTokenTypes.end()) {
      continue;
    }
    initializerTokenTypes.push_back(tokenType);
    MethodMeta* method = methodPair.second.second;
    BaseClassMeta* owner = methodPair.second.first;
    callback({ClassMember::Pinned, method, owner, true,
              [&]() { return writeConstructor(methodPair, meta); },
              [&]() {
                return _docSet.getCommentFor(method, owner).toString("\t");
              }});
  }

  // The form a subclass's super(...) takes: its own options plus
  // [interop.initializer.args] naming one of the initializers above.
  if (!initializerTokenTypes.empty()) {
    // Bare names: parametersString may carry constraints, which a reference
    // can't.
    std::vector<std::string> typeParameterNames = getTypeParameterNames(
        clang::cast<clang::ObjCInterfaceDecl>(meta->declaration));
    std::string typeArguments;
    for (size_t i = 0; i < typeParameterNames.size(); i++) {
      typeArguments += (i == 0 ? "<" : ", ") + typeParameterNames[i];
    }
    if (!typeArguments.empty()) {
      typeArguments += ">";
    }
    std::string initializersTypeName =
        (renamesForGlobalScope() ? globalName(*meta) : meta->jsName) +
        ".Initializers" + typeArguments;
    callback({ClassMember::Pinned, nullptr, meta, true,
              [initializersTypeName]() {
                return "constructor(args: interop.Args<{}, " +
                       initializersTypeName + ">);";
              },
              []() { return std::string(); }});
  }
  if (initializerTokenTypesOut != nullptr) {
    *initializerTokenTypesOut = std::move(initializerTokenTypes);
  }

  // A method named like an inherited property shadows it on the prototype, so
  // JS sees a function there; TypeScript cannot override a property with a
  // method, so the method is written as an untyped property instead.
  CompoundMemberMap<PropertyMeta> shadowableInstanceProperties(
      protocolInheritedInstanceProperties);
  getInheritedMembersRecursive(meta, nullptr, nullptr, nullptr,
                               &shadowableInstanceProperties);

  for (auto& methodPair : compoundInstanceMethods) {
    if (ownInstanceProperties.find(methodPair.first) !=
        ownInstanceProperties.end()) {
      continue;
    }

    MethodMeta* method = methodPair.second.second;
    BaseClassMeta* owner = methodPair.second.first;
    bool shadowsProperty = shadowableInstanceProperties.find(methodPair.first) !=
                           shadowableInstanceProperties.end();
    callback({ClassMember::Instance, method, owner, true,
              [&, shadowsProperty]() {
                std::string output =
                    writeMethod(methodPair, meta, immediateProtocols, true);
                if (!shadowsProperty || output.empty()) {
                  return output;
                }
                size_t comment = output.find(" // inherited from ");
                std::string signature = output.substr(0, comment);
                std::string suffix = comment == std::string::npos
                                         ? std::string()
                                         : output.substr(comment);
                if (!signature.empty() && signature.back() == ';') {
                  signature.pop_back();
                }
                return method->jsName + ": any; /* " +
                       insideBlockComment(signature) + " */" + suffix;
              },
              [&]() {
                return _docSet.getCommentFor(method, owner).toString("\t");
              }});
  }
}

// The modules each protocol of `meta` is adopted in: the class's own module
// when the @interface (or a category in the same module) adopts it, directly
// or through another protocol, otherwise the module of the first category
// that does.
static std::unordered_map<ProtocolMeta*, std::string> protocolHomes(
    InterfaceMeta* meta, const std::string& classModule,
    std::vector<std::string>& rootHomes) {
  std::unordered_set<const clang::ObjCProtocolDecl*> declared;
  const clang::ObjCInterfaceDecl* interfaceDecl =
      clang::cast<clang::ObjCInterfaceDecl>(meta->declaration)->getDefinition();
  if (interfaceDecl != nullptr) {
    for (const clang::ObjCProtocolDecl* protocol : interfaceDecl->protocols()) {
      declared.insert(protocol->getCanonicalDecl());
    }
  }

  for (ProtocolMeta* protocol : meta->protocols) {
    std::string home = classModule;
    auto category = meta->categoryProtocolModules.find(protocol);
    if (!declared.count(
            clang::cast<clang::ObjCProtocolDecl>(protocol->declaration)
                ->getCanonicalDecl()) &&
        category != meta->categoryProtocolModules.end() &&
        category->second != nullptr) {
      home = category->second->getTopLevelModule()->getFullModuleName();
    }
    rootHomes.push_back(home);
  }

  std::unordered_map<ProtocolMeta*, std::string> homes;
  std::function<void(ProtocolMeta*, const std::string&)> assign =
      [&](ProtocolMeta* protocol, const std::string& home) {
        if (homes.emplace(protocol, home).second) {
          for (ProtocolMeta* inherited : protocol->protocols) {
            assign(inherited, home);
          }
        }
      };
  for (size_t i = 0; i < meta->protocols.size(); i++) {
    if (rootHomes[i] == classModule) {
      assign(meta->protocols[i], classModule);
    }
  }
  for (size_t i = 0; i < meta->protocols.size(); i++) {
    assign(meta->protocols[i], rootHomes[i]);
  }
  return homes;
}

std::string DefinitionWriter::memberName(const ClassMember& member) {
  return (member.kind == ClassMember::Instance ? "" : "static ") +
         member.member->jsName;
}

static std::string memberDeclaration(const std::string& line) {
  return line.substr(0, line.find(" // inherited from "));
}

const std::unordered_map<std::string, std::string>&
DefinitionWriter::declaredMembers(InterfaceMeta* meta) {
  auto cached = _moduleSet->declaredMembers.find(meta);
  if (cached != _moduleSet->declaredMembers.end()) {
    return cached->second;
  }

  ModuleScope scope{topLevelModuleName(*meta), _scope->ownNames, nullptr};
  ValueOverride<ModuleScope*> override(_scope, &scope);
  std::unordered_map<std::string, std::string> members;
  forEachClassMember(meta, [&](const ClassMember& member) {
    if (member.kind == ClassMember::Pinned) {
      return;
    }
    std::string line = member.render();
    if (!line.empty()) {
      members.emplace(memberName(member), memberDeclaration(line));
    }
  });
  return _moduleSet->declaredMembers.emplace(meta, std::move(members))
      .first->second;
}

// Whether the closest base class declaring the member declares it as
// `declaration`, so that the class inherits exactly that member.
bool DefinitionWriter::inheritsIdentically(InterfaceMeta* meta,
                                           const std::string& name,
                                           const std::string& declaration) {
  for (InterfaceMeta* base = meta->base; base != nullptr; base = base->base) {
    const std::unordered_map<std::string, std::string>& members =
        declaredMembers(base);
    auto declared = members.find(name);
    if (declared != members.end()) {
      return declared->second == declaration;
    }
  }
  return false;
}

// A parameterless instancetype class method of a root class (`alloc`, `new`).
// The module output declares it once, `this`-typed, instead of copying it onto
// every subclass with the subclass as the return type: TypeScript instantiates
// the members merged into a class once per subclass that redeclares a static,
// which made those copies dominate check time and memory.
static bool returnsReceiverInstance(const BaseClassMeta& owner,
                                    const ::Meta::Meta& member) {
  if (!owner.is(MetaType::Interface) ||
      static_cast<const InterfaceMeta&>(owner).base != nullptr ||
      !member.is(MetaType::Method)) {
    return false;
  }
  const MethodMeta& method = static_cast<const MethodMeta&>(member);
  return method.signature.size() == 1 &&
         method.signature[0]->stripNullability()->is(TypeInstancetype);
}

// Writes a member into the class body, or, when a category of another module
// declares it, into that module's augmentation of the class. A copy of a base
// class or protocol member is dropped when the class would inherit the same
// member from its closest base class declaring it. Constructors, the indexer
// and the iterator stay in the class body, as does a static member whose name
// a namespace can't declare.
void DefinitionWriter::writeModuleClassMember(
    InterfaceMeta* meta, const std::string& typeParameters,
    const std::unordered_map<ProtocolMeta*, std::string>& homes,
    const ClassMember& member) {
  const std::string& classModule = _scope->module;
  bool copied = member.owner != meta;

  if (member.kind == ClassMember::StaticMethod &&
      returnsReceiverInstance(*member.owner, *member.member)) {
    // A generic class keeps its copy as an overload, so explicit type
    // arguments (`NSMutableArray.alloc<string>()`) still apply; the
    // `this`-typed overload comes first so a non-generic subclass resolves
    // to itself.
    if (copied && typeParameters.empty()) {
      return;
    }
    std::string line = member.render();
    if (line.empty()) {
      return;
    }
    if (member.leadingNewline) {
      _buffer << std::endl;
    }
    _buffer << member.comment() << "\tstatic " << member.member->jsName
            << "<T extends abstract new (...args: any) => any>(this: T): "
               "InstanceType<T>;"
            << std::endl;
    if (copied) {
      _buffer << "\t" << line << std::endl;
    }
    return;
  }

  if (copied && member.kind != ClassMember::Pinned) {
    ModuleScope canonical{classModule, _scope->ownNames, nullptr};
    std::string line;
    {
      ValueOverride<ModuleScope*> override(_scope, &canonical);
      line = member.render();
    }
    if (line.empty() || inheritsIdentically(meta, memberName(member),
                                            memberDeclaration(line))) {
      return;
    }
  }

  std::string home = classModule;
  if (member.kind != ClassMember::Pinned) {
    std::string memberModule = topLevelModuleName(*member.member);
    if (!copied) {
      home = memberModule;
    } else if (member.owner->is(MetaType::Protocol)) {
      auto protocolHome = homes.find(static_cast<ProtocolMeta*>(member.owner));
      if (protocolHome != homes.end()) {
        home = protocolHome->second;
      }
    } else if (memberModule != topLevelModuleName(*member.owner)) {
      home = memberModule;
    }
    if (member.kind != ClassMember::Instance &&
        reservedWords.count(member.member->jsName)) {
      home = classModule;
    }
  }

  if (home == classModule) {
    std::string line = member.render();
    if (line.empty()) {
      return;
    }
    if (member.leadingNewline) {
      _buffer << std::endl;
    }
    _buffer << member.comment() << "\t" << line << std::endl;
    return;
  }

  Augmentation& augmentation = _moduleSet->augmentations[home][classModule];
  ModuleScope scope{classModule, _scope->ownNames, &augmentation.imports};
  std::string line;
  {
    ValueOverride<ModuleScope*> override(_scope, &scope);
    line = member.render();
  }
  if (line.empty()) {
    return;
  }

  AugmentedClass& augmented = augmentation.classes[meta->jsName];
  augmented.typeParameters = typeParameters;
  std::ostringstream& output = member.kind == ClassMember::Instance
                                   ? augmented.instanceMembers
                                   : augmented.staticMembers;
  if (member.leadingNewline) {
    output << std::endl;
  }
  output << member.comment() << "\t";
  static const std::string staticPrefix = "static ";
  static const std::string readonlyPrefix = "readonly ";
  if (member.kind == ClassMember::StaticMethod) {
    output << "function " << line.substr(staticPrefix.size());
  } else if (member.kind == ClassMember::StaticProperty) {
    std::string declaration = line.substr(staticPrefix.size());
    if (declaration.compare(0, readonlyPrefix.size(), readonlyPrefix) == 0) {
      output << "const " << declaration.substr(readonlyPrefix.size());
    } else {
      output << "var " << declaration;
    }
  } else {
    output << line;
  }
  output << std::endl;
}

void DefinitionWriter::visit(InterfaceMeta* meta) {
  std::string metaJsName = meta->jsName;
  std::string parametersString = getTypeParametersStringOrEmpty(
      clang::cast<clang::ObjCInterfaceDecl>(meta->declaration));

  if (DefinitionWriter::applyManualChanges) {
    if (metaJsName == "UIEvent") {
      if (renamesForGlobalScope()) {
        metaJsName = "_UIEvent";
      }
    } else if (metaJsName == "HMMutableCharacteristicEvent") {
      // We need to add 'extends NSObject in order to inherit NSObject
      // properties. By default it is exported as <TriggerValueType>
      // @interface HMMutableCharacteristicEvent<TriggerValueType :
      // id<NSCopying>> : HMCharacteristicEvent
      parametersString = "<TriggerValueType extends " +
                         localizeReference("NSObject", "ObjectiveC") + ">";
    }
  }

  _buffer << std::endl
          << _docSet.getCommentFor(meta).toString("") << declareKeyword()
          << "class " << metaJsName << parametersString;
  if (meta->base != nullptr) {
    _buffer << " extends " << localizeReference(*meta->base)
            << getTypeArgumentsStringOrEmpty(
                   clang::cast<clang::ObjCInterfaceDecl>(meta->declaration)
                       ->getSuperClassType());
  }

  std::unordered_map<ProtocolMeta*, std::string> homes;
  std::vector<std::string> rootHomes;
  if (_scope) {
    homes = protocolHomes(meta, _scope->module, rootHomes);
  }
  std::vector<std::string> implemented;
  for (size_t i = 0; i < meta->protocols.size(); i++) {
    if (!_scope || rootHomes[i] == _scope->module) {
      implemented.push_back(localizeReference(*meta->protocols[i]));
    }
  }
  if (implemented.size()) {
    _buffer << " implements ";
    for (size_t i = 0; i < implemented.size(); i++) {
      _buffer << implemented[i];
      if (i < implemented.size() - 1) {
        _buffer << ", ";
      }
    }
  }
  _buffer << " {" << std::endl;

  std::vector<std::string> initializerTokenTypes;
  forEachClassMember(
      meta,
      [&](const ClassMember& member) {
        if (_scope) {
          writeModuleClassMember(meta, parametersString, homes, member);
          return;
        }
        std::string line = member.render();
        if (line.empty()) {
          return;
        }
        if (member.leadingNewline) {
          _buffer << std::endl;
        }
        _buffer << member.comment() << "\t" << line << std::endl;
      },
      &initializerTokenTypes);

  _buffer << "}" << std::endl;

  // Module output declares it for every class, `never` for one without
  // initializers, because the global aliases refer to it unconditionally.
  if (!initializerTokenTypes.empty() || _scope) {
    _buffer << std::endl
            << declareKeyword() << "namespace " << metaJsName << " {"
            << std::endl;
    _buffer << "\t/** The initializer token objects " << metaJsName
            << " answers to, for [interop.initializer.args]. */" << std::endl;
    _buffer << "\ttype Initializers" << parametersString << " = ";
    for (size_t i = 0; i < initializerTokenTypes.size(); i++) {
      _buffer << (i > 0 ? " | " : "") << initializerTokenTypes[i];
    }
    if (initializerTokenTypes.empty()) {
      _buffer << "never";
    }
    _buffer << ";" << std::endl << "}" << std::endl;
  }
}

std::string DefinitionWriter::propertyLine(
    PropertyMeta* propertyMeta, BaseClassMeta* owner, InterfaceMeta* target,
    const CompoundMemberMap<PropertyMeta>& baseClassProperties) {
  std::ostringstream output;

  if (clang::cast<clang::ObjCPropertyDecl>(propertyMeta->declaration)
          ->isClassProperty()) {
    output << "static ";
  }

  if (!propertyMeta->setter) {
    output << "readonly ";
  }

  bool optOutTypeChecking = false;
  auto result = baseClassProperties.find(propertyMeta->jsName);
  if (result != baseClassProperties.end()) {
    optOutTypeChecking = result->second.second->getter->signature[0] !=
                         propertyMeta->getter->signature[0];
  }
  std::string declaration =
      writeProperty(propertyMeta, target, optOutTypeChecking);
  if (declaration.empty()) {
    return std::string();
  }
  output << declaration;

  if (owner != target) {
    output << " // inherited from " << commentReference(*owner);
  }

  return output.str();
}

void DefinitionWriter::getInheritedMembersRecursive(
    InterfaceMeta* interface, CompoundMemberMap<MethodMeta>* staticMethods,
    CompoundMemberMap<MethodMeta>* instanceMethods,
    CompoundMemberMap<PropertyMeta>* staticProperties,
    CompoundMemberMap<PropertyMeta>* instanceProperties) {
  auto base = interface->base;
  if (!base) {
    return;
  }

  if (staticMethods) {
    for (MethodMeta* method : base->staticMethods) {
      if (staticMethods->find(method->jsName) == staticMethods->end()) {
        staticMethods->emplace(method->jsName, std::make_pair(base, method));
      }
    }
  }

  if (instanceMethods) {
    for (MethodMeta* method : base->instanceMethods) {
      if (instanceMethods->find(method->jsName) == instanceMethods->end()) {
        instanceMethods->emplace(method->jsName, std::make_pair(base, method));
      }
    }
  }

  if (staticProperties) {
    for (PropertyMeta* property : base->staticProperties) {
      if (staticProperties->find(property->jsName) == staticProperties->end()) {
        staticProperties->emplace(property->jsName,
                                  std::make_pair(base, property));
      }
    }
  }

  if (instanceProperties) {
    for (PropertyMeta* property : base->instanceProperties) {
      if (instanceProperties->find(property->jsName) ==
          instanceProperties->end()) {
        instanceProperties->emplace(property->jsName,
                                    std::make_pair(base, property));
      }
    }
  }

  // accumulate...
  std::unordered_set<ProtocolMeta*> protocols;
  for (auto protocol : base->protocols) {
    getProtocolMembersRecursive(protocol, staticMethods, instanceMethods,
                                staticProperties, instanceProperties,
                                protocols);
  }

  getInheritedMembersRecursive(base, staticMethods, instanceMethods,
                               staticProperties, instanceProperties);
}

void DefinitionWriter::getProtocolMembersRecursive(
    ProtocolMeta* protocolMeta, CompoundMemberMap<MethodMeta>* staticMethods,
    CompoundMemberMap<MethodMeta>* instanceMethods,
    CompoundMemberMap<PropertyMeta>* staticProperties,
    CompoundMemberMap<PropertyMeta>* instanceProperties,
    std::unordered_set<ProtocolMeta*>& visitedProtocols) {
  visitedProtocols.insert(protocolMeta);

  if (staticMethods) {
    for (MethodMeta* method : protocolMeta->staticMethods) {
      if (staticMethods->find(method->jsName) == staticMethods->end()) {
        staticMethods->emplace(method->jsName,
                               std::make_pair(protocolMeta, method));
      }
    }
  }

  if (instanceMethods) {
    for (MethodMeta* method : protocolMeta->instanceMethods) {
      if (instanceMethods->find(method->jsName) == instanceMethods->end()) {
        instanceMethods->emplace(method->jsName,
                                 std::make_pair(protocolMeta, method));
      }
    }
  }

  if (staticProperties) {
    for (PropertyMeta* property : protocolMeta->staticProperties) {
      if (staticProperties->find(property->jsName) == staticProperties->end()) {
        staticProperties->emplace(property->jsName,
                                  std::make_pair(protocolMeta, property));
      }
    }
  }

  if (instanceProperties) {
    for (PropertyMeta* property : protocolMeta->instanceProperties) {
      if (instanceProperties->find(property->jsName) ==
          instanceProperties->end()) {
        instanceProperties->emplace(property->jsName,
                                    std::make_pair(protocolMeta, property));
      }
    }
  }

  for (ProtocolMeta* protocol : protocolMeta->protocols) {
    getProtocolMembersRecursive(protocol, staticMethods, instanceMethods,
                                staticProperties, instanceProperties,
                                visitedProtocols);
  }
}

void DefinitionWriter::visit(ProtocolMeta* meta) {
  _buffer << std::endl << _docSet.getCommentFor(meta).toString("");

  std::string metaName = meta->jsName;

  if (renamesForGlobalScope()) {
    if (metaName == "AudioBuffer") {
      metaName = "_AudioBuffer";
    }
  }

  _buffer << exportKeyword() << "interface " << metaName;
  std::map<std::string, PropertyMeta*> conformedProtocolsProperties;
  if (meta->protocols.size()) {
    _buffer << " extends ";
    for (size_t i = 0; i < meta->protocols.size(); i++) {
      std::transform(meta->protocols[i]->instanceProperties.begin(),
                     meta->protocols[i]->instanceProperties.end(),
                     std::inserter(conformedProtocolsProperties,
                                   conformedProtocolsProperties.end()),
                     [](PropertyMeta* propertyMeta) {
                       return std::make_pair(propertyMeta->jsName,
                                             propertyMeta);
                     });

      _buffer << localizeReference(*meta->protocols[i]);
      if (i < meta->protocols.size() - 1) {
        _buffer << ", ";
      }
    }
  }
  _buffer << " {" << std::endl;

  for (PropertyMeta* property : meta->instanceProperties) {
    bool optOutTypeChecking =
        conformedProtocolsProperties.find(property->jsName) !=
        conformedProtocolsProperties.end();
    _buffer << std::endl
            << _docSet.getCommentFor(property, meta).toString("\t") << "\t"
            << writeProperty(property, meta, optOutTypeChecking) << std::endl;
  }

  for (MethodMeta* method : meta->instanceMethods) {
    if (hiddenMethods.find(method->jsName) == hiddenMethods.end()) {
      _buffer << std::endl
              << _docSet.getCommentFor(method, meta).toString("\t") << "\t"
              << writeMethod(method, meta) << std::endl;
    }
  }

  _buffer << "}" << std::endl;

  _buffer << declareKeyword() << "var " << metaName << ": {" << std::endl;

  _buffer << std::endl << "\tprototype: " << metaName << ";" << std::endl;

  CompoundMemberMap<MethodMeta> compoundStaticMethods;
  for (MethodMeta* method : meta->staticMethods) {
    compoundStaticMethods.emplace(method->jsName, std::make_pair(meta, method));
  }

  std::unordered_set<ProtocolMeta*> protocols;
  for (ProtocolMeta* protocol : meta->protocols) {
    getProtocolMembersRecursive(protocol, &compoundStaticMethods, nullptr,
                                nullptr, nullptr, protocols);
  }

  for (auto& methodPair : compoundStaticMethods) {
    std::string output = writeMethod(methodPair, meta, protocols);
    if (output.size()) {
      MethodMeta* method = methodPair.second.second;
      BaseClassMeta* owner = methodPair.second.first;
      _buffer << std::endl
              << _docSet.getCommentFor(method, owner).toString("\t");
      _buffer << "\t" << output << std::endl;
    }
  }

  _buffer << "};" << std::endl;
}

std::string DefinitionWriter::writeInitializerTokens(MethodMeta* method) {
  if (method->constructorTokens == "") {
    // Not `{}`: a union holding `{}` skips excess-property checks, so a
    // misspelled token would type-check.
    return "Record<string, never>";
  }
  std::vector<std::string> ctorTokens;
  StringUtils::split(method->constructorTokens, ':',
                     std::back_inserter(ctorTokens));
  std::ostringstream output;
  output << "{ ";
  for (size_t i = 0; i < ctorTokens.size(); i++) {
    output << ctorTokens[i] << ": ";
    output << (i + 1 < method->signature.size()
                   ? tsifyType(*method->signature[i + 1], true)
                   : "void")
           << "; ";
  }
  output << "}";
  return output.str();
}

std::string DefinitionWriter::writeConstructor(
    const CompoundMemberMap<MethodMeta>::value_type& initializer,
    const BaseClassMeta* owner) {
  MethodMeta* method = initializer.second.second;
  assert(method->getFlags(MethodIsInitializer));

  std::ostringstream output;

  if (method->constructorTokens == "") {
    output << "constructor();";
  } else {
    output << "constructor(o: " << writeInitializerTokens(method) << ");";
  }

  BaseClassMeta* initializerOwner = initializer.second.first;
  if (initializerOwner != owner) {
    output << " // inherited from " << initializerOwner->jsName;
  }

  return output.str();
}

void getClosedGenericsIfAny(Type& typeIn, std::vector<Type*>& params) {
  Type& type = *typeIn.stripNullability();
  if (type.is(TypeInterface)) {
    const InterfaceType& interfaceType = type.as<InterfaceType>();
    for (size_t i = 0; i < interfaceType.typeArguments.size(); i++) {
      getClosedGenericsIfAny(*interfaceType.typeArguments[i], params);
    }
  } else if (type.is(TypeTypeArgument)) {
    TypeArgumentType* typeArg = &type.as<TypeArgumentType>();
    if (typeArg->visit(NameRetrieverVisitor::instanceTs) != "") {
      if (std::find(params.begin(), params.end(), typeArg) == params.end()) {
        params.push_back(typeArg);
      }
    }
  }
}

std::string DefinitionWriter::writeMethod(MethodMeta* meta,
                                          BaseClassMeta* owner,
                                          bool canUseThisType) {
  const clang::ObjCMethodDecl& methodDecl =
      *clang::dyn_cast<clang::ObjCMethodDecl>(meta->declaration);
  auto parameters = methodDecl.parameters();

  std::vector<std::string> parameterNames;
  std::vector<Type*> paramsGenerics;
  std::vector<std::string> ownerGenerics;
  if (owner->is(Interface)) {
    ownerGenerics = getTypeParameterNames(clang::cast<clang::ObjCInterfaceDecl>(
        static_cast<const InterfaceMeta*>(owner)->declaration));
  }

  std::transform(
      parameters.begin(), parameters.end(), std::back_inserter(parameterNames),
      [](clang::ParmVarDecl* param) { return param->getNameAsString(); });

  for (size_t i = 0; i < parameterNames.size(); i++) {
    getClosedGenericsIfAny(*meta->signature[i + 1], paramsGenerics);
    for (size_t n = 0; n < parameterNames.size(); n++) {
      if (parameterNames[i] == parameterNames[n] && i != n) {
        parameterNames[n] += std::to_string(n);
      }
    }
  }
  if (!paramsGenerics.empty()) {
    for (size_t i = 0; i < paramsGenerics.size(); i++) {
      std::string name =
          paramsGenerics[i]->visit(NameRetrieverVisitor::instanceTs);
      if (std::find(ownerGenerics.begin(), ownerGenerics.end(), name) ==
          ownerGenerics.end()) {
        paramsGenerics.erase(paramsGenerics.begin() + i);
        i--;
      }
    }
  }

  std::ostringstream output;

  output << meta->jsName;
  bool skipGenerics = false;

  if (DefinitionWriter::applyManualChanges) {
    // HMMutableCharacteristicEvent constructors should not have generics.
    // Default export: static alloc<TriggerValueType>():
    // HMMutableCharacteristicEvent<TriggerValueType>;
    if (owner->jsName == "HMMutableCharacteristicEvent" &&
        (meta->jsName == "alloc" || meta->jsName == "new")) {
      skipGenerics = true;
    }
  }

  const Type* retType = meta->signature[0];

  if (!methodDecl.isInstanceMethod() && owner->is(MetaType::Interface)) {
    if ((retType->stripNullability()->is(TypeInstancetype) ||
         DefinitionWriter::hasClosedGenerics(*retType)) &&
        !skipGenerics) {
      output << getTypeParametersStringOrEmpty(
          clang::cast<clang::ObjCInterfaceDecl>(
              static_cast<const InterfaceMeta*>(owner)->declaration));
    } else if (!paramsGenerics.empty()) {
      output << "<";
      for (size_t i = 0; i < paramsGenerics.size(); i++) {
        auto name = paramsGenerics[i]->visit(NameRetrieverVisitor::instanceTs);
        output << name;
        if (i < paramsGenerics.size() - 1) {
          output << ", ";
        }
      }
      output << ">";
    }
  }

  if ((owner->type == MetaType::Protocol &&
       methodDecl.getImplementationControl() ==
           clang::ObjCMethodDecl::ImplementationControl::Optional) ||
      (owner->is(MetaType::Protocol) && meta->getFlags(MethodIsInitializer))) {
    output << "?";
  }

  output << "(";

  size_t lastParamIndex =
      meta->getFlags(::Meta::MetaFlags::MethodHasErrorOutParameter)
          ? (meta->signature.size() - 1)
          : meta->signature.size();

  if (DefinitionWriter::applyManualChanges) {
    // Default export:
    // copy(sender: any): void;
    // ObjC interface:
    // - (IBAction)copy:(nullable id)sender; -> overrides parent class' (UIView)
    // `copy` method
    if (owner->jsName == "PDFView" && meta->jsName == "copy") {
      lastParamIndex = 0;
    }
  }

  for (size_t i = 1; i < lastParamIndex; i++) {
    output << sanitizeParameterName(parameterNames[i - 1]) << ": "
           << tsifyType(*meta->signature[i], true);

    if (i < lastParamIndex - 1) {
      output << ", ";
    }
  }

  // If the method has an NSError** last parameter, emit an optional error
  // parameter
  if (meta->getFlags(::Meta::MetaFlags::MethodHasErrorOutParameter)) {
    // If there were already parameters emitted, ensure we add a comma
    if (lastParamIndex > 1) {
      output << ", ";
    }
    // Emit a typed optional parameter for the NSError** out parameter.
    // We use the conventional name 'error' and the interop.Reference wrapper
    // expected by NativeScript.
    output << "error?: interop.Reference<"
           << localizeReference("NSError", "Foundation") << ">";
  }

  output << "): ";
  if (skipGenerics) {
    output << "any;";
  } else {
    output << computeMethodReturnType(retType, owner, canUseThisType) << ";";
  }

  return output.str();
}

std::string DefinitionWriter::writeMethod(
    CompoundMemberMap<MethodMeta>::value_type& methodPair, BaseClassMeta* owner,
    const std::unordered_set<ProtocolMeta*>& protocols, bool canUseThisType) {
  std::ostringstream output;

  BaseClassMeta* memberOwner = methodPair.second.first;
  MethodMeta* method = methodPair.second.second;

  if (hiddenMethods.find(method->jsName) != hiddenMethods.end()) {
    return std::string();
  }

  bool isOwnMethod = memberOwner == owner;
  bool implementsProtocol =
      protocols.find(static_cast<ProtocolMeta*>(memberOwner)) !=
      protocols.end();
  bool returnsInstanceType =
      method->signature[0]->stripNullability()->is(TypeInstancetype);

  if (isOwnMethod || implementsProtocol || returnsInstanceType) {
    output << writeMethod(method, owner, canUseThisType);
    if (!isOwnMethod && !implementsProtocol) {
      output << " // inherited from " << commentReference(*memberOwner);
    }
  }

  return output.str();
}

std::string DefinitionWriter::writeProperty(PropertyMeta* meta,
                                            BaseClassMeta* owner,
                                            bool optOutTypeChecking) {
  std::ostringstream output;

  if (hiddenMethods.find(meta->jsName) != hiddenMethods.end()) {
    return std::string();
  }

  // prevent writing out empty property names
  if (meta->jsName.length() == 0) {
    return std::string();
  }

  output << meta->jsName;
  if (owner->is(MetaType::Protocol) &&
      clang::dyn_cast<clang::ObjCPropertyDecl>(meta->declaration)
              ->getPropertyImplementation() ==
          clang::ObjCPropertyDecl::PropertyControl::Optional) {
    output << "?";
  }

  std::string returnType = tsifyType(*meta->getter->signature[0]);
  if (optOutTypeChecking) {
    output << ": any; /*" << insideBlockComment(returnType) << " */";
  } else {
    output << ": " << returnType << ";";
  }

  return output.str();
}

void DefinitionWriter::visit(CategoryMeta* meta) {}

void DefinitionWriter::visit(FunctionMeta* meta) {
  const clang::FunctionDecl& functionDecl =
      *clang::dyn_cast<clang::FunctionDecl>(meta->declaration);

  std::ostringstream params;
  for (size_t i = 1; i < meta->signature.size(); i++) {
    std::string name = sanitizeParameterName(
        functionDecl.getParamDecl(i - 1)->getNameAsString());
    params << (name.size() ? name : "p" + std::to_string(i)) << ": "
           << tsifyType(*meta->signature[i], true);
    if (i < meta->signature.size() - 1) {
      params << ", ";
    }
  }

  _buffer << std::endl << _docSet.getCommentFor(meta).toString("");
  _buffer << declareKeyword() << "function " << meta->jsName << "("
          << params.str() << "): ";

  std::string returnName;
  if (meta->name == "UIApplicationMain" || meta->name == "NSApplicationMain" ||
      meta->name == "dispatch_main") {
    returnName = "never";
  } else {
    returnName = tsifyType(*meta->signature[0]);
    if (meta->getFlags(MetaFlags::FunctionReturnsUnmanaged)) {
      returnName = "interop.Unmanaged<" + returnName + ">";
    }
  }

  _buffer << returnName << ";";

  _buffer << std::endl;
}

void DefinitionWriter::visit(StructMeta* meta) {
  std::string metaName = meta->jsName;

  if (renamesForGlobalScope()) {
    if (metaName == "AudioBuffer") {
      metaName = "_AudioBuffer";
    }
  }

  TSComment comment = _docSet.getCommentFor(meta);
  _buffer << std::endl << comment.toString("");

  _buffer << exportKeyword() << "interface " << metaName << " {" << std::endl;
  writeMembers(meta->fields, comment.fields);
  _buffer << "}" << std::endl;

  _buffer << declareKeyword() << "var " << metaName << ": interop.StructType<"
          << metaName << ">;";

  _buffer << std::endl;
}

void DefinitionWriter::visit(UnionMeta* meta) {
  TSComment comment = _docSet.getCommentFor(meta);
  _buffer << std::endl << comment.toString("");

  _buffer << exportKeyword() << "interface " << meta->jsName << " {"
          << std::endl;
  writeMembers(meta->fields, comment.fields);
  _buffer << "}" << std::endl;

  _buffer << std::endl;
}

void DefinitionWriter::writeMembers(const std::vector<RecordField>& fields,
                                    std::vector<TSComment> fieldsComments) {
  for (size_t i = 0; i < fields.size(); i++) {
    if (i < fieldsComments.size()) {
      _buffer << fieldsComments[i].toString("\t");
    }

    // prevent writing empty field names,
    // fixes issue with structs containing emtpy bitfields (ie.
    // __darwin_fp_control)
    if (fields[i].name.length() == 0) {
      continue;
    }

    _buffer << "\t" << fields[i].name << ": " << tsifyType(*fields[i].encoding)
            << ";" << std::endl;
  }
}

void DefinitionWriter::visit(EnumMeta* meta) {
  _buffer << std::endl << _docSet.getCommentFor(meta).toString("");
  _buffer << declareKeyword() << "const enum " << meta->jsName << " {"
          << std::endl;

  std::vector<EnumField>& fields = meta->swiftNameFields.size() != 0
                                       ? meta->swiftNameFields
                                       : meta->fullNameFields;

  for (size_t i = 0; i < fields.size(); i++) {
    _buffer << std::endl
            << _docSet
                   .getCommentFor(meta->fullNameFields[i].name,
                                  MetaType::EnumConstant)
                   .toString("\t");
    _buffer << "\t" << fields[i].name << " = " << fields[i].value;
    if (i < fields.size() - 1) {
      _buffer << ",";
    }
    _buffer << std::endl;
  }

  _buffer << "}";
  _buffer << std::endl;
}

void DefinitionWriter::visit(VarMeta* meta) {
  _buffer << std::endl << _docSet.getCommentFor(meta).toString("");
  _buffer << declareKeyword() << "var " << meta->jsName << ": "
          << tsifyType(*meta->signature) << ";" << std::endl;
}

std::string DefinitionWriter::writeFunctionProto(
    const std::vector<Type*>& signature) {
  std::ostringstream output;
  output << "(";

  for (size_t i = 1; i < signature.size(); i++) {
    output << "p" << i << ": " << tsifyType(*signature[i]);
    if (i < signature.size() - 1) {
      output << ", ";
    }
  }

  output << ") => " << tsifyType(*signature[0]);
  return output.str();
}

void DefinitionWriter::visit(MethodMeta* meta) {}

void DefinitionWriter::visit(PropertyMeta* meta) {}

void DefinitionWriter::visit(EnumConstantMeta* meta) {
  // The member will be printed by its parent EnumMeta as a TS Enum
  if (meta->isScoped) {
    return;
  }

  _buffer << std::endl;
  _buffer << declareKeyword() << "const " << meta->jsName << ": number;";
  _buffer << std::endl;
}

std::string DefinitionWriter::localizeReference(const std::string& jsName,
                                                std::string moduleName) {
  if (_scope) {
    std::string module = topLevelModuleName(moduleName);
    if (module == _scope->module || _scope->imports == nullptr) {
      return jsName;
    }
    return _scope->imports->add(module, jsName, *_scope->ownNames);
  }
  if (DefinitionWriter::applyManualChanges) {
    if (jsName == "AudioBuffer") {
      return "_AudioBuffer";
    } else if (jsName == "UIEvent") {
      return "_UIEvent";
    }
  }
  return jsName;
}

std::string DefinitionWriter::localizeReference(const ::Meta::Meta& meta) {
  return localizeReference(meta.jsName, meta.module->getFullModuleName());
}

std::string DefinitionWriter::commentReference(const ::Meta::Meta& meta) {
  return _scope ? meta.jsName : localizeReference(meta);
}

bool DefinitionWriter::hasClosedGenerics(const Type& typeIn) {
  const Type& type = *typeIn.stripNullability();
  if (type.is(TypeInterface)) {
    const InterfaceType& interfaceType = type.as<InterfaceType>();
    return interfaceType.typeArguments.size();
  }

  return false;
}

std::string DefinitionWriter::tsifyType(const Type& type,
                                        const bool isFuncParam,
                                        const bool suppressNull) {
  switch (type.getType()) {
    case TypeVoid:
      return "void";
    case TypeBool:
      return "boolean";
    case TypeSignedChar:
    case TypeUnsignedChar:
    case TypeShort:
    case TypeUShort:
    case TypeInt:
    case TypeUInt:
    case TypeLong:
    case TypeULong:
    case TypeLongLong:
    case TypeULongLong:
    case TypeFloat:
    case TypeDouble:
      return "number";
    case TypeUnichar:
    case TypeSelector:
      return "string";
    case TypeCString: {
      std::string res = isFuncParam ? "string | " : "";
      Type typeVoid(TypeVoid);
      res += tsifyType(::Meta::PointerType(&typeVoid), isFuncParam);
      return res;
    }
    case TypeProtocol:
      return "any /* Protocol */";
    case TypeClass:
      return "typeof " + localizeReference("NSObject", "ObjectiveC");
    case TypeId: {
      const IdType& idType = type.as<IdType>();
      // We pass string to be marshalled to NSString which conforms to
      // NSCopying. NSCopying is tricky.
      if (idType.protocols.size() == 1 &&
          idType.protocols[0]->jsName != "NSCopying") {
        return localizeReference(*idType.protocols[0]);
      }
      return "any";
    }
    case TypeConstantArray:
      return "interop.Reference<" +
             tsifyType(*type.as<ConstantArrayType>().innerType) + ">";
    case TypeExtVector:
      return "interop.Reference<" +
             tsifyType(*type.as<ExtVectorType>().innerType) + ">";
    case TypeIncompleteArray:
      return "interop.Reference<" +
             tsifyType(*type.as<IncompleteArrayType>().innerType) + ">";
    case TypePointer: {
      const PointerType& pointerType = type.as<PointerType>();
      std::string result =
          (pointerType.innerType->stripNullability()->is(TypeVoid))
              ? "interop.Pointer | interop.Reference<any>"
              : "interop.Pointer | interop.Reference<" +
                    tsifyType(*pointerType.innerType) + ">";
      if (isFuncParam) {
        result += " | ArrayBufferLike | ArrayBufferView";
      }
      if (!suppressNull) {
        result += " | null";
      }
      return result;
    }
    case TypeBlock:
      return writeFunctionProto(type.as<BlockType>().signature);
    case TypeFunctionPointer:
      return "interop.FunctionReference<" +
             writeFunctionProto(type.as<FunctionPointerType>().signature) + ">";
    case TypeInterface:
    case TypeBridgedInterface: {
      if (type.is(TypeType::TypeBridgedInterface) &&
          type.as<BridgedInterfaceType>().isId()) {
        return tsifyType(IdType());
      }

      const InterfaceMeta& interface = type.is(TypeType::TypeInterface) ? *type.as<InterfaceType>().interface : *type.as<BridgedInterfaceType>().bridgedInterface;
      if (interface.name == "NSNumber") {
        return "number";
      } else if (interface.name == "NSString") {
        return "string";
      } else if (interface.name == "NSDate") {
        return "Date";
      }

      if (renamesForGlobalScope()) {
        if (interface.name == "UIEvent") {
          return "_UIEvent";
        }
      }

      std::ostringstream output;
      output << localizeReference(interface);

      bool hasClosedGenerics = DefinitionWriter::hasClosedGenerics(type);
      std::string firstElementType;
      if (hasClosedGenerics) {
        const InterfaceType& interfaceType = type.as<InterfaceType>();
        output << "<";
        for (size_t i = 0; i < interfaceType.typeArguments.size(); i++) {
          std::string argType = tsifyType(*interfaceType.typeArguments[i]);
          output << argType;
          if (i == 0) {
            firstElementType = argType;  // we only need this for NSArray
          }
          if (i < interfaceType.typeArguments.size() - 1) {
            output << ", ";
          }
        }
        output << ">";
      } else {
        // This also translates CFArray to NSArray<any>
        if (auto typeParamList =
                clang::dyn_cast<clang::ObjCInterfaceDecl>(interface.declaration)
                    ->getTypeParamListAsWritten()) {
          output << "<";
          for (size_t i = 0; i < typeParamList->size(); i++) {
            output << "any";
            if (i < typeParamList->size() - 1) {
              output << ", ";
            }
          }
          output << ">";
        }
      }

      std::vector<std::string> protocols;
      if (type.is(TypeType::TypeInterface) &&
          type.as<InterfaceType>().protocols.size() > 0) {
        for (auto& protocol : type.as<InterfaceType>().protocols) {
          if (protocol->jsName != "NSCopying") {
            protocols.push_back(_scope ? localizeReference(*protocol)
                                       : protocol->jsName);
          }
        }
      }

      if (protocols.size() > 0) {
        // Example: -(NSObject<Option> *) getOption;
        // Expected: getOption(): NSObject & Option;
        for (auto& protocol : protocols) {
          output << " & " << protocol;
        }
      } else if (interface.name == "NSArray" && isFuncParam) {
        // In this case, NSArray<string> maps into NSArray<string> | string[]
        // We only do this if there are no protocols, though
        // for the very rare case where someone would do NSArray with a protocol
        // as we can't marshal a JS array into NSArray + protocol
        if (hasClosedGenerics) {
          std::string arrayType = firstElementType;
          output << " | " << arrayType << "[]";
        } else {
          output << " | any[]";
        }
      }

      return output.str();
    }
    case TypeStruct:
      return localizeReference(*type.as<StructType>().structMeta);
    case TypeUnion:
      return localizeReference(*type.as<UnionType>().unionMeta);
    case TypeAnonymousStruct:
    case TypeAnonymousUnion: {
      std::ostringstream output;
      output << "{ ";

      const std::vector<RecordField>& fields =
          type.as<AnonymousStructType>().fields;
      for (auto& field : fields) {
        output << field.name << ": " << tsifyType(*field.encoding) << "; ";
      }

      output << "}";
      return output.str();
    }
    case TypeEnum:
      return localizeReference(*type.as<EnumType>().enumMeta);
    case TypeTypeArgument:
      return type.as<TypeArgumentType>().name;
    case TypeNullable: {
      const NullableType& nullableType = type.as<NullableType>();
      if (nullableType.innerType->stripNullability()->is(TypePointer)) {
        return tsifyType(*nullableType.innerType, isFuncParam);
      }
      return tsifyType(*nullableType.innerType, isFuncParam) + " | null";
    }
    case TypeNonNullable: {
      const NonNullableType& nonNullType = type.as<NonNullableType>();
      bool suppress = isFuncParam;
      return tsifyType(*nonNullType.innerType, isFuncParam, suppress);
    }
    case TypeVaList:
    case TypeInstancetype:
    default:
      break;
  }

  assert(false);
  return "";
}

std::string DefinitionWriter::computeMethodReturnType(
    const Type* retType, const BaseClassMeta* owner, bool instanceMember) {
  std::ostringstream output;
  if (retType->stripNullability()->is(TypeInstancetype)) {
    if (instanceMember) {
      output << "this";
    } else {
      std::string ownerJsName = owner->jsName;

      if (renamesForGlobalScope()) {
        if (ownerJsName == "UIEvent") {
          ownerJsName = "_UIEvent";
        }
      }

      output << ownerJsName;
      if (owner->is(MetaType::Interface)) {
        output << getTypeParametersStringOrEmpty(
            clang::cast<clang::ObjCInterfaceDecl>(
                static_cast<const InterfaceMeta*>(owner)->declaration));
      }
    }
  } else {
    output << tsifyType(*retType);
  }

  return output.str();
}

std::string DefinitionWriter::write() {
  _buffer.clear();
  _importedModules.clear();

  std::unique_ptr<ModuleScope> scope;
  if (_moduleSet != nullptr) {
    std::string name = _module.first->getFullModuleName();
    scope.reset(new ModuleScope{name, &_moduleSet->ownNames[name],
                                &_moduleSet->bodyImports[name]});
  }
  ValueOverride<ModuleScope*> override(_scope, scope.get());

  for (::Meta::Meta* meta : _module.second) {
    meta->visit(this);
  }

  std::ostringstream output;

  output << _buffer.str();

  return output.str();
}

// The modules `export *` lines name so that a module exports everything the
// modules it re-exports declare: a re-exported module is left out when
// another one it re-exports already brings it (the smallest name of a cycle
// is kept), and added back if the remaining lines don't reach it.
static std::map<std::string, std::vector<std::string>> reduceReexports(
    const std::map<std::string, std::set<std::string>>& reexports) {
  std::map<std::string, std::vector<std::string>> lines;
  for (auto& module : reexports) {
    std::vector<std::string>& kept = lines[module.first];
    for (const std::string& candidate : module.second) {
      bool covered = false;
      for (const std::string& other : module.second) {
        const std::set<std::string>& otherReexports = reexports.at(other);
        if (other != candidate && otherReexports.count(candidate) &&
            (!reexports.at(candidate).count(other) || other < candidate)) {
          covered = true;
          break;
        }
      }
      if (!covered) {
        kept.push_back(candidate);
      }
    }
  }

  bool changed = true;
  while (changed) {
    changed = false;
    for (auto& module : reexports) {
      std::set<std::string> reached;
      std::vector<std::string> pending(lines[module.first]);
      while (!pending.empty()) {
        std::string current = pending.back();
        pending.pop_back();
        if (reached.insert(current).second) {
          pending.insert(pending.end(), lines[current].begin(),
                         lines[current].end());
        }
      }
      for (const std::string& candidate : module.second) {
        if (!reached.count(candidate)) {
          lines[module.first].push_back(candidate);
          changed = true;
        }
      }
    }
  }
  return lines;
}

static void writeModuleBlockOpening(std::ostream& output,
                                    const std::string& module,
                                    const ImportSet& imports) {
  output << "declare module \"" << nativeModulePrefix << module << "\" {"
         << std::endl;
  output << "import type * as interop from \"ns:interop\";" << std::endl;
  imports.write(output);
}

std::string DefinitionWriter::writeModuleFile(const std::string& moduleName,
                                              ModuleSet& moduleSet) {
  std::ostringstream output;
  bool declares = moduleSet.bodies.count(moduleName) > 0;

  // Every module the file imports from, re-exports or augments, so that a
  // program can include one module's file and get the declarations it needs.
  // An augmentation of a module no file in the program declares would
  // declare that module instead.
  std::set<std::string> dependencies;
  if (declares) {
    moduleSet.bodyImports[moduleName].collectModules(dependencies);
    const std::vector<std::string>& reexported =
        moduleSet.reexportLines[moduleName];
    dependencies.insert(reexported.begin(), reexported.end());
    for (auto& name : moduleSet.explicitReexports[moduleName]) {
      dependencies.insert(name.second);
    }
  }
  auto categories = moduleSet.augmentations.find(moduleName);
  if (categories != moduleSet.augmentations.end()) {
    for (auto& target : categories->second) {
      dependencies.insert(target.first);
      target.second.imports.collectModules(dependencies);
    }
  }
  dependencies.erase(moduleName);
  for (const std::string& dependency : dependencies) {
    if (moduleSet.bodies.count(dependency)) {
      output << "/// <reference path=\"./" << moduleFileName(dependency)
             << "\" />" << std::endl;
    }
  }

  if (declares) {
    writeModuleBlockOpening(output, moduleName,
                            moduleSet.bodyImports[moduleName]);
    for (const std::string& reexported : moduleSet.reexportLines[moduleName]) {
      output << "export * from \"" << nativeModulePrefix << reexported << "\";"
             << std::endl;
    }
    for (auto& reexported : moduleSet.explicitReexports[moduleName]) {
      output << "export { " << reexported.first << " } from \""
             << nativeModulePrefix << reexported.second << "\";" << std::endl;
    }
    output << moduleSet.bodies[moduleName];
    output << "}" << std::endl;
  }

  auto augmentations = moduleSet.augmentations.find(moduleName);
  if (augmentations != moduleSet.augmentations.end()) {
    for (auto& target : augmentations->second) {
      output << std::endl;
      writeModuleBlockOpening(output, target.first, target.second.imports);
      for (auto& augmented : target.second.classes) {
        std::string instanceMembers = augmented.second.instanceMembers.str();
        std::string staticMembers = augmented.second.staticMembers.str();
        if (!instanceMembers.empty()) {
          output << std::endl
                 << "export interface " << augmented.first
                 << augmented.second.typeParameters << " {" << std::endl
                 << instanceMembers << "}" << std::endl;
        }
        if (!staticMembers.empty()) {
          output << std::endl
                 << "export namespace " << augmented.first << " {" << std::endl
                 << staticMembers << "}" << std::endl;
        }
      }
      output << "}" << std::endl;
    }
  }

  if (declares) {
    output << std::endl
           << "declare module \"ns:native\" {" << std::endl
           << "\tinterface NativeModules {" << std::endl
           << "\t\t\"" << nativeModulePrefix << moduleName
           << "\": typeof import(\"" << nativeModulePrefix << moduleName
           << "\");" << std::endl
           << "\t}" << std::endl
           << "}" << std::endl;
  }

  return output.str();
}

// A function is aliased as a function declaration so it merges, as an
// overload, with a global function of the same name (lib.dom's `close`). A
// name two modules declare is aliased once per declaration space, to the
// first module's declaration.
std::string DefinitionWriter::writeGlobalShim(
    ModuleMetas& module, std::unordered_set<std::string>& writtenValues,
    std::unordered_set<std::string>& writtenTypes) {
  std::string source = "import(\"" + std::string(nativeModulePrefix) +
                       module.first->getFullModuleName() + "\")";
  std::ostringstream output;
  for (::Meta::Meta* meta : module.second) {
    if (meta->is(MetaType::EnumConstant) &&
        meta->as<EnumConstantMeta>().isScoped) {
      continue;
    }

    std::string name = globalName(*meta);
    if (!meta->is(MetaType::Union) && writtenValues.insert(name).second) {
      if (meta->is(MetaType::Function)) {
        std::string function = "typeof " + source + "." + meta->jsName;
        output << "declare function " << name << "(...args: Parameters<"
               << function << ">): ReturnType<" << function << ">;"
               << std::endl;
      } else {
        output << "declare var " << name << ": typeof " << source << "."
               << meta->jsName << ";" << std::endl;
      }
    }

    if ((meta->is(MetaType::Interface) || meta->is(MetaType::Protocol) ||
         meta->is(MetaType::Struct) || meta->is(MetaType::Union) ||
         meta->is(MetaType::Enum)) &&
        writtenTypes.insert(name).second) {
      std::string parameters;
      std::string arguments;
      if (meta->is(MetaType::Interface)) {
        std::vector<std::string> names = getTypeParameterNames(
            clang::cast<clang::ObjCInterfaceDecl>(meta->declaration));
        for (size_t i = 0; i < names.size(); i++) {
          std::string constraint;
          if (DefinitionWriter::applyManualChanges &&
              meta->jsName == "HMMutableCharacteristicEvent") {
            constraint = " extends NSObject";
          }
          parameters += (i ? ", " : "<") + names[i] + constraint + " = any";
          arguments += (i ? ", " : "<") + names[i];
        }
        if (!names.empty()) {
          parameters += ">";
          arguments += ">";
        }
      }
      output << "type " << name << parameters << " = " << source << "."
             << meta->jsName << arguments << ";" << std::endl;
      if (meta->is(MetaType::Interface)) {
        output << "declare namespace " << name << " { type Initializers"
               << parameters << " = " << source << "." << meta->jsName
               << ".Initializers" << arguments << "; }" << std::endl;
      } else if (meta->is(MetaType::Enum)) {
        // Keeps member types (`let mode: UIViewContentMode.Redraw`) working
        // through the alias, as they do with the global const enum.
        EnumMeta& enumMeta = meta->as<EnumMeta>();
        std::vector<EnumField>& fields = enumMeta.swiftNameFields.size() != 0
                                             ? enumMeta.swiftNameFields
                                             : enumMeta.fullNameFields;
        std::ostringstream members;
        for (EnumField& field : fields) {
          if (!reservedWords.count(field.name) &&
              !predefinedTypeNames.count(field.name)) {
            members << " type " << field.name << " = " << source << "."
                    << meta->jsName << "." << field.name << ";";
          }
        }
        if (!members.str().empty()) {
          output << "declare namespace " << name << " {" << members.str()
                 << " }" << std::endl;
        }
      }
    }
  }
  return output.str();
}

std::map<std::string, std::string> DefinitionWriter::writeModules(
    std::vector<ModuleMetas>& modules, TypeFactory& typeFactory,
    const std::string& docSetPath, bool globalAliases) {
  ModuleSet moduleSet;
  for (ModuleMetas& module : modules) {
    std::string name = module.first->getFullModuleName();
    moduleSet.modules[name] = module.first;
    std::unordered_set<std::string>& names = moduleSet.ownNames[name];
    for (::Meta::Meta* meta : module.second) {
      names.insert(meta->jsName);
    }
  }

  for (ModuleMetas& module : modules) {
    DefinitionWriter writer(module, typeFactory, docSetPath, &moduleSet);
    moduleSet.bodies[module.first->getFullModuleName()] = writer.write();
  }

  std::map<std::string, std::set<std::string>> reexports;
  for (auto& module : moduleSet.modules) {
    std::set<std::string>& candidates = reexports[module.first];
    for (const std::string& reexported :
         Utils::getReexportedTopLevelModules(module.second)) {
      if (reexported != module.first && moduleSet.bodies.count(reexported)) {
        candidates.insert(reexported);
      }
    }
  }
  moduleSet.reexportLines = reduceReexports(reexports);

  std::unordered_map<std::string, std::set<std::string>> declaringModules;
  for (ModuleMetas& module : modules) {
    for (::Meta::Meta* meta : module.second) {
      if (!(meta->is(MetaType::EnumConstant) &&
            meta->as<EnumConstantMeta>().isScoped)) {
        declaringModules[meta->jsName].insert(
            module.first->getFullModuleName());
      }
    }
  }
  for (auto& module : moduleSet.bodies) {
    std::set<std::string> reached;
    std::vector<std::string> pending(moduleSet.reexportLines[module.first]);
    while (!pending.empty()) {
      std::string current = pending.back();
      pending.pop_back();
      if (reached.insert(current).second) {
        const std::vector<std::string>& next = moduleSet.reexportLines[current];
        pending.insert(pending.end(), next.begin(), next.end());
      }
    }
    for (auto& declared : declaringModules) {
      if (declared.second.size() < 2 || declared.second.count(module.first)) {
        continue;
      }
      std::vector<std::string> providers;
      std::set_intersection(declared.second.begin(), declared.second.end(),
                            reached.begin(), reached.end(),
                            std::back_inserter(providers));
      if (providers.size() > 1) {
        moduleSet.explicitReexports[module.first][declared.first] =
            providers.front();
      }
    }
  }

  std::set<std::string> fileModules;
  for (auto& body : moduleSet.bodies) {
    fileModules.insert(body.first);
  }
  for (auto& augmentation : moduleSet.augmentations) {
    fileModules.insert(augmentation.first);
  }

  std::map<std::string, std::string> files;
  std::ostringstream index;
  for (const std::string& name : fileModules) {
    std::string file = moduleFileName(name);
    files[file] = writeModuleFile(name, moduleSet);
    index << "/// <reference path=\"./" << file << "\" />" << std::endl;
  }
  files["index.d.ts"] = index.str();
  if (!globalAliases) {
    return files;
  }
  // The shims are a separate entry: they double the declarations a program
  // loads, so only programs still using the global names should pay for them.
  // Each one also stands alone, aliasing what its module exports: it
  // references the module's file and the shims of the modules it re-exports.
  std::ostringstream globals;
  globals << "/// <reference path=\"./index.d.ts\" />" << std::endl;
  std::unordered_set<std::string> globalValues;
  std::unordered_set<std::string> globalTypes;
  for (ModuleMetas& module : modules) {
    std::string name = module.first->getFullModuleName();
    std::ostringstream shim;
    if (moduleSet.bodies.count(name)) {
      shim << "/// <reference path=\"./" << moduleFileName(name) << "\" />"
           << std::endl;
    }
    for (const std::string& reexported : moduleSet.reexportLines[name]) {
      shim << "/// <reference path=\"./" << globalFileName(reexported)
           << "\" />" << std::endl;
    }
    shim << writeGlobalShim(module, globalValues, globalTypes);
    files[globalFileName(name)] = shim.str();
    globals << "/// <reference path=\"./" << globalFileName(name) << "\" />"
            << std::endl;
  }
  files["globals.d.ts"] = globals.str();
  return files;
}
}  // namespace TypeScript
