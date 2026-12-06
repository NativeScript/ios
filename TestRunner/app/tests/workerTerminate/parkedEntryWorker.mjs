// Tells the parent the entry is running, then parks the module graph on a
// promise nothing settles: the entry never finishes on its own, so the worker
// sits in its event loop with the entry's evaluation still pending.
postMessage("parked");
await new Promise(function () {});
