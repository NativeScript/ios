declare module "ns:native" {
  /**
   * One entry per native namespace, keyed by its canonical specifier. The
   * generated declarations of each namespace add their own entry:
   *
   *   declare module "ns:native" {
   *     interface NativeModules {
   *       "ns:native/ios/UIKit": typeof import("ns:native/ios/UIKit");
   *     }
   *   }
   */
  interface NativeModules {}

  /** Platform segments the runtime reads as `ios`. */
  type IosPlatformAlias = "visionos" | "tvos" | "macos";

  // Not `Readonly<NativeModules[M]>`: mapping a namespace creates a type per
  // export of it.
  /**
   * A lazy, read-only view of one namespace: `ns:native/<platform>/<namespace>`.
   * The same object on every call, and the default export of the namespace's
   * module. Members bind on first read and are the very objects the globals
   * hold; a name the namespace doesn't export reads as `undefined`. Throws a
   * TypeError only for a malformed specifier.
   */
  export function namespace<M extends keyof NativeModules>(specifier: M): NativeModules[M];
  export function namespace<N extends string>(
    specifier: `ns:native/${IosPlatformAlias}/${N}`,
  ): `ns:native/ios/${N}` extends infer M extends keyof NativeModules
    ? NativeModules[M]
    : Readonly<Record<string, unknown>>;
  export function namespace(specifier: string): Readonly<Record<string, unknown>>;

  /**
   * The type of the symbol a `ns:native/<platform>/<namespace>/<Name>`
   * specifier names, or `never` when no registered namespace exports it.
   * Split segment by segment because a template literal type infers each
   * placeholder but the last lazily: `${M}/${K}` would bind M to `ns:native`.
   * Looked up by key, not mapped over NativeModules, so a call doesn't
   * resolve the type of every registered namespace.
   */
  type ResolvedSymbol<S extends string> =
    S extends `ns:native/${infer P}/${infer N}/${infer K}`
      ? `ns:native/${P extends IosPlatformAlias ? "ios" : P}/${N}` extends infer M extends keyof NativeModules
        ? K extends keyof NativeModules[M]
          ? NativeModules[M][K]
          : never
        : never
      : never;

  /**
   * One symbol: `ns:native/<platform>/<namespace>/<Name>`. Throws when the
   * namespace doesn't export it.
   *
   * The return types are `NoInfer` because inferring `S` from an annotated
   * call's contextual type (`const v: typeof UIView = resolve(...)`) costs
   * about a second of check time per call.
   */
  export function resolve<S extends string>(
    specifier: S,
  ): NoInfer<[ResolvedSymbol<S>] extends [never] ? unknown : ResolvedSymbol<S>>;

  /** One symbol, or `undefined` when the namespace doesn't export it. */
  export function tryResolve<S extends string>(
    specifier: S,
  ): NoInfer<[ResolvedSymbol<S>] extends [never] ? unknown : ResolvedSymbol<S> | undefined>;
}
