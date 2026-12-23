#ifndef InlineFunctions_h
#define InlineFunctions_h

#include "Common.h"

namespace tns {

class InlineFunctions {
public:
    static void Init(v8::Local<v8::Context> context);
    static bool IsGlobalFunction(const std::string& name);
    // The runtime's implementation of a C inline function (CGRectMake, ...),
    // which has no symbol to load. Empty for any other name.
    static v8::Local<v8::Function> GetCFunction(v8::Isolate* isolate, const std::string& name);
};

}

#endif /* InlineFunctions_h */
