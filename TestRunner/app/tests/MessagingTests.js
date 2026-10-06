const { raisesGlobalErrors } = require("../Infrastructure/Jasmine/globalErrorSpy");

// iOS-side regression specs for the messaging tier. The shared suites under
// app/shared cover the specified behavior; these pin runtime edges that need
// native wrappers, a worker that never settles, or a collection.
describe("Messaging runtime edges", function () {
    var parkedEntry = "./messaging/parkedWorker.mjs";

    // Port and BroadcastChannel drains, worker->parent messages, worker errors
    // and the end-of-worker notification all run in post order on the event
    // loop's internal lane (timers do not: they are a separate lane). A round
    // trip through a fresh channel therefore arrives after everything already
    // queued there.
    function afterQueuedDeliveries(callback) {
        var channel = new MessageChannel();
        channel.port2.onmessage = function () {
            channel.port1.close();
            channel.port2.close();
            callback();
        };
        channel.port1.postMessage(null);
    }

    describe("transfer lists", function () {
        it("rejects a buffer a getter detached while the graph was being written", function () {
            var buffer = new ArrayBuffer(16);
            var error = null;
            try {
                structuredClone({ get x() { buffer.transfer(); return 1; } }, { transfer: [buffer] });
            } catch (e) {
                error = e;
            }
            expect(error).not.toBeNull();
            expect(error.name).toBe("DataCloneError");
        });

        it("hands a listed port over through the cloned value", function (done) {
            var channel = new MessageChannel();
            var clone = structuredClone(channel.port2, { transfer: [channel.port2] });
            expect(clone instanceof MessagePort).toBe(true);
            expect(clone).not.toBe(channel.port2);
            clone.addEventListener("message", function (event) {
                expect(event.data).toBe("through");
                clone.close();
                channel.port1.close();
                done();
            });
            channel.port1.postMessage("through");
        });

        it("closes a listed port the cloned value never names", function (done) {
            var channel = new MessageChannel();
            channel.port1.addEventListener("close", function () { done(); });
            structuredClone({}, { transfer: [channel.port2] });
        });

        it("closes a port transferred to a worker that is terminated before its entry settles", function (done) {
            var worker = new Worker(parkedEntry);
            var channel = new MessageChannel();
            channel.port1.addEventListener("close", function () { done(); });
            worker.postMessage(channel.port2, [channel.port2]);
            worker.terminate();
        });
    });

    describe("MessagePort surface", function () {
        it("runs an onclose handler when the port is closed", function () {
            var channel = new MessageChannel();
            var seen = null;
            channel.port1.onclose = function (event) { seen = event.type; };
            channel.port1.close();
            expect(seen).toBe("close");
            channel.port2.close();
        });
    });

    describe("BroadcastChannel", function () {
        it("treats the empty name as a channel like any other", function (done) {
            var a = new BroadcastChannel("");
            var b = new BroadcastChannel("");
            var c = new BroadcastChannel("");
            var got = [];
            // Anything b.close() queued for a sits ahead of c's message in a's
            // one incoming queue, so posting in the same turn still observes it.
            a.onmessage = function (event) {
                got.push(event.data);
                expect(got).toEqual(["still open"]);
                a.close();
                c.close();
                done();
            };
            b.close();
            c.postMessage("still open");
        });

        var channelId = 0;
        function channelName() {
            return "messaging-edges-" + (channelId++);
        }

        function pollGC(predicate, cb) {
            var turns = 0;
            (function poll() {
                __collect();
                if (predicate() || turns >= 100) {
                    cb();
                    return;
                }
                turns++;
                setTimeout(poll, 20);
            })();
        }

        it("delivers a message posted before the listener was attached in the same turn", function (done) {
            var name = channelName();
            var sender = new BroadcastChannel(name);
            var receiver = new BroadcastChannel(name);
            sender.postMessage("early");
            receiver.onmessage = function (event) {
                expect(event.data).toBe("early");
                sender.close();
                receiver.close();
                done();
            };
        });

        // The receiver's drain is posted when the message is dispatched, so the
        // barrier finds it already run: the message was read while the channel
        // had no listener.
        it("discards a message that arrived while the channel had no listener", function (done) {
            var name = channelName();
            var sender = new BroadcastChannel(name);
            var receiver = new BroadcastChannel(name);
            var got = [];
            sender.postMessage("unheard");
            afterQueuedDeliveries(function () {
                receiver.onmessage = function (event) {
                    got.push(event.data);
                    expect(got).toEqual(["heard"]);
                    sender.close();
                    receiver.close();
                    done();
                };
                sender.postMessage("heard");
            });
        });

        it("stops delivering when the last listener goes and resumes when one returns", function (done) {
            var name = channelName();
            var sender = new BroadcastChannel(name);
            var receiver = new BroadcastChannel(name);
            var got = [];
            var listener = function (event) { got.push(event.data); };
            receiver.addEventListener("message", listener);
            receiver.removeEventListener("message", listener);
            sender.postMessage("gone");
            afterQueuedDeliveries(function () {
                receiver.addEventListener("message", listener);
                receiver.addEventListener("message", function () {
                    expect(got).toEqual(["back"]);
                    sender.close();
                    receiver.close();
                    done();
                });
                sender.postMessage("back");
            });
        });

        it("dispatches a single MessageEvent at the channel itself", function (done) {
            var name = channelName();
            var sender = new BroadcastChannel(name);
            var receiver = new BroadcastChannel(name);
            var events = [];
            receiver.addEventListener("message", function (event) {
                expect(this).toBe(receiver);
                expect(event.currentTarget).toBe(receiver);
                events.push(event);
            });
            receiver.onmessage = function (event) { events.push(event); };
            sender.postMessage("once");
            afterQueuedDeliveries(function () {
                expect(events.length).toBe(2);
                expect(events[0]).toBe(events[1]);
                expect(events[0] instanceof MessageEvent).toBe(true);
                expect(events[0].target).toBe(receiver);
                sender.close();
                receiver.close();
                done();
            });
        });

        it("delivers to the channels of a group in creation order", function (done) {
            var name = channelName();
            var sender = new BroadcastChannel(name);
            var receivers = [];
            var order = [];
            for (var i = 0; i < 16; i++) {
                (function (index) {
                    var channel = new BroadcastChannel(name);
                    channel.onmessage = function () { order.push(index); };
                    receivers.push(channel);
                })(i);
            }
            sender.postMessage("fan");
            afterQueuedDeliveries(function () {
                var expected = [];
                for (var j = 0; j < receivers.length; j++) { expected.push(j); }
                expect(order).toEqual(expected);
                sender.close();
                receivers.forEach(function (channel) { channel.close(); });
                done();
            });
        });

        it("lets an unreferenced channel without a listener be collected", function (done) {
            var wr = (function () {
                return new WeakRef(new BroadcastChannel(channelName()));
            })();
            pollGC(function () { return wr.deref() === undefined; }, function () {
                expect(wr.deref()).toBeUndefined();
                done();
            });
        });

        it("lets a channel be collected once its last listener is removed", function (done) {
            var wr = (function () {
                var channel = new BroadcastChannel(channelName());
                channel.onmessage = function () {};
                channel.onmessage = null;
                return new WeakRef(channel);
            })();
            pollGC(function () { return wr.deref() === undefined; }, function () {
                expect(wr.deref()).toBeUndefined();
                done();
            });
        });

        it("lets a closed channel be collected even with a listener", function (done) {
            var wr = (function () {
                var channel = new BroadcastChannel(channelName());
                channel.onmessage = function () {};
                channel.close();
                return new WeakRef(channel);
            })();
            pollGC(function () { return wr.deref() === undefined; }, function () {
                expect(wr.deref()).toBeUndefined();
                done();
            });
        });

        it("keeps an unreferenced channel with a messageerror listener alive", function (done) {
            var wr = (function () {
                var channel = new BroadcastChannel(channelName());
                channel.onmessageerror = function () {};
                return new WeakRef(channel);
            })();
            var turns = 0;
            (function poll() {
                __collect();
                if (++turns < 10) {
                    setTimeout(poll, 20);
                    return;
                }
                var channel = wr.deref();
                expect(channel instanceof BroadcastChannel).toBe(true);
                if (channel) { channel.close(); }
                done();
            })();
        });

        it("keeps delivering to an unreferenced channel that has a listener", function (done) {
            var name = channelName();
            var sender = new BroadcastChannel(name);
            // Reached through this variable so the handler's closure holds no
            // reference to the channel.
            var onDelivered = null;
            (function () {
                new BroadcastChannel(name).onmessage = function (event) {
                    onDelivered(event);
                };
            })();
            var turns = 0;
            (function poll() {
                __collect();
                if (++turns < 10) {
                    setTimeout(poll, 20);
                    return;
                }
                onDelivered = function (event) {
                    expect(event.data).toBe("still here");
                    sender.close();
                    event.target.close();
                    done();
                };
                sender.postMessage("still here");
            })();
        });
    });

    describe("node:worker_threads", function () {
        var wt = require("node:worker_threads");

        it("exposes the emitter surface on parentPort", function (done) {
            // The shim resolves the entry from the app root, not from the
            // requiring test file, hence the ~/ form.
            var worker = new wt.Worker("~/tests/messaging/parentPortWorker.js");
            var got = [];
            worker.on("message", function (value) {
                got.push(value);
                if (got.length === 3) {
                    expect(got).toEqual([{ once: 1 }, { on: 1 }, { on: 2 }]);
                    worker.terminate();
                    done();
                }
            });
            worker.on("error", function (error) {
                fail("worker error: " + error.message);
                worker.terminate();
                done();
            });
            worker.postMessage(1);
            worker.postMessage(2);
        });

        it("lets the same listener be on() and once() at the same time", function (done) {
            var worker = new wt.Worker("~/tests/messaging/parentPortOnceWorker.js");
            var got = [];
            worker.on("message", function (value) {
                if (value !== "end") {
                    got.push(value);
                    return;
                }
                // Three messages: the on() registration fires for all three,
                // the once() one only for the first. The worker answers "end"
                // after every reply to the messages before it.
                expect(got).toEqual([1, 2, 3, 4]);
                worker.terminate();
                done();
            });
            worker.on("error", function (error) {
                fail("worker error: " + error.message);
                worker.terminate();
                done();
            });
            worker.postMessage("a");
            worker.postMessage("b");
            worker.postMessage("c");
            worker.postMessage("end");
        });

        it("relays transferred ports to parentPort message events", function (done) {
            var worker = new wt.Worker("~/tests/messaging/parentPortPortsWorker.js");
            var channel = new MessageChannel();
            worker.on("message", function (value) {
                expect(value).toBe(1);
                channel.port1.close();
                worker.terminate();
                done();
            });
            worker.on("error", function (error) {
                fail("worker error: " + error.message);
                worker.terminate();
                done();
            });
            worker.postMessage(channel.port2, [channel.port2]);
        });

        it("forwards the option bag to the runtime's Worker", function () {
            expect(function () {
                new wt.Worker("~/tests/messaging/parentPortWorker.js", {
                    resourceLimits: { maxOldGenerationSizeMb: "not a number" },
                });
            }).toThrowError(TypeError);
        });
    });

    // The MessageEvent constructor defaults an undefined `data` to null, as Web
    // IDL requires of its init dictionary. A delivered message is not built
    // from a dictionary: it carries whatever the payload deserialized to.
    describe("undefined payloads", function () {
        var payloads = [undefined, null, false, 0, ""];
        // Closed after every spec, so one that failed or timed out leaves no
        // worker or channel behind. terminate() and close() are idempotent.
        var cleanups = [];
        afterEach(function () {
            cleanups.forEach(function (cleanup) { cleanup(); });
            cleanups = [];
        });

        // fail() throws in this runner, which would skip done() when called
        // from an event handler.
        function failOnWorkerError(done) {
            return function (error) {
                expect("worker error: " + error.message).toBeNull();
                done();
            };
        }

        function expectPayloads(events) {
            expect(events.map(function (event) { return event.data; })).toEqual(payloads);
            expect(events[0].data).toBeUndefined();
            expect("data" in events[0]).toBe(true);
        }

        it("arrive unchanged on a MessagePort", function (done) {
            var channel = new MessageChannel();
            // The receiver first: closing only the sender queues the close
            // behind the messages, which would still be delivered.
            cleanups.push(function () { channel.port2.close(); channel.port1.close(); });
            var events = [];
            channel.port2.onmessage = function (event) {
                events.push(event);
                if (events.length === payloads.length) {
                    expectPayloads(events);
                    done();
                }
            };
            payloads.forEach(function (payload) { channel.port1.postMessage(payload); });
        });

        it("arrive unchanged on a BroadcastChannel", function (done) {
            var sender = new BroadcastChannel("undefined-payloads");
            var receiver = new BroadcastChannel("undefined-payloads");
            cleanups.push(function () { sender.close(); receiver.close(); });
            var events = [];
            receiver.onmessage = function (event) {
                events.push(event);
                if (events.length === payloads.length) {
                    expectPayloads(events);
                    done();
                }
            };
            payloads.forEach(function (payload) { sender.postMessage(payload); });
        });

        it("arrive unchanged in a worker and back on its Worker object", function (done) {
            var worker = new Worker("./messaging/describeDataWorker.js");
            cleanups.push(function () { worker.terminate(); });
            var events = [];
            worker.onmessage = function (event) {
                events.push(event);
                if (events.length === 2) {
                    expect(events[0].data).toEqual({ received: "undefined" });
                    expect(events[1].data).toBeUndefined();
                    expect("data" in events[1]).toBe(true);
                    done();
                }
            };
            worker.onerror = failOnWorkerError(done);
            worker.postMessage(undefined);
        });

        it("arrive unchanged on a node:worker_threads parentPort", function (done) {
            var wt = require("node:worker_threads");
            var worker = new wt.Worker("~/tests/messaging/parentPortDescribeWorker.js");
            cleanups.push(function () { worker.terminate(); });
            worker.on("message", function (value) {
                expect(value).toEqual({ received: "undefined" });
                done();
            });
            worker.on("error", failOnWorkerError(done));
            worker.postMessage(undefined);
        });

        it("still default to null in a constructed MessageEvent", function () {
            expect(new MessageEvent("message").data).toBeNull();
            expect(new MessageEvent("message", { data: undefined }).data).toBeNull();
        });
    });

    describe("markAsUncloneable", function () {
        it("rejects an object marked while the clone that reaches it is written", function (done) {
            var worker = new Worker("./messaging/uncloneableInGetterWorker.js");
            worker.onmessage = function (event) {
                expect(event.data).toEqual({ threw: true, name: "DataCloneError" });
                worker.terminate();
                done();
            };
            // fail() throws in this runner, which would skip done() when called
            // from an event handler.
            worker.onerror = function (error) {
                expect("worker error: " + error.message).toBeNull();
                worker.terminate();
                done();
            };
        });

        it("rejects a marked object reached after the getter that created the brand", function (done) {
            var worker = new Worker("./messaging/uncloneableAfterGetterWorker.js");
            worker.onmessage = function (event) {
                expect(event.data).toEqual({ threw: true, name: "DataCloneError" });
                worker.terminate();
                done();
            };
            // fail() throws in this runner, which would skip done() when called
            // from an event handler.
            worker.onerror = function (error) {
                expect("worker error: " + error.message).toBeNull();
                worker.terminate();
                done();
            };
        });
    });

    describe("environment data keys", function () {
        function thrownMessage(fn) {
            try {
                fn();
            } catch (e) {
                return e && e.message;
            }
            return "nothing thrown";
        }

        it("throws what a key's toString throws instead of using the empty-string key", function () {
            var wt = require("node:worker_threads");
            var key = { toString: function () { throw new Error("key toString failed"); } };
            wt.setEnvironmentData("", "empty");
            try {
                expect(thrownMessage(function () { wt.setEnvironmentData(key, "other"); }))
                    .toBe("key toString failed");
                expect(thrownMessage(function () { wt.getEnvironmentData(key); }))
                    .toBe("key toString failed");
                expect(thrownMessage(function () { wt.setEnvironmentData(key); }))
                    .toBe("key toString failed");
                expect(wt.getEnvironmentData("")).toBe("empty");
            } finally {
                wt.setEnvironmentData("");
            }
        });
    });

    describe("worker error reporting", function () {
        // A worker boots on its own thread, so the first error arrives whenever
        // the runner gets to it.
        var originalTimeout;
        beforeEach(function () {
            originalTimeout = jasmine.DEFAULT_TIMEOUT_INTERVAL;
            jasmine.DEFAULT_TIMEOUT_INTERVAL = 60000;
        });
        afterEach(function () {
            jasmine.DEFAULT_TIMEOUT_INTERVAL = originalTimeout;
        });

        it("reports an error the Worker object left unhandled to the parent scope", raisesGlobalErrors(function (done) {
            var seen = [];
            var listener = function (event) {
                seen.push(event);
                event.preventDefault();
            };
            addEventListener("error", listener);
            var worker = new Worker("./messaging/throwingWorker.js");
            // A top-level throw ends the worker, and its end is reported after
            // everything the worker thread posted.
            worker.addEventListener("nsworkerended", function () {
                removeEventListener("error", listener);
                expect(seen.length).toBe(1);
                if (seen.length > 0) {
                    expect(seen[0].message).toContain("boom from worker");
                    expect(seen[0].error instanceof Error).toBe(true);
                    expect(seen[0].error.message).toBe("boom from worker");
                }
                done();
            });
        }));

        it("lets a node:worker_threads 'error' listener consume the error", function (done) {
            var wt = require("node:worker_threads");
            var globalErrors = [];
            var listener = function (event) {
                globalErrors.push(event.message);
                event.preventDefault();
            };
            addEventListener("error", listener);
            var worker = new wt.Worker("~/tests/messaging/throwingWorker.js");
            var errors = [];
            worker.on("error", function (error) { errors.push(error); });
            worker.on("exit", function () {
                removeEventListener("error", listener);
                expect(errors.length).toBe(1);
                var error = errors[0];
                if (error !== undefined) {
                    expect(error instanceof Error).toBe(true);
                    expect(error.name).toBe("Error");
                    expect(error.message).toBe("boom from worker");
                    expect(error.stack).toContain("boom from worker");
                }
                expect(globalErrors).toEqual([]);
                done();
            });
        });

        it("hands a node:worker_threads 'error' listener a thrown DOMException's name and message", function (done) {
            var wt = require("node:worker_threads");
            var worker = new wt.Worker("~/tests/messaging/domExceptionThrowingWorker.js");
            worker.on("error", function (error) {
                expect(error instanceof Error).toBe(true);
                expect(error.name).toBe("AbortError");
                expect(error.message).toBe("aborted in a worker");
                worker.terminate();
                done();
            });
        });

        it("rebuilds the error a worker's onerror threw exactly, even when its stack getter throws", function (done) {
            var wt = require("node:worker_threads");
            var worker = new wt.Worker("~/tests/messaging/onerrorRethrowingWorker.js");
            worker.on("error", function (error) {
                expect(error instanceof TypeError).toBe(true);
                expect(error.message).toBe("before\0after \uD800");
                worker.terminate();
                done();
            });
            worker.postMessage("go");
        });

        it("calls a node:worker_threads once listener once when an earlier listener emits again", function () {
            var wt = require("node:worker_threads");
            var worker = new wt.Worker("~/tests/eventLoopEchoWorker.js");
            var calls = 0;
            var nested = false;
            worker.on("probe", function () {
                if (!nested) {
                    nested = true;
                    worker.emit("probe");
                }
            });
            worker.once("probe", function () { calls++; });
            worker.emit("probe");
            worker.terminate();
            expect(calls).toBe(1);
        });

        it("routes a throw from a parentPort listener to the parent's 'error' listeners", function (done) {
            var wt = require("node:worker_threads");
            var worker = new wt.Worker("~/tests/messaging/parentPortThrowingWorker.js");
            var errors = [];
            var finished = false;
            var finish = function () {
                if (finished) {
                    return;
                }
                finished = true;
                clearTimeout(guard);
                expect(errors.length).toBe(1);
                expect(errors[0] instanceof TypeError).toBe(true);
                expect(errors[0].name).toBe("TypeError");
                expect(errors[0].message).toBe("thrown by a parentPort listener");
                worker.terminate();
                done();
            };
            // Nothing else settles the spec when the error never arrives.
            var guard = setTimeout(finish, 10000);
            worker.on("error", function (error) {
                errors.push(error);
                if (errors.length === 1) {
                    // Echoed only after the worker has finished handling "go",
                    // so a second report of that throw would arrive first.
                    worker.postMessage("sync");
                }
            });
            worker.on("message", function (value) {
                if (value === "sync") {
                    finish();
                }
            });
            worker.postMessage("go");
        });

        it("forwards the error a throwing scope onerror raised for a rejection, once", function (done) {
            var worker = new Worker("./messaging/rejectingWorker.js");
            var messages = [];
            worker.onerror = function (event) {
                messages.push(event.message);
                event.preventDefault();
                if (messages.length === 1) {
                    // Echoed only after the worker has reported the rejection,
                    // so a second report would arrive first.
                    worker.postMessage("sync");
                }
            };
            worker.onmessage = function () {
                expect(messages.length).toBe(1);
                expect(messages[0]).toContain("thrown by scope onerror");
                worker.terminate();
                done();
            };
        });

        it("reports an error onclose threw while the entry script was still running", function (done) {
            var worker = new Worker("./messaging/throwingOncloseWorker.js");
            worker.onerror = function (event) {
                event.preventDefault();
                expect(event.message).toContain("boom from onclose");
                worker.terminate();
                done();
            };
        });
    });

    describe("AbortSignal handler attribute accounting", function () {
        function pollGC(predicate, cb) {
            var turns = 0;
            (function poll() {
                __collect();
                if (predicate() || turns >= 100) {
                    cb();
                    return;
                }
                turns++;
                setTimeout(poll, 20);
            })();
        }

        it("a timeout signal whose onabort was only ever set to null is collectable", function (done) {
            var wr = (function () {
                var signal = AbortSignal.timeout(60000);
                signal.onabort = null;
                return new WeakRef(signal);
            })();
            pollGC(function () { return wr.deref() === undefined; }, function () {
                expect(wr.deref()).toBeUndefined();
                done();
            });
        });

        it("a timeout signal whose onabort was cleared again is collectable", function (done) {
            var wr = (function () {
                var signal = AbortSignal.timeout(60000);
                signal.onabort = function () {};
                signal.onabort = null;
                return new WeakRef(signal);
            })();
            pollGC(function () { return wr.deref() === undefined; }, function () {
                expect(wr.deref()).toBeUndefined();
                done();
            });
        });

        it("a timeout signal with an onabort handler survives GC and still aborts", function (done) {
            var reasonName = null;
            (function () {
                AbortSignal.timeout(100).onabort = function (event) {
                    reasonName = event.target.reason.name;
                };
            })();
            __collect();
            pollGC(function () { return reasonName !== null; }, function () {
                expect(reasonName).toBe("TimeoutError");
                done();
            });
        });
    });
});
