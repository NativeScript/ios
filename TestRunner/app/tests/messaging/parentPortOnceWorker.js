var parentPort = require("node:worker_threads").parentPort;
var count = 0;
function listener(value) {
    if (value === "end") {
        return;
    }
    count++;
    parentPort.postMessage(count);
}
parentPort.on("message", listener);
parentPort.once("message", listener);
parentPort.on("message", function (value) {
    if (value === "end") {
        parentPort.postMessage("end");
    }
});
