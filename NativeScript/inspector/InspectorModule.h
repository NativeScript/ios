#ifndef InspectorModule_h
#define InspectorModule_h

#include "include/v8.h"

namespace v8_inspector {

// The natives of the ns:inspector builtin module (runtime/js/ns-inspector.js).
// Built in every isolate; `available` is false where no frontend can attach:
// release builds and workers.
v8::MaybeLocal<v8::Object> NsInspectorBinding(v8::Local<v8::Context> context);

}  // namespace v8_inspector

#endif /* InspectorModule_h */
