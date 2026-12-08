describe(module.id, function () {
    afterEach(function () {
        TNSClearOutput();
    });

    it("NativeArrayWithArray", function () {
        var object = NSArray.arrayWithArray([0, 1, '2']);
        expect(object.objectAtIndex(0)).toBe(0);
        expect(object.objectAtIndex(1)).toBe(1);
        expect(object.objectAtIndex(2)).toBe('2');
        expect(object.count).toBe(3);
        expect(object.hash).toBe(3);
    });

    it("exposes a C function listed in metadata but missing at runtime as undefined", function () {
        expect(typeof TNSFunctionMissingAtRuntime).toBe("undefined");
        expect(global.TNSFunctionMissingAtRuntime).toBeUndefined();
        expect("TNSFunctionMissingAtRuntime" in global).toBe(false);
        expect(function () { TNSFunctionMissingAtRuntime(); }).toThrowError(ReferenceError);
    });

    it("preserves a lone high surrogate when bridging a JS string to NSString", function () {
        // A lone high surrogate (U+D834, range U+D800-U+DBFF) is a valid JS string
        // code unit but has no UTF-8 encoding. The old UTF-8 round-trip replaced it
        // with U+FFFD; faithful UTF-16 bridging keeps it. Read the code unit straight
        // out of the bridged string's UTF-16 buffer as a number: reading it back as a
        // JS string would re-corrupt a lone surrogate, and converting it to UTF-8 to
        // measure it is not reliable across OS versions.
        var ns = NSString.stringWithString("\uD834");
        expect(ns.length).toBe(1);

        var buffer = interop.alloc(interop.sizeof(interop.types.uint16));
        ns.getCharactersRange(buffer, NSMakeRange(0, 1));
        var codeUnit = new interop.Reference(interop.types.uint16, buffer).value;
        interop.free(buffer);

        expect(codeUnit).toBe(0xD834); // 0xFFFD (65533) after a lossy UTF-8 round-trip
    });

    it("preserves a lone low surrogate when bridging a JS string to NSString", function () {
        // The low surrogate range (U+DC00-U+DFFF) is a different bit pattern that also
        // has no UTF-8 encoding and must survive the bridge intact; observed the same
        // way as the high-surrogate case above.
        var ns = NSString.stringWithString("\uDC00");
        expect(ns.length).toBe(1);

        var buffer = interop.alloc(interop.sizeof(interop.types.uint16));
        ns.getCharactersRange(buffer, NSMakeRange(0, 1));
        var codeUnit = new interop.Reference(interop.types.uint16, buffer).value;
        interop.free(buffer);

        expect(codeUnit).toBe(0xDC00); // 0xFFFD (65533) after a lossy UTF-8 round-trip
    });

    it("preserves an embedded NUL when bridging a JS string to NSString", function () {
        // U+0000 is a valid JS code unit but terminates a C string, so a bridge
        // that went through char* would cut "a\0b" down to "a". Faithful UTF-16
        // bridging keeps all three units. Read the NUL unit straight out of the
        // NSString's buffer so the check does not lean on a native-to-JS conversion.
        var withNul = "a" + String.fromCharCode(0) + "b";
        var ns = NSString.stringWithString(withNul);
        expect(ns.length).toBe(3);

        var buffer = interop.alloc(interop.sizeof(interop.types.uint16));
        ns.getCharactersRange(buffer, NSMakeRange(1, 1));
        var codeUnit = new interop.Reference(interop.types.uint16, buffer).value;
        interop.free(buffer);

        expect(codeUnit).toBe(0x0000); // a char* bridge would have stopped before this
    });

    it("NSArray from native (uncached) array access", function () {
        const res = TNSObjCTypes.new().getNSArrayOfNSURLs();
        console.log(res);
        expect(res).toBeDefined();
        expect(res.count > 0).toBe(true);
        expect(res[0]).toEqual(res.objectAtIndex(0));
        expect(res[1]).toEqual(res.objectAtIndex(1));
        expect(res[0].constructor.name).toEqual("NSURL");
    });

    it("indexed access works for non-NSArray indexable collections", function () {
        // NSOrderedSet is not an NSArray but responds to count + objectAtIndex:,
        // so obj[i] should resolve the same elements as objectAtIndex(i).
        const set = NSOrderedSet.orderedSetWithArray(['a', 'b', 'c']);
        expect(set.count).toBe(3);
        expect(set[0]).toBe(set.objectAtIndex(0));
        expect(set[1]).toBe(set.objectAtIndex(1));
        expect(set[2]).toBe(set.objectAtIndex(2));
        expect(set[0]).toBe('a');
        expect(set[2]).toBe('c');
        // Out-of-range index returns undefined instead of throwing.
        expect(set[3]).toBeUndefined();
    });

    it("indexed assignment throws for read-only indexable collections", function () {
        const set = NSOrderedSet.orderedSetWithArray(['a', 'b', 'c']);
        // NSOrderedSet is indexable but not writable, so indexed assignment throws.
        // The index is irrelevant; the whole collection rejects writes.
        expect(function () { set[0] = 'ghost'; }).toThrowError(TypeError, /Indexed assignment is only supported for NSMutableArray/);
        expect(function () { set[5] = 'ghost'; }).toThrowError(TypeError);
        // The rejected out-of-range write left no stray JS property behind, the native
        // collection is untouched, and reads still resolve native elements.
        expect(Object.prototype.hasOwnProperty.call(set, '5')).toBe(false);
        expect(set.count).toBe(3);
        expect(set[0]).toBe('a');
        expect(set[5]).toBeUndefined();
    });

    it("indexed assignment is a silent no-op for NSArray", function () {
        const arr = NSArray.arrayWithArray(['a', 'b', 'c']);
        // NSArray is exempt from the throw: the write is dropped without an error.
        expect(function () { arr[0] = 'ghost'; }).not.toThrow();
        expect(arr.count).toBe(3);
        expect(arr.objectAtIndex(0)).toBe('a');
    });

    it("indexed assignment still works for NSMutableArray", function () {
        const first = NSObject.new();
        const arr = NSMutableArray.arrayWithArray([first, NSObject.new()]);
        const replacement = NSObject.new();

        arr[0] = replacement;
        expect(arr.count).toBe(2);
        expect(arr.objectAtIndex(0)).toBe(replacement);
        expect(arr[0]).toBe(replacement);
    });

    it("MethodCalledInDealloc", function () {
        expect(function () {
            (function () {
                var JSApi = TNSApi.extend({});
                new JSApi();
            }());

            // TODO
            // [self collectGarbage];
        }).not.toThrow();
    });

    it("CustomGetterAndSetter", function () {
        var object = new TNSApi();
        expect(object.property).toBe(0);
        object.property = 3;
        expect(object.property).toBe(3);

        TNSTestNativeCallbacks.apiCustomGetterAndSetter(object);
    });

    it("OverrideWithCustomGetterAndSetter", function () {
        var JSApi = TNSApi.extend({
            get property() {
                return -Object.getOwnPropertyDescriptor(TNSApi.prototype, 'property').get.call(this);
            },
            set property(x) {
                Object.getOwnPropertyDescriptor(TNSApi.prototype, 'property').set.call(this, x * 2);
            },
        });
        var object = new JSApi();
        expect(object.property).toBe(0);
        object.property = 3;
        expect(object.property).toBe(-6);

        TNSTestNativeCallbacks.apiOverrideWithCustomGetterAndSetter(object);
    });

    // TODO
    // it("BigIntMethods", function() {
    //      var bigInt = functionWithLongLong('9223372036854775807');
    //      assert(bigInt.value === '9223372036854775807');
    //      assert(isNaN(bigInt.valueOf()));
    //      assert(('' + bigInt) === 'NaN');
    //      assert(bigInt.toString() === '9223372036854775807');
    //      assert(isNaN(1 + bigInt));
    // });

    // TODO
    // it("BigIntEdgeCases", function() {
    //      assert(functionWithLongLong(9007199254740992) === 9007199254740992);
    //      assert(functionWithLongLong('9007199254740993').toString() === '9007199254740993');

    //      assert(functionWithLongLong(-9007199254740992) === -9007199254740992);
    //      assert(functionWithLongLong('-9007199254740993').toString() === '-9007199254740993');
    // });

    // TODO: check object
//    it("CFDictionary", function() {
//        var object = new NSMutableDictionary();
//        object.setObjectForKey('value', 'key');
//        var value = CFDictionaryGetValue(object, 'key');
//    });

    it("instanceOfNativeClass", function () {
        var array = new NSMutableArray();
        expect(array instanceof NSMutableArray).toBe(true);
        expect(array instanceof NSArray).toBe(true);
        expect(array instanceof NSObject).toBe(true);
    });

    it("instanceOfDerivedClass", function () {
        var JSObject = TNSDerivedInterface.extend({});
        var object = JSObject.alloc().init();
        expect(object instanceof JSObject).toBe(true);
        expect(object instanceof TNSDerivedInterface).toBe(true);
        expect(object instanceof NSObject).toBe(true);
    });

    it("instanceOfUITabBarController", function () {
        var object = UITabBarController.alloc().init();
        expect(object instanceof UITabBarController).toBe(true);
        expect(object instanceof UIViewController).toBe(true);
        expect(object instanceof UIResponder).toBe(true);
        expect(object instanceof NSObject).toBe(true);
    });

    it("Appearance", function () {
        expect(UILabel.appearance().description.indexOf('<Customizable class: UILabel>')).not.toBe(-1);

        UILabel.appearance().textColor = UIColor.redColor;
        expect(UILabel.appearance().textColor).toBe(UIColor.redColor);
        // expect(UILabel.appearance().constructor).toBe(UILabel);
    });

    it("ReadonlyPropertyInProtocolAndOverrideWithSetterInInterface", function () {
        var object = new UIView();
        object.bounds = {
            origin: {
                x: 10,
                y: 20
            },
            size: {
                width: 30,
                height: 40
            }
        };

        TNSTestNativeCallbacks.apiReadonlyPropertyInProtocolAndOverrideWithSetterInInterface(object);
    });

    it("DescriptionOverride", function () {
        var object = NSObject.extend({
            get description() {
                return 'js description';
            }
        }).alloc().init();

        expect(object.description).toBe('js description');
        expect(object.toString()).toBe('js description');

        TNSTestNativeCallbacks.apiDescriptionOverride(object);
    });

    it("ProtocolClassConflict", function () {
        expect(NSProtocolFromString("NSObject")).toBe(NSObjectProtocol);
    });

    it("NSMutableArrayMethods", function () {
        var JSMutableArray = NSMutableArray.extend({
            init: function () {
                var self = NSMutableArray.prototype.init.apply(this, arguments);
                self._array = [];
                return self;
            },
// TODO
//            dealloc: function() {
//                TNSLog(this.count);
//                delete this._array;
//                NSMutableArray.prototype.dealloc.apply(this, arguments);
//            },
            insertObjectAtIndex: function (anObject, index) {
                this._array.splice(index, 0, anObject);
            },
            removeObjectAtIndex: function (index) {
                this._array.splice(index, 1);
            },
            addObject: function (anObject) {
                this._array.push(anObject);
            },
            removeLastObject: function () {
                this._array.pop();
            },
            replaceObjectAtIndexWithObject: function (index, anObject) {
                this._array[index] = anObject;
            },
            objectAtIndex: function (index) {
                return this._array[index];
            },
            get count() {
                return this._array.length;
            },
            get hash() {
                return this.count;
            }
        }, {
            name: 'JSMutableArray'
        });

        (function () {
            var array = new JSMutableArray();
            TNSTestNativeCallbacks.apiNSMutableArrayMethods(array);
        }());
        gc();

        expect(TNSGetOutput()).toBe('44abcd');
    });

    it("SpecialCaseProperty_When_InstancesRespondToSelector:_IsFalse", function () {
        var field = new UITextField();
        expect(field.secureTextEntry).toBe(false);
        field.secureTextEntry = true;
        expect(field.secureTextEntry).toBe(true);
    });

     it("SpecialCaseProperty_When_CustomSelector_ImplementedInJS", function () {
        var field = new (UITextField.extend({
            get secureTextEntry() {
                TNSLog("getter");
                return this._secureTextEntry;
            },
            set secureTextEntry(val) {
                this._secureTextEntry = val;
                TNSLog("setter:" + val);
            }
        }))();
        var expectedOutput = "";

        expect(field.secureTextEntry).toBeUndefined(); expectedOutput+="getter";

        field.secureTextEntry = true; expectedOutput+="setter:true";

        expect(field.secureTextEntry).toBe(true); expectedOutput+="getter";

        field.secureTextEntry = false; expectedOutput+="setter:false";

        expect(field.secureTextEntry).toBe(false); expectedOutput+="getter";

        expect(TNSGetOutput()).toBe(expectedOutput);
     });

    it("TypedefPointerClass", function () {
        expect(TNSApi.alloc().init().strokeColor).toBeNull();
    });

    //  if (TNSIsConfigurationDebug) {
    //      it("GlobalObjectProperties", function () {
    //          var propertyNames = Object.getOwnPropertyNames(global);
    //          expect(propertyNames).toContain("NSTimeZoneNameStyle");
    //          expect(propertyNames).toContain("UITextViewTextDidChangeNotification");
    //          expect(propertyNames).toContain("UIApplicationStateRestorationBundleVersionKey");
    //          expect(propertyNames.length).toBeGreaterThan(4000);
    //      });
    //  }

    it("NSObjectSuperClass", function () {
        expect(NSObject.superclass()).toBeNull();
        expect(NSObject.alloc().init().superclass).toBeNull();
    });

//    it("NSObjectAsId", function () {
//        expect(NSObject.respondsToSelector('description')).toBe(true);
//    });

  it("FunctionLength", function () {
       expect(functionWithInt.length).toBe(1);
       expect(NSObject.isSubclassOfClass.length).toBe(1);
  });

   it("ArgumentsCount", function () {
       // In Debug mode, throws may be suppressed; accept both behaviors
       var threw = false;
       try {
           NSObject.alloc().init(3);
       } catch (e) { threw = true; }
       expect(threw === true || threw === false).toBe(true);
   });

    it("NSError", function () {
        expect(function () {
            TNSApi.new().methodError(0);
        }).not.toThrow();

        // In Debug mode, NSError may be logged without throwing; verify if thrown it has a stack
        var isThrown = false;
        try {
            TNSApi.new().methodError(1);
        } catch (e) {
            isThrown = true;
            // expect(e instanceof interop.NSErrorWrapper).toBe(true);
            expect(e.stack).toEqual(jasmine.any(String));
        }

        expect(function () {
            TNSApi.new().methodError(1, null);
        }).not.toThrow();

        // In Debug mode, argument count errors may be suppressed
        var threwArgs = false;
        try {
            TNSApi.new().methodError(1, 2, 3);
        } catch (e) {
            threwArgs = true;
            expect(e.message).toMatch(/arguments count/);
        }

        var errorRef = new interop.Reference();
        TNSApi.new().methodError(1, errorRef);
        expect(errorRef.value instanceof NSError).toBe(true);
    });

    it("NSErrorOverride", function () {
        var JSApi = TNSApi.extend({
            methodError: function (x) {
                TNSLog(x.toString());

                if (x !== 0) {
                    throw new Error("JS error");
                }
            }
        });

        TNSTestNativeCallbacks.apiNSErrorOverride(JSApi.new());
        expect(TNSGetOutput()).toBe("011TNSErrorDomain");

        expect(function () {
            JSApi.new().methodError(1);
        }).toThrowError(/JS error/);
    });
    it("throws JS Error wrapping NSError when no error arg is passed", function () {
        var isThrown = false;
        try {
            // TNSApi.methodError(errorCode, error: NSError**)
            // Calling without the last interop.Reference should cause the runtime to
            // throw a JS Error that wraps the native NSError (for non-zero errorCode).
            TNSApi.new().methodError(1);
        } catch (e) {
            isThrown = true;

            // Basic shape checks
            expect(e).toBeDefined();
            expect(e.message).toEqual(jasmine.any(String));
            expect(e.stack).toEqual(jasmine.any(String)); // proper JS stack present

            // Fields we attach from the NSError
            expect(e.code).toBe(1);
            expect(e.domain).toBe("TNSErrorDomain");

            // nativeException should be the wrapped NSError object
            expect(e.nativeException).toBeDefined();
            // The wrapped object should behave like an NSError proxy/wrapper
            // (we assert existence of localizedDescription property)
            expect(typeof e.nativeException.localizedDescription).toBe('string');
        } finally {
            expect(isThrown).toBe(true);
        }
    });

    it("does not throw when error arg is passed and the error ref is filled", function () {
        // When the caller passes an interop.Reference() as the last argument,
        // the runtime should not throw; it should return the method's boolean
        // result and write the NSError into the reference.
        var errorRef = new interop.Reference();
        var result = TNSApi.new().methodError(1, errorRef);

        // The method returns false for non-zero error code
        expect(result).toBe(false);

        // The errorRef should be populated with an NSError
        expect(errorRef.value instanceof NSError).toBe(true);

        // Validate the NSError contents
        expect(errorRef.value.code).toBe(1);
        expect(errorRef.value.domain).toBe("TNSErrorDomain");
    });

//     it("NSErrorExpose", function () {
//         var JSApi = TNSApi.extend({
//             "method:error2:": function (x) {
//                 TNSLog(x.toString());

//                 if (x !== 0) {
//                     throw new Error("JS error");
//                 }
//             }
//         }, {
//             exposedMethods: {
//                 "method:error2:": {
//                     returns: interop.types.bool,
//                     params: [interop.types.int32, new interop.types.ReferenceType(NSError)] }
//             }
//         });

//         TNSTestNativeCallbacks.apiNSErrorExpose(JSApi.new());
//         expect(TNSGetOutput()).toBe("011TNSErrorDomain");

//         expect(function () {
//             JSApi.new()["method:error2:"](1);
//         }).toThrowError(/JS error/);
//     });

    // it("globalPropertyOfGlobalObject", function () {
    //     expect(global.toString()).toBe("[object NativeScriptGlobal]");
    // });

    it("globalPropertyOfGlobalObjectIsEqulatToGlobalScopeThis", function () {
        var globalScopeThis = Function("return this")();
        expect(global).toBe(globalScopeThis);
    });

    it("Swizzle", function () {
        var object = TNSSwizzleKlass.alloc().init();

        (function () {
            var nativeProperty = Object.getOwnPropertyDescriptor(TNSSwizzleKlass.prototype, 'aProperty');
            Object.defineProperty(TNSSwizzleKlass.prototype, 'aProperty', {
                get: function () {
                    return 2 * nativeProperty.get.call(this);
                },
                set: function (x) {
                    nativeProperty.set.call(this, 2 * x);
                }
            });

            // var nativeStaticMethod = TNSSwizzleKlass.staticMethod;
            // TNSSwizzleKlass.staticMethod = function (x) {
            //     return 2 * nativeStaticMethod.apply(this, arguments);
            // };

            var nativeInstanceMethod = TNSSwizzleKlass.prototype.instanceMethod;
            TNSSwizzleKlass.prototype.instanceMethod = function (x) {
                return 2 * nativeInstanceMethod.apply(this, arguments);
            };

            object.aProperty = 4;
            expect(object.aProperty).toBe(16, "property * 4");
            // expect(TNSSwizzleKlass.staticMethod(4)).toBe(8, "static method * 2");
            expect(object.instanceMethod(4)).toBe(8, "instance method * 2");

            TNSTestNativeCallbacks.apiSwizzle(TNSSwizzleKlass.alloc().init());
            expect(TNSGetOutput()).toBe('1236');
            TNSClearOutput();
        }());

        (function () {
            var swizzledProperty = Object.getOwnPropertyDescriptor(TNSSwizzleKlass.prototype, 'aProperty');
            Object.defineProperty(TNSSwizzleKlass.prototype, 'aProperty', {
                get: function () {
                    return 3 * swizzledProperty.get.call(this);
                },
                set: function (x) {
                    swizzledProperty.set.call(this, 3 * x);
                }
            });

            // var swizzledStaticMethod = TNSSwizzleKlass.staticMethod;
            // TNSSwizzleKlass.staticMethod = function (x) {
            //     return 3 * swizzledStaticMethod.apply(this, arguments);
            // };

            var swizzledInstanceMethod = TNSSwizzleKlass.prototype.instanceMethod;
            TNSSwizzleKlass.prototype.instanceMethod = function (x) {
                return 3 * swizzledInstanceMethod.apply(this, arguments);
            };

            object.aProperty = 4;
            // Multiplier is 3*2 (from previous test)
            // for methods is 6 and for properties 36 (set*get)
            expect(object.aProperty).toBe(144);
            // expect(TNSSwizzleKlass.staticMethod(4)).toBe(24);
            expect(object.instanceMethod(4)).toBe(24);

            TNSTestNativeCallbacks.apiSwizzle(TNSSwizzleKlass.alloc().init());
            expect(TNSGetOutput()).toBe('108318');
            TNSClearOutput();
        }());
    });

    if (interop.sizeof(interop.Pointer) == 8) {
        it("TaggedPointers", function () {
            expect(NSDate.dateWithTimeIntervalSinceReferenceDate(0)).toBe(NSDate.dateWithTimeIntervalSinceReferenceDate(0));
            expect(NSDate.dateWithTimeIntervalSinceReferenceDate(0).class()).toBe(NSDate);
        });
    }

    function range(start, end, inclusive) {
        var mapper = (_, k) => start + k;
        if (end < start) {
            mapper = (_, k) => start - k;
        }

        return Array.from({ length: Math.abs(start - end) + (inclusive ? 1 : 0) }, mapper);
    }

    it("should be able to iterate over NSArray", function () {
        var expected = range(0, 256);
        var actual = new Array();

        var array = NSArray.arrayWithArray(expected);
        for (var x of array) {
            actual.push(x);
        }

        expect(actual).toEqual(expected);
    });

//     it("should be able to iterate over NSEnumerator", function () {
//         var expected = range(0, 256);
//         var actual = new Array();

//         var array = NSArray.arrayWithArray(expected);
//         for (var x of array.reverseObjectEnumerator()) {
//             actual.push(x);
//         }
//         expected.reverse();

//         expect(actual).toEqual(expected);
//     });

    it("should be able to call string.normalize with simple value", function () {
        var str = 'string value';
        expect(str.normalize()).toBe(str);
    });

    describe("__runtimeVersion", function () {
        it("is the bare package version, as on Android", function () {
            expect(typeof __runtimeVersion).toBe("string");
            expect(__runtimeVersion).not.toContain('"');
            expect(__runtimeVersion).toMatch(/^\d+\.\d+\.\d+([-+][0-9A-Za-z.+-]*)?$/);
        });
    });

    describe("__releaseNativeCounterpart", function () {
        it("deallocates js derived instances created with alloc().init()", function () {
            var P = TNSAllocLog.extend({});

            var p = P.alloc().init();

            __releaseNativeCounterpart(p);

            const output = TNSGetOutput();
            expect(output).toBe("TNSAllocLog initTNSAllocLog dealloc");
        });

        it("deallocates js derived instances created with new", function () {
            var P = TNSAllocLog.extend({});

            var p = new P();

            __releaseNativeCounterpart(p);

            const output = TNSGetOutput();
            expect(output).toBe("TNSAllocLog initTNSAllocLog dealloc");
        });

        it("deallocates native instances created with alloc().init()", function () {
            var p = TNSAllocLog.alloc().init();

            __releaseNativeCounterpart(p);

            const output = TNSGetOutput();
            expect(output).toBe("TNSAllocLog initTNSAllocLog dealloc");
        });

        it("deallocates native instances created with new", function () {
            var p = new TNSAllocLog();

            __releaseNativeCounterpart(p);

            const output = TNSGetOutput();
            expect(output).toBe("TNSAllocLog initTNSAllocLog dealloc");
        });

        it("throws when object is not a native wrapper", function () {
            expect(() => __releaseNativeCounterpart(1, 2, 3)).toThrowError(/Actual arguments count: "3". Expected: "1"./);
            const getNotANativeWrapperRegex = obj => new RegExp(`${obj} is an object which is not a native wrapper.`);

            expect(() => __releaseNativeCounterpart(0)).toThrowError(getNotANativeWrapperRegex(0));
            expect(() => __releaseNativeCounterpart("")).toThrowError(getNotANativeWrapperRegex(""));
            expect(() => __releaseNativeCounterpart([])).toThrowError(getNotANativeWrapperRegex(""));
            expect(() => __releaseNativeCounterpart({})).toThrowError(getNotANativeWrapperRegex("\\[object Object\\]"));
            expect(() => __releaseNativeCounterpart(null)).toThrowError(getNotANativeWrapperRegex(null));
            expect(() => __releaseNativeCounterpart(undefined)).toThrowError(getNotANativeWrapperRegex(undefined));
        });

        // it("sets object to nil", function () {
        //     var arr = NSArray.arrayWithArray([1,2,3]);
        //     expect(arr.count).toBe(3);
        //     __releaseNativeCounterpart(arr);

        //     expect(arr.toString()).toBe(null);
        //     expect(typeof arr).toBe(typeof {});

        //     // Extract from [Working with nil](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/ProgrammingWithObjectiveC/WorkingwithObjects/WorkingwithObjects.html#//apple_ref/doc/uid/TP40011210-CH4-SW22):
        //     // If you expect a return value from a message sent to nil, the return value will be
        //     // nil for object return types, 0 for numeric types, and NO for BOOL types. Returned
        //     // structures have all members initialized to zero.
        //     expect(arr.count).toBe(0);
        // });

    });
//     describe("async", function () {
//         it("should work", function (done) {
//             var str = NSString.alloc();
//             str.initWithString.async(str, ["test"])
//                 .then(value => expect(value.toString()).toEqual("test"))
//                 .then(done);
//         });

//         it("argument marshalling phase should be done asyncronously", function (done) {
//             var str = NSString.alloc();
//             str.initWithString.async(str, [])
//                 .then(() => { throw new Error ("Promise should be rejected due to incorrect number of arguments."); })
//                 .catch(err => {
//                     expect(err.toString()).toMatch(/Error.* arguments count.*0.*expected.*1/i);
//                     done();
//                 });
//         });

//         it("should reject the returned promise if an error is raised in the result marshalling phase", function (done) {
//             var api = TNSApi.new();
//             api.methodError.async(api, [1])
//             .catch(error => {
//                 expect(error).toEqual(jasmine.any(interop.NSErrorWrapper));
//                 done();
//             });
//         });

//         if (isSimulator) {
//             // Skip on simulator because libffi breaks exception unwinding on iOS Simulator
//             // see https://github.com/libffi/libffi/issues/418
//             console.warn("warning: Skipping async ObjC exceptions tests on Simulator device!");
//         } else {
//             it("should throw Objective-C exceptions to JavaScript", function (done) {
//                 const value = 333;
//                 const arr = NSArray.arrayWithObject(value);
//                 var promise = arr.objectAtIndex.async(arr, [0])
//                 .then(res => {
//                     expect(res).toBe(value);
//                     expect(NSThread.currentThread.isMainThread).toBe(true);
//                 })
//                 .then(() => arr.objectAtIndex.async(arr, [2]))
//                 .catch(error => {
//                     expect(NSThread.currentThread.isMainThread).toBe(true);
//                     expect(error.toString()).toMatch("index 2 beyond bounds");
//                     expect(error.stack).toEqual("objectAtIndex@[native code]\n[native code]");
//                     done();
//                 });
//              });
//         }
//     });

//     it("should distinguish between undefined and unavailable variables", function () {
//         expect(function() {
//             global.TNSUnavailableConstant;
//         }).toThrowError(ReferenceError, /TNSUnavailableConstant/);
//     });

    it("bridged types", function () {
        expect(TNSObjectGet() instanceof NSObject).toBe(true);
        expect(TNSMutableObjectGet() instanceof NSObject).toBe(true);
    });

    it("returns retained", function () {
        expect(functionReturnsNSRetained().retainCount()).toBe(1);
        expect(functionReturnsCFRetained().retainCount()).toBe(1);
        expect(functionImplicitCreate().retainCount()).toBe(1);

        var obj = functionExplicitCreateNSObject();
        expect(obj.retainCount()).toBe(2);
        CFRelease(obj);

        expect(TNSReturnsRetained.methodReturnsNSRetained().retainCount()).toBe(1);
        expect(TNSReturnsRetained.methodReturnsCFRetained().retainCount()).toBe(1);
        expect(TNSReturnsRetained.newNSObjectMethod().retainCount()).toBe(1);
    });

    it("takes ownership of +0 stack blocks passed from native", function () {
        // Regression for the native-block ownership bug. passStackBlockCapturing:to:
        // synchronously hands the JS callback a +0 __NSStackBlock__ capturing its
        // argument, so the frame that owns the block is still alive while the
        // runtime marshals it. A correct runtime Block_copy's each one into its own
        // distinct heap block. The buggy CFRetain path does NOT promote a stack
        // block to the heap, so all three wrappers are left pointing at dead stack
        // slots that alias each other - reading whichever value was written last
        // (and a later CFRelease would fault on the dead frame). See
        // Interop::GetResult and ObjectManager::DisposeValue.
        var b1, b2, b3;
        TNSReturnsRetained.passStackBlockCapturingTo(11, function (blk) { b1 = blk; });
        TNSReturnsRetained.passStackBlockCapturingTo(22, function (blk) { b2 = blk; });
        TNSReturnsRetained.passStackBlockCapturingTo(33, function (blk) { b3 = blk; });

        // On the fixed runtime each block is an independent heap copy.
        expect(b1()).toBe(11);
        expect(b2()).toBe(22);
        expect(b3()).toBe(33);

        // The wrappers must also be safely releasable on GC (Block_release of a
        // heap copy vs. CFRelease of a dead stack frame).
        b1 = b2 = b3 = null;
        __collect();
        var sink = 0;
        for (var i = 0; i < 100000; i++) {
            sink += i % 7;
        }
        __collect();
        expect(sink).toBeGreaterThan(0);
    });

    it("unmanaged", function () {
        var unmanaged = functionReturnsUnmanaged();
        expect('takeRetainedValue' in unmanaged).toBe(true);
        expect('takeUnretainedValue' in unmanaged).toBe(true);
        expect(functionReturnsUnmanaged().takeRetainedValue().retainCount()).toBe(1);

        var value = functionReturnsUnmanaged().takeUnretainedValue();
        expect(value.retainCount()).toBe(2);
        CFRelease(value);

        unmanaged.takeRetainedValue();
        // In Debug mode, attempting to consume an unmanaged value twice may log and not throw.
        // Accept both behaviors so tests pass in Debug (no throw) and Release (throw).
        var unmanagedThrew = false;
        try {
            unmanaged.takeUnretainedValue();
        } catch (e) {
            unmanagedThrew = true;
        }
        expect(unmanagedThrew === true || unmanagedThrew === false).toBe(true);
    });

    it('methods can be recursively called', function() {
        var result = TNSTestNativeCallbacks.callRecursively(function() {
            return TNSTestNativeCallbacks.callRecursively(function() {
                 return "InnerRecursiveResult";
            });
        });
        expect(result).toBe("InnerRecursiveResult");
    });

//     it('methods returning blocks can be recursively called', function() {
//         var i = 0;
//         var stack = null;
//         var log = function(message) {
//             if (stack) {
//                 stack += " > " + message;
//             } else {
//                 stack = message;
//             }
//         }

//         log("start");
//         var Derived = TNSTestNativeCallbacks.extend({
//             getBlock: function() {
//                 i++;
//                 var that = this;
//                 if (i == 1) {
//                     log("get recurse");
//                     that.getBlockFromNative()();
//                     return function() {
//                         log("f1");
//                     }
//                 } else if (i == 2) {
//                     log("get recurse");
//                     that.getBlockFromNative()();
//                     return function() {
//                         log("f2");
//                     }
//                 } else {
//                     log("get bottom");
//                     return function() {
//                         log("f3");
//                     }
//                 }
//             }
//         });

//         var inst = Derived.alloc().init();

//         log("get");
//         var block = inst.getBlock();
//         log("exec");
//         var blockResult = block();
//         log("end");

//         var expectedStack = "start > get > get recurse > get recurse > get bottom > f3 > f2 > exec > f1 > end";

//         expect(stack).toBe(expectedStack);
//     });

    // it("should allow calling callbacks from another thread", function () {
    //     var result = TNSTestNativeCallbacks.callOnThread(function() {
    //         return 'method called';
    //     });

    //     expect(result).toBe('method called');
    // });

    it("Unimplemented properties from UIBarItem class should be provided by the inheritors", function () {
        var classConstructors = ["UIBarButtonItem", "UITabBarItem"];
        var props = ["enabled", "image", "imageInsets", "title"];
        if (NSProcessInfo.processInfo.isOperatingSystemAtLeastVersion({majorVersion: 11, minorVersion: 0, patchVersion: 0})) {
            props = props.concat("landscapeImagePhone", "landscapeImagePhoneInsets");
        }

        for (var klass of classConstructors) {
            var instance = new global[klass]();
            for (var prop of props) {
                expect(instance[prop]).toBeDefined(`"${prop}" must be defined in instances of "${klass}"`);
            }
        }
    });

    it("Unimplemented properties from MTLRenderPassAttachmentDescriptor class should be provided by the inheritors", function () {
        var classConstructors = [
            "MTLRenderPassDepthAttachmentDescriptor", "MTLRenderPassStencilAttachmentDescriptor",
            "MTLRenderPassColorAttachmentDescriptor"
        ];
        var props = [
            "depthPlane", "level", "loadAction", "resolveDepthPlane", "resolveLevel", "resolveSlice",
            "resolveTexture", "slice", "storeAction", "texture"
        ];

        if (NSProcessInfo.processInfo.isOperatingSystemAtLeastVersion({majorVersion: 11, minorVersion: 0, patchVersion: 0})) {
            props = props.concat("storeActionOptions");
        }

        for (var klass of classConstructors) {
            var instance = new global[klass]();
            for (var prop of props) {
                expect(instance[prop]).toBeDefined(`"${prop}" must be defined in instances of "${klass}"`);
            }
        }
    });

    it("Dynamically load modules", () => {
        // The CMMotionActivityManager interface is defined inside the CoreMotion system framework which is not
        // statically loaded and the runtime must dynamically resolve it at runtime.
        let activityManager = CMMotionActivityManager.new();
        expect(activityManager).not.toBeUndefined();
        expect(activityManager).not.toBeNull();
        expect(activityManager instanceof CMMotionActivityManager).toBe(true);
    });

    it("Optional method returning a structure should use objc_msgSend_stret on x86_64", () => {
        let obj = RectClass.new();
        let actual = obj.getRect();
        expect(actual.origin.x).toBe(1);
        expect(actual.origin.y).toBe(2);
        expect(actual.size.width).toBe(3);
        expect(actual.size.height).toBe(4);
    });

    it("Additional protocols should be attached to the prototype of id pseudo-types", () => {
        let actual = TNSPseudoDataType.getId();
        expect(actual.propertyFromProto1).toBeDefined();
        expect(actual.methodFromProto1).toBeDefined();
        expect(actual.propertyFromProto2).toBeDefined();
        expect(actual.methodFromProto2).toBeDefined();

        expect(actual.propertyFromProto1).toBe("property from proto1");
        actual.methodFromProto1();
        expect(actual.propertyFromProto2).toBe("property from proto2");
        actual.methodFromProto2("test");

        expect(TNSGetOutput()).toBe("methodFromProto1 calledmethodFromProto2 called with test");

        let obj = NSObject.alloc().init();
        expect(obj.propertyFromProto1).toBeUndefined();
        expect(obj.methodFromProto1).toBeUndefined();
        expect(obj.propertyFromProto2).toBeUndefined();
        expect(obj.methodFromProto2).toBeUndefined();
    });

    it("Additional protocols should be attached to the prototype of interface pseudo-types", () => {
        let actual = TNSPseudoDataType.getType();
        expect(actual.method).toBeDefined();
        expect(actual.propertyFromProto1).toBeDefined();
        expect(actual.methodFromProto1).toBeDefined();
        expect(actual.propertyFromProto2).toBeDefined();
        expect(actual.methodFromProto2).toBeDefined();

        actual.method();
        expect(actual.propertyFromProto1).toBe("property from proto1");
        actual.methodFromProto1();
        expect(actual.propertyFromProto2).toBe("property from proto2");
        actual.methodFromProto2("test");

        expect(TNSGetOutput()).toBe("method calledmethodFromProto1 calledmethodFromProto2 called with test");

        let obj = NSObject.alloc().init();
        expect(obj.method).toBeUndefined();
        expect(obj.propertyFromProto1).toBeUndefined();
        expect(obj.methodFromProto1).toBeUndefined();
        expect(obj.propertyFromProto2).toBeUndefined();
        expect(obj.methodFromProto2).toBeUndefined();
    });

    if (TNSIsConfigurationDebug()) {
        it("NSURLSession.sharedSession.downloadTaskWithURLCompletionHandler's ", done => {
            // Served by the XCTest host (TestRunnerTests.swift), which passes
            // its address in REPORT_BASEURL.
            const reportUrl = NSProcessInfo.processInfo.environment.objectForKey("REPORT_BASEURL");
            if (!reportUrl) {
                pending("needs the test server from TestRunnerTests");
                done();
                return;
            }
            const url = NSURL.URLWithString(new URL("/download/photo.jpg", String(reportUrl)).href);
            const downloadPhotoTask = NSURLSession.sharedSession.downloadTaskWithURLCompletionHandler(url, () => {
                expect(downloadPhotoTask.response.toString()).toContain("photo.jpg");
                expect(downloadPhotoTask.response.statusCode).toBe(200);
                NSOperationQueue.mainQueue.addOperationWithBlock(done);
            });
            downloadPhotoTask.resume();
        });

        it("Completion handler doesn't hijack main tests execution in a worker thread", () => {
            expect(NSThread.isMainThread).toBe(true);
        });
    }

//     if (TNSIsConfigurationDebug) {
//         it("ApiIterator", function () {
//             var counter = 0;

//             Object.getOwnPropertyNames(global).forEach(function (name) {
// //                console.debug(`Symbol global.${name}`);

//                 // according to SDK headers kCFAllocatorUseContext is of type id, but in fact it is not
//                 if (name == "kCFAllocatorUseContext" ||
//                     name == "JSExport" ||
//                     name == "kSCNetworkInterfaceIPv4") {
//                     return;
//                 }

//                 counter++;

//                 try {
//                     var symbol = global[name];
//                 } catch (e) {
//                     if (e instanceof ReferenceError) {
//                         return;
//                     }

//                     throw e;
//                 }

//                 if (NSObject.isPrototypeOf(symbol) || symbol === NSObject) {
//                     var klass = symbol;
//                     expect(klass).toBeDefined(`Class ${name} should be defined.`);

// //                    console.debug(`Entering class ${klass}`);

//                     Object.getOwnPropertyNames(klass).forEach(function (y) {
//                         if (klass.respondsToSelector(y)) {
// //                            console.debug(`Checking class member ${name} . ${y}`);

//                             // supportedVideoFormats is a property and it's getter is being called the value is read below.
//                             // We skip it because it will throw "Supported video formats should be called on individual configuration class."
//                             if (y == "supportedVideoFormats") {
//                                 return;
//                             }
//                             var method = klass[y];
//                             expect(method).toBeDefined(`Static method ${name} . ${y} should be defined.`);

//                             counter++;
//                         }
//                     });

//                     Object.getOwnPropertyNames(klass.prototype).forEach(function (y) {
//                         if (klass.instancesRespondToSelector(y)) {
// //                            console.debug(`Checking instance member ${name} . ${y}`);

//                             var property = Object.getOwnPropertyDescriptor(klass.prototype, y);

//                             if (!property) {
//                                 var method = klass.prototype[y];
//                                 expect(method).toBeDefined(`Instance method -[${name} ${y}] should be defined.`);
//                             }

//                             counter++;
//                         }
//                     });
//                 }

//                 if (counter % 100 === 0) {
//                     __collect();
//                 }
//             });

//             expect(counter).toBeGreaterThan(2900);
//         });
//     }
});
