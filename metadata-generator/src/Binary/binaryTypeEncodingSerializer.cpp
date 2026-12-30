#include "binaryTypeEncodingSerializer.h"

#include <llvm/ADT/STLExtras.h>

#include "../Meta/MetaEntities.h"

// An interface reference with no protocols is by far the common case, so it is
// encoded as a 2-byte index into the class name table instead of a name pointer
// plus a protocols pointer. Falls back to the pointer form if the table is
// full.
static unique_ptr<binary::TypeEncoding> makeIndexedInterface(
    binary::MetaFile* file, binary::BinaryWriter& writer,
    const std::string& name) {
  uint16_t index = 0;
  if (file == nullptr || !file->internClassName(name, writer, index)) {
    return nullptr;
  }
  auto* s = new binary::InterfaceIndexReferenceEncoding();
  s->_index = index;
  return unique_ptr<binary::TypeEncoding>(s);
}

std::vector<unique_ptr<binary::TypeEncoding> >
binary::BinaryTypeEncodingSerializer::createEncodings(
    const std::vector< ::Meta::Type*>& types) {
  std::vector<unique_ptr<binary::TypeEncoding> > encodings;
  for (::Meta::Type* type : types) {
    encodings.push_back(type->visit(*this));
  }
  return encodings;
}

binary::MetaFileOffset binary::BinaryTypeEncodingSerializer::writeList(
    const std::vector<unique_ptr<binary::TypeEncoding> >& encodings,
    binary::BinaryWriter& writer) {
  binary::MetaFileOffset offset = writer.push_arrayCount(encodings.size());
  for (const unique_ptr<binary::TypeEncoding>& encoding : encodings) {
    encoding->save(writer);
  }
  return offset;
}

std::string binary::BinaryTypeEncodingSerializer::encode(
    const std::vector<unique_ptr<binary::TypeEncoding> >& encodings) {
  auto scratch = std::make_shared<binary::Bytes>();
  binary::BinaryWriter scratchWriter(scratch);
  writeList(encodings, scratchWriter);
  return std::string(scratch->begin(), scratch->end());
}

std::string binary::BinaryTypeEncodingSerializer::encode(
    const std::vector< ::Meta::Type*>& types) {
  return encode(this->createEncodings(types));
}

binary::MetaFileOffset binary::BinaryTypeEncodingSerializer::visit(
    std::vector< ::Meta::Type*>& types) {
  return this->save(this->createEncodings(types));
}

binary::MetaFileOffset binary::BinaryTypeEncodingSerializer::save(
    const std::vector<unique_ptr<binary::TypeEncoding> >& encodings) {
  // Nothing in the bytes depends on where the list lands, so identical lists
  // are interchangeable and can share one copy.
  std::string bytes = encode(encodings);
  binary::MetaFileOffset offset = 0;
  if (this->_file != nullptr &&
      this->_file->tryGetEncodingList(bytes, offset)) {
    return offset;
  }

  // Written again rather than copied, so the heap's string table sees every
  // string reference.
  offset = writeList(encodings, this->_heapWriter);
  if (this->_file != nullptr) {
    this->_file->recordEncodingList(bytes, offset);
  }
  return offset;
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitVoid() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Void);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitBool() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Bool);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitShort() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Short);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitUShort() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::UShort);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitInt() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Int);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitUInt() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::UInt);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitLong() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Long);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitUlong() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::ULong);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitLongLong() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::LongLong);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitULongLong() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::ULongLong);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitSignedChar() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Char);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitUnsignedChar() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::UChar);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitUnichar() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Unichar);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitCString() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::CString);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitFloat() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Float);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitDouble() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Double);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitVaList() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::VaList);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitSelector() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Selector);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitInstancetype() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::InstanceType);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitClass(
    const ::Meta::ClassType& type) {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::Class);  // TODO: Add protocols
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitProtocol() {
  return std::make_unique<binary::TypeEncoding>(
      binary::BinaryTypeEncodingType::ProtocolType);
}

unique_ptr<binary::TypeEncoding> binary::BinaryTypeEncodingSerializer::visitId(
    const ::Meta::IdType& type) {
  auto s = std::make_unique<binary::IdEncoding>();
  std::vector<MetaFileOffset> offsets;
  for (auto protocol : type.protocols) {
    offsets.push_back(this->_heapWriter.push_string(protocol->name));
  }
  s->_protocols = this->_heapWriter.push_binaryArray(offsets);

  return unique_ptr<binary::TypeEncoding>(s.release());
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitConstantArray(
    const ::Meta::ConstantArrayType& type) {
  binary::ConstantArrayEncoding* s = new binary::ConstantArrayEncoding();
  s->_size = type.size;
  s->_elementType = type.innerType->visit(*this);
  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitIncompleteArray(
    const ::Meta::IncompleteArrayType& type) {
  binary::IncompleteArrayEncoding* s = new binary::IncompleteArrayEncoding();
  s->_elementType = type.innerType->visit(*this);
  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitInterface(
    const ::Meta::InterfaceType& type) {
  if (type.protocols.empty()) {
    if (auto indexed = makeIndexedInterface(this->_file, this->_heapWriter,
                                            type.interface->name)) {
      return indexed;
    }
  }

  auto* s = new binary::InterfaceDeclarationReferenceEncoding();
  s->_name = this->_heapWriter.push_string(type.interface->name);

  std::vector<MetaFileOffset> offsets;
  for (auto protocol : type.protocols) {
    offsets.push_back(this->_heapWriter.push_string(protocol->name));
  }
  s->_protocols = this->_heapWriter.push_binaryArray(offsets);

  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitBridgedInterface(
    const ::Meta::BridgedInterfaceType& type) {
  if (type.isId()) {
    return this->visitId(::Meta::IdType());
  }
  if (type.bridgedInterface == nullptr) {
    throw logic_error(std::string("Unresolved bridged interface for "
                                  "BridgedInterfaceType with name '") +
                      type.name + "'.");
  }
  if (auto indexed = makeIndexedInterface(this->_file, this->_heapWriter,
                                          type.bridgedInterface->name)) {
    return indexed;
  }

  auto s = new binary::InterfaceDeclarationReferenceEncoding();
  s->_name = this->_heapWriter.push_string(type.bridgedInterface->name);

  std::vector<MetaFileOffset> offsets;
  s->_protocols = this->_heapWriter.push_binaryArray(offsets);

  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitPointer(
    const ::Meta::PointerType& type) {
  binary::PointerEncoding* s = new binary::PointerEncoding();
  s->_target = type.innerType->visit(*this);
  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitBlock(
    const ::Meta::BlockType& type) {
  binary::BlockEncoding* s = new binary::BlockEncoding();
  s->_encodingsCount = (uint8_t)type.signature.size();
  for (::Meta::Type* signatureType : type.signature) {
    s->_encodings.push_back(signatureType->visit(*this));
  }
  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitFunctionPointer(
    const ::Meta::FunctionPointerType& type) {
  binary::FunctionEncoding* s = new binary::FunctionEncoding();
  s->_encodingsCount = (uint8_t)type.signature.size();
  for (::Meta::Type* signatureType : type.signature) {
    s->_encodings.push_back(signatureType->visit(*this));
  }
  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitStruct(
    const ::Meta::StructType& type) {
  binary::RecordReferenceEncoding* s = new binary::RecordReferenceEncoding(
      BinaryTypeEncodingType::StructDeclarationReference);
  s->_name = this->_heapWriter.push_string(type.structMeta->jsName);
  s->_layout = {type.structMeta->layout.size,
                type.structMeta->layout.alignment};
  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitUnion(
    const ::Meta::UnionType& type) {
  binary::RecordReferenceEncoding* s = new binary::RecordReferenceEncoding(
      BinaryTypeEncodingType::UnionDeclarationReference);
  s->_name = this->_heapWriter.push_string(type.unionMeta->jsName);
  s->_layout = {type.unionMeta->layout.size, type.unionMeta->layout.alignment};
  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitAnonymousStruct(
    const ::Meta::AnonymousStructType& type) {
  return this->serializeRecordEncoding(
      binary::BinaryTypeEncodingType::AnonymousStruct, type.fields,
      type.layout);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitAnonymousUnion(
    const ::Meta::AnonymousUnionType& type) {
  return this->serializeRecordEncoding(
      binary::BinaryTypeEncodingType::AnonymousUnion, type.fields, type.layout);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitEnum(const ::Meta::EnumType& type) {
  return type.underlyingType->visit(*this);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitTypeArgument(
    const ::Meta::TypeArgumentType& type) {
  return type.underlyingType->visit(*this);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitNullable(
    const ::Meta::NullableType& type) {
  return type.innerType->visit(*this);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitNonNullable(
    const ::Meta::NonNullableType& type) {
  return type.innerType->visit(*this);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::serializeRecordEncoding(
    const binary::BinaryTypeEncodingType encodingType,
    const std::vector< ::Meta::RecordField>& fields,
    const binary::RecordLayout& layout) {
  binary::AnonymousRecordEncoding* s =
      new binary::AnonymousRecordEncoding(encodingType);
  s->_fieldsCount = (uint8_t)fields.size();

  for (const ::Meta::RecordField& field : fields) {
    s->_fieldNames.push_back(this->_heapWriter.push_string(field.name));
  }

  for (const ::Meta::RecordField& field : fields) {
    s->_fieldEncodings.push_back(field.encoding->visit(*this));
  }
  s->_layout = layoutToStore(
      layout, encodingType == binary::BinaryTypeEncodingType::AnonymousUnion,
      s->_fieldEncodings, this->_file->dataModel());
  return unique_ptr<binary::TypeEncoding>(s);
}

unique_ptr<binary::TypeEncoding>
binary::BinaryTypeEncodingSerializer::visitExtVector(
    const ::Meta::ExtVectorType& type) {
  binary::ExtVectorEncoding* s = new binary::ExtVectorEncoding();
  s->_size = type.size;
  s->_elementType = type.innerType->visit(*this);
  return unique_ptr<binary::TypeEncoding>(s);
}
