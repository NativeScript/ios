// Members a system framework adds to another framework's classes. A framework
// stays loaded, so each spec uses its own.
describe("Category members of unloaded frameworks", function () {
    // By a class only that framework has.
    function isLoaded(className) {
        return NSClassFromString(className) !== null;
    }

    // Mac Catalyst cannot load GameplayKit, has no BEScrollView, and starts
    // with QuickLook loaded.
    var itOnIOS = NSProcessInfo.processInfo.macCatalystApp ? xit : it;

    itOnIOS("loads the framework on the first call of a method", function () {
        var array = NSArray.arrayWithArray([1, 2, 3]);
        expect(typeof array.shuffledArray).toBe("function");
        // Only checked here: XCUITest loads many frameworks itself.
        expect(isLoaded("GKRandomSource")).toBe(false);

        expect(array.shuffledArray().count).toBe(3);
        expect(isLoaded("GKRandomSource")).toBe(true);
    });

    it("loads the framework on the first call of a static method", function () {
        var date = NSDate.dateWithSRAbsoluteTime(1000);
        expect(isLoaded("SRSensorReader")).toBe(true);
        expect(date instanceof NSDate).toBe(true);
        expect(date.srAbsoluteTime).toBeCloseTo(1000, 3);
    });

    itOnIOS("loads the framework on the first write of a property", function () {
        var object = NSObject.new();
        object.browserAccessibilityRoleDescription = "description";
        expect(isLoaded("BEScrollView")).toBe(true);
        expect(object.browserAccessibilityRoleDescription).toBe("description");
    });

    it("loads the framework before a subclass overrides its member", function () {
        var overridden;
        var Activity = NSUserActivity.extend({
            get appClipActivationPayload() {
                overridden = this.super.appClipActivationPayload;
                return overridden;
            }
        }, { name: "LazyCategoryActivity" });
        expect(isLoaded("APActivationPayload")).toBe(true);

        var activity = Activity.alloc().initWithActivityType("org.nativescript.test");
        expect(activity.valueForKey("appClipActivationPayload")).toBeNull();
        expect(overridden).toBeNull();
    });

    it("loads the framework before replacing its member on the class", function () {
        var original = Object.getOwnPropertyDescriptor(NSUserActivity.prototype, "ndefMessagePayload");
        var calls = 0;
        Object.defineProperty(NSUserActivity.prototype, "ndefMessagePayload", {
            configurable: true,
            get: function () {
                calls++;
                return original.get.call(this);
            }
        });
        expect(isLoaded("NFCNDEFMessage")).toBe(true);

        var activity = NSUserActivity.alloc().initWithActivityType("org.nativescript.test");
        expect(activity.valueForKey("ndefMessagePayload")).toBeDefined();
        expect(calls).toBe(1);
    });

    it("reads undefined for an optional property the class turns out not to implement", function () {
        var url = NSURL.URLWithString("https://nativescript.org");
        expect(url.previewItemTitle).toBeUndefined();
        expect(url.previewItemTitle).toBeUndefined();
        expect(isLoaded("QLPreviewController")).toBe(true);
        expect(url.previewItemURL.absoluteString).toBe("https://nativescript.org");
    });

    it("binds what the base classes implement when a class loads its framework", function (done) {
        var worker = new Worker("./lazyCategoryModuleWorker.js");
        worker.onmessage = function (message) {
            worker.terminate();
            expect(message.data).toEqual({ loaded: true, optionalMember: false });
            done();
        };
        worker.onerror = function (error) {
            worker.terminate();
            done.fail(error.message);
        };
    });
});
