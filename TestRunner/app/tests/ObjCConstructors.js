describe("Constructing Objective-C classes with new operator", function () {
    afterEach(function () {
        TNSClearOutput();
    });

    it("constructs the object init returns instead of alloc's placeholder", function () {
        var obj = new TNSClassWithPlaceholder();

        expect(obj.description).toBe("real");
    });

    it("ParameterlessConstructor", function () {
        var instance1 = new TNSCInterface();
        var instance2 = new (TNSCInterface.extend({}))();

        var actual = TNSGetOutput();
        expect(actual).toBe("init calledinit called");
    });

    it("WithPrimitive", function () {
        var instance1 = new TNSCInterface(7);
        var instance2 = new (TNSCInterface.extend({}))(7);

        var actual = TNSGetOutput();
        expect(actual).toBe("initWithPrimitive:7 calledinitWithPrimitive:7 called");
    });

    it("WithStructure", function () {
        var struct = {
            x: 1,
            y: 2,
        };
        var instance1 = new TNSCInterface(struct);
        var instance2 = new (TNSCInterface.extend({}))(struct);

        var actual = TNSGetOutput();
        expect(actual).toBe("initWithStructure:1.2 calledinitWithStructure:1.2 called");
    });

    it("WithString", function () {
        var instance1 = new TNSCInterface('str');
        var instance2 = new (TNSCInterface.extend({}))('str');

        var actual = TNSGetOutput();
        expect(actual).toBe("initWithString:str calledinitWithString:str called");
    });

    it("WithObject", function () {
        var instance1 = new TNSTestObject(NSURL.fileURLWithPath("/path"));
        var instance2 = new (TNSTestObject.extend({}))(NSURL.fileURLWithPath("/path"));

        var actual = TNSGetOutput();
        expect(actual).toBe("initWithURL:file:///path calledinitWithURL:file:///path called");
    });

    it("WithInt:andInt from protocol", function () {
        var instance1 = new TNSCInterface(5, 10);
        var instance2 = new (TNSCInterface.extend({}))(100, 500);

        var actual = TNSGetOutput();
        expect(actual).toBe("initWithInt:andInt: 5 10 calledinitWithInt:andInt: 100 500 called");
    });

    it("WithStringOptional:andString from protocol", function () {
        var instance1 = new TNSCInterface("s1", "s2");
        var instance2 = new (TNSCInterface.extend({}))("s3", "s4");

        var actual = TNSGetOutput();
        expect(actual).toBe("initWithStringOptional:andString: s1 s2 calledinitWithStringOptional:andString: s3 s4 called");
    });

    it("With single constructor token", () => {
        var obj = {
            string: "abc"
        };
        var instance1 = new TNSCInterface(obj);
        var instance2 = new (TNSCInterface.extend({}))(obj);

        var actual = TNSGetOutput();
        expect(actual).toBe("initWithString:abc calledinitWithString:abc called");
    });

    it("With multiple constructor tokens", () => {
        var obj = {
            stringOptional: "s1",
            andString: "s2"
        };
        var instance1 = new TNSCInterface(obj);
        var instance2 = new (TNSCInterface.extend({}))(obj);

        var actual = TNSGetOutput();
        expect(actual).toBe("initWithStringOptional:andString: s1 s2 calledinitWithStringOptional:andString: s1 s2 called");
    });

    it("initAWithIntNotImplemented:andInt:andInt and initZWithIntNotImplemented:andInt:andInt from protocol should be missing", function () {
        expect(() => new TNSCInterface(1, 2, 3)).toThrowError("No initializer found that matches constructor invocation.");
        expect(() => new (TNSCInterface.extend({}))(1, 2, 3)).toThrowError("No initializer found that matches constructor invocation.");
    });

    it("NSArray with JS array constructor", function () {
        var nsarray = new NSArray([1, 2, 3]);
        expect(nsarray.class()).toBe(NSArray);
    });

    it("Invalid empty constructor args", function () {
        expect(function () {
            new NSObject({});
        }).toThrowError();
    });

    it('initializerResolving', function () {
        var arr = new NSArray([1, 2, 3]);
        expect(arr.objectAtIndex(0)).toBe(1);
        expect(arr.objectAtIndex(1)).toBe(2);
        expect(arr.objectAtIndex(2)).toBe(3);
    });

    describe("Swift-style initializers", () => {
        it("should work", () => {
            let obj = new NSObject();
            expect(obj).toEqual(jasmine.any(NSObject));
        });

        it("should support parameters", () => {
            let arr = new NSArray({
                array: [1, 2, 3]
            });
            expect(arr).toEqual(jasmine.any(NSArray));
            expect(arr.count).toEqual(3);
        });

        it("should support even more complex parameters", () => {
            let alertView = new UIAlertView({
                title: "About",
                message: "NativeScript Team",
                delegate: null,
                cancelButtonTitle: "OK",
                otherButtonTitles: null
            });
            expect(alertView.title).toEqual("About");
            expect(alertView.message).toEqual("NativeScript Team");
            expect(alertView.buttonTitleAtIndex(0)).toEqual("OK");
        });

        it("should resolve initializers that only begin with 'init'", () => {
            let url = new NSURL({
                fileURLWithPath: "/foo"
            });
            expect(url).toEqual(jasmine.any(NSURL));
        });
    });

    it("throws a TypeError when a native class constructor is called without new", function () {
        expect(function () {
            NSObject();
        }).toThrowError(TypeError, "Class constructor NSObject cannot be invoked without 'new'");
        expect(function () {
            Reflect.apply(NSMutableArray, undefined, []);
        }).toThrowError(TypeError, "Class constructor NSMutableArray cannot be invoked without 'new'");
        expect(new NSObject() instanceof NSObject).toBe(true);
    });

    it("throws a TypeError when a protocol is constructed", function () {
        expect(function () {
            new NSCopying();
        }).toThrowError(TypeError, "Cannot construct NSCopying: it is a protocol");
    });

    it("keeps TypeScript-compiled subclasses of native classes constructible", function () {
        var Sub = (function (_super) {
            __extends(Sub, _super);
            function Sub() {
                return _super !== null && _super.apply(this, arguments) || this;
            }
            Sub.prototype.answer = function () { return 42; };
            return Sub;
        }(NSObject));
        var sub = new Sub();
        expect(sub instanceof NSObject).toBe(true);
        expect(sub.answer()).toBe(42);
    });

    it("throws a TypeError when alloc is given arguments", function () {
        expect(function () {
            NSObject.alloc(1);
        }).toThrowError(TypeError, "alloc() takes no arguments");
        expect(NSObject.alloc().init() instanceof NSObject).toBe(true);
    });
});
