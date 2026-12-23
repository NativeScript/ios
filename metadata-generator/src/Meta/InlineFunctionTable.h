#pragma once

#include <clang/AST/Decl.h>
#include <clang/Basic/Module.h>

#include <string>
#include <utility>
#include <vector>

namespace Meta {

class Meta;

// A static inline C function (CG_INLINE, NS_INLINE, UIKIT_STATIC_INLINE, ...)
// has no symbol for the runtime to load, so the runtime is built with a table
// of their addresses instead. Only the modules listed in
// InlineFunctionTable.cpp are covered: the runtime links them already, so
// compiling their functions into it never pulls another framework into an
// app. Every other static inline function is left out of the metadata.
namespace InlineFunctionTable {

bool coversModule(const clang::Module* module);

// The preprocessor condition excluding the platforms `function` is
// unavailable on, or empty.
std::string unavailableGuard(const clang::FunctionDecl& function);

// The source file the runtime compiles: a table of `metas`' static inline
// functions sorted by name.
std::string writeSource(
    const std::vector<std::pair<clang::Module*, std::vector<Meta*> > >&
        metasByModules);

}  // namespace InlineFunctionTable
}  // namespace Meta
