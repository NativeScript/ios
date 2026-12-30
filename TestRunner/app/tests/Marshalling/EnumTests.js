describe(module.id, function () {
    afterEach(function () {
        TNSClearOutput();
    });

    it("Enumeration", function () {
        expect(TNSEnums.TNSEnum1).toBe(-1);
        expect(TNSEnums.TNSEnum2).toBe(0);
        expect(TNSEnums.TNSEnum3).toBe(1);

        expect(TNSEnums[-1]).toBe('TNSEnum1');
        expect(TNSEnums[0]).toBe('TNSEnum2');
        expect(TNSEnums[1]).toBe('TNSEnum3');
    });

    it("Options", function () {
        expect(TNSOptions.TNSOption1).toBe(1);
        expect(TNSOptions.TNSOption2).toBe(2);
        expect(TNSOptions.TNSOption3).toBe(4);

        expect(TNSOptions[1]).toBe('TNSOption1');
        expect(TNSOptions[2]).toBe('TNSOption2');
        expect(TNSOptions[4]).toBe('TNSOption3');
    });

    it("AnonymousEnum", function () {
        expect(AnonymousEnumField).toBe(-1);
    });

    it("EnumShortNames", function () {
       expect(NSComparisonResult.OrderedAscending).toBe(-1);
       expect(NSComparisonResult.OrderedSame).toBe(0);
       expect(NSComparisonResult.OrderedDescending).toBe(1);
    });

    it("EnumLongNames", function () {
        expect(NSComparisonResult.NSOrderedAscending).toBe(-1);
        expect(NSComparisonResult.NSOrderedSame).toBe(0);
        expect(NSComparisonResult.NSOrderedDescending).toBe(1);
    });

    it("EnumConstantsAsGlobalVariables", function () {
        expect(NSOrderedAscending).toBe(-1);
        expect(NSOrderedSame).toBe(0);
        expect(NSOrderedDescending).toBe(1);
    });

    it("EnumWithOneValue", function () {
        expect(NSDataBase64DecodingOptions.NSDataBase64DecodingIgnoreUnknownCharacters).toBe(1);
        expect(NSDataBase64DecodingOptions.IgnoreUnknownCharacters).toBe(1);
    });

    it("EnumWithoutCommonPrefix", function () {
        expect(CLAuthorizationStatus.kCLAuthorizationStatusRestricted).toBe(1);
    });

    it("enums are frozen", function () {
        "use strict";
        expect(Object.isFrozen(TNSEnums)).toBe(true);
        expect(function () { TNSEnums.TNSEnum1 = 5; }).toThrowError(TypeError);
        expect(function () { TNSEnums.Extra = 5; }).toThrowError(TypeError);
        expect(TNSEnums.TNSEnum1).toBe(-1);
        expect(TNSEnums.Extra).toBeUndefined();
    });

    it("enums with many members keep every name and reverse mapping", function () {
        expect(UIViewContentMode.ScaleToFill).toBe(0);
        expect(UIViewContentMode.BottomRight).toBe(12);
        expect(UIViewContentMode.UIViewContentModeScaleAspectFit).toBe(1);
        expect(UIViewContentMode.UIViewContentModeBottomRight).toBe(12);
        expect(UIViewContentMode[1]).toBe("UIViewContentModeScaleAspectFit");
        expect(UIViewContentMode[12]).toBe("UIViewContentModeBottomRight");
        expect(Object.keys(UIViewContentMode).length).toBe(39);
    });

    it("enums keep values wider than 32 bits", function () {
        expect(TNSWideEnum.TNSWideEnumLowest).toBe(-Math.pow(2, 63));
        expect(TNSWideEnum.TNSWideEnumHighBit).toBe(Math.pow(2, 62));
        expect(TNSWideEnum.TNSWideEnumFortyBits).toBe(Math.pow(2, 40));
        expect(TNSWideEnum[Math.pow(2, 40)]).toBe("TNSWideEnumFortyBits");
    });

    it("the last of several members sharing a value names it", function () {
        expect(TNSWideEnum.TNSWideEnumMinusTwo).toBe(-2);
        expect(TNSWideEnum.TNSWideEnumMinusTwoAlias).toBe(-2);
        expect(TNSWideEnum[-2]).toBe("TNSWideEnumMinusTwoAlias");
    });

    it("wide and negative constants are globals too", function () {
        expect(TNSWideEnumLowest).toBe(-Math.pow(2, 63));
        expect(TNSWideEnumHighBit).toBe(Math.pow(2, 62));
        expect(TNSWideEnumFortyBits).toBe(Math.pow(2, 40));
        expect(TNSWideEnumMinusTwo).toBe(-2);
        expect(TNSWideEnumMinusTwoAlias).toBe(-2);
    });

    // An enum object reads its members as signed, a global constant does not.
    it("unsigned 64-bit constants", function () {
        expect(TNSUnsignedEnumHighest).toBe(Math.pow(2, 64));
        expect(TNSUnsignedEnumHighBit).toBe(Math.pow(2, 63));
        expect(TNSUnsignedEnumThirtyTwoBits).toBe(Math.pow(2, 32));
        expect(TNSUnsignedEnum.TNSUnsignedEnumHighest).toBe(-1);
        expect(TNSUnsignedEnum.TNSUnsignedEnumHighBit).toBe(-Math.pow(2, 63));
        expect(TNSUnsignedEnum.TNSUnsignedEnumThirtyTwoBits).toBe(Math.pow(2, 32));
    });

    it("a constant introduced later than its enum keeps its own version", function () {
        expect(TNSPartlyAvailableEnumAlways).toBe(1);
        expect(global.TNSPartlyAvailableEnumLater).toBeUndefined();
        expect(TNSPartlyAvailableEnumSoon).toBe(3);
        expect(TNSPartlyAvailableEnum.Always).toBe(1);
        expect(TNSPartlyAvailableEnum.Later).toBe(2);
        expect(TNSPartlyAvailableEnum.Soon).toBe(3);
    });

    it("a stripped name equal to another member's full name counts once", function () {
        expect(TNSNestedEnum.TNSNestedEnumA).toBe(1);
        expect(TNSNestedEnum[1]).toBe("TNSNestedEnumTNSNestedEnumA");
        expect(Object.keys(TNSNestedEnum)).toEqual(
            ["1", "2", "TNSNestedEnumA", "B", "A", "TNSNestedEnumTNSNestedEnumA", "TNSNestedEnumB"]);
    });

    // Enums are built on first access, so nothing else may read TNSUntouchedEnum.
    it("enums are built without running Object.prototype setters", function () {
        let ran = false;
        let untouched;
        Object.defineProperty(Object.prototype, "TNSUntouchedEnumOnly", {
            configurable: true,
            get: function () { return "polluted"; },
            set: function () { ran = true; },
        });
        try {
            untouched = TNSUntouchedEnum;
        } finally {
            delete Object.prototype.TNSUntouchedEnumOnly;
        }
        expect(ran).toBe(false);
        expect(untouched.TNSUntouchedEnumOnly).toBe(7);
    });

    it("UIKit enums", function () {
        expect(UIPageViewControllerNavigationOrientation.Horizontal).toBe(0);
        expect(UIPageViewControllerTransitionStyle.Scroll).toBe(1);
        expect(UIPageViewControllerNavigationDirection.Forward).toBe(0);
    });
});
