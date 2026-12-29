#include "binaryWriter.h"

binary::MetaFileOffset binary::BinaryWriter::push_number(long number, int bytesCount)
{
    binary::MetaFileOffset offset = this->_stream->position();

    // Shift the value, not a 32-bit mask: `255 << pad` overflows int once pad
    // reaches 24, so anything past the fourth byte came out as zero.
    uint64_t bits = (uint64_t)number;
    for (int i = 0; i < bytesCount; i++) {
      uint8_t current = (uint8_t)((bits >> (8 * i)) & 0xFF);
      this->_stream->push_byte(current);
    }

    return offset;
}

binary::MetaFileOffset binary::BinaryWriter::push_string(
    const std::string& str) {
  return this->strings->add(str);
}

binary::MetaFileOffset binary::BinaryWriter::push_pointer(MetaFileOffset offset)
{
  if (this->strings && BinaryStringTable::isPlaceholder(offset)) {
    this->strings->addReference(this->currentPosition());
  }
  return this->push_number(offset, sizeof(MetaFileOffset));
}

binary::MetaFileOffset binary::BinaryWriter::push_arrayCount(MetaArrayCount count)
{
    return this->push_number(count, sizeof(MetaArrayCount));
}

binary::MetaFileOffset binary::BinaryWriter::push_binaryArray(
    const std::vector<binary::MetaFileOffset>& binaryArray, bool shouldIntern) {
  if (shouldIntern) {
    auto it = this->uniqueArrays.find(binaryArray);
    if (it != this->uniqueArrays.end()) {
      return it->second;
    }
  }

  binary::MetaFileOffset offset =
      this->push_arrayCount((binary::MetaArrayCount)binaryArray.size());
  for (binary::MetaFileOffset element : binaryArray) {
    this->push_pointer(element);
  }

  if (shouldIntern) {
    this->uniqueArrays.emplace(binaryArray, offset);
  }
  return offset;
}

binary::MetaFileOffset binary::BinaryWriter::push_nameList(
    const std::vector<binary::MetaFileOffset>& names) {
  auto [it, inserted] =
      this->uniqueNameLists.try_emplace(names, this->currentPosition());
  if (inserted) {
    for (binary::MetaFileOffset name : names) {
      this->push_pointer(name);
    }
  }
  return it->second;
}

binary::MetaFileOffset binary::BinaryWriter::push_int(int32_t value)
{
    return this->push_number(value, 4);
}

binary::MetaFileOffset binary::BinaryWriter::push_varint(uint64_t value) {
  binary::MetaFileOffset offset = this->currentPosition();
  while (value > 0x7f) {
    this->push_byte((uint8_t)(value & 0x7f) | 0x80);
    value >>= 7;
  }
  this->push_byte((uint8_t)value);
  return offset;
}

binary::MetaFileOffset binary::BinaryWriter::push_signedVarint(int64_t value) {
  return this->push_varint(((uint64_t)value << 1) ^ (uint64_t)(value >> 63));
}

binary::MetaFileOffset binary::BinaryWriter::push_short(int16_t value)
{
    return this->push_number(value, 2);
}

binary::MetaFileOffset binary::BinaryWriter::push_byte(uint8_t value)
{
    binary::MetaFileOffset offset = this->_stream->position();
    this->_stream->push_byte(value);
    return offset;
}
