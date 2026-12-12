// `ns:module`'s createRequire / createPumpingRequire and the `node:module`
// shim that re-exports the first of them. The two flavors differ only in how
// an ES module graph is evaluated: strict refuses top-level await (Node's
// require(esm) rule), pumping drives the loop until the graph settles.
describe("createRequire", function () {
    var nsModule = require("ns:module");
    var fixtureDir = __dirname + "/esm/createrequire";

    function messageOf(fn) {
        try {
            fn();
        } catch (e) {
            return String((e && e.message) || e);
        }
        return "<no error thrown>";
    }

    describe("surface", function () {
        it("node:module re-exports createRequire and nothing else", function () {
            var nodeModule = require("node:module");
            expect(Object.isFrozen(nodeModule)).toBe(true);
            expect(Object.keys(nodeModule)).toEqual(["createRequire"]);
            // The pumping flavor is a NativeScript extension with no Node
            // counterpart, so it stays off the node: surface.
            expect(nodeModule.createPumpingRequire).toBeUndefined();
        });

        it("node:module is a distinct module object from ns:module", function () {
            expect(require("node:module")).not.toBe(require("ns:module"));
        });

        it("exposes createRequire through a static import of node:module", function (done) {
            import("~/tests/esm/createrequire/node-module-import.mjs").then(function (ns) {
                expect(ns.createRequireType).toBe("function");
                var target = ns.requireFrom(fixtureDir + "/anything.js", "./target.js");
                expect(target.tag).toBe("createrequire-target");
                done();
            }).catch(function (e) {
                expect("rejected: " + e).toBe("resolved");
                done();
            });
        });
    });

    describe("base resolution", function () {
        it("resolves ./ against the directory of the given file", function () {
            var req = nsModule.createRequire(fixtureDir + "/anything.js");
            expect(req("./target.js").tag).toBe("createrequire-target");
        });

        it("treats a trailing slash as the directory itself", function () {
            var req = nsModule.createRequire(fixtureDir + "/");
            expect(req("./target.js").tag).toBe("createrequire-target");
        });

        it("accepts a file URL string", function () {
            var req = nsModule.createRequire("file://" + fixtureDir + "/anything.js");
            expect(req("./target.js").tag).toBe("createrequire-target");
        });

        it("accepts a URL object", function () {
            var req = nsModule.createRequire(new URL("file://" + fixtureDir + "/anything.js"));
            expect(req("./target.js").tag).toBe("createrequire-target");
        });

        it("accepts an app: URL string", function () {
            var req = nsModule.createRequire("app:///tests/esm/createrequire/anything.js");
            expect(req("./target.js").tag).toBe("createrequire-target");
        });

        it("accepts an app: URL object, a trailing slash naming the directory", function () {
            var req = nsModule.createRequire(new URL("app:///tests/esm/createrequire/"));
            expect(req("./target.js").tag).toBe("createrequire-target");
        });

        it("reads app:/// as the app root", function () {
            var req = nsModule.createRequire("app:///");
            expect(req("./tests/esm/createrequire/target.js").tag).toBe("createrequire-target");
        });

        it("rejects an app: URL that names no path", function () {
            expect(messageOf(function () { nsModule.createRequire("app:x.js"); }))
                .toContain("must be a file URL object, file URL string, or absolute path string");
        });

        // The runtime spells a path verbatim after file:// (import.meta.url),
        // so a '#' in a file URL string is part of the path. A URL object's
        // href is serialized, so there it starts the fragment.
        it("keeps a '#' in a file URL string's path", function () {
            var dir = fixtureDir + "/hash#dir";
            var fileManager = NSFileManager.defaultManager;
            fileManager.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(
                dir, true, null, null);
            var body = NSString.stringWithString("exports.tag = \"hash-dir-target\";\n");
            fileManager.createFileAtPathContentsAttributes(
                dir + "/target.js", body.dataUsingEncoding(NSUTF8StringEncoding), null);
            try {
                var req = nsModule.createRequire("file://" + dir + "/anything.js");
                expect(req("./target.js").tag).toBe("hash-dir-target");
            } finally {
                fileManager.removeItemAtPathError(dir, null);
            }
        });

        it("drops a URL object's fragment", function () {
            var req = nsModule.createRequire(new URL("file://" + fixtureDir + "/anything.js#frag"));
            expect(req("./target.js").tag).toBe("createrequire-target");
        });

        it("still resolves ~ specifiers against the app root", function () {
            var req = nsModule.createRequire(fixtureDir + "/anything.js");
            expect(req("~/tests/esm/createrequire/target.js").tag).toBe("createrequire-target");
        });
    });

    describe("argument validation", function () {
        it("rejects a non-string, non-URL argument", function () {
            expect(messageOf(function () { nsModule.createRequire(42); }))
                .toContain("must be a file URL object, file URL string, or absolute path string");
        });

        it("rejects a relative path string", function () {
            expect(messageOf(function () { nsModule.createRequire("./tests/index.js"); }))
                .toContain("must be a file URL object, file URL string, or absolute path string");
        });

        it("rejects a non-file URL scheme", function () {
            expect(messageOf(function () { nsModule.createRequire("ftp://example.com/a.js"); }))
                .toContain("must be a file URL object, file URL string, or absolute path string");
        });

        it("refuses an http base with a dev-server specific message", function () {
            var message = messageOf(function () {
                nsModule.createRequire("http://localhost:8080/main.js");
            });
            expect(message).toContain("http(s) URL");
            expect(message).toContain("import()");
        });

        it("applies the same validation to createPumpingRequire", function () {
            expect(messageOf(function () { nsModule.createPumpingRequire(42); }))
                .toContain("must be a file URL object, file URL string, or absolute path string");
        });
    });

    // The specifier itself is validated with Node's ERR_INVALID_ARG_TYPE
    // wording, so a message copied out of a stack trace matches what the
    // ecosystem documents. Rejected before any builtin, http or filesystem
    // handling — none of which can run without a string.
    describe("specifier validation", function () {
        var minted = nsModule.createRequire(fixtureDir + "/");

        it("rejects a non-string specifier with Node's wording", function () {
            expect(function () { globalThis.require(42); })
                .toThrowError(TypeError,
                              /^The "id" argument must be of type string\. Received type number \(42\)$/);
        });

        it("rejects a missing specifier with Node's wording", function () {
            expect(function () { globalThis.require(); })
                .toThrowError(TypeError,
                              /^The "id" argument must be of type string\. Received undefined$/);
        });

        it("names null and object arguments the way Node does", function () {
            expect(messageOf(function () { globalThis.require(null); }))
                .toBe('The "id" argument must be of type string. Received null');
            expect(messageOf(function () { globalThis.require({}); }))
                .toBe('The "id" argument must be of type string. Received an instance of Object');
        });

        it("applies the same validation to a minted require", function () {
            expect(function () { minted(42); })
                .toThrowError(TypeError, /^The "id" argument must be of type string\./);
            expect(function () { minted(); })
                .toThrowError(TypeError, /Received undefined$/);
        });
    });

    describe("evaluation policy", function () {
        it("refuses a top-level-await graph strictly", function () {
            var strictRequire = nsModule.createRequire(fixtureDir + "/anything.js");

            var refusal = messageOf(function () { strictRequire("./microtask-tla.mjs"); });
            expect(refusal).toContain("top-level await");
            expect(refusal).toContain("createPumpingRequire");
        });

        it("evaluates the same graph when pumping", function (done) {
            // Hop to a fresh task first: Jasmine may deliver this spec from the
            // previous spec's promise continuation, and the pump cannot drain
            // microtasks while the isolate is already inside a microtask turn.
            __ns__setTimeout(function () {
                var pumpingRequire = nsModule.createPumpingRequire(fixtureDir + "/anything.js");
                var result = "";
                try {
                    result = String(pumpingRequire("./microtask-tla.mjs").value);
                } catch (e) {
                    result = "threw: " + ((e && e.message) || e);
                }
                expect(result).toBe("ok");
                done();
            }, 0);
        });

        it("refuses to pump a top-level-await graph from inside a microtask", function (done) {
            var pumpingRequire = nsModule.createPumpingRequire(fixtureDir + "/anything.js");
            Promise.resolve().then(function () {
                expect(messageOf(function () {
                    pumpingRequire("./microtask-tla-guarded.mjs");
                })).toContain("cannot be pumped re-entrantly");
                done();
            });
        });

        it("still loads a synchronous graph from inside a microtask", function (done) {
            var pumpingRequire = nsModule.createPumpingRequire(fixtureDir + "/anything.js");
            Promise.resolve().then(function () {
                expect(pumpingRequire("./target.js").tag).toBe("createrequire-target");
                done();
            });
        });

        describe("pumping options", function () {
            it("rejects a non-object options bag", function () {
                expect(function () {
                    nsModule.createPumpingRequire(fixtureDir + "/x.js", 42);
                }).toThrowError(TypeError, /options must be an object/);
            });

            it("rejects an unknown option key by name", function () {
                expect(function () {
                    nsModule.createPumpingRequire(fixtureDir + "/x.js", { deadline: 1 });
                }).toThrowError(TypeError, /unknown option 'deadline'/);
            });

            it("rejects bad option values", function () {
                expect(function () {
                    nsModule.createPumpingRequire(fixtureDir + "/x.js", { deadlineSeconds: 0 });
                }).toThrowError(TypeError, /positive finite number/);
                expect(function () {
                    nsModule.createPumpingRequire(fixtureDir + "/x.js", { deadlineSeconds: Infinity });
                }).toThrowError(TypeError, /positive finite number/);
                expect(function () {
                    nsModule.createPumpingRequire(fixtureDir + "/x.js", { onTimeout: "wait" });
                }).toThrowError(TypeError, /'throw' or 'return-pending'/);
                expect(function () {
                    nsModule.createPumpingRequire(fixtureDir + "/x.js", { pumpRunLoop: "yes" });
                }).toThrowError(TypeError, /must be a boolean/);
            });

            it("refuses options on the strict createRequire", function () {
                expect(function () {
                    nsModule.createRequire(fixtureDir + "/x.js", { deadlineSeconds: 1 });
                }).toThrowError(TypeError, /options are not supported on createRequire/);
            });

            // These reach the deadline, so they must run from a task context —
            // from a microtask the guard would refuse before evaluating.
            it("returns without throwing at the deadline under onTimeout return-pending",
               function (done) {
                __ns__setTimeout(function () {
                    // The graph parks on a non-nestable foreground task, so the
                    // pump can never settle it and the deadline is reached.
                    var req = nsModule.createPumpingRequire(fixtureDir + "/anything.js", {
                        deadlineSeconds: 0.25,
                        onTimeout: "return-pending",
                    });
                    var outcome = "<returned nothing>";
                    try {
                        var mod = req("./tla-return-pending.mjs");
                        outcome = typeof mod === "object" ? "returned a namespace"
                                                          : "returned " + typeof mod;
                    } catch (e) {
                        outcome = "threw: " + ((e && e.message) || e);
                    }
                    expect(outcome).toBe("returned a namespace");
                    done();
                }, 0);
            });

            it("honors a short deadlineSeconds with the default onTimeout throw", function (done) {
                __ns__setTimeout(function () {
                    var req = nsModule.createPumpingRequire(fixtureDir + "/anything.js", {
                        deadlineSeconds: 0.25,
                    });
                    var started = Date.now();
                    expect(messageOf(function () { req("./tla-deadline.mjs"); }))
                        .toContain("Top-level await timed out");
                    // The configured deadline governed, not the 60s default.
                    expect(Date.now() - started < 5000 ? "within the short deadline"
                                                       : "took too long")
                        .toBe("within the short deadline");
                    done();
                }, 0);
            });

            // Entered from a main-queue block, not from a timer callback:
            // ordered tasks (JS timers, macrotasks) never nest, so a require
            // started from inside a timer callback can never let another
            // timer fire no matter how the loop is pumped. From a runloop
            // block the timer is free to fire, which is what makes this a
            // test of pumpRunLoop rather than of re-entrancy.
            function onFreshTask(fn) {
                NSOperationQueue.mainQueue.addOperationWithBlock(fn);
            }

            // A timer token cannot be delivered by the nestable-task drain (it
            // rides the ordered lane), so this settles only through the runloop
            // slice that pumpRunLoop opts into.
            it("settles a top-level await parked on a JS timer when pumpRunLoop is set",
               function (done) {
                onFreshTask(function () {
                    var req = nsModule.createPumpingRequire(fixtureDir + "/anything.js", {
                        pumpRunLoop: true,
                        deadlineSeconds: 3,
                    });
                    var result = "";
                    try {
                        result = String(req("./timer-tla.mjs").value);
                    } catch (e) {
                        result = "threw: " + ((e && e.message) || e);
                    }
                    expect(result).toBe("timer-ok");
                    done();
                });
            });

            // Contract: the default pump runs engine tasks and microtasks only,
            // so without pumpRunLoop the same timer-parked graph must reach its
            // deadline instead of settling. Its own fixture, because a module
            // the other spec already settled would come back from the registry
            // without any pumping at all.
            it("does not run JS timers under the default pump options", function (done) {
                onFreshTask(function () {
                    var req = nsModule.createPumpingRequire(fixtureDir + "/anything.js", {
                        deadlineSeconds: 0.2,
                    });
                    expect(messageOf(function () { req("./timer-tla-gated.mjs"); }))
                        .toContain("Top-level await timed out for ES module");
                    done();
                });
            });

            it("waits for a module whose top-level await is still running", function (done) {
                import("~/tests/esm/createrequire/tla-running.mjs").catch(function () {});
                (function whenAwaiting() {
                    if (globalThis.__tlaRunningState !== "awaiting") {
                        __ns__setTimeout(whenAwaiting, 5);
                        return;
                    }
                    onFreshTask(function () {
                        var req = nsModule.createPumpingRequire(fixtureDir + "/anything.js", {
                            pumpRunLoop: true,
                            deadlineSeconds: 5,
                        });
                        var stateBefore = globalThis.__tlaRunningState;
                        __ns__setTimeout(globalThis.__tlaRunningRelease, 0);
                        var result;
                        try {
                            result = req("./tla-running.mjs").value;
                        } catch (e) {
                            result = "threw: " + ((e && e.message) || e);
                        }
                        expect(stateBefore).toBe("awaiting");
                        expect(result).toBe("settled");
                        done();
                    });
                })();
            });

            it("keeps the microtask guard unconditional even with pumpRunLoop", function (done) {
                var req = nsModule.createPumpingRequire(fixtureDir + "/anything.js", {
                    pumpRunLoop: true,
                });
                Promise.resolve().then(function () {
                    expect(messageOf(function () { req("./microtask-tla-guarded.mjs"); }))
                        .toContain("cannot be pumped re-entrantly");
                    done();
                });
            });
        });

        it("refuses a foreground-task top-level await through createRequire", function () {
            var req = nsModule.createRequire(__dirname + "/anything.js");
            expect(messageOf(function () { req("./esm/tla-foreground-task.mjs"); }))
                .toContain("top-level await");
        });
    });
});

// An ES module has no require of its own, so a bare `require` in one is the
// global require, bound to the app root. Debug builds log a one-time warning
// per ES module for a relative specifier passed to it; the fixtures split the
// callers so each one's warning (or its absence) shows up separately in the
// device log.
describe("the global require in an ES module", function () {
    var fixtures = "~/tests/esm/global-require/sub/";

    function withModule(name, done, fn) {
        import(fixtures + name).then(function (mod) {
            fn(mod);
            done();
        }).catch(function (e) {
            expect("rejected: " + ((e && e.message) || e)).toBe("resolved");
            done();
        });
    }

    function errorOf(fn) {
        try {
            fn();
        } catch (e) {
            return String((e && e.message) || e);
        }
        return "<no error thrown>";
    }

    function expectResolvedAgainstAppRoot(message, specifier, file) {
        expect(message).toContain("Cannot find module '" + specifier + "'");
        expect(message).toContain("/app/" + file);
        expect(message).not.toContain("global-require/sub");
    }

    it("resolves a relative specifier against the app root, not the module's folder",
       function (done) {
        withModule("relative.mjs", done, function (mod) {
            expectResolvedAgainstAppRoot(
                errorOf(function () { mod.load("./global-require-sibling.js"); }),
                "./global-require-sibling.js", "global-require-sibling.js");
            // Repeated and different relative specifiers behave the same.
            expectResolvedAgainstAppRoot(
                errorOf(function () { mod.load("./global-require-sibling.js"); }),
                "./global-require-sibling.js", "global-require-sibling.js");
            expect(errorOf(function () { mod.load("../sub/global-require-sibling.js"); }))
                .toContain("Cannot find module '../sub/global-require-sibling.js'");
        });
    });

    it("resolves a non-relative specifier as any other require does", function (done) {
        withModule("non-relative.mjs", done, function (mod) {
            expect(mod.load("~/tests/esm/global-require/sub/global-require-sibling.js").tag)
                .toBe("global-require-sibling");
            expect(mod.load("ns:module")).toBe(require("ns:module"));
        });
    });

    it("leaves createRequire(import.meta.url) resolving against the module's folder",
       function (done) {
        withModule("create-require.mjs", done, function (mod) {
            expect(mod.load("./global-require-sibling.js").tag).toBe("global-require-sibling");
        });
    });

    it("resolves against the app root from a classic script an ES module created",
       function (done) {
        withModule("classic-caller.mjs", done, function (mod) {
            expectResolvedAgainstAppRoot(
                errorOf(function () { mod.load("./global-require-from-classic.js"); }),
                "./global-require-from-classic.js", "global-require-from-classic.js");
        });
    });

    it("resolves against the app root from a CommonJS module", function () {
        var caller = require("./esm/global-require/sub/commonjs-caller.js");
        expectResolvedAgainstAppRoot(
            errorOf(function () { caller.load("./global-require-from-commonjs.js"); }),
            "./global-require-from-commonjs.js", "global-require-from-commonjs.js");
    });
});

// `~` marks the app root; the separator after it is optional.
describe("app-root specifiers", function () {
    it("resolves ~/path", function () {
        expect(require("~/tests/esm/createrequire/target.js").tag).toBe("createrequire-target");
    });

    it("resolves ~path without a separator", function () {
        expect(require("~tests/esm/createrequire/target.js").tag).toBe("createrequire-target");
    });
});
