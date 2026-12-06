global.__requireCoreThrowsOnceCount = (global.__requireCoreThrowsOnceCount || 0) + 1;
if (global.__requireCoreThrowsOnceCount === 1) {
    throw new RangeError("first load fails");
}
module.exports = { loads: global.__requireCoreThrowsOnceCount };
