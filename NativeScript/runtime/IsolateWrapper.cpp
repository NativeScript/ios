//
//  IsolateWrapper.cpp
//  NativeScript
//
//  Created by Eduardo Speroni on 8/4/23.
//  Copyright © 2023 Progress. All rights reserved.
//

#include "IsolateWrapper.h"

#include <dispatch/dispatch.h>
#include <sched.h>
#include <time.h>

#include <cstdint>
#include <mutex>
#include <vector>

#include "NativeScriptPlatform.h"
#include "Runtime.h"
#include "UnfairLock.h"
#include "robin_hood.h"

namespace tns {

void LetWaitersLock() {
  static constexpr uint64_t kIntervalNs = 50'000;
  static thread_local uint64_t lastYield = 0;
  uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
  if (now - lastYield > kIntervalNs) {
    lastYield = now;
    sched_yield();
  }
}

bool IsolateWrapper::IsValid() const {
  return Runtime::IsAlive(isolate_) && LockedCache() != nullptr;
}

Caches* IsolateWrapper::LockedCache() const {
  // Read in place: a thread that may read the slot at all cannot race
  // Caches::Remove, so copying the shared_ptr would keep nothing alive.
  void* slot = isolate_->GetData(tns::Constants::CACHES_ISOLATE_SLOT);
  if (slot == nullptr) {
    return nullptr;
  }
  Caches* cache = static_cast<std::shared_ptr<Caches>*>(slot)->get();
  if (cache->IsTearingDown() || cache->Gate() != gate_) {
    return nullptr;
  }
  return cache;
}

bool IsolateWrapper::IsAlive() const { return Runtime::IsAlive(isolate_); }

namespace {

using Teardowns = std::vector<std::function<void()>>;

// Set by the native queue around a teardown it runs: the teardown calls
// HandOffTeardown again, which must then let it run inline.
thread_local bool runHandedOffTeardownInline = false;

// Serial, so teardowns refused by stopping loops wait for their Lockers one at
// a time instead of each parking a thread. Never released: exit() may still
// be handing teardowns off.
dispatch_queue_t HandedOffTeardownQueue() {
  static dispatch_queue_t queue = dispatch_queue_create(
      "org.nativescript.handed-off-teardown", DISPATCH_QUEUE_SERIAL);
  return queue;
}

// Handed-off teardowns by gate. An entry exists only while the drain that
// will take it is posted or about to be.
static UnfairMutex pendingTeardownsMutex;

// Never destroyed: exit() runs static destructors while other threads may still
// be handing teardowns off.
robin_hood::unordered_map<IsolateGate*, Teardowns>& PendingTeardowns() {
  static auto* pending =
      new robin_hood::unordered_map<IsolateGate*, Teardowns>();
  return *pending;
}

// True when `teardown` starts a batch, whose drain the caller must post.
bool QueueTeardown(IsolateGate* gate, std::function<void()> teardown) {
  std::lock_guard<UnfairMutex> lock(pendingTeardownsMutex);
  auto entry = PendingTeardowns().try_emplace(gate);
  entry.first->second.push_back(std::move(teardown));
  return entry.second;
}

Teardowns TakeTeardowns(IsolateGate* gate) {
  std::lock_guard<UnfairMutex> lock(pendingTeardownsMutex);
  Teardowns teardowns;
  auto it = PendingTeardowns().find(gate);
  if (it != PendingTeardowns().end()) {
    teardowns = std::move(it->second);
    PendingTeardowns().erase(it);
  }
  return teardowns;
}

// A stopped loop can still have an active wrapper walk. Finish from a thread
// holding no isolate lock, so it may wait for that walk safely.
void RunOnTeardownQueue(Teardowns teardowns) {
  dispatch_async_f(
      HandedOffTeardownQueue(), new Teardowns(std::move(teardowns)),
      [](void* context) {
        std::unique_ptr<Teardowns> teardowns(static_cast<Teardowns*>(context));
        for (std::function<void()>& teardown : *teardowns) {
          runHandedOffTeardownInline = true;
          teardown();
          runHandedOffTeardownInline = false;
        }
      });
}

// Runs a gate's batch from the loop entry, or from the entry's destructor when
// the loop drops it unrun.
class TeardownDrain {
 public:
  explicit TeardownDrain(IsolateGate* gate) : gate_(gate) {}
  ~TeardownDrain() { Run(); }
  void Run() {
    if (done_) {
      return;
    }
    done_ = true;
    for (std::function<void()>& teardown : TakeTeardowns(gate_)) {
      teardown();
    }
  }
  void Cancel() { done_ = true; }

 private:
  IsolateGate* gate_;
  bool done_ = false;
};

}  // namespace

bool IsolateWrapper::HandOffTeardown(std::function<void()> teardown) const {
  if (runHandedOffTeardownInline) {
    runHandedOffTeardownInline = false;
    return false;
  }
  if (v8::Isolate::TryGetCurrent() == isolate_) {
    return false;
  }
  // Only this thread's own runtime is read: a foreign isolate's runtime can be
  // freed while its isolate is pinned. A matching address that names a later
  // isolate is harmless, as the teardown's pin is then refused.
  Runtime* runtime = Runtime::GetCurrentRuntime();
  if (runtime != nullptr && runtime->GetIsolate() == isolate_ &&
      runtime->IsOnRuntimeThread()) {
    return false;
  }
  // Keeps the isolate from being disposed while it is examined here.
  IsolatePin pin = Pin();
  if (!pin || v8::Locker::IsLocked(isolate_)) {
    return false;
  }
  // Once queued, a drain already posted may run the teardown, which frees this
  // wrapper.
  v8::Isolate* isolate = isolate_;
  IsolateGate* gate = gate_;
  if (!QueueTeardown(gate, std::move(teardown))) {
    return true;
  }
  std::shared_ptr<EventLoop> loop =
      NativeScriptPlatform::Instance()->LookupEventLoop(isolate);
  auto drain = std::make_shared<TeardownDrain>(gate);
  if (loop == nullptr || !loop->PostInternal([drain]() { drain->Run(); })) {
    drain->Cancel();
    RunOnTeardownQueue(TakeTeardowns(gate));
  }
  return true;
}

}  // namespace tns
