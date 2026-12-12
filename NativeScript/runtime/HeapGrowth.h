#ifndef HeapGrowth_h
#define HeapGrowth_h

namespace v8 {
class Isolate;
}

namespace tns {

class HeapGrowth {
 public:
  // Lets the isolate's old-generation limit grow past V8's fixed default while
  // the process has memory to spare, and fall back to the initial limit once
  // the heap shrinks. Configured by the app's `"ios": { "heapGrowth": ... }`:
  // true (the default), false, or { reserveFraction, maxOldGenerationSizeMb }.
  // Only for an isolate whose near-heap-limit callback no one else owns: V8
  // runs only the most recently added one. V8's inspector adds its own (an
  // OOM pause) while a debugger is enabled, which shadows this one until the
  // debugger is disabled.
  static void Install(v8::Isolate* isolate);
};

}  // namespace tns

#endif /* HeapGrowth_h */
