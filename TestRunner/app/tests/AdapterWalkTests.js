const { raisesGlobalErrors } = require("../Infrastructure/Jasmine/globalErrorSpy");

// Native code walking the NSArray or NSDictionary that stands in for a JS
// collection.
describe("Native walks of a collection adapter", function () {
    function keysOf(value, step) {
        return Array.from(TNSTestNativeCallbacks.keysOfStep(value, step || function () { }));
    }

    function nsNullAsNull(objects) {
        return Array.from(objects, function (object) {
            return object instanceof NSNull ? null : object;
        });
    }

    function objectsOf(value, start, count) {
        return nsNullAsNull(TNSTestNativeCallbacks.objectsOfFromCount(value, start, count));
    }

    function range(count) {
        return Array.from({ length: count }, function (_, i) { return i; });
    }

    // Runs body() and returns how many uncaught errors mentioning `text` were
    // reported by the next turn.
    function reportsOf(text, body, done) {
        var reports = 0;
        function onError(event) {
            if (String(event.message).indexOf(text) !== -1) {
                reports++;
            }
        }
        globalThis.addEventListener("error", onError);
        body();
        setTimeout(function () {
            globalThis.removeEventListener("error", onError);
            done(reports);
        });
    }

    describe("over an array's elements", function () {
        it("read every element of an array longer than one Locker section", function () {
            var values = range(2000);
            expect(objectsOf(values, 0, 2000)).toEqual(values);
            expect(objectsOf(values, 700, 900)).toEqual(values.slice(700, 1600));
            expect(Array.from(NSArray.arrayWithArray(values))).toEqual(values);
        });

        it("read indexes past the end, holes and null as NSNull", function () {
            expect(objectsOf([1, , null, undefined, 2], 0, 8))
                .toEqual([1, null, null, null, 2, null, null, null]);
            expect(objectsOf([1], 5, 2)).toEqual([null, null]);
            expect(objectsOf([1], 0, 0)).toEqual([]);
            [0, 1, 2, 7].forEach(function (index) {
                expect(TNSTestNativeCallbacks.arrayHasNSNullAt([null, undefined, , 1], index)).toBe(true);
            });
            expect(TNSTestNativeCallbacks.arrayHasNSNullAt([null, undefined, , 1], 3)).toBe(false);
        });

        it("copy and join an array with missing elements", function () {
            var joined = "1,<null>,<null>,<null>,2";
            expect(Array.from(TNSTestNativeCallbacks.joinsOf([1, , null, undefined, 2])))
                .toEqual([joined, joined]);
            expect(NSArray.arrayWithArray([null, 1]).count).toBe(2);
        });

        it("see an element's getter change the array", function () {
            var shrinking = [1, 2, 3, 4];
            Object.defineProperty(shrinking, 1, {
                get: function () {
                    shrinking.length = 3;
                    return "shrunk";
                }
            });
            expect(objectsOf(shrinking, 0, 4)).toEqual([1, "shrunk", 3, null]);
        });

        it("keep every fresh object alive until the caller is done", function () {
            var count = 600;
            var values = range(count).map(function (i) { return "element " + i; });
            Object.defineProperty(values, count - 1, {
                get: function () {
                    __collect();
                    return { last: true };
                }
            });
            var objects = objectsOf(values, 0, count);
            expect(objects.slice(0, -1)).toEqual(values.slice(0, -1));
            expect(objects[count - 1].last).toBe(true);
        });

        it("report a throwing getter and read on", raisesGlobalErrors(function (done) {
            var values = [1, 2, 3];
            Object.defineProperty(values, 1, {
                get: function () { throw new Error("adapter-walk-getter"); }
            });
            reportsOf("adapter-walk-getter", function () {
                expect(objectsOf(values, 0, 3)).toEqual([1, null, 3]);
            }, function (reports) {
                expect(reports).toBe(1);
                done();
            });
        }));

        it("stop at a getter that escapes its exception", function () {
            var read = [];
            var values = range(4);
            [1, 2].forEach(function (index) {
                Object.defineProperty(values, index, {
                    get: function () {
                        read.push(index);
                        throw interop.escapeException(new Error("adapter-walk-escape"));
                    }
                });
            });
            expect(function () {
                objectsOf(values, 0, 4);
            }).toThrowError(/adapter-walk-escape/);
            expect(read).toEqual([1]);
            expect(objectsOf([7, 8], 0, 2)).toEqual([7, 8]);
        });
    });

    describe("over a dictionary's entries", function () {
        function entriesOf(value, count) {
            return nsNullAsNull(TNSTestNativeCallbacks.entriesOfCount(value, count));
        }

        it("read every entry of a dictionary larger than one Locker section", function () {
            var object = {};
            range(1300).forEach(function (i) { object["key" + i] = i; });
            var expected = Object.entries(object).flat();
            expect(entriesOf(object, 1300)).toEqual(expected);
            expect(entriesOf(new Map(Object.entries(object)), 1300)).toEqual(expected);
            expect(NSDictionary.dictionaryWithDictionary(object).count).toBe(1300);
        });

        it("read integer keys of an object", function () {
            expect(entriesOf({ 7: "seven", a: 1 }, 2)).toEqual(["7", "seven", "a", 1]);
        });

        it("read entries past the last key as NSNull", function () {
            expect(entriesOf({ a: 1 }, 3)).toEqual(["a", 1, null, null, null, null]);
            expect(entriesOf(new Map(), 1)).toEqual([null, null]);
        });

        it("read only as many entries as asked for", function () {
            expect(entriesOf({ a: 1, b: 2, c: 3 }, 2)).toEqual(["a", 1, "b", 2]);
        });

        it("copy a dictionary with null and undefined values", function () {
            [{ a: null, b: undefined, c: 1 }, new Map([["a", null], ["b", undefined], ["c", 1]])]
                .forEach(function (value) {
                    var copy = NSDictionary.dictionaryWithDictionary(value);
                    expect(copy.count).toBe(3);
                    expect(TNSTestNativeCallbacks.dictionaryHasNilFor(copy, "a")).toBe(false);
                    expect(TNSTestNativeCallbacks.dictionaryHasNilFor(copy, "b")).toBe(false);
                    expect(copy.objectForKey("c")).toBe(1);
                });
        });

        it("still look up a null or absent value as nil", function () {
            var value = { a: null, b: undefined, c: 1 };
            ["a", "b", "missing"].forEach(function (key) {
                expect(TNSTestNativeCallbacks.dictionaryHasNilFor(value, key)).toBe(true);
            });
            expect(TNSTestNativeCallbacks.dictionaryHasNilFor(value, "c")).toBe(false);
        });

        it("read a key a getter deletes as NSNull", function () {
            var object = { a: 1, get b() { delete object.c; return 2; }, c: 3 };
            expect(entriesOf(object, 3)).toEqual(["a", 1, "b", 2, "c", null]);
        });

        it("report a throwing getter and read on", raisesGlobalErrors(function (done) {
            var object = { a: 1, get b() { throw new Error("adapter-walk-value"); }, c: 3 };
            reportsOf("adapter-walk-value", function () {
                expect(entriesOf(object, 3)).toEqual(["a", 1, "b", null, "c", 3]);
            }, function (reports) {
                expect(reports).toBe(1);
                done();
            });
        }));

        it("stop at a getter that escapes its exception", function () {
            var read = [];
            function escaping(name) {
                return {
                    enumerable: true,
                    get: function () {
                        read.push(name);
                        throw interop.escapeException(new Error("adapter-walk-escape"));
                    }
                };
            }
            var object = Object.defineProperties({}, { a: escaping("a"), b: escaping("b") });
            expect(function () {
                entriesOf(object, 2);
            }).toThrowError(/adapter-walk-escape/);
            expect(read).toEqual(["a"]);
        });
    });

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
            reportsOf("adapter-walk-own-keys", function () {
                expect(keysOf(proxy)).toEqual([]);
            }, function (reports) {
                expect(reports).toBe(1);
                done();
            });
        }));
    });
});
