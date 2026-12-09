// Runs while cycle-root.mjs, which imports it, is still evaluating.
try {
    require("./cycle-root.mjs");
    module.exports = { code: "<require() returned>", message: "" };
} catch (e) {
    module.exports = { code: e && e.code, message: String((e && e.message) || e) };
}
