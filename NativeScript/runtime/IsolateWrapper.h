//
//  IsolateWrapper.h
//  NativeScript
//
//  Created by Eduardo Speroni on 2/23/23.
//  Copyright © 2023 Progress. All rights reserved.
//

#ifndef IsolateWrapper_h
#define IsolateWrapper_h

#include <functional>
#include <type_traits>

#include "Caches.h"
#include "Constants.h"
#include "IsolateGate.h"
#include "v8.h"

namespace tns {

// Lets threads waiting for a Locker this thread has just released take it, at
// most once every 50 us. The Locker's mutex favors the running thread: one that
// reads an adapter element by element locks it again before a woken waiter,
// often the isolate's own thread, gets to run, and can keep it out for as long
// as it reads.
void LetWaitersLock();

// Owns a pin for its scope. Declare it before the Locker it guards, so the
// Locker is released first. A thread that has entered the isolate takes no
// pin: an entered isolate stays in use, which already defers its disposal.
class IsolatePin {
 public:
  IsolatePin(IsolateGate* gate, bool entered)
      : gate_(gate),
        pinned_(!entered && gate->TryPin()),
        usable_(entered || pinned_) {}
  ~IsolatePin() {
    if (pinned_) {
      gate_->Unpin();
      LetWaitersLock();
    }
  }
  IsolatePin(const IsolatePin&) = delete;
  IsolatePin& operator=(const IsolatePin&) = delete;
  explicit operator bool() const { return usable_; }
  // Whether this thread has entered the isolate, and so took no pin. Such a
  // thread need not check IsAlive before taking the Locker: the isolate cannot
  // be disposed while it is entered here, and LockedCache, read under the
  // Locker, sees a teardown that has begun on any thread.
  bool Entered() const { return usable_ && !pinned_; }

 private:
  IsolateGate* gate_;
  bool pinned_;
  bool usable_;
};

// Kept trivially copyable: ObjC blocks that live as long as the process (the
// extended classes' synthesized methods) capture it by value.
class IsolateWrapper {
public:
    bool IsValid() const;
    // Whether the isolate's teardown has not begun. Unlike IsValid it reads no
    // isolate data slot, so it is safe to call without the Locker; call it
    // while pinned, and check IsValid again once the Locker is held.
    bool IsAlive() const { return !gate_->IsTearingDown(); }
    // For a thread holding the isolate's Locker, which Caches::Remove also
    // takes: the isolate's Caches, or nullptr once its teardown has begun or
    // when they belong to a later isolate at this address. Cheaper than
    // IsValid followed by GetCache.
    tns::Caches* LockedCache() const;
    inline std::shared_ptr<tns::Caches> GetCache() const {
        return tns::Caches::Get(isolate_);
    }
    inline v8::Isolate* Isolate() { return isolate_; }
    inline IsolateWrapper(v8::Isolate* isolate) {
        isolate_ = isolate;
        gate_ = tns::Caches::GateOf(isolate_);
    }
    // Hold the returned pin across any wait for the isolate's Locker from a
    // thread that is not already inside the isolate; an empty pin means the
    // isolate may already be disposed and must not be touched at all. The
    // isolate this thread has entered counts only when its gate matches too: it
    // may be a later one at this isolate's address.
    inline IsolatePin Pin() const {
      v8::Isolate* current = v8::Isolate::TryGetCurrent();
      return IsolatePin(gate_, current == isolate_ && BelongsTo(current));
    }
    // True once the teardown has finished with every wrapper reachable from
    // JS. Read it while pinned.
    inline bool IsTornDown() const { return gate_->IsClosed(); }
    // Compares gates, not addresses: a disposed isolate's address can be
    // reused by a later isolate. `isolate` must be alive.
    inline bool BelongsTo(v8::Isolate* isolate) const {
      return gate_->Id() != -1 && tns::Caches::GateOf(isolate) == gate_;
    }
    // For a teardown that needs this isolate's Locker and can be reached from
    // any thread. Only this isolate's runtime thread, or a thread already
    // holding its Locker, may wait for that Locker: any other thread may hold
    // another isolate's Locker that a thread inside this isolate is waiting
    // for, or be the main thread. From such a thread `teardown` is queued for
    // this isolate's loop, which runs the queued teardowns from one entry, and
    // true is returned; the caller must then return without touching anything
    // `teardown` frees, this wrapper included. `teardown` runs once: from the
    // loop, or when the loop drops the entry while shutting down. If the loop
    // refuses the post, a native queue runs it without holding any isolate
    // lock. False means the caller runs the teardown itself. The teardown must
    // call this first, and must pin and check IsTornDown() under the Locker
    // before touching handles.
    bool HandOffTeardown(std::function<void()> teardown) const;

   private:
    v8::Isolate* isolate_;
    IsolateGate* gate_;
};

static_assert(std::is_trivially_copyable_v<IsolateWrapper>);
}

#endif /* IsolateWrapper_h */
