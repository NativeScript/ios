// Parked on a JS timer, so a pumping require() that meets it mid-await has to
// run timers to see it settle.
globalThis.__tlaRunningState = "awaiting";
await new Promise(function (resolve) {
    __ns__setTimeout(resolve, 200);
});
export const value = "settled";
globalThis.__tlaRunningState = "settled";
