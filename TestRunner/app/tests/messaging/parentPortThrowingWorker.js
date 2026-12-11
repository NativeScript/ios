var parentPort = require("node:worker_threads").parentPort;
parentPort.on("message", function (value) {
    if (value !== "go") {
        parentPort.postMessage(value);
        return;
    }
    throw new TypeError("thrown by a parentPort listener");
});
