// The main isolate's near-heap-limit policy, fed synthetic memory readings in
// megabytes. Real readings are useless here: the simulator reports no
// per-process limit and the host's physical memory.
describe("Main isolate heap growth policy", function () {
    var next = function (reading) {
        return TNSHeapGrowthNextLimitMb(
            reading.current,
            reading.footprint,
            reading.available === undefined ? 0 : reading.available,
            reading.reported === undefined ? true : reading.reported,
            reading.physical === undefined ? 8192 : reading.physical,
            reading.reserveFraction === undefined ? 0.25 : reading.reserveFraction,
            reading.ceiling === undefined ? 0 : reading.ceiling
        );
    };

    it("grows by a quarter of the current limit when the device has room", function () {
        // Budget 6000, reserve 1500, room 2500.
        expect(next({ current: 1400, footprint: 2000, available: 4000 })).toBe(1750);
        expect(next({ current: 1750, footprint: 2350, available: 3650 })).toBe(2187.5);
    });

    it("grows only by the room left once the reserve is set aside", function () {
        // Budget 6000, reserve 1500, room 200.
        expect(next({ current: 1400, footprint: 4300, available: 1700 })).toBe(1600);
    });

    it("refuses a grant smaller than a quarter of a step", function () {
        // Room 50 against a 350 step.
        expect(next({ current: 1400, footprint: 4450, available: 1550 })).toBe(1400);
    });

    it("refuses once the footprint reaches the reserve", function () {
        expect(next({ current: 1400, footprint: 5000, available: 1000 })).toBe(1400);
        expect(next({ current: 1400, footprint: 6000, available: 0 })).toBe(1400);
    });

    it("treats a reported zero as no memory left", function () {
        expect(next({ current: 1400, footprint: 2000, available: 0, physical: 4000 })).toBe(1400);
    });

    it("bounds the budget by physical memory", function () {
        // Budget 3000, not 12000: reserve 750, room 250.
        var reading = { current: 1400, footprint: 2000, available: 10000, physical: 3000 };
        expect(next(reading)).toBe(1650);
    });

    it("budgets physical memory alone where the OS reports no limit", function () {
        // Budget 4000, reserve 1000, room 1000.
        expect(next({ current: 1400, footprint: 2000, reported: false, physical: 4000 })).toBe(1750);
        expect(next({ current: 1400, footprint: 3000, reported: false, physical: 2000 })).toBe(1400);
    });

    it("stops at the configured ceiling", function () {
        expect(next({ current: 1400, footprint: 2000, available: 4000, ceiling: 1500 })).toBe(1500);
        expect(next({ current: 1500, footprint: 2000, available: 4000, ceiling: 1500 })).toBe(1500);
        expect(next({ current: 1400, footprint: 2000, available: 4000, ceiling: 1000 })).toBe(1400);
    });

    it("keeps the reserve fraction within 0 and 1", function () {
        // Budget 6000; with no reserve the room is 1000, so the step decides.
        var tight = { current: 1400, footprint: 5000, available: 1000 };
        tight.reserveFraction = 0;
        expect(next(tight)).toBe(1750);
        tight.reserveFraction = -1;
        expect(next(tight)).toBe(1750);

        var roomy = { current: 1400, footprint: 100, available: 5900 };
        roomy.reserveFraction = 1;
        expect(next(roomy)).toBe(1400);
        roomy.reserveFraction = NaN;
        expect(next(roomy)).toBe(1400);
    });
});
