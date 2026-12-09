describe(module.id, function () {
    it("load-empty-file", function(){
        let emptyModule = require("./empty-file");
        expect(emptyModule !== undefined).toBe(true);
     });

     it("not strict by default", function(){
        let module = require("./strict-violation-default");
        expect(module).toBeDefined();
     });
});
