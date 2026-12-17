describe(module.id, function () {
    afterEach(function () {
        TNSClearOutput();
    });

    it("FunctionWithCFTypeRefArgument", function () {
        TNSFunctionWithCFTypeRefArgument(NSString.stringWithString('test'));

        var actual = TNSGetOutput();
        expect(actual).toBe("test");
    });

    it("FunctionWithSimpleCFTypeRefReturn", function () {
        expect(TNSFunctionWithSimpleCFTypeRefReturn()).toBe('test');
    });

    it("OutParameter", function () {
        var refValue = new interop.Reference();
        expect(refValue instanceof interop.Reference).toBe(true);
        TNSObjCTypes.alloc().init().methodWithIdOutParameter(refValue);
        expect(refValue.value).toBe('test');
        expect(TNSGetOutput()).toBe('(null)');
    });

    it("OutParameterWithValue", function () {
        var refValue = new interop.Reference('in');
        TNSObjCTypes.alloc().init().methodWithIdOutParameter(refValue);
        expect(refValue.value).toBe('test');
        expect(TNSGetOutput()).toBe('in');
    });

    it("OutParameterWithValueAndType", function () {
        var refValue = new interop.Reference(interop.types.id, 'in');
        TNSObjCTypes.alloc().init().methodWithIdOutParameter(refValue);
        expect(refValue.value).toBe('test');
        expect(TNSGetOutput()).toBe('in');
    });

    it("OutParameterLongLong", function () {
        var refValue = new interop.Reference(3);
        TNSObjCTypes.alloc().init().methodWithLongLongOutParameter(refValue);
        expect(refValue.value).toBe(1);
        expect(TNSGetOutput()).toBe('3');
    });

    it("OutParameterStruct", function () {
        var refValue = new interop.Reference({x: 1, y: 2, z: 3});
        TNSObjCTypes.alloc().init().methodWithStructOutParameter(refValue);
        expect(refValue.value.x).toBe(4);
        expect(refValue.value.y).toBe(5);
        expect(refValue.value.z).toBe(6);
        expect(TNSGetOutput()).toBe('1 2 3');
    });

    it("NilBlock", function () {
        expect(TNSObjCTypes.alloc().init().methodWithBlock(null)).toBe(null);
    });

    it("SimpleBlock", function () {
        TNSObjCTypes.alloc().init().methodWithSimpleBlock(function () {
            TNSLog('simple block called');
        });

        var actual = TNSGetOutput();
        expect(actual).toBe("simple block called");
    });

    it("Block releases after call", function (done) {
        const functionRef = new WeakRef(function () {
            TNSLog('simple block called');
        });
        TNSObjCTypes.alloc().init().methodWithSimpleBlock(functionRef.deref());

        var actual = TNSGetOutput();
        expect(actual).toBe("simple block called");
        gc();
        setTimeout(() => {
            gc();
            expect(!!functionRef.deref()).toBe(false);
            done();
        });
    });

    it("Block retains and releases", function (done) {
        const functionRef = new WeakRef(function () {
            TNSLog('simple block called');
        });
        const instance = TNSObjCTypes.alloc().init();
        instance.methodRetainingBlock(functionRef.deref());
        function verifyBlockCall() {
            instance.methodCallRetainingBlock();
            var actual = TNSGetOutput();
            expect(actual).toBe("simple block called");
            TNSClearOutput();
        }
        verifyBlockCall();

        gc();
        setTimeout(() => {
            gc();
            expect(!!functionRef.deref()).toBe(true);
            verifyBlockCall();
            instance.methodReleaseRetainingBlock();
            // The JS side of the block is torn down on the event loop after the
            // native release, so collectability lands a few ticks later.
            var attempts = 20;
            (function pollCollected() {
                gc();
                if (functionRef.deref() === undefined) {
                    done();
                    return;
                }
                if (--attempts === 0) {
                    expect(!!functionRef.deref()).toBe(false);
                    done();
                    return;
                }
                setTimeout(pollCollected);
            })();
        });
    });

    it("InstanceComplexBlock", function () {
        function block(i, id, sel, obj, str) {
            expect(i).toBe(1);
            expect(id).toBe(2);
            expect(sel).toBe('init');
            expect(obj.description).toBeTruthy();
            expect(str.x).toBe(5);
            expect(str.y).toBe(6);
            expect(str.z).toBe(7);
            TNSLog('complex block called');
            return new TNSObjCTypes();
        }

        TNSObjCTypes.alloc().init().methodWithComplexBlock(block);

        var actual = TNSGetOutput();
        expect(actual).toBe("complex block called\nTNSObjCTypes");
    });

    it("StaticComplexBlock", function () {
        function block(i, id, sel, obj, str) {
            expect(i).toBe(1);
            expect(id).toBe(2);
            expect(sel).toBe('init');
            expect(obj.description).toBeTruthy();
            expect(str.x).toBe(5);
            expect(str.y).toBe(6);
            expect(str.z).toBe(7);
            TNSLog('complex block called');
            return new TNSObjCTypes();
        }

        TNSObjCTypes.methodWithComplexBlock(block);

        var actual = TNSGetOutput();
        expect(actual).toBe("complex block called\nTNSObjCTypes");
    });

    it("MethodWithBlockReturn", function () {
        var block = TNSObjCTypes.alloc().init().methodWithBlockScope(4);
        expect(block(1, 2, 3)).toBe(10);
    });

    it("MethodWithNSDate", function () {
        expect(TNSObjCTypes.alloc().init().methodWithNSDate(new Date(1e12))).toEqual(new Date(1e12));
        expect(TNSGetOutput()).toBe('2001-09-09 01:46:40 +0000');
    });

    it("Members of NSDate that return instancetype should not be marshalled to javascript dates", () => {
        let actual = NSDate.date();
        expect(actual).not.toEqual(null);
        expect(typeof actual.timeIntervalSinceDate).toEqual("function");
    });

    it('javascript functions round trip through the native as blocks preserving equality', function() {
        function f() {
            TNSLog('called');
        }

        var returnBlock = TNSObjCTypes.alloc().init().methodWithBlock(f);

        expect(returnBlock).toBe(f);
        expect(TNSGetOutput()).toBe('called');
    });

    it("should be possible to marshal a JavaScript Array exotic to NSArray", function () {
        var array = [1, [2, 'a'], NSObject];
        var result = TNSObjCTypes.alloc().init().methodWithNSArray(array);
        expect(TNSGetOutput()).toBe(
            '1(\n' +
            '    2,\n' +
            '    a\n' +
            ')NSObject');
        TNSClearOutput();

        expect(array[0]).toBe(result[0]);
        expect(array[1]).toBe(result[1]);
        expect(array[2]).toBe(result[2]);
        expect(result).toBe(array);

        array[0] = 3;
        array[1] = 4;
        TNSObjCTypes.alloc().init().methodWithNSArray(array);
        expect(TNSGetOutput()).toBe(
            '3' +
            '4' +
            'NSObject');
        TNSClearOutput();
    });

    it("should be possible to marshal an array-like object to NSArray", function () {
        var expected = "";
        var arrayLike = { length: 256 };
        for (var i = 0; i < arrayLike.length; i++) {
            arrayLike[i] = i;
            expected += String(i);
        }

        TNSObjCTypes.alloc().init().methodWithNSArray(arrayLike);

        expect(TNSGetOutput()).toBe(expected);
        TNSClearOutput();
    });

    it("MethodWithNSArrayWrappingNSDictionary", () => {
        let obj = {
            id: 1,
            param: "abc"
        };

        var result = TNSObjCTypes.alloc().init().methodWithNSArrayWrappingDictionary([obj]);

        expect(result).toBe(obj);
        expect(result.id).toEqual(1);
        expect(result.param).toEqual("abc");
    });

    it("MethodWithNSDictionaryObject", function () {
        var dictionary = { a: 3, b: { "-1": [4, 5] }, d: 6 };
        var result = TNSObjCTypes.alloc().init().methodWithNSDictionary(dictionary);
        expect(TNSGetOutput()).toBe("a 3b {\n    \"-1\" =     (\n        4,\n        5\n    );\n}d 6");
        expect(result).toBe(dictionary);
    });

    it("MethodWithNSDictionaryMap", function () {
        var map = new Map();
        map.set("a", 3);
        var innerMap = new Map();
        innerMap.set("-1", [4, 5]);
        map.set("b", innerMap);
        map.set("d", 6);
        var result = TNSObjCTypes.alloc().init().methodWithNSDictionary(map);
        expect(TNSGetOutput()).toBe("a 3b {\n    \"-1\" =     (\n        4,\n        5\n    );\n}d 6");
        expect(result).toBe(map);
    });

    it("enumerates no keys of an empty Map passed as an NSDictionary", function () {
        expect(TNSTestNativeCallbacks.firstKeyOf(new Map())).toBeNull();
        expect(TNSTestNativeCallbacks.firstKeyOf(new Map([["a", 1]]))).toBe("a");
    });

    it("should be possible to wrap an ArrayBuffer in NSData", function () {
        var data = new Uint8Array([49, 50, 51, 52]);
        var buffer = data.buffer;
        var expected = '1234';

        var wrappedArrayBufferViewData = TNSObjCTypes.alloc().init().methodWithNSData(data);
        expect(TNSGetOutput()).toBe(expected);
        expect(wrappedArrayBufferViewData).toBe(data);
        TNSClearOutput();

        var wrappedArrayBufferData = TNSObjCTypes.alloc().init().methodWithNSData(buffer);
        expect(TNSGetOutput()).toBe(expected);
        expect(wrappedArrayBufferData).toBe(buffer);
        TNSClearOutput();
    });

    it("should respect ArrayBufferView byteOffset when wrapping in NSData", function () {
        var source = new Uint8Array([48, 49, 50, 51, 52, 53]);
        var view = new Uint8Array(source.buffer, 1, 4);

        var wrappedArrayBufferViewData = TNSObjCTypes.alloc().init().methodWithNSData(view);

        expect(TNSGetOutput()).toBe('1234');
        expect(wrappedArrayBufferViewData).toBe(view);
        TNSClearOutput();
    });

    it("should respect ArrayBufferView byteOffset when mutating NSMutableData", function () {
        var source = new Uint8Array([48, 49, 50, 51, 52]);
        var view = new Uint8Array(source.buffer, 2, 2);

        var wrappedArrayBufferViewData = TNSObjCTypes.alloc().init().methodWithNSMutableData(view);

        expect(wrappedArrayBufferViewData).toBe(view);
        expect(source[0]).toEqual(48);
        expect(source[1]).toEqual(49);
        expect(source[2]).toEqual(65);
        expect(source[3]).toEqual(51);
        expect(source[4]).toEqual(52);
    });

    it("should wrap a SharedArrayBuffer in NSData", function () {
        var sab = new SharedArrayBuffer(4);
        var view = new Uint8Array(sab);
        view[0] = 49; view[1] = 50; view[2] = 51; view[3] = 52;

        var result = TNSObjCTypes.alloc().init().methodWithNSData(sab);

        expect(TNSGetOutput()).toBe('1234');
        expect(result).toBe(sab);
        TNSClearOutput();
    });

    it("should mutate a SharedArrayBuffer via NSMutableData", function () {
        var sab = new SharedArrayBuffer(4);
        var view = new Uint8Array(sab);
        view[0] = 48; view[1] = 49; view[2] = 50; view[3] = 51;

        var result = TNSObjCTypes.alloc().init().methodWithNSMutableData(sab);

        expect(result).toBe(sab);
        var after = new Uint8Array(sab);
        expect(after[0]).toEqual(65);
        expect(after[1]).toEqual(49);
        expect(after[2]).toEqual(50);
        expect(after[3]).toEqual(51);
    });

    it("should be possible to wrap NSData in an ArrayBuffer", function () {
        var data = NSString.stringWithString("test").dataUsingEncoding(NSUTF8StringEncoding);

        var buffer = interop.bufferFromData(data);

        expect(buffer).toEqual(jasmine.any(ArrayBuffer));
    });

    it("interop.bufferFromData keeps NSData alive across autorelease drain + GC", function (done) {
        // The bug requires a MALLOC_LARGE allocation (>= 32 KB on iOS): tiny
        // allocations retain their bytes after free, so a stale pointer would
        // happen to read valid content. 64 KB plaintext -> ~87 KB base64 puts
        // enc squarely in the libmalloc large cache, which deterministically
        // reuses freed regions for a matching-size next allocation.
        var inputSize = 1 << 16;
        var plaintext = new Uint8Array(inputSize);
        for (var i = 0; i < inputSize; i++) plaintext[i] = i & 0xff;

        // base64 of [0, 1, 2, 3, 4, 5] starts with "AAECAwQF" (ASCII).
        var expectedPrefix = [0x41, 0x41, 0x45, 0x43, 0x41, 0x77, 0x51, 0x46];

        var view;
        (function () {
            var src = NSData.alloc().initWithBytesLength(plaintext, inputSize);
            // base64EncodedDataWithOptions returns an autoreleased NSData.
            var enc = src.base64EncodedDataWithOptions(0);
            view = new Uint8Array(interop.bufferFromData(enc));
            // src and enc are pure IIFE locals — no closure captures them — so
            // their JS wrappers become unreachable when this function returns.
        })();

        // One yield is enough to drain the autorelease pool (removes enc's
        // autorelease +1); the gc() then finalizes the src/enc JS wrappers
        // (removes their wrapper +1, see ArgConverter::CreateJsWrapper).
        // Without the bufferFromData fix, enc is now freed.
        setTimeout(function () {
            gc();

            // Allocate a same-sized NSData filled with a sentinel to push the
            // libmalloc large cache into reusing enc's freed VM region.
            var fillerSize = view.byteLength;
            var sentinel = new Uint8Array(fillerSize);
            sentinel.fill(0xab);
            var reused = NSData.alloc().initWithBytesLength(sentinel, fillerSize);

            // byteLength lives on the ArrayBuffer record, not via the data
            // pointer, so it stays correct even with a stale pointer.
            expect(view.byteLength).toBe(Math.ceil(inputSize / 3) * 4);
            // Reading bytes dereferences the data pointer. Pre-fix this reads
            // 0xab (sentinel content that landed in enc's freed slot); post-fix
            // the BackingStore deleter keeps enc alive and we read the
            // original base64 bytes.
            for (var i = 0; i < expectedPrefix.length; i++) {
                expect(view[i]).toBe(expectedPrefix[i]);
            }
            // Spot-check a byte the sentinel would have stamped over.
            expect(view[fillerSize - 1]).not.toBe(0xab);

            void reused; // keep referenced so its wrapper doesn't GC mid-spec
            done();
        }, 0);
    });

    it("interop.bufferFromData survives repeated alloc/yield/GC cycles", function (done) {
        // Same MALLOC_LARGE shape as the single-shot repro above.
        var inputSize = 1 << 16;
        var plaintext = new Uint8Array(inputSize);
        for (var i = 0; i < inputSize; i++) plaintext[i] = i & 0xff;

        // Production bug surfaced in <4s; with explicit gc() forcing wrapper
        // finalization every iteration, a handful of cycles is plenty to
        // catch a regression.
        var iterations = 4;
        var i = 0;
        var pending = null;

        // Scope ns/enc inside this helper so they become unreachable when it
        // returns; the next yield + gc() then finalizes their wrappers.
        function alloc() {
            var ns = NSData.alloc().initWithBytesLength(plaintext, inputSize);
            var enc = ns.base64EncodedDataWithOptions(0);
            return new Uint8Array(interop.bufferFromData(enc));
        }

        function step() {
            if (pending !== null) {
                // Previous setTimeout drained the autorelease pool; finalize
                // the ns/enc wrappers. Without the fix, enc is now freed.
                gc();

                // First-byte check is enough — a stale pointer post-recycle
                // reads the sentinel/new-alloc bytes which won't be 0x41.
                expect(pending[0]).toBe(0x41);
                expect(pending[pending.byteLength - 1]).not.toBe(0);
                pending = null;
            }

            if (i >= iterations) {
                expect(i).toBe(iterations);
                done();
                return;
            }

            pending = alloc();
            i++;
            setTimeout(step, 0);
        }

        step();
    });

    it("should be possible to marshal an ArrayBuffer as void* parameter", () => {
        var data = NSData.alloc().initWithBase64EncodedStringOptions("MTIzNDU=", NSDataBase64DecodingIgnoreUnknownCharacters);
        var arr = new ArrayBuffer(5);
        data.getBytes(arr);
        const actual = new Uint8Array(arr);
        expect(actual[0]).toEqual(49);
        expect(actual[1]).toEqual(50);
        expect(actual[2]).toEqual(51);
        expect(actual[3]).toEqual(52);
        expect(actual[4]).toEqual(53);
    });

    it("should respect ArrayBufferView byteOffset when marshalling as void* parameter", () => {
        var data = NSData.alloc().initWithBase64EncodedStringOptions("MTIzNDU=", NSDataBase64DecodingIgnoreUnknownCharacters);
        var arr = new ArrayBuffer(7);
        var prefill = new Uint8Array(arr);
        prefill[0] = 65; prefill[5] = 66; prefill[6] = 67;
        var view = new Uint8Array(arr, 1, 5);
        data.getBytesLength(view, 5);
        var result = new Uint8Array(arr);
        expect(result[0]).toEqual(65);
        expect(result[1]).toEqual(49);
        expect(result[2]).toEqual(50);
        expect(result[3]).toEqual(51);
        expect(result[4]).toEqual(52);
        expect(result[5]).toEqual(53);
        expect(result[6]).toEqual(67);
    });

    it("should marshal a SharedArrayBuffer as void* parameter", () => {
        var data = NSData.alloc().initWithBase64EncodedStringOptions("MTIzNDU=", NSDataBase64DecodingIgnoreUnknownCharacters);
        var sab = new SharedArrayBuffer(5);
        data.getBytes(sab);
        var actual = new Uint8Array(sab);
        expect(actual[0]).toEqual(49);
        expect(actual[1]).toEqual(50);
        expect(actual[2]).toEqual(51);
        expect(actual[3]).toEqual(52);
        expect(actual[4]).toEqual(53);
    });

    it("NSArray with boolean", () => {
        let actual = NSArray.arrayWithArray([true]);
        expect(actual[0]).toEqual(true);
    });

    it("NSArray with number", () => {
        let actual = NSArray.arrayWithArray([5]);
        expect(actual[0]).toEqual(5);
    });

    it("NSArray with date", () => {
        let date = new Date();
        let actual = NSArray.arrayWithArray([date]);
        expect(actual[0]).toEqual(date);
    });

    it("NSArray with string", () => {
        let actual = NSArray.arrayWithArray(["abc"]);
        expect(actual[0]).toEqual("abc");
    });

    it("MethodWithNSDecimalNumber", function () {
        expect(NSDecimalNumber.maximumDecimalNumber instanceof NSDecimalNumber).toBe(true);

        var returned = TNSObjCTypes.alloc().init().methodWithNSDecimalNumber(NSDecimalNumber.maximumDecimalNumber);
        expect(returned.isEqualToNumber(NSDecimalNumber.maximumDecimalNumber)).toBe(true);
        expect(TNSGetOutput()).toBe('3402823669209384634633746074317682114550000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000');
    });

    it("MethodWithNSCFBool", function () {
        expect(TNSObjCTypes.alloc().init().methodWithNSCFBool()).toBe(true);
    });

    it("MethodWithNSNull", function () {
        expect(TNSObjCTypes.alloc().init().methodWithNSNull()).toBe(null);
    });

    it("Initialize a class(NSTimer) whose init deallocates the result from alloc", function () {
       var actionCalled = false;

       var JSObject = NSObject.extend({
           action: function () {
               actionCalled = true;
           }
       }, {
           exposedMethods: {
               action: { returns: interop.types.void }
           }
       });

       var timer = NSTimer.alloc().initWithFireDateIntervalTargetSelectorUserInfoRepeats(new Date(), 0, new JSObject(), "action", null, true);
       timer.fire();
       expect(actionCalled).toBe(true);
    });

    it("String boxed", function () {
        var string = "hello";
        var boxedString = new String(string);

        var array = NSArray.arrayWithObject(boxedString);

        expect(typeof array.firstObject).toEqual("string");
        expect(array.firstObject).toEqual(string);
    });

    it("Number boxed", function () {
        var number = 42;
        var boxedNumber = new Number(number);

        var array = NSArray.arrayWithObject(boxedNumber);

        expect(typeof array.firstObject).toEqual("number");
        expect(array.firstObject).toEqual(number);
    });

    it("Boolean boxed", function () {
        var bool = true;
        var boxedBool = new Boolean(bool);

        var array = NSArray.arrayWithObject(boxedBool);

        expect(typeof array.firstObject).toEqual("boolean");
        expect(array.firstObject).toEqual(bool);
    });

    it("NSErrorOutParameterWithNullabilityAnnotations", function () {
        expect(function () {
            TNSApi.new().methodNullableError(0);
        }).not.toThrow();

        var isThrown = false;
        try {
            TNSApi.new().methodNullableError(1);
        } catch (e) {
            isThrown = true;
            expect(e.stack).toEqual(jasmine.any(String));
        }
        expect(isThrown).toBe(true);

        var errorRef = new interop.Reference();
        TNSApi.new().methodNullableError(1, errorRef);
        expect(errorRef.value instanceof NSError).toBe(true);
    });

    it("NSErrorOutParameterWithNullabilityCarryingTypedef", function () {
        expect(function () {
            TNSApi.new().methodTypedefNullableError(0);
        }).not.toThrow();

        var isThrown = false;
        try {
            TNSApi.new().methodTypedefNullableError(1);
        } catch (e) {
            isThrown = true;
            expect(e.stack).toEqual(jasmine.any(String));
        }
        expect(isThrown).toBe(true);

        var errorRef = new interop.Reference();
        TNSApi.new().methodTypedefNullableError(1, errorRef);
        expect(errorRef.value instanceof NSError).toBe(true);
    });
});
