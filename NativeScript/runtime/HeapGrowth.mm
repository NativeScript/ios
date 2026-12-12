#include "HeapGrowth.h"

#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <mach/mach.h>
#include <os/proc.h>

#include <algorithm>
#include <cmath>

#include "HeapGrowthPolicy.h"
#include "Helpers.h"
#include "Runtime.h"

using namespace v8;

namespace tns {

namespace {

constexpr double kBytesPerMegabyte = 1024.0 * 1024.0;

// Once the live old generation drops below this share of the initial limit,
// V8 puts the initial limit back.
constexpr double kRestoreInitialLimitThreshold = 0.5;

struct Settings {
  bool enabled = true;
  heapgrowth::Policy policy;
  uint64_t physicalMemoryBytes = 0;
  bool availableIsReported = true;
};

bool IsBoolean(id value) {
  return [value isKindOfClass:[NSNumber class]] &&
         CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

bool IsFiniteNumber(id value) {
  return [value isKindOfClass:[NSNumber class]] && !IsBoolean(value) &&
         std::isfinite([value doubleValue]);
}

// Bad values are logged and replaced by their defaults: a typo in the app
// config must not take away the growth that keeps the app alive.
Settings ReadSettings() {
  Settings settings;

  NSProcessInfo* processInfo = [NSProcessInfo processInfo];
  settings.physicalMemoryBytes = processInfo.physicalMemory;
#if TARGET_OS_SIMULATOR || TARGET_OS_MACCATALYST
  // os_proc_available_memory() is always 0 here, and physicalMemory is the
  // host's.
  settings.availableIsReported = false;
#else
  // An iPad app running on a Mac reads 0 as well.
  settings.availableIsReported = !processInfo.iOSAppOnMac;
#endif

  id iosConfig = Runtime::GetAppConfigValue("ios");
  id value = [iosConfig isKindOfClass:[NSDictionary class]] ? iosConfig[@"heapGrowth"] : nil;
  if (value == nil || value == [NSNull null]) {
    return settings;
  }
  if (IsBoolean(value)) {
    settings.enabled = [value boolValue];
    return settings;
  }
  if (![value isKindOfClass:[NSDictionary class]]) {
    Log("NativeScript: \"ios.heapGrowth\" must be a boolean or an object; using the default.");
    return settings;
  }

  NSDictionary* options = value;
  id reserveFraction = options[@"reserveFraction"];
  if (reserveFraction != nil) {
    if (IsFiniteNumber(reserveFraction) && [reserveFraction doubleValue] >= 0 &&
        [reserveFraction doubleValue] < 1) {
      settings.policy.reserveFraction = [reserveFraction doubleValue];
    } else {
      Log("NativeScript: \"ios.heapGrowth.reserveFraction\" must be a number from 0 up to (not "
          "including) 1; using %.2f.",
          settings.policy.reserveFraction);
    }
  }

  id ceilingMb = options[@"maxOldGenerationSizeMb"];
  if (ceilingMb != nil) {
    double bytes = IsFiniteNumber(ceilingMb) ? [ceilingMb doubleValue] * kBytesPerMegabyte : -1;
    // Converting 2^64 or more to uint64_t is undefined.
    if (bytes >= 0 && bytes < 0x1p64) {
      // Zero means no ceiling, so a positive ceiling keeps at least one byte.
      settings.policy.ceilingBytes =
          bytes == 0 ? 0 : std::max<uint64_t>(1, static_cast<uint64_t>(bytes));
    } else {
      Log("NativeScript: \"ios.heapGrowth.maxOldGenerationSizeMb\" must be a non-negative "
          "number below 2^44; ignoring it.");
    }
  }

  return settings;
}

unsigned long long ToMegabytes(uint64_t bytes) {
  return static_cast<unsigned long long>(bytes / static_cast<uint64_t>(kBytesPerMegabyte));
}

// Runs inside a GC: no JS, no V8 heap allocation, nothing that takes a lock
// the mutator may hold. Syscalls, arithmetic and the C-string Log only.
size_t OnNearHeapLimit(void* data, size_t current_heap_limit, size_t initial_heap_limit) {
  const Settings* settings = static_cast<const Settings*>(data);

  task_vm_info_data_t info;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) !=
      KERN_SUCCESS) {
    Log("NativeScript: JS heap limit stays at %llu MB: the process footprint is unavailable.",
        ToMegabytes(current_heap_limit));
    return current_heap_limit;
  }

  heapgrowth::MemoryReading memory;
  memory.footprintBytes = info.phys_footprint;
  memory.availableIsReported = settings->availableIsReported;
  if (settings->availableIsReported) {
    memory.availableBytes = os_proc_available_memory();
  }
  memory.physicalMemoryBytes = settings->physicalMemoryBytes;

  heapgrowth::Decision decision =
      heapgrowth::NextHeapLimit(current_heap_limit, memory, settings->policy);

  if (decision.newLimitBytes > current_heap_limit) {
    Log("NativeScript: JS heap limit raised from %llu MB to %llu MB (footprint %llu MB, budget "
        "%llu MB, room %llu MB).",
        ToMegabytes(current_heap_limit), ToMegabytes(decision.newLimitBytes),
        ToMegabytes(memory.footprintBytes), ToMegabytes(decision.budgetBytes),
        ToMegabytes(decision.roomBytes));
    return static_cast<size_t>(decision.newLimitBytes);
  }

  Log("NativeScript: JS heap limit stays at %llu MB (initial %llu MB, footprint %llu MB, budget "
      "%llu MB, room %llu MB).",
      ToMegabytes(current_heap_limit), ToMegabytes(initial_heap_limit),
      ToMegabytes(memory.footprintBytes), ToMegabytes(decision.budgetBytes),
      ToMegabytes(decision.roomBytes));
  return current_heap_limit;
}

}  // namespace

void HeapGrowth::Install(Isolate* isolate) {
  // Process-lifetime, so the registration never outlives its data.
  static const Settings settings = ReadSettings();
  if (!settings.enabled) {
    return;
  }
  isolate->AddNearHeapLimitCallback(OnNearHeapLimit, const_cast<Settings*>(&settings));
  isolate->AutomaticallyRestoreInitialHeapLimit(kRestoreInitialLimitThreshold);
}

}  // namespace tns
