// A classic script on purpose: imports or top-level await would run part of
// the entry from run-loop callouts instead of the boot phase.
TNSAllocLog.autoreleaseInstance();
var aliveDuringEntry = TNSAllocLog.autoreleasedInstanceAlive();

// A timer callout only runs once the worker's run loop starts, after the boot
// phase has returned. A message handler is no substitute: messages queued
// during boot are dispatched before it ends.
setTimeout(function () {
    postMessage({
        aliveDuringEntry: aliveDuringEntry,
        aliveAfterBoot: TNSAllocLog.autoreleasedInstanceAlive()
    });
}, 0);
