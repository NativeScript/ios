#include "Tasks.h"

namespace tns {

void Tasks::Register(std::function<void()> task) {
    tasks_.push_back(task);
}

bool Tasks::Empty() {
    return tasks_.empty();
}

void Tasks::Drain() {
    // Each task leaves the queue before it runs: it may register more tasks,
    // and UIApplicationMain never returns.
    while (!tasks_.empty()) {
        std::function<void()> task = std::move(tasks_.front());
        tasks_.erase(tasks_.begin());
        task();
    }
}

void Tasks::ClearTasks() {
    tasks_.clear();
}

std::vector<std::function<void()>> Tasks::tasks_;

}
