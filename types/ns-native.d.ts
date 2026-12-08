declare module "ns:native" {
  /**
   * One entry per native namespace, keyed by its canonical specifier. The
   * generated declarations of each namespace add their own entry:
   *
   *   declare module "ns:native" {
   *     interface NativeModules {
   *       "ns:native/ios/UIKit": typeof import("ns:native/ios/UIKit").default;
   *     }
   *   }
   */
  interface NativeModules {}

  /**
   * A lazy, read-only view of one namespace: `ns:native/<platform>/<namespace>`.
   * The same object on every call, and the default export of the namespace's
   * module. Members bind on first read and are the very objects the globals
   * hold; a name the running app's metadata lacks reads as a stub that throws
   * when used. Throws a TypeError only for a malformed specifier.
   */
  export function namespace<M extends keyof NativeModules>(specifier: M): NativeModules[M];
  export function namespace(specifier: string): Readonly<Record<string, unknown>>;

  /**
   * One symbol: `ns:native/<platform>/<namespace>/<Name>`. Throws when the
   * running app's metadata lacks it.
   */
  export function resolve<M extends keyof NativeModules, K extends keyof NativeModules[M] & string>(
    specifier: `${M}/${K}`,
  ): NativeModules[M][K];
  export function resolve(specifier: string): unknown;

  /** One symbol, or `undefined` when the running app's metadata lacks it. */
  export function tryResolve<M extends keyof NativeModules, K extends keyof NativeModules[M] & string>(
    specifier: `${M}/${K}`,
  ): NativeModules[M][K] | undefined;
  export function tryResolve(specifier: string): unknown;
}
