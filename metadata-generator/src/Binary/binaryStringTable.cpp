#include "binaryStringTable.h"

#include <algorithm>
#include <cassert>

binary::MetaFileOffset binary::BinaryStringTable::add(
    const std::string& string) {
  auto [it, inserted] = this->_placeholders.try_emplace(
      string, -(MetaFileOffset)this->_strings.size() - 1);
  if (inserted) {
    this->_strings.push_back(&it->first);
  }
  return it->second;
}

void binary::BinaryStringTable::addReference(MetaFileOffset position) {
  this->_references.push_back(position);
}

void binary::BinaryStringTable::write(utils::MemoryStream& heap) {
  size_t count = this->_strings.size();

  // Sorted by their reversed text, the strings ending in s directly follow s.
  std::vector<size_t> order(count);
  for (size_t i = 0; i < count; i++) {
    order[i] = i;
  }
  std::sort(order.begin(), order.end(), [&](size_t left, size_t right) {
    const std::string& a = *this->_strings[left];
    const std::string& b = *this->_strings[right];
    return std::lexicographical_compare(a.rbegin(), a.rend(), b.rbegin(),
                                        b.rend());
  });

  auto endsWith = [&](size_t index, const std::string& suffix) {
    const std::string& string = *this->_strings[index];
    return string.size() >= suffix.size() &&
           string.compare(string.size() - suffix.size(), suffix.size(),
                          suffix) == 0;
  };

  // The string each one is stored in: itself, or one that ends in it.
  std::vector<size_t> containers(count);
  for (size_t i = count; i-- > 0;) {
    size_t index = order[i];
    const std::string& string = *this->_strings[index];
    containers[index] = index;
    size_t bestDistance = SIZE_MAX;
    for (size_t j = i + 1; j < count && endsWith(order[j], string); j++) {
      size_t candidate = order[j];
      if (containers[candidate] != candidate) {
        continue;
      }
      // Strings are numbered in order of use, so the closest number is the one
      // most likely to share a page with this string's other neighbours.
      size_t distance =
          candidate > index ? candidate - index : index - candidate;
      if (distance < bestDistance) {
        bestDistance = distance;
        containers[index] = candidate;
      }
    }
  }

  this->_offsets.assign(count, 0);
  heap.set_position(heap.size());
  for (size_t i = 0; i < count; i++) {
    if (containers[i] != i) {
      continue;
    }
    this->_offsets[i] = (MetaFileOffset)heap.position();
    for (char c : *this->_strings[i]) {
      heap.push_byte((uint8_t)c);
    }
    heap.push_byte('\0');
  }
  for (size_t i = 0; i < count; i++) {
    size_t container = containers[i];
    this->_offsets[i] = this->_offsets[container] +
                        (MetaFileOffset)(this->_strings[container]->size() -
                                         this->_strings[i]->size());
  }

  for (MetaFileOffset position : this->_references) {
    auto bytes = heap.begin() + position;
    uint32_t value = 0;
    for (size_t i = 0; i < sizeof(MetaFileOffset); i++) {
      value |= (uint32_t)bytes[i] << (8 * i);
    }
    value = (uint32_t)this->resolve((MetaFileOffset)value);
    for (size_t i = 0; i < sizeof(MetaFileOffset); i++) {
      bytes[i] = (uint8_t)(value >> (8 * i));
    }
  }
}

binary::MetaFileOffset binary::BinaryStringTable::resolve(
    MetaFileOffset placeholder) const {
  assert(isPlaceholder(placeholder));
  return this->_offsets[-(placeholder + 1)];
}
