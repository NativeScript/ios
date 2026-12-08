// ns:native and the ns:native/<platform>/<namespace> namespaces. The surface is
// declared in types/ns-native.d.ts and documented in docs/ns-builtin-modules.md.

var FIXTURES = "ns:native/ios/TestFixtures";

// Namespace objects never go through matchers: Jasmine probes the values it
// formats for hooks (jasmineToString, asymmetricMatch, ...), and a namespace
// object answers every probed name with a throwing stub.
function same(a, b) {
    return a === b;
}

function outcome(fn) {
    try {
        fn();
        return "ok";
    } catch (error) {
        return error && error.constructor ? error.constructor.name : String(error);
    }
}

describe("ns:native", function () {
    var nsNative = require("ns:native");

    it("exposes exactly the declared surface", function () {
        expect(Object.keys(nsNative).sort()).toEqual(["namespace", "resolve", "tryResolve"]);
        expect(Object.isFrozen(nsNative)).toBe(true);
        expect(require("ns:native")).toBe(nsNative);
    });

    it("returns one object per namespace, whatever the Apple spelling", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(same(nsNative.namespace(FIXTURES), ns)).toBe(true);
        expect(same(nsNative.namespace("ns:native/visionos/TestFixtures"), ns)).toBe(true);
        expect(same(nsNative.namespace("ns:native/macos/TestFixtures"), ns)).toBe(true);
        expect(same(nsNative.namespace("ns:native/ios/Foundation"), ns)).toBe(false);
        expect(same(require(FIXTURES), ns)).toBe(true);
        expect(same(require("ns:native/macos/TestFixtures"), ns)).toBe(true);
    });

    it("hands out the global object for every kind of entry", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(ns.TNSApi).toBe(TNSApi);
        expect(ns.TNSBaseProtocol1).toBe(TNSBaseProtocol1);
        expect(ns.functionWithInt).toBe(functionWithInt);
        expect(ns.TNSSimpleStruct).toBe(TNSSimpleStruct);
        expect(ns.TNSEnums).toBe(TNSEnums);
        expect(ns.TNSConstant).toBe("TNSConstant");
        expect(ns.functionWithInt(5)).toBe(5);
    });

    it("resolves a name another module declares", function () {
        expect(nsNative.namespace("ns:native/ios/UIKit").NSObject).toBe(NSObject);
        expect(nsNative.namespace("ns:native/ios/Foundation").NSString).toBe(NSString);
    });

    it("resolves shared namespaces against this platform", function () {
        expect(nsNative.namespace("ns:native/shared/TestFixtures").TNSApi).toBe(TNSApi);
    });

    it("memoizes classes as read-only, hidden own properties", function () {
        var ns = nsNative.namespace(FIXTURES);
        var value = ns.TNSPrimitives;
        var descriptor = Object.getOwnPropertyDescriptor(ns, "TNSPrimitives");
        expect(descriptor.value).toBe(value);
        expect(descriptor.writable).toBe(false);
        expect(descriptor.enumerable).toBe(false);
        expect(descriptor.configurable).toBe(false);
        expect(Object.keys(ns)).toEqual([]);
        expect(Object.getOwnPropertyNames(ns)).toContain("TNSPrimitives");
    });

    it("reports presence through in", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect("TNSApi" in ns).toBe(true);
        expect("functionWithDouble" in ns).toBe(true);
        expect("TNSNoSuchSymbol" in ns).toBe(false);
        expect("TNSFunctionMissingAtRuntime" in ns).toBe(false);
    });

    it("rejects writes", function () {
        "use strict";
        var ns = nsNative.namespace(FIXTURES);
        expect(ns.TNSApi).toBe(TNSApi);
        expect({
            assignBound: outcome(function () { ns.TNSApi = 1; }),
            assignNew: outcome(function () { ns.somethingNew = 1; }),
            defineNew: outcome(function () { Object.defineProperty(ns, "somethingNew", { value: 1 }); }),
            reflectDefineNew: Reflect.defineProperty(ns, "somethingNew", { value: 1 }),
            deleteBound: outcome(function () { delete ns.TNSApi; }),
            freeze: outcome(function () { Object.freeze(ns); }),
            preventExtensions: outcome(function () { Object.preventExtensions(ns); }),
        }).toEqual({
            assignBound: "TypeError",
            assignNew: "TypeError",
            defineNew: "TypeError",
            reflectDefineNew: false,
            deleteBound: "TypeError",
            freeze: "TypeError",
            preventExtensions: "TypeError",
        });
        expect(ns.TNSApi).toBe(TNSApi);
        expect("somethingNew" in ns).toBe(false);
    });

    it("never lets a write shadow a member nothing has read yet", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(outcome(function () {
            "use strict";
            ns.functionWithUShort = 1;
        })).toBe("TypeError");
        expect(outcome(function () { ns.functionWithULong = 1; })).toBe("ok");
        expect(outcome(function () {
            Object.defineProperty(ns, "functionWithUChar", { value: 1 });
        })).toBe("TypeError");
        expect(ns.functionWithUShort).toBe(functionWithUShort);
        expect(ns.functionWithULong).toBe(functionWithULong);
        expect(ns.functionWithUChar).toBe(functionWithUChar);
    });

    it("survives the runtime's generic consumers", function (done) {
        var ns = nsNative.namespace(FIXTURES);
        var util = require("ns:util");
        expect(outcome(function () { console.log(ns); })).toBe("ok");
        expect(outcome(function () { util.inspect(ns); })).toBe("ok");
        expect(String(ns)).toBe("[object Object]");
        expect(JSON.stringify(ns)).toBe("{}");
        (async function () { return ns; })().then(function (value) {
            expect(same(value, ns)).toBe(true);
            done();
        }, function (error) {
            fail("awaiting a namespace object should not reject: " + error);
            done();
        });
    });

    it("loads through every require entry point", function () {
        var nsModule = require("ns:module");
        var scopedRequire = nsModule.createRequire(__filename);
        expect(same(scopedRequire(FIXTURES), nsNative.namespace(FIXTURES))).toBe(true);
        expect(require.resolve(FIXTURES)).toBe(FIXTURES);
        expect(scopedRequire.resolve("ns:native/visionos/TestFixtures")).toBe("ns:native/visionos/TestFixtures");
    });

    it("keeps resolving when used as a prototype", function () {
        var derived = Object.create(nsNative.namespace("ns:native/ios/Foundation"));
        expect(derived.NSArray).toBe(NSArray);
    });

    describe("absent symbols", function () {
        it("read as a stub that throws only when used", function () {
            var ns = nsNative.namespace(FIXTURES);
            var stub = ns.TNSNoSuchSymbol;
            expect(typeof stub).toBe("function");
            expect(ns.TNSNoSuchSymbol).toBe(stub);
            var message = /"?TNSNoSuchSymbol"?.*ns:native\/ios\/TestFixtures.*not in this app's metadata/;
            expect(function () { stub(); }).toThrowError(message);
            expect(function () { new stub(); }).toThrowError(message);
            expect(function () { return stub.alloc; }).toThrowError(message);
            expect(function () { return {} instanceof stub; }).toThrowError(message);
            expect(Object.getOwnPropertyDescriptor(ns, "TNSNoSuchSymbol")).toBeUndefined();
        });

        it("cover a C function the process lacks", function () {
            var stub = nsNative.namespace(FIXTURES).TNSFunctionMissingAtRuntime;
            expect(typeof stub).toBe("function");
            expect(function () { stub(); }).toThrowError(/TNSFunctionMissingAtRuntime/);
        });

        it("leave probe names undefined", function () {
            var ns = nsNative.namespace(FIXTURES);
            expect(ns.then).toBeUndefined();
            expect(ns.toJSON).toBeUndefined();
            expect(ns.__esModule).toBeUndefined();
            expect(ns[Symbol.toPrimitive]).toBeUndefined();
        });

        it("make every name of another platform a stub", function () {
            var ns = nsNative.namespace("ns:native/android/android.widget");
            expect(same(nsNative.namespace("ns:native/android/android.widget"), ns)).toBe(true);
            expect("TextView" in ns).toBe(false);
            expect(typeof ns.TextView).toBe("function");
            expect(function () { new ns.TextView(); }).toThrowError(/'?TextView'?.*not available on ios/);
            expect(nsNative.namespace("ns:native/android/TestFixtures").TNSApi).not.toBe(TNSApi);
        });
    });

    describe("resolve and tryResolve", function () {
        it("return the global object", function () {
            expect(nsNative.resolve(FIXTURES + "/TNSApi")).toBe(TNSApi);
            expect(nsNative.resolve("ns:native/visionos/TestFixtures/TNSSimpleStruct")).toBe(TNSSimpleStruct);
            expect(nsNative.tryResolve(FIXTURES + "/TNSEnums")).toBe(TNSEnums);
            expect(nsNative.tryResolve("ns:native/ios/UIKit/NSObject")).toBe(NSObject);
            expect(nsNative.resolve(FIXTURES + "/TNSConstant")).toBe("TNSConstant");
        });

        it("disagree only on a miss", function () {
            expect(function () {
                nsNative.resolve(FIXTURES + "/TNSNoSuchSymbol");
            }).toThrowError(/TNSNoSuchSymbol.*not in this app's metadata/);
            expect(nsNative.tryResolve(FIXTURES + "/TNSNoSuchSymbol")).toBeUndefined();
            expect(nsNative.tryResolve(FIXTURES + "/TNSFunctionMissingAtRuntime")).toBeUndefined();
            expect(nsNative.tryResolve("ns:native/android/android.widget/TextView")).toBeUndefined();
            expect(function () {
                nsNative.resolve("ns:native/android/android.widget/TextView");
            }).toThrowError(/not available on ios/);
        });

        it("reject malformed specifiers", function () {
            [FIXTURES, "ns:native/ios", "ns:native", "ns:native/ios/TestFixtures/A/B",
                "ns:native/ios//TNSApi", "TestFixtures/TNSApi"].forEach(function (specifier) {
                expect(function () { nsNative.resolve(specifier); }).toThrowError(TypeError);
                expect(function () { nsNative.tryResolve(specifier); }).toThrowError(TypeError);
            });
            expect(function () { nsNative.resolve(); }).toThrowError(TypeError);
            expect(function () { nsNative.tryResolve(42); }).toThrowError(TypeError);
        });
    });

    describe("namespace()", function () {
        it("rejects malformed specifiers", function () {
            expect(function () { nsNative.namespace("ns:native/ios"); })
                .toThrowError(TypeError, /ns:native\/<platform>\/<namespace>/);
            expect(function () { nsNative.namespace("ns:native/ios/"); }).toThrowError(TypeError);
            expect(function () { nsNative.namespace("ns:native//UIKit"); }).toThrowError(TypeError);
            expect(function () { nsNative.namespace("ns:native/ios/UIKit/UIView"); })
                .toThrowError(TypeError, /names a single symbol.*resolve\(/);
            expect(function () { nsNative.namespace("UIKit"); }).toThrowError(TypeError);
            expect(function () { nsNative.namespace(); }).toThrowError(TypeError);
        });
    });

    describe("as modules", function () {
        it("make the namespace object the default export", function (done) {
            Promise.all([
                import(FIXTURES),
                import("ns:native/macos/TestFixtures"),
                import("ns:native"),
            ]).then(function (modules) {
                expect(same(modules[0].default, nsNative.namespace(FIXTURES))).toBe(true);
                expect(Object.keys(modules[0])).toEqual(["default"]);
                expect(same(modules[1], modules[0])).toBe(true);
                expect(modules[2].default).toBe(nsNative);
                expect(modules[2].namespace).toBe(nsNative.namespace);
                done();
            }, function (error) {
                fail("import of an ns:native namespace should resolve: " + error);
                done();
            });
        });

        it("resolve through a static import", function (done) {
            import("~/tests/esm/ns-native-import.mjs").then(function (module) {
                expect(same(module.fixtures, nsNative.namespace(FIXTURES))).toBe(true);
                expect(same(module.fixturesNamespace.default, module.fixtures)).toBe(true);
                expect(same(module.visionosFixtures, module.fixtures)).toBe(true);
                expect(module.api).toBe(TNSApi);
                expect(module.resolved).toBe(TNSSimpleStruct);
                done();
            }, function (error) {
                fail("static import of ns:native should resolve: " + error);
                done();
            });
        });

        it("reject a specifier that is not a namespace", function (done) {
            var specifiers = ["ns:native/ios", "ns:native/ios/TestFixtures/TNSApi", "ns:native/ios/"];
            Promise.all(specifiers.map(function (specifier) {
                return import(specifier).then(function () {
                    return specifier + " resolved";
                }, function (error) {
                    return error instanceof Error ? null : specifier + " rejected with " + error;
                });
            })).then(function (problems) {
                expect(problems.filter(Boolean)).toEqual([]);
                expect(function () { require("ns:native/ios"); }).toThrowError(/namespace/);
                expect(function () { require("ns:native/ios/TestFixtures/TNSApi"); })
                    .toThrowError(/names a single symbol/);
                done();
            });
        });
    });

    it("resolves the same way in a worker", function (done) {
        var worker = new Worker("./nsNativeIdentityWorker.js");
        worker.onmessage = function (event) {
            expect(event.data).toEqual({ mismatches: [], stubThrows: true });
            worker.terminate();
            done();
        };
        worker.onerror = function (event) {
            worker.terminate();
            fail("worker error: " + event.message);
            done();
        };
    });
});
