// The scripts are in TestRunner's main.m, which runs them before the main application.
describe("runScriptString", function () {
    const host = global.__runScriptString;

    it("runs a script in the global context", function () {
        expect(host.result).toBe("2,4,6");
        expect(host.receiver).toBe(globalThis);
    });

    it("gives the script a require of its own, from the app root", function () {
        expect(host.hadGlobalRequire).toBe(false);
        expect(host.required).toBe(require("~/package.json"));
    });

    it("keeps top-level declarations local to the script", function () {
        expect("runScriptStringVar" in globalThis).toBe(false);
        expect("runScriptStringFunction" in globalThis).toBe(false);
    });

    it("reports runtime and compile errors as uncaught errors", function () {
        expect(host.errors.length).toBe(2);
        expect(host.errors[0]).toBeInstanceOf(RangeError);
        expect(host.errors[0].message).toBe("thrown by a host script");
        expect(host.errors[1]).toBeInstanceOf(SyntaxError);
    });
});
