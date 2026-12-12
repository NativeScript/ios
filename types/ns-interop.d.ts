declare module "ns:interop" {
  /** A native `void*`. */
  export interface Pointer {
    /** A new pointer `offset` bytes past this one. */
    add(offset: number): Pointer;
    /** A new pointer `offset` bytes before this one. */
    subtract(offset: number): Pointer;
    /**
     * The address as a number. Addresses wider than 53 bits lose precision;
     * `toBigInt` does not.
     */
    toNumber(): number;
    toBigInt(): bigint;
    /** The address in hexadecimal, `0x`-prefixed. */
    toHexString(): string;
    /** The address in decimal. */
    toDecimalString(): string;
    toString(): string;
  }

  /**
   * Pointers are interned per address: constructing one for an address that
   * already has a live `Pointer` returns that object.
   */
  export const Pointer: {
    readonly prototype: Pointer;
    /** A pointer to `address`, or the null pointer when omitted. */
    new (address?: number | bigint): Pointer;
  };

  /**
   * A pointer that owns the memory it points to and frees it when it is
   * garbage collected — what `alloc` returns and `adopt` produces.
   */
  export interface AdoptedPointer extends Pointer {}

  /**
   * A native type: the C primitives in `types`, a struct constructor, an
   * Objective-C class or protocol. Calling one reads a value of that type at
   * a pointer.
   */
  export interface Type<T> {
    (ptr: Pointer): T;
  }

  /** The constructor of a C struct, which doubles as its `Type`. */
  export interface StructType<T> extends Type<T> {
    /** A zero-initialized struct. */
    new (): T;
    /** A struct initialized from the fields of `obj`. */
    new (obj: T): T;
    /** A struct copied from the memory at `obj`. */
    new (obj: Pointer): T;
    /** Whether two structs hold the same bytes. */
    equals(left: T, right: T): boolean;
  }

  /**
   * An object reference whose ownership the native side did not express (a
   * Core Foundation function without an audited ownership convention). The
   * caller decides whether the retain it carries is consumed.
   */
  export interface Unmanaged<T> {
    /** The value, consuming an unbalanced retain of it. */
    takeRetainedValue(): T;
    /** The value, leaving its retain count alone. */
    takeUnretainedValue(): T;
  }

  /**
   * A typed slot in native memory, used for out parameters and pointer
   * arithmetic. Indexing reads and writes the elements that follow it.
   */
  export interface Reference<T> {
    value: T;
    [index: number]: any;
  }

  export const Reference: {
    readonly prototype: Reference<any>;
    /**
     * A reference holding `value`; its native type is fixed the first time
     * it is marshalled.
     */
    new <T>(value?: T): Reference<T>;
    /** A view of the memory at `data`, read and written as `type`. */
    new <T>(type: Type<T>, data: Pointer): Reference<T>;
    /** A reference of type `type` initialized with `value`. */
    new <T>(type: Type<T>, value: any): Reference<T>;
  };

  /**
   * A JS function marshalled as a native function pointer. The pointer stays
   * valid only while this object is reachable from JS.
   */
  export interface FunctionReference<T> {
    (...params: any[]): any;
  }

  export const FunctionReference: {
    readonly prototype: FunctionReference<any>;
    new <T>(func: T): FunctionReference<T>;
  };

  /**
   * The size in bytes of a type or of the value behind an instance: a type
   * from `types`, a struct type or instance, a class or protocol, a native
   * object, reference, pointer, block or C function. Throws for anything else.
   */
  export function sizeof(type: any): number;

  /** `size` bytes of zeroed memory, freed when the pointer is collected. */
  export function alloc(size: number): AdoptedPointer;

  /**
   * Frees memory a pointer does not own. Does nothing for an adopted
   * pointer, whose memory is freed when it is collected.
   */
  export function free(ptr: Pointer): void;

  /**
   * A pointer to the native counterpart of `instance`: a native object,
   * class or protocol, a struct, reference, pointer, block, function
   * reference, C function or ArrayBuffer view. `null` for `null`; throws for
   * anything else.
   */
  export function handleof(instance: any): Pointer;

  /**
   * Decodes UTF-8 from `cString`: `lengthInBytes` bytes, or up to the first
   * NUL when omitted.
   */
  export function stringFromCString(
    cString: Pointer | Reference<any>,
    lengthInBytes?: number
  ): string;

  /** The C primitive types, frozen. */
  export const types: Readonly<{
    void: Type<void>;
    bool: Type<boolean>;
    int8: Type<number>;
    uint8: Type<number>;
    int16: Type<number>;
    uint16: Type<number>;
    int32: Type<number>;
    uint32: Type<number>;
    int64: Type<number>;
    uint64: Type<number>;
    /** C `unsigned long`. */
    ulong: Type<number>;
    /** C `long`. */
    slong: Type<number>;
    float: Type<number>;
    double: Type<number>;
  }>;

  /**
   * The symbols keying the runtime's entries in the options object a native
   * class's constructor receives (NativeScript/rfcs#56). A namespace rather
   * than an object type so that `options[initializer.native]` narrows
   * {@link Args}.
   */
  export namespace initializer {
    /**
     * Picks the native initializer or constructor, in the platform's shape.
     * On iOS it is an object of the initializer's tokens, e.g. `{ frame }`
     * for `initWithFrame:`; without it, `new` runs the base class's plain
     * `init`. When native code started the construction, the runtime sets it
     * to the tokens of the initializer it called (an empty object for
     * `init`), and options passed on without other tokens run that
     * initializer. An object native code created already initialized gets
     * none and runs no initializer. On Android it is the array of the Java
     * constructor's arguments.
     */
    const args: unique symbol;
    /**
     * Present, holding a {@link NativeInit}, when native code started the
     * construction (`alloc().init…`, a storyboard, cell reuse, decoding)
     * rather than `new`.
     */
    const native: unique symbol;
  }

  // Not exported, so no object literal can pass for a NativeInit.
  const nativeInitBrand: unique symbol;

  /**
   * What the runtime passes under `[initializer.native]`. Frozen; only the
   * runtime creates one. Each platform's typings add the field naming the
   * native call (`selector` on iOS); it is optional in the types because
   * several platforms' typings can be in one program, and the runtime always
   * sets its own.
   */
  export interface NativeInit {
    readonly [nativeInitBrand]: true;
    /**
     * The native call's arguments, converted to JS. Empty when the object
     * reached JS already initialized and its constructor runs on that first
     * use.
     */
    readonly args: readonly unknown[];
  }

  /**
   * The parameter of a native class's constructor. `T` is the class's own
   * options and `I` the initializer tokens its callers may pass under
   * `[initializer.args]`. Without `I` they may pass none, and the options
   * still go on to any base constructor; declare `I` (on iOS, the base's
   * `Initializers`) to let callers choose an initializer, or to read the
   * tokens the runtime may fill in when native code created the object.
   *
   * When native code created the object, `T`'s keys are absent: the object
   * carries only the runtime's entries, so the constructor must check
   * `[initializer.native]` before reading them. That check narrows `Args`
   * only under `strictNullChecks`; without it, check for one of `T`'s keys
   * (`"owner" in options`).
   *
   * Without `[initializer.args]`, `super(options)` throws when the string
   * keys of `options` are exactly the tokens of one of the base's
   * initializers (`{ frame }` on a UIView subclass), rather than run `init`
   * with them ignored. A class whose own options would match passes `super`
   * an object without them.
   *
   * ```ts
   * class Cell extends UITableViewCell {
   *   constructor(options: Args<{ owner: Owner }>) {
   *     super(options);
   *     if (!options[initializer.native]) this.owner = options.owner;
   *   }
   * }
   * ```
   */
  export type Args<T extends object = {}, I = never> =
    | (T & {
        readonly [initializer.args]?: I;
        readonly [initializer.native]?: undefined;
      })
    | {
        readonly [initializer.args]?: I;
        readonly [initializer.native]: NativeInit;
      };

  /**
   * Platform options of {@link NativeClass}, one key per platform. Each
   * platform's typings add their key, so a program only sees the options of
   * the platforms it includes.
   */
  export interface NativeClassPlatformOptions {}

  export interface NativeClassOptions extends NativeClassPlatformOptions {
    /**
     * A stable identity for the class's definition site, assigned by build
     * tooling rather than written by hand, e.g. `"<module path>#<ClassName>"`.
     * Unique per definition and identical across rebuilds and reloads of the
     * same source.
     *
     * Reserved: the runtime checks that it is a string and does nothing else
     * with it yet. It is meant to let the runtime recognize a class it has
     * already registered, across isolates and hot reloads, and reuse that
     * native class instead of registering a new one. A hint: a runtime may
     * ignore it, and a class without one keeps working.
     */
    id?: string;
    /**
     * The native class name: the Objective-C class name on iOS, the Java
     * fully qualified class name on Android (what `@JavaProxy` set). Set it
     * when native code looks the class up by name (storyboards,
     * `NSClassFromString`, manifest entries) or when the build minifies class
     * names. Without it the runtime derives a name from the JS class name.
     * Either name can be registered with a suffix (on iOS, when the name is
     * taken or the class is defined in a worker), which lookup by the
     * unsuffixed name does not find.
     */
    name?: string;
    /**
     * Registers the native class when the class is defined rather than on
     * first use, for classes native code finds by name before JS uses them
     * (an iOS storyboard or `NSClassFromString`, an Android manifest entry).
     * The class must extend a native class. An iOS worker ignores it, as its
     * class names are suffixed.
     */
    eager?: boolean;
  }

  /**
   * What every native subclass's constructor must accept, since native code
   * can start the construction. {@link NativeClass} rejects by it a
   * constructor that cannot be called with this object alone, so a required
   * second parameter or, under `strictFunctionTypes` (part of `strict`), an
   * incompatible first one; a class that declares no constructor keeps its
   * base's typed overloads, which no decorator type can change.
   *
   * Not the whole object the runtime passes: `[initializer.args]` can hold
   * the tokens of the initializer native code called, and is typed `never`
   * here so that a constructor taking `Args<T, I>` matches for every `I`.
   * Read them through `Args<T, I>`.
   */
  export type NativeBornOptions = {
    readonly [initializer.native]: NativeInit;
    readonly [initializer.args]?: never;
  };

  /**
   * The instance members a class's platform options require it to implement,
   * one key per platform as in {@link NativeClassPlatformOptions}: each
   * platform's typings add their key, computing the members from the options
   * `O`. On iOS these are the methods `ios.exposedMethods` declares.
   */
  export interface NativeClassMembers<O> {}

  /** The instance members options `O` require, across every included platform. */
  export type NativeClassInstance<O> = {
    [K in keyof NativeClassMembers<O>]: (members: NativeClassMembers<O>[K]) => void;
  }[keyof NativeClassMembers<O>] extends (members: infer I) => void
    ? I
    : unknown;

  /**
   * Decorates a class whose instances have the members `I`, which its
   * {@link NativeClass} options require.
   */
  export type NativeClassDecorator<I = unknown> = <
    C extends abstract new (options: NativeBornOptions) => I,
  >(
    target: C,
    context?: ClassDecoratorContext<C>
  ) => C;

  /**
   * Marks a class extending a native class. Works as a standard or legacy
   * (`experimentalDecorators`) decorator and as a plain call:
   * `@NativeClass`, `@NativeClass({ ... })`, `NativeClass(class extends NSObject {})`.
   *
   * Required on every class that extends a native class, so the class is
   * known when it is defined: tooling finds native subclasses by it. The
   * runtime still registers an undecorated one, with a warning naming it.
   */
  export function NativeClass<C extends abstract new (options: NativeBornOptions) => any>(
    target: C,
    context?: ClassDecoratorContext<C>
  ): C;
  // The mapped type rejects unknown top-level keys, which a generic `O`
  // otherwise lets through without an excess property check. `prototype`
  // keeps a class the first overload rejected from passing as options through
  // its static `name`.
  export function NativeClass<const O extends NativeClassOptions = {}>(
    options?: O & {
      readonly [K in Exclude<keyof O, keyof NativeClassOptions>]: never;
    } & { readonly prototype?: never }
  ): NativeClassDecorator<NativeClassInstance<O>>;

  // Only what is marked `export` above is exported.
  export {};
}

// The same function as the module's, also reachable as a global. Overloads,
// so they merge with other global declarations of NativeClass.
declare function NativeClass<
  C extends abstract new (options: import("ns:interop").NativeBornOptions) => any,
>(
  target: C,
  context?: ClassDecoratorContext<C>
): C;
declare function NativeClass<const O extends import("ns:interop").NativeClassOptions = {}>(
  options?: O & {
    readonly [K in Exclude<keyof O, keyof import("ns:interop").NativeClassOptions>]: never;
  } & { readonly prototype?: never }
): import("ns:interop").NativeClassDecorator<import("ns:interop").NativeClassInstance<O>>;
