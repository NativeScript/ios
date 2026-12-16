// Symbol.dispose for consumers whose `lib` predates esnext.disposable; the
// runtime's V8 has it.
interface SymbolConstructor {
  readonly dispose: unique symbol;
}

declare module "ns:inspector" {
  /**
   * One connected inspector client (a DevTools window, a CDP script). The
   * object stays the same for as long as the client is connected, so it can
   * key a map. Once the client has left, `closed` is true, `emit` does
   * nothing, and the object methods throw.
   */
  export interface InspectorSession {
    readonly closed: boolean;
    /** Sends an event to this client only, e.g. `"Network.dataReceived"`. */
    emit(method: string, params?: object): void;
    /**
     * A `Runtime.RemoteObject` for `value`, valid for this client only: an
     * object id names nothing, or something else, in another client. The
     * value is held until the client releases `objectGroup`, releases the
     * object, or leaves.
     */
    wrapObject(value: unknown, options?: { objectGroup?: string; generatePreview?: boolean }): object;
    /** The value behind one of this client's object ids. Throws a `ProtocolError` for an unknown id. */
    unwrapObject(objectId: string): unknown;
    releaseObjectGroup(objectGroup: string): void;
    /**
     * Makes the getter's value `$0` in this client's console, and moves the
     * previous ones to `$1`..`$4`. Called on every read; a getter that
     * throws reads as `undefined`.
     */
    addInspectedObject(get: () => unknown): void;
  }

  /** Returned by `provide`, `handle`, `on` and `subtype`: undoes the call. Idempotent. */
  export interface InspectorDisposable {
    dispose(): void;
    [Symbol.dispose](): void;
  }

  /**
   * Runs the rest of the command's chain and returns what it returned, as is:
   * a value, a promise, or `undefined`. From the last handler, passes the
   * command on to the runtime, which answers it: a `__registerDomainDispatcher`
   * handler of the domain, the runtime's own answer, or "wasn't found". Takes
   * no arguments, and may be called once.
   */
  export type InspectorNext = () => unknown;

  /**
   * The value or promise a handler returns answers the command; `undefined`
   * answers `{}`. A throw or rejection answers with an error: a
   * `ProtocolError`'s code, -32000 otherwise. A handler that called `next()`
   * all the way to the runtime must not also answer.
   */
  export type InspectorHandler = (params: any, session: InspectorSession, next: InspectorNext) => unknown;

  export interface ProvideOptions {
    /**
     * For domains without `enable` (`Input`, `Emulation`): events reach every
     * client, `enable` and `disable` are only acknowledged, and no
     * `on('enable')` or `on('disable')` listener runs. Every provider of a
     * domain must agree.
     */
    alwaysEnabled?: boolean;
  }

  export interface HandleOptions {
    /** Runs before (`pre`) or after (`post`) the other handlers; by default in between. */
    order?: "pre" | "post";
  }

  /**
   * Serves `domain`: the runtime answers its `enable` and `disable` and keeps
   * which clients enabled it, including those that did before it was provided.
   * Any number of parties may provide the same domain; it is served until the
   * last one disposes. Throws for a domain V8 or the runtime implements
   * (`Runtime`, `Debugger`, `Target`, ...).
   */
  export function provide(domain: string, options?: ProvideOptions): InspectorDisposable;

  /**
   * Adds a handler to the chain of `method` (`"Network.getResponseBody"`).
   * Handlers run by `order`, then in the order they were added. Throws for
   * `enable` and `disable`, for a domain V8 or the runtime implements, and for
   * a command the runtime answers before any handler (`Network.loadNetworkResource`).
   */
  export function handle(method: string, handler: InspectorHandler, options?: HandleOptions): InspectorDisposable;

  /**
   * `enable`: a client has `domain` enabled while it is provided, with the
   * params of its `enable`, or `undefined` when it enabled it earlier. Called
   * right away for the clients that already have it enabled. Events sent
   * from the listener precede the reply to `enable`.
   * `disable`: it no longer has: it disabled it, left, or the domain stopped
   * being provided.
   */
  export function on(event: "enable", domain: string, listener: (session: InspectorSession, params: any) => void): InspectorDisposable;
  export function on(event: "disable", domain: string, listener: (session: InspectorSession) => void): InspectorDisposable;
  /** A client this module handed out left: drop everything kept for it. */
  export function on(event: "close", listener: (session: InspectorSession) => void): InspectorDisposable;

  /**
   * Sends an event (`"Network.requestWillBeSent"`) to every client that has
   * its domain enabled, which none has unless it is provided. A function
   * builds the params for each client (for `wrapObject`); `undefined` skips
   * that client.
   */
  export function emit(method: string, params?: object | ((session: InspectorSession) => object | undefined)): void;

  /** Whether any client, or `session`, has `domain` enabled. */
  export function isEnabled(domain: string, session?: InspectorSession): boolean;

  /** The connected clients, or those that have `domain` enabled. */
  export function sessions(domain?: string): InspectorSession[];

  export interface SubtypeOptions {
    /**
     * The object's description, read by the frontend as `name#id.class`
     * (`"Label#title.big"`). Called only for objects that already have the
     * subtype, under a try/catch and without running microtasks. The
     * debugger never pauses inside it: breakpoints, `debugger` statements and
     * exception pauses are off for the call, so debug it with logging. A throw, a
     * non-string or an empty string falls back to the constructor's name, as
     * does a value logged from inside `describe`.
     */
    describe?: (value: object) => string | undefined;
  }

  /**
   * Makes the frontend treat objects that have `prototype` on their prototype
   * chain (for a Proxy, its target's) as DOM nodes: `subtype: "node"` in
   * their `Runtime.RemoteObject`. The frontend then renders them as elements
   * and asks `DOM.requestNode` / `Overlay.highlightNode` for them by object
   * id, so register only once those are handled. A class's prototype
   * (an object that is its own `constructor`'s `prototype`) is never a node. The newest registration wins on the same prototype, and the one
   * nearest an object on its chain wins otherwise. Does nothing in release
   * builds and workers.
   */
  export function subtype(prototype: object, subtype: "node", options?: SubtypeOptions): InspectorDisposable;

  /** An error a command can throw to answer with a chosen protocol error code. */
  export class ProtocolError extends Error {
    constructor(code: number, message: string);
    readonly code: number;
  }

  /** `Network.MonotonicTime`: seconds on the clock trace events use, sub-millisecond. */
  export function monotonicTime(): number;
  /** `Network.TimeSinceEpoch`: seconds since the epoch, fractional. */
  export function wallTime(): number;
  /**
   * A `Runtime.StackTrace` of the caller's stack, for `Network.Initiator`.
   * Script ids belong to the isolate, so it can go to every client.
   * `undefined` in release builds and workers.
   */
  export function captureStackTrace(): object | undefined;
}
