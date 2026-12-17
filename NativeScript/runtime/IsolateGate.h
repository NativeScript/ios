#ifndef IsolateGate_h
#define IsolateGate_h

#include <atomic>
#include <cstdint>

namespace tns {

// Decides whether a thread outside an isolate may wait for or hold its Locker.
// A pin taken before Close() defers Isolate::Dispose until it is released.
// Once the teardown has closed the gate, no wrapper can be reached from JS any
// more and pins are refused.
//
// A gate also tells, without the Locker, whether the teardown has begun, which
// happens well before the gate closes.
//
// The closed flag and the pin count share one atomic word, so a pin and
// Close() always fall in one order: either the pin sees the flag, or
// RetireIfUnpinned(), which runs after Close(), sees the pin.
//
// Gates are never freed or reused: ObjC blocks that live as long as the process
// hold IsolateWrappers, which may ask a gate long after its isolate is gone.
// A gate's address therefore also identifies its isolate, unlike the isolate's
// own. Each takes a cache line of its own, or threads pinning different
// isolates would contend for it.
class alignas(128) IsolateGate {
 public:
  explicit IsolateGate(int id) : id_(id) {}
  IsolateGate(const IsolateGate&) = delete;
  IsolateGate& operator=(const IsolateGate&) = delete;

  // The gate of an isolate whose Caches are gone. Always closed.
  static IsolateGate* Closed() {
    static IsolateGate* gate = [] {
      auto* closed = new IsolateGate(-1);
      closed->BeginTeardown();
      closed->Close();
      return closed;
    }();
    return gate;
  }

  // Never reused, unlike the isolate's address.
  int Id() const { return id_; }

  bool TryPin() {
    // Without this check, threads that keep asking a closed gate could keep it
    // looking pinned below.
    if (IsClosed()) {
      return false;
    }
    if ((state_.fetch_add(kPin, std::memory_order_acquire) & kClosed) != 0) {
      state_.fetch_sub(kPin, std::memory_order_relaxed);
      return false;
    }
    return true;
  }

  // Release, so the disposal that RetireIfUnpinned() allows happens after
  // everything done under the pin.
  void Unpin() { state_.fetch_sub(kPin, std::memory_order_release); }

  // Pins are still given: wrappers stay reachable until Close().
  void BeginTeardown() {
    state_.fetch_or(kTearingDown, std::memory_order_acq_rel);
  }

  bool IsTearingDown() const {
    return (state_.load(std::memory_order_acquire) & kTearingDown) != 0;
  }

  // Called by the teardown while it holds the isolate's Locker, after the last
  // walk that reads wrappers through JS objects.
  void Close() { state_.fetch_or(kClosed, std::memory_order_acq_rel); }

  bool IsClosed() const {
    return (state_.load(std::memory_order_acquire) & kClosed) != 0;
  }

  // Whether the isolate of this closed gate may be disposed. A pin being
  // refused at this moment can make it false; ask again later.
  bool RetireIfUnpinned() const {
    return state_.load(std::memory_order_acquire) < kPin;
  }

 private:
  static constexpr uint32_t kTearingDown = 1;
  static constexpr uint32_t kClosed = 2;
  // The bits from here up count the pins.
  static constexpr uint32_t kPin = 4;

  std::atomic<uint32_t> state_{0};
  const int id_;
};

}  // namespace tns

#endif /* IsolateGate_h */
