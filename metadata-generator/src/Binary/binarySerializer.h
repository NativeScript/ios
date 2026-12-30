#pragma once

#include <map>
#include <unordered_map>
#include <unordered_set>

#include "Meta/MetaEntities.h"
#include "binaryFormat.h"
#include "binaryTypeEncodingSerializer.h"

namespace binary {
/*
     * \class BinarySerializer
     * \brief Applies the Visitor pattern for serializing \c Meta::Meta objects in binary format.
     */
class BinarySerializer : public ::Meta::MetaVisitor {
private:
    MetaFile* file;
    BinaryWriter heapWriter;
    BinaryTypeEncodingSerializer typeEncodingSerializer;

    // hasName: whether the JS name has to be stored next to the native one.
    void serializeBase(::Meta::Meta* Meta, binary::Meta& binaryMetaStruct,
                       bool hasName);

    void serializeBase(::Meta::Meta* Meta, binary::Meta& binaryMetaStruct);

    void serializeBaseClass(::Meta::BaseClassMeta* Meta, binary::BaseClassMeta& binaryMetaStruct);

    void serializeMember(::Meta::Meta* meta, const ::Meta::BaseClassMeta* owner,
                         binary::MemberMeta& binaryMetaStruct);

    void serializeMethod(::Meta::MethodMeta* Meta,
                         const ::Meta::BaseClassMeta* owner,
                         binary::MethodMeta& binaryMetaStruct);

    // Whether \c accessor differs from the property in nothing but its selector
    // and signature.
    static bool hasAttributesOf(const ::Meta::PropertyMeta& property,
                                const ::Meta::MethodMeta& accessor);

    bool impliesGetter(::Meta::PropertyMeta& property);

    bool impliesSetter(::Meta::PropertyMeta& property);

    void serializeProperty(::Meta::PropertyMeta* Meta,
                           const ::Meta::BaseClassMeta* owner,
                           binary::PropertyMeta& binaryMetaStruct);

    struct EnumMember {
      std::string name;
      int64_t value;
      // The global constant that is stored as this member, or null.
      ::Meta::EnumConstantMeta* constant;
    };

    // Filled by \c start
    std::unordered_map<const ::Meta::Meta*, std::vector<EnumMember>>
        enumMembers;
    std::unordered_set<const ::Meta::Meta*> constantsInEnums;

    // The members in the order the enum object defines them. The constants
    // stored as members are taken out of \c constants, keyed by JS name.
    static std::vector<EnumMember> membersOf(
        const ::Meta::EnumMeta& meta,
        std::map<std::string, ::Meta::EnumConstantMeta*>& constants);

    binary::IntegerMeta createInteger(::Meta::Meta* meta, int64_t value,
                                      bool isUnsigned);

    // A declaration that stands for a compile-time value, given as JS source.
    void serializeValue(::Meta::Meta* meta, const std::string& value);

    void registerInGlobalTables(const ::Meta::Meta& meta,
                                MetaFileOffset offset);

    void serializeRecord(::Meta::RecordMeta* Meta, binary::RecordMeta& binaryMetaStruct);

    void serializeModule(clang::Module* module, binary::ModuleMeta& binaryMetaStruct);

    void serializeLibrary(clang::Module::LinkLibrary* library, binary::LibraryMeta& binaryLib);

    uint16_t topLevelModuleIndex(clang::Module* topLevelModule);

   public:
    BinarySerializer(MetaFile* file)
        : heapWriter(file->heap_writer()),
          typeEncodingSerializer(heapWriter, file) {
      this->file = file;
    }

    void serializeContainer(std::vector<std::pair<clang::Module*, std::vector< ::Meta::Meta*> > >& container);

    // Records for top-level modules no serialized declaration belongs to.
    void serializeModules(const std::vector<clang::Module*>& topLevelModules);

    void start(std::vector<std::pair<clang::Module*, std::vector< ::Meta::Meta*> > >& container);

    void finish(std::vector<std::pair<clang::Module*, std::vector< ::Meta::Meta*> > >& container);

    virtual void visit(::Meta::InterfaceMeta* Meta) override;

    virtual void visit(::Meta::ProtocolMeta* Meta) override;

    virtual void visit(::Meta::CategoryMeta* Meta) override;

    virtual void visit(::Meta::FunctionMeta* Meta) override;

    virtual void visit(::Meta::StructMeta* Meta) override;

    virtual void visit(::Meta::UnionMeta* Meta) override;

    virtual void visit(::Meta::EnumMeta* Meta) override;

    virtual void visit(::Meta::VarMeta* Meta) override;

    virtual void visit(::Meta::EnumConstantMeta* Meta) override;

    virtual void visit(::Meta::PropertyMeta* Meta) override;

    virtual void visit(::Meta::MethodMeta* Meta) override;
};
}
