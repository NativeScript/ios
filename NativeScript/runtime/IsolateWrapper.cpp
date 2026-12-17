//
//  IsolateWrapper.cpp
//  NativeScript
//
//  Created by Eduardo Speroni on 8/4/23.
//  Copyright © 2023 Progress. All rights reserved.
//

#include "IsolateWrapper.h"

#include <dispatch/dispatch.h>

#include <cstdint>
#include <mutex>

#include "NativeScriptPlatform.h"
#include "Runtime.h"
#include "UnfairLock.h"
#include "robin_hood.h"

namespace tns {

bool IsolateWrapper::IsValid() const {
  if (!Runtime::IsAlive(isolate_)) {
    return false;
  }
  // Read in place: a thread that may read the slot at all cannot race
  // Caches::Remove, so copying the shared_ptr would keep nothing alive.
  void* slot = isolate_->GetData(tns::Constants::CACHES_ISOLATE_SLOT);
  if (slot == nullptr) {
    return false;
  }
  const Caches* cache = static_cast<std::shared_ptr<Caches>*>(slot)->get();
  return !cache->IsTearingDown() && cache->getGateId() == gateId_;
}

bool IsolateWrapper::IsAlive() const { return Runtime::IsAlive(isolate_); }

namespace {

// Runs the teardown from the loop entry, or from the entry's destructor when
// the loop drops it unrun.
struct HandedOffTeardown {
  explicit HandedOffTeardown(std::function<void()> teardown)
      : teardown_(std::move(teardown)) {}
  ~HandedOffTeardown() { Run(); }
  void Run() {
    std::function<void()> teardown = std::move(teardown_);
    teardown_ = nullptr;
    if (teardown) {
      teardown();
    }
  }

 private:
  std::function<void()> teardown_;
};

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
  std::shared_ptr<EventLoop> loop =
      NativeScriptPlatform::Instance()->LookupEventLoop(isolate_);
  auto pending = std::make_shared<HandedOffTeardown>(std::move(teardown));
  if (loop == nullptr || !loop->PostInternal([pending]() { pending->Run(); })) {
    // A stopped loop can still have an active wrapper walk. Finish from a
    // thread holding no isolate lock, so it may wait for that walk safely.
    dispatch_async_f(
        HandedOffTeardownQueue(),
        new std::shared_ptr<HandedOffTeardown>(pending), [](void* context) {
          std::unique_ptr<std::shared_ptr<HandedOffTeardown>> entry(
              static_cast<std::shared_ptr<HandedOffTeardown>*>(context));
          runHandedOffTeardownInline = true;
          (*entry)->Run();
          runHandedOffTeardownInline = false;
        });
  }
  // The loop may already have run the teardown, which frees this wrapper.
  return true;
}

namespace IsolateGates {

namespace {

struct Gate {
  uint32_t pins = 0;
  bool closed = false;
};

// Trivially destructible, so exit() leaves it usable.
static UnfairMutex gatesMutex;

// Never destroyed: exit() runs static destructors while other threads may
// still be pinning.
robin_hood::unordered_map<int, Gate>& Gates() {
  static auto* gates = new robin_hood::unordered_map<int, Gate>();
  return *gates;
}

}  // namespace

void Open(int id) {
  std::lock_guard<UnfairMutex> lock(gatesMutex);
  Gates()[id] = Gate();
}

bool TryPin(int id) {
  std::lock_guard<UnfairMutex> lock(gatesMutex);
  auto it = Gates().find(id);
  if (it == Gates().end() || it->second.closed) {
    return false;
  }
  it->second.pins++;
  return true;
}

void Unpin(int id) {
  std::lock_guard<UnfairMutex> lock(gatesMutex);
  auto it = Gates().find(id);
  if (it != Gates().end()) {
    it->second.pins--;
  }
}

void Close(int id) {
  std::lock_guard<UnfairMutex> lock(gatesMutex);
  auto it = Gates().find(id);
  if (it != Gates().end()) {
    it->second.closed = true;
  }
}

bool IsClosed(int id) {
  std::lock_guard<UnfairMutex> lock(gatesMutex);
  auto it = Gates().find(id);
  return it == Gates().end() || it->second.closed;
}

bool RetireIfUnpinned(int id) {
  std::lock_guard<UnfairMutex> lock(gatesMutex);
  auto it = Gates().find(id);
  if (it == Gates().end()) {
    return true;
  }
  if (it->second.pins > 0) {
    return false;
  }
  Gates().erase(it);
  return true;
}

}  // namespace IsolateGates
}
