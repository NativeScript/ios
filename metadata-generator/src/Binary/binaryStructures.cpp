#include "binaryStructures.h"
#include "metaFile.h"

binary::MetaFileOffset binary::Meta::saveHeader(BinaryWriter& writer) {
  binary::MetaFileOffset offset = writer.push_short(this->_flags);
  writer.push_byte(this->_introduced);
  writer.push_pointer(this->_names);
  return offset;
}

binary::MetaFileOffset binary::Meta::save(BinaryWriter& writer)
{
  binary::MetaFileOffset offset = this->saveHeader(writer);
  writer.push_short(this->_topLevelModule);
  return offset;
}

binary::MetaFileOffset binary::MemberMeta::save(BinaryWriter& writer) {
  binary::MetaFileOffset offset = this->saveHeader(writer);
  if (this->_flags & BinaryFlags::MemberHasModule) {
    writer.push_short(this->_topLevelModule);
  }
  return offset;
}

binary::MetaFileOffset binary::JsCodeMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = Meta::save(writer);
    writer.push_pointer(this->_jsCode);
    return offset;
}

binary::MetaFileOffset binary::IntegerMeta::save(BinaryWriter& writer) {
  binary::MetaFileOffset offset = Meta::save(writer);
  writer.push_signedVarint(this->_value);
  return offset;
}

binary::MetaFileOffset binary::EnumMeta::save(BinaryWriter& writer) {
  binary::MetaFileOffset offset = Meta::save(writer);
  size_t next = 0;
  while (next < this->_members.size()) {
    bool isConstant = this->_members[next].isConstant;
    size_t end = next;
    while (end < this->_members.size() &&
           this->_members[end].isConstant == isConstant) {
      end++;
    }
    writer.push_varint((uint64_t)(end - next) << 1 | (isConstant ? 1 : 0));
    for (; next < end; next++) {
      Member& member = this->_members[next];
      if (isConstant) {
        member.offset = member.constant.save(writer);
      } else {
        writer.push_pointer(member.name);
        writer.push_signedVarint(member.constant._value);
      }
    }
  }
  writer.push_varint(0);
  return offset;
}

binary::MetaFileOffset binary::RecordMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = Meta::save(writer);
    writer.push_pointer(this->_fieldNames);
    writer.push_pointer(this->_fieldsEncodings);
    return offset;
}

binary::MetaFileOffset binary::FunctionMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = Meta::save(writer);
    writer.push_pointer(this->_encoding);
    return offset;
}

binary::MetaFileOffset binary::VarMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = Meta::save(writer);
    writer.push_pointer(this->_encoding);
    return offset;
}

binary::MetaFileOffset binary::MethodMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = MemberMeta::save(writer);
    writer.push_pointer(this->_encoding);
    // Trailing field, and MethodMeta has no subclass, so it can simply be left
    // out when unset. The reader keys off MethodHasConstructorTokens and never
    // touches the slot otherwise.
    if (this->_flags & BinaryFlags::MethodHasConstructorTokens) {
      writer.push_pointer(this->_constructorTokens);
    }
    return offset;
}

binary::MetaFileOffset binary::PropertyMeta::save(
    binary::BinaryWriter& writer) {
  if (this->_flags & BinaryFlags::PropertySetterIsImplied) {
    // Read as a method record that ends after the version, right in front of
    // the property.
    writer.push_short(
        BinaryFlags::MethodIsImpliedSetter |
        (this->_flags & (BinaryFlags::MemberIsOptional |
                         BinaryFlags::IsIosAppExtensionAvailable)));
    writer.push_byte(this->_introduced);
  }
  binary::MetaFileOffset offset = MemberMeta::save(writer);
  if (this->_encoding) {
    writer.push_pointer(this->_encoding);
  }
  if (this->_getter) {
    writer.push_pointer(this->_getter);
  }
  if (this->_setter) {
    writer.push_pointer(this->_setter);
  }
  return offset;
}

binary::MetaFileOffset binary::BaseClassMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = Meta::save(writer);
    writer.push_pointer(this->_instanceMethods);
    writer.push_pointer(this->_staticMethods);
    writer.push_pointer(this->_instanceProperties);
    writer.push_pointer(this->_staticProperties);
    writer.push_pointer(this->_protocols);
    writer.push_short(this->_initializersStartIndex);
    return offset;
}

binary::MetaFileOffset binary::InterfaceMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = BaseClassMeta::save(writer);
    writer.push_pointer(this->_baseName);
    return offset;
}

binary::MetaFileOffset binary::ModuleMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = writer.push_byte(this->_flags);
    writer.push_pointer(this->_name);
    writer.push_pointer(this->_libraries);
    if (this->_flags & ModuleFlags::HasReexports) {
      writer.push_pointer(this->_reexports);
    }
    return offset;
}

binary::MetaFileOffset binary::LibraryMeta::save(BinaryWriter& writer)
{
    binary::MetaFileOffset offset = writer.push_byte(this->_flags);
    writer.push_pointer(this->_name);
    return offset;
}

binary::MetaFileOffset binary::TypeEncoding::save(binary::BinaryWriter& writer)
{
    return writer.push_byte(this->_type);
}

binary::MetaFileOffset binary::IdEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    writer.push_pointer(this->_protocols);
    return offset;
}

binary::MetaFileOffset binary::IncompleteArrayEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    this->_elementType->save(writer);
    return offset;
}

binary::MetaFileOffset binary::ConstantArrayEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    writer.push_int(this->_size);
    this->_elementType->save(writer);
    return offset;
}

binary::MetaFileOffset binary::ExtVectorEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    writer.push_int(this->_size);
    this->_elementType->save(writer);
    return offset;
}

binary::MetaFileOffset binary::DeclarationReferenceEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    writer.push_pointer(this->_name);
    return offset;
}

binary::MetaFileOffset binary::InterfaceIndexReferenceEncoding::save(
    binary::BinaryWriter& writer) {
  binary::MetaFileOffset offset = TypeEncoding::save(writer);
  // push_short only fixes the width; push_number masks each byte, so the full
  // uint16 range round-trips regardless of the signed parameter type.
  writer.push_short((int16_t)this->_index);
  return offset;
}

binary::MetaFileOffset binary::InterfaceDeclarationReferenceEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = DeclarationReferenceEncoding::save(writer);
    writer.push_pointer(this->_protocols);
    return offset;
}

binary::MetaFileOffset binary::PointerEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    this->_target->save(writer);
    return offset;
}

binary::MetaFileOffset binary::BlockEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    writer.push_byte(this->_encodingsCount);
    for (int i = 0; i < this->_encodingsCount; i++) {
        this->_encodings[i]->save(writer);
    }
    return offset;
}

binary::MetaFileOffset binary::FunctionEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    writer.push_byte(this->_encodingsCount);
    for (int i = 0; i < this->_encodingsCount; i++) {
        this->_encodings[i]->save(writer);
    }
    return offset;
}

binary::MetaFileOffset binary::AnonymousRecordEncoding::save(binary::BinaryWriter& writer)
{
    binary::MetaFileOffset offset = TypeEncoding::save(writer);
    writer.push_byte(this->_fieldsCount);
    for (int i = 0; i < this->_fieldsCount; i++) {
        writer.push_pointer(this->_fieldNames[i]);
    }
    for (int i = 0; i < this->_fieldsCount; i++) {
        this->_fieldEncodings[i]->save(writer);
    }
    return offset;
}
