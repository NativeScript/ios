describe("worker autorelease pools", function () {
    it("drains objects autoreleased by the entry script before the worker's first callout", function (done) {
        var worker = new Worker("~/tests/autoreleasePoolBootWorker.js");
        worker.onmessage = function (e) {
            // The worker is still running here, so a drain at its exit
            // cannot account for the dealloc.
            expect(e.data.aliveDuringEntry).toBe(true);
            expect(e.data.aliveAfterBoot).toBe(false);
            worker.terminate();
            done();
        };
    });
});
