// Imports a URL, or flips the process-wide module HTTP cache switch, as the
// parent asks.
onmessage = function (msg) {
    if (typeof msg.data.setEnabled === "boolean") {
        require("ns:module").setHttpCacheEnabled(msg.data.setEnabled);
        postMessage({ ok: true });
        return;
    }
    import(msg.data.url).then(function () {
        postMessage({ ok: true });
    }).catch(function (error) {
        postMessage({ ok: false, error: String((error && error.message) || error) });
    });
};
