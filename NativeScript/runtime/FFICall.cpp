#include "FFICall.h"
#include "ArgConverter.h"
#include "Helpers.h"
#include <sstream>

namespace tns {

ffi_type* FFICall::GetArgumentType(const TypeEncoding* typeEncoding, bool isStructMember) {
    switch (typeEncoding->type) {
        case BinaryTypeEncodingType::VoidEncoding: {
            return &ffi_type_void;
        }
        case BinaryTypeEncodingType::IdEncoding:
        case BinaryTypeEncodingType::InterfaceDeclarationReference:
        case BinaryTypeEncodingType::InterfaceIndexReference:
        case BinaryTypeEncodingType::InstanceTypeEncoding:
        case BinaryTypeEncodingType::SelectorEncoding:
        case BinaryTypeEncodingType::BlockEncoding:
        case BinaryTypeEncodingType::CStringEncoding:
        case BinaryTypeEncodingType::ClassEncoding:
        case BinaryTypeEncodingType::PointerEncoding:
        case BinaryTypeEncodingType::ProtocolEncoding:
        case BinaryTypeEncodingType::FunctionPointerEncoding:
        case BinaryTypeEncodingType::IncompleteArrayEncoding: {
            return &ffi_type_pointer;
        }
        case BinaryTypeEncodingType::UnicharEncoding: {
            return &ffi_type_ushort;
        }
        case BinaryTypeEncodingType::BoolEncoding:
        case BinaryTypeEncodingType::UCharEncoding:
        case BinaryTypeEncodingType::CharEncoding: {
            return &ffi_type_sint8;
        }
        case BinaryTypeEncodingType::UShortEncoding: {
            return &ffi_type_uint16;
        }
        case BinaryTypeEncodingType::ShortEncoding: {
            return &ffi_type_sint16;
        }
        case BinaryTypeEncodingType::UIntEncoding: {
            return &ffi_type_uint32;
        }
        case BinaryTypeEncodingType::IntEncoding: {
            return &ffi_type_sint32;
        }
        case BinaryTypeEncodingType::ULongEncoding: {
#if defined(__LP64__)
            return &ffi_type_uint64;
#else
            return &ffi_type_uint32;
#endif
        }
        case BinaryTypeEncodingType::LongEncoding: {
#if defined(__LP64__)
            return &ffi_type_sint64;
#else
            return &ffi_type_sint32;
#endif
        }
        case BinaryTypeEncodingType::ULongLongEncoding: {
            return &ffi_type_uint64;
        }
        case BinaryTypeEncodingType::LongLongEncoding: {
            return &ffi_type_sint64;
        }
        case BinaryTypeEncodingType::FloatEncoding: {
            return &ffi_type_float;
        }
        case BinaryTypeEncodingType::DoubleEncoding: {
            return &ffi_type_double;
        }
        case BinaryTypeEncodingType::ExtVectorEncoding: {
            size_t size = typeEncoding->details.extVector.size;
            // Vector API (FFI_TYPE_VECTOR): describe the true lane count;
            // ffi_prep_cif computes the layout for size == 0 types. The
            // runtime also reads ffi_type.size standalone (result marshaling
            // mallocs/memcpys by it before any cif exists), so prefill
            // size/alignment with the exact values libffi's initialize_vector
            // derives — prep_cif honors prefilled aggregates (same convention
            // as structs): size = lanes * lane_size rounded up to a power of
            // two, alignment = min(size, 16).
            const TypeEncoding* innerType = typeEncoding->details.extVector.getInnerType();
            ffi_type* innerFFIType = FFICall::GetArgumentType(innerType, isStructMember);
            size_t vecSize = size * innerFFIType->size;
            size_t p2 = 1;
            while (p2 < vecSize) {
                p2 <<= 1;
            }
            ffi_type* type = new ffi_type({ .size = p2,
                                            .alignment = static_cast<unsigned short>(p2 < 16 ? p2 : 16),
                                            .type = FFI_TYPE_VECTOR });
            type->elements = new ffi_type*[size + 1];

            if (size > 0) {
                std::fill(type->elements, type->elements + size, innerFFIType);
            }

            type->elements[size] = nullptr;
            return type;
        }
        case BinaryTypeEncodingType::StructDeclarationReference:
        case BinaryTypeEncodingType::AnonymousStructEncoding: {
          return FFICall::GetStructInfo(typeEncoding).FFIType();
        }
        case BinaryTypeEncodingType::ConstantArrayEncoding: {
            if (isStructMember) {
                const TypeEncoding* innerType = typeEncoding->details.constantArray.getInnerType();
                ffi_type* innerFFIType = FFICall::GetArgumentType(innerType, isStructMember);
                int32_t size = typeEncoding->details.constantArray.size;
                ffi_type* ffiType = new ffi_type({ .size = size * innerFFIType->size, .alignment = innerFFIType->alignment, .type = FFI_TYPE_STRUCT });
                ffiType->elements = new ffi_type*[size + 1];
                if (size > 0) {
                    std::fill(ffiType->elements, ffiType->elements + size, innerFFIType);
                }
                ffiType->elements[size] = nullptr;
                return ffiType;
            }

            return &ffi_type_pointer;
        }
        default: {
            break;
        }
    }

    // TODO: implement all the possible encoding types
    tns::Assert(false);
    return nullptr;
}
    
void FFICall::DisposeFFIType(ffi_type* type, const TypeEncoding* typeEncoding) {
    if (type == nullptr) {
        return;
    }
    
    switch (typeEncoding->type) {
        case BinaryTypeEncodingType::ExtVectorEncoding: {
            // dispose innerFFIType
            if(type->elements[0] != nullptr) {
                DisposeFFIType(type->elements[0], typeEncoding->details.extVector.getInnerType());
            }
            delete[] type->elements;
            delete type;
            break;
        }
        case BinaryTypeEncodingType::ConstantArrayEncoding: {
            if(type == &ffi_type_pointer) {
                break;
            }
            if(type->elements[0] != nullptr) {
                DisposeFFIType(type->elements[0], typeEncoding->details.constantArray.getInnerType());
            }
            delete[] type->elements;
            delete type;
            break;
        }
        default:
            break;
    }
    
}

size_t FFICall::GetTypeSize(const TypeEncoding* typeEncoding,
                            bool isStructMember) {
  switch (typeEncoding->type) {
    case BinaryTypeEncodingType::StructDeclarationReference:
    case BinaryTypeEncodingType::AnonymousStructEncoding: {
      return FFICall::GetStructInfo(typeEncoding).FFIType()->size;
    }
    case BinaryTypeEncodingType::ConstantArrayEncoding: {
      if (!isStructMember) {
        return ffi_type_pointer.size;
      }
      const TypeEncoding* innerType =
          typeEncoding->details.constantArray.getInnerType();
      return typeEncoding->details.constantArray.size *
             FFICall::GetTypeSize(innerType, true);
    }
    case BinaryTypeEncodingType::ExtVectorEncoding: {
      const TypeEncoding* innerType =
          typeEncoding->details.extVector.getInnerType();
      size_t vecSize = typeEncoding->details.extVector.size *
                       FFICall::GetTypeSize(innerType, isStructMember);
      size_t p2 = 1;
      while (p2 < vecSize) {
        p2 <<= 1;
      }
      return p2;
    }
    default:
      // Every remaining encoding maps to a static ffi_type.
      return FFICall::GetArgumentType(typeEncoding, isStructMember)->size;
  }
}

const StructInfo& FFICall::GetStructInfo(const TypeEncoding* typeEncoding) {
  {
    SpinLock lock(structInfosByEncodingMutex_);
    auto it = structInfosByEncoding_.find(typeEncoding);
    if (it != structInfosByEncoding_.end()) {
      return *it->second;
    }
  }

  const StructInfo* structInfo = nullptr;
  if (typeEncoding->type ==
      BinaryTypeEncodingType::StructDeclarationReference) {
    const char* structName =
        typeEncoding->details.declarationReference.name.valuePtr();
    const Meta* meta = ArgConverter::GetMeta(structName);
    tns::Assert(meta != nullptr && meta->type() == MetaType::Struct);
    structInfo = &FFICall::GetStructInfo(static_cast<const StructMeta*>(meta),
                                         structName);
  } else {
    tns::Assert(typeEncoding->type ==
                BinaryTypeEncodingType::AnonymousStructEncoding);
    structInfo = &FFICall::GetStructInfo(
        typeEncoding->details.anonymousRecord.fieldsCount,
        typeEncoding->details.anonymousRecord.getFieldsEncodings(),
        typeEncoding->details.anonymousRecord.getFieldNames());
  }

  SpinLock lock(structInfosByEncodingMutex_);
  structInfosByEncoding_.emplace(typeEncoding, structInfo);
  return *structInfo;
}

const StructInfo& FFICall::GetStructInfo(const StructMeta* structMeta,
                                         std::string structName) {
  size_t fieldsCount = structMeta->fieldsCount();
  const TypeEncoding* fieldEncoding = structMeta->fieldsEncodings()->first();
  const String* fieldNames = structMeta->fieldNames().first();
  if (structName.empty()) {
    structName = structMeta->name();
  }
  return FFICall::GetStructInfo(fieldsCount, fieldEncoding, fieldNames,
                                structName);
}

const StructInfo& FFICall::GetStructInfo(size_t fieldsCount,
                                         const TypeEncoding* fieldEncoding,
                                         const String* fieldNames,
                                         std::string structName) {
  if (structName.empty()) {
    const TypeEncoding* temp = fieldEncoding;
    std::stringstream ss;
    for (int i = 0; i < fieldsCount; i++) {
      std::string fieldName = fieldNames[i].valuePtr();
      ss << fieldName << "_" << temp->type;
      temp = temp->next();
    }
    structName = ss.str();
  }

  {
    SpinLock lock(structInfosCacheMutex_);
    auto it = structInfosCache_.find(structName);
    if (it != structInfosCache_.end()) {
      return *it->second;
    }
  }

  std::vector<StructField> fields;
  fields.reserve(fieldsCount);
  ffi_type* ffiType =
      new ffi_type({.size = 0, .alignment = 0, .type = FFI_TYPE_STRUCT});

  ffiType->elements = new ffi_type*[fieldsCount + 1];

#if defined(__x86_64__)
    bool hasNestedStruct = false;
#endif

    for (int i = 0; i < fieldsCount; i++) {
        ffi_type* fieldFFIType = FFICall::GetArgumentType(fieldEncoding, true);
#if defined(__x86_64__)
        hasNestedStruct = hasNestedStruct || (fieldFFIType->type == FFI_TYPE_STRUCT);
#endif
        ffiType->elements[i] = fieldFFIType;

        size_t offset = ffiType->size;
        unsigned short alignment = fieldFFIType->alignment;

        size_t padding = (alignment - (offset % alignment)) % alignment;

        std::string fieldName = fieldNames[i].valuePtr();
        offset += padding;
        StructField field(offset, fieldFFIType, fieldName, fieldEncoding);

        fields.push_back(field);

        ffiType->size = offset + fieldFFIType->size;
        ffiType->alignment = std::max(ffiType->alignment, fieldFFIType->alignment);

        fieldEncoding = fieldEncoding->next();
    }

    ffiType->elements[fieldsCount] = nullptr;

#if defined(__x86_64__)
    /*
     If on 64-bit architecture, flatten the nested structures, because libffi can't handle them.
     */
    if (hasNestedStruct) {
        std::vector<ffi_type*> flattenedFfiTypes;
        std::vector<ffi_type*> stack; // simulate recursion with stack (no need of other function)
        stack.push_back(ffiType);
        while (!stack.empty()) {
            ffi_type* currentType = stack.back();
            stack.pop_back();
            if (currentType->type != FFI_TYPE_STRUCT) {
                flattenedFfiTypes.push_back(currentType);
            } else {
                ffi_type** nullPtr = currentType->elements; // the end of elements array
                while (*nullPtr != nullptr) {
                    nullPtr++;
                }

                // add fields' ffi types in reverse order in the stack, so they will be popped in correct order
                for (ffi_type** field = nullPtr - 1; field >= currentType->elements; field--) {
                    stack.push_back(*field);
                }
            }
        }

        delete[] ffiType->elements;
        ffiType->elements = new ffi_type*[flattenedFfiTypes.size() + 1];
        memcpy(ffiType->elements, flattenedFfiTypes.data(), flattenedFfiTypes.size() * sizeof(ffi_type*));
        ffiType->elements[flattenedFfiTypes.size()] = nullptr;
    }
#endif

    auto structInfo =
        std::make_unique<StructInfo>(structName, ffiType, std::move(fields));

    // The lock cannot be held while building: nested struct fields recurse
    // through GetArgumentType back into GetStructInfo. Concurrent builders are
    // therefore possible; the first emplace wins and everyone returns the
    // cached entry (the loser's ffi_type allocations are abandoned).
    SpinLock lock(structInfosCacheMutex_);
    return *structInfosCache_.emplace(structName, std::move(structInfo))
                .first->second;
}

ParametrizedCall* ParametrizedCall::Get(const TypeEncoding* typeEncoding, const int initialParameterIndex, const int argsCount) {
  const CallKey key{typeEncoding, initialParameterIndex, argsCount};
  {
    SpinLock lock(callsCacheMutex_);
    auto it = callsCache_.find(key);
    if (it != callsCache_.end()) {
      return it->second;
    }
  }

    const ffi_type** parameterTypesFFITypes = new const ffi_type*[argsCount]();
    ffi_type* returnType = FFICall::GetArgumentType(typeEncoding);

    for (int i = 0; i < initialParameterIndex; i++) {
        parameterTypesFFITypes[i] = &ffi_type_pointer;
    }

    const TypeEncoding* enc = typeEncoding;
    for (int i = initialParameterIndex; i < argsCount; i++) {
        enc = enc->next();
        parameterTypesFFITypes[i] = FFICall::GetArgumentType(enc);
    }

    ffi_cif* cif = new ffi_cif();
    ffi_status status = ffi_prep_cif(cif, FFI_DEFAULT_ABI, argsCount, returnType, const_cast<ffi_type**>(parameterTypesFFITypes));
    tns::Assert(status == FFI_OK);

    ParametrizedCall* call = new ParametrizedCall(cif);

    // Built without the lock held (ffi_prep_cif and the type walk are too slow
    // for a spinlock section). On a lost race the first entry wins and the
    // loser's call/cif are abandoned.
    SpinLock lock(callsCacheMutex_);
    return callsCache_.emplace(key, call).first->second;
}

robin_hood::unordered_map<ParametrizedCall::CallKey, ParametrizedCall*,
                          ParametrizedCall::CallKeyHash>
    ParametrizedCall::callsCache_;
SpinMutex ParametrizedCall::callsCacheMutex_;
robin_hood::unordered_map<std::string, std::unique_ptr<StructInfo>>
    FFICall::structInfosCache_;
SpinMutex FFICall::structInfosCacheMutex_;
robin_hood::unordered_map<const TypeEncoding*, const StructInfo*>
    FFICall::structInfosByEncoding_;
SpinMutex FFICall::structInfosByEncodingMutex_;
}
