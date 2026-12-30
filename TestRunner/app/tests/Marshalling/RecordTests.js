describe(module.id, function () {
    afterEach(function () {
        TNSClearOutput();
        gc();
    });

    it("shares one prototype per struct type and keeps it read-only", function () {
        var fromNative = CGRectMake(1, 2, 3, 4);
        var fromJs = new CGRect({ origin: { x: 1, y: 2 }, size: { width: 3, height: 4 } });
        expect(Object.getPrototypeOf(fromNative)).toBe(CGRect.prototype);
        expect(Object.getPrototypeOf(fromJs)).toBe(CGRect.prototype);
        expect(fromNative instanceof CGRect).toBe(true);
        expect(fromJs instanceof CGRect).toBe(true);
        expect(Object.getPrototypeOf(fromNative.origin)).toBe(CGPoint.prototype);
        expect(fromNative.origin instanceof CGPoint).toBe(true);

        var descriptor = Object.getOwnPropertyDescriptor(CGRect, "prototype");
        expect(descriptor.writable).toBe(false);
        expect(function () { "use strict"; CGRect.prototype = {}; }).toThrow();
        expect(Object.getPrototypeOf(CGRectMake(0, 0, 0, 0))).toBe(CGRect.prototype);
    });

    it("SimpleRecord", function () {
        var record = new TNSSimpleStruct();
        expect(record instanceof TNSSimpleStruct).toBe(true);

        expect(record.x).toBe(0);
        expect(record.y).toBe(0);
    });

    it("SimpleRecordEqualsFastPath", function () {
        var record1 = new TNSSimpleStruct();
        var record2 = new TNSSimpleStruct();
        expect(TNSSimpleStruct.equals(record1, record2)).toBe(true);
    });

    it("SimpleRecordEqualsSlowPath", function () {
        var record1 = {x: 1, y: 2};
        var record2 = {x: 1, y: 2};
        expect(TNSSimpleStruct.equals(record1, record2)).toBe(true);
    });

    it("NestedRecordEqualsSlowPath1", function () {
        var record1 = new TNSNestedStruct();
        var record2 = {a: {x: 0, y: 0}, b: {x: 0, y: 0}};
        expect(TNSNestedStruct.equals(record1, record2)).toBe(true);
    });

    it("NestedRecordEqualsSlowPath2", function () {
        var record1 = {a: {x: 0, y: 0}, b: {x: 0, y: 0}};
        var record2 = {a: {x: 0, y: 0}, b: {x: 0, y: 0}};
        expect(TNSNestedStruct.equals(record1, record2)).toBe(true);
    });

    it("RecordConstructorLiteral", function () {
        var record = new TNSNestedStruct({a: {x: 1, y: 2}, b: {x: 3, y: 4}});
        TNSTestNativeCallbacks.recordsNestedStruct(record);
        expect(TNSGetOutput()).toBe('1 2 3 4');
    });

    it("NestedRecordSetter", function () {
        var rect = getRectStruct();
        rect.origin.y = 25;
        rect.size.height = 45;
        expect(rect.origin.x).toBe(10);
        expect(rect.origin.y).toBe(25);
        expect(rect.size.width).toBe(30);
        expect(rect.size.height).toBe(45);
    });

    it("NestedRecordGCRoot", function () {
        var size = null;
        (() => {
            var rect = getRectStruct();
            size = rect.size;
        })();
        gc();
        gc();

        expect(size.width).toBe(30);
        expect(size.height).toBe(40);
    });

    it("copies a struct returned from native", function () {
        var rect = getRectStruct();
        rect.size.width = 1;
        expect(getRectStruct().size.width).toBe(30);
    });

    it("returns the same view for repeated nested reads", function () {
        var rect = getRectStruct();
        expect(rect.size).toBe(rect.size);
        expect(rect.origin).toBe(rect.origin);
        expect(rect.size).not.toBe(getRectStruct().size);
    });

    it("writes through a held view in both directions", function () {
        var rect = getRectStruct();
        var size = rect.size;
        size.width = 5;
        expect(rect.size.width).toBe(5);

        rect.size = new CGSize({ width: 7, height: 8 });
        expect(size.width).toBe(7);
        expect(size.height).toBe(8);
        expect(CGRect.equals(rect, { origin: { x: 10, y: 20 }, size: { width: 7, height: 8 } })).toBe(true);
    });

    it("writes through views nested more than one level deep", function () {
        var record = TNSTestNativeCallbacks.recordsNestedAnonymousStruct({ x1: 1, y1: { x2: 2, y2: { x3: 3 } } });
        var inner = record.y1.y2;
        inner.x3 = 30;
        expect(record.y1.y2).toBe(inner);
        expect(record.y1.y2.x3).toBe(30);
    });

    it("keeps a deep view's root alive after the root and middle view are dropped", function () {
        var inner = null;
        (() => {
            var record = TNSTestNativeCallbacks.recordsNestedAnonymousStruct({ x1: 1, y1: { x2: 2, y2: { x3: 3 } } });
            inner = record.y1.y2;
        })();
        gc();
        gc();

        expect(inner.x3).toBe(3);
    });

    it("keeps struct storage alive as long as a struct object reaches it", function () {
        var size = getRectStruct().size;
        var pointer = interop.alloc(interop.sizeof(CGSize));
        var aliased = CGSize(pointer);
        aliased.width = 9;
        for (var i = 0; i < 20000; i++) {
            sink = getRectStruct().size.width + new CGPoint({ x: i, y: i }).x;
        }
        gc();
        gc();

        expect(size.width).toBe(30);
        expect(size.height).toBe(40);
        expect(aliased.width).toBe(9);
        expect(CGSize(pointer).width).toBe(9);
    });
    var sink = 0;

    it("zero-fills a struct constructed without an initializer", function () {
        var record = new TNSStructWithArray();
        expect(record.x).toBe(0);
        expect([record.arr[0], record.arr[1], record.arr[2], record.arr[3]]).toEqual([0, 0, 0, 0]);
    });

    it("collects roots together with their cached views", function () {
        for (var i = 0; i < 1000; i++) {
            var rect = getRectStruct();
            rect.origin.x = i;
            rect.size.width = i;
        }
        gc();
        gc();
        expect(getRectStruct().size.width).toBe(30);
    });

    it("exposes fields as own enumerable properties", function () {
        var point = new CGPoint({ x: 1, y: 2 });
        expect(Object.keys(point)).toEqual(["x", "y"]);
        expect(JSON.stringify(point)).toBe('{"x":1,"y":2}');
        expect(Object.keys(getRectStruct())).toEqual(["origin", "size"]);
        expect(delete point.x).toBe(false);
        expect(point.x).toBe(1);
    });

    it("gives a struct from native its complete constructor", function () {
        var record = getStructWith3Doubles();
        expect(typeof record.constructor.equals).toBe("function");
        expect(interop.sizeof(record.constructor)).toBe(24);
    });

    it("assigns struct fields from structs and plain objects", function () {
        var target = TNSTestNativeCallbacks.recordsNestedAnonymousStruct({ x1: 1, y1: { x2: 2, y2: { x3: 3 } } });
        var source = TNSTestNativeCallbacks.recordsNestedAnonymousStruct({ x1: 4, y1: { x2: 5, y2: { x3: 6 } } });
        var inner = target.y1;
        Object.assign(target, source);
        expect(target.x1).toBe(4);
        expect(inner.x2).toBe(5);
        expect(inner.y2.x3).toBe(6);

        var rect = getRectStruct();
        rect.size = { width: 1, height: 2 };
        expect(rect.size.width).toBe(1);
        expect(rect.size.height).toBe(2);
        expect(function () { rect.size = 5; }).toThrowError(TypeError);
    });

    it("leaves the memory of a pointer-backed struct to the pointer", function () {
        var pointer = interop.alloc(interop.sizeof(CGSize));
        (() => {
            var size = CGSize(pointer);
            size.width = 3;
        })();
        gc();
        gc();
        var again = CGSize(pointer);
        again.height = 4;
        expect(again.width).toBe(3);
        expect(again.height).toBe(4);
    });

    it("assigns pointer fields from pointers, references, structs and null", function () {
        var memory = interop.alloc(4);
        var simple = new TNSSimpleStruct({ x: 1, y: 2 });
        var next = new TNSStructWithPointers();
        var source = new TNSStructWithPointers();
        source.x = memory;
        source.y = simple;
        source.z = next;

        var target = new TNSStructWithPointers();
        Object.assign(target, source);
        expect(interop.handleof(target.x).toNumber()).toBe(memory.toNumber());
        expect(interop.handleof(target.y).toNumber()).toBe(interop.handleof(simple).toNumber());
        expect(target.y.value.x).toBe(1);
        expect(interop.handleof(target.z).toNumber()).toBe(interop.handleof(next).toNumber());
        expect(interop.handleof(source.x).toNumber()).toBe(memory.toNumber());

        var unbound = new interop.Reference(interop.types.int32, 5);
        target.x = unbound;
        expect(target.x.value).toBe(5);

        target.x = null;
        expect(target.x).toBe(null);
    });

    it("rejects values a pointer field cannot hold", function () {
        var record = new TNSStructWithPointers();
        var memory = interop.alloc(4);
        record.x = memory;

        expect(function () { record.x = "abc"; }).toThrowError(TypeError);
        expect(function () { record.x = 5; }).toThrowError(TypeError);
        expect(function () { record.x = {}; }).toThrowError(TypeError);
        expect(function () { Object.assign(record, { x: "abc" }); }).toThrowError(TypeError);
        expect(interop.handleof(record.x).toNumber()).toBe(memory.toNumber());

        var buffer = new ArrayBuffer(4);
        record.x = buffer;
        expect(record.x).not.toBe(null);

        record.y = { x: 7, y: 8 };
        expect(record.y.value.x).toBe(7);

        var rect = getRectStruct();
        expect(function () { rect.size = new ArrayBuffer(16); }).toThrowError(TypeError);
    });

    it("rejects a struct of another type assigned to a struct field", function () {
        var rect = getRectStruct();
        expect(function () { rect.size = new CGPoint({ x: 1, y: 2 }); }).toThrowError(TypeError);
        expect(function () { rect.size = getRectStruct(); }).toThrowError(TypeError);
        expect(rect.size.width).toBe(30);
        expect(rect.size.height).toBe(40);

        rect.size = new CGSize({ width: 5, height: 6 });
        expect(rect.size.width).toBe(5);
    });

    function nativeCopy(rect) {
        return NSValue.valueWithCGRect(rect).CGRectValue;
    }

    [
        ["without traps", {}],
        ["with Reflect traps", {
            get: function (t, k, r) { return Reflect.get(t, k, r); },
            set: function (t, k, v, r) { return Reflect.set(t, k, v, r); }
        }]
    ].forEach(function (testCase) {
        it("reads and writes struct fields through a Proxy " + testCase[0], function () {
            var rect = getRectStruct();
            var proxy = new Proxy(rect, testCase[1]);
            expect(proxy.origin.x).toBe(10);
            expect(proxy.size.height).toBe(40);

            proxy.origin.x = 1;
            proxy.size = { width: 2, height: 3 };
            var origin = new Proxy(rect.origin, testCase[1]);
            origin.y = 4;
            var direct = new Proxy(rect.size, testCase[1]);
            direct.height = 5;

            expect(rect.origin.x).toBe(1);
            expect(rect.origin.y).toBe(4);
            expect(rect.size.width).toBe(2);
            expect(rect.size.height).toBe(5);
            var copy = nativeCopy(rect);
            expect(copy.origin.x).toBe(1);
            expect(copy.origin.y).toBe(4);
            expect(copy.size.width).toBe(2);
            expect(copy.size.height).toBe(5);

            // The fields stay bound to the buffer after a write through a Proxy.
            proxy.size.width = 7;
            rect.size.height = 8;
            expect(nativeCopy(rect).size.width).toBe(7);
            expect(nativeCopy(rect).size.height).toBe(8);
            expect(Object.getOwnPropertyDescriptor(rect.size, "height").configurable).toBe(false);
        });
    });

    it("reaches methods on the struct prototype", function () {
        CGSize.prototype.area = function () {
            return this.width * this.height;
        };
        try {
            expect(getRectStruct().size.area()).toBe(1200);
            expect(new CGSize({ width: 2, height: 3 }).area()).toBe(6);
        } finally {
            delete CGSize.prototype.area;
        }
        expect(typeof getRectStruct().hasOwnProperty).toBe("function");
    });

    it("RecordConstructorPointer", function () {
        (function () {
            var size = interop.sizeof(TNSNestedStruct);
            expect(size).toBeGreaterThan(0);
            expect(size).toBe(2 * interop.sizeof(TNSSimpleStruct));
            var buffer = interop.alloc(size);
            var record = new TNSNestedStruct(buffer);
            TNSTestNativeCallbacks.recordsNestedStruct(record);
            expect(TNSGetOutput()).toBe('0 0 0 0');
        }());
        gc();
    });

    it("RecordFunctionPointer", function () {
        (function () {
            var size = interop.sizeof(TNSNestedStruct);
            expect(size).toBeGreaterThan(0);
            var buffer = interop.alloc(size);
            var record = TNSNestedStruct(buffer);
            TNSTestNativeCallbacks.recordsNestedStruct(record);
            expect(TNSGetOutput()).toBe('0 0 0 0');
            expect(interop.handleof(record)).toBe(buffer);
        }());
        gc();
    });

    it("SimpleStructWraper", function () {
        var record = new TNSSimpleStruct();
        record.x = 7;
        record.y = 8;

        var result = TNSTestNativeCallbacks.recordsSimpleStruct(record);
        expect(TNSGetOutput()).toBe('7 8');

        expect(result.x).toBe(record.x);
        expect(result.y).toBe(record.y);
    });

    it("SimpleStructLiteral", function () {
        var object = {
            x: 7,
            y: 8
        };

        var result = TNSTestNativeCallbacks.recordsSimpleStruct(object);
        expect(TNSGetOutput()).toBe('7 8');

        expect(result.x).toBe(object.x);
        expect(result.y).toBe(object.y);
    });

    it("recordsStruct16", function() {
        var object = { x: 1, y: 2, z: 3 };

        var result = TNSTestNativeCallbacks.recordsStruct16(object);
        expect(TNSGetOutput()).toBe('1 2 3');

        expect(result.x).toBe(object.x);
        expect(result.y).toBe(object.y);
        expect(result.z).toBe(object.z);
    });

    it("recordsStruct24", function() {
        var object = { x: 1, y: 2, z: 3 };

        var result = TNSTestNativeCallbacks.recordsStruct24(object);
        expect(TNSGetOutput()).toBe('1 2 3');

        expect(result.x).toBe(object.x);
        expect(result.y).toBe(object.y);
        expect(result.z).toBe(object.z);
    });

    it("recordsStruct32", function() {
        var object = { x: 1, y: 2, z: 3 };

        var result = TNSTestNativeCallbacks.recordsStruct32(object);
        expect(TNSGetOutput()).toBe('1 2 3');

        expect(result.x).toBe(object.x);
        expect(result.y).toBe(object.y);
        expect(result.z).toBe(object.z);
    });

    it("StructWithArray", function() {
        var object = {
            x: 1,
            arr: [2, 3, 4, 5],
        };

        TNSTestNativeCallbacks.recordsStructWithArray(object);
        expect(TNSGetOutput()).toBe('1 2 3 4 5');
    });

    it("NestedAnonymousStruct", function () {
        var object = {
            x1: 1,
            y1: {
                x2: 2,
                y2: {
                    x3: 3
                }
            }
        };

        var result = TNSTestNativeCallbacks.recordsNestedAnonymousStruct(object);
        expect(TNSGetOutput()).toBe('1 2 3');

        expect(result.x1).toBe(object.x1);
        expect(result.y1.x2).toBe(object.y1.x2);
        expect(result.y1.y2.x3).toBe(object.y1.y2.x3);
    });

    it("NSRangeMake", function () {
        expect(NSRange.equals(NSMakeRange(1, 2), {
            location: 1,
            length: 2
        })).toBe(true);
    });

    it("LinkedList", function () {
        var record = new TNSStructWithPointers();
        record.z = new TNSStructWithPointers();
        expect(record.z.value.z).toBe(null);
    });

    it("simpleStructWithConstArray", function(){
        //{.x1 = 100, .y1 = {{.x2 = 10, .x3 = 20}, {.x2 = 30, .x3 = 40}}}
       var struct = getSimpleStruct();
       expect(struct.x1).toBe(100);
       expect(struct.y1[0].x2).toBe(10);
       expect(struct.y1[0].x3).toBe(20);
       expect(struct.y1[1].x2).toBe(30);
       expect(struct.y1[1].x3).toBe(40);
    });

    it("complexStructWithConstArray", function(){
        //{.x1 = 100, .y1 = {{.x2 = 10, .y2 = {.x3 = {1, 2}}},{.x2 = 20, .y2 = {.x3 = {3, 4}}}}};
        var struct = getComplexStruct();
        expect(struct.x1).toBe(100);
        expect(struct.y1[0].x2).toBe(10);
        expect(struct.y1[0].y2.x3[0]).toBe(1);
        expect(struct.y1[0].y2.x3[1]).toBe(2);
        expect(struct.y1[1].x2).toBe(20);
        expect(struct.y1[1].y2.x3[0]).toBe(3);
        expect(struct.y1[1].y2.x3[1]).toBe(4);
       expect(struct.x4).toBe(123456);
    });

     it("getStructWith2Floats", function(){
        var struct = getStructWith2Floats();
        expect(struct.f1.toFixed(4)).toBe(1.2345.toFixed(4));
        expect(struct.f2.toFixed(4)).toBe(2.3456.toFixed(4));
     });

     it("getStructWith2Doubles", function(){
        var struct = getStructWith2Doubles();
        expect(struct.d1.toFixed(4)).toBe(1.2345.toFixed(4));
        expect(struct.d2.toFixed(4)).toBe(2.3456.toFixed(4));
      });

     it("getStructWith3Floats", function(){
        var struct = getStructWith3Floats();
        expect(struct.f1.toFixed(4)).toBe(1.2345.toFixed(4));
        expect(struct.f2.toFixed(4)).toBe(2.3456.toFixed(4));
        expect(struct.f3.toFixed(4)).toBe(3.4567.toFixed(4));
      });

     it("getStructWith3Doubles", function(){
        var struct = getStructWith3Doubles();
        expect(struct.d1.toFixed(4)).toBe(1.2345.toFixed(4));
        expect(struct.d2.toFixed(4)).toBe(2.3456.toFixed(4));
        expect(struct.d3.toFixed(4)).toBe(3.4567.toFixed(4));
      });

     it("getStructWith4Floats", function(){
        var struct = getStructWith4Floats();
        expect(struct.f1.toFixed(4)).toBe(1.2345.toFixed(4));
        expect(struct.f2.toFixed(4)).toBe(2.3456.toFixed(4));
        expect(struct.f3.toFixed(4)).toBe(3.4567.toFixed(4));
        expect(struct.f4.toFixed(4)).toBe(4.5678.toFixed(4));
     });

     it("getStructWith4Doubles", function(){
        var struct = getStructWith4Doubles();
        expect(struct.d1.toFixed(4)).toBe(1.2345.toFixed(4));
        expect(struct.d2.toFixed(4)).toBe(2.3456.toFixed(4));
        expect(struct.d3.toFixed(4)).toBe(3.4567.toFixed(4));
        expect(struct.d4.toFixed(4)).toBe(4.5678.toFixed(4));
     });

    it("structWithFloatAndDouble", function(){
        var struct = getStructWithFloatAndDouble();
        expect(struct.fl.toFixed(2)).toBe(3.14.toFixed(2));
        expect(struct.dbl.toFixed(3)).toBe(1.414.toFixed(3));
    });

    it("ComplexStruct", function() {
        var object = {
            x1: 1,
            y1: [{
                x2: 2,
                y2: {
                    x3: [3, 4],
                },
            }, {
                x2: 5,
                y2: {
                    x3: [6, 7],
                },
            }],
        };

        TNSTestNativeCallbacks.recordsComplexStruct(object);
        expect(TNSGetOutput()).toBe('1 2 3 4 5 6 7');
    });

    it("Marshaling struct as anonymous object from javascript callback", () => {
        const actual = getStructFromCallback(new interop.FunctionReference(() => {
            return {
                origin: {
                    x: 100,
                    y: 200
                },
                size: {
                    width: 300,
                    height: 400
                }
            }
        }));

        expect(actual instanceof CGRect).toBe(true);
        expect(actual.origin.x).toBe(100);
        expect(actual.origin.y).toBe(200);
        expect(actual.size.width).toBe(300);
        expect(actual.size.height).toBe(400);
    });

    it("Marshaling struct from javascript callback", () => {
        const actual = getStructFromCallback(new interop.FunctionReference(() => {
            return CGRectMake(100, 200, 300, 400);
        }));

        expect(actual instanceof CGRect).toBe(true);
        expect(actual.origin.x).toBe(100);
        expect(actual.origin.y).toBe(200);
        expect(actual.size.width).toBe(300);
        expect(actual.size.height).toBe(400);
    });

    it("Marshalling struct pointers", () => {
        let obj = { x: 1, y: 2 };
        TNSTestNativeCallbacks.recordsPointer(obj);
        expect(TNSGetOutput()).toBe("1 2");
        TNSClearOutput();

        obj = new TNSSimpleStruct();
        obj.x = 1;
        obj.y = 2;
        TNSTestNativeCallbacks.recordsPointer(obj);
        expect(TNSGetOutput()).toBe("1 2");
    });

    it("Marshalling struct pointers from object literals repeatedly", () => {
        for (let i = 0; i < 1000; i++) {
            const echoed = TNSTestNativeCallbacks.recordsPointerEcho({ x: i, y: i + 1 });
            expect(echoed instanceof TNSSimpleStruct).toBe(true);
            expect(echoed.x).toBe(i);
            expect(echoed.y).toBe(i + 1);
        }
    });

    it("Marshalling struct pointers from a wrapped struct leaves the wrapper's buffer intact", () => {
        const record = new TNSSimpleStruct();
        record.x = 3;
        record.y = 4;

        for (let i = 0; i < 100; i++) {
            const echoed = TNSTestNativeCallbacks.recordsPointerEcho(record);
            expect(echoed.x).toBe(3);
            expect(echoed.y).toBe(4);
        }

        expect(record.x).toBe(3);
        expect(record.y).toBe(4);
    });

    it("Marshalling struct pointers from an interop.Reference leaves the reference readable", () => {
        const record = new TNSSimpleStruct();
        record.x = 5;
        record.y = 6;

        const reference = new interop.Reference(record);

        const echoed = TNSTestNativeCallbacks.recordsPointerEcho(reference);
        expect(echoed.x).toBe(5);
        expect(echoed.y).toBe(6);

        expect(reference.value.x).toBe(5);
        expect(reference.value.y).toBe(6);
    });

    it("Marshalling structs by value from object literals repeatedly", () => {
        for (let i = 0; i < 1000; i++) {
            const echoed = TNSTestNativeCallbacks.recordsSimpleStruct({ x: i, y: i + 1 });
            expect(echoed.x).toBe(i);
            expect(echoed.y).toBe(i + 1);
        }
    });

    it("reads, writes and passes packed structs", function () {
        expect(interop.sizeof(TNSPackedStruct)).toBe(19);
        var record = getPackedStruct();
        expect([record.a, record.b, record.c, record.inner.d, record.inner.e]).toEqual([1, 2.5, 3, 4, 5]);
        expect(sumPackedStruct(record)).toBe(15.5);
        record.b = 100;
        record.inner.e = 70000;
        expect(sumPackedStruct(record)).toBe(70108);
        expect(sumPackedStruct({ a: 1, b: 2, c: 3, inner: { d: 4, e: 5 } })).toBe(15);
    });

    it("lays out a packed anonymous struct inside another one", function () {
        expect(interop.sizeof(TNSStructWithPackedPart)).toBe(12);
        var record = getStructWithPackedPart();
        expect([record.a, record.part.b, record.part.c, record.d]).toEqual([1, 2, 300000, 4]);
        expect(sumStructWithPackedPart(new TNSStructWithPackedPart({ a: 1, part: { b: 1, c: 1000 }, d: 5 }))).toBe(1007);
    });

    it("reads, writes and passes bitfields", function () {
        expect(interop.sizeof(TNSBitfieldStruct)).toBe(16);
        var record = getBitfieldStruct();
        expect([record.a, record.b, record.c, record.wide, record.tail, record.number])
            .toEqual([5, -7, true, Math.pow(2, 49) + 3, -2, 1.5]);
        expect(describeBitfieldStruct(record)).toBe("5 -7 1 562949953421315 -2 1.5");

        record.b = 15;
        record.c = false;
        record.a = 9;
        expect(describeBitfieldStruct(record)).toBe("1 15 0 562949953421315 -2 1.5");
        expect(describeBitfieldStruct({ a: 7, b: -16, c: true, wide: 6, tail: 7, number: 0.5 })).toBe("7 -16 1 6 7 0.5");
        expect(describeBitfieldStruct(new TNSBitfieldStruct())).toBe("0 0 0 0 0 0");
    });

    it("reads the bitfields of NSDecimal", function () {
        var decimal = NSDecimalNumber.decimalNumberWithString("-12.5").decimalValue;
        expect([decimal._exponent, decimal._length, decimal._isNegative]).toEqual([-1, 1, 1]);
        expect(decimal._mantissa[0]).toBe(125);
        expect(NSDecimalNumber.decimalNumberWithDecimal(decimal).stringValue).toBe("-12.5");
    });

    it("counts the padding at the end of a struct in its size", function () {
        expect(interop.sizeof(TNSPaddedStruct)).toBe(16);
        var buffer = new ArrayBuffer(32);
        var view = new DataView(buffer);
        view.setFloat64(0, 1, true);
        view.setInt32(8, 2, true);
        view.setFloat64(16, 3, true);
        view.setInt32(24, 4, true);
        expect(sumPaddedStructs(interop.handleof(buffer), 2)).toBe(10);
        var second = TNSPaddedStruct(interop.handleof(buffer).add(interop.sizeof(TNSPaddedStruct)));
        expect([second.a, second.b]).toEqual([3, 4]);
    });

    it("ignores padding when it compares structs", function () {
        expect(TNSPaddedStruct.equals(getPaddedStruct(0), getPaddedStruct(255))).toBe(true);
        expect(TNSPaddedStruct.equals(getPaddedStruct(255), { a: 1.5, b: 2 })).toBe(true);
        expect(TNSPaddedStruct.equals(getPaddedStruct(0), { a: 1.5, b: 3 })).toBe(false);
        expect(TNSBitfieldStruct.equals(getBitfieldStruct(), getBitfieldStruct())).toBe(true);
        expect(TNSBitfieldStruct.equals(getBitfieldStruct(), { a: 5 })).toBe(false);
    });

    it("initializes every field at its own offset", function () {
        var number = new interop.Reference(interop.types.int32, 9);
        var literal = {
            a: 1, b: { d1: 2.5, d2: 3.5 }, c: 4, d: { x: 5, y: 6 }, e: number,
            h: { f: 7, g: 8 }, i: true, j: [10, 11], k: 12
        };
        var expected = "1 2.5 3.5 4 5 6 9 7 8 1 10 11 12";
        var record = new TNSStructAroundStructs(literal);
        expect(describeStructAroundStructs(record)).toBe(expected);
        expect(describeStructAroundStructs(literal)).toBe(expected);
        expect(describeStructAroundStructs(new TNSStructAroundStructs({ k: 1, j: [2] }))).toBe("0 0 0 0 0 0 0 0 0 0 2 0 1");
    });

    it("gives the address of an array field without a length", function () {
        expect(interop.sizeof(TNSStructWithFlexibleArray)).toBe(4);
        var record = getStructWithFlexibleArray().value;
        expect(record.count).toBe(3);
        var pointer = interop.handleof(getStructWithFlexibleArray());
        record = TNSStructWithFlexibleArray(pointer);
        var items = new interop.Reference(interop.types.int16, record.items);
        expect([items[0], items[1], items[2]]).toEqual([10, 20, 30]);
        expect(function () { record.items = [1]; }).toThrowError(TypeError);
        expect(new TNSStructWithFlexibleArray({ count: 2 }).count).toBe(2);
    });

    it("lays out a vector of three floats like one of four", function () {
        expect(interop.sizeof(TNSStructAroundVector)).toBe(48);
        var record = getStructAroundVector();
        expect([record.a, record.b[0], record.b[1], record.b[2], record.c]).toEqual([1, 2, 3, 4, 5]);
        record.c = 10;
        expect(sumStructAroundVector(record)).toBe(20);
    });
});
