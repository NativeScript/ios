#include "runtime/HeapGrowthPolicy.h"

static const double kBytesPerMegabyte = 1024.0 * 1024.0;

static uint64_t ToBytes(double megabytes) {
  return static_cast<uint64_t>(megabytes * kBytesPerMegabyte);
}

extern "C" double TNSHeapGrowthNextLimitMb(double currentLimitMb, double footprintMb,
                                           double availableMb, bool availableIsReported,
                                           double physicalMemoryMb, double reserveFraction,
                                           double ceilingMb) {
  tns::heapgrowth::MemoryReading memory;
  memory.footprintBytes = ToBytes(footprintMb);
  memory.availableBytes = ToBytes(availableMb);
  memory.availableIsReported = availableIsReported;
  memory.physicalMemoryBytes = ToBytes(physicalMemoryMb);

  tns::heapgrowth::Policy policy;
  policy.reserveFraction = reserveFraction;
  policy.ceilingBytes = ToBytes(ceilingMb);

  tns::heapgrowth::Decision decision =
      tns::heapgrowth::NextHeapLimit(ToBytes(currentLimitMb), memory, policy);
  return static_cast<double>(decision.newLimitBytes) / kBytesPerMegabyte;
}
