#pragma once

#include <map>
#include <string>
#include <vector>

#include "Utils/memoryStream.h"
#include "binaryStructures.h"

namespace binary {
/*
 * \class BinaryStringTable
 * \brief Collects the strings of a heap and lays them out after its records.
 *
 * Strings are NUL-terminated, so one that ends another is stored inside it.
 * That is only known once every string has been seen: until then, a string is
 * represented by a negative placeholder.
 */
class BinaryStringTable {
 private:
  std::map<std::string, MetaFileOffset> _placeholders;
  std::vector<const std::string*> _strings;
  std::vector<MetaFileOffset> _references;
  std::vector<MetaFileOffset> _offsets;

 public:
  static bool isPlaceholder(MetaFileOffset offset) { return offset < 0; }

  MetaFileOffset add(const std::string& string);

  /*
   * \brief Records a heap position that holds a placeholder.
   */
  void addReference(MetaFileOffset position);

  /*
   * \brief Appends the strings to \c heap and resolves its placeholders.
   */
  void write(utils::MemoryStream& heap);

  /*
   * \brief The heap offset behind a placeholder. Valid after \c write.
   */
  MetaFileOffset resolve(MetaFileOffset placeholder) const;
};
}  // namespace binary
