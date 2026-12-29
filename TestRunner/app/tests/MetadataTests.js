describe("Metadata", function () {
    it("where method in category is implemented with property, the property access and modification should work and the method should be 'hidden'.", function () {
        var object = TNSPropertyMethodConflictClass.alloc().init();
        expect(object.conflict).toBe(false);
    });

    it("Swift objects should be marshalled correctly", function () {
        expect(global.TNSSwiftLikeFactory.name).toBe("TNSSwiftLikeFactory");
        const swiftLikeObj = TNSSwiftLikeFactory.create();
        expect(swiftLikeObj.constructor).toBe(global.TNSSwiftLike);
        expect(swiftLikeObj.constructor.name).toBe("_TtC17NativeScriptTests12TNSSwiftLike");
        expect(NSString.stringWithUTF8String(class_getName(swiftLikeObj.constructor)).toString()).toBe("_TtC17NativeScriptTests12TNSSwiftLike");
    });

    describe("method names", function () {
        it("overloads sharing a JS name are told apart by argument count", function () {
            const object = TNSMemberNames.new();
            expect(object.fooBar()).toBe("fooBar");
            expect(object.fooBar(1)).toBe("fooBar:1");
            expect(object.fooBar(1, 2)).toBe("foo:1 bar:2");
        });

        it("a method the generator renamed is found under its new name", function () {
            const object = TNSMemberNames.new();
            expect(object.fooBarMethod(3, 4)).toBe("foo:3 Bar:4");
        });

        it("overriding a renamed method replaces its selector only", function () {
            const Derived = TNSMemberNames.extend({
                fooBarMethod: function (value, other) {
                    return "override " + this.super.fooBarMethod(value, other);
                },
            }, { name: "TNSMemberNamesDerived" });
            const object = Derived.new();
            expect(object.fooBarMethod(5, 6)).toBe("override foo:5 Bar:6");
            expect(object.fooBar(5, 6)).toBe("foo:5 bar:6");
            expect(object.fooBar()).toBe("fooBar");
        });

        it("a name with a NUL character overrides nothing", function () {
            const Derived = TNSMemberNames.extend({
                ["fooBar\0"]: function () { return "override"; },
                ["foo\0Bar"]: function () { return "override"; },
            }, { name: "TNSMemberNamesNul" });
            const object = Derived.new();
            expect(object.performSelector("fooBar")).toBe("fooBar");
            expect(object.fooBar(1)).toBe("fooBar:1");
        });

        it("only names that are a whole method name match", function () {
            for (const name of ["foo", "fooBa", "fooBarM", "fooBarMethod2", "foo:bar:", "fooBar:", "foobar"]) {
                expect(name in TNSMemberNames.prototype).toBe(false, name);
            }
        });
    });

    describe("accessors", function () {
        it("implied by the property", function () {
            const object = TNSAccessorForms.new();
            object.implied = 5;
            expect(object.implied).toBe(5);
            expect(object.valueForKey("implied")).toBe(5);

            TNSAccessorForms.shared = 6;
            expect(TNSAccessorForms.shared).toBe(6);
            TNSAccessorForms.shared = 0;
        });

        it("with a custom getter or setter name", function () {
            const object = TNSAccessorForms.new();
            object.renamed = true;
            expect(object.renamed).toBe(true);
            expect(object.valueForKey("isRenamed")).toBe(true);

            object.enabled = true;
            expect(object.enabled).toBe(true);
            expect(object.valueForKey("isEnabled")).toBe(true);

            const api = TNSApi.new();
            api.property = 9;
            expect(api.property).toBe(9);
        });

        it("a read-only property has no setter", function () {
            const object = TNSAccessorForms.new();
            expect(object.readonlyValue).toBe(42);
            expect(function () { object.readonlyValue = 1; }).toThrow();
            expect(object.readonlyValue).toBe(42);
        });

        it("a setter that takes another type than the property converts to its own", function () {
            const object = TNSAccessorForms.new();
            object.looseSetter = 12;
            expect(object.looseSetter).toBe("12");
        });

        it("an accessor introduced later than its property keeps its own version", function () {
            const object = TNSAccessorForms.new();
            object.lateSetter = 3;
            expect(object.lateSetter).toBe(3);
            object.lateGetter = 4;
            expect(object.lateGetter).toBe(4);
            expect("setLateSetter" in object).toBe(false);
            expect("setLooseSetter" in object).toBe(true);
            expect("availableLater" in object).toBe(false);
        });

        it("overridden in JS are called from native code", function () {
            let stored;
            const Derived = TNSAccessorForms.extend({
                get implied() { return 11; },
                set implied(value) { stored = value; },
                get renamed() { return true; },
            }, { name: "TNSAccessorFormsDerived" });
            const object = Derived.new();
            expect(object.valueForKey("implied")).toBe(11);
            object.setValueForKey(8, "implied");
            expect(stored).toBe(8);
            expect(object.valueForKey("isRenamed")).toBe(true);
        });
    });

    it("members a module adds to a class of another one", function () {
        const components = NSDateComponents.new();
        expect(components.tnsCategoryProperty).toBe(7);
        expect(components.tnsCategoryMethod(1)).toBe(2);
        expect(NSDateComponents.tnsCategoryStaticMethod()).toBe(9);
        components.year = 2020;
        expect(components.year).toBe(2020);
    });
});
