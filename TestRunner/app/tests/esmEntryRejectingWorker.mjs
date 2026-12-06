// An ES module worker entry that rejects after its first await, parked on a
// non-nestable foreground task: the entry's evaluation promise is still
// pending when the entry call returns, and the rejection arrives through that
// promise rather than synchronously.
//
// The rejection is the worker's own uncaught error. The worker scope's
// `onerror` sees it first, and because this handler declines it, it must go on
// to the parent's error event.
globalThis.onerror = function (error) {
    postMessage("worker-onerror:" + String((error && error.message) || error));
    // Falsy: decline it, so the parent still gets its turn.
    return false;
};

const i32 = new Int32Array(new SharedArrayBuffer(4));
const wait = Atomics.waitAsync(i32, 0, 0);
Atomics.notify(i32, 0);
await wait.value;

throw new Error("entry-rejected");
