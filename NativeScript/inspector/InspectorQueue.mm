#include "InspectorQueue.h"

#include <algorithm>
#include <iterator>
#include <map>
#include <set>

namespace v8_inspector {

namespace {
bool IsPrerequisite(const InspectorQueue::Item& item) {
  return item.kind == InspectorQueue::Item::Kind::kConnect || item.method == "Debugger.enable" ||
         item.method == "Debugger.setSkipAllPauses";
}

bool IsBarrier(const InspectorQueue::Item& item) {
  return item.kind == InspectorQueue::Item::Kind::kDisconnect || item.method == "Debugger.disable";
}
}  // namespace

InspectorQueue::InspectorQueue() : pushed_(dispatch_semaphore_create(0)) {}

InspectorQueue::~InspectorQueue() { dispatch_release(pushed_); }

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

InspectorQueue::Item InspectorQueue::Message(uint64_t connectionId, const std::string& method,
                                             std::string message) {
  return {connectionId, Item::Kind::kMessage, method, std::move(message), Interrupts(method)};
}

void InspectorQueue::Push(Item item) {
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
  std::lock_guard<std::mutex> lock(mutex_);

  // The index after each frontend's last command to take.
  std::map<uint64_t, size_t> ends;
  std::set<uint64_t> blocked;
  for (size_t i = 0; i < items_.size(); i++) {
    const Item& item = items_[i];
    if (IsBarrier(item)) {
      blocked.insert(item.connectionId);
    } else if (item.interrupting && blocked.count(item.connectionId) == 0) {
      ends[item.connectionId] = i + 1;
    }
  }

  size_t index = 0;
  for (auto it = items_.begin(); it != items_.end(); index++) {
    auto end = ends.find(it->connectionId);
    if (end != ends.end() && index < end->second && (it->interrupting || IsPrerequisite(*it))) {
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
