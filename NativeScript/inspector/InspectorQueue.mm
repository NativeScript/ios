#include "InspectorQueue.h"

#include <algorithm>
#include <iterator>
#include <set>

namespace v8_inspector {

InspectorQueue::InspectorQueue() : pushed_(dispatch_semaphore_create(0)) {}

bool InspectorQueue::Interrupts(const std::string& method) {
  static constexpr const char* kMethods[] = {
      "Debugger.getPossibleBreakpoints", "Debugger.getScriptSource",
      "Debugger.getStackTrace",          "Debugger.pause",
      "Debugger.removeBreakpoint",       "Debugger.resume",
      "Debugger.setBreakpoint",          "Debugger.setBreakpointByUrl",
      "Debugger.setBreakpointsActive",
  };
  return std::any_of(std::begin(kMethods), std::end(kMethods),
                     [&](const char* name) { return method == name; });
}

bool InspectorQueue::IsBarrier(const std::string& method) {
  return method == "Debugger.enable" || method == "Debugger.disable";
}

InspectorQueue::Item InspectorQueue::Message(uint64_t connectionId, const std::string& method,
                                             std::string message) {
  return {connectionId,       Item::Kind::kMessage, method,
          std::move(message), Interrupts(method),   IsBarrier(method)};
}

void InspectorQueue::Push(Item item) {
  if (item.kind != Item::Kind::kMessage) {
    item.barrier = true;
  }
  {
    std::lock_guard<std::mutex> lock(mutex_);
    items_.push_back(std::move(item));
  }
  dispatch_semaphore_signal(pushed_);
}

bool InspectorQueue::Take(Item& item) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (items_.empty()) {
    return false;
  }
  item = std::move(items_.front());
  items_.pop_front();
  return true;
}

std::vector<InspectorQueue::Item> InspectorQueue::TakeInterrupting() {
  std::vector<Item> taken;
  std::set<uint64_t> blocked;
  std::lock_guard<std::mutex> lock(mutex_);
  for (auto it = items_.begin(); it != items_.end();) {
    if (it->barrier) {
      blocked.insert(it->connectionId);
    }
    if (it->interrupting && blocked.count(it->connectionId) == 0) {
      taken.push_back(std::move(*it));
      it = items_.erase(it);
    } else {
      ++it;
    }
  }
  return taken;
}

void InspectorQueue::Wait() {
  dispatch_semaphore_wait(pushed_, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_MSEC));
}

void InspectorQueue::Wake() { dispatch_semaphore_signal(pushed_); }

}  // namespace v8_inspector
