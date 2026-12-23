#pragma once

#include <clang/AST/Decl.h>
#include <clang/Basic/Module.h>

#include <string>
#include <utility>
#include <vector>

namespace Meta {

class Meta;

// A static inline C function (CG_INLINE, NS_INLINE, UIKIT_STATIC_INLINE, ...)
// has no symbol for the runtime to load, so the runtime calls a wrapper
// compiled into it instead. Only the modules listed in
// InlineFunctionWrappers.cpp get wrappers: the runtime links them already, so
// a wrapper never pulls another framework into an app. Every other static
// inline function is left out of the metadata.
namespace InlineFunctionWrappers {

bool isWrappedModule(const clang::Module* module);

// The wrapper's C definition, guarded by the platforms the function is
// unavailable on.
std::string wrapperDefinition(const clang::FunctionDecl& function);

// The source file the runtime compiles: the wrappers of `metas`' functions
// and a table of them sorted by name.
std::string writeSource(
    const std::vector<std::pair<clang::Module*, std::vector<Meta*> > >&
        metasByModules);

}  // namespace InlineFunctionWrappers
}  // namespace Meta
