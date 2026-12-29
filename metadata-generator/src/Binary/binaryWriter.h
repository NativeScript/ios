#pragma once

#include <map>
#include <string>

#include "Utils/stream.h"
#include "binaryOperation.h"
#include "binaryStringTable.h"
#include "binaryStructures.h"

namespace binary {
/*
     * \class BinaryWriter
     * \brief Writes primitive data types to a given stream.
     */
class BinaryWriter : public BinaryOperation {
private:
 std::shared_ptr<BinaryStringTable> strings;
 MetaFileOffset emptyArrayOffset = 0;

 MetaFileOffset push_number(long number, int bytesCount);

public:
 /*
  * \brief Constructs \c BinaryWriter for a given stream.
  * \param stream The stream to which data will be written
  * \param strings The table that receives the strings and their
  *        references. Without one, only placeholders of another writer's
  *        strings can be written, and they are left unresolved.
  */
 BinaryWriter(std::shared_ptr<utils::Stream> stream,
              std::shared_ptr<BinaryStringTable> strings = nullptr)
     : BinaryOperation(stream), strings(strings) {}

 /*
  * \brief Gets current stream position.
  */
 MetaFileOffset currentPosition() const { return this->_stream->position(); }

 /*
  * \brief Adds a string to the string table.
  * \return A placeholder, for \c push_pointer to write
  */
 MetaFileOffset push_string(const std::string& str);

 /*
  * \brief Writes a pointer.
  * \param offset
  */
 MetaFileOffset push_pointer(MetaFileOffset offset);

 /*
  * \brief Writes an array count.
  * \param count
  */
 MetaFileOffset push_arrayCount(MetaArrayCount count);

 /*
  * \brief Writes a binary array
  * A binary array is a collection of offsets
  * \param binaryArray
  * \param shouldIntern Whether an empty array may reuse a previously
  *        written one. Only safe where the array is reached by offset;
  *        pass \c false when writing a table that is located positionally.
  */
 MetaFileOffset push_binaryArray(std::vector<MetaFileOffset>& binaryArray,
                                 bool shouldIntern = true);

 /*
  * \brief Writes a 4 byte integer.
  * \param value
  */
 MetaFileOffset push_int(int32_t value);

 /*
  * \brief Writes an 8 byte integer.
  * \param value
  */
 MetaFileOffset push_long(int64_t value);

 /*
  * \brief Writes a 2 byte short.
  * \param value
  */
 MetaFileOffset push_short(int16_t value);

 /*
  * \brief Writes a single byte.
  * \param value
  */
 MetaFileOffset push_byte(uint8_t value);
};
}