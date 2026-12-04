"use strict";

// The `ns:inspector` builtin module: JS domains for the inspector protocol.
// A domain registered here gets every command its name prefixes, from any
// connected frontend; the runtime keeps who enabled it, answers each frontend
// under its own ids, and tells the domain when a frontend leaves. See
// docs/ns-builtin-modules.md for the contract.
//
// The native side (inspector/InspectorModule.mm) routes commands here through
// the router passed to `attach`, and is the only way out to a frontend. It is
// inert in release builds and in workers, where `available` is false.

const {
  available,
  attach,
  checkDomain,
  register,
  unregister,
  connections,
  send,
  wrapObject,
  unwrapObject,
  releaseObjectGroup,
  addInspectedObject,
  captureStackTrace,
  monotonicTime,
  wallTime,
  logError,
} = binding;
const {
  Error,
  Map,
  Set,
  String,
  TypeError,
  ArrayIsArray,
  ArrayPrototypePush,
  ArrayPrototypeSlice,
  ArrayPrototypeSplice,
  FunctionPrototypeApply,
  FunctionPrototypeCall,
  JSONStringify,
  MapPrototypeDelete,
  MapPrototypeGet,
  MapPrototypeSet,
  NumberIsInteger,
  ObjectCreate,
  ObjectDefineProperty,
  ObjectFreeze,
  ObjectGetPrototypeOf,
  ObjectPrototype,
  ObjectPrototypeHasOwnProperty,
  PromisePrototypeThen,
  PromiseResolve,
  RegExpPrototypeTest,
  SetIteratorPrototypeNext,
  SetPrototypeAdd,
  SetPrototypeDelete,
  SetPrototypeHas,
  SetPrototypeValues,
} = primordials;

const kDomainName = /^[A-Z][A-Za-z0-9]*$/;
const kHooks = ["enabled", "disabled", "sessionEnabled", "sessionDisabled", "sessionClosed"];
const kServerError = -32000;

class ProtocolError extends Error {
  constructor(code, message) {
    if (!NumberIsInteger(code)) {
      throw new TypeError("ProtocolError code must be an integer");
    }
    super(message);
    this.code = code;
  }
}
ObjectDefineProperty(ProtocolError.prototype, "name", {
  value: "ProtocolError",
  writable: true,
  configurable: true,
});

function setValues(set) {
  const values = [];
  const iterator = SetPrototypeValues(set);
  for (;;) {
    const entry = SetIteratorPrototypeNext(iterator);
    if (entry.done) {
      return values;
    }
    ArrayPrototypePush(values, entry.value);
  }
}

// Refused rather than coerced: a function is reserved for params built per session.
function checkParams(params) {
  if (params !== undefined &&
      (params === null || typeof params !== "object" || ArrayIsArray(params))) {
    throw new TypeError("emit expects params to be an object");
  }
}

// Reads `then`, which may be a getter that throws.
function isThenable(value) {
  return value !== null && (typeof value === "object" || typeof value === "function") &&
    typeof value.then === "function";
}

// The text of anything thrown, whatever it is.
function messageOf(error) {
  try {
    const message = error instanceof Error ? error.message : String(error);
    return typeof message === "string" ? message : String(message);
  } catch {
    return "";
  }
}

function report(error) {
  try {
    logError(error instanceof Error && typeof error.stack === "string" ? error.stack : `${error}`);
  } catch {
    // Reporting must not break the protocol bookkeeping around it.
  }
}

// Every hook is user code that may throw, or pause, during which the
// frontend may leave or another may change the domain: callers record their
// state before calling and check it again after.
function callHook(owner, name, ...args) {
  try {
    const hook = owner[name];
    if (typeof hook !== "function") {
      return undefined;
    }
    return FunctionPrototypeApply(hook, owner, args);
  } catch (error) {
    report(error);
    return undefined;
  }
}

// The handler `commands` has for `name`, own or inherited: a class instance
// keeps its methods on its prototype. Object.prototype's members and
// `constructor` are never commands.
function findCommand(commands, name) {
  if (commands === undefined || commands === null || name === "constructor") {
    return undefined;
  }
  for (let target = commands, i = 0; target !== null && target !== ObjectPrototype && i < 32; i++) {
    if (ObjectPrototypeHasOwnProperty(target, name)) {
      const handler = commands[name];
      return typeof handler === "function" ? handler : undefined;
    }
    target = ObjectGetPrototypeOf(target);
  }
  return undefined;
}

// connectionId -> Session, for frontends that reached a JS domain.
const sessions = new Map();
// name -> Domain
const domains = new Map();

class Session {
  #connectionId;
  #closed = false;

  constructor(connectionId) {
    this.#connectionId = connectionId;
  }

  get closed() {
    return this.#closed;
  }

  emit(method, params) {
    if (typeof method !== "string") {
      throw new TypeError("emit expects a method name");
    }
    checkParams(params);
    if (this.#closed) {
      return;
    }
    send(this.#connectionId, JSONStringify({ method, params: params === undefined ? {} : params }));
  }

  wrapObject(value, options) {
    const objectGroup = options !== undefined && options !== null ? options.objectGroup : undefined;
    const generatePreview = options !== undefined && options !== null && !!options.generatePreview;
    this.#ensureOpen();
    return wrapObject(this.#connectionId, value,
      typeof objectGroup === "string" ? objectGroup : "", generatePreview);
  }

  unwrapObject(objectId) {
    if (typeof objectId !== "string") {
      throw new TypeError("unwrapObject expects an object id");
    }
    this.#ensureOpen();
    try {
      return unwrapObject(this.#connectionId, objectId);
    } catch (error) {
      throw new ProtocolError(kServerError, error instanceof Error ? error.message : `${error}`);
    }
  }

  releaseObjectGroup(objectGroup) {
    if (typeof objectGroup !== "string") {
      throw new TypeError("releaseObjectGroup expects a group name");
    }
    this.#ensureOpen();
    releaseObjectGroup(this.#connectionId, objectGroup);
  }

  addInspectedObject(get) {
    if (typeof get !== "function") {
      throw new TypeError("addInspectedObject expects a function");
    }
    this.#ensureOpen();
    addInspectedObject(this.#connectionId, get);
  }

  // Called by the router only.
  static close(session) {
    session.#closed = true;
  }

  static connectionId(session) {
    return session.#connectionId;
  }

  #ensureOpen() {
    if (this.#closed) {
      throw new Error("The session is closed");
    }
  }
}

function sessionFor(connectionId) {
  let session = MapPrototypeGet(sessions, connectionId);
  if (session === undefined) {
    session = new Session(connectionId);
    MapPrototypeSet(sessions, connectionId, session);
  }
  return session;
}

function reply(session, id, result) {
  if (session.closed) {
    return;
  }
  let message;
  try {
    message = JSONStringify({ id, result: result === undefined || result === null ? {} : result });
  } catch (error) {
    replyError(session, id, error);
    return;
  }
  send(Session.connectionId(session), message);
}

function replyError(session, id, error) {
  if (session.closed) {
    return;
  }
  let isProtocolError = false;
  try {
    // Throws for a revoked proxy.
    isProtocolError = error instanceof ProtocolError;
  } catch {
    // Not one of ours.
  }
  if (!isProtocolError) {
    report(error);
  }
  let code = kServerError;
  if (isProtocolError) {
    try {
      // `code` is writable, so it may no longer be an integer.
      const candidate = error.code;
      if (NumberIsInteger(candidate)) {
        code = candidate;
      }
    } catch {
      // Keep the default.
    }
  }
  const message = messageOf(error);
  send(Session.connectionId(session), JSONStringify({
    id,
    error: { code, message: message || "Internal error" },
  }));
}

// Answers once `value` settles, when it is a promise.
function whenSettled(value, onResult, onError) {
  let thenable;
  try {
    thenable = isThenable(value);
  } catch (error) {
    onError(error);
    return;
  }
  if (!thenable) {
    onResult(value);
    return;
  }
  try {
    // Reads `constructor`, which may be a getter that throws.
    PromisePrototypeThen(PromiseResolve(value), onResult, onError);
  } catch (error) {
    onError(error);
  }
}

class Domain {
  #name;
  #options;
  #alwaysEnabled;
  #registered = true;
  // Sessions with the domain enabled, and those that enabled it or sent it a
  // command, which get sessionClosed.
  #enabled = new Set();
  #enabledCount = 0;
  #touched = new Set();
  // Sessions whose sessionEnabled has not settled, with the replies to
  // repeated enables that wait for it.
  #initializing = new Map();
  // Clients that enabled the domain before it was registered. They are
  // enabled in a microtask, once registerDomain has returned, so the hooks
  // can use the domain it returns.
  #replaying = new Set();

  constructor(name, options, alwaysEnabled) {
    this.#name = name;
    this.#options = options;
    this.#alwaysEnabled = alwaysEnabled;
  }

  get name() {
    return this.#name;
  }

  get enabled() {
    if (!this.#registered) {
      return false;
    }
    return this.#alwaysEnabled ? connections().length > 0 : this.#enabledCount > 0;
  }

  emit(event, params) {
    if (typeof event !== "string") {
      throw new TypeError("emit expects an event name");
    }
    checkParams(params);
    if (!this.#registered) {
      return;
    }
    const message = JSONStringify({
      method: `${this.#name}.${event}`,
      params: params === undefined ? {} : params,
    });
    if (this.#alwaysEnabled) {
      const ids = connections();
      for (let i = 0; i < ids.length; i++) {
        send(ids[i], message);
      }
      return;
    }
    const enabled = setValues(this.#enabled);
    for (let i = 0; i < enabled.length; i++) {
      if (!enabled[i].closed) {
        send(Session.connectionId(enabled[i]), message);
      }
    }
  }

  unregister() {
    if (!this.#registered) {
      return;
    }
    this.#registered = false;
    MapPrototypeDelete(domains, this.#name);
    // Its clients still get sessionClosed when they leave.
    if (setValues(this.#touched).length !== 0) {
      ArrayPrototypePush(retired, this);
    }
    // A later registration of the name finds them enabled again, those still
    // waiting for their replay included.
    const enabled = setValues(this.#enabled);
    const replaying = setValues(this.#replaying);
    for (let i = 0; i < replaying.length; i++) {
      if (!SetPrototypeHas(this.#enabled, replaying[i])) {
        ArrayPrototypePush(enabled, replaying[i]);
      }
    }
    this.#replaying = new Set();
    const stillEnabled = [];
    for (let i = 0; i < enabled.length; i++) {
      if (!enabled[i].closed) {
        ArrayPrototypePush(stillEnabled, Session.connectionId(enabled[i]));
      }
    }
    unregister(this.#name, stillEnabled);
  }

  // The router's side.

  static dispatch(domain, session, id, command, params) {
    return domain.#dispatch(session, id, command, params);
  }

  static replayEnables(domain, sessions) {
    for (let i = 0; i < sessions.length; i++) {
      SetPrototypeAdd(domain.#replaying, sessions[i]);
    }
    PromisePrototypeThen(PromiseResolve(), () => domain.#replay());
  }

  static close(domain, session) {
    domain.#close(session);
  }

  static isDone(domain) {
    return setValues(domain.#touched).length === 0;
  }

  #dispatch(session, id, command, params) {
    if (command === "enable") {
      SetPrototypeAdd(this.#touched, session);
      if (this.#alwaysEnabled) {
        reply(session, id);
      } else {
        this.#enable(session, params, () => reply(session, id));
      }
      return true;
    }
    if (command === "disable") {
      SetPrototypeDelete(this.#replaying, session);
      if (!this.#alwaysEnabled) {
        this.#disable(session);
      }
      reply(session, id);
      return true;
    }

    const commands = this.#options.commands;
    const handler = findCommand(commands, command);
    if (handler === undefined) {
      return false;
    }
    SetPrototypeAdd(this.#touched, session);
    let result;
    try {
      result = FunctionPrototypeCall(handler, commands,
        params === undefined ? {} : params, session);
    } catch (error) {
      replyError(session, id, error);
      return true;
    }
    whenSettled(result, (value) => reply(session, id, value), (error) => replyError(session, id, error));
    return true;
  }

  #enable(session, params, done) {
    if (SetPrototypeHas(this.#enabled, session)) {
      const waiting = MapPrototypeGet(this.#initializing, session);
      if (waiting !== undefined) {
        ArrayPrototypePush(waiting, done);
      } else {
        done();
      }
      return;
    }
    const first = this.#enabledCount === 0;
    SetPrototypeAdd(this.#enabled, session);
    this.#enabledCount++;
    SetPrototypeAdd(this.#touched, session);
    // Before any hook runs: a hook can pause, and the pause loop can hand
    // this client's next enable to us meanwhile.
    const waiting = [done];
    MapPrototypeSet(this.#initializing, session, waiting);
    const settled = () => {
      // Not a newer one: the client may have disabled and enabled it again.
      if (MapPrototypeGet(this.#initializing, session) === waiting) {
        MapPrototypeDelete(this.#initializing, session);
      }
      for (let i = 0; i < waiting.length; i++) {
        waiting[i]();
      }
    };
    if (first) {
      callHook(this.#options, "enabled");
    }
    // The client may have left, or disabled it again, while `enabled` ran.
    if (session.closed || !SetPrototypeHas(this.#enabled, session)) {
      settled();
      return;
    }
    const result = callHook(this.#options, "sessionEnabled", session, params === undefined ? {} : params);
    let thenable = false;
    try {
      thenable = isThenable(result);
    } catch (error) {
      report(error);
    }
    if (!thenable) {
      settled();
      return;
    }
    whenSettled(result, settled, (error) => {
      report(error);
      settled();
    });
  }

  #disable(session) {
    if (!SetPrototypeDelete(this.#enabled, session)) {
      return;
    }
    this.#enabledCount--;
    // A later enable starts over; replies already waiting still go out when
    // the pending sessionEnabled settles.
    MapPrototypeDelete(this.#initializing, session);
    callHook(this.#options, "sessionDisabled", session);
    if (this.#enabledCount === 0) {
      callHook(this.#options, "disabled");
    }
  }

  #replay() {
    const sessions = setValues(this.#replaying);
    this.#replaying = new Set();
    for (let i = 0; i < sessions.length; i++) {
      if (this.#registered && !sessions[i].closed) {
        this.#enable(sessions[i], undefined, () => {});
      }
    }
  }

  #close(session) {
    SetPrototypeDelete(this.#replaying, session);
    this.#disable(session);
    if (SetPrototypeDelete(this.#touched, session)) {
      callHook(this.#options, "sessionClosed", session);
    }
  }
}

const router = ObjectFreeze({
  __proto__: null,
  dispatch(connectionId, id, domainName, command, params) {
    const domain = MapPrototypeGet(domains, domainName);
    if (domain === undefined) {
      return false;
    }
    const session = sessionFor(connectionId);
    try {
      return Domain.dispatch(domain, session, id, command, params);
    } catch (error) {
      // The command was ours; it must not go unanswered.
      replyError(session, id, error);
      return true;
    }
  },
  closed(connectionId) {
    const session = MapPrototypeGet(sessions, connectionId);
    if (session === undefined) {
      return;
    }
    Session.close(session);
    MapPrototypeDelete(sessions, connectionId);
    // Copies: a hook may register or unregister domains.
    const names = ArrayPrototypeSlice(domainNames);
    for (let i = 0; i < names.length; i++) {
      const domain = MapPrototypeGet(domains, names[i]);
      if (domain !== undefined) {
        Domain.close(domain, session);
      }
    }
    const retiredNow = ArrayPrototypeSlice(retired);
    for (let i = 0; i < retiredNow.length; i++) {
      Domain.close(retiredNow[i], session);
    }
    for (let i = retired.length - 1; i >= 0; i--) {
      if (Domain.isDone(retired[i])) {
        ArrayPrototypeSplice(retired, i, 1);
      }
    }
  },
});

// Registration order, for closing domains in a stable order.
const domainNames = [];
// Unregistered domains that some open session enabled or sent a command.
const retired = [];

function validateOptions(options) {
  if (options === undefined) {
    return ObjectCreate(null);
  }
  if (options === null || typeof options !== "object") {
    throw new TypeError("registerDomain expects an options object");
  }
  for (let i = 0; i < kHooks.length; i++) {
    const hook = kHooks[i];
    const value = options[hook];
    if (value !== undefined && typeof value !== "function") {
      throw new TypeError(`'${hook}' must be a function`);
    }
  }
  const commands = options.commands;
  if (commands !== undefined && (commands === null || typeof commands !== "object")) {
    throw new TypeError("'commands' must be an object");
  }
  if (options.alwaysEnabled !== undefined && typeof options.alwaysEnabled !== "boolean") {
    throw new TypeError("'alwaysEnabled' must be a boolean");
  }
  return options;
}

// Release builds and workers: the same checks, and nothing to serve.
const inertNames = new Set();

class InertDomain {
  #name;
  #registered = true;

  constructor(name) {
    this.#name = name;
  }

  get name() {
    return this.#name;
  }

  get enabled() {
    return false;
  }

  emit(event, params) {
    if (typeof event !== "string") {
      throw new TypeError("emit expects an event name");
    }
    checkParams(params);
  }

  unregister() {
    if (this.#registered) {
      this.#registered = false;
      SetPrototypeDelete(inertNames, this.#name);
    }
  }
}

function registerDomain(name, options) {
  if (typeof name !== "string" || !RegExpPrototypeTest(kDomainName, name)) {
    throw new TypeError("registerDomain expects a domain name such as 'Network'");
  }
  options = validateOptions(options);
  if (!available) {
    checkDomain(name);
    if (SetPrototypeHas(inertNames, name)) {
      throw new Error(`The ${name} domain is already registered`);
    }
    SetPrototypeAdd(inertNames, name);
    return new InertDomain(name);
  }

  // Throws for a domain the runtime implements, or one already registered.
  const enabledBefore = register(name);
  const domain = new Domain(name, options, options.alwaysEnabled === true);
  MapPrototypeSet(domains, name, domain);
  for (let i = 0; i < domainNames.length; i++) {
    if (domainNames[i] === name) {
      ArrayPrototypeSplice(domainNames, i, 1);
      break;
    }
  }
  ArrayPrototypePush(domainNames, name);
  if (options.alwaysEnabled !== true && enabledBefore.length !== 0) {
    const sessionsBefore = [];
    for (let i = 0; i < enabledBefore.length; i++) {
      ArrayPrototypePush(sessionsBefore, sessionFor(enabledBefore[i]));
    }
    Domain.replayEnables(domain, sessionsBefore);
  }
  return domain;
}

if (available) {
  attach(router);
}

exports.registerDomain = registerDomain;
exports.ProtocolError = ProtocolError;
exports.monotonicTime = monotonicTime;
exports.wallTime = wallTime;
// Native, so that the trace starts at its caller.
exports.captureStackTrace = captureStackTrace;
ObjectFreeze(exports);
