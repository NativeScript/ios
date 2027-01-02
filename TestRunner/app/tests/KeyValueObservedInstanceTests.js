// Key-value observing swaps an instance's class for an NSKVONotifying_
// subclass, which the runtime did not register, for as long as it is observed.
describe("Key-value observed instances of JS classes", function () {
    // A settable property every NSObject has.
    var anyKey = "accessibilityLabel";

    function nativeClassName(object) {
        return NSString.stringWithUTF8String(object_getClassName(object)).toString();
    }

    function expectSwappedClass(object, swapped) {
        expect(nativeClassName(object).indexOf("NSKVONotifying_")).toBe(swapped ? 0 : -1);
    }

    function observed(object, key, body) {
        var observer = NSObject.new();
        object.addObserverForKeyPathOptionsContext(observer, key, 0, null);
        try {
            expectSwappedClass(object, true);
            body();
        } finally {
            object.removeObserverForKeyPath(observer, key);
        }
        expectSwappedClass(object, false);
    }

    function newRecorder() {
        var Recorder = NSObject.extend({
            observeValueForKeyPathOfObjectChangeContext: function (keyPath, object, change, context) {
                this.notified.push(keyPath);
            }
        });
        var recorder = Recorder.new();
        recorder.notified = [];
        return recorder;
    }

    // Each class overrides `value:` of TNSNativeMemberGuard, adding 10 to what
    // the native implementation returns (its argument plus one).
    var methodVariants = [
        {
            suffix: " (extend, this.super)",
            define: function (record) {
                return TNSNativeMemberGuard.extend({
                    value: function (x) {
                        record.calls++;
                        return 10 + this.super.value(x);
                    }
                });
            }
        },
        {
            suffix: " (extend, prototype call)",
            define: function (record) {
                return TNSNativeMemberGuard.extend({
                    value: function (x) {
                        record.calls++;
                        return 10 + TNSNativeMemberGuard.prototype.value.call(this, x);
                    }
                });
            }
        },
        {
            suffix: " (__extends)",
            define: function (record) {
                return (function (_super) {
                    __extends(KVOInstanceTSMethod, _super);
                    function KVOInstanceTSMethod() {
                        return (_super !== null && _super.apply(this, arguments)) || this;
                    }
                    KVOInstanceTSMethod.prototype.value = function (x) {
                        record.calls++;
                        return 10 + _super.prototype.value.call(this, x);
                    };
                    return KVOInstanceTSMethod;
                })(TNSNativeMemberGuard);
            }
        },
        {
            suffix: " (ES class)",
            define: function (record) {
                return class KVOInstanceESMethod extends TNSNativeMemberGuard {
                    value(x) {
                        record.calls++;
                        return 10 + super.value(x);
                    }
                };
            }
        }
    ];

    methodVariants.forEach(function (variant) {
        it("run the native implementation when an override calls super" + variant.suffix, function () {
            var record = { calls: 0 };
            var object = variant.define(record).new();

            function expectOneCallEach(x) {
                record.calls = 0;
                expect(object.value(x)).toBe(x + 11);
                expect(record.calls).toBe(1);
                expect(TNSNativeMemberGuard.callValueWith(object, x)).toBe(x + 11);
                expect(record.calls).toBe(2);
                expect(object.other(x)).toBe(x + 2);
            }

            expectOneCallEach(1);
            observed(object, anyKey, function () {
                expectOneCallEach(2);
            });
            expectOneCallEach(3);
        });
    });

    it("run every override of a chain of JS classes once", function () {
        var calls = [];
        class KVOInstanceParent extends TNSNativeMemberGuard {
            value(x) {
                calls.push("parent");
                return 10 + super.value(x);
            }
        }
        class KVOInstanceChild extends KVOInstanceParent {
            value(x) {
                calls.push("child");
                return 100 + super.value(x);
            }
        }
        class KVOInstanceGrandchild extends KVOInstanceParent {
            other(x) {
                // Inherited from a JS class, not declared by this one.
                return super.value(x);
            }
        }
        var child = KVOInstanceChild.new();
        observed(child, anyKey, function () {
            expect(TNSNativeMemberGuard.callValueWith(child, 1)).toBe(112);
            expect(calls).toEqual(["child", "parent"]);
        });
        calls = [];
        var grandchild = KVOInstanceGrandchild.new();
        observed(grandchild, anyKey, function () {
            expect(TNSNativeMemberGuard.callValueWith(grandchild, 1)).toBe(12);
            expect(TNSNativeMemberGuard.callOtherWith(grandchild, 1)).toBe(12);
            expect(calls).toEqual(["parent", "parent"]);
        });
    });

    it("lay out once when layoutSubviews calls super", function () {
        var calls = 0;
        class KVOInstanceView extends UIView {
            layoutSubviews() {
                calls++;
                super.layoutSubviews();
            }
        }
        var view = KVOInstanceView.alloc().initWithFrame(CGRectMake(0, 0, 10, 10));
        view.layoutIfNeeded();
        calls = 0;
        observed(view, "hidden", function () {
            view.setNeedsLayout();
            view.layoutIfNeeded();
            expect(calls).toBe(1);
        });
    });

    // Each class overrides the `value` property with accessors that reach the
    // native one.
    var propertyVariants = [
        {
            suffix: " (extend)",
            define: function (record) {
                return TNSAccessorHost.extend({
                    get value() {
                        record.reads++;
                        return this.super.value;
                    },
                    set value(value) {
                        record.writes++;
                        this.super.value = value;
                    }
                });
            }
        },
        {
            suffix: " (ES class)",
            define: function (record) {
                return class KVOInstanceESProperty extends TNSAccessorHost {
                    get value() {
                        record.reads++;
                        return super.value;
                    }
                    set value(value) {
                        record.writes++;
                        super.value = value;
                    }
                };
            }
        }
    ];

    propertyVariants.forEach(function (variant) {
        // The driver creates and observes the host natively, so its wrapper is
        // made under the swapped class.
        it("reach the native property from accessors that override the observed key" + variant.suffix, function () {
            var record = { reads: 0, writes: 0 };
            var Klass = variant.define(record);
            var driver = TNSAccessorDriver.alloc().initWithNewHostOfName(Klass.class(), "host");
            driver.observeHost();
            driver.writeValue("written");
            expect(record.writes).toBe(1);
            expect(driver.lastObservedValue()).toBe("written");
            record.reads = 0;
            expect(driver.readValue()).toBe("written");
            expect(record.reads).toBe(1);
            driver.unobserveHost();
            expect(driver.readValue()).toBe("written");
        });
    });

    it("notify observers of what JS writes to a property the class does not override", function () {
        class KVOInstanceWriter extends TNSAccessorHost {
            get value() {
                return super.value;
            }
            set value(value) {
                // `name` is written from inside a JS override of another key.
                this.name = "from " + value;
                super.value = value;
            }
        }
        var object = KVOInstanceWriter.new();
        var recorder = newRecorder();
        object.addObserverForKeyPathOptionsContext(recorder, "name", 0, null);
        expectSwappedClass(object, true);
        object.name = "one";
        expect(recorder.notified).toEqual(["name"]);
        object.value = "two";
        expect(recorder.notified).toEqual(["name", "name"]);
        expect(object.name).toBe("from two");
        object.removeObserverForKeyPath(recorder, "name");
        object.name = "three";
        expect(recorder.notified.length).toBe(2);
    });
});
