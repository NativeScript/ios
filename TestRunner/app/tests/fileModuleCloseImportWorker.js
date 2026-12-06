// Ends itself, then issues the imports it is sent, so they start while the
// worker tears down; a settled import chains another one.
onmessage = function (msg) {
    close();
    msg.data.forEach(function (spec) {
        import(spec).then(function () {
            return import(spec + "?again");
        }).catch(function () {});
    });
};
