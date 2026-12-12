"use strict";

// The `ns:interop` builtin module: native memory and C values, and the
// native-subclass contract (NativeClass, initializer), the part of interop
// every platform shares. See docs/ns-builtin-modules.md.

const {
  Pointer,
  Reference,
  FunctionReference,
  sizeof,
  alloc,
  free,
  handleof,
  stringFromCString,
  types,
  initializer,
  registerNativeClass,
  markNativeClass,
} = binding;
const {
  ArrayIsArray,
  ObjectCreate,
  ObjectDefineProperty,
  ObjectFreeze,
  ObjectKeys,
  TypeError,
} = primordials;

// The native callback counts its arguments in a uint8_t.
const kMaxExposedParams = 255;

// Coerced once: an array Proxy can answer `length` with any value, on every
// read.
function lengthOf(array) {
  const length = +array.length;
  if (!(length > 0)) {
    return 0;
  }
  return length >= 0xffffffff ? 0xffffffff : length - (length % 1);
}

// By index: concat would spread or nest the array depending on its
// Symbol.isConcatSpreadable. Defined, not assigned, so an Array.prototype index
// setter cannot intercept an element.
function copyArray(array, length) {
  const copy = [];
  for (let i = 0; i < length; i++) {
    ObjectDefineProperty(copy, i, {
      __proto__: null,
      value: array[i],
      writable: true,
      enumerable: true,
      configurable: true,
    });
  }
  return copy;
}

function copySignature(selector, signature) {
  if (signature === null || typeof signature !== "object") {
    return signature;
  }
  const { returns, params } = signature;
  if (!ArrayIsArray(params)) {
    return { returns, params };
  }
  const length = lengthOf(params);
  if (length > kMaxExposedParams) {
    throw new TypeError(
      `NativeClass: exposed method "${selector}" lists ${length} \`params\`; ` +
        `at most ${kMaxExposedParams} are supported`
    );
  }
  return { returns, params: copyArray(params, length) };
}

// The runtime keeps these out of reach of the class body. They take precedence
// over the deprecated `static ObjCProtocols` / `static ObjCExposedMethods`.
function applyIosOptions(ios) {
  const result = { protocols: undefined, exposedMethods: undefined };
  if (ios === undefined || ios === null) {
    return result;
  }
  if (typeof ios !== "object") {
    throw new TypeError("NativeClass: `ios` must be an object of iOS options");
  }
  const { protocols, exposedMethods } = ios;
  if (protocols !== undefined && protocols !== null) {
    if (!ArrayIsArray(protocols)) {
      throw new TypeError("NativeClass: `ios.protocols` must be an array of protocols");
    }
    // Copies: editing the caller's objects afterwards does not change the class.
    result.protocols = copyArray(protocols, lengthOf(protocols));
  }
  if (exposedMethods !== undefined && exposedMethods !== null) {
    if (typeof exposedMethods !== "object" || ArrayIsArray(exposedMethods)) {
      throw new TypeError(
        "NativeClass: `ios.exposedMethods` must map method names to { returns, params }"
      );
    }
    // Copies down to each signature's params, which the class registers from
    // on first use; the native types in them are kept as they are. Without a
    // prototype, a "__proto__" entry stays an own key.
    const copy = ObjectCreate(null);
    const selectors = ObjectKeys(exposedMethods);
    for (let i = 0; i < selectors.length; i++) {
      const signature = exposedMethods[selectors[i]];
      if (signature !== undefined) {
        ObjectDefineProperty(copy, selectors[i], {
          __proto__: null,
          value: copySignature(selectors[i], signature),
          writable: true,
          enumerable: true,
          configurable: true,
        });
      }
    }
    result.exposedMethods = copy;
  }
  return result;
}

function applyNativeClass(target, context, options) {
  if (typeof target !== "function") {
    throw new TypeError("NativeClass decorates a class");
  }
  // Each option is read once, so what is validated is what is applied.
  const { id, name, eager, ios: iosOptions, protocols, exposedMethods } = options;
  if (id !== undefined && typeof id !== "string") {
    throw new TypeError("NativeClass: `id` must be a string");
  }
  if (protocols !== undefined || exposedMethods !== undefined) {
    throw new TypeError(
      "NativeClass: protocols and exposedMethods are iOS options; pass them as " +
        "{ ios: { protocols, exposedMethods } }"
    );
  }
  if (name !== undefined && (typeof name !== "string" || name === "")) {
    throw new TypeError("NativeClass: `name` must be a non-empty string");
  }
  const ios = applyIosOptions(iosOptions);

  // The name survives minifiers, which mangle the inferred constructor name
  // and with it every name-based native lookup.
  markNativeClass(target, ios.protocols, ios.exposedMethods, name);

  if (eager) {
    // Standard decorators run before static field initializers, so a class
    // whose protocols/exposedMethods come from `static` fields would be
    // registered without them. addInitializer defers to after the class is
    // fully defined. Legacy decorators and plain calls already run late.
    // `target`, not the initializer's `this`: an outer decorator may have
    // replaced the class with an undecorated subclass.
    if (context && typeof context.addInitializer === "function") {
      context.addInitializer(function () {
        registerNativeClass(target);
      });
    } else {
      registerNativeClass(target);
    }
  }

  return target;
}

// Usable three ways, and the shapes are indistinguishable at the call site:
// `@NativeClass` / `@NativeClass({...})` under either decorator proposal, and
// the plain call `NativeClass(class X {})`. A standard (TC39) decorator is
// handed (value, context); a legacy one and a plain call just the class.
function NativeClass(arg, maybeContext) {
  if (typeof arg === "function") {
    return applyNativeClass(arg, maybeContext, {});
  }
  if (arg !== undefined && arg !== null && typeof arg !== "object") {
    throw new TypeError("NativeClass takes a class or an options object");
  }
  const options = arg || {};
  return function (target, context) {
    return applyNativeClass(target, context, options);
  };
}

exports.Pointer = Pointer;
exports.Reference = Reference;
exports.FunctionReference = FunctionReference;
exports.sizeof = sizeof;
exports.alloc = alloc;
exports.free = free;
exports.handleof = handleof;
exports.stringFromCString = stringFromCString;
exports.types = ObjectFreeze(types);
exports.initializer = initializer;
exports.NativeClass = NativeClass;
ObjectFreeze(exports);
