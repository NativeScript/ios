describe("ns:inspector", function () {
    var nsInspector = require("ns:inspector");
    var registered = [];

    function register(name, options) {
        var domain = nsInspector.registerDomain(name, options);
        registered.push(domain);
        return domain;
    }

    afterEach(function () {
        registered.forEach(function (domain) {
            domain.unregister();
        });
        registered = [];
    });

    it("exposes frozen exports", function () {
        expect(Object.isFrozen(nsInspector)).toBe(true);
    });

    // The export set is public API, declared in types/ns-inspector.d.ts and
    // docs/ns-builtin-modules.md; all three must change together.
    it("exposes exactly the declared surface", function () {
        expect(Object.keys(nsInspector).sort()).toEqual(
            ["ProtocolError", "captureStackTrace", "monotonicTime", "registerDomain", "wallTime"]);
    });

    it("is a singleton per realm", function () {
        expect(require("ns:inspector")).toBe(nsInspector);
    });

    it("validates the domain name and options", function () {
        expect(function () { nsInspector.registerDomain("lowercase"); }).toThrowError(TypeError);
        expect(function () { nsInspector.registerDomain("Two words"); }).toThrowError(TypeError);
        expect(function () { nsInspector.registerDomain("Valid", 5); }).toThrowError(TypeError);
        expect(function () { nsInspector.registerDomain("Valid", { enabled: true }); }).toThrowError(TypeError);
        expect(function () { nsInspector.registerDomain("Valid", { commands: 1 }); }).toThrowError(TypeError);
        expect(function () { nsInspector.registerDomain("Valid", { alwaysEnabled: "yes" }); }).toThrowError(TypeError);
    });

    it("refuses the domains the runtime implements", function () {
        ["Runtime", "Debugger", "Profiler", "HeapProfiler", "Target", "IO", "Tracing"].forEach(function (name) {
            expect(function () { nsInspector.registerDomain(name); }).toThrowError(/implemented by the runtime/);
        });
    });

    it("registers a domain again after it unregisters", function () {
        var domain = register("NsInspectorTestsOwner");
        expect(domain.name).toBe("NsInspectorTestsOwner");
        domain.unregister();
        expect(register("NsInspectorTestsOwner").name).toBe("NsInspectorTestsOwner");
    });

    it("is not enabled without a client, and emits nowhere", function () {
        var domain = register("NsInspectorTestsQuiet", { commands: {} });
        expect(domain.enabled).toBe(false);
        domain.emit("event", { a: 1 });
        domain.emit("event");
        expect(function () { domain.emit(5); }).toThrowError(TypeError);
        [null, 1, "x", [], function () {}].forEach(function (params) {
            expect(function () { domain.emit("event", params); }).toThrowError(TypeError);
        });
    });

    it("builds protocol errors with a code", function () {
        var error = new nsInspector.ProtocolError(-32602, "bad params");
        expect(error instanceof Error).toBe(true);
        expect(error.name).toBe("ProtocolError");
        expect(error.code).toBe(-32602);
        expect(error.message).toBe("bad params");
        expect(function () { return new nsInspector.ProtocolError("x", "y"); }).toThrowError(TypeError);
    });

    it("reads the clocks", function () {
        var first = nsInspector.monotonicTime();
        var second = nsInspector.monotonicTime();
        expect(typeof first).toBe("number");
        expect(second >= first).toBe(true);
        expect(Math.abs(nsInspector.wallTime() - Date.now() / 1000)).toBeLessThan(5);
    });

    it("captures the caller's stack when the inspector is available", function () {
        var trace = nsInspector.captureStackTrace();
        if (trace !== undefined) {
            expect(Array.isArray(trace.callFrames)).toBe(true);
            expect(trace.callFrames.length).toBeGreaterThan(0);
        }
    });

    it("is inert in a worker", function (done) {
        var worker = new Worker("./nsInspectorWorker.js");
        worker.onmessage = function (event) {
            expect(event.data).toEqual({ enabled: false, stack: "undefined", clock: "number" });
            worker.terminate();
            done();
        };
        worker.onerror = function (event) {
            expect(String(event.message)).toBe("<no worker error>");
            worker.terminate();
            done();
        };
    });
});
