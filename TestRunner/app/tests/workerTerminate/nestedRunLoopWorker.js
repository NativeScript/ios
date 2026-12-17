// From a timer, so the nested run sits inside the worker's own event loop
// rather than in its entry script: tells the parent, then spins a nested run
// of the thread's run loop that only a stop can cut short.
setTimeout(function () {
    postMessage("nesting");
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 10, false);
}, 0);
