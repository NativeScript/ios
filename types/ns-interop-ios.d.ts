declare module "ns:interop/ios" {
  import type { AdoptedPointer, Pointer, Type } from "ns:interop";
  import type { NativeModules } from "ns:native";

  type InstanceOf<C> = C extends abstract new (...args: any) => infer I ? I : never;

  /**
   * Foundation's NSData when the program has the `ns:native` iOS module
   * typings, `any` otherwise. Looked up through NativeModules rather than
   * named, so a program without them still compiles. Global-only typings
   * get `any`: a global `declare class` is not visible on `typeof globalThis`.
   */
  type NSDataInstance = NativeModules extends { "ns:native/ios/Foundation": { NSData: infer C } }
    ? InstanceOf<C>
    : any;

  /**
   * Makes `ptr` own the memory it points to, so it is freed when the pointer
   * is collected. Returns `ptr` itself.
   */
  export function adopt(ptr: Pointer): AdoptedPointer;

  /**
   * An ArrayBuffer over the bytes of `data`, without copying them. The
   * buffer keeps `data` alive for as long as it is reachable.
   */
  export function bufferFromData(data: NSDataInstance): ArrayBuffer;

  /**
   * Loads a framework of the system or the app, given its name without the
   * extension, and returns whether it is loaded: `false` if this device or OS
   * version does not have it. Using a framework's class, function or constant
   * loads it too, so this is only for loading it ahead of that, or for native
   * code that looks its classes up by name.
   *
   * @throws TypeError if `name` is not a framework name.
   */
  export function loadFramework(name: string): boolean;

  /** The Objective-C types, frozen. */
  export const types: Readonly<{
    id: Type<any>;
    class: Type<any>;
    selector: Type<string>;
    protocol: Type<any>;
    unichar: Type<string>;
    /** Pointer-sized, with `void`'s encoding. */
    noop: Type<void>;
  }>;
}

declare module "ns:interop" {
  import type { NativeModules } from "ns:native";

  type InstanceOf<C> = C extends abstract new (...args: any) => infer I ? I : never;

  export interface NativeInit {
    /**
     * The initializer Objective-C called, or `null` when the object reached
     * JS already initialized and its constructor runs on that first use.
     */
    readonly selector?: string | null;
  }

  export interface NativeClassPlatformOptions {
    /** Options for the Apple platforms (iOS, visionOS, macOS). */
    ios?: {
      /**
       * Protocols the class adopts, added to those it inherits. Replaces the
       * deprecated `static ObjCProtocols`, which is ignored when this is set.
       */
      protocols?: readonly NativeTypeReference[];
      /**
       * Methods to expose to Objective-C with explicit types, for selectors
       * no adopted protocol or base class declares. Replaces the deprecated
       * `static ObjCExposedMethods`, which is ignored when this is set. Each
       * key is both the selector and the name of the method implementing it,
       * and the decorated class must implement it with the declared types: an
       * `interop.types` entry stands for its value type, a class or protocol
       * for its instances or `null`, with NSString, NSNumber and NSDate
       * parameters taking the JS values the bridge converts them to. A key
       * whose value is `undefined` exposes nothing.
       */
      exposedMethods?: {
        // `undefined` admits the `key?: undefined` TypeScript adds to each
        // branch of a union of object literals.
        readonly [selector: string]:
          | {
              readonly returns: Type<any> | NativeTypeReference;
              readonly params?: readonly (Type<any> | NativeTypeReference)[];
            }
          | undefined;
      };
    };
  }

  /**
   * A class or protocol as the native typings declare it: both carry a
   * `prototype`, which an ordinary object literal lacks.
   */
  type NativeTypeReference = { readonly prototype: unknown };

  export interface NativeClassMembers<O> {
    ios: ExposedMembers<O>;
  }

  /**
   * The methods `ios.exposedMethods` declares, for every value options typed
   * as a union (a conditional expression) can hold: each branch adds its
   * methods, and a branch without any removes none.
   */
  type ExposedMembers<O> = (
    O extends { readonly ios?: infer Ios }
      ? Ios extends { readonly exposedMethods?: infer M }
        ? M extends unknown
          ? (members: ExposedMethods<M>) => void
          : never
        : (members: unknown) => void
      : (members: unknown) => void
  ) extends (members: infer I) => void
    ? I
    : unknown;

  /**
   * The methods an `ios.exposedMethods` object declares. Only literal string
   * keys are required, as the runtime reads no symbol keys: options typed as
   * the broad `NativeClassOptions` name none.
   */
  type ExposedMethods<M> = {
    [Selector in keyof M as Selector extends symbol
      ? never
      : string extends Selector
        ? never
        : M[Selector] extends undefined
          ? never
          : Selector]-?: ExposedMethod<NonNullable<M[Selector]>, Selector>;
  };

  // Without `params`, a colonless selector registers a callback taking none, so
  // a signature whose `params` may be absent or undefined needs a method also
  // callable without arguments. A selector with colons cannot register without
  // them. Without strictNullChecks every type admits `undefined`, so only a
  // missing key counts there.
  type ExposedMethod<S, Selector> = ((...args: ExposedParams<S>) => ExposedResult<S>) &
    (S extends { readonly params: infer P }
      ? StrictNullChecks extends true
        ? undefined extends P
          ? CallableWithoutParams<S, Selector>
          : unknown
        : unknown
      : CallableWithoutParams<S, Selector>);

  type StrictNullChecks = undefined extends string ? false : true;

  type CallableWithoutParams<S, Selector> = Selector extends `${string}:${string}`
    ? unknown
    : () => ExposedResult<S>;

  type ExposedResult<S> = S extends { readonly returns: infer R } ? ExposedReturn<R> : void;

  type ExposedParams<S> = S extends { readonly params?: infer P }
    ? NonNullable<P> extends infer L extends readonly unknown[]
      ? { -readonly [I in keyof L]: ExposedParam<L[I]> }
      : []
    : [];

  type IsAny<T> = 0 extends 1 & T ? true : false;

  type FoundationInstance<K extends string> = NativeModules extends {
    "ns:native/ios/Foundation": infer F;
  }
    ? K extends keyof F
      ? InstanceOf<F[K]>
      : any
    : any;
  type NSObjectInstance = NativeModules extends {
    "ns:native/ios/ObjectiveC": { NSObject: infer C };
  }
    ? InstanceOf<C>
    : any;

  /**
   * What a JS implementation receives for a parameter of native type `T`: an
   * `interop.types` entry's value type, or for a class or protocol its
   * instances or `null`. Objects of some Foundation classes arrive as JS
   * values instead: NSString as a string, NSNumber (but NSDecimalNumber) as a
   * number or boolean, NSDate as a Date. A class descriptor of that family
   * takes those, and `NSObject` all of them. Without the `ns:native`
   * Foundation typings an object parameter is `any`. `Type` is tested before
   * `prototype`: as a callable, it has one.
   */
  type ExposedParam<T> =
    IsAny<T> extends true
      ? any
      : T extends Type<infer V>
        ? V
        : T extends { prototype: infer I }
          ? IsAny<FoundationInstance<"NSString">> extends true
            ? any
            : ExposedObjectParam<I> | null
          : any;

  type ExposedObjectParam<I> = [I] extends [FoundationInstance<"NSString">]
    ? string
    : [I] extends [FoundationInstance<"NSDate">]
      ? Date
      : [I] extends [FoundationInstance<"NSDecimalNumber">]
        ? I
        : [I] extends [FoundationInstance<"NSNumber">]
          ? I | number | boolean
          : [I, NSObjectInstance] extends [NSObjectInstance, I]
            ? I | string | number | boolean | Date
            : I;

  /**
   * What a JS implementation may return for native type `T`: an
   * `interop.types` entry's value type, or for a class or protocol its
   * instances, `null`, or a string where an NSString fits.
   */
  type ExposedReturn<T> =
    IsAny<T> extends true
      ? any
      : T extends Type<infer V>
        ? V
        : T extends { prototype: infer I }
          ? I | null | (FoundationInstance<"NSString"> extends I ? string : never)
          : any;

  // Only what is marked `export` above is exported.
  export {};
}

declare module "ns:interop/visionos" {
  export * from "ns:interop/ios";
}

declare module "ns:interop/tvos" {
  export * from "ns:interop/ios";
}

declare module "ns:interop/macos" {
  export * from "ns:interop/ios";
}
