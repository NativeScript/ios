describe("Exception Handling Tests", function () {
    // Global lookups go through the runtime's named-property interceptor, which
    // must report "not found" for names that are neither JS nor native metadata.
    it("reads an unknown global property as undefined", function () {
        expect(global.CanvasModule).toBeUndefined();
    });

    it("throws ReferenceError for an unknown bare identifier", function () {
        expect(function () {
            someNonExistentGlobalFunction.call();
        }).toThrowError(ReferenceError);
    });
});
