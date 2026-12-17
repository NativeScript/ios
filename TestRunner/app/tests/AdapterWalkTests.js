const { raisesGlobalErrors } = require("../Infrastructure/Jasmine/globalErrorSpy");

// Native code walking the NSDictionary that stands in for a JS collection.
describe("Native walks of a collection adapter", function () {
    function keysOf(value, step) {
        return Array.from(TNSTestNativeCallbacks.keysOfStep(value, step || function () { }));
    }

    describe("over a dictionary's keys", function () {
        it("return every key of an object and of a Map", function () {
            expect(keysOf({ a: 1, b: 2, 3: 3 })).toEqual(["3", "a", "b"]);
            expect(keysOf(new Map([["a", 1], ["b", 2]]))).toEqual(["a", "b"]);
            expect(keysOf({})).toEqual([]);
            expect(keysOf(new Map())).toEqual([]);
        });

        it("return the keys present when the walk started", function () {
            var object = { a: 1, b: 2, c: 3 };
            expect(keysOf(object, function (key) {
                delete object[key];
                object["added after " + key] = 1;
            })).toEqual(["a", "b", "c"]);

            var map = new Map([["a", 1], ["b", 2], ["c", 3]]);
            expect(keysOf(map, function (key) {
                map.delete(key);
                map.set("added after " + key, 1);
            })).toEqual(["a", "b", "c"]);
        });

        it("run a proxy's ownKeys trap once", function () {
            var calls = 0;
            var proxy = new Proxy({ a: 1, b: 2, c: 3 }, {
                ownKeys: function (target) {
                    calls++;
                    return Reflect.ownKeys(target);
                }
            });
            expect(keysOf(proxy)).toEqual(["a", "b", "c"]);
            expect(calls).toBe(1);
        });

        it("read a Map key that cannot become a string as an empty one", function () {
            var key = { toString: function () { throw new Error("no string"); } };
            expect(keysOf(new Map([["a", 1], [key, 2], ["b", 3]]))).toEqual(["a", "", "b"]);
        });

        it("end without keys when a proxy's ownKeys trap throws", raisesGlobalErrors(function (done) {
            var proxy = new Proxy({ a: 1 }, {
                ownKeys: function () { throw new Error("adapter-walk-own-keys"); }
            });
            var reports = 0;
            function onError(event) {
                if (String(event.message).indexOf("adapter-walk-own-keys") !== -1) {
                    reports++;
                }
            }
            globalThis.addEventListener("error", onError);
            expect(keysOf(proxy)).toEqual([]);
            setTimeout(function () {
                globalThis.removeEventListener("error", onError);
                expect(reports).toBe(1);
                done();
            });
        }));
    });
});
