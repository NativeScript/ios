CFArrayRef CFArrayCreateWithString(CFStringRef string);

// Declared for the metadata generator but intentionally left undefined, so the
// symbol is listed in metadata yet absent at runtime.
void TNSFunctionMissingAtRuntime(void);

// Static inline, with a prototype apart from its definition like CG_INLINE
// functions, in a module the runtime has no wrappers for.
static inline int TNSStaticInlineAdd(int a, int b);
static inline int TNSStaticInlineAdd(int a, int b) { return a + b; }

// Whether the process holds executable memory carrying V8's VM tag (255).
// V8 maps executable memory only when its JIT is on.
bool TNSHasExecutableV8Memory(void);

// The runtime's heap-growth policy (runtime/HeapGrowthPolicy.h), in megabytes:
// the limit the main isolate's near-heap-limit callback would return.
double TNSHeapGrowthNextLimitMb(double currentLimitMb, double footprintMb,
                                double availableMb, bool availableIsReported,
                                double physicalMemoryMb, double reserveFraction,
                                double ceilingMb);
