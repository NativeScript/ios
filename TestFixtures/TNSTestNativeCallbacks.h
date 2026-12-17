#include "Api/TNSApi.h"
#include "Interfaces/TNSInheritance.h"
#include "Marshalling/TNSRecords.h"

@interface TNSTestNativeCallbacks : NSObject

+ (void)inheritanceMethodCalls:(TNSDerivedInterface*)derivedInterface;

+ (void)inheritanceConstructorCalls:(Class)JSDerivedInterface;

+ (void)inheritancePropertyCalls:(TNSDerivedInterface*)object;

+ (void)inheritanceVoidSelector:(id)object;

+ (id)inheritanceVariadicSelector:(id)object;

+ (void)inheritanceOptionalProtocolMethodsAndCategories:(TNSIDerivedInterface*)object;

+ (void)apiCustomGetterAndSetter:(TNSApi*)object;

+ (void)apiOverrideWithCustomGetterAndSetter:(TNSApi*)object;

+ (void)apiReadonlyPropertyInProtocolAndOverrideWithSetterInInterface:(UIView*)object;

+ (void)apiDescriptionOverride:(id)object;

+ (void)apiNSErrorOverride:(TNSApi*)object;

+ (void)apiNSErrorExpose:(TNSApi*)object;

+ (void)protocolImplementationMethods:(id<TNSBaseProtocol1, NSObject>)object;

+ (void)categoryProtocolImplementationMethods:(id<TNSBaseCategoryProtocol1, NSObject>)object;

+ (void)protocolImplementationProtocolInheritance:(id<TNSBaseProtocol2, NSObject>)object;

+ (void)protocolImplementationOptionalMethods:(id<TNSBaseProtocol2, NSObject>)object;

+ (void)protocolImplementationProperties:(id<TNSBaseProtocol1, NSObject>)object;

+ (BOOL)protocolWithNameConflict:(id<TNSPropertyMethodConflictProtocol, NSObject>)object;

+ (TNSSimpleStruct)recordsSimpleStruct:(TNSSimpleStruct)object;

+ (TNSStruct16)recordsStruct16:(TNSStruct16)object;

+ (TNSStruct24)recordsStruct24:(TNSStruct24)object;

+ (TNSStruct32)recordsStruct32:(TNSStruct32)object;

+ (TNSNestedStruct)recordsNestedStruct:(TNSNestedStruct)object;

+ (TNSStructWithArray)recordsStructWithArray:(TNSStructWithArray)object;

+ (TNSNestedAnonymousStruct)recordsNestedAnonymousStruct:(TNSNestedAnonymousStruct)object;

+ (TNSComplexStruct)recordsComplexStruct:(TNSComplexStruct)object;

+ (void)recordsPointer:(TNSSimpleStruct*)object;

// Reads the pointee back out so callers can assert the marshalled values
// without going through the shared log buffer.
+ (TNSSimpleStruct)recordsPointerEcho:(TNSSimpleStruct*)object;

+ (void)apiNSMutableArrayMethods:(NSMutableArray*)object;

+ (void)apiSwizzle:(TNSSwizzleKlass*)object;

+ (NSString*)callRecursively:(NSString* (^)())block;

+ (NSString*)callOnThread:(NSString* (^)())block;

// Keeps `block` with its own Block_copy and drops that reference from a
// background queue 0-2 ms later, so the last release of a JS-created block can
// land on another thread while JS holds the isolate. `mode` picks the
// releasing queue: 0 a concurrent global queue, 1 a serial queue, 2 like 0 but
// the block is also enqueued on the main operation queue first.
+ (void)keepBlock:(void (^)(void))block releaseMode:(int)mode;

// Keeps a reference to `block` until one of the releaseKeptBlocks methods
// drops every reference kept so far. Shared by all isolates.
+ (void)keepBlockUntilReleased:(void (^)(void))block;

// Drops the kept references on the calling thread and returns how many there
// were.
+ (int)releaseKeptBlocks;

// Drops the kept references on a global queue and waits up to `ms` until the
// last release of every one of those blocks has started. Returns NO on a
// timeout or when nothing was kept.
+ (BOOL)releaseKeptBlocksAwaitingDispose:(int)ms;

// Calls `step` `count` times on the calling thread, each call inside its own
// autorelease pool, so the runtime's autoreleased copy of a block marshalled
// by `step` is gone before the next call. Sleeps 0-3 ms after each call
// without leaving the JS turn, so a release scheduled by `step` can drop a
// block's last reference while this thread still holds the isolate.
+ (void)repeat:(int)count pausingAfter:(void (^)(int))step;

// Runs `work` on a global background queue, then `completion` on the main
// queue.
+ (void)runOnBackgroundQueue:(void (^)(void))work completion:(void (^)(void))completion;

// Sends +class to the class named `name` from a global background queue, so its +initialize runs
// with no JS on the stack, then calls `completion` on the main queue with whether the class exists.
+ (void)initializeClassNamed:(NSString*)name completion:(void (^)(BOOL))completion;

// Retains `object` on a background queue and waits for it, then releases it on
// the calling thread. Returns the retain count the background retain started from.
+ (NSUInteger)retainOnBackgroundQueueThenRelease:(__unsafe_unretained id)object;

// Reads `collection` (an NSArray or NSDictionary) in a tight loop from
// `threads` global-queue threads until `ms` have passed. Those loops hold the
// last references to it, so its final release lands on a background thread
// once they end.
+ (void)query:(id)collection fromThreads:(int)threads forMilliseconds:(int)ms;
// Like query:fromThreads:forMilliseconds:, but walks `collection` with fast
// enumeration, which reads every element against a -count read earlier.
+ (void)walk:(id)collection fromThreads:(int)threads forMilliseconds:(int)ms;
// Like query:fromThreads:forMilliseconds:, but reads all of `collection` at
// once, as copying it does, into a buffer it checks every entry of.
+ (void)copyEntries:(id)collection fromThreads:(int)threads forMilliseconds:(int)ms;
// How many collections passed to the three methods above are still held.
+ (int)queriesInFlight;
// The first object `dictionary`'s key enumerator returns, without asking its
// count first as fast enumeration does.
+ (id)firstKeyOf:(NSDictionary*)dictionary;
+ (BOOL)array:(NSArray*)array hasNSNullAt:(int)index;
+ (BOOL)dictionary:(NSDictionary*)dictionary hasNilFor:(NSString*)key;
// -componentsJoinedByString: on a copy of `array`, then on `array` itself.
+ (NSArray<NSString*>*)joinsOf:(NSArray*)array;
// What -getObjects:range: writes for `count` elements from `start`.
+ (NSArray*)objectsOf:(NSArray*)array from:(int)start count:(int)count;
// What -getObjects:andKeys:count: writes for `count` entries: each key followed
// by its object.
+ (NSArray*)entriesOf:(NSDictionary*)dictionary count:(int)count;
// Every key `dictionary`'s key enumerator returns, calling `step` with each one
// before asking for the next.
+ (NSArray*)keysOf:(NSDictionary*)dictionary step:(void (^)(NSString*))step;

- (void (^)())getBlock;
- (void (^)())getBlockFromNative;

// Invokes `block` inside @try/@catch and returns the caught NSException, or nil
// when the block completes without raising. Used to observe native exceptions
// escaping from JS through interop.escapeException.
+ (NSException*)invokeBlockCatchingException:(void (^)(void))block;

// Convenience: returns the caught exception's reason, or nil when none was
// raised.
+ (NSString*)invokeAndDescribeException:(void (^)(void))block;

// Returns the JavaScript stack trace associated with `exception` via the
// NSException(NativeScript) category, or nil when unavailable. The category
// lives in the NativeScript framework (loaded in-process at runtime) but is not
// linked by TestFixtures at compile time, so it is invoked via performSelector.
+ (NSString* _Nullable)jsStackTraceForException:(NSException* _Nullable)exception;

// Reads a key from a dictionary natively (exercises the JS-backed
// DictionaryAdapter's objectForKey boundary).
+ (id)dictionaryValueForKey:(NSDictionary*)dictionary key:(NSString*)key;

// How many of the objects read from `array`, or of `dictionary`'s values, are
// still alive once the pool they were read in has drained.
+ (int)elementsOutlivingReadOf:(NSArray*)array;
+ (int)valuesOutlivingReadOf:(NSDictionary*)dictionary;
// Reads `array`'s first element on two threads without retaining it. The first
// thread drains its pool while the second still uses the element. `shared`:
// both read the same object; `outlived`: it was still alive for the second.
+ (void)readFirstOf:(NSArray*)array onTwoThreads:(void (^)(BOOL shared, BOOL outlived))completion;

// Reads a key path from an object natively via KVC (exercises a JS property
// accessor boundary).
+ (id)objectValueForKey:(id)object key:(NSString*)key;

@end
