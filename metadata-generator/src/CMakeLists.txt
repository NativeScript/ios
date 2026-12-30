set(GENERATOR_HEADERS
    Binary/binaryFormat.h
    Binary/binarySerializer.h
    Binary/binarySerializerPrivate.h
    Binary/binaryTypeEncodingSerializer.h
    HeadersParser/Parser.h
    Meta/CreationException.h
    Meta/DeclarationConverterVisitor.h
    Meta/Filters/HandleExceptionalMetasFilter.h
    Meta/Filters/HandleMethodsAndPropertiesWithSameNameFilter.h
    Meta/Filters/MergeCategoriesFilter.h
    Meta/Filters/RemoveDuplicateMembersFilter.h
    Meta/Filters/ResolveGlobalNamesCollisionsFilter.h
    Meta/InlineFunctionTable.h
    Meta/MetaEntities.h
    Meta/MetaFactory.h
    Meta/MetaVisitor.h
    Meta/NameRetrieverVisitor.h
    Meta/TypeEntities.h
    Meta/TypeFactory.h
    Meta/TypeVisitor.h
    Meta/Utils.h
    Meta/ValidateMetaTypeVisitor.h
    TypeScript/DefinitionWriter.h
    TypeScript/DocSetManager.h
    Utils/Noncopyable.h
    Utils/StringUtils.h
    Yaml/MetaYamlTraits.h
    Yaml/YamlSerializer.h
)

set(GENERATOR_SOURCES
    Binary/binarySerializer.cpp
    Binary/binaryTypeEncodingSerializer.cpp
    HeadersParser/Parser.cpp
    main.cpp
    Meta/DeclarationConverterVisitor.cpp
    Meta/Filters/HandleExceptionalMetasFilter.cpp
    Meta/Filters/HandleMethodsAndPropertiesWithSameNameFilter.cpp
    Meta/Filters/MergeCategoriesFilter.cpp
    Meta/Filters/RemoveDuplicateMembersFilter.cpp
    Meta/Filters/ResolveGlobalNamesCollisionsFilter.cpp
    Meta/InlineFunctionTable.cpp
    Meta/MetaEntities.cpp
    Meta/MetaFactory.cpp
    Meta/NameRetrieverVisitor.cpp
    Meta/TypeFactory.cpp
    Meta/Utils.cpp
    Meta/ValidateMetaTypeVisitor.cpp
    TypeScript/DefinitionWriter.cpp
    TypeScript/DocSetManager.cpp
)

include_directories(${CMAKE_CURRENT_SOURCE_DIR} ${LIBXML2_INCLUDE_DIR})

add_executable(objc-metadata-generator ${GENERATOR_HEADERS} ${GENERATOR_SOURCES})
target_link_libraries(objc-metadata-generator
    metagen_format
    ${LLVM_LINKER_FLAGS}
    ${LIBXML2_LIBRARIES}
)

set_target_properties(objc-metadata-generator PROPERTIES
    COMPILE_FLAGS "-fvisibility=hidden -Werror -Wall -Wextra -Wno-unused-parameter"
)

add_custom_command(TARGET objc-metadata-generator
                   POST_BUILD
                   COMMAND ${CMAKE_COMMAND} -E copy_directory ${LLVM_LIBDIR}/clang ${CMAKE_LIBRARY_OUTPUT_DIRECTORY}/clang)

install(TARGETS objc-metadata-generator
        RUNTIME DESTINATION bin)

install(DIRECTORY ${CMAKE_LIBRARY_OUTPUT_DIRECTORY}/clang DESTINATION bin/lib)

get_target_property(_target_sources objc-metadata-generator SOURCES)
foreach(child ${_target_sources})
    get_filename_component(child_directory ${child} DIRECTORY)
    string(REPLACE "/" "\\" groupName "${child_directory}")
    source_group("${groupName}" FILES ${child})
endforeach()
