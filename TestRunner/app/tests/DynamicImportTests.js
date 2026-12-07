// What import() settles with, per importer kind and specifier shape. Each row
// is "ok:<what the namespace exposes>" or "rejected:<error class>:<message>",
// with the app root, the test server origin and blob URLs written as <app>,
// <origin> and <blob>. Rows run in order and share one module registry, so a
// later row can see what an earlier one loaded. Code built by `new Function`
// or an indirect eval imports with the referrer of the script that built it,
// here this file in tests/.
describe("import() resolution table", function () {
    var nsModule = require("ns:module");
    var dir = "~/tests/esm/import-pin/";
    var appRoot = __dirname.slice(0, __dirname.length - "/tests".length);

    function hostOrigin() {
        try {
            var reportUrl = NSProcessInfo.processInfo.environment.objectForKey("REPORT_BASEURL");
            return reportUrl ? new URL(String(reportUrl)).origin : null;
        } catch (e) {
            return null;
        }
    }
    var origin = hostOrigin();
    var blobUrl = null;

    function normalize(text) {
        var out = String(text).split(appRoot).join("<app>");
        if (origin) {
            out = out.split(origin).join("<origin>");
        }
        if (blobUrl) {
            out = out.split(blobUrl).join("<blob>");
        }
        return out;
    }

    function exposed(ns) {
        if (ns === null || typeof ns !== "object") {
            return "non-object:" + typeof ns;
        }
        if ("name" in ns) {
            return String(ns.name);
        }
        if ("query" in ns) {
            return "query=" + ns.query;
        }
        if ("default" in ns && ns.default && typeof ns.default === "object" && "name" in ns.default) {
            return "default.name=" + ns.default.name;
        }
        // ns:module's member list differs between Debug and Release.
        if ("createRequire" in ns) {
            return "createRequire=" + typeof ns.createRequire;
        }
        return "keys=" + Object.keys(ns).sort().slice(0, 3).join(",");
    }

    function describeError(e) {
        var cls = e && e.constructor && e.constructor.name ? e.constructor.name : typeof e;
        var message = e && typeof e.message === "string" ? e.message : String(e);
        return cls + ":" + normalize(message);
    }

    function outcome(promise) {
        return Promise.resolve(promise).then(function (ns) {
            return "ok:" + exposed(ns);
        }, function (e) {
            return "rejected:" + describeError(e);
        });
    }

    var importers = {
        esm: function (spec) {
            return import(dir + "importer.mjs").then(function (m) { return m.load(spec); });
        },
        esmEval: function (spec) {
            return import(dir + "importer.mjs").then(function (m) { return m.evalLoad(spec); });
        },
        cjs: function (spec) {
            return require("./esm/import-pin/importer-cjs.js").load(spec);
        },
        newFunction: new Function("spec", "return import(spec);"),
        indirectEval: function (spec) {
            globalThis.__importPinSpec = spec;
            return (0, eval)("import(globalThis.__importPinSpec)");
        },
        http: function (spec) {
            return import(origin + "/esm/resolve/import-pin/importer.mjs").then(function (m) {
                return m.load(spec);
            });
        },
        // A static import: `spec` names the importing fixture, whose `dep`
        // re-exports what it imports.
        esmStatic: function (fixture) {
            return import(dir + fixture).then(function (m) { return m.dep; });
        },
        // The test server's static.mjs statically imports its `spec` param.
        httpStatic: function (spec) {
            return import(origin + "/esm/resolve/import-pin/static.mjs?spec=" +
                          encodeURIComponent(spec)).then(function (m) { return m.dep; });
        },
    };

    beforeAll(function () {
        nsModule.configureLoader({
            importMap: {
                imports: {
                    "ns-pin-mapped": "~/tests/esm/import-pin/leaf.mjs",
                    "ns-pin-relative-target": "./leaf.mjs",
                    "ns-pin-chain": "ns-pin-mapped",
                    "ns-pin-dir/": "~/tests/esm/import-pin/dir/",
                    "ns-pin-builtin-ns": "ns:module",
                    "ns-pin-builtin-node": "node:url",
                    "ns-pin-builtin-missing": "ns:import-pin-missing",
                },
            },
        });
        // The bare test realm has no Blob; createObjectURL needs an instance
        // carrying `type`, and the loader only calls `.text()`.
        var previousBlob = globalThis.Blob;
        globalThis.Blob = function Blob(parts, options) {
            this._text = (parts || []).join("");
            this.type = (options && options.type) || "";
        };
        globalThis.Blob.prototype.text = function () {
            return Promise.resolve(this._text);
        };
        blobUrl = URL.createObjectURL(new Blob(["export const name = 'blob';\n"],
                                               { type: "text/javascript" }), { ext: ".mjs" });
        if (typeof previousBlob === "undefined") {
            delete globalThis.Blob;
        } else {
            globalThis.Blob = previousBlob;
        }
    });

    afterAll(function () {
        URL.revokeObjectURL(blobUrl);
        nsModule.configureLoader({ importMap: { imports: {} } });
    });

    // [importer, specifier, expected]; a specifier function is called when the
    // row runs.
    var rows = [
        ["esm", "./leaf.mjs", "ok:leaf"],
        ["esm", "../import-pin/leaf.mjs", "ok:leaf"],
        ["esm", "./leaf", "ok:leaf"],
        ["esm", "./dir", "ok:dir-index"],
        ["esm", "./dir/", "ok:dir-index"],
        ["esm", "./leaf.mjs?v=1", "ok:leaf"],
        ["esm", "./leaf.mjs#f", "ok:leaf"],
        ["esm", "ns-pin-mapped", "ok:leaf"],
        ["esm", "ns-pin-relative-target", "ok:leaf"],
        ["esm", "ns-pin-chain", "rejected:Error:Cannot find module 'ns-pin-mapped' (tried <app>/ns-pin-mapped)"],
        ["esm", "ns-pin-dir/index.mjs", "ok:dir-index"],
        ["esm", "ns-pin-unmapped", "rejected:Error:Cannot find module 'ns-pin-unmapped' (tried <app>/ns-pin-unmapped)"],
        ["esm", "~/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", "/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", "/app/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", function () { return __dirname + "/esm/import-pin/leaf.mjs"; }, "ok:leaf"],
        ["esm", "file:///app/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", function () { return "file://" + __dirname + "/esm/import-pin/leaf.mjs"; }, "ok:leaf"],
        ["esm", "./data.json", "ok:default.name=json"],
        ["esm", "ns:module", "ok:createRequire=function"],
        ["esm", "node:url", "ok:keys=URL,URLSearchParams,default"],
        ["esm", "ns:import-pin-missing", "rejected:Error:No such built-in module: ns:import-pin-missing"],
        ["esm", function () { return blobUrl; }, "ok:blob"],
        ["esm", function () { return blobUrl + "?x"; }, "rejected:Error:Blob not found: <blob>?x"],
        ["esm", function () { return blobUrl + "#f"; }, "ok:blob"],
        ["esm", "./missing.mjs", "rejected:Error:Cannot find module './missing.mjs' (tried <app>/tests/esm/import-pin/missing.mjs)"],
        ["esm", "~/tests/esm/import-pin/missing.mjs", "rejected:Error:Cannot find module '~/tests/esm/import-pin/missing.mjs' (tried <app>/app/tests/esm/import-pin/missing.mjs)"],
        ["esm", "./syntax-error.mjs", "rejected:SyntaxError:Unexpected token ';'"],
        ["esm", "./link-export.mjs", "rejected:Error:Failed to instantiate module: ./link-export.mjs \u2014 SyntaxError: The requested module './leaf.mjs' does not provide an export named 'missingExport'"],
        ["esm", "./link-export.mjs", "rejected:Error:Failed to instantiate module: ./link-export.mjs \u2014 SyntaxError: The requested module './leaf.mjs' does not provide an export named 'missingExport'"],
        ["esm", "./link-missing.mjs", "rejected:Error:Failed to instantiate module: ./link-missing.mjs \u2014 Error: Cannot find module './missing-dependency.mjs' (tried <app>/tests/esm/import-pin/missing-dependency.mjs)"],
        ["esm", "./throws.mjs", "rejected:TypeError:import-pin evaluation error"],
        ["esm", "./throws.mjs", "rejected:TypeError:import-pin evaluation error"],
        ["esm", "./tla.mjs", "ok:tla"],
        ["esm", "", "rejected:Error:Cannot find module '' (tried )"],
        ["esmStatic", "static-empty.mjs",
         "rejected:Error:Failed to instantiate module: ~/tests/esm/import-pin/static-empty.mjs" +
         " \u2014 Error: Cannot find module '' (tried )"],
        ["esm", "/../tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", "~/../tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", "/../../etc/x.mjs", "rejected:Error:Cannot find module '/../../etc/x.mjs' (tried <app>/etc/x.mjs)"],
        ["esm", "ns-pin-unmapped/../../etc/x.mjs", "rejected:Error:Cannot find module 'ns-pin-unmapped/../../etc/x.mjs' (tried <app>/etc/x.mjs)"],
        ["esm", "ns-pin-dir/index.mjs\u0000x", "rejected:Error:Cannot resolve module specifier \"ns-pin-dir/index.mjs\\u0000x\": a module specifier must not contain U+0000"],
        ["esm", "app:///tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", "app://localhost/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", "app:tests/esm/import-pin/leaf.mjs", "rejected:Error:Cannot find module 'app:tests/esm/import-pin/leaf.mjs' (tried app:tests/esm/import-pin/leaf.mjs)"],
        ["esm", "FILE:///app/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["esm", "file:/app/tests/esm/import-pin/leaf.mjs", "ok:leaf"],

        ["esmEval", "./leaf.mjs", "ok:leaf"],

        ["cjs", "./leaf.mjs", "ok:leaf"],
        ["cjs", "../import-pin/leaf.mjs", "ok:leaf"],
        ["cjs", "./leaf", "ok:leaf"],
        ["cjs", "./dir", "ok:dir-index"],
        ["cjs", "ns-pin-mapped", "ok:leaf"],
        ["cjs", "ns-pin-relative-target", "ok:leaf"],
        ["cjs", "ns-pin-chain", "rejected:Error:Cannot find module 'ns-pin-mapped' (tried <app>/ns-pin-mapped)"],
        ["cjs", "ns-pin-unmapped", "rejected:Error:Cannot find module 'ns-pin-unmapped' (tried <app>/ns-pin-unmapped)"],
        ["cjs", "~/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["cjs", "/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["cjs", "file:///app/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["cjs", "./data.json", "ok:default.name=json"],
        ["cjs", "ns:module", "ok:createRequire=function"],
        ["cjs", function () { return blobUrl; }, "ok:blob"],
        ["cjs", function () { return blobUrl + "?x"; }, "rejected:Error:Blob not found: <blob>?x"],
        ["cjs", function () { return blobUrl + "#f"; }, "ok:blob"],
        ["cjs", "./missing.mjs", "rejected:Error:Cannot find module './missing.mjs' (tried <app>/tests/esm/import-pin/missing.mjs)"],
        ["cjs", "./throws.mjs", "rejected:TypeError:import-pin evaluation error"],

        ["newFunction", "./leaf.mjs", "rejected:Error:Cannot find module './leaf.mjs' (tried <app>/tests/leaf.mjs)"],
        ["newFunction", "./tests/esm/import-pin/leaf.mjs", "rejected:Error:Cannot find module './tests/esm/import-pin/leaf.mjs' (tried <app>/tests/tests/esm/import-pin/leaf.mjs)"],
        ["newFunction", "ns-pin-mapped", "ok:leaf"],
        ["newFunction", "ns-pin-relative-target", "rejected:Error:Cannot find module './leaf.mjs' (tried <app>/tests/leaf.mjs)"],
        ["newFunction", "ns-pin-unmapped", "rejected:Error:Cannot find module 'ns-pin-unmapped' (tried <app>/ns-pin-unmapped)"],
        ["newFunction", "~/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["newFunction", "/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["newFunction", "file:///app/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["newFunction", "ns:module", "ok:createRequire=function"],
        ["newFunction", function () { return blobUrl + "#f"; }, "ok:blob"],

        ["indirectEval", "./leaf.mjs", "rejected:Error:Cannot find module './leaf.mjs' (tried <app>/tests/leaf.mjs)"],
        ["indirectEval", "./tests/esm/import-pin/leaf.mjs", "rejected:Error:Cannot find module './tests/esm/import-pin/leaf.mjs' (tried <app>/tests/tests/esm/import-pin/leaf.mjs)"],
        ["indirectEval", "~/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
    ];

    var httpRows = [
        ["esm", function () { return origin + "/esm/query.mjs?k=pin"; }, "ok:query=k=pin"],
        ["cjs", function () { return origin + "/esm/query.mjs?k=pin"; }, "ok:query=k=pin"],
        ["newFunction", function () { return origin + "/esm/query.mjs?k=pin"; }, "ok:query=k=pin"],
        ["http", "./relative.mjs?k=1", "ok:query=k=1"],
        ["http", "ns-pin-mapped", "ok:leaf"],
        ["http", "ns-pin-unmapped", "rejected:Error:Cannot resolve module specifier \"ns-pin-unmapped\" imported from <origin>/esm/resolve/import-pin/importer.mjs: it is not in the import map (bare specifiers from an HTTP module must be mapped)."],
        ["http", "~/tests/esm/import-pin/leaf.mjs", "rejected:Error:Cannot resolve module specifier \"~/tests/esm/import-pin/leaf.mjs\" imported from <origin>/esm/resolve/import-pin/importer.mjs: app-relative \"~/\" paths are not available to modules loaded over HTTP (use a file:// URL, an import-map entry, or createRequire)."],
        ["http", "file:///app/tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["http", "file:///app/tests/esm/import-pin/dir", "ok:dir-index"],
        ["http", "file:///app/tests/esm/import-pin/data.json", "ok:default.name=json"],
        ["http", "file:///app/tests/esm/import-pin/missing.mjs", "rejected:Error:Cannot find module 'file:///app/tests/esm/import-pin/missing.mjs' (tried <app>/tests/esm/import-pin/missing.mjs)"],
        ["http", "file:///app/tests/esm/import-pin/throws.mjs", "rejected:TypeError:import-pin evaluation error"],
        ["http", "ns:module", "ok:createRequire=function"],
        ["http", "app:///tests/esm/import-pin/leaf.mjs", "ok:leaf"],
        ["http", function () { return blobUrl; }, "ok:blob"],
        ["http", function () { return blobUrl + "?x"; }, "rejected:Error:Blob not found: <blob>?x"],
        ["http", function () { return blobUrl + "#f"; }, "ok:blob"],
    ];

    // Import-map targets naming a builtin, from both forms of import. A
    // static row names the fixture (or, from HTTP, the specifier) it imports.
    var builtinTargetRows = [
        ["esm", "ns-pin-builtin-ns", "ok:createRequire=function"],
        ["esm", "ns-pin-builtin-node", "ok:keys=URL,URLSearchParams,default"],
        ["esm", "ns-pin-builtin-missing",
         "rejected:Error:No such built-in module: ns:import-pin-missing"],
        ["esmStatic", "static-builtin-ns.mjs", "ok:createRequire=function"],
        ["esmStatic", "static-builtin-node.mjs", "ok:keys=URL,URLSearchParams,default"],
        ["esmStatic", "static-builtin-missing.mjs",
         "rejected:Error:Failed to instantiate module: ~/tests/esm/import-pin/static-builtin-missing.mjs" +
         " — Error: No such built-in module: ns:import-pin-missing"],
        ["http", "ns-pin-builtin-ns", "ok:createRequire=function"],
        ["http", "ns-pin-builtin-node", "ok:keys=URL,URLSearchParams,default"],
        ["http", "ns-pin-builtin-missing",
         "rejected:Error:No such built-in module: ns:import-pin-missing"],
        ["httpStatic", "ns-pin-builtin-ns", "ok:createRequire=function"],
        ["httpStatic", "ns-pin-builtin-node", "ok:keys=URL,URLSearchParams,default"],
        ["httpStatic", "ns-pin-builtin-missing",
         "rejected:Error:Instantiation failed (http-loader): " +
         "<origin>/esm/resolve/import-pin/static.mjs?spec=ns-pin-builtin-missing" +
         " — Uncaught Error: No such built-in module: ns:import-pin-missing"],
    ];

    var rowCount = 0;
    function addRow(row, needsOrigin) {
        var label = typeof row[1] === "function"
                        ? String(row[1]).replace(/^function \(\) \{ return |; \}$/g, "")
                        : JSON.stringify(row[1]);
        rowCount++;
        it("#" + rowCount + " from " + row[0] + ": " + label, function (done) {
            if (needsOrigin && !origin) {
                pending("REPORT_BASEURL not set; skipping host HTTP tests");
                done();
                return;
            }
            var spec = typeof row[1] === "function" ? row[1]() : row[1];
            outcome(importers[row[0]](spec)).then(function (actual) {
                expect(actual).toBe(row[2]);
                done();
            });
        });
    }

    rows.forEach(function (row) {
        addRow(row, row[0] === "http");
    });
    httpRows.forEach(function (row) {
        addRow(row, true);
    });
    builtinTargetRows.forEach(function (row) {
        addRow(row, row[0] === "http" || row[0] === "httpStatic");
    });

    it("from esm: the same namespace for a repeated import", function (done) {
        Promise.all([importers.esm("./leaf.mjs"), importers.esm("./leaf.mjs")]).then(function (r) {
            expect(r[0] === r[1]).toBe(true);
            done();
        }, function (e) {
            expect("rejected:" + describeError(e)).toBe("resolved");
            done();
        });
    });

    it("from esm and cjs: the same namespace for one file", function (done) {
        Promise.all([importers.esm("./leaf.mjs"), importers.cjs("./leaf.mjs"),
                     importers.esm("~/tests/esm/import-pin/leaf.mjs")]).then(function (r) {
            expect([r[0] === r[1], r[0] === r[2]]).toEqual([true, true]);
            done();
        }, function (e) {
            expect("rejected:" + describeError(e)).toBe("resolved");
            done();
        });
    });

    it("from esm: concurrent first imports share one evaluation and namespace", function (done) {
        Promise.all([importers.esm("./concurrent.mjs"), importers.esm("./concurrent.mjs"),
                     importers.cjs("./concurrent.mjs")]).then(function (r) {
            expect([r[0] === r[1], r[0] === r[2], globalThis.__importPinConcurrentEvaluations])
                .toEqual([true, true, 1]);
            done();
        }, function (e) {
            expect("rejected:" + describeError(e)).toBe("resolved");
            done();
        });
    });

    it("from esm: JSON with a type attribute", function (done) {
        import(dir + "importer.mjs").then(function (m) {
            return outcome(m.load("./data.json", { with: { type: "json" } }));
        }).then(function (actual) {
            expect(actual).toBe("ok:default.name=json");
            done();
        });
    });
});

// A file module's query is part of its identity, as in browsers and Node; its
// fragment is not, as for an http(s) module here.
describe("file module instances per query", function () {
    var nsModule = require("ns:module");
    var dir = "~/tests/esm/query-identity/";
    var urlBase = "file:///app/tests/esm/query-identity/";

    function evaluations(url) {
        var counts = globalThis.__queryIdentityEvaluations || {};
        return counts[url] || 0;
    }

    function load(spec) {
        return import(dir + "importer.mjs").then(function (m) { return m.load(spec); });
    }

    function fail(done) {
        return function (e) {
            expect("rejected: " + String((e && e.message) || e)).toBe("resolved");
            done();
        };
    }

    afterEach(function () {
        nsModule.configureLoader({ importMap: { imports: {} } });
    });

    it("gives a static import and an import() with one query one instance", function (done) {
        Promise.all([import(dir + "static-v1.mjs"), load("./counted.mjs?v=1")]).then(function (r) {
            expect(r[0].dep).toBe(r[1]);
            expect(r[1].url).toBe(urlBase + "counted.mjs?v=1");
            expect(evaluations(urlBase + "counted.mjs?v=1")).toBe(1);
            done();
        }, fail(done));
    });

    it("gives two queries, an empty query and none four instances, each evaluated once",
       function (done) {
        Promise.all([load("./counted.mjs?v=1"), load("./counted.mjs?v=2"), load("./counted.mjs?"),
                     load("./counted.mjs")]).then(function (r) {
            expect(r.map(function (ns) { return ns.url; })).toEqual([
                urlBase + "counted.mjs?v=1",
                urlBase + "counted.mjs?v=2",
                urlBase + "counted.mjs?",
                urlBase + "counted.mjs",
            ]);
            expect([r[0] === r[1], r[0] === r[3], r[1] === r[3], r[2] === r[3]])
                .toEqual([false, false, false, false]);
            expect(r.map(function (ns) { return evaluations(ns.url); })).toEqual([1, 1, 1, 1]);
            done();
        }, fail(done));
    });

    it("keeps the query of an import-map target in the module's identity", function (done) {
        nsModule.configureLoader({
            importMap: { imports: { "ns-query-identity-mapped": dir + "counted.mjs?v=map" } },
        });
        Promise.all([import(dir + "static-mapped.mjs"), load("ns-query-identity-mapped"),
                     load("./counted.mjs?v=map")]).then(function (r) {
            expect([r[0].dep === r[1], r[1] === r[2]]).toEqual([true, true]);
            expect(r[1].url).toBe(urlBase + "counted.mjs?v=map");
            expect(evaluations(urlBase + "counted.mjs?v=map")).toBe(1);
            done();
        }, fail(done));
    });

    it("does not split instances by fragment", function (done) {
        Promise.all([load("./counted.mjs#a"), load("./counted.mjs#b"), load("./counted.mjs"),
                     load("./counted.mjs?v=1#c"), load("./counted.mjs?v=1")]).then(function (r) {
            expect([r[0] === r[2], r[1] === r[2], r[3] === r[4]]).toEqual([true, true, true]);
            expect([r[0].url, r[3].url]).toEqual([urlBase + "counted.mjs", urlBase + "counted.mjs?v=1"]);
            done();
        }, fail(done));
    });

    it("gives require() of the file the instance without a query", function (done) {
        Promise.all([load("./counted.mjs"), load("./counted.mjs?v=1")]).then(function (r) {
            var required = require("./esm/query-identity/counted.mjs");
            expect([required === r[0], required === r[1]]).toEqual([true, false]);
            done();
        }, fail(done));
    });

    describe("inside a module imported with a query containing '/', '..' and '://'", function () {
        var query = "?a=/../../y&u=http://h/z";
        var probe;

        beforeAll(function (done) {
            var scopes = {};
            scopes[__dirname + "/esm/query-identity/"] = {
                "ns-query-identity-scoped": dir + "scoped-target.mjs",
            };
            nsModule.configureLoader({ importMap: { imports: {}, scopes: scopes } });
            load("./probe.mjs" + query).then(function (ns) {
                probe = ns;
                done();
            }, function (e) {
                probe = { error: String((e && e.message) || e) };
                done();
            });
        });

        it("loads", function () {
            expect(probe.error).toBeUndefined();
        });

        it("reports the query in import.meta.url and not in import.meta.dirname", function () {
            expect(probe.url).toBe(urlBase + "probe.mjs" + query);
            expect(probe.search).toBe(query);
            expect(probe.dirname).toBe("/app/tests/esm/query-identity");
        });

        it("resolves relative imports against the module's directory", function (done) {
            expect(probe.staticSibling).toBe("sibling");
            expect(probe.required).toBe("sibling-cjs");
            probe.dynamicSibling().then(function (name) {
                expect(name).toBe("sibling");
                done();
            }, fail(done));
        });

        it("matches an import-map scope on the module's directory", function (done) {
            var scopes = {};
            scopes[__dirname + "/esm/query-identity/"] = {
                "ns-query-identity-scoped": dir + "scoped-target.mjs",
            };
            nsModule.configureLoader({ importMap: { imports: {}, scopes: scopes } });
            probe.scopedImport().then(function (name) {
                expect(name).toBe("scoped-target");
                done();
            }, fail(done));
        });

        it("starts a relative worker from the module's directory", function (done) {
            var worker = probe.startWorker();
            var timer = setTimeout(function () {
                worker.terminate();
                expect("no message").toBe("query-worker-ready");
                done();
            }, 10000);
            worker.onerror = function (e) {
                clearTimeout(timer);
                worker.terminate();
                expect("error: " + String((e && e.message) || e)).toBe("query-worker-ready");
                done();
            };
            worker.onmessage = function (msg) {
                clearTimeout(timer);
                worker.terminate();
                expect(msg.data).toBe("query-worker-ready");
                done();
            };
        });

        it("is not listed by getLoadedModuleUrls, like any file module", function () {
            var listed = nsModule.getLoadedModuleUrls().filter(function (u) {
                return u.indexOf("query-identity") >= 0;
            });
            expect(listed).toEqual([]);
        });
    });
});

// A script's URL spells its path verbatim, so a '#' in a directory name is part
// of the path there, not a fragment. Written at run time: the fixture lives in
// the built app only for the duration of the spec.
describe("a script in a directory whose name contains '#'", function () {
    var fileManager = NSFileManager.defaultManager;
    var fixtureDir = NSBundle.mainBundle.resourcePath + "/app/tests/esm/hash#dir";

    function writeFile(path, body) {
        var data = NSString.stringWithString(body).dataUsingEncoding(NSUTF8StringEncoding);
        return fileManager.createFileAtPathContentsAttributes(path, data, null);
    }

    beforeAll(function () {
        fileManager.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(
            fixtureDir, true, null, null);
        writeFile(fixtureDir + "/spawner.js",
                  "exports.start = function () { return new Worker(\"./w.js\"); };\n");
        writeFile(fixtureDir + "/w.js", "postMessage(\"hash-dir-worker\");\n");
    });

    afterAll(function () {
        if (fileManager.fileExistsAtPath(fixtureDir)) {
            fileManager.removeItemAtPathError(fixtureDir, null);
        }
    });

    it("starts a relative worker from that directory", function (done) {
        var worker;
        var timer = setTimeout(function () {
            if (worker) {
                worker.terminate();
            }
            expect("no message").toBe("hash-dir-worker");
            done();
        }, 10000);
        function finish(actual) {
            clearTimeout(timer);
            if (worker) {
                worker.terminate();
            }
            expect(actual).toBe("hash-dir-worker");
            done();
        }
        try {
            worker = require(fixtureDir + "/spawner.js").start();
        } catch (e) {
            finish("threw: " + String((e && e.message) || e));
            return;
        }
        worker.onerror = function (e) {
            finish("error: " + String((e && e.message) || e));
        };
        worker.onmessage = function (msg) {
            finish(msg.data);
        };
    });
});

// Fixtures written into the built app at run time, for file names the
// repository does not check in.
function writeAppFile(path, body) {
    var fileManager = NSFileManager.defaultManager;
    fileManager.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(
        NSString.stringWithString(path).stringByDeletingLastPathComponent, true, null, null);
    var data = NSString.stringWithString(body).dataUsingEncoding(NSUTF8StringEncoding);
    return fileManager.createFileAtPathContentsAttributes(path, data, null);
}

function removeAppPath(path) {
    var fileManager = NSFileManager.defaultManager;
    if (fileManager.fileExistsAtPath(path)) {
        fileManager.removeItemAtPathError(path, null);
    }
}

// A native caller names a file by its whole path, so a '?' in it is part of a
// directory name, not a query: the module loaded is the file at that path, and
// its relative imports and import.meta.dirname use that directory.
describe("an ES module whose path contains '?', loaded by require()", function () {
    var fixtureDir = NSBundle.mainBundle.resourcePath + "/app/tests/esm/qmark-tmp";

    beforeAll(function () {
        writeAppFile(fixtureDir + "/theme.mjs", "export const name = \"theme-file\";\n");
        writeAppFile(fixtureDir + "/sibling.mjs", "export const name = \"outer-sibling\";\n");
        writeAppFile(fixtureDir + "/theme.mjs?v=1/sibling.mjs",
                     "export const name = \"inner-sibling\";\n");
        writeAppFile(fixtureDir + "/theme.mjs?v=1/entry.mjs",
                     "import { name as siblingName } from \"./sibling.mjs\";\n" +
                     "export const name = \"entry\";\n" +
                     "export const sibling = siblingName;\n" +
                     "export const dirname = import.meta.dirname;\n");
    });

    afterAll(function () {
        removeAppPath(fixtureDir);
    });

    it("evaluates that file, with its directory as the base of its imports", function () {
        var ns;
        try {
            ns = require(fixtureDir + "/theme.mjs?v=1/entry.mjs");
        } catch (e) {
            expect("threw: " + String((e && e.message) || e)).toBe("loaded");
            return;
        }
        expect([ns.name, ns.sibling, ns.dirname])
            .toEqual(["entry", "inner-sibling", "/app/tests/esm/qmark-tmp/theme.mjs?v=1"]);
    });
});

// `//host:port/…` does not parse against a file: base, yet as a root-absolute
// specifier it names a file under the app root; its query still separates
// instances.
describe("a file specifier the URL parser rejects, with a query", function () {
    var fixtureDir = NSBundle.mainBundle.resourcePath + "/app/import-pin-colon:dir";

    beforeAll(function () {
        writeAppFile(fixtureDir + "/leaf.mjs",
                     "const counts = (globalThis.__colonDirEvaluations ??= {});\n" +
                     "counts[import.meta.url] = (counts[import.meta.url] || 0) + 1;\n" +
                     "export const url = import.meta.url;\n");
    });

    afterAll(function () {
        removeAppPath(fixtureDir);
    });

    it("gives each query its own instance", function (done) {
        import("~/tests/esm/import-pin/importer.mjs").then(function (m) {
            return Promise.all([m.load("//import-pin-colon:dir/leaf.mjs?v=1"),
                                m.load("//import-pin-colon:dir/leaf.mjs?v=2"),
                                m.load("//import-pin-colon:dir/leaf.mjs")]);
        }).then(function (r) {
            var base = "file:///app/import-pin-colon:dir/leaf.mjs";
            expect(r.map(function (ns) { return ns.url; }))
                .toEqual([base + "?v=1", base + "?v=2", base]);
            expect([r[0] === r[1], r[0] === r[2], r[1] === r[2]]).toEqual([false, false, false]);
            expect(r.map(function (ns) { return globalThis.__colonDirEvaluations[ns.url]; }))
                .toEqual([1, 1, 1]);
            done();
        }, function (e) {
            expect("rejected: " + String((e && e.message) || e)).toBe("resolved");
            done();
        });
    });
});

// A file scope key is the importer's own path, or a directory prefix of it
// ending in '/'.
describe("import-map scopes for file importers", function () {
    var nsModule = require("ns:module");
    var pinDir = __dirname + "/esm/import-pin";
    var appRoot = __dirname.slice(0, __dirname.length - "/tests".length);

    function importFromPinImporter(scopeKey) {
        var scopes = {};
        scopes[scopeKey] = { "ns-pin-scoped": "~/tests/esm/import-pin/leaf.mjs" };
        nsModule.configureLoader({ importMap: { imports: {}, scopes: scopes } });
        return import("~/tests/esm/import-pin/importer.mjs").then(function (m) {
            return m.load("ns-pin-scoped");
        }).then(function (ns) {
            return "ok:" + ns.name;
        }, function (e) {
            return "rejected:" + String((e && e.message) || e).split(appRoot).join("<app>");
        });
    }

    afterEach(function () {
        nsModule.configureLoader({ importMap: { imports: {} } });
    });

    it("apply below a key ending in '/'", function (done) {
        importFromPinImporter(pinDir + "/").then(function (actual) {
            expect(actual).toBe("ok:leaf");
            done();
        });
    });

    it("apply to the module a key names exactly", function (done) {
        importFromPinImporter(pinDir + "/importer.mjs").then(function (actual) {
            expect(actual).toBe("ok:leaf");
            done();
        });
    });

    it("do not apply below a key without a trailing '/'", function (done) {
        importFromPinImporter(pinDir).then(function (actual) {
            expect(actual).toBe("rejected:Cannot find module 'ns-pin-scoped' (tried <app>/ns-pin-scoped)");
            done();
        });
    });
});

// A JSON module's source goes through JSON.parse: anything that is valid
// JavaScript but not JSON rejects, and nothing in the file ever runs.
describe("JSON modules", function () {
    var dir = "~/tests/esm/json-modules/";

    function rejection(spec) {
        var options = /\.json$/.test(spec) ? { with: { type: "json" } } : undefined;
        return import(dir + spec, options).then(function () {
            return null;
        }, function (e) {
            return e;
        });
    }

    function expectSyntaxError(file, done) {
        rejection(file).then(function (e) {
            expect(e instanceof SyntaxError).toBe(true);
            expect(String(e && e.message)).toContain("json-modules/" + file + ": ");
            done();
        });
    }

    it("reject a trailing comma", function (done) {
        expectSyntaxError("trailing-comma.json", done);
    });

    it("reject a comment", function (done) {
        expectSyntaxError("comment.json", done);
    });

    it("reject code after the value without running it", function (done) {
        rejection("code-after.json").then(function (e) {
            expect(e instanceof SyntaxError).toBe(true);
            expect(globalThis.__jsonModuleCodeRan).toBeUndefined();
            done();
        });
    });

    it("reject an empty file", function (done) {
        rejection("empty.json").then(function (e) {
            expect(e instanceof SyntaxError).toBe(true);
            expect(String(e && e.message)).toContain("json-modules/empty.json: Unexpected end of JSON input");
            done();
        });
    });

    it("keep __proto__ as an own property", function (done) {
        import(dir + "proto.json", { with: { type: "json" } }).then(function (m) {
            var value = m.default;
            expect(Object.prototype.hasOwnProperty.call(value, "__proto__")).toBe(true);
            expect(Object.getPrototypeOf(value)).toBe(Object.prototype);
            expect(value.polluted).toBeUndefined();
            expect(value.kind).toBe("proto");
            done();
        }, function (e) {
            expect("rejected: " + String((e && e.message) || e)).toBe("resolved");
            done();
        });
    });

    it("fail the importing module's instantiation from a static import", function (done) {
        rejection("static-bad.mjs").then(function (e) {
            var message = String(e && e.message);
            expect(message).toContain("Failed to instantiate module: ");
            expect(message).toContain("SyntaxError: ");
            expect(message).toContain("json-modules/trailing-comma.json: ");
            done();
        });
    });
});
