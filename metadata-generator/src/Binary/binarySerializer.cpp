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

// The JS name the runtime gives a member that has no explicit one: MemberName
// in NativeScript/runtime/MemberName.h.
static std::string jsNameFromSelector(const std::string& selector) {
  std::string name;
  bool startsPart = false;
  for (char c : selector) {
    if (c == ':') {
      startsPart = !name.empty();
      continue;
    }
    bool isLower = c >= 'a' && c <= 'z';
    name.push_back(startsPart && isLower ? c - 'a' + 'A' : c);
    startsPart = false;
  }
  return name;
}

void binary::BinarySerializer::serializeBase(::Meta::Meta* meta,
                                             binary::Meta& binaryMetaStruct) {
  this->serializeBase(meta, binaryMetaStruct, meta->name != meta->jsName);
}

void binary::BinarySerializer::serializeBase(::Meta::Meta* meta,
                                             binary::Meta& binaryMetaStruct,
                                             bool hasName) {
  // name
  bool hasDemangledName = !meta->demangledName.empty();
  if (hasName || hasDemangledName) {
    std::vector<MetaFileOffset> names;
    if (hasName) {
      names.push_back(this->heapWriter.push_string(meta->jsName));
    }
    names.push_back(this->heapWriter.push_string(meta->name));
    if (hasDemangledName) {
      names.push_back(this->heapWriter.push_string(meta->demangledName));
    }
    binaryMetaStruct._names = this->heapWriter.push_nameList(names);
  } else {
    binaryMetaStruct._names = this->heapWriter.push_string(meta->name);
  }

  // flags
  auto& flags = binaryMetaStruct._flags;
  if (hasName) flags |= BinaryFlags::HasName;
  if (hasDemangledName) flags |= BinaryFlags::HasDemangledName;
  if (meta->getFlags(::Meta::MetaFlags::IsIosAppExtensionAvailable))
    flags |= BinaryFlags::IsIosAppExtensionAvailable;

  // module
  binaryMetaStruct._topLevelModule =
      this->topLevelModuleIndex(meta->module->getTopLevelModule());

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
        this->serializeMethod(methodMeta, meta, binaryMeta);
        offsets.push_back(binaryMeta.save(this->heapWriter));
    }
    binaryMetaStruct._instanceMethods = this->heapWriter.push_binaryArray(offsets);
    offsets.clear();

    // static methods
    std::sort(meta->staticMethods.begin(), meta->staticMethods.end(), compareMetasByJsName< ::Meta::MethodMeta>);
    for (::Meta::MethodMeta* methodMeta : meta->staticMethods) {
        binary::MethodMeta binaryMeta;
        this->serializeMethod(methodMeta, meta, binaryMeta);
        offsets.push_back(binaryMeta.save(this->heapWriter));
    }
    binaryMetaStruct._staticMethods = this->heapWriter.push_binaryArray(offsets);
    offsets.clear();

    // instance properties
    std::sort(meta->instanceProperties.begin(), meta->instanceProperties.end(), compareMetasByJsName< ::Meta::PropertyMeta>);
    for (::Meta::PropertyMeta* propertyMeta : meta->instanceProperties) {
        binary::PropertyMeta binaryMeta;
        this->serializeProperty(propertyMeta, meta, binaryMeta);
        offsets.push_back(binaryMeta.save(this->heapWriter));
    }
    binaryMetaStruct._instanceProperties = this->heapWriter.push_binaryArray(offsets);
    offsets.clear();

    // static properties
    std::sort(meta->staticProperties.begin(), meta->staticProperties.end(), compareMetasByJsName< ::Meta::PropertyMeta>);
    for (::Meta::PropertyMeta* propertyMeta : meta->staticProperties) {
        binary::PropertyMeta binaryMeta;
        this->serializeProperty(propertyMeta, meta, binaryMeta);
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

void binary::BinarySerializer::serializeMember(
    ::Meta::Meta* meta, const ::Meta::BaseClassMeta* owner,
    binary::MemberMeta& binaryMetaStruct) {
  this->serializeBase(meta, binaryMetaStruct,
                      jsNameFromSelector(meta->name) != meta->jsName);
  // Members have no declaration type. The bits above it hold member flags.
  binaryMetaStruct._flags &= ~0b111;

  if (meta->getFlags(::Meta::MetaFlags::MemberIsOptional))
    binaryMetaStruct._flags |= BinaryFlags::MemberIsOptional;

  if (meta->module->getTopLevelModule() != owner->module->getTopLevelModule()) {
    binaryMetaStruct._flags |= BinaryFlags::MemberHasModule;
  }
}

void binary::BinarySerializer::serializeMethod(
    ::Meta::MethodMeta* meta, const ::Meta::BaseClassMeta* owner,
    binary::MethodMeta& binaryMetaStruct) {
  this->serializeMember(meta, owner, binaryMetaStruct);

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

  binaryMetaStruct._encoding =
      this->typeEncodingSerializer.visit(meta->signature);
  if (!meta->constructorTokens.empty()) {
    binaryMetaStruct._flags |= BinaryFlags::MethodHasConstructorTokens;
    binaryMetaStruct._constructorTokens =
        this->heapWriter.push_string(meta->constructorTokens);
  }
}

bool binary::BinarySerializer::hasAttributesOf(
    const ::Meta::PropertyMeta& property, const ::Meta::MethodMeta& accessor) {
  const ::Meta::MetaFlags shared[] = {
      ::Meta::MetaFlags::MemberIsOptional,
      ::Meta::MetaFlags::IsIosAppExtensionAvailable};
  for (::Meta::MetaFlags flag : shared) {
    if (accessor.getFlags(flag) != property.getFlags(flag)) {
      return false;
    }
  }
  const ::Meta::MetaFlags methodOnly[] = {
      ::Meta::MetaFlags::MethodIsVariadic,
      ::Meta::MetaFlags::MethodIsNullTerminatedVariadic,
      ::Meta::MetaFlags::MethodOwnsReturnedCocoaObject,
      ::Meta::MetaFlags::MethodHasErrorOutParameter,
      ::Meta::MetaFlags::MethodIsInitializer};
  for (::Meta::MetaFlags flag : methodOnly) {
    if (accessor.getFlags(flag)) {
      return false;
    }
  }
  return accessor.constructorTokens.empty() &&
         accessor.demangledName == property.demangledName &&
         accessor.module->getTopLevelModule() ==
             property.module->getTopLevelModule() &&
         convertVersion(accessor.introducedIn) ==
             convertVersion(property.introducedIn);
}

bool binary::BinarySerializer::impliesGetter(::Meta::PropertyMeta& property) {
  const ::Meta::MethodMeta* getter = property.getter;
  return getter != nullptr && getter->name == property.name &&
         getter->jsName == property.jsName && getter->signature.size() == 1 &&
         hasAttributesOf(property, *getter);
}

bool binary::BinarySerializer::impliesSetter(::Meta::PropertyMeta& property) {
  const ::Meta::MethodMeta* setter = property.setter;
  if (setter == nullptr || property.name.empty() ||
      setter->signature.size() != 2) {
    return false;
  }
  std::string selector = "set" + property.name + ":";
  if (selector[3] >= 'a' && selector[3] <= 'z') {
    selector[3] -= 'a' - 'A';
  }
  if (setter->name != selector ||
      setter->jsName != jsNameFromSelector(selector) ||
      !hasAttributesOf(property, *setter)) {
    return false;
  }

  // An implied getter takes its type from the setter's signature.
  const std::vector<::Meta::Type*>& signature = setter->signature;
  BinaryTypeEncodingSerializer& serializer = this->typeEncodingSerializer;
  return signature[0]->is(::Meta::TypeType::TypeVoid) &&
         (!this->impliesGetter(property) ||
          serializer.encode({signature[1]}) ==
              serializer.encode(property.getter->signature));
}

void binary::BinarySerializer::serializeProperty(
    ::Meta::PropertyMeta* meta, const ::Meta::BaseClassMeta* owner,
    binary::PropertyMeta& binaryMetaStruct) {
  this->serializeMember(meta, owner, binaryMetaStruct);

  bool getterIsImplied = this->impliesGetter(*meta);
  bool setterIsImplied = this->impliesSetter(*meta);
  if (setterIsImplied) {
    binaryMetaStruct._flags |= BinaryFlags::PropertySetterIsImplied;
    binaryMetaStruct._encoding =
        this->typeEncodingSerializer.visit(meta->setter->signature);
  }
  if (getterIsImplied) {
    binaryMetaStruct._flags |= BinaryFlags::PropertyGetterIsImplied;
    if (!setterIsImplied) {
      binaryMetaStruct._encoding =
          this->typeEncodingSerializer.visit(meta->getter->signature);
    }
  }

  if (meta->getter && !getterIsImplied) {
    binaryMetaStruct._flags |= BinaryFlags::PropertyHasGetterRecord;
    binary::MethodMeta binaryMeta;
    this->serializeMethod(meta->getter, owner, binaryMeta);
    binaryMetaStruct._getter = binaryMeta.save(this->heapWriter);
  }
  if (meta->setter && !setterIsImplied) {
    binaryMetaStruct._flags |= BinaryFlags::PropertyHasSetterRecord;
    binary::MethodMeta binaryMeta;
    this->serializeMethod(meta->setter, owner, binaryMeta);
    binaryMetaStruct._setter = binaryMeta.save(this->heapWriter);
  }
}

void binary::BinarySerializer::serializeRecord(::Meta::RecordMeta* meta, binary::RecordMeta& binaryMetaStruct)
{
    this->serializeBase(meta, binaryMetaStruct);

    vector<::Meta::Type*> types;
    vector<MetaFileOffset> nameOffsets;

    for (::Meta::RecordField& recordField : meta->fields) {
      types.push_back(recordField.encoding);
      nameOffsets.push_back(this->heapWriter.push_string(recordField.name));
    }

    binaryMetaStruct._fieldNames = this->heapWriter.push_binaryArray(nameOffsets);
    vector<unique_ptr<TypeEncoding>> encodings =
        this->typeEncodingSerializer.createEncodings(types);
    binaryMetaStruct._fieldsEncodings =
        this->typeEncodingSerializer.save(encodings);
    binaryMetaStruct.setLayout(
        layoutToStore(meta->layout, meta->is(::Meta::MetaType::Union),
                      encodings, this->file->dataModel()));
}

void binary::BinarySerializer::registerInGlobalTables(const ::Meta::Meta& meta,
                                                      MetaFileOffset offset) {
  BinaryMetaType type = BinaryMetaType::Undefined;
  if (meta.is(::Meta::MetaType::Interface)) {
    type = BinaryMetaType::Interface;
  } else if (meta.is(::Meta::MetaType::Protocol)) {
    type = BinaryMetaType::Protocol;
  }
  this->file->registerInGlobalTables(
      type, {meta.jsName, meta.name, meta.demangledName}, offset);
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
    this->topLevelModuleIndex(module);
  }
}

uint16_t binary::BinarySerializer::topLevelModuleIndex(
    clang::Module* topLevelModule) {
  std::string topLevelModuleName = topLevelModule->getFullModuleName();
  uint16_t index = 0;
  if (this->file->tryGetTopLevelModuleIndex(topLevelModuleName, index)) {
    return index;
  }
  binary::ModuleMeta moduleMeta{};
  serializeModule(topLevelModule, moduleMeta);
  return this->file->registerInTopLevelModulesTable(
      topLevelModuleName, moduleMeta.save(this->heapWriter));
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

// False when the text is anything but a decimal integer of up to 64 bits.
static bool parseInteger(const std::string& text, int64_t& value,
                         bool& isUnsigned) {
  value = std::strtoll(text.c_str(), nullptr, 10);
  isUnsigned = false;
  if (std::to_string(value) == text) {
    return true;
  }
  uint64_t unsignedValue = std::strtoull(text.c_str(), nullptr, 10);
  value = (int64_t)unsignedValue;
  isUnsigned = true;
  return std::to_string(unsignedValue) == text;
}

std::vector<binary::BinarySerializer::EnumMember>
binary::BinarySerializer::membersOf(
    const ::Meta::EnumMeta& meta,
    std::map<std::string, ::Meta::EnumConstantMeta*>& constants) {
  std::vector<EnumMember> members;
  // A stripped name can equal another member's full name. Like a repeated key
  // in an object literal, it keeps its first position and takes the last
  // value: the order decides which name a shared value maps back to.
  std::unordered_map<std::string, size_t> positions;
  auto addFields = [&](const std::vector<::Meta::EnumField>& fields) {
    for (const ::Meta::EnumField& field : fields) {
      // Values that would not fit signed are already emitted signed by
      // MetaFactory, so this round-trips the full range.
      int64_t value = std::strtoll(field.value.c_str(), nullptr, 10);
      auto [it, inserted] = positions.try_emplace(field.name, members.size());
      if (inserted) {
        members.push_back({field.name, value, nullptr});
      } else {
        members[it->second].value = value;
      }
    }
  };
  addFields(meta.swiftNameFields);
  addFields(meta.fullNameFields);

  for (EnumMember& member : members) {
    auto it = constants.find(member.name);
    int64_t value = 0;
    bool isUnsigned = false;
    if (it != constants.end() &&
        parseInteger(it->second->value, value, isUnsigned) &&
        value == member.value) {
      member.constant = it->second;
      constants.erase(it);
    }
  }
  return members;
}

void binary::BinarySerializer::start(std::vector<std::pair<clang::Module*, std::vector< ::Meta::Meta*> > >& container)
{
  // Only constants of the enum's own module are written with it. Constants are
  // registered where they are written, and among declarations of several
  // modules that share a name the first one registered wins.
  for (auto& module : container) {
    std::map<std::string, ::Meta::EnumConstantMeta*> constants;
    for (::Meta::Meta* meta : module.second) {
      if (meta->is(::Meta::MetaType::EnumConstant)) {
        constants.emplace(meta->jsName, &meta->as<::Meta::EnumConstantMeta>());
      }
    }
    for (::Meta::Meta* meta : module.second) {
      if (!meta->is(::Meta::MetaType::Enum)) {
        continue;
      }
      std::vector<EnumMember> members =
          membersOf(meta->as<::Meta::EnumMeta>(), constants);
      for (const EnumMember& member : members) {
        if (member.constant != nullptr) {
          this->constantsInEnums.insert(member.constant);
        }
      }
      this->enumMembers.emplace(meta, std::move(members));
    }
  }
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
    this->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::ProtocolMeta* meta)
{
    binary::ProtocolMeta binaryStruct;
    serializeBaseClass(meta, binaryStruct);
    this->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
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
    this->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::StructMeta* meta)
{
    binary::StructMeta binaryStruct;
    serializeRecord(meta, binaryStruct);
    this->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::UnionMeta* meta)
{
    binary::UnionMeta binaryStruct;
    serializeRecord(meta, binaryStruct);
    this->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

binary::IntegerMeta binary::BinarySerializer::createInteger(::Meta::Meta* meta,
                                                            int64_t value,
                                                            bool isUnsigned) {
  binary::IntegerMeta binaryStruct;
  serializeBase(meta, binaryStruct);
  if (isUnsigned) {
    binaryStruct._flags |= BinaryFlags::JsCodeIsUnsigned;
  }
  binaryStruct._value = value;
  return binaryStruct;
}

void binary::BinarySerializer::visit(::Meta::EnumMeta* meta)
{
  binary::EnumMeta binaryStruct;
  serializeBase(meta, binaryStruct);

  const std::vector<EnumMember>& members = this->enumMembers.at(meta);
  for (const EnumMember& member : members) {
    binary::EnumMeta::Member binaryMember{};
    if (member.constant != nullptr) {
      int64_t value = 0;
      bool isUnsigned = false;
      parseInteger(member.constant->value, value, isUnsigned);
      binaryMember.isConstant = true;
      binaryMember.constant =
          this->createInteger(member.constant, value, isUnsigned);
    } else {
      binaryMember.name = this->heapWriter.push_string(member.name);
      binaryMember.constant._value = member.value;
    }
    binaryStruct._members.push_back(binaryMember);
  }

  this->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
  for (size_t i = 0; i < members.size(); i++) {
    if (members[i].constant != nullptr) {
      this->registerInGlobalTables(*members[i].constant,
                                   binaryStruct._members[i].offset);
    }
  }
}

void binary::BinarySerializer::serializeValue(::Meta::Meta* meta,
                                              const std::string& value) {
  MetaFileOffset offset = 0;
  int64_t integer = 0;
  bool isUnsigned = false;
  if (parseInteger(value, integer, isUnsigned)) {
    offset =
        this->createInteger(meta, integer, isUnsigned).save(this->heapWriter);
  } else {
    binary::JsCodeMeta binaryStruct;
    serializeBase(meta, binaryStruct);
    binaryStruct._jsCode = this->heapWriter.push_string(value);
    offset = binaryStruct.save(this->heapWriter);
  }
  this->registerInGlobalTables(*meta, offset);
}

void binary::BinarySerializer::visit(::Meta::VarMeta* meta)
{
  if (meta->hasValue) {
    this->serializeValue(meta, meta->value);
    return;
  }

  binary::VarMeta binaryStruct;
  serializeBase(meta, binaryStruct);
  unique_ptr<binary::TypeEncoding> binarySignature =
      meta->signature->visit(this->typeEncodingSerializer);
  binaryStruct._encoding = binarySignature->save(this->heapWriter);
  this->registerInGlobalTables(*meta, binaryStruct.save(this->heapWriter));
}

void binary::BinarySerializer::visit(::Meta::EnumConstantMeta* meta)
{
  if (this->constantsInEnums.count(meta) == 0) {
    this->serializeValue(meta, meta->value);
  }
}

void binary::BinarySerializer::visit(::Meta::PropertyMeta* meta)
{
}

void binary::BinarySerializer::visit(::Meta::MethodMeta* meta)
{
}
