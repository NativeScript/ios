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

declare module "ns:interop/visionos" {
  export * from "ns:interop/ios";
}

declare module "ns:interop/tvos" {
  export * from "ns:interop/ios";
}

declare module "ns:interop/macos" {
  export * from "ns:interop/ios";
}
