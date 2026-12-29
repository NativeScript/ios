#include "metaFile.h"

#include <stdexcept>

#include "Utils/fileStream.h"

unsigned int binary::MetaFile::size()
{
    return this->_globalTableSymbolsJs->size();
}

void binary::MetaFile::registerInGlobalTables(const ::Meta::Meta& meta, binary::MetaFileOffset offset)
{
    this->_globalTableSymbolsJs->add(meta.jsName, offset);

    if (meta.type == ::Meta::MetaType::Protocol) {
      this->_globalTableSymbolsNativeProtocols->add(meta.name, offset);
      if (!meta.demangledName.empty()) {
        this->_globalTableSymbolsNativeProtocols->add(meta.demangledName,
                                                      offset);
      }
      return;
    }

    // The runtime searches this table only for names the JS table does not
    // have, so a row under the declaration's own JS name is never read.
    // Interfaces keep theirs: this is the table of native class names.
    auto addNativeName = [&](const std::string& name) {
      if (meta.type == ::Meta::MetaType::Interface || name != meta.jsName) {
        this->_globalTableSymbolsNativeInterfaces->add(name, offset);
      }
    };
    addNativeName(meta.name);
    if (!meta.demangledName.empty()) {
      addNativeName(meta.demangledName);
    }
}

binary::MetaFileOffset binary::MetaFile::getFromGlobalTable(const std::string& jsName)
{
    return this->_globalTableSymbolsJs->get(jsName);
}

uint16_t binary::MetaFile::registerInTopLevelModulesTable(
    const std::string& moduleName, binary::MetaFileOffset offset) {
  if (this->_topLevelModules.size() > UINT16_MAX) {
    throw std::length_error("Too many modules for a 16-bit module index.");
  }
  uint16_t index = (uint16_t)this->_topLevelModules.size();
  this->_topLevelModules.push_back(offset);
  this->_topLevelModuleIndices.emplace(moduleName, index);
  return index;
}

bool binary::MetaFile::tryGetTopLevelModuleIndex(const std::string& moduleName,
                                                 uint16_t& index) {
  auto it = this->_topLevelModuleIndices.find(moduleName);
  if (it == this->_topLevelModuleIndices.end()) {
    return false;
  }
  index = it->second;
  return true;
}

bool binary::MetaFile::internClassName(const std::string& name,
                                       binary::BinaryWriter& heapWriter,
                                       uint16_t& index) {
  auto it = this->_classNameIndices.find(name);
  if (it != this->_classNameIndices.end()) {
    index = it->second;
    return true;
  }

  // The index is serialized as uint16, so the table cannot grow past 2^16.
  if (this->_classNames.size() > UINT16_MAX) {
    return false;
  }

  index = (uint16_t)this->_classNames.size();
  this->_classNames.push_back(heapWriter.push_string(name));
  this->_classNameIndices.emplace(name, index);
  return true;
}

bool binary::MetaFile::tryGetEncodingList(const std::string& bytes,
                                          binary::MetaFileOffset& offset) {
  auto it = this->_encodingLists.find(bytes);
  if (it == this->_encodingLists.end()) {
    return false;
  }
  offset = it->second;
  return true;
}

void binary::MetaFile::recordEncodingList(const std::string& bytes,
                                          binary::MetaFileOffset offset) {
  this->_encodingLists.emplace(bytes, offset);
}

binary::BinaryWriter binary::MetaFile::heap_writer()
{
  return binary::BinaryWriter(this->_heap, this->_strings);
}

binary::BinaryReader binary::MetaFile::heap_reader()
{
    return binary::BinaryReader(this->_heap);
}

void binary::MetaFile::save(string filename)
{
    std::shared_ptr<utils::FileStream> fileStream = utils::FileStream::open(filename, ios::out | ios::binary | ios::trunc);
    this->save(fileStream);
    fileStream->close();
}

void binary::MetaFile::save(std::shared_ptr<utils::Stream> stream)
{
    // dump global table
    BinaryWriter globalTableStreamWriter = BinaryWriter(stream);
    BinaryWriter heapWriter = this->heap_writer();
    std::vector<binary::MetaFileOffset> jsOffsets = this->_globalTableSymbolsJs->serialize(heapWriter);
    globalTableStreamWriter.push_binaryArray(jsOffsets, /*shouldIntern*/ false);

    std::vector<binary::MetaFileOffset> nativeProtocolOffsets = this->_globalTableSymbolsNativeProtocols->serialize(heapWriter);
    globalTableStreamWriter.push_binaryArray(nativeProtocolOffsets,
                                             /*shouldIntern*/ false);

    std::vector<binary::MetaFileOffset> nativeInterfaceOffsets = this->_globalTableSymbolsNativeInterfaces->serialize(heapWriter);
    globalTableStreamWriter.push_binaryArray(nativeInterfaceOffsets,
                                             /*shouldIntern*/ false);

    globalTableStreamWriter.push_binaryArray(this->_topLevelModules,
                                             /*shouldIntern*/ false);

    // Must stay the last table before the heap: the runtime locates the heap by
    // walking these tables in order (MetaFile::heap in Metadata.h).
    this->_strings->write(*this->_heap);
    std::vector<MetaFileOffset> classNames;
    for (MetaFileOffset name : this->_classNames) {
      classNames.push_back(this->_strings->resolve(name));
    }
    globalTableStreamWriter.push_binaryArray(classNames,
                                             /*shouldIntern*/ false);

    // dump heap
    for (auto byteIter = this->_heap->begin(); byteIter != this->_heap->end(); ++byteIter) {
        stream->push_byte(*byteIter);
    }
}
