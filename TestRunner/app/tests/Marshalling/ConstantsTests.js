describe(module.id, function () {
    afterEach(function () {
        TNSClearOutput();
    });

    it("SimpleNSStringConstant", function () {
        expect(NSRangeException).toBe('NSRangeException');
    });

    it("ConstantsEquality", function () {
        expect(TNSConstant).toBe("TNSConstant");
    });

    it("CompileTimeConstant", function () {
        expect(TNSStaticConstant).toBe(-42);
    });
});
