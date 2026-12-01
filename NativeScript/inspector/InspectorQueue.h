#ifndef InspectorQueue_h
#define InspectorQueue_h

#include <dispatch/dispatch.h>

#include <cstdint>
#include <deque>
#include <mutex>
#include <string>
#include <vector>

namespace v8_inspector {

// Frontend messages waiting for an isolate, in arrival order. Push from any
// thread; take only while holding the isolate's Locker, so that a pause loop
// on another thread (which holds it throughout) and the isolate's own drain
// never split a frontend's messages between them.
class InspectorQueue {
 public:
  struct Item {
    enum class Kind { kConnect, kDisconnect, kMessage };
    uint64_t connectionId;
    Kind kind;
    std::string method;
    std::string message;
    // See Interrupts and IsBarrier.
    bool interrupting = false;
    bool barrier = false;
  };

  InspectorQueue();

  // Whether a command runs no JS, so it may be dispatched from an interrupt
  // in the middle of the isolate's JS and ahead of the frontend's earlier
  // commands. Chromium's list (ShouldInterruptForMethod), without the domains
  // V8 does not implement and without Runtime.terminateExecution, which would
  // unwind the app's own frames.
  static bool Interrupts(const std::string& method);

  // Whether an interrupting command must stay behind this one: it creates or
  // destroys what the command acts on.
  static bool IsBarrier(const std::string& method);

  static Item Message(uint64_t connectionId, const std::string& method,
                      std::string message);

  void Push(Item item);

  // Takes the oldest item. Returns false when there is none.
  bool Take(Item& item);

  // Takes the interrupting commands that no barrier of their frontend
  // precedes.
  std::vector<Item> TakeInterrupting();

  // Waits briefly for a Push.
  void Wait();

  // Ends a Wait in progress.
  void Wake();

 private:
  std::mutex mutex_;
  std::deque<Item> items_;
  dispatch_semaphore_t pushed_;
};

}  // namespace v8_inspector

#endif /* InspectorQueue_h */
