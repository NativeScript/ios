var nsInspector = require("ns:inspector");
var provided = nsInspector.provide("NsInspectorWorkerDomain");
var handled = nsInspector.handle("NsInspectorWorkerDomain.ping", function () { return {}; });
nsInspector.emit("NsInspectorWorkerDomain.event", {});
var result = {
    enabled: nsInspector.isEnabled("NsInspectorWorkerDomain"),
    sessions: nsInspector.sessions().length,
    stack: typeof nsInspector.captureStackTrace(),
    clock: typeof nsInspector.monotonicTime(),
};
handled.dispose();
provided.dispose();
postMessage(result);
