#include "StdioForwarder.h"
#include <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <os/log.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include "Helpers.h"
#include "Runtime.h"
#include "RuntimeConfig.h"

namespace tns {

namespace {

// The CLI tells these entries apart from JS console output by this subsystem.
constexpr const char* kStdioSubsystem = "org.nativescript.stdio";

// A longer line goes out in parts instead of growing the buffer without limit.
constexpr size_t kMaxBufferedLineBytes = 64 * 1024;

// Where to cut a full buffer so that the cut doesn't split a UTF-8 character:
// before the last character, whose bytes may not all have arrived yet.
size_t Utf8SafeCut(std::string_view text) {
  size_t cut = text.size() - 1;
  while (cut > 0 && text.size() - cut < 4 &&
         (static_cast<unsigned char>(text[cut]) & 0xC0) == 0x80) {
    cut--;
  }
  return cut;
}

void Forward(int fd, const char* category, dispatch_queue_t queue) {
  int fds[2];
  if (pipe(fds) != 0) {
    return;
  }
  if (dup2(fds[1], fd) < 0) {
    close(fds[0]);
    close(fds[1]);
    return;
  }
  close(fds[1]);

  int readEnd = fds[0];
  os_log_t log = os_log_create(kStdioSubsystem, category);
  auto pending = std::make_shared<std::string>();
  dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, readEnd, 0, queue);
  // The handler's reference to the source keeps the source alive, with or
  // without ARC, until it is cancelled.
  dispatch_source_set_event_handler(source, ^{
    char buffer[4096];
    ssize_t count = read(readEnd, buffer, sizeof(buffer));
    if (count < 0 && (errno == EINTR || errno == EAGAIN)) {
      return;
    }
    if (count <= 0) {
      // The app replaced or closed the descriptor, so nothing can write to the
      // pipe again, and the source would otherwise fire without end.
      if (!pending->empty()) {
        TNS_WriteToOsLog(*pending, OS_LOG_TYPE_DEFAULT, "", log);
        pending->clear();
      }
      dispatch_source_cancel(source);
      return;
    }
    // os_log ends a string at a NUL byte, so a NUL would hide the rest of the
    // line.
    for (ssize_t i = 0; i < count; i++) {
      if (buffer[i] != '\0') {
        pending->push_back(buffer[i]);
      }
    }

    std::string_view text(*pending);
    size_t start = 0;
    size_t end;
    while ((end = text.find('\n', start)) != std::string_view::npos) {
      TNS_WriteToOsLog(text.substr(start, end - start), OS_LOG_TYPE_DEFAULT, "", log);
      start = end + 1;
    }
    pending->erase(0, start);

    if (pending->size() >= kMaxBufferedLineBytes) {
      size_t cut = Utf8SafeCut(*pending);
      TNS_WriteToOsLog(std::string_view(*pending).substr(0, cut), OS_LOG_TYPE_DEFAULT, "", log);
      pending->erase(0, cut);
    }
  });
  dispatch_source_set_cancel_handler(source, ^{
    close(readEnd);
  });
  dispatch_resume(source);
}

}  // namespace

void StartStdioForwarding() {
  static std::once_flag once;
  std::call_once(once, [] {
    if (!RuntimeConfig.IsDebug || RuntimeConfig.ApplicationPath.empty()) {
      return;
    }

    id value = Runtime::GetAppConfigValue("forwardStdio");
    if (value != (__bridge id)kCFBooleanTrue || !IsDevNull(STDOUT_FILENO)) {
      return;
    }

    // Decided once and from stdout, which is about to stop being /dev/null.
    LogFormat();

    // Otherwise stdout is fully buffered into a pipe, and print() only shows up
    // when the buffer fills.
    setvbuf(stdout, nullptr, _IOLBF, 0);

    // Serial, so that the chunks of a split line stay together.
    dispatch_queue_t queue =
        dispatch_queue_create("org.nativescript.stdio", DISPATCH_QUEUE_SERIAL);
    Forward(STDOUT_FILENO, "stdout", queue);
#if !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST
    // On the simulator and Mac Catalyst NSLog reaches the unified log as well,
    // so forwarding stderr there would print it twice. With
    // OS_ACTIVITY_DT_MODE set, os_log copies every entry to stderr, so
    // forwarding it would feed the forwarder's own output back into the pipe.
    if (IsDevNull(STDERR_FILENO) && getenv("OS_ACTIVITY_DT_MODE") == nullptr) {
      Forward(STDERR_FILENO, "stderr", queue);
    }
#endif
  });
}

}  // namespace tns
