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

  /**
   * The value or promise a command returns becomes its result; `undefined`
   * becomes `{}`. A throw or rejection answers with an error: a
   * `ProtocolError`'s code, -32000 otherwise.
   */
  export type InspectorCommand = (params: any, session: InspectorSession) => unknown;

  export interface DomainOptions {
    /** The first client enabled the domain. */
    enabled?(): void;
    /** The last client disabled it, or left. */
    disabled?(): void;
    /**
     * This client enabled it. Events sent from here reach the client before
     * the reply to its `enable`, which waits for a returned promise.
     */
    sessionEnabled?(session: InspectorSession, params: any): unknown;
    /** This client disabled it, or left. It may enable it again. */
    sessionDisabled?(session: InspectorSession): void;
    /**
     * This client left, having enabled the domain or sent it a command: drop
     * everything kept for it.
     */
    sessionClosed?(session: InspectorSession): void;
    /**
     * By command name, without the domain: `{ getResponseBody(params, session) {} }`.
     * Called with the object as `this`. Inherited methods count, so a class
     * instance works; `Object.prototype`'s members and `constructor` do not.
     */
    commands?: Record<string, InspectorCommand>;
    /**
     * For domains without `enable` (`Input`, `Emulation`): events reach every
     * client, and `enable`/`disable` are only acknowledged.
     */
    alwaysEnabled?: boolean;
  }

  export interface InspectorDomain {
    readonly name: string;
    /** Whether any client has it enabled. Always false in release builds and workers. */
    readonly enabled: boolean;
    /** Sends `<name>.<event>` to every client that enabled the domain. */
    emit(event: string, params?: object): void;
    /** Stops handling the domain; a later registration of the name takes over. */
    unregister(): void;
  }

  /**
   * Handles the commands of `name` from every connected client. Throws for
   * a domain the runtime implements (`Runtime`, `Debugger`, `Target`, ...) and,
   * for now, for one already registered. Clients that enabled the domain
   * before it was registered are enabled in a microtask after this returns,
   * so the hooks can use the returned domain. In release builds and in workers the
   * domain is inert: `enabled` is false and `emit` does nothing.
   */
  export function registerDomain(name: string, options?: DomainOptions): InspectorDomain;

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
