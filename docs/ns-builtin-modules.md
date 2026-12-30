# `ns:` builtin modules

Cross-runtime contract for exposing runtime-provided modules to application
code. This document is the specification both the iOS and Android runtimes
implement; a capability must behave identically on both platforms before it
ships in a stable release.

Everything under [The scheme](#the-scheme), [Module reference](#module-reference),
[Loading ES modules](#loading-es-modules), [The internal require](#the-internal-require)
and [Adding a builtin module](#adding-a-builtin-module) is normative. Platform
specifics that a portable app must not depend on are called out as platform
notes, and the closing section collects the iOS ones.

## The scheme

Builtin modules live under the URL-style `ns:` scheme, mirroring Node's
`node:` prefix:

```js
// CommonJS
const util = require("ns:util");
```

```js
// ES modules — the exports object is also the default export.
import util, { inspect } from "ns:util";

const same = await import("ns:util");
console.log(same.default === util, same.inspect === inspect); // true true
```

Rules:

- `ns:` and `node:` specifiers are resolved by the runtime **before any
  filesystem or npm resolution**. They can never be shadowed by a file, a path
  mapping, or a package — and conversely, a file named `ns:util` is not
  reachable.
- Resolution of an unregistered builtin fails with an `Error` whose message is
  exactly `No such built-in module: <specifier>` (matching Node's wording for
  familiarity) — e.g. `No such built-in module: node:fs`. The failure is
  identical through `require()`, a static `import`, and a dynamic `import()`;
  the first two throw, the third rejects.
- A builtin module is a **singleton per JS realm** (main context and each
  worker get their own instance). `require("ns:util")` twice returns the same
  object; the CJS exports object and the ESM namespace expose the same
  underlying values (ESM additionally provides the exports object as
  `default`).
- There is no bare-specifier fallback: `require("util")` is **not** an alias
  for `require("ns:util")`. The unprefixed name continues to resolve to npm
  packages as it always has.
- Builtin exports are frozen. Apps patch behavior by wrapping, not by
  mutating the runtime's module.

## Module reference

### `ns:util`

| export | description |
|---|---|
| `inspect(value[, options])` | Formats any value for human consumption: depth-limited, output-capped, cycle-safe, never invokes getters (except a guarded `error.stack` read and custom `toString` overrides, which are honored). `options.depth` (number) overrides the default depth of 2. Other option keys are reserved. |
| `format(fmt, ...args)` | Node-style printf formatting: `%s`, `%d`, `%i`, `%f`, `%j`, `%o`, `%O`, `%%`. Extra arguments are appended space-separated, objects rendered via `inspect`. When `fmt` is not a string or contains no substitutions, all arguments are formatted and joined with spaces. `console.*` routes its arguments through this, so `console.log("%d apples", 3)` works. |
| `TextEncoder` / `TextDecoder` | The WHATWG encoding interfaces, **the very same class objects the globals of those names hold** (`require("ns:util").TextDecoder === globalThis.TextDecoder`). Reading either member is what materializes them, so requiring the module costs nothing extra. |

```js
const { inspect, format } = require("ns:util");

// Depth-limited by default; pass `depth` to see further down.
const tree = { a: { b: { c: { d: 1 } } } };
inspect(tree); // "{ a: { b: { c: [Object] } } }"
inspect(tree, { depth: 4 }); // "{ a: { b: { c: { d: 1 } } } }"

// Cycles are rendered, not thrown on.
const cyclic = { name: "root" };
cyclic.self = cyclic;
inspect(cyclic); // '{ name: "root", self: [Circular] }'

format("%s took %dms", "boot", 12.5); // "boot took 12.5ms"
format("%j", { ok: true }); // '{"ok":true}'
format("100% sure", "extra"); // "100% sure extra"  (no placeholder consumed)
```

```js
const { TextEncoder, TextDecoder } = require("ns:util");

TextDecoder === globalThis.TextDecoder; // true
new TextDecoder().decode(new TextEncoder().encode("héllo")); // "héllo"
```

**Stability caveat (verbatim from Node's contract):** the output of `inspect`
(and therefore `format`'s object rendering) may change between runtime
versions for readability; it is intended for humans and must not be parsed
programmatically.

### `ns:runtime`

Runtime-level configuration and plumbing. Keys, value domains, and scope are
defined and validated natively; the module surface is a thin frozen wrapper.

| export | description |
|---|---|
| `setConfig(key, value)` | Sets a runtime config key. Throws `TypeError` on an unknown key, an invalid value, or (for process-wide keys) when called from a worker isolate. |
| `getConfig(key)` | Returns the current value of a config key. Throws `TypeError` on an unknown key. Readable from any isolate. |
| `escapeException(error)` | Returns an `Error` branded to cross the next JS-to-native boundary as a native exception rather than being reported in JS (see [error-handling.md](error-handling.md#forwarding-a-throw-to-native-interopescapeexception)). An already-branded value is returned unchanged; no argument throws `TypeError`. |
| `setExternalSize(target, bytes)` | Reports `bytes` of native memory held by a native object, pointer, reference, block or function reference to the garbage collector, replacing any earlier size (`0` clears it). Throws `TypeError` for any other value, `RangeError` for a byte count outside 0–2^34. |
| `getExternalSize(target)` | The size currently charged to `target`, `0` when there is none. |
| `getWrapperLifetimeStats()` | Wrapper lifetime counters for the calling isolate (see [Wrapper lifetime counters](#wrapper-lifetime-counters)). |
| `getWrapperClassCounts()` | Live wrappers per native class for the calling isolate (see [Leak diagnostics](#leak-diagnostics)). |
| `findLeakCycles({ strict, inspect })` | JS ↔ native reference cycles keeping native objects alive (see [Leak diagnostics](#leak-diagnostics)). |
| `prepareHeapSnapshot({ strict, timeoutMs })` | Gives the next heap snapshot of the calling isolate, DevTools' included, the native graph `findLeakCycles` walks (see [Leak diagnostics](#leak-diagnostics)). |

`escapeException`, `setExternalSize` and `getExternalSize` are also members of the global `interop` (see
[The global `interop`](#the-global-interop)); the module and the global hold
the same function objects.

Config keys:

| key | values | scope | default |
|---|---|---|---|
| `releasedObjectPolicy` | `"report"` \| `"throw"` | process-wide (main-isolate writes only; read live by every isolate) | `"report"` |
| `debug` | comma-separated category list, e.g. `"esm,fetch"` | process-wide (main-isolate writes only; read live by every isolate) | the `NS_DEBUG` environment variable, or `""` |
| `wrapperLifetimeWarnings` | `true` \| `false` | process-wide (main-isolate writes only; read live by every isolate); no effect in the `"rooted"` and `"canary"` modes | the app config `"wrapperLifetime": { "warnings": … }`, or on in debug builds |
| `wrapperLifetimeMode` | `"resurrecting"` \| `"rooted"` \| `"canary"` | process-wide, read-only | the app config `"wrapperLifetime": { "mode": … }`, or `"resurrecting"` |
| `wrapperLifetimeScope` | `"extended"` \| `"all"` | process-wide, read-only | the app config `"wrapperLifetime": { "scope": … }`, or `"extended"` |
| `wrapperLifetimeAllowShadowingNativeMembers` | `true` \| `false` | process-wide, read-only | the app config `"wrapperLifetime": { "allowShadowingNativeMembers": … }`, or `false` (see [Native member guard](#native-member-guard) and [Plain canaries](#plain-canaries)) |
| `wrapperLifetimeGuardsNativeMembers` | `true` \| `false` | process-wide, read-only | `true` in debug builds under the `"rooted"` and `"canary"` modes unless `wrapperLifetimeAllowShadowingNativeMembers` is `true`, else `false` (see [Native member guard](#native-member-guard)) |

```js
const { setConfig, getConfig } = require("ns:runtime");

// Turn on module-resolution and transport tracing for a diagnostic run.
setConfig("debug", "esm,fetch");
getConfig("debug"); // "esm,fetch"

// The list replaces the whole set, so turning tracing off needs no knowledge
// of what was already on.
setConfig("debug", "");

// Make released-object access loud while hunting a lifetime bug.
setConfig("releasedObjectPolicy", "throw");
getConfig("releasedObjectPolicy"); // "throw"
```

The `TypeError` messages are part of the contract:

| condition | message |
|---|---|
| unknown key (either function) | `Unknown runtime config key: '<key>'` |
| bad `setConfig` arity or non-string key | `setConfig expects (key: string, value)` |
| bad `getConfig` arity or non-string key | `getConfig expects (key: string)` |
| process-wide key written from a worker | `'<key>' is process-wide and can only be set from the main isolate` |
| invalid `releasedObjectPolicy` value | `'releasedObjectPolicy' must be 'report' or 'throw'` |
| non-string `debug` value | `'debug' must be a comma-separated category string (<categories>), or '' to disable tracing` |
| non-boolean `wrapperLifetimeWarnings` value | `'wrapperLifetimeWarnings' must be a boolean` |
| `setConfig` of `wrapperLifetimeMode`, `wrapperLifetimeScope`, `wrapperLifetimeAllowShadowingNativeMembers` or `wrapperLifetimeGuardsNativeMembers` | `'<key>' is read-only; set "wrapperLifetime" in the app config` |

### Wrapper lifetime counters

`getWrapperLifetimeStats()` returns counters for the calling isolate, kept in
every build. Most cost an increment only on finalizer, GC-callback and error
paths or when a state object is created; `canaryInterceptedWrites` costs one
on every write to a canary, and `canaryCachedNativeWrites` one on each such
write the cache below places:

| counter | counts |
|---|---|
| `resurrections` | finalizers that kept an ObjC wrapper alive because native code still retained its object: a JS-extended class's instance, or a wrapper the runtime keeps strong while native code owns its object |
| `collected` | finalizers that released their native object |
| `releasedExplicitly` | native objects released through `__releaseNativeCounterpart` |
| `releasedAccesses` | uses of a released wrapper: as a native argument, collection element or return value, as a method receiver or `toString()` receiver, as a weak collection key in `"canary"` mode when it was released before anything keyed its object (see [Weak collections in canary mode](#weak-collections-in-canary-mode)), and reads or writes through a released pointer, reference or struct |
| `stateLostCandidates` | collected wrappers carrying JS properties whose object was still retained by something else (only while `wrapperLifetimeWarnings` is on) |
| `stateLostConfirmed` | candidates whose object was still alive a runloop turn later, once releases queued for the runtime thread ran; each class is also reported once in the log |
| `promotions` | `"rooted"` only: weak wrappers made strong because native code retained their object |
| `demotions` | `"rooted"` only: strong wrappers made weak at a major collection because native code no longer retained their object |
| `queuedReleases` | `"rooted"` and `"canary"`: collected wrappers whose native object was queued for release on the runtime's thread |
| `canaryStates` | `"canary"` only: state objects created to hold native objects' JS properties, or only to hold the key a weak collection made for the object, a plain object's included under scope `"extended"` (see [Weak collections in canary mode](#weak-collections-in-canary-mode)) |
| `canaryNativeDeaths` | `"canary"` only: state objects let go of because their native object was deallocated or, with the default death signal, because `objc_removeAssociatedObjects` released its lifecycle token while the object was still alive |
| `canaryInterceptedWrites` | `"canary"` only: writes to canaries the runtime's write handler saw. Other wrappers have no handler |
| `canaryCachedNativeWrites` | `"canary"` only: of those writes, native property writes whose setter the handler found from an earlier write of the same name through an object with the same prototype, without looking the name up along the prototype chain |

A wrapper whose native object was released keeps its JS identity. Passing it
to native code follows `releasedObjectPolicy`: under `"report"` the argument
or return value becomes `nil` (`NSNull` inside a collection) and a
`releasednativeaccess` event fires; under `"throw"` an argument throws a
`ReferenceError`. Calling a method on it always throws a `ReferenceError`;
`toString()` returns `"[released <class>]"` under `"report"` and throws under
`"throw"`. An `NSNull` element still breaks native code that expects a typed
value there (an attributes dictionary holding a released `UIColor`, say); the
event names the element so the cause can be found.

### Plain canaries

Under `"canary"` with scope `"all"`, a wrapper of a plain (not JS-extended)
native object keeps its JS properties in the object's state only: a
non-masking handler answers every read, write, `in`, `delete`, enumeration and
`Object.defineProperty` of them from the state, so a new wrapper for the object
needs no copy, while each access to such a property costs a native call.
JS-extended instances keep the mirroring handler (properties live on the
wrapper too and are copied onto a new one), because `this.onTap =
this.onTap.bind(this)` and other writes over names their prototype has must
carry over.

V8 calls a non-masking handler only for names absent from the object and its
prototype chain, so on a plain wrapper:

- an assignment or `Object.defineProperty` over an inherited data property (a
  native method, `toString`, `valueOf`, `constructor`, a member JS added to a
  prototype) creates an own property of that wrapper alone, gone once a new
  wrapper replaces it. Native code never sees such a property either way: it
  sends the message, which runs the class's implementation. In debug builds the
  assignment throws for the members the native member guard covers;
- `delete` of an inherited name deletes nothing and returns `true`;
- a property kept in the state before the prototype chain gets the same name
  (JS adds it to a native prototype, or a later wrapper of the object has a
  different prototype) is hidden by the inherited one: reads and
  `hasOwnProperty` see that one and new writes land on the wrapper, while
  `Object.keys` still lists the name;
- native property writes run the native setter with no handler involved.

A handler sees the object it is installed on, not the receiver of the access.
So an accessor property kept in the state and reached through another
receiver (a Proxy around the wrapper, `Reflect.get` or `Reflect.set` with a
receiver, `Object.create(wrapper)`) runs its getter with the wrapper itself as
`this`, and a write through such a receiver never runs its setter: through a
Proxy it fails (a `TypeError` in strict code), and on an object inheriting
from the wrapper it defines an own data property there. Data properties work
through all of them. Under `allowShadowingNativeMembers` the accessor is a
real property of the wrapper and behaves as on any object.

`allowShadowingNativeMembers` (see [Native member guard](#native-member-guard))
gives plain wrappers the mirroring handler instead.

### Weak collections in canary mode

In the `"canary"` mode a wrapper dies with its JS references while its native
object lives on, and the next wrapper for that object is a new JS object. So
the runtime replaces `WeakMap`, `WeakSet`, `WeakRef` and
`FinalizationRegistry` with subclasses that key a native object by a key that
lives exactly as long as the object, rather than by its current wrapper.
Entries and targets survive a wrapper change, and `WeakRef.prototype.deref`
returns the live wrapper, a new one, or `undefined` once the object is gone.
Every other value, a Proxy around a native object included, is its own key as
in the standard collections. What follows from that:

- They are subclasses, and it shows: `Object.getPrototypeOf(WeakMap.prototype)`
  is the standard prototype, and `WeakMap.toString()` is not native code.
- `deref` builds a wrapper when the old one died, and that wrapper holds the
  native object strongly until it dies in turn. A `WeakRef` dereferenced on
  every frame or event may keep its object from ever being released.
- A key lives in the object's state, so the first `set`, `add`, `new WeakRef`
  or `register` of an object without JS properties creates a state, counted in
  `canaryStates` and `getWrapperClassCounts()`'s `states`. Lookups never do.
- Under scope `"extended"` a plain (not JS-extended) object's wrapper is not a
  canary, but it also dies with its JS references while the object lives on.
  So the first `set`, `add`, `new WeakRef` or `register` of a plain object
  gives the object a state holding only its key, and from then on it is keyed
  by its lifetime as a canary is, release included. Nothing is attached to
  the object: the runtime holds a weak reference to it and checks it after
  each major garbage collection, so what was keyed on a plain object that
  was deallocated stays until the next major collection (its
  `FinalizationRegistry` callbacks run after that), and
  `objc_removeAssociatedObjects` does not affect it. Objects of a class that
  refuses weak references, tagged pointers and blocks stay keyed by their
  wrapper. Wrapping plain objects, calling them and their properties cost
  nothing more, and so does a major collection while no plain object is
  keyed. Each weak collection operation on a keyed plain object asks native
  code for its key (about 142 ns for a `WeakMap.prototype.get` hit instead of
  39, Release simulator build), the first keying of an object costs about
  700 ns more, once any plain object was keyed a miss on one never keyed
  costs about 124 ns instead of 106, and with 1000 keyed plain objects a
  major collection takes about 130 µs more than with the same objects
  unkeyed, for their keys and states on the heap. Limitations: as with
  canaries, a `WeakMap` value that references its plain key keeps the object
  alive while the map lives; and if native code hands a released object back
  and that wrapper dies before any weak collection operation sees it,
  `deref` keeps returning `undefined` until native code hands it back again.
- What was keyed on a native object follows the object, not a released
  wrapper of it. After `__releaseNativeCounterpart(w)`, `w` still finds the
  object's entries while JS holds it, and a wrapper native code hands back
  later finds them too. `deref` returns `undefined` until native code hands
  the object back, and a `FinalizationRegistry` callback runs only once the
  object is gone and `w` is collected. If the release deallocated the object,
  the callback runs once `w` is collected. A wrapper released before anything
  keyed its object is a plain key from then on: entries made through it don't
  reach the object, and `new WeakRef(w).deref()` returns `w`. Each weak
  collection operation that has to look such a wrapper up is a released-object
  access: it counts in `releasedAccesses` and follows `releasedObjectPolicy`
  (a `releasednativeaccess` event, then the plain-key behavior, under
  `"report"`; a `ReferenceError` under `"throw"`). A lookup that finds the
  wrapper itself as a key does not count.
- A prototype set later with `Object.setPrototypeOf` or `__proto__` is not
  state: a later wrapper has its class's prototype again.

### Native member guard

Native code never calls a JS own property of a native object: it sends the
message, which runs the class's implementation. So `view.layoutSubviews = fn`
on an instance changes what JS callers get and nothing else. In debug builds
(`RuntimeConfig.IsDebug`) under the `"rooted"` and `"canary"` modes, either
scope, such an assignment throws a `TypeError` that names the method, the
object's class, the mode and the escape hatch.

Guarded, on the prototype of every native class (and of the bindings for
protocols the metadata does not list for a class):

- native instance methods, including those of the class's protocols;
- `toString`;
- `NSArray`'s `Symbol.iterator`.

Guarded too, on the prototype level of a JS-extended class (an `extend()`
implementation object, or an `__extends` or `@NativeClass` class's prototype)
that defines them: the methods native code calls through the function the
class captured when it was built. Those are exposed methods (`exposedMethods`
in an `extend()` signature, `ObjCExposedMethods`), methods overriding a native
method or implementing a protocol's, and a `Symbol.iterator` the class
enumerates natively with. Native code calls the class's implementation, so an
instance's own property of that name is never seen by it. The accessor pair
is installed when the level is built: when `extend()` returns, and at the
class's first use (its `+initialize`) for `__extends` and `@NativeClass`.

Not guarded: `constructor`, static methods (they live on the constructor),
native properties (already accessor pairs whose setter calls native code), and
the other methods a JS-extended class defines (JS-only methods stay writable
data properties).

A guarded member is an accessor pair on its class's prototype instead of a data
property: `Object.getOwnPropertyDescriptor(UIView.prototype, "setNeedsLayout")`
has `get` and `set` (enumerable and configurable, as the data property was)
and no `value` or `writable`, and so does a JS-extended class's prototype for
the names above, e.g. `layoutSubviews` on a `UIView` subclass's prototype. The getter returns the same function every time,
so `obj.m === obj.m`, `typeof`, `in`, `.call`, `.bind` and `super.m` read as
before. The setter throws when the receiver is a native object, a released
one or a Proxy around one, and otherwise creates the own data property an
assignment would. So these still work:

- assigning on the class's prototype, `Klass.prototype.m = fn`, which replaces
  the native implementation as before; the name is a plain data property from
  then on and no longer guarded. On a JS-extended class's prototype this
  changes what JS callers get only: native code keeps calling the function the
  class captured;
- overriding on a subclass prototype (`__extends`, `extend()`,
  `@NativeClass`), and `_super.prototype.m.call(this)`;
- assigning on an object that merely inherits from a native one
  (`Object.create(obj)`).

`Object.defineProperty(obj, "m", …)` still defines an own property on a native
object: use it for a JS-only member that native code is not meant to see.
Class fields have define semantics and bypass the guard the same way.

`"wrapperLifetime": { "allowShadowingNativeMembers": true }` in the app config
turns the guard off, leaving data properties as in the `"resurrecting"` mode,
and under `"canary"` with scope `"all"` also keeps plain wrappers on the
mirroring handler, so a shadowing property on one carries over to a new
wrapper as it does on a JS-extended instance, at the cost of a handler on every
write to a plain wrapper (see [Plain canaries](#plain-canaries));
`getConfig("wrapperLifetimeAllowShadowingNativeMembers")` reads it.
`getConfig("wrapperLifetimeGuardsNativeMembers")` reads whether the guard is
on, which also accounts for the build and the mode.

Release builds never throw and keep data properties, since the accessor costs
every native method load. An instance shadow there is silently ignored by
native code, and it can be lost when the object's wrapper is collected and
rebuilt.

### Leak diagnostics

The `"rooted"` and `"canary"` wrapper lifetime modes trade resurrection's early
releases for leaks: a JS ↔ native cycle that `"resurrecting"` broke by
releasing a native object under live JS stays alive. Two tools find them.

Both live in `NativeScriptLeakProbe.framework`, which app templates embed in
debug builds only (it is in `NS_DEBUG_FRAMEWORKS`). Without it,
`getWrapperClassCounts`, `findLeakCycles` and `prepareHeapSnapshot` throw an
`Error` that names the framework, heap snapshots carry no native
objects, and the triggers below are off, `"leakProbe": true` included. To ship
it in other builds, add `NativeScriptLeakProbe.framework` to
`NS_SHIP_DEBUG_FRAMEWORKS` in the app's `build.xcconfig`.

`getWrapperClassCounts()` returns, per native class name, the live
`wrappers`, the rooted-`strong` ones and the canary `states`. It is cheap;
compare it before and after repeating a journey to find classes that grow.

`findLeakCycles(options)` takes a heap snapshot and reports the cycles. It
first runs three full collections, each followed by the releases the wrapper
lifetime modes queue for dead wrappers and by letting go of the state of
deallocated canary objects, so that neither reads as an owner; those releases
can run JS-implemented `-dealloc` methods. The snapshot carries the native
objects the runtime wraps or keeps state for, the native objects they own
(strong ivars, collection and block storage), and the runtime's cross-heap
edges: `ns:retain` (wrapper → object), `ns:owned` (object → wrapper, for a
wrapper kept strong because native code owns its object: rooted-strong, or a
wrapper no lifetime mode adopted whose handle the runtime keeps strong),
`ns:kept` (object → wrapper, for a `"resurrecting"` wrapper whose collection
is refused while native code retains its object), `ns:state` (canary object →
state), `ns:block-callback` (JS block → function) and `ns:adapter` (collection
adapter → JS object). A native object counts as owned from outside when its
retain count exceeds the retains found in that graph; everything else is
marked from the V8 roots, and cycles among what stays unmarked are reported. A
`WeakMap` value is marked only once both its key and its map are. Every heap
snapshot, DevTools' included, carries the runtime's edges while the framework
is embedded, except `ns:block-callback`: JS blocks are found only by walking
native memory, which `findLeakCycles` and `prepareHeapSnapshot` do.

`prepareHeapSnapshot({ strict, timeoutMs })` has the next heap snapshot anyone
takes of the calling isolate walked the same way, so DevTools' Memory panel
shows the native objects wrapped ones own, their sizes, the owning edges
between them, `ns:block-callback`, and as roots the native objects owned from
outside. A DevTools client sends `Runtime.evaluate` of
`require("ns:runtime").prepareHeapSnapshot()` right before
`HeapProfiler.takeHeapSnapshot`. It runs the same collections and releases as
`findLeakCycles` first, and returns `{ armed: true }` (`false` only while the
isolate shuts down). One snapshot takes the arming, or none once `timeoutMs`
(default 30000) has passed; calling again re-arms with the new options.
`findLeakCycles`' own snapshot neither takes nor clears it. V8's object ids
are kept, so DevTools can still compare snapshots.

Call both from the runtime's thread. Called from JS running on another thread
(a native callback on a background queue), they can only schedule the releases
queued for the runtime's thread, so the snapshot or report that follows can
still include objects those releases would free.

| option | effect |
|---|---|
| `strict: true` | Objects with *fewer* retains than references found (some found reference does not own: an MRC `assign` ivar, weak storage) are not treated as owned from outside, so cycles through them are reported too, with `uncertain: true` and the reasons. Every cycle the default run finds on the same heap is reported first, as that run reports it. |
| `inspect: ["Prefix", …]` | Adds `inspected`: the retain accounting, root decision and the path that reached each native object whose class name starts with a prefix. |

Each cycle has a `signature` (addresses, V8 ids, element indices and storage
offsets removed, rotated canonically) to compare runs and modes, the `path`
in the same rotation with those details kept, and its `members`. A cycle is
`uncertain`, with `reasons`, when it passes an object freed while the probe
ran or, in strict mode, an object with fewer retains than references found.

Other threads keep running while the probe walks native memory, so an object
can be freed after it was found: such objects are counted in
`changedNativeObjects` and listed in `changed`. They keep the references
found before they changed and are never treated as owned from outside.

The walk reads object ivars by their type (strong ones only), scans the
memory of objects without object ivars, and of collections and blocks, as
storage, and stops at some limits, which `cutOffs` counts: native objects 8
references from a wrapped one are not expanded (`depth`), a storage block is
read up to 64 KB and one object's storage up to 256 KB in all (`storage`),
and cycles longer than 64 hops are not reported (`cycleLength`). `truncated`
means the graph hit its 200,000-object limit.
Some layouts are read rather than scanned, once measured on objects the
probe builds before its first snapshot (`calibrated`): `CALayer`'s
unretained superlayer, and its delegate when it has no superlayer, are
skipped, and only `NSMutableArray`'s live range is read.

What it cannot see, read as owners outside the graph so that their cycles are
missed rather than misreported:

- references held without an ivar or storage pointer: manual retain/release
  bookkeeping, C++ members and associated objects. UIKit's retain of a view's
  subviews is one: where `CALayer` is read as storage (before iOS 26), the
  view's layer's delegate slot stands for it; on iOS 26 a cycle through a
  view hierarchy is missed;
- struct and pointer ivars, and Swift stored properties, of a class that also
  has an object ivar (only its object ivars are read: `CALayer` on iOS 26,
  whose sublayers are held through its C++ layer);
- objects whose `-retainCount` cannot be called without messaging the class
  (zombies, classes that forward it, the `NSTimer.alloc()` placeholder);
- objects the runtime does not retain whose class overrides `-retainCount`
  (CF-bridged classes, Swift and dispatch objects, among others; `CALayer`'s
  count is read from its ivars): another thread could free them while the
  probe calls it;
- the contents of `NSHashTable`, `NSMapTable` and `NSPointerArray`, whose
  storage may be weak: what they retain counts as owned from outside;
- a JS block whose last release started on another thread while the probe
  ran: until its disposal finishes, its function counts as a root.

Some leaks are held from a root rather than by a cycle alone, and are not
reported even when strict. Before iOS 26, UIKit's gesture environment retains
every recognizer attached to a view (in an `NSMapTable`), so a cycle through a
view's gesture recognizer and its JS state is missed: seen on iOS 18.5, while
iOS 26.3 reports it.

When the framework is embedded, in debug builds or with
`"wrapperLifetime": { "leakProbe": true }` in the app config, the main isolate
also:

- logs the classes whose live wrappers and states grew since the previous
  memory warning, on each memory warning;
- answers Darwin notifications (`xcrun simctl spawn <device> notifyutil -p <name>`;
  every process on the device with the probe on answers them) by writing a
  JSON report to the app's temporary directory and logging its
  path: `org.nativescript.wrapperLifetime.counts` (class counts after full
  collections), `org.nativescript.wrapperLifetime.findLeakCycles`,
  `org.nativescript.wrapperLifetime.findLeakCycles.strict` and
  `org.nativescript.wrapperLifetime.findLeakCycles.inspect` (inspecting the
  class-name prefixes listed one per line in `ns-wrapper-lifetime-inspect.txt`
  in the temporary directory).

Remote-module security (`security.allowRemoteModules`,
`security.remoteModuleAllowlist`) is **not** part of this surface. Those
values are read once from nativescript.config / package.json the first time
the HTTP loader gates a fetch, and they cannot be inspected or changed
through `getConfig` / `setConfig`.

#### `releasedObjectPolicy`

Controls what happens when JS touches a wrapper whose native counterpart has
already been released (a state a resurrected object can expose — see the iOS
runtime's `docs/knowledge/v8-resurrecting-finalizers.md`):

- `"report"` (default): the operation no-ops — pointer, reference and struct
  reads produce `undefined`, writes are skipped, `toString` yields a
  `<Pointer: released>`-style placeholder — and a cancelable
  `releasednativeaccess` event fires on
  `globalThis` (`event.error` carries a `ReferenceError` whose stack names the
  touch site; `event.operation` names the API surface, e.g.
  `"struct field assignment"`). Reports are deduplicated per released object.
  In debug builds the event's default action is a `console.warn`; a listener
  that handles the report suppresses it with `preventDefault()`.
- `"throw"`: the touch throws a catchable `ReferenceError` synchronously, and
  no event fires.

Under either policy, calling a method on a released Objective-C object or
reading one of its native properties throws a `ReferenceError`: there is no
value to stand in for the result. Native code that receives a released object
with no JS caller to throw to (the return value of a JS-implemented method,
an element of a collection native code is reading) gets `nil` or `NSNull` and
the event fires, under `"throw"` too.

```js
const { setConfig } = require("ns:runtime");

setConfig("releasedObjectPolicy", "report");

addEventListener("releasednativeaccess", (event) => {
  // Forwarding the report to a crash reporter counts as handling it, so
  // suppress the default console.warn.
  myCrashReporter.record(event.error, { operation: event.operation });
  event.preventDefault();
});
```

#### `debug`

Turns on the runtime's category-scoped trace logs. Categories:

| category | covers |
|---|---|
| `esm` | module resolution, compilation, linking, evaluation, registry keying |
| `fetch` | the HTTP module transport (one line per fetched URL — high volume) |
| `registry` | registry invalidation and dynamic-import cache bookkeeping |

Each write replaces the whole set, so `setConfig('debug', '')` disables
tracing and no caller needs to know what was already on. `getConfig('debug')`
returns the canonical comma-separated list of what is enabled. Unknown names
are ignored, with one warning line naming the valid ones.

The same list can be given before boot as the `NS_DEBUG` environment variable
(`NS_DEBUG=esm,fetch`), which is the only way to trace boot itself. Traces are
compiled into release builds as well: a release build that cannot be traced is
a release build that cannot be diagnosed.

*Platform note (iOS):* lines are written to the unified log under subsystem
`org.nativescript.runtime` with the category as the os_log category, so
`log stream` can filter them without matching message text.

### `ns:module`

The module-loader control surface: import-map vocabulary, registry
invalidation, and the `createRequire` family. It is pure mechanism — every
policy concern (boot orchestration, hot-update protocols, full reload, CSS
apply, worker teardown) belongs to whatever tooling drives it.

| export | description |
|---|---|
| `configureLoader(config)` | Installs loader policy for the calling isolate. Sections: `importMap` (`imports` + `scopes`), `volatilePatterns` (URL substrings re-requested on every import instead of reused from the registry; see [HTTP caching](#http-caching)), `canonicalization` (registry-keying vocabulary). Each **present** section replaces its state wholesale, an empty array included. Throws `TypeError` on any malformed input, having validated the whole config first, so a rejected call installs nothing. |
| `invalidateModules(urls)` | Evicts the given URLs (canonicalized) from the module registry, so the next import of each requests it again. While the HTTP cache is on, that request goes through it, so the server's caching headers decide whether it reaches the network; see [HTTP caching](#http-caching). Takes an array of strings; throws `TypeError` otherwise. |
| `getLoadedModuleUrls()` | The **URL-like** keys currently in the module registry, as an array of strings (used to compute full-reload eviction sets). A key qualifies when it starts with `blob:` or contains `://` — plain filesystem paths are deliberately excluded, because a reload computes its eviction set from what a server can re-serve. |
| `setHttpCacheEnabled(enabled)` | Turns the loader's HTTP cache on or off for the whole process, workers included; see [Turning the cache off and clearing it](#turning-the-cache-off-and-clearing-it). Throws `TypeError` unless `enabled` is a boolean. |
| `clearHttpCache()` | Empties the loader's HTTP cache for every origin, for the whole process and for later launches. Throws `Error` if the cache could not be removed from disk. |
| `createRequire(filenameOrURL)` | A `require` resolving against `filenameOrURL`'s directory (a trailing slash names the directory itself). Accepts an absolute path string, a `file:` URL string, or a URL object; anything else throws `TypeError`, and an `http(s)` base is refused outright because `require()` of a dev-served module is not supported — import those. ES module graphs load under Node's `require(esm)` rule: a graph containing top-level await is refused before it evaluates. |
| `createPumpingRequire(filenameOrURL, options?)` | Same argument contract and same resolution, but an ES module graph with top-level await is evaluated by driving the loop until it settles, instead of being refused. **Callable only from a task context.** See [Pumping requires](#pumping-requires). |

`ns:module` (loader policy — structured, installed ahead of traffic) is
deliberately separate from `ns:runtime` (live key-value runtime flags via
`setConfig`/`getConfig`).

Both functions validate their arguments and throw `TypeError` on anything
malformed — the behavior WebIDL gives a web API and `ERR_INVALID_ARG_TYPE`
gives a Node one. Nothing is silently skipped or filtered: a mistyped section
or a typo'd key is a caller bug, and reporting it is what keeps it from
becoming a config that quietly does nothing.

| condition | message |
|---|---|
| missing or non-object config | `configureLoader expects a config object` |
| a key other than the three sections | `configureLoader: unknown option '<key>'` |
| `volatilePatterns` not an array | `configureLoader: volatilePatterns must be an array of strings` |
| a non-string in `volatilePatterns` | `configureLoader: volatilePatterns[<index>] must be a string` |
| `canonicalization` not an object | `configureLoader: canonicalization must be an object` |
| a `canonicalization` sub-key not an array | `configureLoader: canonicalization.<key> must be an array of strings` |
| a non-string in a `canonicalization` sub-key | `configureLoader: canonicalization.<key>[<index>] must be a string` |
| `invalidateModules` argument not an array | `invalidateModules expects an array of URL strings` |
| a non-string in that array | `invalidateModules: urls[<index>] must be a string` |

`configureLoader` validates the **entire** config — every section plus the key
names — before installing any of it. A call that throws therefore leaves all
three sections exactly as they were: the atomicity the import map alone used to
have now covers the whole call, so a config that is half-right cannot land
half-applied.

"Replaces its state wholesale" is keyed on a section being **present**, not on
its contents: `volatilePatterns: []` clears the list, and an absent section is
left alone. `undefined` counts as absent, so spreading an optional section is
safe.

```js
const { configureLoader, getLoadedModuleUrls, invalidateModules } =
  require("ns:module");

configureLoader({
  importMap: {
    imports: {
      "lodash": "http://localhost:8080/vendor/lodash.mjs",
      "@scope/pkg/": "http://localhost:8080/pkg/",
    },
  },
  volatilePatterns: ["/@ns/"],
});

// Later: drop everything the server says changed, so the next import refetches.
const stale = getLoadedModuleUrls().filter((url) => url.includes("/src/"));
invalidateModules(stale);
```

`createRequire` gives a module-relative `require` from anywhere, including an
ES module that has no `__filename`:

```js
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const config = require("./config.json");
const helper = require("./helpers/format.js");
```

Every require has `require.resolve(request[, { paths }])`,
`require.resolve.paths(request)` and `require.main` (see
[`require()` resolution](#require-resolution)). `require.cache` is **absent**
rather than throwing, so a feature check works; adding it is a change to this
specification first.

Debug builds additionally carry `canonicalizeHttpUrlKey(url)`, a pure test
diagnostic that takes a string and throws
`canonicalizeHttpUrlKey expects a URL string` otherwise, and
`remoteUrlMatchesAllowlist(url, entries)`, which returns whether a release
build with `allowRemoteModules` on would fetch `url` under a
`security.remoteModuleAllowlist` of `entries` (`true` for `[]`) and throws
`remoteUrlMatchesAllowlist expects a URL string and an array of strings`
otherwise. They also carry `httpFetchDiagnostics(url)`, which returns how the
loader would fetch `url` (`{ transport, hostClass, concurrency }`) and throws
`httpFetchDiagnostics expects a URL string` otherwise, and
`streamedCompileStats()`, which returns the process's background module
compile counters (`{ finalized, discarded, fellBack, running, teardownWaits }`).
Release builds omit all four. Missing members are simply absent — never
present-but-throwing — so feature checks work. The module is registered in
every build: the security boundary for remote module loading sits at the
network layer (`security.allowRemoteModules` in nativescript.config, enforced
by the HTTP loader), not at the module registry and not at `ns:runtime`.

A `security.remoteModuleAllowlist` array with at least one item is in force:
a URL is fetched only when an entry matches it as a prefix ending at `/`, `?`,
`#` or the end of the URL. When the key is absent, not an array, or an empty
array, every URL is allowed. An item that is not a string, is empty, or is not
valid Unicode matches nothing but still keeps the list in force.

#### Import maps and scopes

`importMap` takes the WHATWG shape:

```js
const { configureLoader } = require("ns:module");

configureLoader({
  importMap: {
    imports: {
      "lodash": "http://host/vendor/lodash.mjs",
      "@scope/pkg/": "http://host/pkg/",
    },
    scopes: {
      "http://host/legacy/": { "lodash": "http://host/vendor/lodash-3.mjs" },
    },
  },
});
```

Within any one section, a specifier matches exactly first, then against the
longest trailing-slash key, whose remainder is appended to the target. A key
ending in `/` must have a target ending in `/`.

A **scope key is matched as a plain prefix of the importing module's canonical
registry key** — an absolute `http(s)` URL for a served module, or a canonical
absolute path for a file on disk, without the query a file module may have been
imported with. That key is this runtime's analogue of the
web's resolved referrer URL, which is what scope prefixes match in a browser.
An `http(s)` scope key is spelled the way registry keys are (see
[Registry canonicalization](#registry-canonicalization)) when the map is
installed, ending in `/` exactly when it is written so. End a scope key with
`/` to keep it on a directory boundary. Resolution
consults the most specific matching scope first (longest prefix wins), then
progressively less specific ones, then `imports` — so a scope can override a
global mapping for one subtree and fall through to it everywhere else. The
synchronous resolver, the graph walk, and `import()` all resolve through the
same cascade. The map rewrites only the specifiers a module imports, never the
importing module's own URL.

The whole map is parsed and validated before any of it is installed: a
rejected map throws a `TypeError` out of `configureLoader` and the previously
installed map keeps resolving, so a typo in an update cannot empty a live
session's vocabulary. Every message is prefixed `configureLoader: `.

| condition | message (after the `configureLoader: ` prefix) |
|---|---|
| `importMap` is neither an object nor a non-empty string | `importMap must be an object or a JSON string` |
| empty JSON | `an import map must be a non-empty JSON object` |
| unparseable JSON | `an import map must be valid JSON: <detail>` |
| JSON that is not an object | `an import map must be a JSON object` |
| any import-map section other than `imports`/`scopes` | `unsupported import-map section '<name>'; only "imports" and "scopes" are supported` |
| `imports` is not an object | `the "imports" section must be an object` |
| `scopes` is not an object | `the "scopes" section must be an object` |
| non-string scope key | `scopes: every scope key must be a string` |
| empty scope key | `scopes: a scope key must not be empty` |
| a scope's value is not an object | `scopes: the map for scope '<scope>' must be an object` |

Inside either section — labelled `imports` or `scope '<scope>'`:

| condition | message |
|---|---|
| non-string specifier key | `<section>: every key must be a string` |
| empty specifier key | `<section>: a specifier key must not be empty` |
| non-string target | `<section>: the target for '<specifier>' must be a string` |
| empty target | `<section>: the target for '<specifier>' must not be empty` |
| target containing U+0000 | `<section>: the target for '<specifier>' must not contain U+0000` |
| trailing-slash key, non-trailing-slash target | `<section>: the target for '<specifier>' must end with '/' because the specifier key does` |

#### Registry canonicalization

The registry keys modules by a canonical URL. Before the vocabulary applies,
an absolute http(s) URL is spelled by the WHATWG URL parser with its authority
as written, whichever way it arrives — a specifier from any importer, an
import-map target, or `invalidateModules` — so `HTTP://host/a/../x.js` and
`http:/host/x.js` key as `http://host/x.js`. The mechanism — fragment strip,
cache-buster param drop, param sort — is the runtime's; the *vocabulary* is
server policy, supplied here:

| key | meaning |
|---|---|
| `stripParams` | query param names that are pure cache busters and are dropped for dev endpoints (e.g. `t`, `v`, `import`) |
| `forPathPrefixes` | path prefixes (starts-with) identifying the dev endpoints whose query may be normalized (e.g. `/ns/`, `/@id/`) |
| `preserveQueryFor` | path substrings whose query **is** the module identity and must be preserved verbatim (e.g. `/@ng/component`) |

```js
const { configureLoader } = require("ns:module");

configureLoader({
  canonicalization: {
    stripParams: ["t", "v", "import"],
    forPathPrefixes: ["/ns/", "/@id/"],
    preserveQueryFor: ["/@ng/component"],
  },
});
```

The three are not independent: **`preserveQueryFor` is consulted first**, and a
path matching it returns with its query intact, so `forPathPrefixes` and
`stripParams` never see it. A path that survives that check is normalized only
when it also matches `forPathPrefixes`; anything else keeps its query
unchanged. Ordering it the other way would let a cache-buster name listed in
`stripParams` erase a query that *is* the module's identity.

Presence of the `canonicalization` object marks the vocabulary as configured
and replaces the built-in fallback entirely; empty arrays are honored as
explicit policy, exactly as for `volatilePatterns`.

#### Reconfiguration and workers

The loader vocabulary is **per-isolate**: `configureLoader` writes the isolate
that calls it and nothing is shared between isolates, so no lock guards it.

A worker receives a **copy** of its parent's vocabulary, captured on the
parent's thread while the worker spawns and installed on the worker's isolate
before it loads its first module. That copy is a snapshot: reconfiguring the
parent afterwards leaves running workers on the vocabulary they started with.

Normatively: **tooling that reconfigures loader vocabulary must restart
workers for the change to reach them.** A worker started after the
`configureLoader` call resolves through the new vocabulary; a live worker
never observes a later reconfiguration.

### `ns:worker_threads`

The runtime's own `Worker`, reachable by specifier; the `node:worker_threads`
shim adapts it. **Experimental, iOS-only** until the Android runtime ships it.

| export | description |
|---|---|
| `Worker` | The runtime's `Worker` constructor: the very function the global of that name was created with, so `require("ns:worker_threads").Worker === globalThis.Worker` unless the app has reassigned the global. Its constructor options — `ios.priority` and Node's `resourceLimits` — are described in [worker-threads.md](worker-threads.md#worker-options). |

```js
import { Worker } from "ns:worker_threads";

const worker = new Worker("./heavy.js", {
  ios: { priority: "utility" },
  resourceLimits: { maxOldGenerationSizeMb: 64 },
});
```

The module exists so that typed code can name the runtime's constructor and
its options without depending on what `globalThis.Worker` resolves to in the
program's type environment. `types/ns-worker-threads.d.ts` declares the module and,
at script level, merges the two options into the global `WorkerOptions` and
declares the global `Worker` the way `@types/node` declares its own globals:
a program with a DOM lib keeps the lib's declaration, so
`new Worker(path, { ios })` type-checks either way without a conflicting
redeclaration.

### `ns:url`

The runtime's own `URL` and `URLSearchParams`, reachable by specifier, and the
converters between `file:` URLs and paths. The surface is the same as
`node:url`'s, which is a re-export shim over this module. **Experimental,
iOS-only** until the Android runtime ships it.

| export | description |
|---|---|
| `URL` | The runtime's `URL` constructor: the very function the global of that name was created with, so `require("ns:url").URL === globalThis.URL` unless the app has reassigned the global. |
| `URLSearchParams` | The runtime's `URLSearchParams` constructor, with the same identity guarantee. |
| `fileURLToPath(url)` | Converts a `file:` or `app:` URL — a string or a URL-like object with a string `href` — to a path. |
| `pathToFileURL(path)` | Converts an absolute path to a `file:` URL, returned as an instance of this module's `URL`. |

`URLPattern` remains a global only for now; it has no `node:url` counterpart,
and nothing in the module needs it.

The converters parse through `URL`, so `file://localhost/x` is accepted (the
URL spec folds a `localhost` authority to none) while any other host throws,
and the query and fragment are never part of the path. `fileURLToPath`
rejects any other scheme and rejects `%2F` in the path rather than
decoding a separator into it. An `app:` URL (`app:///<path below the app
root>`, the runtime's name for an app file, also taken by `import`,
`require` and `new Worker`) converts to the file's real path in every origin
mode, so the result works with file APIs; Node accepts only `file:`. A
`file:` URL in the runtime's own spelling of an app file (the `/app` virtual
root, so iOS's default `import.meta.url`) gives the real path the same way,
and every result is the canonical path `require.resolve` gives. Its host
must be empty or `localhost` too: `app://images/x.png` names no file, where
`app:///images/x.png` does. A trailing `/` is kept, as for `file:`. `pathToFileURL` requires an **absolute** path:
Node resolves a relative one against the process working directory, and there
is no such thing here.

```js
import { URL, fileURLToPath, pathToFileURL } from "ns:url";

fileURLToPath("file:///data/src/main.js"); // "/data/src/main.js"
fileURLToPath("file://localhost/data/a.js"); // "/data/a.js"
fileURLToPath("file:///data/a.js?v=2#frag"); // "/data/a.js"
fileURLToPath("app:///images/logo.png"); // "<app root>/images/logo.png"
fileURLToPath("file:///app/images/logo.png"); // the same file

pathToFileURL("/app/my file.js").href; // "file:///app/my%20file.js"
new URL("./b.js", pathToFileURL("/app/a.js")).pathname; // "/app/b.js"
```

The converters' `TypeError` messages are Node's:

| condition | message |
|---|---|
| argument is neither a string nor a URL-like object, or is unparseable | `The "path" argument must be of type string or an instance of URL.` |
| a scheme other than `file:` and `app:` | `The URL must be of scheme file` |
| an `app:` URL with an opaque path (`app:x.png`) | `File URL path must be absolute` |
| a host other than `localhost` or empty | `File URL host must be "localhost" or empty` |
| `%2F` in the path | `File URL path must not include encoded / characters` |
| `pathToFileURL` given a non-string | `The "path" argument must be of type string.` |
| `pathToFileURL` given a relative path | `The "path" argument must be an absolute path.` |

The module exists so that typed code can name the runtime's URL classes
without depending on what `globalThis.URL` resolves to in the program's type
environment. `types/ns-url.d.ts` declares the module and, at script level,
declares the global `URL` and `URLSearchParams` the way `@types/node` declares
its own globals: a program with a DOM lib keeps the lib's declarations, and a
program without one gets the module's constructors as the globals.

### `ns:interop`

Native memory and C values — the part of interop that is not tied to one
platform's object model.

Every runtime provides `ns:interop`, exporting the members it supports. The
table below is the iOS set. The Android runtime exports none of them today
(its Java helpers are in `ns:interop/android`).

| export | description |
|---|---|
| `Pointer` | The `void*` wrapper constructor. `new Pointer(address)` takes a number or a BigInt; pointers are interned per address. |
| `Reference` | A typed slot in native memory: `new Reference(value)`, `new Reference(type, value)`, or `new Reference(type, pointer)` for a view of existing memory. |
| `FunctionReference` | Wraps a JS function so it can be passed as a C function pointer. |
| `sizeof(type)` | Size in bytes of a type, or of the native value behind an instance. |
| `alloc(size)` | Zeroed memory, returned as a pointer that frees it when collected. |
| `free(pointer)` | Frees memory a pointer does not own. |
| `handleof(instance)` | A `Pointer` to the native counterpart of a wrapper, struct, reference, block, function or ArrayBuffer view. |
| `stringFromCString(pointer[, length])` | Decodes UTF-8 from a C string. |
| `types` | Frozen object of the C primitive types: `void`, `bool`, `int8`, `uint8`, `int16`, `uint16`, `int32`, `uint32`, `int64`, `uint64`, `ulong`, `slong`, `float`, `double`. |
| `NativeClass` | Marks a class that extends a native class, and passes it options. See [Native classes](#native-classes). |
| `initializer` | `{ args, native }`: the symbols keying the runtime's entries in a native class's constructor options. See [Native classes](#native-classes). |

```js
import { Reference, alloc, sizeof, types } from "ns:interop";

const buffer = alloc(sizeof(types.int32));
const slot = new Reference(types.int32, buffer);
slot.value = 42;
```

#### Native classes

An ES class extending a native class (`class MyView extends UIView {}`) is
registered with the native runtime on its first use: construction,
allocation, a static call, or being handed to native code. Its constructor
runs for every instance, including the ones native code creates, and takes
one options object (NativeScript/rfcs#56):

- `[initializer.args]` picks the native initializer by its tokens, e.g.
  `{ frame }` for `initWithFrame:`. Without it, `new` runs the plain `init`.
  When native code started the construction, the runtime sets it to the
  tokens of the initializer it called (an empty object for `init`), and
  options passed on without other tokens run that initializer. An object
  native code created already initialized gets none and runs no initializer.
- `[initializer.native]` is present when native code started the
  construction. It holds a frozen object: `args`, the native call's
  arguments, plus the platform's name for the call (on iOS `selector`, the
  initializer's selector, `null` when the object reached JS already
  initialized). The class's own options are absent then.

```ts
import { NativeClass, initializer, type Args } from "ns:interop";

@NativeClass
class Cell extends UITableViewCell {
  owner?: Owner;
  constructor(options: Args<{ owner: Owner }>) {
    super(options);
    if (!options[initializer.native]) {
      this.owner = options.owner;
    }
  }
}
```

`Args<T, I>` types that parameter: `T` is the class's own options and `I` the
initializer tokens its callers may pass. Without `I` they may pass none, and
the options still go on to the base constructor. A class whose callers choose
the initializer, or that reads the tokens the runtime fills in when native
code created the object, declares the base's: `Args<{ owner: Owner },
UITableViewCell.Initializers>`. The `[initializer.native]` check narrows
`Args` only under `strictNullChecks`; without it, check for one of the class's
own keys (`"owner" in options`).

Without `[initializer.args]`, `super(options)` throws when the string keys of
`options` are exactly the tokens of one of the base's initializers (`{ frame }`
on a `UIView` subclass), rather than run `init` with them ignored. A class
whose own options would match passes `super` an object without them once
`[initializer.native]` is ruled out: `const { frame, ...rest } = options;
super(rest);`.

While native code constructs an instance, the first construction of that class
to reach `super()` without native code's options takes native code's instance,
so a constructor that creates another instance of its own class does so after
`super()`.

Private fields and methods (`#name`) are not supported under the `"canary"`
wrapper lifetime mode. There an instance's wrapper can be collected while
native code keeps the object, and the next wrapper is a new JS object that
receives the old one's JS properties (see [Plain canaries](#plain-canaries)).
Private names cannot be carried over, so on the new wrapper they are missing
and using them throws a `TypeError`. Keep such state in ordinary properties,
or in a `WeakMap` keyed by the instance, which canary mode keys by the native
object's lifetime (see [Weak collections in canary mode](#weak-collections-in-canary-mode)).

`NativeClass` works as a standard or legacy (`experimentalDecorators`)
decorator and as a plain call (`NativeClass(class extends NSObject {})`),
bare or with options (`@NativeClass({ ... })`). Every native subclass must
carry it, each level of a hierarchy included, so the class is known when it is
defined: tooling (such as Android's static binding generator) finds native
subclasses by it. The runtime still registers an undecorated subclass, and
warns once naming it. Its typings reject a decorated class whose constructor
cannot be called with the runtime's options object alone (a required second
parameter, or, under `strictFunctionTypes`, a first one of another type),
though not a class that declares no constructor and so keeps its base's. They also reject a class
missing a member its platform options require, or implementing it with other
types: on iOS, each method `ios.exposedMethods` declares, typed from its
`returns` and `params`, as the values the bridge converts. An `interop.types`
entry stands for its value type. A class or protocol stands for its instances
or `null`, except that NSString objects reach JS as strings, NSNumber (but
NSDecimalNumber) as numbers or booleans and NSDate as `Date`: a parameter of
those classes takes the JS value, and an `NSObject` parameter any of them. An
object return may also be a string where an NSString fits. Options typed as a
union require the methods of every branch. Each platform's typings add the
members they require to `NativeClassMembers<O>`.

| option | description |
|---|---|
| `name` | The native class name: the Objective-C class name on iOS, the Java fully qualified class name on Android, where it takes over from `@JavaProxy`. Set it when native code looks the class up by name (storyboards, `NSClassFromString`, manifest entries) or when the build minifies class names. Without it the runtime derives a name from the JS class name. On iOS either name can be registered with a suffix: a name already taken gets a numeric one (`MyView1`), and a class defined in a worker gets the worker's (`MyView_2`). Lookup by the unsuffixed name does not find such a class. |
| `eager` | Registers the class when it is defined rather than on first use, for classes native code only finds by name (storyboards, `NSClassFromString`). A class that extends no native class throws a `TypeError`. On iOS a worker ignores it: its class names are suffixed, so it registers on first use. |
| `id` | Reserved for tooling; see below. |
| `ios` | `{ protocols, exposedMethods }`: the protocols the class adopts, and methods to expose to Objective-C with explicit types. An exposed method's `params` gives at least one type per colon in its selector, and at most 255 types. iOS-only: other runtimes ignore the key. |

Platform options go under their platform's key, so one decorator call can
serve every platform; each runtime's typings declare its own key (Android's
is `android: { interfaces }`). `protocols` or `exposedMethods` at the top level throw
a `TypeError` naming the `ios` key.

`ios.protocols` and `ios.exposedMethods` replace the `ObjCProtocols` and
`ObjCExposedMethods` statics, which ES classes still read but which are
deprecated. A class that declares one of them, in its body or through the legacy
`@ObjCClass` and `@ObjCMethod` decorators, gets a warning when it registers.
When it also sets the matching option, the option wins and the static is
ignored. A subclass inherits what its ES bases declare either way. The statics
are read when the class registers, so a class that reaches native code in a
static block registers without the statics defined after that block; the
options do not have this problem.

`id` is a stable identity for the class's definition site, meant to be
assigned by build tooling rather than written by hand, e.g.
`"<module path>#<ClassName>"`: unique per definition and the same across
rebuilds and reloads of the same source. The runtime checks that it is a
string and does nothing else with it yet. It is reserved for letting the
runtime recognize a class it already registered, across isolates and hot
reloads, and reuse that native class instead of registering a new one. It is
a hint: a runtime may ignore it, and a class without one keeps working.

`types/ns-interop.d.ts` also declares the type-only names `Type<T>`,
`StructType<T>`, `Unmanaged<T>`, `AdoptedPointer`, `Args<T, I>`,
`NativeInit`, `NativeBornOptions`, `NativeClassOptions`,
`NativeClassMembers<O>` and `NativeClassInstance<O>`, so declarations can
write `import type * as interop from "ns:interop"` and keep referring to
`interop.Pointer` or `interop.Reference<T>`.

### `ns:interop/ios`

The Apple-only interop helpers and the Objective-C types. **iOS-only**: the
module exists only on the Apple runtimes. `ns:interop/visionos`,
`ns:interop/tvos` and `ns:interop/macos` are aliases resolving to the very same
module — one exports object for `require()`, one module and namespace object for
`import` — so code can name the platform it targets without the runtime keeping
four copies.

| export | description |
|---|---|
| `adopt(pointer)` | Makes `pointer` own its memory, freeing it when collected; returns `pointer`. |
| `bufferFromData(data)` | An `ArrayBuffer` over an `NSData`'s bytes, without copying; the buffer keeps the data alive. |
| `loadFramework(name)` | Loads a framework and returns whether it is loaded. See below. |
| `types` | Frozen object of the Objective-C types: `id`, `class`, `selector`, `protocol`, `unichar`, `noop`. |

Using a framework's class, function or constant loads the framework, so most
code never needs `loadFramework`. It is for loading one ahead of its first use,
or for native code that looks its classes up by name:

```js
import { loadFramework } from "ns:interop/ios";

if (loadFramework("PencilKit")) {
  // NSClassFromString("PKCanvasView") finds the class from here on.
}
```

- `name` has no path or extension. Anything but a non-empty string without `/`
  or NUL throws a `TypeError`.
- The framework can be the system's or one embedded in the app, and does not
  have to be in the app's metadata. A static framework, which is part of the
  app's executable, counts as loaded.
- The result is `false` when this device or OS version has no such framework.
- Loading is synchronous, and a framework stays loaded.
- It is not a member of the global `interop`.

`types/ns-interop-ios.d.ts` also adds the `ios` key to `ns:interop`'s
`NativeClassOptions`, so a program sees only the platform options of the
typings it includes.

`types/ns-interop-ios.d.ts` types `bufferFromData`'s argument as the global
`NSData` without requiring `@nativescript/types-ios`: it declares an empty
global `interface NSData`, which merges into that package's class when it is
in the program and accepts any object otherwise.

### The global `interop`

The global `interop` is a compatibility layer over the three modules above,
kept so existing code keeps working:

- Every member is the module's own object:
  `interop.Pointer === require("ns:interop").Pointer`,
  `interop.adopt === require("ns:interop/ios").adopt`,
  `interop.escapeException === require("ns:runtime").escapeException`,
  `interop.initializer === require("ns:interop").initializer`.
- `interop.types` is one object merging both modules' types, so each of its
  twenty members is the module's own type object
  (`interop.types.int32 === require("ns:interop").types.int32`,
  `interop.types.id === require("ns:interop/ios").types.id`).
- Unlike the modules it is **not frozen**, and neither is `interop.types`;
  it remains an ordinary, enumerable, writable property of the global.
- It carries no member the modules lack. The reverse does not hold: members
  added to the modules later, such as `loadFramework`, are not on it.

The global `NativeClass` is likewise `require("ns:interop").NativeClass`.

New code should import from the modules.

*Platform note (iOS):* the global is materialized on its first read, which is
also what first builds the three modules in a realm that has not required
them.

### `ns:native`

Native APIs as modules (RFC rfcs#58). **Experimental.**

`ns:native` is the base module, with three exports:

| export | description |
|---|---|
| `namespace(specifier)` | The namespace object for `ns:native/<platform>/<namespace>`. |
| `resolve(specifier)` | The value of `ns:native/<platform>/<namespace>/<Name>`; throws an `Error` naming why when the namespace doesn't export it. |
| `tryResolve(specifier)` | The same value, or `undefined` when it is absent. |

```js
const { namespace, resolve, tryResolve } = require("ns:native");

const UIKit = namespace("ns:native/ios/UIKit");
const view = UIKit.UIView.new();

const Effect = tryResolve("ns:native/ios/UIKit/UIGlassEffect"); // undefined on older systems
```

#### Specifiers

```
ns:native/<platform>/<namespace>          a namespace
ns:native/<platform>/<namespace>/<Name>   a single symbol (resolve() and tryResolve() only)
ns:native/shared/<library>                a cross-platform library, against this platform's metadata
```

- On iOS a namespace is a clang module (`Foundation`, `UIKit`, the app's own
  modules). `ios`, `visionos`, `tvos` and `macos` all name the running target's
  metadata, so `ns:native/visionos/UIKit` is the same namespace object as
  `ns:native/ios/UIKit`.
- Any other platform segment (`android`, `windows`, ...) is well formed: its
  namespace exists, and every name in it is absent.
- `ns:native/<platform>` alone, an empty segment, or a symbol specifier passed
  to `namespace()` or imported is an error: a `TypeError` from the functions,
  an `Error` from `require()` and `import`.

#### Namespace objects

A namespace object is a lazy, read-only view over the runtime's binding cache:

- One object per namespace and realm. `namespace()`, `require()` of the
  namespace specifier, and the namespace module's `default` export are all the
  same object.
- A member is the very value the global of that name holds:
  `namespace("ns:native/ios/UIKit").UIView === UIView`, and
  `resolve("ns:native/ios/UIKit/UIView") === UIView`. Classes, protocols, C
  functions, structs and enums are bound on first read and kept as
  non-enumerable, read-only, non-configurable own properties; a native
  variable (`extern` constant) is read again on every access, as the global
  is.
- Static inline C functions (`CGRectMake`, `NSMakeRange`, `UIEdgeInsetsMake`,
  ...) have no symbol, so the runtime is built with a compiled copy of each.
  Only those of CoreFoundation, CoreGraphics, Foundation and UIKit are
  included; static inline functions of other modules are left out of the
  metadata.
- A C function always gets the arguments it declares: a missing one is passed
  as `undefined` (zero, `nil` or a zeroed struct), and extra ones are
  dropped.
- A namespace exports what its module declares plus everything the modules
  it re-exports declare, transitively, as clang and Swift see it:
  `ns:native/ios/UIKit` exports `NSString` (UIKit re-exports Foundation) and
  `ns:native/ios/CoreLocation` exports `CLLocation` (declared in the private
  `_LocationEssentials`, which CoreLocation re-exports), while
  `ns:native/ios/Foundation` does not export `UIView`. When several of those
  modules declare the same name, the namespace's own module wins.
- A name the namespace doesn't export, one absent from the running app's
  metadata, and one whose native symbol or class the process lacks all read
  as `undefined`. So does every name of a namespace the metadata has no module
  for, and of another platform's namespace.
- `in` and `hasOwnProperty` report `true` exactly for native names that read
  as a value. The object enumerates nothing: `Object.keys()` lists no members,
  touched or not.
- Its prototype is `Object.prototype`, which can't be replaced. Names it
  inherits from there (`toString`, `hasOwnProperty`) read as those functions
  and are `in` the object, but are not own properties.
- Assigning, defining or deleting a member, touched or not, and assigning or
  defining an index, fails (a `TypeError` in strict code).
  `Object.freeze()` and `Object.preventExtensions()` throw a `TypeError`: the
  object stays extensible so members can bind on first read.

#### As modules

`import UIKit from "ns:native/ios/UIKit"` and `await import(...)` load a
module whose only export is `default`, the namespace object. Named imports
from a namespace (`import { UIView } from "ns:native/ios/UIKit"`) are the
bundler's to lower to `namespace()` reads; the runtime module has no named
exports, so unlowered code fails to link.

`types/ns-native.d.ts` declares `ns:native` with an empty `NativeModules`
interface; generated declarations add one entry per namespace, which types
`namespace()`, `resolve()` and `tryResolve()` for literal specifiers. Those
functions type `visionos`, `tvos` and `macos` specifiers as their `ios` entry; the
generated `ns:native/ios/<Module>` declarations have no alias modules.

*Platform note (iOS):* the generator records each module's re-exports in the
metadata. With metadata from an earlier generator, which has no such record,
a namespace whose module the metadata knows exports every name, as the global
object does. A class the metadata lists but the process lacks reads as
`undefined` here, where the global holds a constructor whose `new` throws.

*Platform note (Android):* a namespace is a JVM package, Java and Kotlin
declarations alike, and exports the classes and interfaces it declares
directly: never a subpackage, and never a name containing `$`. A nested type
is `Outer.Inner` in `resolve()`, as many levels deep as it nests. A Kotlin
companion is the nested name it has in Kotlin source:
`resolve(".../KotlinClassWithCompanion.Companion")` is the companion object,
as `KotlinClassWithCompanion.Companion` is. Only types in the static metadata
resolve, as for the global package objects; a type the device lacks (one from
a later API level) reads as `undefined` here, where the global's package
property throws. Android metadata describes JVM types only, so every name of
an `ns:native/shared/<library>` namespace is absent.

*Platform note:* `namespace()` and `resolve()` share the lazy binding cache
with the global objects, so whichever path reaches an entry first creates its
value, along with the extras the global path installs (on Android, an
interface's `Symbol.hasInstance` and `org.json.JSONObject.from`). The
namespace modules are not registry rows: the module resolver serves any
`ns:native/` specifier from that one family, so they are not listed among the
rows below.

### `ns:inspector`

Inspector protocol domains served from JavaScript to every connected client
(DevTools windows, CDP scripts), by any number of independent parties: the
app, `@nativescript/core`, plugins. **Experimental, iOS-only** until the
Android runtime ships it.

| export | description |
|---|---|
| `provide(domain, options?)` | Serves `domain`: the runtime answers its `enable` and `disable`. Counted, not exclusive. `options.alwaysEnabled` is for domains with no `enable` command. |
| `handle(method, handler, options?)` | Adds `handler(params, session, next)` to the chain of `method` (`"Network.getResponseBody"`). `options.order` is `"pre"` or `"post"`. |
| `on(event, domain, listener)` | `"enable"`: `listener(session, params)` once a client has `domain` enabled. `"disable"`: `listener(session)` once it no longer has. |
| `on("close", listener)` | `listener(session)` once a client this module handed out leaves. |
| `emit(method, params?)` | Sends an event (`"Network.requestWillBeSent"`) to every client that has its domain enabled. `params` may be a function of the session. |
| `isEnabled(domain, session?)` | Whether any client, or `session`, has `domain` enabled. |
| `sessions(domain?)` | The connected clients, or those that have `domain` enabled. |
| `subtype(prototype, "node", options?)` | Makes the frontend treat objects with `prototype` on their chain as DOM nodes. `options.describe(value)` gives their `name#id.class` label. |
| `ProtocolError` | `new ProtocolError(code, message)`: thrown or rejected by a handler to answer with that protocol error code. |
| `monotonicTime()` | Seconds on the monotonic clock trace events use, sub-millisecond (`Network.MonotonicTime`). |
| `wallTime()` | Seconds since the epoch, fractional (`Network.TimeSinceEpoch`). |
| `captureStackTrace()` | The caller's stack as a `Runtime.StackTrace` (`Network.Initiator.stack`). |

`provide`, `handle`, `on` and `subtype` return a frozen `{ dispose() }` that is also
`[Symbol.dispose]`, so `using` and `DisposableStack` group them. Disposing
twice does nothing.

They throw a `TypeError` for a malformed name, function or option, and an
`Error` for a domain V8 or the runtime implements (`Runtime`, `Debugger`,
`Profiler`, `HeapProfiler`, `Console`, `Schema`, `Target`, `IO`, `Tracing`).
`handle` also throws an `Error` for `enable`, `disable` and
`Network.loadNetworkResource`, which the runtime answers itself.

```js
import { emit, handle, on, provide } from "ns:inspector";

provide("Network");
on("enable", "Network", (session) => {
  // replay state to a client that enabled the domain
});
handle("Network.getResponseBody", ({ requestId }, session, next) =>
  bodies.has(requestId) ? { body: bodies.get(requestId), base64Encoded: false } : next());
handle("Network.setCacheDisabled", ({ cacheDisabled }, session, next) => {
  client.setCacheEnabled(!cacheDisabled);
  return next();
}, { order: "pre" });

emit("Network.requestWillBeSent", params);
```

Rules:

- **The runtime keeps which client enabled which domain**, from the first
  `enable` it sends, whether or not anything provides the domain yet.
- **A provided domain's `enable` and `disable` are answered by the
  runtime**, with `{}`; handlers never receive them. A client has the domain
  enabled while it is provided and the client's last `enable` was not
  followed by a `disable`. An unprovided domain's `enable` and `disable` go
  on to a `__registerDomainDispatcher` handler of the domain, or to V8, which
  answers that it does not know them; an `enable` that handler refuses does
  not count once the domain is provided.
- **`on("enable")` runs when a client comes to have a domain enabled**: on
  its `enable`, with that command's params; when the domain becomes
  provided, and when the listener is added, with `undefined` params for each
  client that already has it. A repeated `enable` runs nothing. Listeners
  are synchronous: what they emit synchronously precedes the reply to
  `enable`, and a promise they return is ignored.
- **`on("disable")` runs when a client stops having it enabled**: on its
  `disable`, when it leaves (with `session.closed` already true), and for
  every enabled client when the last provider disposes, even if a listener
  provides the domain again meanwhile; the new provider then runs
  `on("enable")` for them afresh.
- **An `alwaysEnabled` domain** counts every connected client as enabled.
  Its `enable` and `disable` are acknowledged with `{}` and run no listener.
  The providers of a domain must agree on `alwaysEnabled`; `provide` throws
  for one that does not.
- **`emit` reaches only clients that have the domain enabled**, which none
  has while nothing provides it. A function as `params` is called once per
  client and its result sent to that client, or nothing if it returns
  `undefined`; that is how events carry remote objects. Params must be an
  object: anything else is a `TypeError`.
- **A command runs through its chain**: the `pre` handlers, the others, then
  the `post` handlers, each group in the order the handlers were added.
  `next()` runs the rest of the chain and returns what it returned, as is
  (a value, a promise, or `undefined`). It takes no arguments and may be
  called once.
- **What answers a command:** the value a handler returns, or what a
  returned promise resolves to; `undefined` answers `{}`. A throw or
  rejection answers with an error whose code is the `ProtocolError`'s, or
  -32000. A reply never reaches another client, and one for a client that
  left is dropped.
- **`next()` from the last handler passes the command on to the runtime**:
  to the domain's `__registerDomainDispatcher` handler, the runtime's own
  answer (as for `Network.setCacheDisabled`), or V8's "wasn't found".
  Exactly one answer goes out: a handler that passed the command on and also
  returns a value, or answers and then passes it on, has the extra one
  logged and dropped. A method with no handler goes straight to the runtime.
- **Commands run while the app is paused.** A command that must work at a
  breakpoint answers, or passes on, synchronously: promise callbacks, the
  handler's own included, run only after the resume.
- **Per client, messages go out in the order they are sent.** Events a
  handler emits precede its reply.
- **The `session` argument** stands for one client for as long as it is
  connected, and is the same object every time: `closed`, `emit(method,
  params)`, and `wrapObject(value, { objectGroup?, generatePreview? })`,
  `unwrapObject(objectId)`, `releaseObjectGroup(objectGroup)` and
  `addInspectedObject(get)` for remote objects. An object id belongs to the
  client it was made for. `addInspectedObject` makes the getter's value `$0`
  in that client's console. Once the client has left, `emit` does nothing
  and the object methods throw.
- **`on("close")`** runs once for every client this module handed out, as a
  listener, handler or `emit` params function argument or from
  `sessions()`, when it leaves, after its `on("disable")` listeners. Cleanup that must happen belongs there.
- **The runtime sees some commands first.** It answers
  `Network.loadNetworkResource`, `IO.*`, `Tracing.*` and `Target.*` itself,
  and they reach no handler. It applies `Network.setCacheDisabled` and
  `Network.clearBrowserCache` before the chain runs.
- **`subtype` sets `Runtime.RemoteObject.subtype`**, which V8 asks the
  runtime for while it builds every remote object: console arguments,
  evaluation results, preview properties, scope variables. An object has the
  subtype when a registered prototype is on its prototype chain, or on its
  target's for a Proxy. As in Chrome, a class's prototype is not a node: an
  object that is its own `constructor`'s `prototype` never has the subtype.
  The runtime matches natively, reading property descriptors only, so no
  getter, JS function or Proxy trap runs. The registration nearest the
  object on its chain wins, and the newest one on the same prototype.
- **A node's description comes from `describe(value)`**, called with the
  Proxy's target for a Proxy, inside a try/catch and without running
  microtasks. As in Chrome, where labels are native, building a remote
  object never pauses: breakpoints, `debugger` statements and exception
  pauses are off while `describe` runs, and the pause-on-exceptions setting
  is restored after it. A throw, a result that is not a non-empty string, and a value
  described from inside `describe` (a `console.log` there) get the
  constructor's name instead. Descriptions are cut at 1000 characters. The
  frontend reads them as `name#id.class`.
- **A `"node"` object makes the frontend send DOM commands for it**:
  `DOM.requestNode`, `Overlay.highlightNode` and others, by object id. Only
  register once something handles them.
- **In release builds and in workers** no client ever connects: every call
  validates its arguments as usual, `isEnabled` is false, `sessions()` is
  empty, `emit` sends nothing, `subtype` registers nothing, and
  `captureStackTrace` returns `undefined`.

### `node:` compatibility shims

The same registry serves the `node:` scheme with **compatibility shims** so
npm packages that require Node builtins by their prefixed names can run
unmodified where a shim exists:

- A shim implements a documented **subset** of the corresponding Node module's
  API, backed by the runtime's own modules. Unimplemented members are simply absent
  (so `typeof util.promisify === "function"` feature-checks behave
  correctly); they are never present-but-throwing. The one exception is a
  member whose silent absence would read as a delivery bug rather than as a
  missing feature — it may be present and throw, and the table below names
  every such member.
- **One source file per specifier.** A shim is its own module that consumes
  the module it adapts through the internal require, and it owns *all* the
  adaptation — argument shapes, option names, aliases, anything that has to
  track Node. A standard `ns:` module never contains compatibility code and
  never knows a shim exists.
- Shims are **lazy**: a shim's source is only evaluated when its specifier is
  first resolved, so an app that never touches the `node:` scheme never pays
  for one.
- `node:` modules with no shim fail with the same error shape:
  `No such built-in module: node:<name>`.
- **Bare specifiers are untouched**: `require("util")` resolves through npm
  as it always has (many apps bundle the `util` polyfill package). Only the
  explicit `node:` prefix reaches the shim registry, so existing apps cannot
  break. Bundler-level aliases (webpack/rollup) continue to work and take
  precedence at build time.
- A shim is always a **distinct module object** from any `ns:` module, even
  when every member is re-exported unchanged. `ns:` modules may grow
  runtime-specific members freely; a `node:` shim only ever gains members that
  track Node's actual API. This mirrors how Bun (`bun:*`), Deno (`Deno.*`/JSR)
  and Cloudflare (`cloudflare:*`) all keep their own surface strictly apart
  from their `node:` compat layer.
- Shims ship on both runtimes under the same parity rule as `ns:` modules.

| module | exports | notes |
|---|---|---|
| `node:util` | `inspect`, `format`, `TextEncoder`, `TextDecoder` | Re-exports `ns:util`'s members unchanged (`nodeUtil.inspect === nsUtil.inspect`) from a **distinct, separately frozen module object**. `TextEncoder`/`TextDecoder` are the globals of those names, as they are in Node. Documented as partial. |
| `node:url` | `URL`, `URLSearchParams`, `fileURLToPath`, `pathToFileURL` | Re-exports all four of [`ns:url`](#nsurl)'s members unchanged (`nodeUrl.fileURLToPath === nsUrl.fileURLToPath`) from a **distinct, separately frozen module object**; the converters' behavior and error messages are specified there. Documented as partial — no legacy `url.parse`/`format`/`resolve`, and no `URLPattern` (Node's `node:url` has none either). |
| `node:module` | `createRequire` | Re-exports `ns:module`'s `createRequire` unchanged from a **distinct, separately frozen module object**. `createPumpingRequire` is deliberately absent: it has no Node counterpart, so code written against this shim keeps running on Node. `require.resolve` and `require.main` are implemented, `require.cache` is not, and neither is any other `node:module` member (`Module`, `builtinModules`, `isBuiltin`, `register`, `syncBuiltinESMExports`). Documented as partial. |
| `node:worker_threads` | the messaging and thread surface — see [worker-threads.md](worker-threads.md) | The channel half (`MessagePort`, `MessageChannel`, `BroadcastChannel`, `receiveMessageOnPort`) is the real implementation, the same objects the globals of those names hold; the thread half is a bridge over the `Worker` that `ns:worker_threads` exports. The channel half has no `ns:` counterpart — its surface tracks Node's, so there is nothing for a standard module to own. The one place it breaks the absent-not-throwing rule below is deliberate: `postMessageToThread` and `moveMessagePortToContext` are present and throw an `Error` naming themselves, because silently missing thread-addressed messaging reads as a delivery bug rather than as an unsupported call. Documented as partial. |

## Loading ES modules

### Specifier resolution

A module loaded over http(s) resolves the specifiers it imports, with `import`
and `import()` alike, as below. `ns:`/`node:` builtins resolve first, without
the import map, and the [import map](#import-maps-and-scopes) is consulted
next; an entry whose target names a builtin (`{ "alias": "node:module" }`)
loads that builtin, from any importer and either form of import, and a target
naming a builtin that does not exist fails with the builtin registry's
`No such built-in module` error. The table covers a specifier the map does not
match.

| specifier | from an http(s) importer |
|---|---|
| `./x`, `../x` | the importer's URL, query kept |
| `/x` | the importer's origin, query kept |
| `//host/x` | the importer's scheme, query kept |
| `http(s)://…` | that URL |
| `file:///app/x` | the app root, on disk |
| `~/x` | refused |
| bare (`pkg`, `pkg/x`) | refused: it needs an import-map entry |

Only `/`, `./` and `../` prefixes are relative: `.x`, `.` and `..` are bare
specifiers and are refused without an import-map entry. Specifiers follow the
HTML module-specifier rules: the WHATWG URL parser, the one behind
`new URL()`, decides whether a specifier is relative, an absolute URL or bare,
and produces the path, query and fragment, so dot segments and `\` resolve and
the scheme is lowercased as in a browser. The authority (userinfo, host and
port) keeps its spelling from the importer's URL, or from the specifier when it
names one (`//host/x`, `http(s)://…`). A specifier that resolves to an http(s)
URL therefore names the same module as `new URL(specifier, importerUrl).href`
whenever that authority is already spelled the way `new URL()` spells it (a
lowercase host, no default port).

An import-map entry is never refused — it is explicit configuration, so it may
point an HTTP module at a `~/` path — though a relative or root-relative target
still resolves against the importer's URL. A specifier with any other URL
scheme (`data:`, `file:/x`) is never looked up on disk. A refused specifier fails
before anything is fetched or read from disk, with an `Error` whose message
names the specifier, the importer and what to use instead;
`createRequire(<file path>)` is the explicit way for an HTTP module to reach
CommonJS or ES modules on disk.

From a file module, `import 'pkg?x'` and `import('pkg?x')` both look `pkg?x`
up in the import map, exactly as written: an entry for `pkg` does not match it,
while a `pkg/` prefix entry matches `pkg/x.js?v=1`. A query or fragment is
dropped only when a file path is derived, so `./x.js?v=1` and `./x.js#f` load
`x.js`.

#### File module identity

As in browsers and Node, the query is part of a file module's identity:
`./x.js?v=1`, `./x.js?v=2` and `./x.js` are three instances of one file, each
evaluated once, whether imported statically or with `import()`; an import-map
target's query counts the same way. `./x.js?` is a fourth: the URL standard
keeps an empty query distinct from none. The fragment is not part of the
identity — `./x.js#a` and `./x.js#b` are the `./x.js` instance — matching how
this loader keys http(s) modules. The query is kept as the URL parser
serializes it.

Inside such a module, `import.meta.url` carries the query
(`file:///app/x.js?v=1`) while `import.meta.dirname` does not, and relative
imports, `createRequire(import.meta.url)`, `new Worker('./w.js')` and
import-map scopes resolve exactly as for the module without a query. Anything
that names a file without a specifier — the entry module, a worker's script,
`require()` of an ES module — loads the instance without a query. The code
cache is per file, shared by every instance. File modules are not listed by
`getLoadedModuleUrls()`, with or without a query.

The Android runtime keeps one instance per file for now, whatever the query.

A file named by its whole path rather than a specifier — the entry module, a
worker's script, `require()` of an ES module — is read at that path even when
a directory or file name in it contains `?`; that module's relative imports
and `import.meta.dirname` use its real directory. A specifier, by contrast,
always reads a `?` as the start of a query.

`import()` resolves its specifier once, by the same rules and against the same
importer as a static import from the module that calls it, so the import map is
applied once: an entry's target is never looked up in the map again, and a
`./x` or `../x` that names no file is reported as written
(`Cannot find module './x' (tried <path>)`), as a static import reports it.

`import()` of a `blob:` URL loads from the blob store, from any importer. The
store is looked up the way the File API resolves a blob URL: without the
fragment and with the query, so `blobUrl + '#f'` loads the blob and
`blobUrl + '?x'` rejects with `Blob not found`. A static import of a `blob:`
URL does not resolve.

### The `require()` specifier

Every `require` — the global one and any minted by `createRequire` /
`createPumpingRequire` — takes a **string** specifier. Anything else throws a
`TypeError` with Node's `ERR_INVALID_ARG_TYPE` wording, before any builtin,
`http(s)` or filesystem handling runs:

```
The "id" argument must be of type string. Received <what>
```

`<what>` follows Node's `determineSpecificType`: `undefined`, `null`,
`type number (42)`, `an instance of Object`, `function foo`, and so on.

An ES module has no `require` of its own; the global `require` is available
there for compatibility and resolves a relative specifier (`.`, `..`, `./x`,
`../x`) against the app root, whichever module calls it. An ES module that
needs module-relative resolution uses `createRequire(import.meta.url)` from
`node:module`, or, when it was loaded over http(s), `createRequire` with an
app file path or `app:` URL. Debug builds log a warning once per ES module
outside the app root's own directory that passes a relative specifier to the
global `require`:

```
NativeScript: require("./x") in ES module app:///features/a/index.mjs resolves against the app root, not the module's directory. Use createRequire(import.meta.url) from "node:module" for a module-relative require.
```

### `require()` resolution

`require()` is the runtime-common core's, the same on iOS and Android. A
string specifier is handled in this order:

1. `ns:` and `node:` names are builtins: the module's exports object.
2. A bare name a Node-API addon registered is that addon (see
   [Node-API](node-api.md)).
3. An `http(s)` URL throws `NativeScript: require() of URL module is not
   supported: <id>. Use dynamic import() instead.`
4. Anything else is resolved to a file with Node's CommonJS algorithm:
   - `./`, `../`, `.` and `..` join the requiring module's directory; `~/x`,
     `~x` and `~` name the app root, and `..` never climbs above it; `/x` is a
     device path.
   - A package name is looked up in `node_modules` in the requiring module's
     directory and each of its parents, nearest first, up to the app root's
     own `node_modules`; then in `app/tns_modules` and
     `app/tns_modules/tns-core-modules`.
   - A candidate `X` is tried as a file (`X`, `X.js`, `X.mjs`, `X.json`),
     then as a directory: its `package.json` `main` (as a file, then as a
     directory's `index.*`), then `X/index.js`, `X/index.mjs`,
     `X/index.json`. A specifier ending in `/`, `.` or `..` names a
     directory only, so `require("./")` is the requiring directory's
     package. Paths are lexical: `require()` and `import` name a file by the
     same canonical path, and a file is evaluated once whichever loads it
     first.

The format follows the extension: `.json` is JSON (any JSON value,
primitives included; a parse error is the `SyntaxError` `<path>: <message>`),
`.mjs` is an ES module, and everything else is CommonJS, `.cjs` included. A
`.js` file with ES module syntax loads as an ES module.

A CommonJS module runs as a function of `exports`, `require`, `module`,
`__filename` and `__dirname`, with a fresh empty object as `this`. The app's
`bundle.js` is an ordinary CommonJS module. The module object has `id`,
`path`, `exports`, `filename`, `loaded`, `paths` and `require`; `id` is the
canonical path, except `"."` for the main entry. A module that throws leaves
the require cache, so the next `require()` runs it again; the throw reaches
the caller as it was thrown.

Nothing found throws an `Error` `Cannot find module '<specifier>' (tried
<last candidate>)` with `code` `MODULE_NOT_FOUND`; an unreadable
`package.json` on the way throws `Unable to locate main entry in
<package.json>: <why>` with `code` `ERR_INVALID_PACKAGE_CONFIG`.

`require.resolve(request)` returns the path `require()` would load (or a
builtin's name) and throws what it would throw; each of `options.paths` is a
directory to resolve from instead. `require.resolve.paths(request)` returns
the directories a package name is looked up in (`null` for a builtin).
`require.main` is the CommonJS main entry's module object, undefined when
the main entry is an ES module.

### `require()` of an ES module

`require()` of an ES module works, under Node's `require(esm)` rule: the graph
is loaded and evaluated synchronously **unless it contains top-level await**,
in which case it is refused *before evaluation* with an `Error` reading

```
require() cannot load ES module '<canonical path>': the module graph contains top-level await. Use import() or createPumpingRequire from ns:module instead.
```

The refusal never evicts the module: the graph stays instantiated, so the very
same module still loads through `import()`.

### What `require()` of an ES module returns

A namespace object is not a CommonJS exports object, so the runtime applies
Node's `populateCJSExportsFromESM` cascade, in this order:

1. **An own export literally named `module.exports` wins outright** — its value
   is what `require()` returns. This is the escape hatch for a module that
   wants full control of its CJS shape.
2. **Otherwise the namespace is returned unchanged** when it has **no own
   `default` export**, *or* when it **already declares its own `__esModule`**.
   Declaring `__esModule` yourself is therefore an explicit opt-out of step 3.
3. **Otherwise** (an own `default`, no own `__esModule`) `require()` returns a
   **live-binding facade**: a synthetic module re-exporting everything from the
   target plus `__esModule = true`. Transpiled consumers reading
   `_mod.__esModule ? _mod.default : _mod` find the default, and because the
   facade re-exports rather than copies, bindings stay live.

```js
// a.mjs — no default export: the namespace passes through.
export const x = 1;
// require("./a.mjs")  →  { x: 1 }

// b.mjs — a default and no __esModule: the facade is built.
export default function boot() {}
export const version = "1.0";
// require("./b.mjs")  →  { default: boot, version: "1.0", __esModule: true }

// c.mjs — takes over the CJS shape completely.
const handler = () => {};
export { handler as "module.exports" };
// require("./c.mjs")  →  handler
```

### Pumping requires

`createPumpingRequire` lifts the top-level-await refusal by driving the loop —
running nestable tasks and draining microtasks — until the graph settles.

Options are validated once, **when the require is minted**; a `require()` call
itself does no option work. Unknown keys throw rather than being silently
ignored.

| option | values | default | meaning |
|---|---|---|---|
| `deadlineSeconds` | positive finite number | `60` | how long the graph gets in-pump: one deadline covers an http(s) graph walk and the settle together. |
| `onTimeout` | `"throw"` \| `"return-pending"` | `"throw"` | what an expired deadline means. `"return-pending"` hands back a namespace whose evaluation is still in flight. |
| `pumpRunLoop` | boolean | `false` | also give the platform runloop a slice per pump iteration, for graphs whose progress depends on native transports rather than engine tasks. |

Validation errors, all `TypeError`:

| condition | message |
|---|---|
| `options` present but not an object | `createPumpingRequire: options must be an object` |
| unrecognized key | `createPumpingRequire: unknown option '<key>'` |
| bad `deadlineSeconds` (non-number, non-finite, `<= 0`) | `createPumpingRequire: 'deadlineSeconds' must be a positive finite number` |
| bad `onTimeout` | `createPumpingRequire: 'onTimeout' must be 'throw' or 'return-pending'` |
| bad `pumpRunLoop` | `createPumpingRequire: 'pumpRunLoop' must be a boolean` |
| `options` passed to `createRequire` | `options are not supported on createRequire` |

Both requires share the base-argument contract, and both reject an `http(s)`
base:

| condition | message |
|---|---|
| not an absolute path, `file:` URL string, or URL object | `The argument 'filename' must be a file URL object, file URL string, or absolute path string.` |
| an `http(s)` base | `createRequire() cannot take an http(s) URL (<value>): require() of a dev-served module is not supported. Pass an app-root file path and use import() for remote modules.` |

**The microtask-reentrancy refusal.** The loop cannot be pumped re-entrantly:
the engine ignores a microtask checkpoint while the isolate is already draining
the microtask queue. A top-level await resumes through a promise reaction — a
microtask — so such a graph can never settle from inside a microtask turn.
Requiring one from after an `await` or inside a `.then` callback therefore
throws immediately, before evaluation, leaving the graph instantiated so
`import()` can still load it:

```
createPumpingRequire cannot settle module graph '<canonical path>' from inside a microtask (after an await or inside a promise callback): the event loop cannot be pumped re-entrantly. Call it from a task context, or use import().
```

Call it from a task context instead — a native boundary, an event handler, a
timer callback, or module evaluation itself. A **synchronous** graph needs no
pumping and stays legal from anywhere, microtask turns included.

### What an HTTP module response must be

A module fetched over `http(s)` is classified by status and MIME type before it
ever reaches the compiler, so a dev server that answers with an error page
produces a clear diagnostic instead of a syntax error. Both the synchronous
fallback and the async graph walk use the same classifier, so they cannot
disagree about what a response means. Every failure below surfaces as a plain
`Error` whose `message` is exactly the quoted text — as a throw during module
instantiation, or as the rejection of a dynamic `import()`.

The MIME **essence** is the Content-Type with everything from the first `;`
discarded, then trimmed of spaces and tabs and lowercased — so
`Content-Type: TEXT/JavaScript; charset=utf-8` has essence `text/javascript`.

**Loads as JavaScript** — the HTML spec's JavaScript MIME type essence list,
matched exactly:

`application/ecmascript`, `application/javascript`, `application/x-ecmascript`,
`application/x-javascript`, `text/ecmascript`, `text/javascript`,
`text/javascript1.0`, `text/javascript1.1`, `text/javascript1.2`,
`text/javascript1.3`, `text/javascript1.4`, `text/javascript1.5`,
`text/jscript`, `text/livescript`, `text/x-ecmascript`, `text/x-javascript`.

**Loads as a JSON module**: essence `application/json`, `text/json`, or any
essence ending in `+json` (e.g. `application/vnd.api+json`).

**An empty 2xx body with a JavaScript MIME is a valid empty module.** Type-only
TypeScript modules transform to zero runtime code and dev servers serve them as
empty 200s; the runtime substitutes a canonical empty module rather than
failing the whole graph. An empty **JSON** body is a failure — there is no
canonical empty JSON module.

Failures, in the order they are checked:

| condition | message |
|---|---|
| no response at all | `HTTP import failed: <url> (network error)` |
| status 204 or 205 | `HTTP import failed: <url> (status=<status>, no content)` |
| any other non-2xx status | `HTTP import failed: <url> (status=<status>)` |
| missing or empty Content-Type | `Expected a JavaScript module but '<url>' responded with no MIME type` |
| JSON MIME, empty body | `Expected a JSON module but '<url>' responded with an empty body` |
| any other MIME (e.g. `text/html`) | `Expected a JavaScript module but '<url>' responded with MIME type '<essence>'` |

Ahead of all of these sits the security gate: when remote module loading is not
permitted, no request is made at all and the failure is
`HTTP import blocked: remote module loading is not allowed for <url>`.

204 and 205 are checked before the MIME type, so a "no content" response fails
as such even when it carries a JavaScript Content-Type — the web likewise
treats it as a network error for a module script rather than as an empty
module. The `<essence>` in the foreign-MIME message is the normalized essence,
not the raw header.

### HTTP caching

The loader fetches modules through an HTTP cache the way a browser fetches
module scripts: the request carries no cache directives of its own, and the
**response** headers decide what is reused. Connections are persistent.

- A dev server must send `Cache-Control: no-cache` (ideally with an `ETag` or
  `Last-Modified` validator, so an unchanged module costs a `304`) or
  `Cache-Control: no-store` for source modules. Either one guarantees that a
  module re-requested after `invalidateModules` reflects what the server
  serves now.
- Content-addressed URLs (a hash in the path or query) may be served with a
  long `max-age` and `immutable`; they are then reused without a request,
  across app restarts too.
- A response with no `Cache-Control` and no `Expires` but with a
  `Last-Modified` header is heuristically cacheable. It **can** be served
  stale, including after an app restart. That is standard HTTP behavior, not
  a loader bug: send explicit cache headers instead.

`invalidateModules` and `volatilePatterns` act on the module registry only.
The request they cause is an ordinary one and, while the cache is on, is
answered from the HTTP cache whenever the server's headers allow it.

The cache is kept per origin (scheme, host and port), is shared by every
isolate in the process, and serves every HTTP module fetch, the synchronous
fallback included. It is separate from the cache the app's own networking
uses, which the loader never touches.

#### Turning the cache off and clearing it

The cache is **on** unless one of these turns it off:

| control | effect |
|---|---|
| `setHttpCacheEnabled(false)` from `ns:module` | off until `setHttpCacheEnabled(true)` |
| launch argument `--nativescript-no-module-cache` | starts off |
| app config `"moduleHttpCache": false` (top level, next to `security`) | starts off |
| a DevTools frontend sends `Network.setCacheDisabled` with `cacheDisabled: true` | off until that frontend sends `cacheDisabled: false` or disconnects; with several frontends connected, off while any of them has it disabled, whatever `setHttpCacheEnabled` says |

The launch argument and the app config are read once per process, before the
first module fetch, and `setHttpCacheEnabled` overrides them either way. They
apply to Debug and Release builds alike.

While the cache is off nothing is read from it and nothing is written to it
(the Fetch `no-store` cache mode), and every request carries
`Cache-Control: no-cache` and `Pragma: no-cache`. The switch decides each
fetch when it is issued; a fetch already in flight finishes as it started.
Turning the cache back on reuses whatever it held before.

These clear it:

| control | clears |
|---|---|
| `clearHttpCache()` from `ns:module` | every origin |
| launch argument `--nativescript-clear-module-cache` | every origin, before the first fetch |
| DevTools `Network.clearBrowserCache` | every origin |
| a module response with `Clear-Site-Data` listing `"cache"` or `"*"` | the origin of the response's URL |

A clear applies to the next fetch and to later launches, including when the
app is killed right after it, and works the same whether the cache is on or
off.

`Clear-Site-Data` is honoured on every module response the loader receives,
from the graph walk and the synchronous fallback alike, and the cache is
cleared before that response is handed on, so nothing requested afterwards
comes from the old cache. Unlike browsers, which honour the header only from
secure origins, the loader honours it over plain `http:` too: dev servers
usually serve `http:` on the local network. The value is a comma-separated
list of quoted strings; directives other than `"cache"` and `"*"` are
ignored. The response that carries the header is never kept in the cache (if
it was stored, the cache it was stored in is the one cleared), so it clears
once per time it is actually fetched, not on every later import. A `304` that
carries the header counts too: on the iOS 26.3 simulator, a revalidation
answered by such a `304` cleared the origin's cache.

Limitation: a module reached through a redirect from another origin is cached
with the origin the import requested, not the one that served it. A
`Clear-Site-Data` from the serving origin does not remove it;
`clearHttpCache()`, `--nativescript-clear-module-cache` and
`Network.clearBrowserCache` do.

The two DevTools commands take effect as soon as they arrive, also while the
app is paused in the debugger, and from a worker's session as well as the
main one. On the main session they then still reach a `Network` domain
handler the app registered (`@nativescript/core` registers one, and can clear
its own state there), and that handler's reply is the one the frontend gets;
without such a handler the runtime replies `{}`. A worker session's reply is
always the runtime's `{}`. A `Network.clearBrowserCache` that could not remove
the cache from disk is answered by the runtime with error `-32000`, on any
session, and does not reach the handler.

### App entries and bootstraps

An app's entry can be either CommonJS or an ES module, and the choice decides
when loader vocabulary can be installed.

**The ordering rule is normative: `configureLoader` must run before any ES
module traffic it is meant to govern.** The import map is consulted inside the
engine's *synchronous* resolver, so it cannot be produced on demand — it has to
be installed ahead of the imports that need it.

**An ES module main entry is supported directly**, top-level await included.
When the app's `main` resolves to an ES module, the entry is evaluated as a
module rather than `require()`d, so `import`/`export` are legal there. Boot
then **holds the thread**, running the event loop (timers included), until the
entry's evaluation has settled and no module graph load the entry started is
still running — an `import()` nobody awaited is not dropped — bounded at the
module deadline, which covers loading the entry (an http(s) graph walk
included) and the hold together. A CommonJS main entry gets the same hold
after it has run.

Three outcomes are fatal, in every build: the entry's evaluation **rejects**,
the deadline passes with it **still pending**, or execution starts
**terminating**. Termination outranks the other two — an entry that settles in
the same slice a terminate lands still reports the terminating fatal, because
carrying on would run app code on an isolate the engine has been told to stop.
An entry that failed is evicted from the module registry — a half-evaluated
entry must not be reachable by a later import — and boot fails rather than
returning into an app whose entry never ran.

The trade-off: an ES module entry's own **static** imports resolve *before* its
body runs, so anything that needs `configureLoader` to have run must be reached
through a dynamic `import()` after that call. Keep the entry's static imports
to builtins only.

```js
// main.mjs — static imports are builtins only, so nothing races the config.
import { configureLoader } from "ns:module";

configureLoader({
  importMap: { imports: { "lodash": "http://localhost:8080/vendor/lodash.mjs" } },
});

// Everything that resolves through the map is reached dynamically, after.
const { start } = await import("./app.mjs");
start();
```

**A CommonJS bootstrap avoids that constraint by being synchronous**: it
configures the loader and then pulls in the ES module entry, with no static
imports to resolve early.

```js
// main.js — a CommonJS bootstrap for an ESM app.
const { configureLoader, createPumpingRequire } = require("ns:module");

configureLoader({
  importMap: { imports: { "lodash": "http://localhost:8080/vendor/lodash.mjs" } },
});

createPumpingRequire(__filename, {
  pumpRunLoop: true,
  onTimeout: "return-pending",
  deadlineSeconds: 1,
})("./entry.mjs");
```

Two warnings on that bootstrap, both load-bearing:

- `pumpRunLoop: true` is sane **only while boot owns the runloop**. After boot
  the runloop belongs to the app, and slicing it from inside a require
  re-enters arbitrary runloop sources — including UI callbacks — underneath JS
  frames.
- With `onTimeout: "return-pending"` the returned namespace may still be
  evaluating. A bootstrap must **discard it** and never read a binding off it;
  reading one is a TDZ error at best.

Pick whichever fits the app: the ESM entry is simpler and needs no bootstrap
file, the CommonJS bootstrap buys unconstrained ordering.

*Platform note (iOS):* the hold ends as soon as the entry has called
`UIApplicationMain`, which starts once boot returns; the app's own runloop
then services whatever is still in flight. An entry evaluation still pending
at that point stays fatal if it later rejects: the process terminates with
`Fatal: the main module failed to run: Module evaluation promise rejected
after UIApplicationMain started: …`, in every build and whatever the
`uncaughtErrorPolicy`. Android holds until the entry settles.

## The internal require

Builtin modules reach each other — and only each other — through an internal
`require` the runtime provides to every builtin source. This is the mechanism
shims are built on, so it is normative: both runtimes provide it.

- It resolves **builtin specifiers only**. A path, a package name or any other
  specifier is not reachable from a builtin; an unregistered builtin name
  throws the same `No such built-in module: <specifier>` an app sees.
- It materializes the target module on first use and returns the realm's
  singleton afterwards, which is what makes shims lazy.
- Requiring a module that is still being built throws rather than recursing, so
  a dependency cycle between builtins is a loud error and not a hang. The
  message is exactly `Circular require of built-in module: <specifier>`.

## Adding a builtin module

- The name is a short, lowercase identifier (`ns:util`, `ns:timers`, ...).
  A platform-specific counterpart of a cross-platform module takes the
  platform as a sub-path (`ns:interop/ios`), and aliases of one platform
  family resolve to the same registry row.
- One module, one source file, one registry entry — including shims.
- New modules and new exports require this document to be updated first and
  an implementation on both runtimes before a stable release; a module may
  ship on one platform behind a documented "experimental, iOS-only" (or
  Android-only) note in between.
- Internal runtime machinery must never be reachable through the scheme.

That last rule holds because every registry row carries its tier, and the two
resolvers read the same table differently:

- The **`ns:`/`node:` resolver** — the app-facing one, behind `require()`,
  `import` and `import()` — serves only rows *not* marked internal-only. An
  internal-only specifier fails exactly as a name absent from the table does.
  Thirteen rows are public today: `ns:inspector`, `ns:interop`, `ns:interop/ios`, `ns:module`,
  `ns:native`, `ns:runtime`, `ns:url`, `ns:util`, `ns:worker_threads`, `node:module`,
  `node:url`, `node:util`, `node:worker_threads`. `ns:interop/visionos`,
  `ns:interop/tvos` and `ns:interop/macos` are aliases, canonicalized to `ns:interop/ios` before any
  lookup, so they have no row of their own.
- The **internal require** builtins receive (previous section) is the only
  thing that can name an internal-only row. Six rows are marked that way:
  `internal/broadcast-channel`, `internal/dom-exception`, `internal/events`,
  `internal/message-channel`, `internal/message-event`,
  `internal/worker-events`. Their exports carry capabilities app code must not
  hold — listener-accounting hook keys, the error-reporter setter, the key a
  worker's rebuilt error travels under, base classes that must be the
  runtime's own rather than whatever a global currently names.
- Builtins with **no row at all** (the intrinsics snapshot, the require
  factory, the console formatter, the global `interop` compat layer) are
  invoked straight from their native call sites. There is no specifier that could reach them and nothing to mark.

So a builtin is unreachable from app code unless a registry row says
otherwise, and exposing one means editing that row's tier — which is also the
change this document has to describe.

## Source-text modules: deliberately not supported

Builtins are classic function bodies, not ES modules, on both runtimes. If
cross-builtin code sharing is ever needed, the first answer is bundling at
generation time (author as ESM, emit function bodies); runtime source-text
builtin modules (Node's `kSourceTextModule`) are justified only by a concrete
need for live module semantics (TLA, live bindings, cyclic imports), which no
current or planned builtin has. Revisit here before building either.

## iOS implementation notes (non-normative)

Builtin modules are function-body builtins (`NativeScript/runtime/js/`, see the
README there) compiled via the RuntimeBuiltins table. The `ns:` resolver
intercepts specifiers in the CommonJS require path and in the ES module
resolve/dynamic-import callbacks; ESM consumption is served by a synthetic
module whose exports are populated from the same per-realm exports object. The
internal require is a fixed parameter of the builtin function wrapper
(`exports`, `require`, `module`, `binding`, `primordials`).

A local entry counts as an ES module when its path ends in `.mjs`, or when it
is a `.js` file with ES module syntax. The module
deadline is a single constant (60 seconds) shared by the main entry's load and
boot hold, a pumping require, an HTTP worker or tooling entry and the pumped
graph walk; each of these takes one deadline for its walk and its settle
together, and transport timeouts stay below it. A local worker or tooling entry is not
pumped: its evaluation promise comes back at once and the worker's own loop
settles it. An HTTP one is waited for, throwing on expiry, because the tooling
driving it needs the rejection reason synchronously.

Module fetches use ephemeral `NSURLSession`s (no persistent cookies or
credentials). With the cache on, each origin has an on-disk `NSURLCache` of
its own (8 MB memory, 256 MB disk) in
`Library/Caches/ns-module-http-cache/origins/<origin>/<generation>` (on a Mac
Catalyst app outside the App Sandbox, under `Library/Caches/<bundle id>/`), shared by
two sessions configured alike: one for the graph walk and one, created on
first use, for the synchronous fallback, so a blocking fallback fetch never
waits for a connection held by the walk. Opening
an origin's cache stamps its directory's modification date, and each launch
keeps the 8 most recently opened origin directories and discards the rest
before the first fetch, since every new dev-server address or port is a new
origin. With the cache off, each path uses a session whose `URLCache` is
`nil`, and requests use `NSURLRequestReloadIgnoringLocalCacheData`. The
loader never reads, replaces or resizes the app's shared `NSURLCache`.
Requests otherwise use the default protocol cache policy. A clear moves the
origin's directory aside (into `ns-module-http-cache/trash`, emptied in the
background) and the next fetch opens new sessions on the next generation:
`removeAllCachedResponses` is not used because a process killed right after
it still found the entries at its next launch. `Clear-Site-Data` drops the
partition of the response URL's origin and, when a redirect crossed origins,
also the partition the response was fetched through, which is where the
carrier was stored. The synchronous fallback blocks for at most the request
timeout plus five seconds per attempt.

Type declarations for the `ns:` modules live in `types/` — one `.d.ts` per
module, referenced from `types/index.d.ts`. The `node:` shims are deliberately
*not* declared there: programs that include `@types/node` already have
declarations for those specifiers, and a second `declare module` block for the
same specifier would clash. That a shim exposes less than Node does is a
runtime concern, documented here.
