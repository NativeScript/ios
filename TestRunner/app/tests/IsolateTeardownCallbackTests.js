// Native threads keep calling into a worker's isolate while that worker is
// torn down. Calls that were already waiting for the isolate's Locker when the
// teardown took it must not touch the isolate once it is gone.
describe("Collection adapters read from native threads", function () {
    var ROUNDS = 3;

    var originalTimeout;
    beforeEach(function () {
        originalTimeout = jasmine.DEFAULT_TIMEOUT_INTERVAL;
        jasmine.DEFAULT_TIMEOUT_INTERVAL = 20000;
    });
    afterEach(function () {
        jasmine.DEFAULT_TIMEOUT_INTERVAL = originalTimeout;
    });

    function terminateWhileQueried(kind, round, done) {
        if (round === ROUNDS) {
            done();
            return;
        }
        var worker = new Worker("./collectionAdapterQueryWorker.js");
        worker.onmessage = function (msg) {
            expect(msg.data).toBe("querying");
            setTimeout(function () {
                worker.terminate();
                // Each round's last release happens before the next one starts.
                (function poll() {
                    if (TNSTestNativeCallbacks.queriesInFlight() > 0) {
                        setTimeout(poll, 10);
                        return;
                    }
                    terminateWhileQueried(kind, round + 1, done);
                })();
            }, 20);
        };
        worker.onerror = function (e) {
            worker.terminate();
            expect(String(e && e.message ? e.message : e)).toBe("<no worker error>");
            done();
        };
        worker.postMessage(kind);
    }

    it("survive the teardown of the worker that made an array adapter", function (done) {
        terminateWhileQueried("array", 0, done);
    });

    it("survive the teardown of the worker that made a dictionary adapter", function (done) {
        terminateWhileQueried("dictionary", 0, done);
    });

    // Fast enumeration reads each batch against a -count read before it, so
    // the isolate goes away between the two.
    it("survive the teardown of the worker that made an array adapter native code walks", function (done) {
        terminateWhileQueried("walked array", 0, done);
    });

    // A copy spans several Locker sections, so the isolate goes away between two.
    it("survive the teardown of the worker that made an adapter native code copies", function (done) {
        terminateWhileQueried("copied array", 0, function () {
            terminateWhileQueried("copied dictionary", 0, done);
        });
    });

    it("enumerate a Map's dictionary adapter off its isolate's thread", function (done) {
        TNSTestNativeCallbacks.queryFromThreadsForMilliseconds(new Map([["a", 1], ["b", 2]]), 2, 50);
        (function poll() {
            if (TNSTestNativeCallbacks.queriesInFlight() > 0) {
                setTimeout(poll, 10);
                return;
            }
            done();
        })();
    });
});
