// Ends itself, then issues the imports it is sent, so they start while the
// worker tears down; a settled import chains another one.
onmessage = function (msg) {
    close();
    msg.data.forEach(function (spec) {
        var options = /\.json$/.test(spec) ? { with: { type: "json" } } : undefined;
        import(spec, options).then(function () {
            return import(spec + "?again", options);
        }).catch(function () {});
    });
};
