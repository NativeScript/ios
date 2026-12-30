#include "ExternalMemory.h"

#include <CoreFoundation/CoreFoundation.h>
#include <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <algorithm>
#include <atomic>
#include <climits>
#include <unordered_map>
#include <vector>

#include "Caches.h"
#include "DataWrapper.h"
#include "EventLoop.h"
#include "Helpers.h"
#include "IsolateWrapper.h"
#include "NSDataAdapter.h"
#include "ObjectManager.h"
#include "Runtime.h"

using namespace v8;

namespace tns {

ExternalMemoryCharge::~ExternalMemoryCharge() {
  if (bytes_ == 0) {
    return;
  }
  // A closed gate means the isolate is being disposed, which drops its
  // external memory total with it.
  if (IsolateGates::TryPin(gateId_)) {
    accounter_.Decrease(isolate_, bytes_);
    IsolateGates::Unpin(gateId_);
  }
}

void ExternalMemoryCharge::Set(size_t bytes) {
  if (bytes > bytes_) {
    accounter_.Increase(isolate_, bytes - bytes_);
  } else if (bytes < bytes_) {
    accounter_.Decrease(isolate_, bytes_ - bytes);
  }
  bytes_ = bytes;
}

namespace ExternalMemory {

namespace {

// Values of Caches::ExternalSizeEstimators.
enum Estimator : uint8_t {
  kNone,
  kNSData,
  kUIImage,
  // Toll-free bridged CF instances all share one class, so the estimator is
  // picked per object from its CFTypeID.
  kCFType,
};

typedef CFTypeID (*TypeIDFn)(void);
typedef size_t (*SizeOfFn)(CFTypeRef);

// Resolved at runtime so the runtime does not link CoreGraphics or CoreVideo
// itself; apps that never load them simply get no estimate.
struct CFEstimators {
  TypeIDFn cgImageTypeID = nullptr;
  SizeOfFn cgImageBytesPerRow = nullptr;
  SizeOfFn cgImageHeight = nullptr;
  TypeIDFn pixelBufferTypeID = nullptr;
  SizeOfFn pixelBufferDataSize = nullptr;
};

const CFEstimators& GetCFEstimators() {
  static CFEstimators estimators = [] {
    CFEstimators e;
    e.cgImageTypeID = (TypeIDFn)dlsym(RTLD_DEFAULT, "CGImageGetTypeID");
    e.cgImageBytesPerRow = (SizeOfFn)dlsym(RTLD_DEFAULT, "CGImageGetBytesPerRow");
    e.cgImageHeight = (SizeOfFn)dlsym(RTLD_DEFAULT, "CGImageGetHeight");
    e.pixelBufferTypeID = (TypeIDFn)dlsym(RTLD_DEFAULT, "CVPixelBufferGetTypeID");
    e.pixelBufferDataSize = (SizeOfFn)dlsym(RTLD_DEFAULT, "CVPixelBufferGetDataSize");
    return e;
  }();
  return estimators;
}

size_t CGImageSize(CFTypeRef image) {
  const CFEstimators& e = GetCFEstimators();
  if (image == nullptr || e.cgImageBytesPerRow == nullptr || e.cgImageHeight == nullptr) {
    return 0;
  }
  return e.cgImageBytesPerRow(image) * e.cgImageHeight(image);
}

Estimator ResolveEstimator(Class klass) {
  // NSDataAdapter exposes bytes of a JS buffer that V8 already accounts for.
  if ([klass isSubclassOfClass:[NSDataAdapter class]]) {
    return kNone;
  }
  if ([klass isSubclassOfClass:[NSData class]]) {
    return kNSData;
  }
  static Class uiImageClass = objc_getClass("UIImage");
  if (uiImageClass != nil && [klass isSubclassOfClass:uiImageClass]) {
    return kUIImage;
  }
  static Class cfTypeClass = objc_getClass("__NSCFType");
  if (cfTypeClass != nil && klass == cfTypeClass) {
    return kCFType;
  }
  return kNone;
}

size_t Estimate(Estimator estimator, id obj) {
  switch (estimator) {
    case kNSData:
      return [(NSData*)obj length];
    case kUIImage: {
      // UIKit is not linked by the runtime, so its selectors are registered
      // rather than declared. A symbol image rasterizes on -CGImage, and one
      // backed by a CIImage has no bitmap until it is rendered (NULL here).
      static SEL isSymbolImage = sel_registerName("isSymbolImage");
      static SEL cgImage = sel_registerName("CGImage");
      if ([obj respondsToSelector:isSymbolImage] &&
          ((BOOL (*)(id, SEL))objc_msgSend)(obj, isSymbolImage)) {
        return 0;
      }
      return CGImageSize(((CFTypeRef (*)(id, SEL))objc_msgSend)(obj, cgImage));
    }
    case kCFType: {
      const CFEstimators& e = GetCFEstimators();
      CFTypeID type = CFGetTypeID((CFTypeRef)obj);
      if (e.cgImageTypeID != nullptr && type == e.cgImageTypeID()) {
        return CGImageSize((CFTypeRef)obj);
      }
      if (e.pixelBufferTypeID != nullptr && e.pixelBufferDataSize != nullptr &&
          type == e.pixelBufferTypeID()) {
        return e.pixelBufferDataSize((CFTypeRef)obj);
      }
      return 0;
    }
    case kNone:
      return 0;
  }
  return 0;
}

Estimator EstimatorFor(Caches* cache, Class klass) {
  auto& estimators = cache->ExternalSizeEstimators;
  auto it = estimators.find(klass);
  if (it != estimators.end()) {
    return static_cast<Estimator>(it->second);
  }
  Estimator estimator = ResolveEstimator(klass);
  estimators.emplace(klass, estimator);
  return estimator;
}

// Bounds the list between two checks. A burst beyond it goes uncharged.
constexpr size_t kMaxSoleOwnerCandidates = 4096;

// How long a candidate recorded off the runtime's thread waits before its
// check. Its native caller runs on that other thread and lets go on its own
// schedule, after the callback returns or once that thread's pool drains, so
// there is no point the runtime's thread could observe; a frame is long enough
// for both in practice.
constexpr double kForeignSettleMs = 16;

// How late a wake may fire for a candidate, so that callbacks arriving within
// this window of each other share one wake.
constexpr double kWakeCoalesceMs = 4;

// Guarded by the isolate's Locker, except nextDueMs, which the run loop
// observer reads before deciding whether to take the Locker at all.
struct SoleOwnerCandidates {
  struct Candidate {
    id object;
    Class klass;
    Estimator estimator;
    // The Instances entry of the wrapper's JS object. Collection or an
    // explicit release empties it, and holding it never keeps the object.
    std::shared_ptr<Persistent<Value>> handle;
    double dueMs;
  };

  Isolate* isolate = nullptr;
  std::vector<Candidate> list;
  // When the earliest candidate becomes checkable (EventLoop::NowMs units).
  std::atomic<double> nextDueMs{__builtin_inf()};
  // Fire time of the last wake posted for candidates recorded off the
  // runtime's thread. Another is posted for a candidate this one fires before,
  // or too long after.
  double wakeAtMs = -1;
  // ObjectManager::NativeRetainCountImp per class.
  std::unordered_map<Class, IMP> retainCountImps;
};

}  // namespace

void SetSize(Isolate* isolate, BaseDataWrapper* wrapper, size_t bytes) {
  ExternalMemoryCharge* charge = wrapper->ExternalCharge();
  if (charge == nullptr) {
    if (bytes == 0) {
      return;
    }
    auto created =
        std::make_unique<ExternalMemoryCharge>(isolate, Caches::Get(isolate)->getGateId());
    charge = created.get();
    wrapper->SetExternalCharge(std::move(created));
  } else if (charge->Isolate() != isolate) {
    return;
  }
  charge->Set(bytes);
}

void ChargeEstimatedSize(Isolate* isolate, Local<Value> value) {
  BaseDataWrapper* wrapper = tns::GetValue(isolate, value);
  if (wrapper == nullptr || wrapper->Type() != WrapperType::ObjCObject ||
      wrapper->ExternalCharge() != nullptr) {
    return;
  }
  ObjCDataWrapper* objcWrapper = static_cast<ObjCDataWrapper*>(wrapper);
  id obj = objcWrapper->Data();
  if (obj == nil) {
    return;
  }

  Caches* cache = Caches::Get(isolate).get();
  Estimator estimator = EstimatorFor(cache, objcWrapper->Klass());
  if (estimator == kNone) {
    return;
  }

  // Wrapping the object just recorded it as a +0 candidate; drop that entry
  // so owned objects do not use up the bounded list.
  if (SoleOwnerCandidates* candidates = Caches::ExistingStateFor<SoleOwnerCandidates>(isolate)) {
    if (!candidates->list.empty() && candidates->list.back().object == obj) {
      candidates->list.pop_back();
    }
  }

  SetSize(isolate, wrapper, Estimate(estimator, obj));
}

namespace {

// The checks only run when the runtime's run loop is about to sleep. A loop
// idling between foreign callbacks would never get there, so a no-op internal
// post makes it run one more pass no earlier than `dueMs`.
void EnsureWake(SoleOwnerCandidates& candidates, double dueMs, double now) {
  if (candidates.wakeAtMs >= dueMs && candidates.wakeAtMs <= dueMs + kWakeCoalesceMs) {
    return;
  }
  Runtime* runtime = Runtime::GetRuntime(candidates.isolate);
  std::shared_ptr<EventLoop> loop = runtime != nullptr ? runtime->GetEventLoop() : nullptr;
  if (loop == nullptr) {
    return;
  }
  candidates.wakeAtMs = dueMs + kWakeCoalesceMs;
  loop->PostInternalDelayed([] {}, std::max(0.0, candidates.wakeAtMs - now));
}

// Never a -retainCount JS implements: the check runs between JS turns.
NSUInteger NativeRetainCount(SoleOwnerCandidates& candidates, id obj) {
  Class cls = object_getClass(obj);
  auto found = candidates.retainCountImps.find(cls);
  if (found == candidates.retainCountImps.end()) {
    found = candidates.retainCountImps.emplace(cls, ObjectManager::NativeRetainCountImp(cls)).first;
  }
  IMP imp = found->second;
  return imp != nullptr ? ((NSUInteger (*)(id, SEL))imp)(obj, @selector(retainCount)) : 0;
}

// Charges the due candidates the wrapper alone still retains. Runtime's
// thread, isolate locked and entered, before teardown starts.
void ChargeSoleOwners(Isolate* isolate, SoleOwnerCandidates& candidates) {
  if (candidates.list.empty()) {
    return;
  }

  double now = EventLoop::NowMs();
  if (candidates.nextDueMs.load(std::memory_order_acquire) > now) {
    return;
  }
  // Charging below can collect, and finalizers can run code that records new
  // candidates, so the due ones leave the list before any is charged.
  auto firstWaiting =
      std::partition(candidates.list.begin(), candidates.list.end(),
                     [now](const SoleOwnerCandidates::Candidate& c) { return c.dueMs <= now; });
  std::vector<SoleOwnerCandidates::Candidate> due(std::make_move_iterator(candidates.list.begin()),
                                                  std::make_move_iterator(firstWaiting));
  candidates.list.erase(candidates.list.begin(), firstWaiting);
  double nextDueMs = __builtin_inf();
  for (const auto& c : candidates.list) {
    nextDueMs = std::min(nextDueMs, c.dueMs);
  }
  candidates.nextDueMs.store(nextDueMs, std::memory_order_release);
  if (nextDueMs != __builtin_inf()) {
    EnsureWake(candidates, nextDueMs, now);
  }

  for (SoleOwnerCandidates::Candidate& c : due) {
    if (isolate->IsExecutionTerminating()) {
      return;
    }
    if (c.handle->IsEmpty()) {
      continue;
    }
    // Keeps the object alive while charging: an increase can collect.
    HandleScope handleScope(isolate);
    Local<Value> value = c.handle->Get(isolate);
    BaseDataWrapper* wrapper = tns::GetValue(isolate, value);
    if (wrapper == nullptr || wrapper->Type() != WrapperType::ObjCObject ||
        wrapper->ExternalCharge() != nullptr) {
      continue;
    }
    ObjCDataWrapper* objcWrapper = static_cast<ObjCDataWrapper*>(wrapper);
    // A wrapper still attached to a live object owns its retain, so the object
    // can be read from here on.
    if (objcWrapper->Data() != c.object || objcWrapper->Klass() != c.klass) {
      continue;
    }
    // JS's retains are the wrapper's own plus one per interop.bufferFromData
    // buffer. Such a buffer's bytes are then weighed twice, by V8 and by this
    // charge, until it dies; V8 counting the buffer alone never brings the
    // collection that frees the wrapper. The buffer count is read before the
    // retain count, and a deleter racing on another thread drops its count
    // before its retain, so the race can only make the check miss. Anything
    // else holding a retain makes it miss too: another isolate's wrapper, or a
    // release a lifetime mode still has queued for a dead wrapper. Immortal
    // objects (constants, tagged pointers) report a count far above these.
    NSUInteger jsRetains = 1 + objcWrapper->BufferRetainCount();
    if (NativeRetainCount(candidates, c.object) != jsRetains) {
      continue;
    }
    SetSize(isolate, wrapper, Estimate(c.estimator, c.object));
  }
}

void SoleOwnerObserver(CFRunLoopObserverRef observer, CFRunLoopActivity activity, void* info) {
  SoleOwnerCandidates* candidates = static_cast<SoleOwnerCandidates*>(info);
  // nextDueMs is the one member readable without the Locker, so an idle turn
  // never contends for it.
  if (candidates->nextDueMs.load(std::memory_order_acquire) > EventLoop::NowMs()) {
    return;
  }
  Isolate* isolate = candidates->isolate;
  if (!Runtime::IsAlive(isolate)) {
    return;
  }
  std::shared_ptr<Caches> cache = Caches::Get(isolate);
  if (cache == nullptr || cache->IsTearingDown() || !cache->HasContext()) {
    return;
  }

  IsolatePin pin(cache->getGateId(), Isolate::TryGetCurrent() == isolate);
  if (!pin) {
    return;
  }
  v8::Locker locker(isolate);
  // ~Runtime begins teardown before it takes the Locker.
  if (cache->IsTearingDown()) {
    return;
  }
  Isolate::Scope isolateScope(isolate);
  HandleScope handleScope(isolate);
  Context::Scope contextScope(cache->GetContext());
  ChargeSoleOwners(isolate, *candidates);
}

}  // namespace

void RecordSoleOwnerCandidate(Isolate* isolate, Caches* cache, ObjCDataWrapper* wrapper,
                              const std::shared_ptr<Persistent<Value>>& handle) {
  Estimator estimator = EstimatorFor(cache, wrapper->Klass());
  if (estimator == kNone) {
    return;
  }
  SoleOwnerCandidates* candidates = Caches::ExistingStateFor<SoleOwnerCandidates>(isolate);
  if (candidates == nullptr || candidates->list.size() >= kMaxSoleOwnerCandidates) {
    return;
  }

  bool onRuntimeThread = OnRuntimeThreadOf(isolate);
  double now = onRuntimeThread ? 0 : EventLoop::NowMs();
  double dueMs = onRuntimeThread ? 0 : now + kForeignSettleMs;
  candidates->list.push_back({wrapper->Data(), wrapper->Klass(), estimator, handle, dueMs});
  if (dueMs < candidates->nextDueMs.load(std::memory_order_acquire)) {
    candidates->nextDueMs.store(dueMs, std::memory_order_release);
  }
  if (!onRuntimeThread) {
    EnsureWake(*candidates, dueMs, now);
  }
}

CFRunLoopObserverRef CreateSoleOwnerObserver(Isolate* isolate) {
  SoleOwnerCandidates* candidates = Caches::StateFor<SoleOwnerCandidates>(isolate);
  candidates->isolate = isolate;
  // UIKit's autorelease pool pop is ordered 0x7fffffff: by the time this runs
  // the main thread's pool for the turn has drained, so an object it held is
  // released before the check reads its retain count.
  CFRunLoopObserverContext context = {0, candidates, nullptr, nullptr, nullptr};
  return CFRunLoopObserverCreate(kCFAllocatorDefault, kCFRunLoopBeforeWaiting, /*repeats*/ true,
                                 /*order*/ LONG_MAX, SoleOwnerObserver, &context);
}

void StartMemoryPressureMonitoring() {
  static dispatch_source_t source;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
                                    DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN |
                                        DISPATCH_MEMORYPRESSURE_CRITICAL,
                                    dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_event_handler(source, ^{
      unsigned long status = dispatch_source_get_data(source);
      MemoryPressureLevel level = MemoryPressureLevel::kNone;
      if (status & DISPATCH_MEMORYPRESSURE_CRITICAL) {
        level = MemoryPressureLevel::kCritical;
      } else if (status & DISPATCH_MEMORYPRESSURE_WARN) {
        level = MemoryPressureLevel::kModerate;
      }
      Runtime::NotifyMemoryPressure(level);
    });
    dispatch_resume(source);
  });
}

}  // namespace ExternalMemory

}  // namespace tns
