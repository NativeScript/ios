// require() as the runtime-common CommonJS core implements it: module
// objects, require.resolve / require.main, formats and worker entry names.
describe("require() core", function () {
    var fixtures = __dirname + "/requireCore";

    it("resolves \"./\" to the requiring directory's package", function () {
        var pkg = require("./requireCore/pkgdir");
        expect(pkg.name).toBe("pkgdir index");
        expect(pkg.viaDot).toBe(pkg);
    });

    it("gives a module a fresh empty object as `this`", function () {
        var result = require("./requireCore/thisValue");
        expect(result.isGlobal).toBe(false);
        expect(typeof result.thisValue).toBe("object");
        expect(Object.keys(result.thisValue)).toEqual([]);
    });

    it("loads a .cjs file as CommonJS with its canonical path", function () {
        var result = require("./requireCore/plain.cjs");
        expect(result.kind).toBe("cjs");
        expect(result.filename).toBe(fixtures + "/plain.cjs");
        expect(result.dirname).toBe(fixtures);
        expect(result.moduleId).toBe(result.filename);
    });

    it("loads a JSON primitive", function () {
        expect(require("./requireCore/primitive.json")).toBe(42);
    });

    it("drops a module whose code threw, so the next require runs it again", function () {
        expect(function () { require("./requireCore/throwsOnce"); }).toThrowError(RangeError, "first load fails");
        expect(require("./requireCore/throwsOnce").loads).toBe(2);
    });

    it("reports a missing module with Node's code", function () {
        var error;
        try {
            require("./requireCore/missing");
        } catch (e) {
            error = e;
        }
        expect(error instanceof Error).toBe(true);
        expect(error.code).toBe("MODULE_NOT_FOUND");
        expect(error.message).toContain("Cannot find module './requireCore/missing'");
    });

    it("resolves without loading through require.resolve", function () {
        expect(require.resolve("./requireCore/plain.cjs")).toBe(fixtures + "/plain.cjs");
        expect(require.resolve("ns:module")).toBe("ns:module");
        expect(require.resolve.paths("ns:module")).toBe(null);
        expect(require.resolve.paths("./x")).toEqual([__dirname]);
    });

    it("names the app's CommonJS main entry require.main, with id \".\"", function () {
        expect(require.main).toBeDefined();
        expect(require.main.id).toBe(".");
        expect(require.main.filename.endsWith("/app/index.js")).toBe(true);
        expect(module.require).toBe(require);
    });

    it("throws ERR_WORKER_PATH from the Worker constructor for a bare entry name", function () {
        var error;
        try {
            new Worker("EvalWorker.js");
        } catch (e) {
            error = e;
        }
        expect(error instanceof TypeError).toBe(true);
        expect(error.code).toBe("ERR_WORKER_PATH");
    });
});
