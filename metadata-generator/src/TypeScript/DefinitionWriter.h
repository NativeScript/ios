#pragma once

#include <Meta/TypeFactory.h>

#include <functional>
#include <map>
#include <sstream>
#include <string>
#include <unordered_set>

#include "DocSetManager.h"
#include "Meta/MetaEntities.h"

namespace TypeScript {
class DefinitionWriter : Meta::MetaVisitor {
 public:
  typedef std::pair<clang::Module*, std::vector<Meta::Meta*> > ModuleMetas;

  DefinitionWriter(ModuleMetas& module, Meta::TypeFactory& typeFactory,
                   std::string docSetPath)
      : _module(module), _typeFactory(typeFactory), _docSet(docSetPath) {}

  std::string write();

  // The `ns:native/ios/<Module>` declarations of every module, by file name:
  // `ns!<Module>.d.ts` declares the module (and the members its categories
  // add to other modules' classes), `global!<Module>.d.ts` aliases its
  // declarations as globals. `index.d.ts` references every module file;
  // `globals.d.ts` references index.d.ts and every alias file. Without
  // `globalAliases`, neither the alias files nor globals.d.ts are written.
  static std::map<std::string, std::string> writeModules(
      std::vector<ModuleMetas>& modules, Meta::TypeFactory& typeFactory,
      const std::string& docSetPath, bool globalAliases);

  static bool applyManualChanges;

  virtual void visit(Meta::InterfaceMeta* meta) override;

  virtual void visit(Meta::ProtocolMeta* meta) override;

  virtual void visit(Meta::CategoryMeta* meta) override;

  virtual void visit(Meta::FunctionMeta* meta) override;

  virtual void visit(Meta::StructMeta* meta) override;

  virtual void visit(Meta::UnionMeta* meta) override;

  virtual void visit(Meta::EnumMeta* meta) override;

  virtual void visit(Meta::VarMeta* meta) override;

  virtual void visit(Meta::MethodMeta* meta) override;

  virtual void visit(Meta::PropertyMeta* meta) override;

  virtual void visit(Meta::EnumConstantMeta* meta) override;

 private:
  template <class Member>
  using CompoundMemberMap =
      std::map<std::string, std::pair<Meta::BaseClassMeta*, Member*> >;

  struct ModuleSet;
  struct ModuleScope;

  // One member line of a class body, in the order the class declares it.
  struct ClassMember {
    enum Kind { Instance, StaticMethod, StaticProperty, Pinned };
    Kind kind;
    // The declaring method or property; null for the iterator signature.
    Meta::Meta* member;
    // The class or protocol `member` is collected from.
    Meta::BaseClassMeta* owner;
    bool leadingNewline;
    // The line without indentation, or empty when nothing is written.
    std::function<std::string()> render;
    std::function<std::string()> comment;
  };

  DefinitionWriter(ModuleMetas& module, Meta::TypeFactory& typeFactory,
                   std::string docSetPath, ModuleSet* moduleSet)
      : _module(module),
        _typeFactory(typeFactory),
        _docSet(docSetPath),
        _moduleSet(moduleSet) {}

  // Also stores, in `initializerTokenTypes`, the token object type of each
  // constructor written, which the class's `Initializers` type unions.
  void forEachClassMember(
      Meta::InterfaceMeta* meta,
      const std::function<void(const ClassMember&)>& callback,
      std::vector<std::string>* initializerTokenTypes = nullptr);
  void writeModuleClassMember(
      Meta::InterfaceMeta* meta, const std::string& typeParameters,
      const std::unordered_map<Meta::ProtocolMeta*, std::string>& homes,
      const ClassMember& member);
  const std::unordered_map<std::string, std::string>& declaredMembers(
      Meta::InterfaceMeta* meta);
  static std::string memberName(const ClassMember& member);
  bool inheritsIdentically(Meta::InterfaceMeta* meta, const std::string& name,
                           const std::string& declaration);

  void writeMembers(const std::vector<Meta::RecordField>& fields,
                    std::vector<TSComment> fieldsComments);
  std::string propertyLine(
      Meta::PropertyMeta* meta, Meta::BaseClassMeta* owner,
      Meta::InterfaceMeta* target,
      const CompoundMemberMap<Meta::PropertyMeta>& compoundProperties);
  static std::string writeModuleFile(const std::string& moduleName,
                                     ModuleSet& moduleSet);
  static std::string writeGlobalShim(
      ModuleMetas& module, std::unordered_set<std::string>& writtenValues,
      std::unordered_set<std::string>& writtenTypes);
  static std::string commentReference(const Meta::Meta& meta);
  static std::string globalName(const Meta::Meta& meta);
  static const char* declareKeyword();
  static const char* exportKeyword();
  static bool renamesForGlobalScope();

  static void getInheritedMembersRecursive(
      Meta::InterfaceMeta* interface,
      CompoundMemberMap<Meta::MethodMeta>* staticMethods,
      CompoundMemberMap<Meta::MethodMeta>* instanceMethods,
      CompoundMemberMap<Meta::PropertyMeta>* staticProperties,
      CompoundMemberMap<Meta::PropertyMeta>* instanceProperties);

  static void getProtocolMembersRecursive(
      Meta::ProtocolMeta* protocol,
      CompoundMemberMap<Meta::MethodMeta>* staticMethods,
      CompoundMemberMap<Meta::MethodMeta>* instanceMethods,
      CompoundMemberMap<Meta::PropertyMeta>* staticProperties,
      CompoundMemberMap<Meta::PropertyMeta>* instanceProperties,
      std::unordered_set<Meta::ProtocolMeta*>& visitedProtocols);

  // An initializer's constructor tokens as a TypeScript object type, an
  // object that may hold no keys for one with none (init).
  static std::string writeInitializerTokens(Meta::MethodMeta* method);
  static std::string writeConstructor(
      const CompoundMemberMap<Meta::MethodMeta>::value_type& initializer,
      const Meta::BaseClassMeta* owner);
  static std::string writeMethod(Meta::MethodMeta* meta,
                                 Meta::BaseClassMeta* owner,
                                 bool canUseThisType = false);
  static std::string writeMethod(
      CompoundMemberMap<Meta::MethodMeta>::value_type& method,
      Meta::BaseClassMeta* owner,
      const std::unordered_set<Meta::ProtocolMeta*>& protocols,
      bool canUseThisType = false);
  static std::string writeProperty(Meta::PropertyMeta* meta,
                                   Meta::BaseClassMeta* owner,
                                   bool optOutTypeChecking);
  static std::string writeFunctionProto(
      const std::vector<Meta::Type*>& signature);
  static std::string localizeReference(const std::string& jsName,
                                       std::string moduleName);
  static std::string localizeReference(const Meta::Meta& meta);
  static std::string tsifyType(const Meta::Type& type,
                               const bool isParam = false,
                               const bool suppressNull = false);
  static std::string computeMethodReturnType(const Meta::Type* retType,
                                             const Meta::BaseClassMeta* owner,
                                             bool canUseThisType = false);
  std::string getTypeArgumentsStringOrEmpty(
      const clang::ObjCObjectType* objectType);

  static bool hasClosedGenerics(const Meta::Type& type);

  ModuleMetas& _module;
  Meta::TypeFactory& _typeFactory;
  DocSetManager _docSet;
  std::unordered_set<std::string> _importedModules;
  std::ostringstream _buffer;
  ModuleSet* _moduleSet = nullptr;

  // The `declare module` block being written; null for global output.
  static ModuleScope* _scope;
};
}  // namespace TypeScript
