#ifndef Metadata_h
#define Metadata_h

#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <stack>
#include <string>
#include <thread>
#include <type_traits>
#include <vector>

#include "KnownUnknownClassPair.h"
#include "MemberName.h"
#include "SpinLock.h"
#include "robin_hood.h"

namespace tns {

static const int MetaTypeMask = 0b00000111;

template <typename V>
static const V& getProperFunctionFromContainer(const std::vector<V>& container, int argsCount, std::function<int(const V&)> paramsCounter) {
    const V* callee = nullptr;

    for (const V& func : container) {
        auto candidateArgs = paramsCounter(func);
        auto calleeArgs = 0;
        if (candidateArgs == argsCount) {
            callee = &func;
            break;
        } else if (!callee) {
            // no candidates so far, take it whatever it is
            callee = &func;
            calleeArgs = candidateArgs;
        } else if (argsCount < candidateArgs && (calleeArgs < argsCount || candidateArgs < calleeArgs)) {
            // better candidate - looking for the least number of arguments which is more than the amount actually passed
            callee = &func;
            calleeArgs = candidateArgs;
        } else if (calleeArgs < candidateArgs) {
            // better candidate - looking for the maximum number of arguments which less than the amount actually passed (if one with more cannot be found)
            callee = &func;
            calleeArgs = candidateArgs;
        }
    }

    return *callee;
}

inline uint8_t encodeVersion(uint8_t majorVersion, uint8_t minorVersion) {
    return (majorVersion << 3) | minorVersion;
}

inline uint8_t getMajorVersion(uint8_t encodedVersion) {
    return encodedVersion >> 3;
}

inline uint8_t getMinorVersion(uint8_t encodedVersion) {
    return encodedVersion & 0b111;
}

// Bit indices in flags section
enum MetaFlags {
  HasDemangledName = 8,
  HasName = 7,
  // IsIosAppExtensionAvailable = 6, the flag exists in metadata generator but
  // we never use it in the runtime
  FunctionReturnsUnmanaged = 3,
  FunctionIsVariadic = 5,
  FunctionOwnsReturnedCocoaObject = 4,
  // The record ends with a layout.
  RecordHasLayout = 3,
  MemberIsOptional = 0,  // Mustn't equal any Method or Property flag since it
                         // can be applicable to both
  MethodIsInitializer = 1,
  MethodIsVariadic = 2,
  MethodIsNullTerminatedVariadic = 3,
  MethodOwnsReturnedCocoaObject = 4,
  MethodHasErrorOutParameter = 5,
  MethodHasConstructorTokens = 9,
  JsCodeIsEnumTable = 10,
  // The member belongs to another module than its class.
  MemberHasModule = 11,
  // JsCode flags
  JsCodeIsInteger = 11,
  JsCodeIsUnsigned = 12,
  // Property flags. An implied accessor has no record: the property stands for
  // its getter, which therefore must not carry a flag that means something
  // else on a method.
  PropertyHasGetterRecord = 2,
  PropertyGetterIsImplied = 12,
  PropertySetterIsImplied = 13,
  MethodIsImpliedSetter = 14,
  PropertyHasSetterRecord = 15,
};

/// This enum describes the possible ObjectiveC entity types.
enum MetaType {
    Undefined = 0,
    Struct = 1,
    Union = 2,
    Function = 3,
    JsCode = 4,
    Var = 5,
    Interface = 6,
    ProtocolType = 7,
    Vector = 8
};

enum MemberType {
    InstanceMethod = 0,
    StaticMethod = 1,
    InstanceProperty = 2,
    StaticProperty = 3
};

enum BinaryTypeEncodingType : uint8_t {
  VoidEncoding,
  BoolEncoding,
  ShortEncoding,
  UShortEncoding,
  IntEncoding,
  UIntEncoding,
  LongEncoding,
  ULongEncoding,
  LongLongEncoding,
  ULongLongEncoding,
  CharEncoding,
  UCharEncoding,
  UnicharEncoding,
  CharSEncoding,
  CStringEncoding,
  FloatEncoding,
  DoubleEncoding,
  InterfaceDeclarationReference,
  StructDeclarationReference,
  UnionDeclarationReference,
  PointerEncoding,
  VaListEncoding,
  SelectorEncoding,
  ClassEncoding,
  ProtocolEncoding,
  InstanceTypeEncoding,
  IdEncoding,
  ConstantArrayEncoding,
  IncompleteArrayEncoding,
  FunctionPointerEncoding,
  BlockEncoding,
  AnonymousStructEncoding,
  AnonymousUnionEncoding,
  ExtVectorEncoding,
  // Same meaning as InterfaceDeclarationReference with an empty protocol list,
  // but names the class by index into MetaFile::classNames() instead of
  // carrying a name pointer and a protocols pointer. Positionally mirrored in
  // the generator's binary::BinaryTypeEncodingType — append only, never
  // reorder.
  InterfaceIndexReference
};

#pragma pack(push, 1)

template <typename T>
struct PtrTo;
struct Meta;
struct InterfaceMeta;
struct ProtocolMeta;
struct ModuleMeta;
struct LibraryMeta;
struct TypeEncoding;

typedef std::vector<const ProtocolMeta*> ProtocolMetas;

typedef int32_t ArrayCount;

static const void* offset(const void* from, ptrdiff_t offset) {
    return reinterpret_cast<const char*>(from) + offset;
}

template <typename T>
struct Array {
    class iterator {
    private:
        const T* current;

    public:
        iterator(const T* item)
            : current(item) {
        }
        bool operator==(const iterator& other) const {
            return current == other.current;
        }
        bool operator!=(const iterator& other) const {
            return !(*this == other);
        }
        iterator& operator++() {
            current++;
            return *this;
        }
        iterator operator++(int) {
            iterator tmp(current);
            operator++();
            return tmp;
        }
        const T& operator*() const {
            return *current;
        }
    };

    ArrayCount count;

    const T* first() const {
        return reinterpret_cast<const T*>(&count + 1);
    }

    const T& operator[](int index) const {
        return *(first() + index);
    }

    Array<T>::iterator begin() const {
        return first();
    }

    Array<T>::iterator end() const {
        return first() + count;
    }

    template <typename V>
    const Array<V>& castTo() const {
        return *reinterpret_cast<const Array<V>*>(this);
    }

    int sizeInBytes() const {
        return sizeof(Array<T>) + sizeof(T) * count;
    }

    template <typename Comparer>
    int binarySearch(const Comparer& comparer) const {
      int left = 0, right = count - 1, mid;
      while (left <= right) {
        mid = (right + left) / 2;
        const T& current = (*this)[mid];
        int comparisonResult = comparer(current);
        if (comparisonResult < 0) {
          left = mid + 1;
        } else if (comparisonResult > 0) {
          right = mid - 1;
        } else {
          return mid;
        }
      }
      return -(left + 1);
    }

    template <typename Comparer>
    int binarySearchLeftmost(const Comparer& comparer) const {
      int mid = binarySearch(comparer);
      while (mid > 0 && comparer((*this)[mid - 1]) == 0) {
        mid -= 1;
      }
      return mid;
    }
};

template <typename T>
using ArrayOfPtrTo = Array<PtrTo<T>>;
using String = PtrTo<char>;

enum GlobalTableType {
    ByJsName,
    ByNativeName,
};

template <GlobalTableType TYPE>
struct GlobalTable {
    class iterator {
    private:
        const GlobalTable<TYPE>* _globalTable;
        int _topLevelIndex;
        int _bucketIndex;

        void findNext();

        const Meta* getCurrent();

    public:
        iterator(const GlobalTable<TYPE>* globalTable)
            : iterator(globalTable, 0, 0) {
            findNext();
        }

        iterator(const GlobalTable<TYPE>* globalTable, int32_t topLevelIndex, int32_t bucketIndex)
            : _globalTable(globalTable)
            , _topLevelIndex(topLevelIndex)
            , _bucketIndex(bucketIndex) {
            findNext();
        }

        bool operator==(const iterator& other) const;

        bool operator!=(const iterator& other) const;

        iterator& operator++();

        iterator operator++(int) {
            iterator tmp(_globalTable, _topLevelIndex, _bucketIndex);
            operator++();
            return tmp;
        }

        const Meta* operator*();
    };

    iterator begin() const {
        return iterator(this);
    }

    iterator end() const {
        return iterator(this, this->buckets.count, 0);
    }

    ArrayOfPtrTo<ArrayOfPtrTo<Meta>> buckets;

    const InterfaceMeta* findInterfaceMeta(const char* identifierString) const;

    const InterfaceMeta* findInterfaceMeta(const char* identifierString, size_t length, unsigned hash) const;

    const ProtocolMeta* findProtocol(const char* identifierString) const;

    const ProtocolMeta* findProtocol(const char* identifierString, size_t length, unsigned hash) const;

    const Meta* findMeta(const char* identifierString, bool onlyIfAvailable = true) const;

    const Meta* findMeta(const char* identifierString, size_t length, unsigned hash, bool onlyIfAvailable = true) const;

    // The first entry named `identifierString` that `accept` takes, or null.
    // The same name can be declared by more than one module.
    template <typename Predicate>
    const Meta* findMetaWhere(const char* identifierString,
                              Predicate accept) const;

    int sizeInBytes() const {
        return buckets.sizeInBytes();
    }

    static bool compareName(const Meta& meta, const char* identifierString, size_t length);
};

/// Unaligned, like everything in the file.
struct ModuleIndex {
  uint16_t value;
};

struct ModuleTable {
    ArrayOfPtrTo<ModuleMeta> modules;

    int sizeInBytes() const {
        return modules.sizeInBytes();
    }
};

/// Class names referenced by InterfaceIndexReference encodings, so a reference
/// costs a 2-byte index instead of a 4-byte name pointer.
struct ClassNameTable {
  Array<String> names;

  int sizeInBytes() const { return names.sizeInBytes(); }
};

/// Before the first table. The numbers are what layouts were computed with.
struct MetaFileHeader {
  static constexpr char kMagic[4] = {'N', 'S', 'M', 'D'};
  static constexpr uint16_t kVersion = 1;

  char magic[4];
  uint16_t version;
  uint8_t pointerSize;
  uint8_t longSize;
  uint8_t longLongAlignment;
  uint8_t doubleAlignment;
  uint16_t reserved;
};
static_assert(sizeof(MetaFileHeader) == 12);

struct MetaFile {
private:
    GlobalTable<GlobalTableType::ByJsName> _globalTableJs;

    // Set once by setInstance. Locating a table means walking every preceding
    // one, which is too much work to repeat per pointer.
    static inline MetaFile* _instance = nullptr;
    static inline const ModuleTable* _modules = nullptr;
    static inline const ClassNameTable* _classNames = nullptr;
    static inline const void* _heap = nullptr;

   public:
    static MetaFile* instance() { return _instance; }

    /// Why this runtime cannot read the file, or null when it can.
    static const char* incompatibility(const void* metadataPtr);

    static MetaFile* setInstance(void* metadataPtr) {
      _instance = reinterpret_cast<MetaFile*>(
          static_cast<MetaFileHeader*>(metadataPtr) + 1);
      _modules = _instance->topLevelModulesTable();
      _classNames = _instance->classNamesTable();
      _heap = offset(_classNames, _classNames->sizeInBytes());
      return _instance;
    }

    static inline const ModuleMeta* module(uint16_t index);

    static const ClassNameTable* classNames() { return _classNames; }

    static const void* heap() { return _heap; }

    const GlobalTable<GlobalTableType::ByJsName>* globalTableJs() const {
        return &this->_globalTableJs;
    }

    const GlobalTable<GlobalTableType::ByNativeName>* globalTableNativeProtocols() const {
        const GlobalTable<GlobalTableType::ByJsName>* gt = this->globalTableJs();
        return reinterpret_cast<const GlobalTable<GlobalTableType::ByNativeName>*>(offset(gt, gt->sizeInBytes()));
    }

    const GlobalTable<GlobalTableType::ByNativeName>* globalTableNativeInterfaces() const {
        const GlobalTable<GlobalTableType::ByNativeName>* gt = this->globalTableNativeProtocols();
        return reinterpret_cast<const GlobalTable<GlobalTableType::ByNativeName>*>(offset(gt, gt->sizeInBytes()));
    }

    const ModuleTable* topLevelModulesTable() const {
        const GlobalTable<GlobalTableType::ByNativeName>* gt = this->globalTableNativeInterfaces();
        return reinterpret_cast<const ModuleTable*>(offset(gt, gt->sizeInBytes()));
    }

    const ClassNameTable* classNamesTable() const {
      const ModuleTable* mt = this->topLevelModulesTable();
      return reinterpret_cast<const ClassNameTable*>(
          offset(mt, mt->sizeInBytes()));
    }
};

template <typename T>
struct PtrTo {
    int32_t offset;

    inline bool isNull() const {
        return offset == 0;
    }
    inline PtrTo<T> operator+(int value) const {
        return add(value);
    }
    inline const T* operator->() const {
        return valuePtr();
    }
    inline PtrTo<T> add(int value) const {
        return PtrTo<T>{ .offset = this->offset + value * sizeof(T) };
    }
    inline PtrTo<T> addBytes(int bytes) const {
        return PtrTo<T>{ .offset = this->offset + bytes };
    }
    template <typename V>
    inline PtrTo<V>& castTo() const {
        return reinterpret_cast<PtrTo<V>>(this);
    }
    inline const T* valuePtr() const {
      return isNull() ? nullptr
                      : reinterpret_cast<const T*>(
                            tns::offset(MetaFile::heap(), this->offset));
    }
    inline const T& value() const {
        return *valuePtr();
    }
};

inline const ModuleMeta* MetaFile::module(uint16_t index) {
  return _modules->modules[index].valuePtr();
}

template <typename T>
struct TypeEncodingsList {
    T count;

    const TypeEncoding* first() const {
        return reinterpret_cast<const TypeEncoding*>(this + 1);
    }
};

/// The return type and the parameter types of a function or a method.
class SignatureEncodings {
 public:
  SignatureEncodings(ArrayCount count, const TypeEncoding* first)
      : count(count), first_(first) {}

  const TypeEncoding* first() const { return first_; }

  const ArrayCount count;

 private:
  const TypeEncoding* const first_;
};

/// Reads LEB128 numbers: seven bits per byte, lowest first, until a byte whose
/// top bit is clear.
class VarintReader {
 public:
  explicit VarintReader(const void* position)
      : position_(static_cast<const uint8_t*>(position)) {}

  uint64_t readUnsigned() {
    uint64_t value = 0;
    int shift = 0;
    uint8_t byte;
    do {
      byte = *this->position_++;
      value |= (uint64_t)(byte & 0x7f) << shift;
      shift += 7;
    } while (byte & 0x80);
    return value;
  }

  /// Zigzag-encoded: 0, -1, 1, -2… are stored as 0, 1, 2, 3…
  int64_t readSigned() {
    uint64_t value = this->readUnsigned();
    return (int64_t)((value >> 1) ^ (~(value & 1) + 1));
  }

  template <typename T>
  const T* read() {
    const T* value = reinterpret_cast<const T*>(this->position_);
    this->position_ += sizeof(T);
    return value;
  }

  const void* position() const { return this->position_; }

 private:
  const uint8_t* position_;
};

/// Of a record that C's rules alone do not lay out: packed, over-aligned or
/// with bitfields.
struct RecordLayout {
  struct Field {
    uint64_t offsetInBits;
    // -1 when it is not a bitfield
    int bitWidth;
  };

  uint64_t size;
  uint64_t alignment;
  std::vector<Field> fields;

  static RecordLayout read(VarintReader& reader, size_t fieldsCount) {
    RecordLayout layout;
    layout.size = reader.readUnsigned();
    layout.alignment = reader.readUnsigned();
    layout.fields.reserve(fieldsCount);
    for (size_t i = 0; i < fieldsCount; i++) {
      uint64_t value = reader.readUnsigned();
      int bitWidth = value & 1 ? (int)reader.readUnsigned() : -1;
      layout.fields.push_back({value >> 1, bitWidth});
    }
    return layout;
  }
};

union TypeEncodingDetails {
    struct IdDetails {
        PtrTo<Array<String>> _protocols;
    } idDetails;
    struct IncompleteArrayDetails {
        const TypeEncoding* getInnerType() const {
            return reinterpret_cast<const TypeEncoding*>(this);
        }
    } incompleteArray;
    struct ConstantArrayDetails {
        int32_t size;
        const TypeEncoding* getInnerType() const {
            return reinterpret_cast<const TypeEncoding*>(this + 1);
        }
    } constantArray;
    struct ExtVectorDetails {
        int32_t size;
        const TypeEncoding* getInnerType() const {
            return reinterpret_cast<const TypeEncoding*>(this + 1);
        }
    } extVector;
    struct DeclarationReferenceDetails {
        String name;
    } declarationReference;
    struct InterfaceDeclarationReferenceDetails {
        String name;
        PtrTo<Array<String>> _protocols;
    } interfaceDeclarationReference;
    struct InterfaceIndexReferenceDetails {
      uint16_t index;
    } interfaceIndexReference;
    struct PointerDetails {
        const TypeEncoding* getInnerType() const {
            return reinterpret_cast<const TypeEncoding*>(this);
        }
    } pointer;
    struct BlockDetails {
        TypeEncodingsList<uint8_t> signature;
    } block;
    struct FunctionPointerDetails {
        TypeEncodingsList<uint8_t> signature;
    } functionPointer;
    struct AnonymousRecordDetails {
        uint8_t fieldsCount;
        const String* getFieldNames() const {
            return reinterpret_cast<const String*>(this + 1);
        }
        const TypeEncoding* getFieldsEncodings() const {
            return reinterpret_cast<const TypeEncoding*>(getFieldNames() + this->fieldsCount);
        }
        // Null when it is the default one.
        std::optional<RecordLayout> layout() const;
        inline const TypeEncoding* end() const;
    } anonymousRecord;
};

struct TypeEncoding {
    BinaryTypeEncodingType type;
    TypeEncodingDetails details;

    /// An interface reference has two spellings; test with this rather than
    /// comparing against InterfaceDeclarationReference, or the indexed form
    /// silently falls through to whatever the default branch does.
    bool isInterfaceReference() const {
      return this->type ==
                 BinaryTypeEncodingType::InterfaceDeclarationReference ||
             this->type == BinaryTypeEncodingType::InterfaceIndexReference;
    }

    /// Referenced class name, for either spelling. nullptr if not an interface
    /// reference.
    const char* interfaceName() const {
      switch (this->type) {
        case BinaryTypeEncodingType::InterfaceDeclarationReference:
          return this->details.interfaceDeclarationReference.name.valuePtr();
        case BinaryTypeEncodingType::InterfaceIndexReference:
          return MetaFile::classNames()
              ->names[this->details.interfaceIndexReference.index]
              .valuePtr();
        default:
          return nullptr;
      }
    }

    /// Conformed protocols, for either spelling. The indexed form only encodes
    /// references that had none, so it reports an empty list.
    const Array<String>* interfaceProtocols() const {
      return this->type == BinaryTypeEncodingType::InterfaceDeclarationReference
                 ? this->details.interfaceDeclarationReference._protocols
                       .valuePtr()
                 : nullptr;
    }

    const TypeEncoding* next() const {
        const TypeEncoding* afterTypePtr = reinterpret_cast<const TypeEncoding*>(offset(this, sizeof(type)));

        switch (this->type) {
        case BinaryTypeEncodingType::IdEncoding: {
            return reinterpret_cast<const TypeEncoding*>(offset(afterTypePtr, sizeof(TypeEncodingDetails::IdDetails)));
        }
        case BinaryTypeEncodingType::ConstantArrayEncoding: {
            return this->details.constantArray.getInnerType()->next();
        }
        case BinaryTypeEncodingType::ExtVectorEncoding: {
            return this->details.extVector.getInnerType()->next();
        }
        case BinaryTypeEncodingType::IncompleteArrayEncoding: {
            return this->details.incompleteArray.getInnerType()->next();
        }
        case BinaryTypeEncodingType::PointerEncoding: {
            return this->details.pointer.getInnerType()->next();
        }
        case BinaryTypeEncodingType::BlockEncoding: {
            const TypeEncoding* current = this->details.block.signature.first();
            for (int i = 0; i < this->details.block.signature.count; i++) {
                current = current->next();
            }
            return current;
        }
        case BinaryTypeEncodingType::FunctionPointerEncoding: {
            const TypeEncoding* current = this->details.functionPointer.signature.first();
            for (int i = 0; i < this->details.functionPointer.signature.count; i++) {
                current = current->next();
            }
            return current;
        }
        case BinaryTypeEncodingType::InterfaceDeclarationReference: {
            return reinterpret_cast<const TypeEncoding*>(offset(afterTypePtr, sizeof(TypeEncodingDetails::InterfaceDeclarationReferenceDetails)));
        }
        case BinaryTypeEncodingType::InterfaceIndexReference: {
          return reinterpret_cast<const TypeEncoding*>(offset(
              afterTypePtr,
              sizeof(TypeEncodingDetails::InterfaceIndexReferenceDetails)));
        }
        case BinaryTypeEncodingType::StructDeclarationReference:
        case BinaryTypeEncodingType::UnionDeclarationReference: {
            return reinterpret_cast<const TypeEncoding*>(offset(afterTypePtr, sizeof(TypeEncodingDetails::DeclarationReferenceDetails)));
        }
        case BinaryTypeEncodingType::AnonymousStructEncoding:
        case BinaryTypeEncodingType::AnonymousUnionEncoding: {
          return this->details.anonymousRecord.end();
        }
        default: {
            return afterTypePtr;
        }
        }
    }
};

inline const void* EndOfFieldEncodings(
    const TypeEncodingDetails::AnonymousRecordDetails& record) {
  const TypeEncoding* current = record.getFieldsEncodings();
  for (int i = 0; i < record.fieldsCount; i++) {
    current = current->next();
  }
  return current;
}

inline std::optional<RecordLayout>
TypeEncodingDetails::AnonymousRecordDetails::layout() const {
  VarintReader reader(EndOfFieldEncodings(*this));
  if (*reader.read<uint8_t>() == 0) {
    return std::nullopt;
  }
  return RecordLayout::read(reader, this->fieldsCount);
}

inline const TypeEncoding* TypeEncodingDetails::AnonymousRecordDetails::end()
    const {
  VarintReader reader(EndOfFieldEncodings(*this));
  if (*reader.read<uint8_t>() != 0) {
    RecordLayout::read(reader, this->fieldsCount);
  }
  return static_cast<const TypeEncoding*>(reader.position());
}

struct ModuleMeta {
public:
    uint8_t flags;
    String name;
    PtrTo<ArrayOfPtrTo<LibraryMeta>> libraries;

   private:
    // Present only with hasReexports(): metadata from earlier generators ends
    // the struct at `libraries`.
    PtrTo<Array<String>> reexportsPtr;

   public:
    bool hasReexports() const { return (flags & 4) > 0; }

    // The top-level modules this one re-exports, directly or transitively, by
    // name. Only valid when hasReexports().
    const Array<String>& reexports() const { return reexportsPtr.value(); }

    const char* getName() const {
        return name.valuePtr();
    }

    bool isFramework() const {
        return (flags & 1) > 0;
    }

    bool isSystem() const {
        return (flags & 2) > 0;
    }
};

struct LibraryMeta {
public:
    uint8_t flags;
    String name;

    const char* getName() const {
        return name.valuePtr();
    }

    bool isFramework() const {
        return (flags & 1) > 0;
    }
};

enum NameIndex {
    JsName,
    Name,
    DemangledName,
    NameIndexCount,
};

struct JsNameAndNativeNames {
    String strings[NameIndexCount];
};

union MetaNames {
    String name;
    PtrTo<JsNameAndNativeNames> names;
};

/// What declarations and class members have in common.
struct MetaHeader {
 private:
  uint16_t _flags;
  uint8_t _introduced;
  MetaNames _names;

 public:
  inline MetaType type() const {
    return (MetaType)(this->_flags & MetaTypeMask);
  }

  const char* typeName() const {
    switch (type()) {
      case Undefined:
        return "Undefined";
      case Struct:
        return "Struct";
      case Union:
        return "Union";
      case Function:
        return "Function";
      case JsCode:
        return "JsCode";
      case Var:
        return "Var";
      case Interface:
        return "Interface";
      case ProtocolType:
        return "ProtocolType";
      case Vector:
        return "Vector";
      default:
        return "Unknown";
    }
  }

  inline bool hasName() const { return this->flag(MetaFlags::HasName); }

  inline bool hasDemangledName() const {
    return this->flag(MetaFlags::HasDemangledName);
  }

  inline bool flag(int index) const {
    return (this->_flags & (1 << index)) > 0;
  }

  inline const char* jsName() const { return this->getNameByIndex(JsName); }

  inline const char* name() const { return this->getNameByIndex(Name); }

  inline const char* demangledName() const {
    return this->getNameByIndex(DemangledName);
  }

  /**
   * \brief The version number in which this entity was introduced.
   */
  inline uint8_t introducedIn() const { return this->_introduced; }

  /**
   * \brief Checks if the specified object is callable
   * from the current device.
   *
   * To be callable, an object must either:
   * > not have platform availability specified;
   * > have been introduced in this or prior version;
   */
  bool isAvailable() const;

 private:
  inline const char* getNameByIndex(enum NameIndex index) const {
    int i = index;
    if (!this->hasName() && !this->hasDemangledName()) {
      return this->_names.name.valuePtr();
    }

    if (!this->hasDemangledName() && i >= DemangledName) {
      i--;
    }

    if (!this->hasName() && i >= Name) {
      i--;
    }

    return this->_names.names.value().strings[i].valuePtr();
  }
};

/// A global declaration.
struct Meta : MetaHeader {
 private:
  uint16_t _moduleIndex;

 public:
  inline const ModuleMeta* topLevelModule() const {
    return MetaFile::module(this->_moduleIndex);
  }
};

struct RecordMeta : Meta {

private:
    PtrTo<Array<String>> _fieldsNames;
    PtrTo<TypeEncodingsList<ArrayCount>> _fieldsEncodings;

public:
    inline const Array<String>& fieldNames() const {
        return _fieldsNames.value();
    }

    inline size_t fieldsCount() const {
        return fieldNames().count;
    }

    inline const TypeEncodingsList<ArrayCount>* fieldsEncodings() const {
        return _fieldsEncodings.valuePtr();
    }

    /// Null when it is the default one.
    inline std::optional<RecordLayout> layout() const {
      if (!this->flag(MetaFlags::RecordHasLayout)) {
        return std::nullopt;
      }
      VarintReader reader(this + 1);
      return RecordLayout::read(reader, this->fieldsCount());
    }
};

struct StructMeta : RecordMeta {
};

struct UnionMeta : RecordMeta {
};

struct FunctionMeta : Meta {

private:
    PtrTo<TypeEncodingsList<ArrayCount>> _encoding;

public:
    bool isVariadic() const {
        return this->flag(MetaFlags::FunctionIsVariadic);
    }

    SignatureEncodings encodings() const {
      const TypeEncodingsList<ArrayCount>* list = _encoding.valuePtr();
      return SignatureEncodings(list->count, list->first());
    }

    bool ownsReturnedCocoaObject() const {
        return this->flag(MetaFlags::FunctionOwnsReturnedCocoaObject);
    }

    bool returnsUnmanaged() const {
        return this->flag(MetaFlags::FunctionReturnsUnmanaged);
    }
};

/// Followed by the members of an enum, by an integer, or by a pointer to JS
/// source. The three are mutually exclusive, so check which one it is before
/// reading any.
struct JsCodeMeta : Meta {
 public:
  inline bool isEnumTable() const {
    return this->flag(MetaFlags::JsCodeIsEnumTable);
  }

  inline bool isInteger() const {
    return this->flag(MetaFlags::JsCodeIsInteger);
  }

  /// Two's complement of the integer, whichever its sign.
  inline int64_t integer() const { return VarintReader(this + 1).readSigned(); }

  /// The integer as a JS number, rounded like its literal would be.
  inline double number() const {
    int64_t value = this->integer();
    return this->flag(MetaFlags::JsCodeIsUnsigned) ? (double)(uint64_t)value
                                                   : (double)value;
  }

  inline const char* jsCode() const {
    return reinterpret_cast<const String*>(this + 1)->valuePtr();
  }

  /// Calls `body` with the name and the value of each member, in the order the
  /// enum object defines them.
  template <typename Body>
  void forEachEnumField(const Body& body) const {
    // Runs of members, up to an empty one. The lowest bit tells whether they
    // are name and value pairs, or the records of the global constants they
    // also are.
    VarintReader reader(this + 1);
    while (uint64_t run = reader.readUnsigned()) {
      for (uint64_t count = run >> 1; count > 0; count--) {
        const char* name = run & 1 ? reader.read<JsCodeMeta>()->jsName()
                                   : reader.read<String>()->valuePtr();
        body(name, reader.readSigned());
      }
    }
  }
};

struct VarMeta : Meta {

private:
    PtrTo<TypeEncoding> _encoding;

public:
    inline const TypeEncoding* encoding() const {
        return _encoding.valuePtr();
    }
};

struct BaseClassMeta;

/// Followed by a module index, with MemberHasModule only, and by the fields of
/// the method or the property.
struct MemberMeta : MetaHeader {
  inline MemberName jsName() const {
    const char* name = MetaHeader::jsName();
    return this->hasName() ? MemberName(name) : MemberName::FromSelector(name);
  }

  inline bool isOptional() const {
    return this->flag(MetaFlags::MemberIsOptional);
  }

  /// The module that declares the member: that of its class, or that of the
  /// category it comes from.
  inline const ModuleMeta* topLevelModule(const BaseClassMeta& owner) const;

 protected:
  template <typename T>
  inline const T* fields() const {
    size_t size = sizeof(MemberMeta);
    if (this->flag(MetaFlags::MemberHasModule)) {
      size += sizeof(uint16_t);
    }
    return reinterpret_cast<const T*>(offset(this, size));
  }
};

struct PropertyMeta;

/// Either a record of its own or, where a property fully implies its accessor,
/// a view on the property: a getter is the property's own record, and a setter
/// the ImpliedSetter in front of it.
struct MethodMeta : MemberMeta {

private:
 friend struct PropertyMeta;

 /// Flags and version of a setter `setFoo:` that takes the type of property
 /// `foo`. The property's record follows immediately.
 struct ImpliedSetter {
   uint16_t flags;
   uint8_t introduced;
 };

 struct Fields {
   PtrTo<TypeEncodingsList<ArrayCount>> encodings;
   // Only with MethodHasConstructorTokens; otherwise these bytes belong to
   // whatever the generator wrote next.
   String constructorTokens;
 };

public:
    inline bool isVariadic() const {
        return this->flag(MetaFlags::MethodIsVariadic);
    }

    inline bool isVariadicNullTerminated() const {
        return this->flag(MetaFlags::MethodIsNullTerminatedVariadic);
    }

    inline bool hasErrorOutParameter() const {
        return this->flag(MetaFlags::MethodHasErrorOutParameter);
    }

    inline bool isInitializer() const {
        return this->flag(MetaFlags::MethodIsInitializer);
    }

    inline bool ownsReturnedCocoaObject() const {
        return this->flag(MetaFlags::MethodOwnsReturnedCocoaObject);
    }

    inline SEL selector() const {
        static robin_hood::unordered_map<const MethodMeta*, SEL> methodMetaSelectorCache;
        // this method takes a few ns to run and is almost never called by another thread
        // this means that locking a mutex is almost always unecessary so we use a spinlock
        // that will most likely never spin
        static SpinMutex p;
        SpinLock lock(p);
        SEL ret = nullptr;
        auto it = methodMetaSelectorCache.find(this);
        if(it != methodMetaSelectorCache.end()) {
            return it->second;
        }
        ret = this->isImpliedSetter() ? this->registerImpliedSetter()
                                      : sel_registerName(MetaHeader::name());
        // save to cache
        methodMetaSelectorCache.emplace(this, ret);
        
        return ret;
    }

    // just a more convenient way to get the selector of method
    inline const char* selectorAsString() const {
      return this->isImpliedSetter() ? sel_getName(this->selector())
                                     : MetaHeader::name();
    }

    inline const char* name() const { return this->selectorAsString(); }

    inline MemberName jsName() const {
      return this->isImpliedSetter()
                 ? MemberName::FromSelector(this->selectorAsString())
                 : MemberMeta::jsName();
    }

    /// See MemberMeta::topLevelModule.
    inline const ModuleMeta* topLevelModule(const BaseClassMeta& owner) const {
      return this->isImpliedSetter()
                 ? this->impliedSetterProperty()->topLevelModule(owner)
                 : MemberMeta::topLevelModule(owner);
    }

    inline SignatureEncodings encodings() const {
      const MethodMeta* record = this;
      if (this->isImpliedSetter()) {
        record = this->impliedSetterProperty();
      }
      const TypeEncodingsList<ArrayCount>* list =
          record->fields<Fields>()->encodings.valuePtr();
      const TypeEncoding* first = list->first();
      // A property with an implied setter stores the setter's signature, void
      // and the type, and its getter returns the latter.
      if (record == this && this->flag(MetaFlags::PropertySetterIsImplied)) {
        return SignatureEncodings(1, first->next());
      }
      return SignatureEncodings(list->count, first);
    }

    inline const char* constructorTokens() const {
      return this->flag(MetaFlags::MethodHasConstructorTokens)
                 ? this->fields<Fields>()->constructorTokens.valuePtr()
                 : "";
    }

    /// `owner` is the class or protocol that lists this method.
    bool isImplementedInClass(Class klass, bool isStatic,
                              const BaseClassMeta& owner) const;
    inline bool isAvailableInClass(Class klass, bool isStatic,
                                   const BaseClassMeta& owner) const {
      return this->isAvailable() &&
             this->isImplementedInClass(klass, isStatic, owner);
    }
    inline bool isAvailableInClasses(KnownUnknownClassPair klasses,
                                     bool isStatic,
                                     const BaseClassMeta& owner) const {
      return this->isAvailableInClass(klasses.known, isStatic, owner) ||
             (klasses.unknown != nullptr &&
              this->isAvailableInClass(klasses.unknown, isStatic, owner));
    }

   private:
    inline bool isImpliedSetter() const {
      return this->flag(MetaFlags::MethodIsImpliedSetter);
    }

    /// Read as a method only for the fields a property shares with its getter.
    inline const MethodMeta* impliedSetterProperty() const {
      return reinterpret_cast<const MethodMeta*>(
          offset(this, sizeof(ImpliedSetter)));
    }

    inline SEL registerImpliedSetter() const {
      std::string selector("set");
      selector += this->impliedSetterProperty()->MetaHeader::name();
      selector += ':';
      if (selector[3] >= 'a' && selector[3] <= 'z') {
        selector[3] -= 'a' - 'A';
      }
      return sel_registerName(selector.c_str());
    }
};

typedef std::set<const MemberMeta*> MembersCollection;

struct PropertyMeta : MemberMeta {
 public:
  // Property names have no colons to derive anything from.
  inline const char* jsName() const { return MetaHeader::jsName(); }

  inline bool hasGetter() const {
    return this->flag(MetaFlags::PropertyGetterIsImplied) ||
           this->flag(MetaFlags::PropertyHasGetterRecord);
  }

  inline bool hasSetter() const {
    return this->flag(MetaFlags::PropertySetterIsImplied) ||
           this->flag(MetaFlags::PropertyHasSetterRecord);
  }

  inline const MethodMeta* getter() const {
    if (this->flag(MetaFlags::PropertyGetterIsImplied)) {
      return reinterpret_cast<const MethodMeta*>(this);
    }
    return this->flag(MetaFlags::PropertyHasGetterRecord)
               ? this->accessorRecord(0)
               : nullptr;
  }

  inline const MethodMeta* setter() const {
    if (this->flag(MetaFlags::PropertySetterIsImplied)) {
      return reinterpret_cast<const MethodMeta*>(
          offset(this, -(ptrdiff_t)sizeof(MethodMeta::ImpliedSetter)));
    }
    return this->flag(MetaFlags::PropertyHasSetterRecord)
               ? this->accessorRecord(
                     this->flag(MetaFlags::PropertyHasGetterRecord) ? 1 : 0)
               : nullptr;
  }

  /// `owner` is the class or protocol that lists this property.
  inline bool isImplementedInClass(Class klass, bool isStatic,
                                   const BaseClassMeta& owner) const {
    bool getterAvailable =
        this->hasGetter() &&
        this->getter()->isImplementedInClass(klass, isStatic, owner);
    bool setterAvailable =
        this->hasSetter() &&
        this->setter()->isImplementedInClass(klass, isStatic, owner);
    return getterAvailable || setterAvailable;
  }

  inline bool isAvailableInClass(Class klass, bool isStatic,
                                 const BaseClassMeta& owner) const {
    return this->isAvailable() &&
           this->isImplementedInClass(klass, isStatic, owner);
  }

  inline bool isAvailableInClasses(KnownUnknownClassPair klasses, bool isStatic,
                                   const BaseClassMeta& owner) const {
    return this->isAvailableInClass(klasses.known, isStatic, owner) ||
           (klasses.unknown != nullptr &&
            this->isAvailableInClass(klasses.unknown, isStatic, owner));
  }

 private:
  inline const MethodMeta* accessorRecord(int index) const {
    // The type encodings that implied accessors need come first.
    bool hasEncodings = this->flag(MetaFlags::PropertyGetterIsImplied) ||
                        this->flag(MetaFlags::PropertySetterIsImplied);
    return this->fields<PtrTo<MethodMeta>>()[index + (hasEncodings ? 1 : 0)]
        .valuePtr();
  }
};

struct BaseClassMeta : Meta {

    PtrTo<ArrayOfPtrTo<MethodMeta>> instanceMethods;
    PtrTo<ArrayOfPtrTo<MethodMeta>> staticMethods;
    PtrTo<ArrayOfPtrTo<PropertyMeta>> instanceProps;
    PtrTo<ArrayOfPtrTo<PropertyMeta>> staticProps;
    PtrTo<Array<String>> protocols;
    int16_t initializersStartIndex;

    template <typename T>
    void forEachProtocol(const T& fun, const ProtocolMetas* additionalProtocols) const {
        for (Array<String>::iterator it = this->protocols->begin(); it != this->protocols->end(); ++it) {
            if (const ProtocolMeta* protocolMeta = MetaFile::instance()->globalTableJs()->findProtocol((*it).valuePtr())) {
                fun(protocolMeta);
            }
        }

        if (additionalProtocols) {
            for (const ProtocolMeta* protocolMeta : *additionalProtocols) {
                fun(protocolMeta);
            }
        }
    }

    std::set<const ProtocolMeta*> protocolsSet() const;

    std::set<const ProtocolMeta*> deepProtocolsSet() const;

    void deepProtocolsSet(std::set<const ProtocolMeta*>& protocols) const;

    const MembersCollection members(const char* identifier, size_t length, MemberType type, bool includeProtocols, bool onlyIfAvailable, const ProtocolMetas& additionalProtocols) const;

    std::vector<const MethodMeta*> initializers(KnownUnknownClassPair klasses) const {
        std::vector<const MethodMeta*> initializers;
        return this->initializers(initializers, klasses);
    }

    std::vector<const MethodMeta*> initializersWithProtocols(KnownUnknownClassPair klasses, const ProtocolMetas& additionalProtocols) const {
        std::vector<const MethodMeta*> initializers;
        return this->initializersWithProtocols(initializers, klasses, additionalProtocols);
    }

    std::vector<const MethodMeta*> initializers(std::vector<const MethodMeta*>& container, KnownUnknownClassPair klasses) const;

    std::vector<const MethodMeta*> initializersWithProtocols(std::vector<const MethodMeta*>& container, KnownUnknownClassPair klasses, const ProtocolMetas& additionalProtocols) const;
};

inline const ModuleMeta* MemberMeta::topLevelModule(
    const BaseClassMeta& owner) const {
  return this->flag(MetaFlags::MemberHasModule)
             ? MetaFile::module(
                   reinterpret_cast<const ModuleIndex*>(this + 1)->value)
             : owner.topLevelModule();
}

struct ProtocolMeta : BaseClassMeta {
};

struct InterfaceMeta : BaseClassMeta {

private:
    String _baseName;

public:
    const char* baseName() const {
        return _baseName.valuePtr();
    }

    const InterfaceMeta* baseMeta() const {
        if (this->baseName() != nullptr) {
            const InterfaceMeta* baseMeta = MetaFile::instance()->globalTableJs()->findInterfaceMeta(this->baseName());
            return baseMeta;
        }

        return nullptr;
    }
};

#pragma pack(pop)

} // namespace tns

#include "MetadataInlines.h"

#endif /* Metadata_h */
