describe("native timer", () => {
  /** @type {global.setTimeout} */
  let setTimeout = global.__ns__setTimeout;
  /** @type {global.setInterval} */
  let setInterval = global.__ns__setInterval;
  /** @type global.setTimeout */
  /** @type {global.clearTimeout} */
  let clearTimeout = global.__ns__clearTimeout;
  /** @type {global.clearInterval} */
  let clearInterval = global.__ns__clearInterval;

  // Timers fire in due-time order, so a timer due after a cancelled one is a
  // deterministic barrier for it: had the cancel failed, it would run first.

  it("triggers and cancels via the standard global names", (done) => {
    let cancelledFired = false;
    const cancelled = global.setTimeout(() => {
      cancelledFired = true;
    }, 1);
    global.clearTimeout(cancelled);
    let intervalCalls = 0;
    const itv = global.setInterval(() => {
      intervalCalls++;
      if (intervalCalls === 2) {
        global.clearInterval(itv);
        global.setTimeout(() => {
          expect(cancelledFired).toBe(false);
          expect(intervalCalls).toBe(2);
          done();
        }, 30);
      }
    }, 10);
  });

  it("triggers timeout", (done) => {
    const now = Date.now();
    setTimeout(() => {
      expect(Date.now() - now).not.toBeLessThan(30);
      done();
    }, 30);
  });

  it("triggers interval", (done) => {
    const start = Date.now();
    let calls = 0;
    const itv = setInterval(() => {
      calls++;
      if (calls === 3) {
        clearInterval(itv);
        // Never earlier than the period allows, whatever ticks were skipped.
        expect(Date.now() - start).not.toBeLessThan(90);
        setTimeout(() => {
          expect(calls).toBe(3);
          done();
        }, 60);
      }
    }, 30);
  });

  it("cancels timeout", (done) => {
    let triggered = false;
    const timeout = setTimeout(() => {
      triggered = true;
    }, 10);
    clearTimeout(timeout);
    setTimeout(() => {
      expect(triggered).toBe(false);
      done();
    }, 20);
  });

  it("cancels interval", (done) => {
    let triggered = false;
    const timeout = setInterval(() => {
      triggered = true;
    }, 10);
    clearInterval(timeout);
    setTimeout(() => {
      expect(triggered).toBe(false);
      done();
    }, 20);
  });

  it("cancels interval inside function", (done) => {
    let calls = 0;
    const itv = setInterval(() => {
      calls++;
      clearInterval(itv);
    }, 10);
    setTimeout(() => {
      expect(calls).toBe(1);
      done();
    }, 30);
  });

  it("preserves order", (done) => {
    let calls = 0;
    setTimeout(() => {
      expect(calls).toBe(0);
      calls++;
    });
    setTimeout(() => {
      expect(calls).toBe(1);
      calls++;
      done();
    });
  });
  it("frees up resources after complete", (done) => {
    let timeout = 0;
    let interval = 0;
    let weakRef;
    {
      let obj = {
        value: 0,
      };
      weakRef = new WeakRef(obj);
      timeout = setTimeout(() => {
        obj.value++;
      }, 20);
      interval = setInterval(() => {
        obj.value++;
      }, 10);
    }
    setTimeout(() => {
      // use !! here because if you pass weakRef.get() it creates a strong reference (side effect of expect)
      expect(!!weakRef.get()).toBe(true);
      clearInterval(interval);
      clearTimeout(timeout);
      // use another timeout as native weakrefs can't be gced until we leave the isolate after being used once
      setTimeout(() => {
        gc();
        expect(!!weakRef.get()).toBe(false);
        done();
      });
    }, 40);
  });

  it("dispatches when invoked in another queue", (done) => {
    const background_queue = dispatch_get_global_queue(
      qos_class_t.QOS_CLASS_DEFAULT,
      0
    );
    const current_queue = dispatch_get_current_queue();
    dispatch_async(background_queue, () => {
      setTimeout(() => {
        expect(dispatch_get_current_queue()).toBe(current_queue);
        done();
      })
    });
  });
});
