#ifndef ExternalMemory_h
#define ExternalMemory_h

#include <CoreFoundation/CoreFoundation.h>

#include <cstddef>
#include <memory>

#include "v8-external-memory-accounter.h"
#include "v8.h"

namespace tns {

class BaseDataWrapper;
class Caches;
class ObjCDataWrapper;

// Native bytes a wrapper keeps alive, reported to V8 so the collector weighs
// them when scheduling collections. The wrapper owns it, so the bytes are
// returned whenever the wrapper is deleted, from whichever path deletes it.
//
// Releasing is safe from any thread and after the isolate is gone: it pins
// the isolate's gate instead of taking its Locker (the decrease is a single
// atomic in V8 and never collects), and once the gate is closed the isolate
// is being disposed and the bytes are dropped with it.
class ExternalMemoryCharge {
 public:
  ExternalMemoryCharge(v8::Isolate* isolate, int gateId)
      : isolate_(isolate), gateId_(gateId) {}
  ~ExternalMemoryCharge();
  ExternalMemoryCharge(const ExternalMemoryCharge&) = delete;
  ExternalMemoryCharge& operator=(const ExternalMemoryCharge&) = delete;

  size_t Bytes() const { return bytes_; }
  v8::Isolate* Isolate() const { return isolate_; }

  // Isolate thread only: an increase can run a collection before returning.
  void Set(size_t bytes);

 private:
  v8::Isolate* isolate_;
  int gateId_;
  size_t bytes_ = 0;
  v8::ExternalMemoryAccounter accounter_;
};

namespace ExternalMemory {

// Replaces the bytes `wrapper` reports for `isolate`; 0 drops the charge.
// Isolate thread only. A wrapper charged for another isolate keeps its charge.
void SetSize(v8::Isolate* isolate, BaseDataWrapper* wrapper, size_t bytes);

// Charges an estimate of the native footprint of the ObjC or CF object that
// `value` wraps, unless it already carries a charge or its class has no
// estimator. Only call it for objects JS plausibly holds the last reference
// to: collecting the wrapper of an object that native code also retains frees
// nothing, so charging it only buys collections that cannot pay off.
void ChargeEstimatedSize(v8::Isolate* isolate, v8::Local<v8::Value> value);

// Objects that reached JS at +0 (a block or override argument, an instance
// method's return) whose class has an estimator. Native code still holds such
// an object while the call that handed it over runs, and lets go once that
// call returns or its autorelease pool drains. Each candidate is checked
// exactly once after that point, from the runtime thread's run loop, and
// charged if no retain other than JS's own is left; one native still holds
// then is never charged, even after native lets go. Worker threads drain no
// autorelease pool per run loop pass, so on a worker only objects their native
// caller releases outright can qualify.
//
// Records the object of a wrapper just registered in Instances as such a
// candidate. Does nothing for classes without an estimator or once the
// bounded list is full. Isolate locked and entered, on any thread.
void RecordSoleOwnerCandidate(
    v8::Isolate* isolate, Caches* cache, ObjCDataWrapper* wrapper,
    const std::shared_ptr<v8::Persistent<v8::Value>>& handle);

// The kCFRunLoopBeforeWaiting observer that checks the candidates, ordered
// after every other observer. Creates the isolate's candidate list, so call it
// from Runtime::Init on the runtime's thread; the caller adds it to that
// thread's run loop and invalidates it before Caches::Remove destroys the list.
CFRunLoopObserverRef CreateSoleOwnerObserver(v8::Isolate* isolate);

// Forwards the system's memory pressure events to every live isolate.
// Process-wide and idempotent.
void StartMemoryPressureMonitoring();

}  // namespace ExternalMemory

}  // namespace tns

#endif /* ExternalMemory_h */
