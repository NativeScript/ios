describe("GC finalizer callbacks", function () {
    // Under the rooted wrapper lifetime mode, a dead wrapper's object is
    // released from a queue drained on entry to native calls, and a natively
    // retained object only becomes collectable once its holder's release ran.
    // Under the resurrecting mode the extra rounds change nothing.
    function collectAndDrain() {
        for (var round = 0; round < 3; round++) {
            __collect();
            NSObject.new();
        }
    }

    // A finalizer callback runs from V8's GC epilogue. Since 14.9,
    // Heap::CollectGarbage holds a DisallowJavascriptExecution across the whole
    // collection, so entering JS from one is a GRACEFUL_FATAL that aborts the
    // process rather than throwing. The runtime reaches JS on that path
    // whenever disposing a wrapper releases an ObjC object whose -dealloc hits
    // a JS-implemented override, which is why v8_resurrecting_finalizers.patch
    // lifts the scope for the finalizer drain. Without that lift this spec does
    // not fail, it kills the test host.
    it("may run a JS override reached from -dealloc", function () {
        var calls = 0;

        var DeallocReentry = TNSApi.extend({
            methodCalledInDealloc: function () {
                calls++;
            }
        }, { name: "TNSApiDeallocReentry" });

        // The holder is released by its own finalizer, and releasing it drops
        // the last reference to the subclass instance, so the override runs
        // inside the GC callback rather than from ordinary JS.
        (function () {
            var holder = NSMutableArray.alloc().init();
            holder.addObject(DeallocReentry.alloc().init());
        })();

        __collect();
        var sink = 0;
        for (var i = 0; i < 200000; i++) {
            sink += i % 7;
        }
        collectAndDrain();

        expect(sink).toBeGreaterThan(0);
        expect(calls).toBe(1);
    });

    // A JS callback dispatched to a background queue holds the isolate's
    // Locker there, so a collection and its finalizers can run off the main
    // thread. The native releases they make must still happen on it.
    it("releases natively on the runtime's thread after a background collection", function (done) {
        var threads = [];
        var DeallocThread = TNSApi.extend({
            methodCalledInDealloc: function () {
                threads.push(NSThread.isMainThread);
            }
        }, { name: "TNSApiDeallocThread" });

        // Owned only through its wrapper, so its finalizer releases it. Held
        // until the background block, so no collection on the main thread
        // gets to it first.
        var keep = DeallocThread.alloc().init();

        var deallocsInBlock = -1;
        var queue = dispatch_get_global_queue(qos_class_t.QOS_CLASS_DEFAULT, 0);
        dispatch_async(queue, function () {
            keep = null;
            scrubStack();
            __collect();
            __collect();
            deallocsInBlock = threads.length;
        });

        var attempts = 200;
        (function poll() {
            if (threads.length > 0 || --attempts === 0) {
                expect(deallocsInBlock).toBe(0);
                expect(threads).toEqual([true]);
                done();
                return;
            }
            setTimeout(poll, 10);
        })();
    });

    // An object that first reached JS on a background thread has no tie to the
    // runtime's thread, so its release stays with the collection that ran there.
    // The rooted and canary lifetime modes release through a queue drained on
    // the runtime's thread instead.
    it("releases a background-born object where the background collection runs", function (done) {
        var resurrecting = require("ns:runtime").getConfig("wrapperLifetimeMode") === "resurrecting";
        var threads = [];
        var DeallocThread = TNSApi.extend({
            methodCalledInDealloc: function () {
                threads.push(NSThread.isMainThread);
            }
        }, { name: "TNSApiDeallocBackgroundThread" });

        var queue = dispatch_get_global_queue(qos_class_t.QOS_CLASS_DEFAULT, 0);
        dispatch_async(queue, function () {
            (function () {
                DeallocThread.alloc().init();
            })();
            scrubStack();
            __collect();
            __collect();
        });

        var attempts = 200;
        (function poll() {
            if (threads.length > 0 || --attempts === 0) {
                expect(threads).toEqual([!resurrecting]);
                done();
                return;
            }
            setTimeout(poll, 10);
        })();
    });

    // A wrapper built for an object whose release still waits for the
    // runtime's thread adopts that release as its own retain. The block below
    // holds the Locker throughout, so the release cannot run in between.
    function defineTakeoverWithExtends(onDealloc) {
        return (function (_super) {
            __extends(TNSApiReleaseTakeoverTS, _super);
            function TNSApiReleaseTakeoverTS() {
                return (_super !== null && _super.apply(this, arguments)) || this;
            }
            TNSApiReleaseTakeoverTS.prototype.methodCalledInDealloc = onDealloc;
            return TNSApiReleaseTakeoverTS;
        })(TNSApi);
    }

    function collectAndWait(rounds, callback) {
        scrubStack();
        __collect();
        __collect();
        setTimeout(function () {
            if (rounds > 1) {
                collectAndWait(rounds - 1, callback);
            } else {
                callback();
            }
        }, 10);
    }

    [
        {
            suffix: " (extend)",
            // No retain/release swizzle: natively held instances are not kept.
            keepsWrapper: false,
            observed: false,
            define: function (onDealloc) {
                return TNSApi.extend({ methodCalledInDealloc: onDealloc }, { name: "TNSApiReleaseTakeover" });
            }
        },
        {
            suffix: " (__extends)",
            keepsWrapper: true,
            observed: false,
            define: defineTakeoverWithExtends
        },
        {
            // The instance's class is then the NSKVONotifying_ subclass of
            // the JS class.
            suffix: " (__extends, key-value observed)",
            keepsWrapper: true,
            observed: true,
            define: defineTakeoverWithExtends
        }
    ].forEach(function (variant) {
        it("hands a waiting release to the wrapper that replaces it" + variant.suffix, function (done) {
            var threads = [];
            var Klass = variant.define(function () {
                threads.push(NSThread.isMainThread);
            });

            // Held until the background block, so its wrapper is still the
            // main thread's when the block releases it.
            var first = Klass.alloc().init();
            var observer = NSObject.alloc().init();
            if (variant.observed) {
                first.addObserverForKeyPathOptionsContext(observer, "strokeColor", 0, null);
            }
            var holder = NSMutableArray.alloc().init();
            holder.addObject(first);

            var retainCount = -1;
            var queue = dispatch_get_global_queue(qos_class_t.QOS_CLASS_DEFAULT, 0);
            dispatch_async(queue, function () {
                __releaseNativeCounterpart(first);
                first = null;
                var again = holder.objectAtIndex(0);
                again.marker = "kept";
                // The holder's reference and the adopted one.
                retainCount = again.retainCount();
            });

            var attempts = 200;
            (function poll() {
                if (retainCount === -1 && --attempts > 0) {
                    setTimeout(poll, 10);
                    return;
                }
                expect(retainCount).toBe(2);
                collectAndWait(2, function () {
                    expect(threads).toEqual([]);
                    if (variant.keepsWrapper) {
                        expect(holder.objectAtIndex(0).marker).toBe("kept");
                    }
                    if (variant.observed) {
                        holder.objectAtIndex(0).removeObserverForKeyPath(observer, "strokeColor");
                    }
                    holder.removeAllObjects();
                    collectAndWait(3, function () {
                        expect(threads).toEqual([true]);
                        done();
                    });
                });
            })();
        });
    });

    // Releases wait in batches, and one of them can run JS (a -dealloc
    // implemented in JS) that wraps an object whose own release comes later
    // in the same batch. The order within a batch is unspecified, so the
    // instance whose -dealloc does the wrapping is rarely the last one.
    it("lets a wrapper adopt a release that waits behind the one running JS", function (done) {
        var Held = defineTakeoverWithExtends(function () {});
        var count = 16;
        var holder = NSMutableArray.alloc().init();
        var held = [];
        for (var i = 0; i < count; i++) {
            var instance = Held.alloc().init();
            held.push(instance);
            holder.addObject(instance);
        }

        var wrapped = 0;
        var Trigger = TNSApi.extend({
            methodCalledInDealloc: function () {
                for (var j = 0; j < count; j++) {
                    holder.objectAtIndex(j).marker = j;
                    wrapped++;
                }
            }
        }, { name: "TNSApiReleaseBatchTrigger" });
        var trigger = Trigger.alloc().init();

        var queue = dispatch_get_global_queue(qos_class_t.QOS_CLASS_DEFAULT, 0);
        dispatch_async(queue, function () {
            for (var k = 0; k < count; k++) {
                __releaseNativeCounterpart(held[k]);
            }
            held = null;
            __releaseNativeCounterpart(trigger);
            trigger = null;
        });

        var attempts = 200;
        (function poll() {
            if (wrapped === 0 && --attempts > 0) {
                setTimeout(poll, 10);
                return;
            }
            expect(wrapped).toBe(count);
            collectAndWait(2, function () {
                var markers = [];
                var expected = [];
                for (var m = 0; m < count; m++) {
                    markers.push(holder.objectAtIndex(m).marker);
                    expected.push(m);
                }
                expect(markers).toEqual(expected);
                holder.removeAllObjects();
                done();
            });
        })();
    });

    // A GcProtected (natively retained) instance is resurrected by its
    // finalizer, but anything reachable only through it is queued in the same
    // GC and disposed — the resurrected parent then holds "husks" whose
    // internal field was neutered to undefined. Touching a husk must never
    // read the dead field as an External (which fabricates a garbage wrapper
    // pointer — the unguarded behavior segfaulted in
    // Interop::SetStructPropertyValue). Under the default
    // releasedObjectPolicy ("report") the operation no-ops and a
    // `releasednativeaccess` event fires (deduplicated per object); under
    // "throw" it throws a catchable ReferenceError. See the "Known hazard"
    // section of docs/knowledge/v8-resurrecting-finalizers.md.
    it("reports or throws (never crashes) when touching a released object through a resurrected parent", function (done) {
        // Only the TypeScript __extends path installs the retain/release
        // swizzles that GcProtect (and thus resurrection) depends on.
        var HuskParent = (function (_super) {
            __extends(HuskParent, _super);
            function HuskParent() {
                return (_super !== null && _super.apply(this, arguments)) || this;
            }
            return HuskParent;
        })(NSObject);

        var N = 16;
        var holder = NSMutableArray.alloc().init();

        (function create() {
            for (var i = 0; i < N; i++) {
                var t = HuskParent.alloc().init();
                // Structs keep their storage while reachable and never husk;
                // a Reference still has a finalizer of its own.
                t.buddy = new interop.Reference(interop.types.int32, 3);
                t.__mine = true;
                holder.addObject(t); // native-only retain → GcProtect
            }
        })();

        // Overwrite the stack region that held the creation locals so
        // conservative stack scanning cannot keep the dead wrappers alive.
        (function scrub(n) {
            return n > 0 ? scrub(n - 1) + n : 0;
        })(300);
        __collect();
        __collect();

        var husks = [];
        for (var i = 0; i < N; i++) {
            var t2 = holder.objectAtIndex(i);
            if (t2.__mine !== true) {
                // Wrapper was disposed instead of resurrected — not this
                // spec's scenario.
                continue;
            }
            var b = t2.buddy;
            var neutered = false;
            try {
                interop.handleof(b);
            } catch (e) {
                neutered = true;
            }
            if (neutered) {
                husks.push(b);
            }
        }

        // Zero husks is a legal (if unlucky) outcome — the assertions below
        // are the guard; this log keeps the coverage observable.
        TNSLog("husk spec: " + husks.length + "/" + N + " husks formed");
        if (husks.length === 0) {
            done();
            return;
        }

        var events = [];
        var onReleased = function (e) {
            events.push(e);
        };
        global.addEventListener("releasednativeaccess", onReleased);

        var husk = husks[0];
        var rect = CGRectMake(0, 0, 100, 100);

        // Default policy: report — the operations no-op.
        rect.origin = husk;
        expect(rect.origin.x).toBe(0);
        expect(husk[0]).toBeUndefined();

        // Throw policy: same touches become catchable ReferenceErrors.
        var runtime = require("ns:runtime");
        runtime.setConfig("releasedObjectPolicy", "throw");
        expect(function () {
            rect.origin = husk;
        }).toThrowError(/released/);
        expect(function () {
            return husk[0];
        }).toThrowError(/released/);
        runtime.setConfig("releasedObjectPolicy", "report");

        // The event dispatches on the microtask queue; assert after a turn.
        setTimeout(function () {
            global.removeEventListener("releasednativeaccess", onReleased);
            // One event: the first touch reports, the second is deduplicated
            // per object, and throw-mode touches never report.
            expect(events.length).toBe(1);
            expect(events[0].operation).toBe("struct field assignment");
            expect(String(events[0].error)).toMatch(/released/);
            done();
        }, 0);
    });

    it("keeps a struct view reachable only through a resurrected parent intact", function () {
        var StructParent = (function (_super) {
            __extends(StructParent, _super);
            function StructParent() {
                return (_super !== null && _super.apply(this, arguments)) || this;
            }
            return StructParent;
        })(NSObject);

        var N = 16;
        var holder = NSMutableArray.alloc().init();
        (function create() {
            for (var i = 0; i < N; i++) {
                var t = StructParent.alloc().init();
                // Only the view is held; its root is reachable through it alone.
                t.size = CGRectMake(1, 2, 3, 4).size;
                t.__mine = true;
                holder.addObject(t);
            }
        })();

        scrubStack();
        __collect();
        __collect();

        for (var i = 0; i < N; i++) {
            var t2 = holder.objectAtIndex(i);
            if (t2.__mine !== true) {
                continue;
            }
            expect(t2.size.width).toBe(3);
            expect(t2.size.height).toBe(4);
            t2.size.width = 5;
            expect(t2.size.width).toBe(5);
        }
        holder.removeAllObjects();
    });

    // Overwrites the stack region that held the creation locals so
    // conservative stack scanning cannot keep dead wrappers alive.
    function scrubStack() {
        return (function scrub(n) {
            return n > 0 ? scrub(n - 1) + n : 0;
        })(300);
    }

    // Retiring a registration has to reset the persistent, not just drop its
    // weakness: a handle left non-weak is a strong root, so the object it
    // names can never be collected again.
    it("frees the handle of an object retired by __releaseNativeCounterpart", function (done) {
        var ref;
        (function () {
            var obj = TNSObjCTypes.alloc().init();
            ref = new WeakRef(obj);
            __releaseNativeCounterpart(obj);
        })();

        scrubStack();
        __collect();
        setTimeout(function () {
            __collect();
            expect(ref.deref()).toBeUndefined();
            done();
        }, 0);
    });

    // Retirement reached from a -dealloc that a finalizer drove: it frees the
    // victim's state while the drain is mid-iteration over the handle table.
    it("retires another registration from a -dealloc reached by the drain", function () {
        var victims = [];
        var retired = 0;

        var DeallocRetire = TNSApi.extend({
            methodCalledInDealloc: function () {
                var victim = victims.pop();
                if (victim !== undefined) {
                    __releaseNativeCounterpart(victim);
                    retired++;
                }
            }
        }, { name: "TNSApiDeallocRetire" });

        // Kept alive by JS for the whole spec, so each retirement hits a live
        // registration rather than one the same GC already queued.
        var keepAlive = NSMutableArray.alloc().init();
        for (var i = 0; i < 8; i++) {
            var victim = TNSObjCTypes.alloc().init();
            keepAlive.addObject(victim);
            victims.push(victim);
        }

        (function () {
            var holder = NSMutableArray.alloc().init();
            for (var j = 0; j < 8; j++) {
                holder.addObject(DeallocRetire.alloc().init());
            }
        })();

        scrubStack();
        collectAndDrain();

        expect(retired).toBeGreaterThan(0);
        expect(keepAlive.count).toBe(8);
    });

    // Collection adapters reset their own persistent and delete wrappers from
    // -dealloc; a graph of them dies in one drain, so those resets land while
    // the finalizer that released the graph is still on the stack.
    it("survives adapter deallocs cascading out of a finalizer", function () {
        var rounds = 24;

        (function () {
            for (var i = 0; i < rounds; i++) {
                var holder = NSMutableArray.alloc().init();
                holder.addObject([1, 2, 3]);
                holder.addObject({ a: 1, b: 2 });
                holder.addObject(new Uint8Array(8));
                holder.addObject(NSMutableArray.arrayWithArray([[i], { i: i }]));
            }
        })();

        scrubStack();
        __collect();
        __collect();

        // A live adapter still answers after the sweep.
        var survivor = NSMutableArray.arrayWithArray([1, 2, 3]);
        expect(survivor.count).toBe(3);
        expect(survivor.objectAtIndex(1)).toBe(2);
    });

    // Allocation pressure shaped like the field workload: native lazy-global
    // paths (TextDecoder, atob/btoa) interleaved with adapter marshalling, so
    // a wrapper freed twice lands on somebody else's live allocation.
    function churn(rounds) {
        var decoder = new TextDecoder();
        var sink = 0;
        for (var i = 0; i < rounds; i++) {
            sink += decoder.decode(new Uint8Array([65, 66, 67, i % 128])).length;
            sink += atob(btoa("churn-" + i)).length;
            var probe = NSMutableArray.alloc().init();
            probe.addObject([i, i + 1]);
            probe.addObject(new Uint8Array(8));
            probe.addObject({ k: i });
            sink += probe.count;
        }
        return sink;
    }

    // The JS object's internal field owns the wrapper an adapter attaches to
    // it. When a finalizer drops the last native reference to the adapter, the
    // adapter's -dealloc detaches that wrapper from inside the disposal that
    // released it, so the disposal must not free what it read beforehand.
    it("releases adapters from inside a finalizer across repeated cycles", function () {
        var cycles = 12;

        for (var c = 0; c < cycles; c++) {
            (function () {
                var holders = [];
                for (var i = 0; i < 8; i++) {
                    // Each holder takes the only native reference to the
                    // adapters built for these collections.
                    var holder = NSMutableArray.alloc().init();
                    holder.addObject([c, i, i + 1]);
                    holder.addObject(new Uint8Array(16));
                    holder.addObject({ c: c, i: i });
                    holders.push(holder);
                }
            })();

            scrubStack();
            __collect();
            expect(churn(16)).toBeGreaterThan(0);
            __collect();
        }

        var survivor = NSMutableArray.arrayWithArray([1, 2, 3]);
        expect(survivor.count).toBe(3);
        expect(survivor.objectAtIndex(2)).toBe(3);
    });

    // Marshalling the same collection twice builds a second adapter for a JS
    // object whose field is already claimed. The second adapter must leave the
    // field alone, so that neither adapter's -dealloc frees the other's
    // wrapper, and both must still marshal back to the original JS object.
    it("survives a JS collection marshalled to native twice", function () {
        var rounds = 8;

        for (var r = 0; r < rounds; r++) {
            var arr = [r, r + 1, r + 2];
            var obj = { id: r, param: "abc" };
            var types = TNSObjCTypes.alloc().init();

            // objectAtIndex: on the outer adapter builds a fresh adapter for
            // the nested collection on every call.
            expect(types.methodWithNSArrayWrappingDictionary([obj])).toBe(obj);
            expect(types.methodWithNSArrayWrappingDictionary([obj])).toBe(obj);
            expect(types.methodWithNSArrayWrappingDictionary([arr])).toBe(arr);
            expect(types.methodWithNSArrayWrappingDictionary([arr])).toBe(arr);

            var first = NSMutableArray.alloc().init();
            first.addObject(arr);
            var second = NSMutableArray.alloc().init();
            second.addObject(arr);
            expect(first.count).toBe(1);
            expect(second.count).toBe(1);

            expect(churn(8)).toBeGreaterThan(0);
        }

        scrubStack();
        __collect();
        expect(churn(16)).toBeGreaterThan(0);
        __collect();

        var survivor = NSMutableArray.arrayWithArray([4, 5]);
        expect(survivor.count).toBe(2);
    });

    // A key enumerator holds its own copy of the keys, so it may outlive the
    // adapter that vended it.
    it("enumerates a dictionary adapter's keys while adapters come and go", function () {
        var rounds = 8;

        for (var r = 0; r < rounds; r++) {
            var types = TNSObjCTypes.alloc().init();
            // Fast enumeration over a foreign NSDictionary goes through
            // -keyEnumerator; the enumerator outlives the call that made it,
            // draining with the pool rather than with the adapter.
            var dictionary = { a: 3, b: { "-1": [4, 5] }, d: 6 };
            expect(types.methodWithNSDictionary(dictionary)).toBe(dictionary);
            TNSClearOutput();

            var map = new Map();
            map.set("a", 3);
            map.set("d", 6);
            expect(types.methodWithNSDictionary(map)).toBe(map);
            TNSClearOutput();

            expect(churn(8)).toBeGreaterThan(0);
        }

        scrubStack();
        __collect();
        expect(churn(16)).toBeGreaterThan(0);
        __collect();

        // A dictionary enumerated after the sweep still reports its keys.
        var late = { x: 1, y: 2 };
        expect(TNSObjCTypes.alloc().init().methodWithNSDictionary(late)).toBe(late);
        expect(TNSGetOutput()).toBe("x 1y 2");
        TNSClearOutput();
    });

    // The field crashes surfaced on worker isolates, where the same churn runs
    // and the isolate is torn down while adapters may still be alive.
    it("survives the same churn on a worker isolate", function (done) {
        var originalTimeout = jasmine.DEFAULT_TIMEOUT_INTERVAL;
        jasmine.DEFAULT_TIMEOUT_INTERVAL = 15000;

        var worker = new Worker("./adapterChurnWorker.js");
        var rounds = 0;

        var finish = function () {
            jasmine.DEFAULT_TIMEOUT_INTERVAL = originalTimeout;
            worker.terminate();
            done();
        };

        worker.onmessage = function (msg) {
            expect(msg.data.ok).toBe(true);
            rounds++;
            if (rounds === 6) {
                finish();
                return;
            }
            worker.postMessage(rounds);
        };
        worker.onerror = function (e) {
            expect(String(e && e.message ? e.message : e)).toBe("<no worker error>");
            finish();
        };

        worker.postMessage(0);
    });

    // A natively held block's last release can land inside the finalizer
    // drain, where the JSBlock dispose helper must not touch handles itself.
    it("tears down a natively held block released by a finalizer", function (done) {
        var ref;
        (function () {
            var callback = function () {
                TNSLog("retained block called");
            };
            ref = new WeakRef(callback);

            var owner = TNSObjCTypes.alloc().init();
            owner.methodRetainingBlock(callback);
            owner.methodCallRetainingBlock();

            var holder = NSMutableArray.alloc().init();
            holder.addObject(owner);
        })();
        TNSClearOutput();

        scrubStack();
        // The deferred teardown runs on a later event-loop pass, so the
        // collectability check polls rather than assuming one tick suffices.
        var attempts = 20;
        (function pollCollected() {
            __collect();
            if (ref.deref() === undefined) {
                done();
                return;
            }
            if (--attempts === 0) {
                expect(ref.deref()).toBeUndefined();
                done();
                return;
            }
            setTimeout(pollCollected);
        })();
    });

    // Releasing the block detaches the function's wrapper, so a later
    // marshal of the same function must build a fresh block rather than
    // reaching for the dead one.
    it("re-marshals a function whose block was already released", function (done) {
        var callback = function () {
            TNSLog("re-marshalled block called");
        };

        var first = TNSObjCTypes.alloc().init();
        first.methodRetainingBlock(callback);
        first.methodReleaseRetainingBlock();
        first = null;

        // The block's remaining reference is the autoreleased one taken when
        // it was marshalled; it goes away with the pool at the end of the turn.
        setTimeout(function () {
            __collect();
            var second = TNSObjCTypes.alloc().init();
            second.methodRetainingBlock(callback);
            TNSClearOutput();
            second.methodCallRetainingBlock();

            expect(TNSGetOutput()).toBe("re-marshalled block called");
            TNSClearOutput();
            done();
        }, 0);
    });

    it("leaves borrowed adapter claims owned by their native containers", function () {
        var value = { answer: 42 };
        var holder = NSMutableArray.alloc().init();
        holder.addObject(value);
        __releaseNativeCounterpart(value);
        __releaseNativeCounterpart(value);
        expect(TNSTestNativeCallbacks.dictionaryValueForKeyKey(value, "answer")).toBe(42);
        holder.removeAllObjects();
    });

    // A JS object passed to native code again gets the adapter native code
    // still holds, which must outlive the call whoever else lets go of it.
    describe("an adapter passed to native code again", function () {
        function hold(count) {
            var held = [];
            for (var i = 0; i < count; i++) {
                var value = { index: i };
                var holder = NSMutableArray.alloc().init();
                holder.addObject(value);
                held.push({ value: value, holder: holder });
            }
            return held;
        }

        it("outlives the call that drops the last other reference", function (done) {
            var held = hold(20);
            // The references marshalling autoreleased are gone by the next turn.
            setTimeout(function () {
                held.forEach(function (entry) {
                    expect(TNSTestNativeCallbacks.emptyHolderThenReturn(entry.holder, entry.value))
                        .toBe(entry.value);
                    expect(entry.holder.count).toBe(0);
                });
                done();
            });
        });

        it("can be referenced weakly by native code", function (done) {
            var holder = NSMutableArray.alloc().init();
            var values = [{ a: 1 }, [1, 2], new ArrayBuffer(8)];
            values.forEach(function (value) { holder.addObject(value); });
            setTimeout(function () {
                expect(TNSTestNativeCallbacks.weakReferencesLeftAfterEmptying(holder)).toBe(0);
                // The values are unharmed and get new adapters.
                values.forEach(function (value) {
                    holder.addObject(value);
                    expect(holder.lastObject).toBe(value);
                });
                done();
            });
        });

        it("is released once by threads that retain it while it is passed", function (done) {
            var value = { index: 7 };
            var holder = NSMutableArray.alloc().init();
            holder.addObject(value);
            setTimeout(function () {
                TNSTestNativeCallbacks.useOnThreads(value, 3);
                for (var i = 0; i < 20000; i++) {
                    if (TNSTestNativeCallbacks.dictionaryValueForKeyKey(value, "index") !== 7) {
                        fail("read another value in pass " + i);
                        break;
                    }
                }
                expect(TNSTestNativeCallbacks.stopUsing()).toBe(0);
                setTimeout(function () {
                    expect(TNSTestNativeCallbacks.weakReferencesLeftAfterEmptying(holder)).toBe(0);
                    done();
                });
            });
        });

        it("survives a race with its last release on another thread", function (done) {
            var held = hold(500);
            setTimeout(function () {
                held.forEach(function (entry, i) {
                    TNSTestNativeCallbacks.emptyHolderInBackground(entry.holder);
                    for (var k = 0; k < 20; k++) {
                        if (TNSTestNativeCallbacks.dictionaryValueForKeyKey(entry.value, "index") !== i) {
                            fail("read another value for object " + i);
                        }
                    }
                });
                __collect();
                held.forEach(function (entry, i) {
                    entry.holder.addObject(entry.value);
                    expect(entry.holder.lastObject).toBe(entry.value);
                });
                done();
            });
        });
    });

    describe("cross-isolate finalizer release", function () {
        var worker, timer, observer, originalTimeout;
        beforeEach(function () {
            originalTimeout = jasmine.DEFAULT_TIMEOUT_INTERVAL;
            jasmine.DEFAULT_TIMEOUT_INTERVAL = 15000;
        });
        afterEach(function () {
            clearTimeout(timer);
            if (observer) {
                NSNotificationCenter.defaultCenter.removeObserver(observer);
                observer = null;
            }
            if (worker) {
                worker.terminate();
                worker = null;
            }
            jasmine.DEFAULT_TIMEOUT_INTERVAL = originalTimeout;
        });

        it("reads adapters and enumerators while their worker shuts down", function (done) {
            var values = [];
            var center = NSNotificationCenter.defaultCenter;
            observer = center.addObserverForNameObjectQueueUsingBlock(
                "adapter-teardown-read", null, null, function (notification) {
                    values.push(notification.object);
                });
            worker = new Worker("./adapterTeardownReadWorker.js");
            worker.onmessage = function () {
                center.removeObserver(observer);
                expect(values.length).toBe(4);
                var keys = [values[0].keyEnumerator(), values[1].keyEnumerator()];
                var halfway = values[0].keyEnumerator();
                expect(halfway.nextObject()).toBe("answer");
                worker.terminate();
                TNSTestNativeCallbacks.repeatPausingAfter(100, function () {
                    values[0].count;
                    values[1].objectForKey("answer");
                    values[2].objectAtIndex(0);
                    keys[0].nextObject();
                    keys[1].allObjects;
                });
                (function poll() {
                    if (values[0].count !== 0) {
                        timer = setTimeout(poll, 10);
                        return;
                    }
                    expect(values[0].count).toBe(0);
                    expect(values[1].count).toBe(0);
                    expect(values[2].count).toBe(0);
                    expect(keys[0].nextObject()).toBeNull();
                    expect(keys[1].nextObject()).toBeNull();
                    expect(halfway.nextObject()).toBeNull();
                    expect(values[3].length).toBe(2);
                    done();
                })();
            };
            worker.onerror = function (e) {
                center.removeObserver(observer);
                expect(String(e && e.message ? e.message : e)).toBe("<no worker error>");
                done();
            };
        });

        // While this isolate runs JS, teardowns the worker hands off wait, and
        // the claims stay on their objects with their adapters released.
        it("treats a claim whose adapter another isolate released as released", function (done) {
            worker = new Worker("./adapterClaimReleaseWorker.js");
            var object = { value: 1 };
            var bytes = new Uint8Array([1, 2]);
            worker.onmessage = function (msg) {
                if (msg.data === "released") {
                    done();
                    return;
                }
                var center = NSNotificationCenter.defaultCenter;
                center.postNotificationNameObjectUserInfo("adapter-claim-release", bytes, null);
                center.postNotificationNameObjectUserInfo("adapter-claim-release", object, null);
                // The notifications stay autoreleased until this turn ends.
                timer = setTimeout(function () {
                    // Polled without touching the adapters: a read on this
                    // thread holds one for a moment, and could leave the last
                    // release, and the teardown, to this thread.
                    var released = new Int32Array(new SharedArrayBuffer(4));
                    worker.postMessage(released);
                    var deadline = Date.now() + 5000;
                    while (Atomics.load(released, 0) === 0 && Date.now() < deadline) {}
                    expect(Atomics.load(released, 0)).toBe(1);
                    expect(function () {
                        interop.handleof(object);
                    }).toThrow();
                    // Before the assignment below, which detaches the claim.
                    expect(function () {
                        NSObject.prototype.isEqual.call(object, null);
                    }).toThrowError(ReferenceError);
                    var element = NSObject.new();
                    var array = NSMutableArray.arrayWithObject(element);
                    array[0] = object;
                    expect(array.objectAtIndex(0)).toBe(element);
                    expect(interop.bufferFromData(bytes)).toBeUndefined();
                });
            };
            worker.onerror = function (e) {
                expect(String(e && e.message ? e.message : e)).toBe("<no worker error>");
                done();
            };
        });

        // The main thread posts under its Locker, then waits for the worker's
        // observer. The worker collects notifications under its own Locker,
        // dropping native objects whose teardown needs the main isolate.
        ["adapters", "blocks"].forEach(function (kind) {
            it("releases another isolate's " + kind + " from a worker finalizer", function (done) {
                worker = new Worker("./adapterCrossIsolateReleaseWorker.js");
                var remaining = 400;
                var sent = 0;
                var identityMisses = 0;
                var shared = [{ posted: 0 }, new Proxy({ value: 1 }, {}), [1, 2], new Uint8Array([3, 4])];
                var sharedCallback = function () {};
                var center = NSNotificationCenter.defaultCenter;

                function post(value) {
                    center.postNotificationNameObjectUserInfo("adapter-cross-isolate-release", value, null);
                    sent++;
                }
                function postBlock(callback) {
                    var operation = NSBlockOperation.blockOperationWithBlock(callback);
                    post(operation);
                    __releaseNativeCounterpart(operation);
                }
                function tick() {
                    if (kind === "adapters") {
                        post({ remaining: remaining });
                        shared[0].posted++;
                        shared.forEach(post);
                        // Native code holding a shared object's adapter gets
                        // that adapter back for the object, also while the one
                        // the worker dropped still waits here for its teardown.
                        var holder = NSMutableArray.alloc().init();
                        shared.forEach(function (value, index) {
                            holder.addObject(value);
                            if (holder.indexOfObjectIdenticalTo(value) !== index) {
                                identityMisses++;
                            }
                        });
                        holder.removeAllObjects();
                    } else {
                        postBlock(function () {});
                        postBlock(sharedCallback);
                    }
                    if (--remaining === 0) {
                        worker.postMessage("stop");
                    } else {
                        timer = setTimeout(tick, 1);
                    }
                }
                worker.onmessage = function (msg) {
                    if (msg.data === "observing") {
                        tick();
                        return;
                    }
                    expect(msg.data.received).toBe(sent);
                    expect(remaining).toBe(0);
                    expect(identityMisses).toBe(0);
                    done();
                };
                worker.onerror = function (e) {
                    expect(String(e && e.message ? e.message : e)).toBe("<no worker error>");
                    done();
                };
            });
        });
    });
});
