// require() of an ES module follows Node's populateCJSExportsFromESM cascade:
// an explicit 'module.exports' export wins, a namespace without a default or
// with its own __esModule passes through, and everything else is wrapped in a
// facade that adds __esModule while keeping the target's live bindings.
describe("require(esm) exports interop", function () {
    it("wraps a default-exporting module in an __esModule facade", function () {
        const mod = require("./esm/interop/default-live.mjs");
        expect(mod.__esModule).toBe(true);
        expect(mod.default).toBe(1);
    });

    it("keeps the facade's default binding live", function () {
        const mod = require("./esm/interop/default-live.mjs");
        const before = mod.default;
        mod.bump();
        expect(mod.default).toBe(before + 1);
    });

    it("returns the 'module.exports' export verbatim", function () {
        const mod = require("./esm/interop/module-exports.mjs");
        expect(typeof mod).toBe("function");
        expect(mod.marker).toBe("module.exports fixture");
        expect(mod(2, 3)).toBe(5);
    });

    it("passes the namespace through when the module declares __esModule", function () {
        const mod = require("./esm/interop/own-esmodule.mjs");
        expect(mod.__esModule).toBe("mine");
        expect(mod.default.tag).toBe("own-esmodule");
    });

    it("passes the namespace through when there is no default export", function () {
        const mod = require("./esm/interop/named-only.mjs");
        expect(mod.alpha).toBe("a");
        expect(mod.beta()).toBe("b");
        expect(mod.default).toBeUndefined();
        expect(mod.__esModule).toBeUndefined();
    });

    it("returns the same exports object for repeated requires", function () {
        const first = require("./esm/interop/identity.mjs");
        const second = require("./esm/interop/identity.mjs");
        expect(first).toBe(second);
        expect(first.__esModule).toBe(true);
    });

    it("re-exports the very same default the namespace holds", function (done) {
        const required = require("./esm/interop/agreement.mjs");
        import("~/tests/esm/interop/agreement.mjs").then(function (ns) {
            expect(required.default).toBe(ns.default);
            expect(required.named).toBe(ns.named);
            // The facade is a distinct namespace: only it carries __esModule.
            expect(required).not.toBe(ns);
            expect(ns.__esModule).toBeUndefined();
            done();
        }).catch(function (e) {
            expect("rejected: " + e).toBe("resolved");
            done();
        });
    });
});

// What import loads from a file that is not .mjs: a .js file is an ES module
// when it has module syntax (Node's detection) and CommonJS otherwise; any
// other extension is CommonJS. A CommonJS module runs through require() and
// its cache, and exports `default` and 'module.exports'.
describe("import of a file that is not .mjs", function () {
    var dir = "~/tests/esm/import-cjs/";

    function evaluations(name) {
        return (globalThis.__importCjsEvaluations || {})[name] || 0;
    }

    function fail(done) {
        return function (e) {
            expect("rejected: " + String((e && e.message) || e)).toBe("resolved");
            done();
        };
    }

    it("loads a .js file with module syntax as an ES module", function (done) {
        import(dir + "esm-syntax.js").then(function (ns) {
            expect(ns.kind).toBe("esm-js");
            expect(ns.default).toBe("esm-default");
            expect(ns.url).toBe("file:///app/tests/esm/import-cjs/esm-syntax.js");
            expect(ns.dirname).toBe("/app/tests/esm/import-cjs");
            expect(ns.hasFilename).toBe(false);
            done();
        }, fail(done));
    });

    it("loads a .js file whose only module syntax is top-level await as an ES module",
       function (done) {
        import(dir + "tla.js").then(function (ns) {
            expect(Object.keys(ns)).toEqual([]);
            expect(globalThis.__importTlaJs).toBe("tla-js");
            done();
        }, fail(done));
    });

    it("loads a CommonJS .js file through require(), sharing its cache", function (done) {
        import(dir + "cjs-shared.js").then(function (ns) {
            expect(Object.keys(ns).sort()).toEqual(["default", "module.exports"]);
            expect(ns.default).toBe(ns["module.exports"]);
            expect(ns.default.kind).toBe("cjs");
            expect(ns.default.filename).toMatch(/\/app\/tests\/esm\/import-cjs\/cjs-shared\.js$/);
            expect(require("./esm/import-cjs/cjs-shared.js")).toBe(ns.default);
            expect(evaluations("cjs-shared")).toBe(1);
            done();
        }, fail(done));
    });

    it("imports the exports a require() of the CommonJS file already made", function (done) {
        var required = require("./esm/import-cjs/cjs-required-first.js");
        import(dir + "cjs-required-first.js").then(function (ns) {
            expect(ns.default).toBe(required);
            expect(evaluations("cjs-required-first")).toBe(1);
            done();
        }, fail(done));
    });

    it("loads a .cjs file as CommonJS", function (done) {
        import(dir + "ext.cjs").then(function (ns) {
            expect(ns.default).toEqual({ kind: "cjs-ext", hasRequire: true });
            expect(ns["module.exports"]).toBe(ns.default);
            done();
        }, fail(done));
    });

    it("rejects with the value a CommonJS module throws", function (done) {
        import(dir + "cjs-throws.js").then(function () {
            expect("resolved").toBe("rejected");
            done();
        }, function (e) {
            expect(e).toBe(globalThis.__importCjsThrown);
            expect(e instanceof RangeError).toBe(true);
            done();
        });
    });

    it("settles a CommonJS file's import() of itself after it has run", function (done) {
        import(dir + "cjs-self.js").then(function (outer) {
            return globalThis.__importCjsSelf.then(function (inner) {
                expect(inner).toBe(outer);
                expect(inner.default.ran).toBe(true);
                done();
            });
        }).catch(fail(done));
    });

    it("settles an ES module's import() of itself after it has evaluated", function (done) {
        import(dir + "self-import.mjs").then(function (outer) {
            return globalThis.__importSelf.then(function (inner) {
                expect(inner).toBe(outer);
                expect(inner.value).toBe("self");
                done();
            });
        }).catch(fail(done));
    });

    it("settles an import() back through a cycle after the cycle has evaluated", function (done) {
        import(dir + "cycle-a.mjs").then(function (outer) {
            return globalThis.__importCycleBack.then(function (inner) {
                expect(inner).toBe(outer);
                expect(inner.a).toBe("A");
                done();
            });
        }).catch(fail(done));
    });
});

// A file module is one instance whichever of import and require() reaches it
// first, and require() of a module still evaluating further up the stack
// throws Node's ERR_REQUIRE_CYCLE_MODULE.
describe("ES module identity across import and require()", function () {
    function evaluations(name) {
        return (globalThis.__evaluationCounts || {})[name] || 0;
    }

    function fail(done) {
        return function (e) {
            expect("rejected: " + String((e && e.message) || e)).toBe("resolved");
            done();
        };
    }

    it("gives require() the module import() loaded", function (done) {
        import("~/tests/esm/evaluation/import-then-require.mjs").then(function (ns) {
            var required = require("./esm/evaluation/import-then-require.mjs");
            expect(required).toBe(ns);
            expect(required.token).toBe(ns.token);
            expect(evaluations("import-then-require")).toBe(1);
            done();
        }, fail(done));
    });

    it("gives import() the module require() loaded", function (done) {
        var required = require("./esm/evaluation/require-then-import.mjs");
        import("~/tests/esm/evaluation/require-then-import.mjs").then(function (ns) {
            expect(ns).toBe(required);
            expect(ns.token).toBe(required.token);
            expect(evaluations("require-then-import")).toBe(1);
            done();
        }, fail(done));
    });

    it("throws ERR_REQUIRE_CYCLE_MODULE for a require() of a module still evaluating",
       function (done) {
        import("~/tests/esm/evaluation/cycle-root.mjs").then(function (ns) {
            expect(ns.code).toBe("ERR_REQUIRE_CYCLE_MODULE");
            expect(ns.message).toContain("Cannot require() ES Module");
            expect(ns.message).toContain("in a cycle.");
            done();
        }, fail(done));
    });
});
