#pragma once

#include <memory>
#include <vector>

#include "Meta/MetaEntities.h"
#include "Utils/memoryStream.h"
#include "binaryHashtable.h"
#include "binaryReader.h"
#include "binaryStringTable.h"
#include "binaryWriter.h"

using namespace std;

namespace binary {
/*
     * \class MetaFile
     * \brief Represents a binary meta file
     *
     * A binary meta file contains a global table and heap in which meta objects are contained in
     * binary format.
     */
class MetaFile {
private:
    // Table with all global symbols indexed by JS name (JS names are deduplicated)
    std::unique_ptr<BinaryHashtable> _globalTableSymbolsJs;
    // Tables with all global Objective-C protocols/interfaces indexed by native name (in dedicated
    // tables because it is allowed to have an interface and protocol with the same name)
    std::unique_ptr<BinaryHashtable> _globalTableSymbolsNativeProtocols;
    std::unique_ptr<BinaryHashtable> _globalTableSymbolsNativeInterfaces;

    std::vector<MetaFileOffset> _topLevelModules;
    std::map<std::string, uint16_t> _topLevelModuleIndices;
    // Class names referenced by InterfaceIndexReference encodings, in index
    // order, alongside the reverse map used to assign those indices.
    std::vector<MetaFileOffset> _classNames;
    std::map<std::string, uint16_t> _classNameIndices;
    // Serialized encoding lists keyed by their exact bytes. The bytes hold
    // absolute heap offsets but none that depend on where the list itself
    // lands, so identical lists are interchangeable.
    std::map<std::string, MetaFileOffset> _encodingLists;
    std::shared_ptr<utils::MemoryStream> _heap;
    std::shared_ptr<BinaryStringTable> _strings;

   public:
    /*
         * \brief Constructs a \c MetaFile with the given size
         * \param size The number of meta objects this file will contain
         */
    MetaFile(int size)
    {
        size = std::max(size, 100);
        this->_globalTableSymbolsJs = std::unique_ptr<BinaryHashtable>(new BinaryHashtable(size));
        this->_globalTableSymbolsNativeProtocols = std::unique_ptr<BinaryHashtable>(new BinaryHashtable(size/10));
        this->_globalTableSymbolsNativeInterfaces = std::unique_ptr<BinaryHashtable>(new BinaryHashtable(size/10));
        this->_heap = std::shared_ptr<utils::MemoryStream>(new utils::MemoryStream());
        this->_heap->push_byte(0); // mark heap
        this->_strings = std::make_shared<BinaryStringTable>();
    }
    MetaFile()
        : MetaFile(10)
    {
    }

    /*
         * \brief Returns the number of meta objects in this file.
         */
    unsigned int size();

    /// global table
    /*
         * \brief Adds an entry to the global table
         * \param jsName The jsName of the element
         * \param offset The offset in the heap
         */
    void registerInGlobalTables(const ::Meta::Meta& meta, MetaFileOffset offset);

    /*
         * \brief Returns the offset to which the specified jsName is mapped in the global table.
         * \param jsName The jsName of the element
         * \return The offset in the heap
         */
    MetaFileOffset getFromGlobalTable(const std::string& jsName);

    /// module table
    /*
     * \brief Adds a top level module in module table
     * \param moduleName The name of the module
     * \param offset The offset in the heap
     * \return Its index in the table
     */
    uint16_t registerInTopLevelModulesTable(const std::string& moduleName,
                                            MetaFileOffset offset);

    /*
     * \brief Looks up the index of a top level module in the module table.
     * \param moduleName The name of the module
     * \param index Receives the index
     * \return false if the module is not in the table
     */
    bool tryGetTopLevelModuleIndex(const std::string& moduleName,
                                   uint16_t& index);

    /// class name table
    /*
     * \brief Interns a class name and returns its index in the class name
     * table.
     * \param name The native class name
     * \param heapWriter Writer used to intern the name string in the heap
     * \param index Receives the assigned index
     * \return false if the table is full, in which case the caller must fall
     *         back to an encoding that carries a name pointer
     */
    bool internClassName(const std::string& name, BinaryWriter& heapWriter,
                         uint16_t& index);

    /// type encodings
    /*
     * \brief Looks up an already-written encoding list with identical bytes.
     * \return true and sets \c offset when one exists
     */
    bool tryGetEncodingList(const std::string& bytes, MetaFileOffset& offset);

    /*
     * \brief Records the offset an encoding list was written at, so identical
     *        lists can share it.
     */
    void recordEncodingList(const std::string& bytes, MetaFileOffset offset);

    /// heap
    /*
         * \brief Creates a \c BinaryWriter for this file heap
         */
    BinaryWriter heap_writer();
    /*
         * \brief Creates a \c BinaryReader for this file heap
         */
    BinaryReader heap_reader();

    /// I/O
    /*
         * \brief Writes this file to the filesystem with the specified name.
         * \param filename The filename of the output file
         */
    void save(string filename);
    /*
         * \brief Writes this file to a stream.
         * \param stream
         */
    void save(std::shared_ptr<utils::Stream> stream);
};
}
