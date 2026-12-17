#include "binarySerializer.h"
#include "Meta/Utils.h"
#include "binarySerializerPrivate.h"
#include <clang/Basic/FileManager.h>
#include <llvm/Object/Archive.h>
#include <llvm/Object/Binary.h>
#include <llvm/Object/MachO.h>
#include <llvm/Object/MachOUniversal.h>
#include <llvm/Support/Path.h>
#include <sstream>
#include <unordered_map>

uint8_t convertVersion(Meta::Version version)
{
    uint8_t result = 0;
    if (version.Major != -1) {
        result |= version.Major << 3;
        if (version.Minor != -1) {
            result |= version.Minor;
        }
    }
    return result;
}

void binary::BinarySerializer::serializeBase(::Meta::Meta* meta, binary::Meta& binaryMetaStruct)
{
    // name
    bool hasName = meta->name != meta->jsName;
    bool hasDemangledName = !meta->demangledName.empty();
    if (hasName || hasDemangledName) {
        MetaFileOffset offsets[3] = { 0 };
        int nOffsets = 0;
        if (hasName) {
            offsets[nOffsets++] = this->heapWriter.push_string(meta->jsName);
        }
        offsets[nOffsets++] = this->heapWriter.push_string(meta->name);
        if (hasDemangledName) {
            offsets[nOffsets++] = this->heapWriter.push_string(meta->demangledName);
        }
        binaryMetaStruct._names = this->heapWriter.currentPosition();

        for (int i = 0; i < nOffsets; i++) {
            this->heapWriter.push_pointer(offsets[i]);
        }
    }
    else {
        binaryMetaStruct._names = this->heapWriter.push_string(meta->jsName);
    }

    // flags
    auto& flags = binaryMetaStruct._flags;
    if (hasName)
        flags |= BinaryFlags::HasName;
    if (hasDemangledName)
        flags |= BinaryFlags::HasDemangledName;
    if (meta->getFlags(::Meta::MetaFlags::IsIosAppExtensionAvailable))
        flags |= BinaryFlags::IsIosAppExtensionAvailable;

    // module
    binaryMetaStruct._topLevelModule =
        this->topLevelModuleRecord(meta->module->getTopLevelModule());

    // introduced in
    binaryMetaStruct._introduced = convertVersion(meta->introducedIn);
}

void binary::BinarySerializer::serializeBaseClass(::Meta::BaseClassMeta* meta, binary::BaseClassMeta& binaryMetaStruct)
{
    this->serializeBase(meta, binaryMetaStruct);

    std::vector<MetaFileOffset> offsets;

    // instance methods
    std::sort(meta->instanceMethods.begin(), meta->instanceMethods.end(), compareMetasByJsName< ::Meta::MethodMeta>);
    for (::Meta::MethodMeta* methodMeta : meta->instanceMethods) {
        binary::MethodMeta binaryMeta;
        this->serializeMethod(methodMeta, binaryMeta);
        offsets.push_back(binaryMeta.save(this->heapWriter));
    }
    binaryMetaStruct._instanceMethods = this->heapWriter.push_binaryArray(offsets);
    offsets.clear();

    // static methods
    std::sort(meta->staticMethods.begin(), meta->staticMethods.end(), compareMetasByJsName< ::Meta::MethodMeta>);
    for (::Meta::MethodMeta* methodMeta : meta->staticMethods) {
        binary::MethodMeta binaryMeta;
        this->serializeMethod(methodMeta, binaryMeta);
        offsets.push_back(binaryMeta.save(this->heapWriter));
    }
    binaryMetaStruct._staticMethods = this->heapWriter.push_binaryArray(offsets);
    offsets.clear();

    // instance properties
    std::sort(meta->instanceProperties.begin(), meta->instanceProperties.end(), compareMetasByJsName< ::Meta::PropertyMeta>);
    for (::Meta::PropertyMeta* propertyMeta : meta->instanceProperties) {
        binary::PropertyMeta binaryMeta;
        this->serializeProperty(propertyMeta, binaryMeta);
        offsets.push_back(binaryMeta.save(this->heapWriter));
    }
    binaryMetaStruct._instanceProperties = this->heapWriter.push_binaryArray(offsets);
    offsets.clear();

    // static properties
    std::sort(meta->staticProperties.begin(), meta->staticProperties.end(), compareMetasByJsName< ::Meta::PropertyMeta>);
    for (::Meta::PropertyMeta* propertyMeta : meta->staticProperties) {
        binary::PropertyMeta binaryMeta;
        this->serializeProperty(propertyMeta, binaryMeta);
        offsets.push_back(binaryMeta.save(this->heapWriter));
    }
    binaryMetaStruct._staticProperties = this->heapWriter.push_binaryArray(offsets);
    offsets.clear();

    // protocols
    std::sort(meta->protocols.begin(), meta->protocols.end(), compareMetasByJsName< ::Meta::ProtocolMeta>);
    for (::Meta::ProtocolMeta* protocol : meta->protocols) {
        offsets.push_back(this->heapWriter.push_string(protocol->jsName));
    }
    binaryMetaStruct._protocols = this->heapWriter.push_binaryArray(offsets);
    offsets.clear();

    // first initializer index
    int16_t firstInitializerIndex = -1;
    for (std::vector< ::Meta::MethodMeta*>::iterator it = meta->instanceMethods.begin(); it != meta->instanceMethods.end(); ++it) {
        if ((*it)->getFlags(::Meta::MetaFlags::MethodIsInitializer)) {
            firstInitializerIndex = (int16_t)std::distance(meta->instanceMethods.begin(), it);
            break;
        }
    }
    binaryMetaStruct._initializersStartIndex = firstInitializerIndex;
}

void binary::BinarySerializer::serializeMember(::Meta::Meta* meta, binary::MemberMeta& binaryMetaStruct)
{
    this->serializeBase(meta, binaryMetaStruct);
    // Clear only the type information in the lower 3 bits. The old mask also
    // dropped bits 8 and up, which would silently discard any member flag
    // stored there.
    binaryMetaStruct._flags &= ~0b111;

    if (meta->getFlags(::Meta::MetaFlags::MemberIsOptional))
        binaryMetaStruct._flags |= BinaryFlags::MemberIsOptional;

}

void binary::BinarySerializer::serializeMethod(::Meta::MethodMeta* meta, binary::MethodMeta& binaryMetaStruct)
{
    this->serializeMember(meta, binaryMetaStruct);

    if (meta->getFlags(::Meta::MetaFlags::MethodIsVariadic))
        binaryMetaStruct._flags |= BinaryFlags::MethodIsVariadic;
    if (meta->getFlags(::Meta::MetaFlags::MethodIsNullTerminatedVariadic))
        binaryMetaStruct._flags |= BinaryFlags::MethodIsNullTerminatedVariadic;
    if (meta->getFlags(::Meta::MetaFlags::MethodOwnsReturnedCocoaObject))
        binaryMetaStruct._flags |= BinaryFlags::MethodOwnsReturnedCocoaObject;
    if (meta->getFlags(::Meta::MetaFlags::MethodHasErrorOutParameter))
        binaryMetaStruct._flags |= BinaryFlags::MethodHasErrorOutParameter;
    if (meta->getFlags(::Meta::MetaFlags::MethodIsInitializer))
        binaryMetaStruct._flags |= BinaryFlags::MethodIsInitializer;

    binaryMetaStruct._encoding = this->typeEncodingSerializer.visit(meta->signature);
    if (!meta->constructorTokens.empty()) {
      binaryMetaStruct._flags |= BinaryFlags::MethodHasConstructorTokens;
      binaryMetaStruct._constructorTokens =
          this->heapWriter.push_string(meta->constructorTokens);
    }
}

void binary::BinarySerializer::serializeProperty(::Meta::PropertyMeta* meta, binary::PropertyMeta& binaryMetaStruct)
{
    this->serializeMember(meta, binaryMetaStruct);

    if (meta->getter) {
        binaryMetaStruct._flags |= BinaryFlags::PropertyHasGetter;
        binary::MethodMeta binaryMeta;
        this->serializeMethod(meta->getter, binaryMeta);
        binaryMetaStruct._getter = binaryMeta.save(this->heapWriter);
    }
    if (meta->setter) {
        binaryMetaStruct._flags |= BinaryFlags::PropertyHasSetter;
        binary::MethodMeta binaryMeta;
        this->serializeMethod(meta->setter, binaryMeta);
        binaryMetaStruct._setter = binaryMeta.save(this->heapWriter);
    }
}

void binary::BinarySerializer::serializeRecord(::Meta::RecordMeta* meta, binary::RecordMeta& binaryMetaStruct)
{
    this->serializeBase(meta, binaryMetaStruct);

    vector< ::Meta::Type*> typeEncodings;
    vector<MetaFileOffset> nameOffsets;

    for (::Meta::RecordField& recordField : meta->fields) {
        typeEncodings.push_back(recordField.encoding);
        nameOffsets.push_back(this->heapWriter.push_string(recordField.name));
    }

    binaryMetaStruct._fieldNames = this->heapWriter.push_binaryArray(nameOffsets);
    binaryMetaStruct._fieldsEncodings = this->typeEncodingSerializer.visit(typeEncodings);
}

void binary::BinarySerializer::serializeContainer(std::vector<std::pair<clang::Module*, std::vector< ::Meta::Meta*> > >& container)
{
    this->start(container);
    for (std::pair<clang::Module*, std::vector< ::Meta::Meta*> >& module : container) {
        for (::Meta::Meta* meta : module.second) {
            meta->visit(this);
        }
    }
    this->finish(container);
}

void binary::BinarySerializer::serializeModules(
    const std::vector<clang::Module*>& topLevelModules) {
  for (clang::Module* module : topLevelModules) {
    this->topLevelModuleRecord(module);
  }
}

binary::MetaFileOffset binary::BinarySerializer::topLevelModuleRecord(
    clang::Module* topLevelModule) {
  std::string topLevelModuleName = topLevelModule->getFullModuleName();
  MetaFileOffset moduleOffset =
      this->file->getFromTopLevelModulesTable(topLevelModuleName);
  if (moduleOffset != 0) {
    return moduleOffset;
  }
  binary::ModuleMeta moduleMeta{};
  serializeModule(topLevelModule, moduleMeta);
  moduleOffset = moduleMeta.save(this->heapWriter);
  this->file->registerInTopLevelModulesTable(topLevelModuleName, moduleOffset);
  return moduleOffset;
}

static llvm::ErrorOr<llvm::SmallString<128>> getFrameworkLib(clang::Module* framework, const std::string& library) {
    using namespace llvm;
    using namespace llvm::sys;

    SmallString<128> path;
    if (!path::is_absolute(library)) {
        path::append(path, framework->Directory->getName());
    }
    path::append(path, library);

    if (!fs::exists(path)) {
        path.append(".tbd");
        if (fs::exists(path)) {
            // A TBD file is a text-based file used by Apple. It contains information about a .DYLIB library.
            // TBD files were introduced in Xcode 7 in September 2015 in order to reduce the size of SDKs
            // that come with Xcode by linking to DYLIB libraries instead of storing the actual, larger DYLIB libraries.
            return path;
        }

        return llvm::errc::no_such_file_or_directory;
    }

    return path;
}

static llvm::ErrorOr<bool> isStaticFramework(clang::Module* framework)
{
    using namespace llvm;
    using namespace llvm::object;
    using namespace llvm::sys;

    llvm::ErrorOr<SmallString<128>> path = getFrameworkLib(framework, framework->Name);

    if(path.getError()) {
        if (framework->LinkLibraries.size() == 0) {
            return llvm::errc::no_such_file_or_directory;
        }

        path = getFrameworkLib(framework, framework->LinkLibraries[0].Library);
    }

    if (path.getError()) {
        return path.getError();
    } else if (path.get().endswith(".tbd")) {
        return true;
    }

    auto isDylib = [](MachOObjectFile* machObjectFile) -> bool {
        uint32_t filetype = (machObjectFile->is64Bit() ? machObjectFile->getHeader64().filetype : machObjectFile->getHeader().filetype);
        return (filetype == MachO::MH_DYLIB || filetype == MachO::MH_DYLIB_STUB || filetype == MachO::MH_DYLINKER);
    };

    auto isObjFile = [](MachOObjectFile* machObjectFile) -> bool {
        uint32_t filetype = (machObjectFile->is64Bit() ? machObjectFile->getHeader64().filetype : machObjectFile->getHeader().filetype);
        return (filetype == MachO::MH_OBJECT);
    };

    if (Expected<OwningBinary<Binary> > binaryOrErr = createBinary(path.get())) {
        Binary& binary = *binaryOrErr.get().getBinary();

        if (MachOUniversalBinary* machoBinary = dyn_cast<MachOUniversalBinary>(&binary)) {
            for (const MachOUniversalBinary::ObjectForArch& object : machoBinary->objects()) {
                if (Expected<std::unique_ptr<MachOObjectFile> > objectFile = object.getAsObjectFile()) {
                    if (MachOObjectFile* machObjectFile = dyn_cast<MachOObjectFile>(objectFile.get().get())) {
                        if (isDylib(machObjectFile)) {
                            return false;
                        } else if (isObjFile(machObjectFile)) {
                            return true;
                        }
                    }
                } else if (Expected<std::unique_ptr<Archive> > archive = object.getAsArchive()) {
                    return true;
                }
            }
            // fallthrough and return error (no static, or dynamic library is detected inside the universal binary)
        } else if (MachOObjectFile* machObjectFile = dyn_cast<MachOObjectFile>(&binary)) {
            if (isDylib(machObjectFile)) {
                return false;
            }
        } else if (isa<Archive>(&binary)) {
            return true;
        }
    }

    return llvm::errc::invalid_argument;
}

void binary::BinarySerializer::serializeModule(clang::Module* module, binary::ModuleMeta& binaryModule)
{
    uint8_t flags = 0;
    if (module->isPartOfFramework()) {
        // Sometimes the framework binary is missing in the SDK but exists on the device.
        // System frameworks are always shared, so there's no need to check them anyways.
        if (module->IsSystem) {
          flags |= binary::ModuleFlags::IsFramework;
        } else {
            llvm::ErrorOr<bool> isStatic = isStaticFramework(module);
            assert(isStatic.getError().value() == 0);

            bool isDynamic = isStatic.getError().value() == 0 && !isStatic.get();
            if (isDynamic) {
              flags |= binary::ModuleFlags::IsFramework;
            }
        }
    }
    if (module->IsSystem) {
      flags |= binary::ModuleFlags::IsSystem;
    }
    binaryModule._flags |= flags;
    binaryModule._name = this->heapWriter.push_string(module->getFullModuleName());
    std::vector<clang::Module::LinkLibrary> libraries;
    ::Meta::Utils::getAllLinkLibraries(module, libraries);
    std::vector<MetaFileOffset> librariesOffsets;
    for (clang::Module::LinkLibrary lib : libraries) {
        binary::LibraryMeta libMeta;
        serializeLibrary(&lib, libMeta);
        librariesOffsets.push_back(libMeta.save(this->heapWriter));
    }
    binaryModule._libraries = this->heapWriter.push_binaryArray(librariesOffsets);

    std::vector<MetaFileOffset> reexportOffsets;
    for (const std::string& name :
         ::Meta::Utils::getReexportedTopLevelModules(module)) {
      reexportOffsets.push_back(this->heapWriter.push_string(name));
    }
    binaryModule._reexports =
        this->heapWriter.push_binaryArray(reexportOffsets);
    binaryModule._flags |= binary::ModuleFlags::HasReexports;
}

void binary::BinarySerializer::serializeLibrary(clang::Module::LinkLibrary* library, binary::LibraryMeta& binaryLib)
{
    uint8_t flags = 0;
    if (library->IsFramework)
        flags |= 1;
    binaryLib._flags = flags;
    binaryLib._name = this->heapWriter.push_string(library->Library);
}

void binary::BinarySerializer::start(std::vector<std::pair<clang::Module*, std::vector< ::Meta::Meta*> > >& container)
{
}

void binary::BinarySerializer::finish(std::vector<std::pair<clang::Module*, std::vector< ::Meta::Meta*> > >& container)
{
}

void binary::BinarySerializer::visit(::Meta::InterfaceMeta* meta)
{
    binary::InterfaceMeta binaryStruct;
    serializeBaseClass(meta, binaryStruct);
    if (meta->base != nullptr) {
        binaryStruct._baseName = this->heapWriter.push_string(meta->base->jsName);
    }
    this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::ProtocolMeta* meta)
{
    binary::ProtocolMeta binaryStruct;
    serializeBaseClass(meta, binaryStruct);
    this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::CategoryMeta* meta)
{
    // we shouldn't have categories in the binary file
}

void binary::BinarySerializer::visit(::Meta::FunctionMeta* meta)
{
    binary::FunctionMeta binaryStruct;
    serializeBase(meta, binaryStruct);

    if (meta->getFlags(::Meta::MetaFlags::FunctionIsVariadic))
        binaryStruct._flags |= BinaryFlags::FunctionIsVariadic;
    if (meta->getFlags(::Meta::MetaFlags::FunctionOwnsReturnedCocoaObject))
        binaryStruct._flags |= BinaryFlags::FunctionOwnsReturnedCocoaObject;
    if (meta->getFlags(::Meta::MetaFlags::FunctionReturnsUnmanaged))
        binaryStruct._flags |= BinaryFlags::FunctionReturnsUnmanaged;

    binaryStruct._encoding = this->typeEncodingSerializer.visit(meta->signature);
    this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::StructMeta* meta)
{
    binary::StructMeta binaryStruct;
    serializeRecord(meta, binaryStruct);
    this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::UnionMeta* meta)
{
    binary::UnionMeta binaryStruct;
    serializeRecord(meta, binaryStruct);
    this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::EnumMeta* meta)
{
    binary::JsCodeMeta binaryStruct;
    serializeBase(meta, binaryStruct);

    // Names are interned, so the great majority cost nothing here: the same
    // strings already back this enum's constants as standalone globals.
    std::vector<std::pair<MetaFileOffset, int64_t>> entries;
    // A stripped name can equal another member's full name. Like a repeated key
    // in an object literal, it keeps its first position and takes the last
    // value: the order decides which name a shared value maps back to.
    std::unordered_map<std::string, size_t> positions;
    auto addFields = [&](std::vector<::Meta::EnumField>& fields) {
      for (::Meta::EnumField& field : fields) {
        // Values that would not fit signed are already emitted signed by
        // MetaFactory, so this round-trips the full range.
        int64_t value = std::strtoll(field.value.c_str(), nullptr, 10);
        auto [it, inserted] = positions.try_emplace(field.name, entries.size());
        if (inserted) {
          entries.emplace_back(this->heapWriter.push_string(field.name), value);
        } else {
          entries[it->second].second = value;
        }
      }
    };
    addFields(meta->swiftNameFields);
    addFields(meta->fullNameFields);

    binaryStruct._flags |= BinaryFlags::JsCodeIsEnumTable;
    binaryStruct._jsCode =
        this->heapWriter.push_arrayCount((MetaArrayCount)entries.size());
    for (std::pair<MetaFileOffset, int64_t>& entry : entries) {
      this->heapWriter.push_pointer(entry.first);
      this->heapWriter.push_long(entry.second);
    }
    this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::VarMeta* meta)
{
    if (meta->hasValue) {
        // serialize as JsCodeMeta
        binary::JsCodeMeta binaryStruct;
        serializeBase(meta, binaryStruct);
        binaryStruct._jsCode = this->heapWriter.push_string(meta->value);
        this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
    }
    else {
        // serialize as VarMeta
        binary::VarMeta binaryStruct;
        serializeBase(meta, binaryStruct);
        unique_ptr<binary::TypeEncoding> binarySignature = meta->signature->visit(this->typeEncodingSerializer);
        binaryStruct._encoding = binarySignature->save(this->heapWriter);
        this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
    }
}

void binary::BinarySerializer::visit(::Meta::EnumConstantMeta* meta)
{
    binary::JsCodeMeta binaryStruct;
    serializeBase(meta, binaryStruct);

    binaryStruct._jsCode = this->heapWriter.push_string(meta->value);
    this->file->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::PropertyMeta* meta)
{
}

void binary::BinarySerializer::visit(::Meta::MethodMeta* meta)
{
}
