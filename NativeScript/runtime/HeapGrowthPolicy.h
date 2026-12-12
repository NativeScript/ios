#ifndef HeapGrowthPolicy_h
#define HeapGrowthPolicy_h

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>

// The arithmetic behind the main isolate's near-heap-limit callback (see
// HeapGrowth.h). Self-contained, with no V8 or Foundation dependency, so tests
// can call it with synthetic memory readings.

namespace tns {
namespace heapgrowth {

struct MemoryReading {
  // The process's phys_footprint. The JS heap is already part of it.
  uint64_t footprintBytes = 0;
  // os_proc_available_memory(). Ignored when availableIsReported is false.
  uint64_t availableBytes = 0;
  // False where the OS does not report a per-process limit (simulator, Mac),
  // in which case the budget is the physical memory alone.
  bool availableIsReported = true;
  uint64_t physicalMemoryBytes = 0;
};

struct Policy {
  // Share of the process budget kept free for native memory.
  double reserveFraction = 0.25;
  // Upper bound for a raised limit; 0 for none.
  uint64_t ceilingBytes = 0;
};

// Each grant is at most this share of the current limit.
constexpr double kStepFraction = 0.25;
// A grant below this share of a step only buys a few more ineffective
// mark-compacts before V8 aborts the same way, so it is refused instead.
constexpr double kMinGrantOfStep = 0.25;

struct Decision {
  // Equal to the current limit when the callback refuses to grow.
  uint64_t newLimitBytes = 0;
  uint64_t budgetBytes = 0;
  // Budget left after the footprint and the reserve.
  uint64_t roomBytes = 0;
};

inline uint64_t SaturatingAdd(uint64_t a, uint64_t b) {
  return b > std::numeric_limits<uint64_t>::max() - a
             ? std::numeric_limits<uint64_t>::max()
             : a + b;
}

inline Decision NextHeapLimit(uint64_t currentLimitBytes,
                              const MemoryReading& memory,
                              const Policy& policy) {
  Decision decision;
  decision.newLimitBytes = currentLimitBytes;

  uint64_t budget = memory.physicalMemoryBytes;
  if (memory.availableIsReported) {
    uint64_t reported =
        SaturatingAdd(memory.footprintBytes, memory.availableBytes);
    budget = budget > 0 ? std::min(budget, reported) : reported;
  }
  decision.budgetBytes = budget;

  // NaN keeps everything in reserve.
  double reserveFraction =
      std::isnan(policy.reserveFraction)
          ? 1.0
          : std::min(std::max(policy.reserveFraction, 0.0), 1.0);
  uint64_t reserve =
      static_cast<uint64_t>(static_cast<double>(budget) * reserveFraction);
  uint64_t used = SaturatingAdd(memory.footprintBytes, reserve);
  uint64_t room = budget > used ? budget - used : 0;
  decision.roomBytes = room;

  uint64_t step = static_cast<uint64_t>(static_cast<double>(currentLimitBytes) *
                                        kStepFraction);
  uint64_t grant = std::min(step, room);
  if (grant == 0 || static_cast<double>(grant) <
                        static_cast<double>(step) * kMinGrantOfStep) {
    return decision;
  }

  if (policy.ceilingBytes > 0) {
    if (policy.ceilingBytes <= currentLimitBytes) {
      return decision;
    }
    grant = std::min(grant, policy.ceilingBytes - currentLimitBytes);
  }

  decision.newLimitBytes = currentLimitBytes + grant;
  return decision;
}

}  // namespace heapgrowth
}  // namespace tns

#endif /* HeapGrowthPolicy_h */
