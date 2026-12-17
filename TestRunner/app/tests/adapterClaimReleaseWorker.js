// Keeps the parent's notifications until asked, then releases them on this
// worker's thread in the order they arrived.
var name = "adapter-claim-release";
var notifications = [];
var observer = NSNotificationCenter.defaultCenter.addObserverForNameObjectQueueUsingBlock(
    name, null, null, function (notification) { notifications.push(notification); });

// Sets the flag it is sent once the notifications are released.
onmessage = function (msg) {
    NSNotificationCenter.defaultCenter.removeObserver(observer);
    notifications.forEach(function (notification) {
        __releaseNativeCounterpart(notification);
    });
    notifications = [];
    Atomics.store(msg.data, 0, 1);
    postMessage("released");
};

postMessage("observing");
