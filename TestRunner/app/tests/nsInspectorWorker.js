var nsInspector = require("ns:inspector");
var domain = nsInspector.registerDomain("NsInspectorWorkerDomain", { commands: {} });
domain.emit("event", {});
postMessage({
    enabled: domain.enabled,
    stack: typeof nsInspector.captureStackTrace(),
    clock: typeof nsInspector.monotonicTime(),
});
