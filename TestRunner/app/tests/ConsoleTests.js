describe("console", function () {
    // Must pass the runtime's isStackFrame check, or the test proves nothing.
    var stackLike =
        "Error: boom\n" +
        "    at onTap (file:///app/bundle.mjs:12:34)\n" +
        "    at file:///app/vendor.mjs:56:78";

    var hadRemap;
    var originalRemap;
    var remapCalls;

    beforeEach(function () {
        hadRemap = Object.prototype.hasOwnProperty.call(global, "__ns_remapStack");
        originalRemap = global.__ns_remapStack;
        remapCalls = [];
        global.__ns_remapStack = function (raw) {
            remapCalls.push(raw);
            return raw;
        };
    });

    afterEach(function () {
        if (hadRemap) {
            global.__ns_remapStack = originalRemap;
        } else {
            delete global.__ns_remapStack;
        }
    });

    it("does not remap stack frames in logged output", function () {
        console.log(stackLike);
        console.info(stackLike);
        console.warn(stackLike);
        console.error(stackLike);
        console.error(new Error("boom"));
        console.trace(stackLike);

        expect(remapCalls.length).toBe(0);
    });
});
