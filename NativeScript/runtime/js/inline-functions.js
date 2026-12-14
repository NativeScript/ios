const {
    ArrayPrototypeConcat,
    FunctionPrototypeApply,
    ObjectAssign,
    ObjectDefineProperty,
    ObjectFreeze,
    ObjectGetOwnPropertyDescriptor,
    ObjectKeys,
} = primordials;

// Read when a decorator runs rather than here: this file runs at init, and
// requiring ns:interop at the top would build that module for every app.
function voidType() {
    return require("ns:interop").types.void;
}

ObjectAssign(global, {
    CGPointMake(x, y) {
        return new CGPoint({ x, y });
    },
    CGRectMake(x, y, width, height) {
        return new CGRect({ origin: { x, y }, size: { width, height } });
    },
    CGSizeMake(width, height) {
        return new CGSize({ width, height });
    },
    UIEdgeInsetsMake(top, left, bottom, right) {
        return new UIEdgeInsets({ top, left, bottom, right });
    },
    NSMakeRange(location, length) {
        return new NSRange({ location, length });
    },

    __decorate(decorators, target, key, desc) {
        var c = arguments.length, r = c < 3 ? target : desc === null ? desc = ObjectGetOwnPropertyDescriptor(target, key) : desc, d;
        if (typeof Reflect === "object" && typeof Reflect.decorate === "function") r = Reflect.decorate(decorators, target, key, desc);
        else for (var i = decorators.length - 1; i >= 0; i--) if (d = decorators[i]) r = (c < 3 ? d(r) : c > 3 ? d(target, key, r) : d(target, key)) || r;
        return c > 3 && r && ObjectDefineProperty(target, key, r), r;
    },
    __param(paramIndex, decorator) {
        return function (target, key) { decorator(target, key, paramIndex); }
    },

    ObjCClass() {
        // Index loop, not ArrayFrom/spread: this runs at class-definition
        // time, when user code could already have tampered the array
        // iterator protocol.
        var protocols = [];
        for (var pi = 0; pi < arguments.length; pi++) {
            protocols[pi] = arguments[pi];
        }
        return function (target) {
            if (protocols.length > 0) {
                target.ObjCProtocols = (target.ObjCProtocols && target.ObjCProtocols instanceof Array ? ArrayPrototypeConcat(target.ObjCProtocols, protocols) : protocols);
            }
        }
    },
    ObjCMethod() {
        var name = arguments[0];
        var hasName = (name !== undefined && typeof name === "string");
        var returnType = (hasName ? arguments[1] : arguments[0]);

        return function (target, propertyKey, descriptor) {
            if (!target.constructor.ObjCExposedMethods) {
                target.constructor.ObjCExposedMethods = {};
            }
            if (!target.constructor.ObjCExposedMethods[propertyKey]) {
                target.constructor.ObjCExposedMethods[propertyKey] = {};
            }
            target.constructor.ObjCExposedMethods[propertyKey].returns = returnType || voidType();

            if (hasName && name !== propertyKey) {
                target.constructor.ObjCExposedMethods[name] = target.constructor.ObjCExposedMethods[propertyKey];
                delete target.constructor.ObjCExposedMethods[propertyKey];

                target[name] = function () { 
                    return FunctionPrototypeApply(this[propertyKey], this, arguments);
                }
            }
        }
    },
    ObjC() {
        var args = [];
        for (var ai = 0; ai < arguments.length; ai++) {
            args[ai] = arguments[ai];
        }

        return function (target, propertyKey, descriptor) {
            if (propertyKey === undefined) {
                return FunctionPrototypeApply(ObjCClass, this, args)(target);
            }

            FunctionPrototypeApply(ObjCMethod, this, args)(target, propertyKey, descriptor);
        };
    },
    ObjCParam(type) {
        return function (target, propertyKey, parameterIndex) {
            if (!target.constructor.ObjCExposedMethods) {
                target.constructor.ObjCExposedMethods = {};
            }
            if (!target.constructor.ObjCExposedMethods[propertyKey]) {
                target.constructor.ObjCExposedMethods[propertyKey] = {};
            }
            var exposedMethod = target.constructor.ObjCExposedMethods[propertyKey];
            if (!exposedMethod.params) {
                exposedMethod.params = [];
            }
            exposedMethod.params[parameterIndex] = type || voidType();
        };
    },

});

// Defined, not assigned: computed-key stores (result[key] = value) switch V8
// objects to slow dictionary properties past ~20 names, which many UIKit
// enums exceed. The null prototype keeps an Object.prototype "get"/"set"
// from turning the descriptor into an accessor.
function defineEnumMember(target, key, value) {
    ObjectDefineProperty(target, key, {
        __proto__: null,
        value: value,
        writable: true,
        enumerable: true,
        configurable: true,
    });
}

ObjectDefineProperty(global, "__tsEnum", {
    writable: false,
    enumerable: false,
    configurable: false,
    value: function(obj) {
        var result = {};
        // Index loop, not for...of: enum globals evaluate lazily on first
        // access, after user code could have tampered the array iterator.
        var keys = ObjectKeys(obj);
        for (var i = 0; i < keys.length; i++) {
            var key = keys[i];
            defineEnumMember(result, key, obj[key]);
            defineEnumMember(result, obj[key], key);
        }
        return ObjectFreeze(result);
    }
});
