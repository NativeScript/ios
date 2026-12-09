// Parked until the spec arms a JS timer to release it, so a pumping require()
// that meets it mid-await has to run timers to see it settle.
globalThis.__tlaRunningState = "awaiting";
await new Promise(function (resolve) {
    globalThis.__tlaRunningRelease = resolve;
});
export const value = "settled";
globalThis.__tlaRunningState = "settled";
