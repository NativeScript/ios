// ns:native and the ns:native/<platform>/<namespace> namespaces. The surface is
// declared in types/ns-native.d.ts and documented in docs/ns-builtin-modules.md.

var FIXTURES = "ns:native/ios/TestFixtures";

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
        expect(nsNative.namespace(FIXTURES)).toBe(ns);
        expect(nsNative.namespace("ns:native/visionos/TestFixtures")).toBe(ns);
        expect(nsNative.namespace("ns:native/tvos/TestFixtures")).toBe(ns);
        expect(nsNative.namespace("ns:native/macos/TestFixtures")).toBe(ns);
        expect(nsNative.namespace("ns:native/ios/Foundation")).not.toBe(ns);
        expect(require(FIXTURES)).toBe(ns);
        expect(require("ns:native/macos/TestFixtures")).toBe(ns);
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

    it("exports what its module declares and re-exports", function () {
        expect(nsNative.namespace("ns:native/ios/UIKit").NSString).toBe(NSString);
        expect(nsNative.namespace("ns:native/ios/UIKit").NSObject).toBe(NSObject);
        expect(nsNative.namespace("ns:native/ios/Foundation").NSString).toBe(NSString);
        expect(nsNative.namespace("ns:native/ios/CoreLocation").CLLocation).toBe(CLLocation);
        expect(nsNative.namespace(FIXTURES).UIView).toBe(UIView);
    });

    it("reads undefined for a name its module neither declares nor re-exports", function () {
        var foundation = nsNative.namespace("ns:native/ios/Foundation");
        expect(foundation.UIView).toBeUndefined();
        expect("UIView" in foundation).toBe(false);
        expect(nsNative.namespace("ns:native/ios/ObjectiveC").NSString).toBeUndefined();
        expect(nsNative.namespace(FIXTURES).TNSNoSuchSymbol).toBeUndefined();
        expect(nsNative.namespace(FIXTURES).TNSFunctionMissingAtRuntime).toBeUndefined();
        expect("TNSFunctionMissingAtRuntime" in nsNative.namespace(FIXTURES)).toBe(false);
    });

    describe("static inline C functions", function () {
        var coreGraphics = nsNative.namespace("ns:native/ios/CoreGraphics");
        var foundation = nsNative.namespace("ns:native/ios/Foundation");
        var uiKit = nsNative.namespace("ns:native/ios/UIKit");

        it("are exported where their module declares or re-exports them", function () {
            ["CGPointMake", "CGRectMake", "CGSizeMake", "CGVectorMake"].forEach(function (name) {
                expect(typeof coreGraphics[name]).toBe("function");
                expect(name in coreGraphics).toBe(true);
            });
            expect(typeof foundation.NSMakeRange).toBe("function");
            expect(typeof uiKit.UIEdgeInsetsMake).toBe("function");
            expect(uiKit.CGRectMake).toBe(coreGraphics.CGRectMake);
            expect(nsNative.resolve("ns:native/ios/CoreGraphics/CGVectorMake")).toBe(coreGraphics.CGVectorMake);
            expect(nsNative.namespace("ns:native/ios/ObjectiveC").CGRectMake).toBeUndefined();
        });

        it("call the native implementation", function () {
            var rect = coreGraphics.CGRectMake(1, 2, 3, 4);
            expect(CGRect.equals(rect, { origin: { x: 1, y: 2 }, size: { width: 3, height: 4 } })).toBe(true);

            var vector = coreGraphics.CGVectorMake(5, 6);
            expect([vector.dx, vector.dy]).toEqual([5, 6]);

            var range = foundation.NSMakeRange(2, 3);
            expect(foundation.NSMaxRange(range)).toBe(5);
            expect(foundation.NSLocationInRange(4, range)).toBe(true);
            expect(foundation.NSLocationInRange(5, range)).toBe(false);

            var inset = uiKit.UIEdgeInsetsInsetRect(coreGraphics.CGRectMake(0, 0, 10, 10), uiKit.UIEdgeInsetsMake(1, 2, 3, 4));
            expect(CGRect.equals(inset, { origin: { x: 2, y: 1 }, size: { width: 4, height: 6 } })).toBe(true);
        });

        it("pass a missing argument as zero and drop extra ones", function () {
            var zero = { origin: { x: 1, y: 0 }, size: { width: 0, height: 0 } };
            expect(CGRect.equals(coreGraphics.CGRectMake(1), zero)).toBe(true);
            var rect = coreGraphics.CGRectMake(1, 2, 3, 4, 5);
            expect(CGRect.equals(rect, { origin: { x: 1, y: 2 }, size: { width: 3, height: 4 } })).toBe(true);
        });

        it("are the globals of the same name", function () {
            expect(CGPointMake).toBe(coreGraphics.CGPointMake);
            expect(CGRectMake).toBe(coreGraphics.CGRectMake);
            expect(CGSizeMake).toBe(coreGraphics.CGSizeMake);
            expect(CGVectorMake).toBe(coreGraphics.CGVectorMake);
            expect(NSMakeRange).toBe(foundation.NSMakeRange);
            expect(UIEdgeInsetsMake).toBe(uiKit.UIEdgeInsetsMake);
            expect(NSMaxRange(NSMakeRange(1, 1))).toBe(2);
        });

        it("are left out of the metadata in a module without wrappers", function () {
            expect(function () {
                nsNative.resolve(FIXTURES + "/TNSStaticInlineAdd");
            }).toThrowError(/TNSStaticInlineAdd.*not in this app's metadata/);
            expect(typeof TNSStaticInlineAdd).toBe("undefined");
        });
    });

    it("resolves nothing in a namespace the metadata lacks", function () {
        var ns = nsNative.namespace("ns:native/ios/NoSuchFramework");
        expect(nsNative.namespace("ns:native/visionos/NoSuchFramework")).toBe(ns);
        expect(ns.NSString).toBeUndefined();
        expect("NSString" in ns).toBe(false);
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

    it("rejects deleting a member nothing has read yet", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(outcome(function () {
            "use strict";
            delete ns.functionWithCharPtr;
        })).toBe("TypeError");
        expect(delete ns.functionWithFloatPtr).toBe(false);
        expect(Reflect.deleteProperty(ns, "functionWithShortPtr")).toBe(false);
        expect(delete ns.TNSNoSuchSymbol).toBe(true);
        expect(ns.functionWithCharPtr).toBe(functionWithCharPtr);
        expect(ns.functionWithFloatPtr).toBe(functionWithFloatPtr);
        expect(ns.functionWithShortPtr).toBe(functionWithShortPtr);
    });

    it("rejects index writes", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(outcome(function () {
            "use strict";
            ns[0] = 1;
        })).toBe("TypeError");
        expect(outcome(function () { ns[1] = 1; })).toBe("ok");
        expect(outcome(function () { Object.defineProperty(ns, "2", { value: 1 }); })).toBe("TypeError");
        expect(Reflect.defineProperty(ns, 3, { value: 1 })).toBe(false);
        expect(ns[0]).toBeUndefined();
        expect(ns[1]).toBeUndefined();
        expect(0 in ns).toBe(false);
        expect(Object.getOwnPropertyNames(ns).filter(function (key) { return /^\d+$/.test(key); })).toEqual([]);
    });

    it("keeps its prototype", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(Object.getPrototypeOf(ns)).toBe(Object.prototype);
        expect(outcome(function () { Object.setPrototypeOf(ns, { functionWithIntPtr: 1 }); })).toBe("TypeError");
        expect(Reflect.setPrototypeOf(ns, null)).toBe(false);
        expect(ns.functionWithIntPtr).toBe(functionWithIntPtr);
    });

    it("matches a name exactly, embedded NULs included", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(ns["TNSApi\0suffix"]).toBeUndefined();
        expect("TNSApi\0suffix" in ns).toBe(false);
        expect(nsNative.tryResolve(FIXTURES + "/TNSApi\0suffix")).toBeUndefined();
        expect(function () {
            nsNative.resolve(FIXTURES + "/TNSApi\0suffix");
        }).toThrowError(/not in this app's metadata/);
        expect(nsNative.resolve(FIXTURES + "/TNSApi")).toBe(TNSApi);
    });

    it("reads a class the binary lacks as undefined", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(ns.TNSClassMissingAtRuntime).toBeUndefined();
        expect("TNSClassMissingAtRuntime" in ns).toBe(false);
        expect(nsNative.tryResolve(FIXTURES + "/TNSClassMissingAtRuntime")).toBeUndefined();
    });

    it("survives the runtime's generic consumers", function (done) {
        var ns = nsNative.namespace(FIXTURES);
        var util = require("ns:util");
        expect(outcome(function () { console.log(ns); })).toBe("ok");
        expect(outcome(function () { util.inspect(ns); })).toBe("ok");
        expect(String(ns)).toBe("[object Object]");
        expect(JSON.stringify(ns)).toBe("{}");
        (async function () { return ns; })().then(function (value) {
            expect(value).toBe(ns);
            done();
        }, function (error) {
            fail("awaiting a namespace object should not reject: " + error);
            done();
        });
    });

    it("loads through every require entry point", function () {
        var nsModule = require("ns:module");
        var scopedRequire = nsModule.createRequire(__filename);
        expect(scopedRequire(FIXTURES)).toBe(nsNative.namespace(FIXTURES));
        expect(require.resolve(FIXTURES)).toBe(FIXTURES);
        expect(scopedRequire.resolve("ns:native/visionos/TestFixtures")).toBe("ns:native/visionos/TestFixtures");
    });

    it("keeps resolving when used as a prototype", function () {
        var derived = Object.create(nsNative.namespace("ns:native/ios/Foundation"));
        expect(derived.NSArray).toBe(NSArray);
    });

    it("reads every name of another platform as undefined", function () {
        var ns = nsNative.namespace("ns:native/android/android.widget");
        expect(nsNative.namespace("ns:native/android/android.widget")).toBe(ns);
        expect(ns.TextView).toBeUndefined();
        expect("TextView" in ns).toBe(false);
        expect(nsNative.namespace("ns:native/android/TestFixtures").TNSApi).toBeUndefined();
    });

    it("leaves names generic code probes undefined", function () {
        var ns = nsNative.namespace(FIXTURES);
        expect(ns.then).toBeUndefined();
        expect(ns.toJSON).toBeUndefined();
        expect(ns.__esModule).toBeUndefined();
        expect(ns[Symbol.toPrimitive]).toBeUndefined();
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
            expect(function () {
                nsNative.resolve(FIXTURES + "/TNSFunctionMissingAtRuntime");
            }).toThrowError(/TNSFunctionMissingAtRuntime.*in this app's metadata but missing at runtime/);
            expect(function () {
                nsNative.resolve(FIXTURES + "/TNSClassMissingAtRuntime");
            }).toThrowError(/TNSClassMissingAtRuntime.*missing at runtime/);
            expect(function () {
                nsNative.resolve(FIXTURES + "/TNSInterfaceNeverAvailable");
            }).toThrowError(/TNSInterfaceNeverAvailable.*not available on this OS version/);
            expect(function () {
                nsNative.resolve("ns:native/ios/Foundation/UIView");
            }).toThrowError(/'UIView' is not exported by 'ns:native\/ios\/Foundation'/);
            expect(function () {
                nsNative.resolve("ns:native/ios/NoSuchFramework/NSString");
            }).toThrowError(/'ns:native\/ios\/NoSuchFramework' is not a namespace in this app's metadata/);
            expect(nsNative.tryResolve("ns:native/ios/Foundation/UIView")).toBeUndefined();
            expect(nsNative.tryResolve("ns:native/ios/NoSuchFramework/NSString")).toBeUndefined();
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
                expect(modules[0].default).toBe(nsNative.namespace(FIXTURES));
                expect(Object.keys(modules[0])).toEqual(["default"]);
                expect(modules[1]).toBe(modules[0]);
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
                expect(module.fixtures).toBe(nsNative.namespace(FIXTURES));
                expect(module.fixturesNamespace.default).toBe(module.fixtures);
                expect(module.visionosFixtures).toBe(module.fixtures);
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
            expect(event.data).toEqual({ mismatches: [], missIsUndefined: true });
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
