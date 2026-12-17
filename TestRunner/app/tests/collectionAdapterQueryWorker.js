// Hands a JS collection to native loops that keep reading it from background
// threads past this worker's termination.
onmessage = function (msg) {
    if (msg.data === "walked array") {
        var elements = [];
        for (var i = 0; i < 200; i++) {
            elements.push(i);
        }
        TNSTestNativeCallbacks.walkFromThreadsForMilliseconds(elements, 4, 400);
    } else if (msg.data === "copied array" || msg.data === "copied dictionary") {
        var values = msg.data === "copied array" ? [] : {};
        for (var k = 0; k < 2000; k++) {
            values[msg.data === "copied array" ? k : "key" + k] = k;
        }
        TNSTestNativeCallbacks.copyEntriesFromThreadsForMilliseconds(values, 4, 400);
    } else {
        var collection = msg.data === "array" ? [1, 2, 3] : { a: 1, b: 2, c: 3 };
        TNSTestNativeCallbacks.queryFromThreadsForMilliseconds(collection, 4, 400);
    }
    postMessage("querying");
};
