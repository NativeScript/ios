// Tests for native ES class support: plain `class X extends NativeType {}` without ES5
// downleveling. The Objective-C class is registered lazily by the runtime on first use
// (construction, alloc/new, static dispatch or Class marshalling), or eagerly via
// NativeClass({ eager: true }).
const { raisesGlobalErrors } = require("../../Infrastructure/Jasmine/globalErrorSpy");

describe(module.id, function () {
    afterEach(function () {
        TNSClearOutput();
    });

    function scrub(n) {
        return n > 0 ? scrub(n - 1) + n : 0;
    }

    // Collects, then lets queued releases drain (on the event loop and on entry to native calls).
    function settle(rounds, callback) {
        scrub(300);
        __collect();
        __collect();
        setTimeout(function () {
            NSObject.new();
            if (rounds > 1) {
                settle(rounds - 1, callback);
            } else {
                callback();
            }
        }, 10);
    }

    it('ESClassLazyRegistration', function () {
        class ESLazyObject extends NSObject {
        }

        // Defining the class must not register anything with the Objective-C runtime
        expect(NSClassFromString('ESLazyObject')).toBeNull();

        var instance = new ESLazyObject();
        expect(instance instanceof ESLazyObject).toBe(true);

        // First construction registers the class under the ES class name
        expect(NSClassFromString('ESLazyObject')).toBe(ESLazyObject);
    });

    it('ESClassSimpleInheritance', function () {
        class ESSimpleObject extends TNSDerivedInterface {
        }

        var object = new ESSimpleObject();
        expect(object.constructor).toBe(ESSimpleObject);
        expect(object instanceof ESSimpleObject).toBe(true);
        expect(object instanceof TNSDerivedInterface).toBe(true);
        expect(object instanceof NSObject).toBe(true);
        expect(object.class()).toBe(ESSimpleObject);
        expect(object.superclass).toBe(TNSDerivedInterface);
        expect(ESSimpleObject.class()).toBe(ESSimpleObject);
        expect(ESSimpleObject.superclass()).toBe(TNSDerivedInterface);
        expect(NSStringFromClass(ESSimpleObject)).toBe('ESSimpleObject');
    });

    it('ESClassConstructorLogicAndFields', function () {
        class ESConstructorObject extends NSObject {
            field = 42;

            constructor() {
                super();
                this.initialized = true;
            }
        }

        var object = new ESConstructorObject();
        // The receiver created by super() must be the native-backed instance, with class
        // fields and constructor logic applied to it
        expect(object.field).toBe(42);
        expect(object.initialized).toBe(true);
        expect(object instanceof ESConstructorObject).toBe(true);
        expect(object instanceof NSObject).toBe(true);
        expect(NSStringFromClass(object.class())).toBe('ESConstructorObject');
    });

    it('ESClassInitializerArgsSelectInitializer', function () {
        class ESCtorArgsObject extends TNSCInterface {
            constructor(args) {
                // The user's own keys never pick an initializer; only interop.initializer.args does.
                super({ ...args, [interop.initializer.args]: { primitive: args.x } });
                this.name = args.name;
            }
        }

        var object = new ESCtorArgsObject({ name: 'first', x: 7 });
        expect(object instanceof ESCtorArgsObject).toBe(true);
        expect(object.name).toBe('first');
        expect(TNSGetOutput()).toBe('initWithPrimitive:7 called');
        TNSClearOutput();

        // Keys match as a set, in any order
        class ESCtorTwoArgsObject extends TNSCInterface {
            constructor() {
                super({ [interop.initializer.args]: { andInt: 10, int: 5 } });
            }
        }

        var object2 = new ESCtorTwoArgsObject();
        expect(object2 instanceof ESCtorTwoArgsObject).toBe(true);
        expect(TNSGetOutput()).toBe('initWithInt:andInt: 5 10 called');
        TNSClearOutput();

        // No initializer named: plain [[Class alloc] init]
        class ESCtorNoArgsObject extends TNSCInterface {
        }

        var object3 = new ESCtorNoArgsObject({ unrelated: 1 });
        expect(object3 instanceof ESCtorNoArgsObject).toBe(true);
        expect(TNSGetOutput()).toBe('init called');
        TNSClearOutput();

        // An error-out initializer never exposes its NSError** as a token
        class ESCtorErrorOutObject extends TNSCInterface {
            constructor() {
                super({ [interop.initializer.args]: { parameter1: 'a', parameter2: 'b' } });
            }
        }

        new ESCtorErrorOutObject();
        expect(TNSGetOutput()).toBe('initWithParameter1:parameter2:error: a b called');
        TNSClearOutput();

        // A parameterless initializer is named by its token alone
        class ESCtorEmptyObject extends TNSCInterface {
            constructor() {
                super({ [interop.initializer.args]: { empty: undefined } });
            }
        }

        new ESCtorEmptyObject();
        expect(TNSGetOutput()).toBe('initWithEmpty called');
    });

    it('ESClassSuperArgumentErrors', function () {
        class ESPositionalSuperObject extends TNSCInterface {
            constructor() {
                super(7);
            }
        }

        expect(function () {
            new ESPositionalSuperObject();
        }).toThrowError(/takes no arguments or a single options object/);

        class ESClassInstanceSuperObject extends TNSCInterface {
            constructor(owner) {
                super(owner);
            }
        }

        expect(function () {
            new ESClassInstanceSuperObject(new (class Owner { })());
        }).toThrowError(/takes no arguments or a single options object/);

        // The pre-contract spelling would silently run init instead of initWithPrimitive:
        class ESBareTokensSuperObject extends TNSCInterface {
            constructor() {
                super({ primitive: 7 });
            }
        }

        expect(function () {
            new ESBareTokensSuperObject();
        }).toThrowError(/initWithPrimitive:.*interop\.initializer\.args/);

        class ESOwnTokenLikeOptionObject extends TNSCInterface {
            constructor(options) {
                const { primitive, ...rest } = options;
                super(rest);
                this.primitive = primitive;
            }
        }

        expect(new ESOwnTokenLikeOptionObject({ primitive: 7 }).primitive).toBe(7);
        expect(TNSGetOutput()).toBe('init called');
        TNSClearOutput();

        class ESUnknownTokensObject extends TNSCInterface {
            constructor() {
                super({ [interop.initializer.args]: { primitve: 7 } });
            }
        }

        expect(function () {
            new ESUnknownTokensObject();
        }).toThrowError(/No initializer of ESUnknownTokensObject takes \{ primitve \}/);

        // Tokens are matched as separate keys, whatever characters a key holds
        class ESJoinedTokensObject extends TNSCInterface {
            constructor() {
                super({ [interop.initializer.args]: { 'andInt:int': 5 } });
            }
        }

        expect(function () {
            new ESJoinedTokensObject();
        }).toThrowError(/No initializer of ESJoinedTokensObject takes \{ andInt:int \}/);

        class ESForgedNativeObject extends TNSCInterface {
            constructor() {
                super({ [interop.initializer.native]: { selector: 'init', args: [] } });
            }
        }

        expect(function () {
            new ESForgedNativeObject();
        }).toThrowError(TypeError, /belongs to the construction Objective-C started/);
        expect(TNSGetOutput()).toBe('');
    });

    it('ESClassInstanceMethodsAndSuper', function () {
        class ESMethodsObject extends TNSDerivedInterface {
            baseMethod() {
                TNSLog('js baseMethod called');
                super.baseMethod();
            }
            derivedMethod() {
                TNSLog('js derivedMethod called');
                super.derivedMethod();
            }
        }

        var object = new ESMethodsObject();
        object.baseMethod();
        object.derivedMethod();
        expect(TNSGetOutput()).toBe('js baseMethod called' +
            'instance baseMethod called' +
            'js derivedMethod called' +
            'instance derivedMethod called');
    });

    it('ESClassPropertyAccessorsAndSuper', function () {
        class ESPropertyObject extends TNSDerivedInterface {
            get baseProperty() {
                TNSLog('js getBaseProperty called');
                return super.baseProperty;
            }
            set baseProperty(x) {
                TNSLog('js setBaseProperty called');
                super.baseProperty = x;
            }
        }

        var object = new ESPropertyObject();
        object.baseProperty = 0;
        UNUSED(object.baseProperty);
        expect(TNSGetOutput()).toBe('js setBaseProperty called' +
            'instance setBaseProperty: called' +
            'js getBaseProperty called' +
            'instance baseProperty called');
    });

    it('ESClassAllocInitBeforeConstruction', function () {
        class ESAllocObject extends NSObject {
            getAnswer() {
                return 42;
            }
        }

        // alloc().init() without ever calling `new` must register and use the derived class
        var object = ESAllocObject.alloc().init();
        expect(object instanceof ESAllocObject).toBe(true);
        expect(object.getAnswer()).toBe(42);
        expect(NSStringFromClass(object.class())).toBe('ESAllocObject');
    });

    it('ESClassAllocInitRunsJsConstructor', function () {
        var constructorRuns = 0;

        class ESAllocCtorObject extends NSObject {
            field = 42;
            #secret = 'private';

            constructor(args) {
                super(args);
                constructorRuns++;
                this.initializedFromJs = true;
            }

            secret() {
                return this.#secret;
            }
        }

        // alloc().init() is an initializer Objective-C sends, like cell reuse, storyboards or
        // NSCoding: the constructor runs inside it, so fields and #private exist on both paths
        var allocated = ESAllocCtorObject.alloc().init();
        expect(constructorRuns).toBe(1);
        expect(allocated.field).toBe(42);
        expect(allocated.secret()).toBe('private');
        expect(allocated.initializedFromJs).toBe(true);
        expect(allocated instanceof ESAllocCtorObject).toBe(true);
        expect(NSStringFromClass(allocated.class())).toBe('ESAllocCtorObject');

        var constructed = new ESAllocCtorObject();
        expect(constructorRuns).toBe(2);
        expect(constructed.field).toBe(42);
        expect(constructed.secret()).toBe('private');
    });

    it('ESClassInitializerOverrideThrows', function () {
        class ESInitOverrideObject extends NSObject {
            init() {
                return super.init();
            }
        }

        // The constructor already runs for every initializer
        expect(function () {
            new ESInitOverrideObject();
        }).toThrowError(/defines init\(\), which overrides the initializer init/);
    });

    it('ESClassRegistrationFailureOnStaticAccessThrows', function () {
        class ESInitOverrideStatic extends TNSDerivedInterface {
            init() {
                return super.init();
            }
        }

        var overrides = /defines init\(\), which overrides the initializer init/;
        expect(function () {
            ESInitOverrideStatic.new();
        }).toThrowError(overrides);
        expect(function () {
            ESInitOverrideStatic.baseMethod();
        }).toThrowError(overrides);
        expect(function () {
            UNUSED(ESInitOverrideStatic.baseProperty);
        }).toThrowError(overrides);
        expect(function () {
            ESInitOverrideStatic.baseProperty = 1;
        }).toThrowError(overrides);
        expect(function () {
            new Proxy(ESInitOverrideStatic, {}).new();
        }).toThrowError(overrides);
        // Nothing was registered, so the next access fails the same way
        expect(function () {
            ESInitOverrideStatic.new();
        }).toThrowError(overrides);
        expect(TNSGetOutput()).toBe('');
    });

    it('ESClassRegistrationFailureInCollectionReadIsReported', raisesGlobalErrors(function (done) {
        var uncaught = [];
        var onError = function (event) {
            uncaught.push(event.error);
            event.preventDefault();
        };
        global.addEventListener('error', onError);
        try {
            class ESInitOverrideArrayElement extends NSObject {
                init() {
                    return super.init();
                }
            }
            class ESInitOverrideDictionaryValue extends NSObject {
                init() {
                    return super.init();
                }
            }

            // Objective-C reads the element: the error is reported and the read answers nil
            expect(TNSObjCTypes.alloc().init().methodWithNSArrayWrappingDictionary([ESInitOverrideArrayElement])).toBeNull();
            expect(TNSTestNativeCallbacks.dictionaryValueForKeyKey({ value: ESInitOverrideDictionaryValue }, 'value')).toBeNull();
            expect(uncaught.length).toBe(2);
            expect(String(uncaught[0] && uncaught[0].message)).toContain('Class ESInitOverrideArrayElement defines init()');
            expect(String(uncaught[1] && uncaught[1].message)).toContain('Class ESInitOverrideDictionaryValue defines init()');
        } finally {
            global.removeEventListener('error', onError);
        }
        done();
    }));

    it('InteropInitializerSymbols', function () {
        expect(typeof interop.initializer.args).toBe('symbol');
        expect(typeof interop.initializer.native).toBe('symbol');
        expect(interop.initializer.args).not.toBe(Symbol.for('interop.initializer.args'));
        expect(Object.isFrozen(interop.initializer)).toBe(true);
    });

    it('ESClassNativeInitializerReachesConstructor', function () {
        var received = [];
        class ESNativeInitObject extends TNSCInterface {
            label = 'ready';
            constructor(args) {
                super(args);
                received.push(args && args[interop.initializer.native]);
            }
        }

        // The initializer Objective-C sent runs exactly once, with its own arguments
        var object = ESNativeInitObject.alloc().initWithPrimitive(7);
        expect(TNSGetOutput()).toBe('initWithPrimitive:7 called');
        expect(object instanceof ESNativeInitObject).toBe(true);
        expect(object.label).toBe('ready');
        expect(received.length).toBe(1);
        expect(received[0].selector).toBe('initWithPrimitive:');
        expect(received[0].args).toEqual([7]);
        expect(Object.isFrozen(received[0])).toBe(true);
        TNSClearOutput();

        new ESNativeInitObject();
        expect(received[1]).toBeUndefined();
        expect(TNSGetOutput()).toBe('init called');
    });

    it('ESClassNativeInitializerPrefillsTokens', function () {
        var seen;
        class ESPrefillObject extends TNSCInterface {
            constructor(args) {
                seen = args[interop.initializer.args];
                super(args);
            }
        }

        ESPrefillObject.alloc().initWithIntAndInt(1, 2);
        expect(seen).toEqual({ int: 1, andInt: 2 });
        // Frozen: super(...) forwards Objective-C's own arguments, so an edit in place would
        // otherwise be silently dropped
        expect(Object.isFrozen(seen)).toBe(true);
        expect(TNSGetOutput()).toBe('initWithInt:andInt: 1 2 called');
    });

    it('ESClassAllocInitBalancesReferences', function () {
        class ESRefCountObject extends NSObject {
        }

        // The JS instance holds exactly one reference; the one alloc/init returned is balanced
        expect(ESRefCountObject.alloc().init().retainCount()).toBe(1);
        expect(ESRefCountObject.new().retainCount()).toBe(1);
        expect(new ESRefCountObject().retainCount()).toBe(1);
    });

    it('ESClassInitializerRaisingBecomesJsError', function () {
        class ESRaisingObject extends TNSRaisingInitializerObject {
            constructor() {
                super({ [interop.initializer.args]: { raising: undefined } });
            }
        }

        var error;
        try {
            new ESRaisingObject();
        } catch (e) {
            error = e;
        }
        expect(error).toBeDefined();
        expect(error.name).toBe('TNSInitializerException');
        expect(error.message).toBe('initRaising raised');
    });

    it('ESClassDefaultAndForcedInitializer', function () {
        class ESDefaultInitObject extends TNSCInterface {
            constructor(args = {}) {
                super({ [interop.initializer.args]: { primitive: 1 }, ...args });
            }
        }

        new ESDefaultInitObject();
        expect(TNSGetOutput()).toBe('initWithPrimitive:1 called');
        TNSClearOutput();

        // Objective-C chose init; spread order lets its choice win over the class default
        ESDefaultInitObject.alloc().init();
        expect(TNSGetOutput()).toBe('init called');
        TNSClearOutput();

        class ESForcedInitObject extends TNSCInterface {
            constructor(args = {}) {
                super({ ...args, [interop.initializer.args]: { primitive: 2 } });
            }
        }

        // Like -init { return [super initWithPrimitive:2]; }
        var forced = ESForcedInitObject.alloc().init();
        expect(forced instanceof ESForcedInitObject).toBe(true);
        expect(TNSGetOutput()).toBe('initWithPrimitive:2 called');
    });

    it('ESClassMultiLevelConstruction', function () {
        var order = [];
        class ESConstructA extends TNSCInterface {
            a = 'A';
            constructor(args) {
                super(args);
                order.push('A');
            }
        }
        class ESConstructB extends ESConstructA {
            b = 'B';
            constructor(args) {
                super(args);
                order.push('B');
            }
        }

        var viaNew = new ESConstructB();
        var viaNative = ESConstructB.alloc().initWithPrimitive(3);
        expect(order).toEqual(['A', 'B', 'A', 'B']);
        expect(viaNew.a + viaNew.b).toBe('AB');
        expect(viaNative.a + viaNative.b).toBe('AB');
        expect(TNSGetOutput()).toBe('init called' + 'initWithPrimitive:3 called');
    });

    it('ESClassConstructedByObjectiveC', function () {
        var selectors = [];
        class ESObjCConstructed extends TNSDerivedInterface {
            constructor(args) {
                super(args);
                selectors.push(args[interop.initializer.native].selector);
            }
        }

        // [[cls alloc] initBaseMethod] and the rest, sent from Objective-C, which asserts every
        // result isKindOfClass: the class
        TNSTestNativeCallbacks.inheritanceConstructorCalls(ESObjCConstructed);
        expect(selectors).toContain('initBaseMethod');
        expect(selectors).toContain('initBaseProtocolMethod1');
    });

    it('ESClassAdoptedWhenInitializerIsNotInMetadata', function () {
        var constructorArgs;
        class ESPrivatelyCreated extends TNSPrivateInitializerObject {
            field = 'set';
            constructor(args) {
                super(args);
                constructorArgs = args;
            }
        }

        // createPrivately runs -initPrivately, which no hook sees: the constructor runs when the
        // object first reaches JS, here as the factory's return value
        var object = ESPrivatelyCreated.createPrivately();
        expect(TNSGetOutput()).toBe('initPrivately called');
        expect(object instanceof ESPrivatelyCreated).toBe(true);
        expect(object.initializedPrivately).toBe(true);
        expect(object.field).toBe('set');
        expect(constructorArgs[interop.initializer.native].selector).toBeNull();
        expect(constructorArgs[interop.initializer.args]).toBeUndefined();
    });

    it('ESClassConstructorThrowingOnNativePath', raisesGlobalErrors(function (done) {
        var uncaught = [];
        var onError = function (event) {
            uncaught.push(event.error);
            event.preventDefault();
        };
        global.addEventListener('error', onError);
        try {
            class ESThrowingCtor extends NSObject {
                constructor(args) {
                    super(args);
                    throw new Error('constructor failed');
                }
            }

            // An initializer cannot throw into Objective-C: the error is reported and init
            // answers nil
            expect(ESThrowingCtor.alloc().init()).toBeNull();
            expect(uncaught.length).toBe(1);
            expect(String(uncaught[0] && uncaught[0].message)).toContain('constructor failed');

            expect(function () {
                new ESThrowingCtor();
            }).toThrowError('constructor failed');
        } finally {
            global.removeEventListener('error', onError);
        }
        done();
    }));

    it('ESClassNativeInitializerAnsweringNil', function () {
        var uncaught = 0;
        var onError = function () {
            uncaught++;
        };
        global.addEventListener('error', onError);
        try {
            var constructed = 0;
            class ESNilInitObject extends TNSNilInitializerObject {
                constructor(args) {
                    super(args);
                    constructed++;
                }
            }

            // The caller gets nil, as from the initializer itself, and nothing is reported
            expect(TNSInitializerSender.initReturningNilAnswersNil(ESNilInitObject)).toBe(true);
            expect(ESNilInitObject.alloc().initReturningNil()).toBeNull();
            expect(constructed).toBe(0);
            expect(uncaught).toBe(0);

            expect(function () {
                new ESNilInitObject({ [interop.initializer.args]: { returningNil: undefined } });
            }).toThrowError(/returned nil/);
        } finally {
            global.removeEventListener('error', onError);
        }
    });

    it('ESClassNativeInitializerKeepsErrorOutParameter', function () {
        class ESErrorOutCopyObject extends TNSCInterface {
            constructor(args) {
                // A copy of the tokens Objective-C sent: converted again, the same initializer
                super({ ...args, [interop.initializer.args]: { ...args[interop.initializer.args] } });
            }
        }

        expect(TNSInitializerSender.errorDomainFromInitWithParametersOf(ESErrorOutCopyObject))
            .toBe('TNSErrorDomain');
        expect(TNSGetOutput()).toBe('initWithParameter1:parameter2:error: a b called');
    });

    it('ESClassAdoptionReportsThrowingConstructorOnce', raisesGlobalErrors(function (done) {
        var uncaught = [];
        var onError = function (event) {
            uncaught.push(event.error);
            event.preventDefault();
        };
        global.addEventListener('error', onError);
        try {
            class ESThrowsBeforeSuper extends TNSPrivateInitializerObject {
                constructor(args) {
                    throw new Error('thrown before super');
                }
            }

            ESThrowsBeforeSuper.createPrivately();
            expect(uncaught.length).toBe(1);
            expect(String(uncaught[0] && uncaught[0].message)).toContain('thrown before super');
        } finally {
            global.removeEventListener('error', onError);
        }
        done();
    }));

    it('ESClassConstructorRunsOncePerNativeInstance', function () {
        var runs = 0;
        class ESConstructedOnce extends NSObject {
            constructor(args) {
                super(args);
                runs++;
            }
        }
        class ESAdoptedOnce extends TNSPrivateInitializerObject {
            constructor(args) {
                super(args);
                runs++;
            }
        }

        // Native code keeps each instance after JS lets go of its JS object: the next one is
        // built without running the constructor again
        var owner = NSMutableArray.new();
        var constructed = new ESConstructedOnce();
        owner.addObject(constructed);
        var adopted = ESAdoptedOnce.createPrivatelyKeptIn(owner);
        expect(runs).toBe(2);
        __releaseNativeCounterpart(constructed);
        __releaseNativeCounterpart(adopted);

        var constructedAgain = owner.objectAtIndex(0);
        var adoptedAgain = owner.objectAtIndex(1);
        expect(constructedAgain).not.toBe(constructed);
        expect(adoptedAgain).not.toBe(adopted);
        expect(constructedAgain instanceof ESConstructedOnce).toBe(true);
        expect(adoptedAgain instanceof ESAdoptedOnce).toBe(true);
        expect(runs).toBe(2);
    });

    it('ESClassAdoptedInstanceNativeCodeKeepsSurvivesCollection', function (done) {
        var runs = 0;
        class ESKeptPrivately extends TNSPrivateInitializerObject {
            constructor(args) {
                super(args);
                runs++;
            }
        }

        // Already in a collection when it first reaches JS
        var owner = NSMutableArray.new();
        (function () {
            ESKeptPrivately.createPrivatelyKeptIn(owner).marker = 42;
        })();
        settle(2, function () {
            var object = owner.objectAtIndex(0);
            expect(object.marker).toBe(42);
            expect(runs).toBe(1);
            done();
        });
    });

    it('ESClassExposedInitializerSelectorThrows', function () {
        var exposed = {
            ios: {
                exposedMethods: {
                    'initWithPrimitive:': { returns: interop.types.void, params: [interop.types.int32] }
                }
            }
        };
        const ESExposedInit = NativeClass(exposed)(class ESExposedInitObject extends TNSCInterface {
            ['initWithPrimitive:'](value) {
            }
        });
        expect(function () {
            new ESExposedInit();
        }).toThrowError(/defines initWithPrimitive:\(\), which overrides the initializer initWithPrimitive:/);

        // A subclass inherits the hooks of the first ES class, so it cannot replace them either
        const ESExposedInitBase = NativeClass(class ESExposedInitBaseObject extends TNSCInterface {
        });
        const ESExposedInitSub = NativeClass(exposed)(class ESExposedInitSubObject extends ESExposedInitBase {
            ['initWithPrimitive:'](value) {
            }
        });
        new ESExposedInitBase();
        expect(function () {
            new ESExposedInitSub();
        }).toThrowError(/defines initWithPrimitive:\(\), which overrides the initializer initWithPrimitive:/);
    });

    it('ESClassInitializerAnsweringAnotherClass', function () {
        class ESSubstitutingObject extends TNSSubstitutingInit {
        }

        // -init answers a plain TNSAllocLog in place of the receiver
        var object = new ESSubstitutingObject();
        expect(NSStringFromClass(object.class())).toBe('TNSAllocLog');
        __releaseNativeCounterpart(object);
    });

    it('ESClassCanaryRebuildKeepsConstructedState', function (done) {
        if (require('ns:runtime').getConfig('wrapperLifetimeMode') !== 'canary') {
            done();
            return;
        }
        var runs = 0;
        class ESCanaryCounter extends NSObject {
            constructor(args) {
                super(args);
                runs++;
                this.count = 0;
            }
        }

        var owner = NSMutableArray.new();
        (function () {
            var counter = new ESCanaryCounter();
            counter.count = 5;
            owner.addObject(counter);
        })();
        settle(2, function () {
            var counter = owner.objectAtIndex(0);
            expect(counter.count).toBe(5);
            expect(runs).toBe(1);
            done();
        });
    });

    it('ESClassCanaryRebuildKeepsStateOnEveryConstructionPath', function (done) {
        if (require('ns:runtime').getConfig('wrapperLifetimeMode') !== 'canary') {
            done();
            return;
        }
        var runs = { native: 0, iterable: 0, legacy: 0 };
        class ESCanaryNativeStarted extends NSObject {
            constructor(args) {
                super(args);
                runs.native++;
                this.count = 0;
            }
            get description() {
                return 'count ' + this.count;
            }
        }
        class ESCanaryIterable extends NSObject {
            items = [];
            constructor(args) {
                super(args);
                runs.iterable++;
            }
            *[Symbol.iterator]() {
                yield* this.items;
            }
        }
        var ESCanaryLegacyBase = NSObject.extend({}, { name: 'ESCanaryLegacyBase' });
        class ESCanaryFromLegacy extends ESCanaryLegacyBase {
            constructor(args) {
                super(args);
                runs.legacy++;
                this.tag = 'legacy';
            }
        }

        var owner = NSMutableArray.new();
        (function () {
            var nativeStarted = ESCanaryNativeStarted.alloc().init();
            nativeStarted.count = 7;
            owner.addObject(nativeStarted);
            var iterable = new ESCanaryIterable();
            iterable.items = ['x', 'y'];
            owner.addObject(iterable);
            owner.addObject(new ESCanaryFromLegacy());
        })();
        settle(3, function () {
            var nativeStarted = owner.objectAtIndex(0);
            expect(nativeStarted instanceof ESCanaryNativeStarted).toBe(true);
            expect(nativeStarted.count).toBe(7);
            expect(owner.componentsJoinedByString('|').split('|')[0]).toBe('count 7');

            TNSClearOutput();
            TNSIterableConsumer.consumeIterable(owner.objectAtIndex(1));
            expect(TNSGetOutput()).toBe('xy');
            TNSClearOutput();

            var fromLegacy = owner.objectAtIndex(2);
            expect(fromLegacy instanceof ESCanaryFromLegacy).toBe(true);
            expect(fromLegacy.tag).toBe('legacy');

            expect(runs).toEqual({ native: 1, iterable: 1, legacy: 1 });
            done();
        });
    });

    it('ESClassFromLegacyConstructsThroughInitializers', function () {
        var LegacyCtorBase = TNSCInterface.extend({}, { name: 'ESLegacyCtorBase' });
        class ESFromLegacyCtor extends LegacyCtorBase {
            field = 1;
        }

        var object = ESFromLegacyCtor.alloc().initWithPrimitive(4);
        expect(object instanceof ESFromLegacyCtor).toBe(true);
        expect(object.field).toBe(1);
        expect(TNSGetOutput()).toBe('initWithPrimitive:4 called');
    });

    it('ESClassNewBeforeConstruction', function () {
        class ESNewObject extends NSObject {
        }

        var object = ESNewObject.new();
        expect(object instanceof ESNewObject).toBe(true);
        expect(NSStringFromClass(object.class())).toBe('ESNewObject');
    });

    it('ESClassStaticMethodDispatch', function () {
        class ESStaticMethodObject extends TNSDerivedInterface {
        }

        ESStaticMethodObject.baseMethod();
        ESStaticMethodObject.derivedMethod();
        expect(TNSGetOutput()).toBe('static baseMethod called' +
            'static derivedMethod called');
    });

    it('ESClassStaticPropertyDispatch', function () {
        class ESStaticPropertyObject extends TNSDerivedInterface {
        }

        ESStaticPropertyObject.baseProperty = 1;
        UNUSED(ESStaticPropertyObject.baseProperty);
        expect(TNSGetOutput()).toBe('static setBaseProperty: called' +
            'static baseProperty called');
    });

    it('ESClassPassedAsClassArgument', function () {
        class ESClassArgObject extends NSObject {
        }

        // Passing the class to a native API before any instance exists must register it
        expect(NSStringFromClass(ESClassArgObject)).toBe('ESClassArgObject');

        var object = new ESClassArgObject();
        expect(object.isKindOfClass(ESClassArgObject)).toBe(true);
        expect(object.isMemberOfClass(ESClassArgObject)).toBe(true);
        expect(object.isKindOfClass(NSObject)).toBe(true);
    });

    it('ESClassPassedAsIdArgument', function () {
        class ESIdArgObject extends NSObject {
        }

        // An `id` parameter gets the class too, the same native object every time
        var array = NSMutableArray.new();
        array.addObject(ESIdArgObject);
        expect(NSClassFromString('ESIdArgObject')).toBe(ESIdArgObject);
        expect(array.containsObject(ESIdArgObject)).toBe(true);
        expect(array.indexOfObject(ESIdArgObject)).toBe(0);

        class ESInitOverrideIdArg extends NSObject {
            init() {
                return super.init();
            }
        }

        var reference = new interop.Reference(interop.types.id, interop.alloc(interop.sizeof(interop.types.id)));
        expect(function () {
            array.addObject(ESInitOverrideIdArg);
        }).toThrowError(/defines init\(\), which overrides the initializer init/);
        expect(function () {
            reference[0] = ESInitOverrideIdArg;
        }).toThrowError(/defines init\(\), which overrides the initializer init/);
        expect(array.count).toBe(1);

        // A function outside a native hierarchy still goes over as an object
        var plain = function () { };
        array.addObject(plain);
        expect(array.count).toBe(2);
    });

    it('ESClassStaticCallThroughProxy', function () {
        class ESProxiedStaticObject extends TNSDerivedInterface {
        }

        var proxied = new Proxy(ESProxiedStaticObject, {});
        var object = proxied.new();
        expect(object instanceof ESProxiedStaticObject).toBe(true);
        expect(NSStringFromClass(object.class())).toBe('ESProxiedStaticObject');

        expect(function () {
            NSObject.new.call(new Proxy(class ESNotNative { }, {}));
        }).toThrowError(TypeError, /Proxy whose target is not a native object/);
    });

    it('ESClassAllocAndStaticPropertyThroughProxy', function () {
        class ESProxiedAllocObject extends TNSDerivedInterface {
        }
        var object = new Proxy(ESProxiedAllocObject, {}).alloc().init();
        expect(object instanceof ESProxiedAllocObject).toBe(true);
        expect(NSStringFromClass(object.class())).toBe('ESProxiedAllocObject');

        // The base and the subclass log the same text, so the registration tells them apart
        class ESProxiedGetterObject extends TNSDerivedInterface {
        }
        UNUSED(new Proxy(ESProxiedGetterObject, {}).baseProperty);
        expect(NSClassFromString('ESProxiedGetterObject')).toBe(ESProxiedGetterObject);

        class ESProxiedSetterObject extends TNSDerivedInterface {
        }
        new Proxy(ESProxiedSetterObject, {}).baseProperty = 1;
        expect(NSClassFromString('ESProxiedSetterObject')).toBe(ESProxiedSetterObject);

        var revocable = Proxy.revocable(TNSDerivedInterface, {});
        revocable.revoke();
        expect(function () {
            TNSDerivedInterface.alloc.call(revocable.proxy);
        }).toThrowError(TypeError, /alloc' on a revoked Proxy/);
        var owner = TNSDerivedInterface;
        while (!Object.prototype.hasOwnProperty.call(owner, 'baseProperty')) {
            owner = Object.getPrototypeOf(owner);
        }
        var accessor = Object.getOwnPropertyDescriptor(owner, 'baseProperty');
        expect(function () {
            accessor.get.call(revocable.proxy);
        }).toThrowError(TypeError, /baseProperty' on a revoked Proxy/);
        expect(function () {
            accessor.set.call(revocable.proxy, 1);
        }).toThrowError(TypeError, /baseProperty' on a revoked Proxy/);
    });

    it('ESClassConstructedThroughProxy', function () {
        var constructed = 0;
        class ESProxiedConstructedObject extends TNSDerivedInterface {
            constructor(options) {
                super(options);
                constructed++;
            }
        }

        var object = new (new Proxy(ESProxiedConstructedObject, {}))();
        expect(object instanceof ESProxiedConstructedObject).toBe(true);
        expect(NSStringFromClass(object.class())).toBe('ESProxiedConstructedObject');
        expect(constructed).toBe(1);

        class ESReflectConstructedObject extends TNSDerivedInterface {
        }
        var reflected = Reflect.construct(TNSDerivedInterface, [], new Proxy(ESReflectConstructedObject, {}));
        expect(NSStringFromClass(reflected.class())).toBe('ESReflectConstructedObject');
    });

    function collectWarnings(body) {
        var warnings = [];
        var previousWarn = console.warn;
        console.warn = function (message) {
            warnings.push(String(message));
        };
        try {
            body();
        } finally {
            console.warn = previousWarn;
        }
        return warnings;
    }

    it('ESClassStaticObjCProtocolsIsDeprecated', function () {
        var object;
        var warnings = collectWarnings(function () {
            const ESStaticProtocols = NativeClass(class ESStaticProtocolsObject extends NSObject {
                static ObjCProtocols = [TNSBaseProtocol2];

                baseProtocolMethod1() {
                    TNSLog('baseProtocolMethod1 called');
                }
                baseProtocolMethod2() {
                    TNSLog('baseProtocolMethod2 called');
                }
            });
            object = new ESStaticProtocols();
        });

        // Still read without the decorator option, with a warning pointing at it
        expect(object.conformsToProtocol(TNSBaseProtocol2)).toBe(true);
        TNSTestNativeCallbacks.protocolImplementationProtocolInheritance(object);
        expect(TNSGetOutput()).toBe('baseProtocolMethod1 called' +
            'baseProtocolMethod2 called');
        expect(warnings).toEqual(['NativeClass: class "ESStaticProtocolsObject" declares its protocols as a static ObjCProtocols, ' +
            'which is deprecated. Pass them as NativeClass({ ios: { protocols: [...] } }) instead.']);
    });

    it('ESClassStaticObjCProtocolsIsIgnoredWithTheOption', function () {
        var object;
        var warnings = collectWarnings(function () {
            const ESBothProtocols = NativeClass({ ios: { protocols: [TNSBaseProtocol1] } })(
                class ESBothProtocolsObject extends NSObject {
                    static ObjCProtocols = [TNSBaseProtocol2];
                }
            );
            object = new ESBothProtocols();
        });

        expect(object.conformsToProtocol(TNSBaseProtocol1)).toBe(true);
        expect(object.conformsToProtocol(TNSBaseProtocol2)).toBe(false);
        expect(warnings).toEqual(['NativeClass: class "ESBothProtocolsObject" has a static ObjCProtocols, which is ignored ' +
            'because NativeClass({ ios: { protocols } }) sets its protocols. Remove it.']);
    });

    it('ESClassStaticObjCExposedMethodsIsIgnoredWithTheOption', function () {
        var object;
        var warnings = collectWarnings(function () {
            const ESBothExposed = NativeClass({ ios: { exposedMethods: { voidSelector: { returns: interop.types.void } } } })(
                class ESBothExposedObject extends NSObject {
                    static ObjCExposedMethods = { staticOnlySelector: { returns: interop.types.void } };

                    voidSelector() {
                        TNSLog('voidSelector called');
                    }
                    staticOnlySelector() {
                    }
                }
            );
            object = new ESBothExposed();
        });

        TNSTestNativeCallbacks.inheritanceVoidSelector(object);
        expect(TNSGetOutput()).toBe('voidSelector called');
        expect(object.respondsToSelector('staticOnlySelector')).toBe(false);
        expect(warnings).toEqual(['NativeClass: class "ESBothExposedObject" has a static ObjCExposedMethods, which is ignored ' +
            'because NativeClass({ ios: { exposedMethods } }) sets its exposed methods. Remove it.']);
    });

    it('ESClassFailedOptionReadIsCatchable', function () {
        class ESThrowingStaticObject extends NSObject {
            static get ObjCExposedMethods() {
                throw new Error('static read failed');
            }
        }

        expect(function () {
            new ESThrowingStaticObject();
        }).toThrowError(/static read failed/);
        // Nothing was registered, so the next use fails the same way
        expect(NSClassFromString('ESThrowingStaticObject')).toBeNull();
        expect(function () {
            NSStringFromClass(ESThrowingStaticObject);
        }).toThrowError(/static read failed/);
    });

    it('ESClassUseDuringRegistrationThrows', function () {
        var nested;
        class ESReentrantObject extends NSObject {
            static get ObjCExposedMethods() {
                try {
                    NSStringFromClass(ESReentrantObject);
                } catch (e) {
                    nested = e;
                }
                return {};
            }
        }

        var object = new ESReentrantObject();
        expect(nested instanceof TypeError).toBe(true);
        expect(nested.message).toMatch(/"ESReentrantObject" was used by code that runs while it is being registered/);
        // One class, under its own name
        expect(NSStringFromClass(object.class())).toBe('ESReentrantObject');
        expect(NSClassFromString('ESReentrantObject1')).toBeNull();
    });

    it('ESClassWarningHandlerSeesTheRegisteredClass', function () {
        class ESWarnReentrantObject extends NSObject {
            static ObjCProtocols = [];
        }
        NativeClass(ESWarnReentrantObject);

        var seen = [];
        var previousWarn = console.warn;
        console.warn = function () {
            seen.push(NSStringFromClass(ESWarnReentrantObject));
        };
        try {
            new ESWarnReentrantObject();
        } finally {
            console.warn = previousWarn;
        }

        expect(seen).toEqual(['ESWarnReentrantObject']);
        expect(NSClassFromString('ESWarnReentrantObject1')).toBeNull();
    });

    it('ESClassParentWarningHandlerSeesTheRegisteredSubclass', function () {
        class ESWarnParentObject extends NSObject {
            static ObjCProtocols = [];
        }
        NativeClass(ESWarnParentObject);
        class ESWarnChildObject extends ESWarnParentObject {
        }
        NativeClass(ESWarnChildObject);

        // Only the parent warns, and its handler registers the subclass
        var fromHandler = [];
        var previousWarn = console.warn;
        console.warn = function () {
            fromHandler.push(ESWarnChildObject.new());
        };
        var object;
        try {
            object = new ESWarnChildObject();
        } finally {
            console.warn = previousWarn;
        }

        expect(fromHandler.length).toBe(1);
        expect(NSClassFromString('ESWarnChildObject1')).toBeNull();
        expect(NSStringFromClass(object.class())).toBe('ESWarnChildObject');
        expect(fromHandler[0].isMemberOfClass(ESWarnChildObject)).toBe(true);
        expect(object.isMemberOfClass(ESWarnChildObject)).toBe(true);
    });

    it('ESClassInvalidProtocolThrows', function () {
        const ESNotAProtocol = NativeClass({ ios: { protocols: [NSObject] } })(
            class ESNotAProtocolObject extends NSObject {}
        );
        expect(function () {
            new ESNotAProtocol();
        }).toThrowError(TypeError, /class "ESNotAProtocolObject" lists NSObject among its protocols, which is not an Objective-C protocol/);
        expect(NSClassFromString('ESNotAProtocolObject')).toBeNull();

        class ESUndefinedProtocolObject extends TNSBaseInterface {
            static ObjCProtocols = [undefined];
        }
        // Every way of first using a class reports it
        expect(function () {
            ESUndefinedProtocolObject.alloc();
        }).toThrowError(TypeError, /lists undefined among its protocols/);
        expect(function () {
            ESUndefinedProtocolObject.new();
        }).toThrowError(TypeError, /lists undefined among its protocols/);
        expect(function () {
            return ESUndefinedProtocolObject.baseProperty;
        }).toThrowError(TypeError, /lists undefined among its protocols/);
        expect(function () {
            NSStringFromClass(ESUndefinedProtocolObject);
        }).toThrowError(TypeError, /lists undefined among its protocols/);
        expect(NSClassFromString('ESUndefinedProtocolObject')).toBeNull();
    });

    it('ESClassInvalidExposedMethodThrows', function () {
        function registering(exposedMethods) {
            const ESInvalidExposed = NativeClass({ ios: { exposedMethods: exposedMethods } })(
                class ESInvalidExposedObject extends NSObject {
                    foo() {}
                    ['update:'](value) {}
                }
            );
            return function () {
                new ESInvalidExposed();
            };
        }

        expect(registering({ foo: { params: [] } }))
            .toThrowError(TypeError, /exposed method "foo" of class "ESInvalidExposedObject" has an invalid `returns`/);
        expect(registering({ 'update:': { returns: interop.types.void, params: [{}] } }))
            .toThrowError(TypeError, /exposed method "update:" of class "ESInvalidExposedObject" has an invalid `params\[0\]`/);
        expect(registering({ 'update:': { returns: interop.types.void, params: interop.types.id } }))
            .toThrowError(TypeError, /has an invalid `params`: expected an array/);
        expect(registering({ 'update:': { returns: interop.types.void, params: [interop.types.void] } }))
            .toThrowError(TypeError, /exposed method "update:" of class "ESInvalidExposedObject" has `void` as `params\[0\]`/);
        expect(registering({ 'update:': { returns: interop.types.void } }))
            .toThrowError(TypeError, /exposed method "update:" of class "ESInvalidExposedObject" lists 0 `params` for a selector with 1 colon:/);
        expect(NSClassFromString('ESInvalidExposedObject')).toBeNull();

        class ESInvalidStaticExposedObject extends NSObject {
            static ObjCExposedMethods = { foo: 5 };
            foo() {}
        }
        expect(function () {
            new ESInvalidStaticExposedObject();
        }).toThrowError(TypeError, /exposed method "foo" of class "ESInvalidStaticExposedObject" must be an object/);

        expect(function () {
            NativeClass({ ios: { exposedMethods: [] } })(class ESArrayExposed extends NSObject {});
        }).toThrowError(TypeError, /`ios.exposedMethods` must map method names/);
    });

    it('ESClassExposedMethodParamsFitTheCallback', function () {
        var params = [];
        for (var i = 0; i < 256; i++) {
            params.push(interop.types.id);
        }
        expect(function () {
            NativeClass({
                ios: { exposedMethods: { manyParams: { returns: interop.types.void, params: params } } }
            })(class ESTooManyParamsOption extends NSObject {
                manyParams() {}
            });
        }).toThrowError(TypeError, /exposed method "manyParams" lists 256 `params`; at most 255 are supported/);

        // Checked from the length, before anything is copied
        expect(function () {
            NativeClass({
                ios: { exposedMethods: { manyParams: { returns: interop.types.void, params: new Array(1000000) } } }
            })(class ESSparseParamsOption extends NSObject {});
        }).toThrowError(TypeError, /lists 1000000 `params`/);

        class ESTooManyParamsObject extends NSObject {
            static ObjCExposedMethods = { manyParams: { returns: interop.types.void, params: params } };
            manyParams() {}
        }
        expect(function () {
            new ESTooManyParamsObject();
        }).toThrowError(TypeError, /exposed method "manyParams" of class "ESTooManyParamsObject" lists 256 `params`; at most 255 are supported/);
        expect(NSClassFromString('ESTooManyParamsObject')).toBeNull();
    });

    it('NativeClassReadsEachOptionOnce', function () {
        var nameReads = 0;
        var options = {
            eager: true,
            get name() {
                nameReads++;
                return nameReads === 1 ? 'ESNameReadOnce' : undefined;
            }
        };
        NativeClass(options)(class ESNameReadOnceObject extends NSObject {});
        expect(nameReads).toBe(1);
        expect(NSClassFromString('ESNameReadOnce')).not.toBeNull();

        // A getter that appends while the array is copied does not extend the copy
        var protocols = [];
        Object.defineProperty(protocols, 0, {
            get: function () {
                protocols.push('late');
                return TNSBaseProtocol1;
            },
            enumerable: true,
            configurable: true
        });
        const ESAppended = NativeClass({ ios: { protocols: protocols } })(
            class ESAppendedProtocolsObject extends NSObject {});
        expect(new ESAppended().conformsToProtocol(TNSBaseProtocol1)).toBe(true);
    });

    it('ESClassLeafInstallsAnIteratorItsParentGainedAfterRegistering', function () {
        class ESLateIterableBase extends NSObject {
        }
        new ESLateIterableBase();
        ESLateIterableBase.prototype[Symbol.iterator] = function* () {
            yield 'a';
            yield 'b';
        };
        class ESLateIterableLeaf extends ESLateIterableBase {
        }

        TNSIterableConsumer.consumeIterable(new ESLateIterableLeaf());
        expect(TNSGetOutput()).toBe('ab');
        expect(ESLateIterableLeaf.conformsToProtocol(NSFastEnumeration)).toBe(true);
    });

    it('ESClassNativeEnumerationIteratesTheEnumeratedInstance', function () {
        class ESStatefulIterable extends NSObject {
            items = [];
            *[Symbol.iterator]() {
                yield* this.items;
            }
        }
        class ESStatefulIterableLeaf extends ESStatefulIterable {
        }
        const own = new ESStatefulIterable();
        own.items = ['x', 'y'];
        TNSIterableConsumer.consumeIterable(own);
        expect(TNSGetOutput()).toBe('xy');
        TNSClearOutput();

        const inherited = new ESStatefulIterableLeaf();
        inherited.items = ['z'];
        TNSIterableConsumer.consumeIterable(inherited);
        expect(TNSGetOutput()).toBe('z');
        TNSClearOutput();

        class ESLateStatefulBase extends NSObject {
            label = 'late';
        }
        new ESLateStatefulBase();
        ESLateStatefulBase.prototype[Symbol.iterator] = function* () {
            yield this.label;
        };
        class ESLateStatefulLeaf extends ESLateStatefulBase {
        }
        TNSIterableConsumer.consumeIterable(new ESLateStatefulLeaf());
        expect(TNSGetOutput()).toBe('late');
    });

    it('ESClassInstallsTheExposedSignatureItValidated', function () {
        var reads = 0;
        var paramReads = 0;
        var params = [];
        Object.defineProperty(params, 0, {
            get: function () {
                paramReads++;
                return paramReads === 1 ? interop.types.id : undefined;
            },
            enumerable: true
        });
        var signature = {
            get returns() {
                reads++;
                return reads === 1 ? interop.types.void : undefined;
            }
        };
        var received;
        class ESReadOnceSignatureObject extends NSObject {
            static ObjCExposedMethods = { voidSelector: signature, 'methodWithParam:': { returns: interop.types.void, params: params } };

            voidSelector() {
                TNSLog('voidSelector called');
            }
            ['methodWithParam:'](value) {
                received = value;
            }
        }
        NativeClass(ESReadOnceSignatureObject);

        var object;
        collectWarnings(function () {
            object = new ESReadOnceSignatureObject();
        });

        TNSTestNativeCallbacks.inheritanceVoidSelector(object);
        expect(TNSGetOutput()).toBe('voidSelector called');
        object.performSelectorWithObject('methodWithParam:', 'value');
        expect(received).toBe('value');
        expect(reads).toBe(1);
        expect(paramReads).toBe(1);
    });

    it('ESClassFailedImplementationReadIsCatchable', function () {
        var fail = true;
        const ESThrowingImplementation = NativeClass({
            ios: { exposedMethods: { voidSelector: { returns: interop.types.void } } }
        })(class ESThrowingImplementationObject extends NSObject {
            get voidSelector() {
                if (fail) {
                    throw new Error('implementation read failed');
                }
                return function () {
                    TNSLog('voidSelector called');
                };
            }
        });
        class ESThrowingIteratorObject extends NSObject {
            get [Symbol.iterator]() {
                throw new Error('iterator read failed');
            }
        }
        NativeClass(ESThrowingIteratorObject);

        expect(function () {
            new ESThrowingImplementation();
        }).toThrowError(/implementation read failed/);
        expect(NSClassFromString('ESThrowingImplementationObject')).toBeNull();
        expect(function () {
            new ESThrowingIteratorObject();
        }).toThrowError(/iterator read failed/);
        expect(NSClassFromString('ESThrowingIteratorObject')).toBeNull();

        // Nothing was registered, so a later use claims the name
        fail = false;
        var object = new ESThrowingImplementation();
        expect(NSStringFromClass(object.class())).toBe('ESThrowingImplementationObject');
        TNSTestNativeCallbacks.inheritanceVoidSelector(object);
        expect(TNSGetOutput()).toBe('voidSelector called');
    });

    it('ESClassExposedMethodNamedProto', function () {
        const ESProtoOption = NativeClass({
            ios: { exposedMethods: { ['__proto__']: { returns: interop.types.void } } }
        })(class ESProtoOptionObject extends NSObject {
            ['__proto__']() {}
        });
        class ESProtoStaticObject extends NSObject {
            static ObjCExposedMethods = { ['__proto__']: { returns: interop.types.void } };
            ['__proto__']() {}
        }

        expect(new ESProtoOption().respondsToSelector('__proto__')).toBe(true);
        expect(new ESProtoStaticObject().respondsToSelector('__proto__')).toBe(true);
    });

    it('ESClassExposesAMethodItsJSBaseImplements', function () {
        class ESExposeBaseObject extends NSObject {
            voidSelector() {
                TNSLog('inherited voidSelector called');
            }
        }
        const ESExposeLeaf = NativeClass({
            ios: { exposedMethods: { voidSelector: { returns: interop.types.void } } }
        })(class ESExposeLeafObject extends ESExposeBaseObject {});

        expect(new ESExposeBaseObject().respondsToSelector('voidSelector')).toBe(false);
        TNSTestNativeCallbacks.inheritanceVoidSelector(new ESExposeLeaf());
        expect(TNSGetOutput()).toBe('inherited voidSelector called');
    });

    it('ESClassAdoptsAProtocolItsJSBaseImplements', function () {
        class ESProtocolBaseObject extends NSObject {
            baseProtocolMethod1() {
                TNSLog('baseProtocolMethod1 called');
            }
            baseProtocolMethod2() {
                TNSLog('baseProtocolMethod2 called');
            }
        }
        const ESProtocolLeaf = NativeClass({ ios: { protocols: [TNSBaseProtocol2] } })(
            class ESProtocolLeafObject extends ESProtocolBaseObject {}
        );

        TNSTestNativeCallbacks.protocolImplementationProtocolInheritance(new ESProtocolLeaf());
        expect(TNSGetOutput()).toBe('baseProtocolMethod1 called' +
            'baseProtocolMethod2 called');
    });

    it('ESClassBackgroundRetainFollowsTheRetainCount', function (done) {
        class ESBackgroundRetainObject extends NSObject {
        }

        function scrub(n) {
            return n > 0 ? scrub(n - 1) + n : 0;
        }

        // Retained on another thread, then released on this one before the runtime thread
        // handles the retain: the wrapper is not left protected, so it is collected.
        var makers = {
            'new': function () { return new ESBackgroundRetainObject(); },
            'alloc().init()': function () { return ESBackgroundRetainObject.alloc().init(); },
        };
        var tables = {};
        Object.keys(makers).forEach(function (name) {
            var table = NSHashTable.weakObjectsHashTable();
            tables[name] = table;
            (function () {
                var object = makers[name]();
                table.addObject(object);
                expect(TNSTestNativeCallbacks.retainOnBackgroundQueueThenRelease(object))
                    .withContext(name).toBe(1);
            })();
        });

        // Read once, at the end: allObjects retains and releases what it returns, and that
        // release would itself bring a stale protection back in line with the retain count.
        function settle(rounds) {
            scrub(300);
            __collect();
            __collect();
            setTimeout(function () {
                if (rounds > 1) {
                    settle(rounds - 1);
                    return;
                }
                var alive = Object.keys(tables).filter(function (name) {
                    return tables[name].allObjects.count !== 0;
                });
                expect(alive).toEqual([]);
                done();
            }, 10);
        }
        // The retain's task runs on the event loop's internal lane, not necessarily before the
        // next timer; collecting before it runs would find nothing left to protect.
        setTimeout(function () {
            settle(5);
        }, 100);
    });

    it('ESClassExposedMethods', function () {
        class ESExposedObject extends NSObject {
            static ObjCExposedMethods = {
                'voidSelector': { returns: interop.types.void },
                'variadicSelector:x:': { returns: NSObject, params: [NSString, interop.types.int32] }
            };

            voidSelector() {
                TNSLog('voidSelector called');
            }
            ['variadicSelector:x:'](a, b) {
                TNSLog('variadicSelector:' + a + ' x:' + b + ' called');
                return a;
            }
        }

        var object = new ESExposedObject();
        TNSTestNativeCallbacks.inheritanceVoidSelector(object);
        expect(TNSTestNativeCallbacks.inheritanceVariadicSelector(object)).toBe('native');
        expect(TNSGetOutput()).toBe('voidSelector called' +
            'variadicSelector:native x:9 called');
    });

    it('ESClassDescriptionOverrideFromNative', function () {
        class ESDescriptionObject extends NSObject {
            get description() {
                return 'js description';
            }
        }

        // Throws (native assert) if [object description] does not dispatch to the JS getter
        TNSTestNativeCallbacks.apiDescriptionOverride(new ESDescriptionObject());
    });

    // What inheritanceMethodCalls logs for `object`: a plain TNSDerivedInterface's output,
    // with each overridden method's line replaced by the chain the override logs.
    function expectedInheritanceMethodCalls(overrides) {
        TNSTestNativeCallbacks.inheritanceMethodCalls(TNSDerivedInterface.alloc().init());
        var output = TNSGetOutput();
        TNSClearOutput();
        Object.keys(overrides).forEach(function (selector) {
            var line = 'instance ' + selector + ' called';
            expect(output.split(line).length).toBe(2);
            output = output.replace(line, overrides[selector] + line);
        });
        return output;
    }

    it('ESClassMultiLevelInheritance', function () {
        class ESLevelA extends TNSDerivedInterface {
            baseMethod() {
                TNSLog('A baseMethod called');
                super.baseMethod();
            }
            derivedMethod() {
                TNSLog('A derivedMethod called');
                super.derivedMethod();
            }
        }

        class ESLevelB extends ESLevelA {
            baseMethod() {
                TNSLog('B baseMethod called');
                super.baseMethod();
            }
        }

        var b = new ESLevelB();
        expect(b instanceof ESLevelB).toBe(true);
        expect(b instanceof ESLevelA).toBe(true);
        expect(b instanceof TNSDerivedInterface).toBe(true);

        b.baseMethod();
        b.derivedMethod();
        expect(TNSGetOutput()).toBe('B baseMethod called' +
            'A baseMethod called' +
            'instance baseMethod called' +
            'A derivedMethod called' +
            'instance derivedMethod called');
        TNSClearOutput();

        // The intermediate class works standalone too, with its own registration
        var a = new ESLevelA();
        expect(a instanceof ESLevelA).toBe(true);
        expect(a instanceof ESLevelB).toBe(false);
        a.baseMethod();
        expect(TNSGetOutput()).toBe('A baseMethod called' +
            'instance baseMethod called');
    });

    it('ESClassMultiLevelMirrorsObjectiveCHierarchy', function () {
        class ESMirrorA extends TNSDerivedInterface {
            baseMethod() {
                TNSLog('A baseMethod called');
                super.baseMethod();
            }
            derivedMethod() {
                TNSLog('A derivedMethod called');
                super.derivedMethod();
            }
        }

        class ESMirrorB extends ESMirrorA {
            baseMethod() {
                TNSLog('B baseMethod called');
                super.baseMethod();
            }
        }

        var b = new ESMirrorB();
        expect(NSStringFromClass(b.class())).toBe('ESMirrorB');
        expect(NSStringFromClass(ESMirrorB.superclass())).toBe('ESMirrorA');
        expect(b.isKindOfClass(ESMirrorA)).toBe(true);
        expect(b.isKindOfClass(TNSDerivedInterface)).toBe(true);

        // Objective-C dispatch reaches each JS level once, and every super call lands one level up
        var expected = expectedInheritanceMethodCalls({
            baseMethod: 'B baseMethod called' + 'A baseMethod called',
            derivedMethod: 'A derivedMethod called'
        });
        TNSTestNativeCallbacks.inheritanceMethodCalls(b);
        expect(TNSGetOutput()).toBe(expected);
    });

    it('ESClassThreeLevelSuperChain', function () {
        class ESChainA extends TNSDerivedInterface {
            baseMethod() {
                TNSLog('A baseMethod called');
                super.baseMethod();
            }
        }
        class ESChainB extends ESChainA {
        }
        class ESChainC extends ESChainB {
            baseMethod() {
                TNSLog('C baseMethod called');
                super.baseMethod();
            }
        }

        var c = new ESChainC();
        expect(c.isKindOfClass(ESChainB)).toBe(true);
        expect(c.isKindOfClass(ESChainA)).toBe(true);

        c.baseMethod();
        expect(TNSGetOutput()).toBe('C baseMethod called' +
            'A baseMethod called' +
            'instance baseMethod called');
        TNSClearOutput();

        var expected = expectedInheritanceMethodCalls({
            baseMethod: 'C baseMethod called' + 'A baseMethod called'
        });
        TNSTestNativeCallbacks.inheritanceMethodCalls(c);
        expect(TNSGetOutput()).toBe(expected);
    });

    it('ESClassPlainJsSubclassUnaffected', function () {
        class PlainBase {
        }
        class PlainDerived extends PlainBase {
        }

        // Classes with no native type in their prototype chain stay plain JS
        var object = new PlainDerived();
        expect(object instanceof PlainDerived).toBe(true);
        expect(object instanceof PlainBase).toBe(true);
    });

    it('ESClassExtendingLegacyExtendClass', function () {
        var LegacyBase = TNSDerivedInterface.extend({
            baseMethod: function () {
                TNSLog('legacy baseMethod called');
                this.super.baseMethod();
            }
        }, { name: 'ESLegacyBaseForChaining' });

        class ESFromLegacy extends LegacyBase {
            baseMethod() {
                TNSLog('es baseMethod called');
                super.baseMethod();
            }
        }

        var object = new ESFromLegacy();
        expect(object instanceof LegacyBase).toBe(true);
        expect(object.isKindOfClass(LegacyBase)).toBe(true);
        expect(NSStringFromClass(ESFromLegacy.superclass())).toBe('ESLegacyBaseForChaining');

        object.baseMethod();
        expect(TNSGetOutput()).toBe('es baseMethod called' +
            'legacy baseMethod called' +
            'instance baseMethod called');
        TNSClearOutput();

        var expected = expectedInheritanceMethodCalls({
            baseMethod: 'es baseMethod called' + 'legacy baseMethod called'
        });
        TNSTestNativeCallbacks.inheritanceMethodCalls(object);
        expect(TNSGetOutput()).toBe(expected);
    });

    it('NativeClassPlainCallForm', function () {
        expect(typeof global.NativeClass).toBe('function');
        expect(global.NativeClass).toBe(require('ns:interop').NativeClass);

        const ESDecoratedPlain = NativeClass(class ESDecoratedPlainObject extends NSObject {
        });
        var instance = new ESDecoratedPlain();
        expect(instance instanceof ESDecoratedPlain).toBe(true);
        expect(NSStringFromClass(instance.class())).toBe('ESDecoratedPlainObject');
    });

    it('NativeClassProtocolsOption', function () {
        const ESDecoratedProtocols = NativeClass({ ios: { protocols: [TNSBaseProtocol2] } })(
            class ESDecoratedProtocolsObject extends NSObject {
                baseProtocolMethod1() {
                    TNSLog('baseProtocolMethod1 called');
                }
                baseProtocolMethod2() {
                    TNSLog('baseProtocolMethod2 called');
                }
            }
        );

        var object = new ESDecoratedProtocols();
        TNSTestNativeCallbacks.protocolImplementationProtocolInheritance(object);
        expect(TNSGetOutput()).toBe('baseProtocolMethod1 called' +
            'baseProtocolMethod2 called');
    });

    it('NativeClassProtocolsInheritedBySubclass', function () {
        const ESProtocolsBase = NativeClass({ ios: { protocols: [TNSBaseProtocol2] } })(
            class ESProtocolsBaseObject extends NSObject {
                baseProtocolMethod1() {
                    TNSLog('base baseProtocolMethod1 called');
                }
            }
        );
        // The subclass declares no protocols, yet its overrides still get the protocol's signatures
        const ESProtocolsLeaf = NativeClass(class ESProtocolsLeafObject extends ESProtocolsBase {
            baseProtocolMethod1() {
                TNSLog('baseProtocolMethod1 called');
            }
            baseProtocolMethod2() {
                TNSLog('baseProtocolMethod2 called');
            }
        });

        var object = new ESProtocolsLeaf();
        expect(object.conformsToProtocol(TNSBaseProtocol2)).toBe(true);
        TNSTestNativeCallbacks.protocolImplementationProtocolInheritance(object);
        expect(TNSGetOutput()).toBe('baseProtocolMethod1 called' +
            'baseProtocolMethod2 called');
    });

    it('NativeClassExposedMethodsOption', function () {
        const ESDecoratedExposed = NativeClass({
            ios: {
                exposedMethods: {
                    'voidSelector': { returns: interop.types.void }
                }
            }
        })(class ESDecoratedExposedObject extends NSObject {
            voidSelector() {
                TNSLog('voidSelector called');
            }
        });

        var object = new ESDecoratedExposed();
        TNSTestNativeCallbacks.inheritanceVoidSelector(object);
        expect(TNSGetOutput()).toBe('voidSelector called');
    });

    it('NativeClassExposedMethodsAreCopiedWhenDecorated', function () {
        var signature = { returns: NSObject, params: [NSString, interop.types.int32] };
        const ESCopiedSignature = NativeClass({
            ios: { exposedMethods: { 'variadicSelector:x:': signature, gone: undefined } }
        })(class ESCopiedSignatureObject extends NSObject {
            ['variadicSelector:x:'](a, b) {
                TNSLog('variadicSelector:' + a + ' x:' + b + ' called');
                return a;
            }
            gone() {
            }
        });

        // The class registers on first use, after these edits
        signature.returns = interop.types.void;
        signature.params[0] = interop.types.int32;

        var object = new ESCopiedSignature();
        expect(TNSTestNativeCallbacks.inheritanceVariadicSelector(object)).toBe('native');
        expect(TNSGetOutput()).toBe('variadicSelector:native x:9 called');
        // An undefined entry exposes nothing
        expect(object.respondsToSelector('gone')).toBe(false);
    });

    it('NativeClassCopiesNonSpreadableOptionArrays', function () {
        var params = [NSString, interop.types.int32];
        params[Symbol.isConcatSpreadable] = false;
        var protocols = [TNSBaseProtocol1];
        protocols[Symbol.isConcatSpreadable] = false;
        const ESNonSpreadable = NativeClass({
            ios: {
                protocols: protocols,
                exposedMethods: { 'variadicSelector:x:': { returns: NSObject, params: params } }
            }
        })(class ESNonSpreadableObject extends NSObject {
            ['variadicSelector:x:'](a, b) {
                TNSLog('variadicSelector:' + a + ' x:' + b + ' called');
                return a;
            }
        });

        var object = new ESNonSpreadable();
        expect(object.conformsToProtocol(TNSBaseProtocol1)).toBe(true);
        expect(TNSTestNativeCallbacks.inheritanceVariadicSelector(object)).toBe('native');
        expect(TNSGetOutput()).toBe('variadicSelector:native x:9 called');
    });

    it('NativeClassExposedObjectParamsArriveAsJsValues', function () {
        var received = [];
        const ESExposedParams = NativeClass({
            ios: { exposedMethods: { 'take:': { returns: interop.types.void, params: [NSObject] } } }
        })(class ESExposedParamsObject extends NSObject {
            ['take:'](value) {
                received.push(value);
            }
        });

        var object = new ESExposedParams();
        var date = new Date(1700000000000);
        var plain = NSObject.new();
        ['text', 7, true, date, null, plain].forEach(function (value) {
            object.performSelectorWithObject('take:', value);
        });

        expect(received[0]).toBe('text');
        expect(received[1]).toBe(7);
        expect(received[2]).toBe(true);
        expect(received[3] instanceof Date).toBe(true);
        expect(received[3].getTime()).toBe(date.getTime());
        expect(received[4]).toBeNull();
        expect(received[5]).toBe(plain);
    });

    it('NativeClassRejectedOptionsLeaveTheClassUnchanged', function () {
        class ESRejectedOptionsObject extends NSObject {
        }

        expect(function () {
            NativeClass({ name: 'ESRejectedOptionsName', ios: 1 })(ESRejectedOptionsObject);
        }).toThrowError(TypeError, /`ios` must be an object/);
        expect(NSStringFromClass(new ESRejectedOptionsObject().class())).toBe('ESRejectedOptionsObject');
        expect(NSClassFromString('ESRejectedOptionsName')).toBeNull();
    });

    it('NativeClassNameOption', function () {
        // An explicit name survives minification, which mangles the inferred ctor name
        const ESRenamed = NativeClass({ name: 'ESExplicitlyNamedObject' })(
            class WouldBeMangled extends NSObject {
            }
        );

        var object = new ESRenamed();
        expect(NSStringFromClass(object.class())).toBe('ESExplicitlyNamedObject');
        expect(NSClassFromString('ESExplicitlyNamedObject')).toBe(ESRenamed);
    });

    it('NativeClassEagerOption', function () {
        const ESEager = NativeClass({ eager: true, name: 'ESEagerlyRegistered' })(
            class ESEagerSource extends NSObject {
            }
        );

        // Registered at definition time, with no instance and no other native touch,
        // so name-based native lookup (storyboards, NSClassFromString) resolves it
        expect(NSClassFromString('ESEagerlyRegistered')).toBe(ESEager);
    });

    it('NativeClassLegacyDecoratorEmit', function () {
        // What TypeScript emits for `@NativeClass({...})` with experimentalDecorators
        class ESLegacyDecorated extends NSObject {
            baseProtocolMethod1() {
                TNSLog('baseProtocolMethod1 called');
            }
            baseProtocolMethod2() {
                TNSLog('baseProtocolMethod2 called');
            }
        }
        var Decorated = __decorate([NativeClass({ ios: { protocols: [TNSBaseProtocol2] } })], ESLegacyDecorated);

        var object = new Decorated();
        TNSTestNativeCallbacks.protocolImplementationProtocolInheritance(object);
        expect(TNSGetOutput()).toBe('baseProtocolMethod1 called' +
            'baseProtocolMethod2 called');
    });

    it('NativeClassMissingDecoratorWarnsOncePerClass', function () {
        var warnings = [];
        var previousWarn = console.warn;
        console.warn = function (message) {
            warnings.push(String(message));
        };
        try {
            class ESUndecoratedBase extends NSObject {
            }
            const ESDecoratedOnUndecorated = NativeClass(class ESDecoratedOnUndecoratedObject extends ESUndecoratedBase {
            });
            class ESUndecoratedOnDecorated extends ESDecoratedOnUndecorated {
            }

            new ESUndecoratedOnDecorated();
            new ESUndecoratedOnDecorated();
            new ESUndecoratedBase();
        } finally {
            console.warn = previousWarn;
        }

        // A decorated base does not cover its subclasses, and each class warns at registration only
        expect(warnings.length).toBe(2);
        expect(warnings.some(function (w) { return w.indexOf('"ESUndecoratedBase"') !== -1; })).toBe(true);
        expect(warnings.some(function (w) { return w.indexOf('"ESUndecoratedOnDecorated"') !== -1; })).toBe(true);
        expect(warnings.every(function (w) { return w.indexOf('NativeClass, imported from "ns:interop"') !== -1; })).toBe(true);
    });

    it('NativeClassRejectsTopLevelPlatformOptions', function () {
        expect(function () {
            NativeClass({ protocols: [TNSBaseProtocol2] });
        }).not.toThrow();
        expect(function () {
            NativeClass({ protocols: [TNSBaseProtocol2] })(class ESTopLevelProtocols extends NSObject {});
        }).toThrowError(TypeError, /ios: \{ protocols, exposedMethods \}/);
        expect(function () {
            NativeClass({ exposedMethods: {} })(class ESTopLevelExposed extends NSObject {});
        }).toThrowError(TypeError, /ios: \{ protocols, exposedMethods \}/);
    });

    it('NativeClassIgnoresOtherPlatformsOptions', function () {
        const ESOtherPlatform = NativeClass({ android: { interfaces: [] } })(
            class ESOtherPlatformObject extends NSObject {
            }
        );
        expect(NSStringFromClass(new ESOtherPlatform().class())).toBe('ESOtherPlatformObject');
    });

    it('NativeClassIdOption', function () {
        const ESWithId = NativeClass({ id: 'tests/ESClassTests.js#ESWithIdObject' })(
            class ESWithIdObject extends NSObject {
            }
        );
        // Reserved for tooling: accepted, and it changes neither the class nor its name.
        expect(NSStringFromClass(new ESWithId().class())).toBe('ESWithIdObject');

        expect(function () {
            NativeClass({ id: 42 })(class ESNumericId extends NSObject {});
        }).toThrowError(TypeError, /`id` must be a string/);
    });

    it('NativeClassStandardDecoratorEmit', function () {
        // What a TC39 class decorator is handed: (value, context). Class decorators run
        // before static field initializers, so eager registration defers via addInitializer.
        var initializers = [];
        var context = {
            kind: 'class',
            name: 'ESStandardDecorated',
            addInitializer: function (fn) { initializers.push(fn); }
        };

        class ESStandardDecorated extends NSObject {
        }

        var result = NativeClass({ eager: true, name: 'ESStandardDecoratedNamed' })(
            ESStandardDecorated, context);
        expect(result).toBe(ESStandardDecorated);

        // Deferred, not run yet
        expect(initializers.length).toBe(1);
        expect(NSClassFromString('ESStandardDecoratedNamed')).toBeNull();

        initializers[0].call(ESStandardDecorated);
        expect(NSClassFromString('ESStandardDecoratedNamed')).toBe(ESStandardDecorated);
    });

    it('NativeClassEagerRequiresANativeBase', function () {
        expect(function () {
            NativeClass({ eager: true })(class ESEagerPlain {});
        }).toThrowError(TypeError, /class "ESEagerPlain" does not extend an Objective-C class/);
    });

    it('NativeClassCopiesOptionArraysPastTamperedIntrinsics', function () {
        var seen = [];
        Object.defineProperty(Array.prototype, 0, {
            set: function (value) { seen.push(value); },
            configurable: true
        });
        var lengthReads = 0;
        var protocols = new Proxy([TNSBaseProtocol1], {
            get: function (target, key) {
                if (key === 'length') {
                    lengthReads++;
                    return { valueOf: function () { return lengthReads === 1 ? 1 : 5; } };
                }
                return target[key];
            }
        });
        var ESTampered;
        try {
            ESTampered = NativeClass({ ios: { protocols: protocols } })(
                class ESTamperedIntrinsicsObject extends NSObject {});
        } finally {
            delete Array.prototype[0];
        }
        expect(seen).toEqual([]);
        expect(lengthReads).toBe(1);
        expect(new ESTampered().conformsToProtocol(TNSBaseProtocol1)).toBe(true);
    });

    it('NativeClassStandardDecoratorEagerRegistersTheDecoratedClass', function () {
        var initializers = [];
        var context = {
            kind: 'class',
            name: 'ESStandardReplaced',
            addInitializer: function (fn) { initializers.push(fn); }
        };

        class ESStandardReplaced extends NSObject {
        }
        NativeClass({ eager: true })(ESStandardReplaced, context);
        // An outer decorator returned a subclass, which becomes the initializers' `this`
        class ESStandardReplacement extends ESStandardReplaced {
        }

        var warnings = collectWarnings(function () {
            initializers[0].call(ESStandardReplacement);
        });

        expect(NSClassFromString('ESStandardReplaced')).toBe(ESStandardReplaced);
        expect(NSClassFromString('ESStandardReplacement')).toBeNull();
        expect(warnings.filter(function (w) { return w.indexOf('not decorated') !== -1; })).toEqual([]);
    });

    it('NativeClassStandardDecoratorNameWinsOverALaterStatic', function () {
        var initializers = [];
        var context = {
            kind: 'class',
            name: 'ESStandardNamedField',
            addInitializer: function (fn) { initializers.push(fn); }
        };

        class ESStandardNamedField extends NSObject {
        }
        NativeClass({ name: 'ESStandardRequestedName', eager: true })(ESStandardNamedField, context);
        // A static field is defined after the decorator has run
        Object.defineProperty(ESStandardNamedField, 'ObjCClassName', {
            value: 'ESStandardFieldName', writable: true, enumerable: true, configurable: true
        });
        initializers[0].call(ESStandardNamedField);

        expect(NSClassFromString('ESStandardRequestedName')).toBe(ESStandardNamedField);
        expect(NSClassFromString('ESStandardFieldName')).toBeNull();
    });

    it('NativeClassStandardDecoratorOptionsWinOverLaterStatics', function () {
        var initializers = [];
        var context = {
            kind: 'class',
            name: 'ESStandardProtocols',
            addInitializer: function (fn) { initializers.push(fn); }
        };

        class ESStandardProtocols extends NSObject {
        }

        var object;
        var warnings = collectWarnings(function () {
            NativeClass({ eager: true, ios: { protocols: [TNSBaseProtocol1] } })(ESStandardProtocols, context);
            // A static field is defined after the decorator has run
            Object.defineProperty(ESStandardProtocols, 'ObjCProtocols', {
                value: [TNSBaseProtocol2], writable: true, enumerable: true, configurable: true
            });
            initializers[0].call(ESStandardProtocols);
            object = new ESStandardProtocols();
        });

        expect(object.conformsToProtocol(TNSBaseProtocol1)).toBe(true);
        expect(object.conformsToProtocol(TNSBaseProtocol2)).toBe(false);
        expect(warnings.length).toBe(1);
        expect(warnings[0]).toContain('static ObjCProtocols, which is ignored');
    });
});
