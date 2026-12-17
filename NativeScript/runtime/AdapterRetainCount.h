#ifndef AdapterRetainCount_h
#define AdapterRetainCount_h

#include <atomic>
#include <cstdint>

namespace tns {

// The retain count of a collection adapter, kept outside the ObjC runtime so
// that the claim on its JS object can take a reference without a weak slot.
// TryRetain() may race the last Release() and fails once that has happened. The
// caller must know the adapter is not freed: a claim is freed by its adapter's
// -dealloc, so whoever may read the claim may call it.
class AdapterRetainCount {
 public:
  void Retain() { extra_.fetch_add(1, std::memory_order_relaxed); }

  bool TryRetain() {
    int64_t extra = extra_.load(std::memory_order_relaxed);
    while (extra >= 0) {
      if (extra_.compare_exchange_weak(extra, extra + 1, std::memory_order_relaxed)) {
        return true;
      }
    }
    return false;
  }

  // True for the last release, after which the caller deallocates.
  bool Release() {
    if (extra_.fetch_sub(1, std::memory_order_release) != 0) {
      return false;
    }
    // -dealloc happens after every other owner's use of the adapter.
    (void)extra_.load(std::memory_order_acquire);
    // Far enough below zero that code retaining and releasing the adapter
    // during -dealloc, which may be deferred to another thread, neither revives
    // it nor releases it for the last time again.
    extra_.store(INT64_MIN / 2, std::memory_order_relaxed);
    return true;
  }

  bool IsDeallocating() const { return extra_.load(std::memory_order_relaxed) < 0; }

  uint64_t Count() const {
    int64_t extra = extra_.load(std::memory_order_relaxed);
    return extra < 0 ? 0 : extra + 1;
  }

 private:
  // References beyond the first; negative once the last one is released.
  std::atomic<int64_t> extra_{0};
};

}  // namespace tns

// Makes the AdapterRetainCount instance variable `count` the retain count of
// the class being implemented. The ObjC runtime calls the last two for weak
// references: to form one, and to load one. NSObject.h declares both as
// unavailable, which only bars calling them, but the compiler also warns about
// implementing them.
// clang-format off
#define TNS_IMPLEMENT_RETAIN_COUNT(count)                               \
  - (id)retain {                                                        \
    count.Retain();                                                     \
    return self;                                                        \
  }                                                                     \
  - (oneway void)release {                                              \
    if (count.Release()) {                                              \
      [self dealloc];                                                   \
    }                                                                   \
  }                                                                     \
  - (NSUInteger)retainCount {                                           \
    return count.Count();                                               \
  }                                                                     \
  _Pragma("clang diagnostic push")                                      \
  _Pragma("clang diagnostic ignored \"-Wdeprecated-implementations\"")  \
  - (BOOL)allowsWeakReference {                                         \
    return !count.IsDeallocating();                                     \
  }                                                                     \
  - (BOOL)retainWeakReference {                                         \
    return count.TryRetain();                                           \
  }                                                                     \
  _Pragma("clang diagnostic pop")
// clang-format on

#endif /* AdapterRetainCount_h */
