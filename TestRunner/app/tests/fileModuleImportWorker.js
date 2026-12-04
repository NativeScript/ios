// Imports the module at the path it is sent. Reports "loading" as soon as the
// import is issued, then "ok:<id>:<count>" or "error:<message>" once it
// settles; a terminated worker never sends the second message.
onmessage = function (msg) {
    import(msg.data).then(function (mod) {
        postMessage("ok:" + mod.id + ":" + mod.count);
    }, function (error) {
        postMessage("error:" + String((error && error.message) || error));
    });
    postMessage("loading");
};
