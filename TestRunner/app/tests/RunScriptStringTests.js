describe("runScriptString", function () {
    it("runs a script when the host calls it before the main application", function () {
        expect(global.__runScriptStringResult).toBe("2,4,6");
    });
});
