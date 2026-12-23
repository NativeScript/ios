#include "InlineFunctions.h"

#include <unordered_map>

#include "BuiltinLoader.h"
#include "Caches.h"
#include "Helpers.h"

using namespace v8;

namespace tns {

namespace {

// The entries of js/inline-functions.js that stand in for C functions.
constexpr const char* kCFunctions[] = {"CGPointMake", "CGRectMake",
                                       "CGSizeMake", "UIEdgeInsetsMake",
                                       "NSMakeRange"};

struct InlineFunctionsState {
  std::unordered_map<std::string, Global<v8::Function>> functions;
};

bool IsCFunction(const std::string& name) {
  for (const char* candidate : kCFunctions) {
    if (name == candidate) {
      return true;
    }
  }
  return false;
}

}  // namespace

void InlineFunctions::Init(Local<Context> context) {
  Isolate* isolate = v8::Isolate::GetCurrent();

  Local<Value> result;
  if (!BuiltinLoader::RunBuiltin(context, BuiltinId::kInlineFunctions)
           .ToLocal(&result)) {
    tns::Assert(false, isolate);
  }

  // Held from here on: the globals are writable, and app code runs next.
  InlineFunctionsState* state = Caches::StateFor<InlineFunctionsState>(isolate);
  tns::Assert(state != nullptr, isolate);
  for (const char* name : kCFunctions) {
    Local<Value> value;
    bool success = context->Global()
                       ->Get(context, tns::ToV8String(isolate, name))
                       .ToLocal(&value);
    tns::Assert(success && value->IsFunction(), isolate);
    state->functions[name].Reset(isolate, value.As<v8::Function>());
  }
}

Local<v8::Function> InlineFunctions::GetCFunction(Isolate* isolate,
                                                  const std::string& name) {
  InlineFunctionsState* state =
      Caches::ExistingStateFor<InlineFunctionsState>(isolate);
  if (state == nullptr) {
    return Local<v8::Function>();
  }
  auto it = state->functions.find(name);
  return it != state->functions.end() ? it->second.Get(isolate)
                                      : Local<v8::Function>();
}

bool InlineFunctions::IsGlobalFunction(const std::string& name) {
  return IsCFunction(name) || name == "__decorate" || name == "__param" ||
         name == "ObjCClass" || name == "ObjCMethod" || name == "ObjC" ||
         name == "ObjCParam" || name == "__tsEnum";
}

}  // namespace tns
