#import "TNSTestNativeCallbacks.h"
#import <objc/message.h>
#import <stdatomic.h>

#if !defined(UNUSED)
#define UNUSED(variable) (void)variable
#endif

@implementation TNSTestNativeCallbacks

+ (void)inheritanceMethodCalls:(TNSDerivedInterface*)object {
  [object baseMethod];
  [object baseProtocolMethod2];
  [object baseProtocolMethod2Optional];
  [object baseProtocolMethod1];
  [object baseProtocolMethod1Optional];
  [object baseCategoryMethod];
  [object baseCategoryProtocolMethod2];
  [object baseCategoryProtocolMethod2Optional];
  [object baseCategoryProtocolMethod1];
  [object baseCategoryProtocolMethod1Optional];
  [object derivedMethod];
  [object derivedProtocolMethod2];
  [object derivedProtocolMethod2Optional];
  [object derivedProtocolMethod1];
  [object derivedProtocolMethod1Optional];
  [object derivedCategoryMethod];
  [object derivedCategoryProtocolMethod2];
  [object derivedCategoryProtocolMethod2Optional];
  [object derivedCategoryProtocolMethod1];
  [object derivedCategoryProtocolMethod1Optional];
}

+ (void)inheritanceConstructorCalls:(Class)JSDerivedInterface {
  NSAssert([[[JSDerivedInterface alloc] initBaseProtocolMethod1] isKindOfClass:JSDerivedInterface],
           @"initBaseProtocolMethod1 failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseProtocolMethod1Optional]
               isKindOfClass:JSDerivedInterface],
           @"initBaseProtocolMethod1Optional failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseProtocolMethod2] isKindOfClass:JSDerivedInterface],
           @"initBaseProtocolMethod2 failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseProtocolMethod2Optional]
               isKindOfClass:JSDerivedInterface],
           @"initBaseProtocolMethod2Optional failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseMethod] isKindOfClass:JSDerivedInterface],
           @"initBaseMethod failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseCategoryProtocolMethod1]
               isKindOfClass:JSDerivedInterface],
           @"initBaseCategoryProtocolMethod1 failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseCategoryProtocolMethod1Optional]
               isKindOfClass:JSDerivedInterface],
           @"initBaseCategoryProtocolMethod1Optional failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseCategoryProtocolMethod2]
               isKindOfClass:JSDerivedInterface],
           @"initBaseCategoryProtocolMethod2 failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseCategoryProtocolMethod2Optional]
               isKindOfClass:JSDerivedInterface],
           @"initBaseCategoryProtocolMethod2Optional failed");
  NSAssert([[[JSDerivedInterface alloc] initBaseCategoryMethod] isKindOfClass:JSDerivedInterface],
           @"initBaseCategoryMethod failed");
  NSAssert(
      [[[JSDerivedInterface alloc] initDerivedProtocolMethod1] isKindOfClass:JSDerivedInterface],
      @"initDerivedProtocolMethod1 failed");
  NSAssert([[[JSDerivedInterface alloc] initDerivedProtocolMethod1Optional]
               isKindOfClass:JSDerivedInterface],
           @"initDerivedProtocolMethod1Optional failed");
  NSAssert(
      [[[JSDerivedInterface alloc] initDerivedProtocolMethod2] isKindOfClass:JSDerivedInterface],
      @"initDerivedProtocolMethod2 failed");
  NSAssert([[[JSDerivedInterface alloc] initDerivedProtocolMethod2Optional]
               isKindOfClass:JSDerivedInterface],
           @"initDerivedProtocolMethod2Optional failed");
  NSAssert([[[JSDerivedInterface alloc] initDerivedMethod] isKindOfClass:JSDerivedInterface],
           @"initDerivedMethod failed");
  NSAssert([[[JSDerivedInterface alloc] initDerivedCategoryProtocolMethod1]
               isKindOfClass:JSDerivedInterface],
           @"initDerivedCategoryProtocolMethod1 failed");
  NSAssert([[[JSDerivedInterface alloc] initDerivedCategoryProtocolMethod1Optional]
               isKindOfClass:JSDerivedInterface],
           @"initDerivedCategoryProtocolMethod1Optional failed");
  NSAssert([[[JSDerivedInterface alloc] initDerivedCategoryProtocolMethod2]
               isKindOfClass:JSDerivedInterface],
           @"initDerivedCategoryProtocolMethod2 failed");
  NSAssert([[[JSDerivedInterface alloc] initDerivedCategoryProtocolMethod2Optional]
               isKindOfClass:JSDerivedInterface],
           @"initDerivedCategoryProtocolMethod2Optional failed");
  NSAssert(
      [[[JSDerivedInterface alloc] initDerivedCategoryMethod] isKindOfClass:JSDerivedInterface],
      @"initDerivedCategoryMethod failed");
}

+ (void)inheritancePropertyCalls:(TNSDerivedInterface*)object {
  object.baseProtocolProperty1 = 0;
  UNUSED(object.baseProtocolProperty1);
  object.baseProtocolProperty1Optional = 0;
  UNUSED(object.baseProtocolProperty1Optional);
  object.baseProtocolProperty2 = 0;
  UNUSED(object.baseProtocolProperty2);
  object.baseProtocolProperty2Optional = 0;
  UNUSED(object.baseProtocolProperty2Optional);
  object.baseProperty = 0;
  UNUSED(object.baseProperty);
  object.baseCategoryProtocolProperty1 = 0;
  UNUSED(object.baseCategoryProtocolProperty1);
  object.baseCategoryProtocolProperty1Optional = 0;
  UNUSED(object.baseCategoryProtocolProperty1Optional);
  object.baseCategoryProtocolProperty2 = 0;
  UNUSED(object.baseCategoryProtocolProperty2);
  object.baseCategoryProtocolProperty2Optional = 0;
  UNUSED(object.baseCategoryProtocolProperty2Optional);
  object.baseCategoryProperty = 0;
  UNUSED(object.baseCategoryProperty);
  object.derivedProtocolProperty1 = 0;
  UNUSED(object.derivedProtocolProperty1);
  object.derivedProtocolProperty1Optional = 0;
  UNUSED(object.derivedProtocolProperty1Optional);
  object.derivedProtocolProperty2 = 0;
  UNUSED(object.derivedProtocolProperty2);
  object.derivedProtocolProperty2Optional = 0;
  UNUSED(object.derivedProtocolProperty2Optional);
  object.derivedProperty = 0;
  UNUSED(object.derivedProperty);
  object.derivedCategoryProtocolProperty1 = 0;
  UNUSED(object.derivedCategoryProtocolProperty1);
  object.derivedCategoryProtocolProperty1Optional = 0;
  UNUSED(object.derivedCategoryProtocolProperty1Optional);
  object.derivedCategoryProtocolProperty2 = 0;
  UNUSED(object.derivedCategoryProtocolProperty2);
  object.derivedCategoryProtocolProperty2Optional = 0;
  UNUSED(object.derivedCategoryProtocolProperty2Optional);
  object.derivedCategoryProperty = 0;
  UNUSED(object.derivedCategoryProperty);
}

+ (void)inheritanceVoidSelector:(id)object {
  SEL sel = NSSelectorFromString(@"voidSelector");
  NSAssert([object respondsToSelector:sel], @"Object does not respond to selector");
  ((void (*)(id, SEL))objc_msgSend)(object, sel);
}

+ (id)inheritanceVariadicSelector:(id)object {
  SEL sel = NSSelectorFromString(@"variadicSelector:x:");
  NSAssert([object respondsToSelector:sel], @"Object does not respond to selector");
  id result = ((id (*)(id, SEL, NSString*, int))objc_msgSend)(object, sel, @"native", 9);
  return result;
}

+ (void)inheritanceOptionalProtocolMethodsAndCategories:(TNSIDerivedInterface*)object {
  BOOL responds;

  // Base
  [object baseImplementedOptionalMethod];

  responds = [object respondsToSelector:@selector(baseNotImplementedOptionalMethod)];
  NSAssert(!responds, NSStringFromSelector(_cmd));

  [object baseNotImplementedOptionalMethodImplementedInJavaScript];

  [object baseImplementedCategoryMethod];

  responds = [object respondsToSelector:@selector(baseNotImplementedCategoryMethod)];
  NSAssert(!responds, NSStringFromSelector(_cmd));

  [object baseNotImplementedNativeCategoryMethodOverridenInJavaScript];

  // Derived
  [object derivedImplementedOptionalMethod];

  responds = [object respondsToSelector:@selector(derivedNotImplementedOptionalMethod)];
  NSAssert(!responds, NSStringFromSelector(_cmd));

  [object derivedNotImplementedOptionalMethodImplementedInJavaScript];

  [object derivedImplementedCategoryMethod];

  responds = [object respondsToSelector:@selector(derivedNotImplementedCategoryMethod)];
  NSAssert(!responds, NSStringFromSelector(_cmd));

  [object derivedNotImplementedNativeCategoryMethodOverridenInJavaScript];
}

+ (void)apiCustomGetterAndSetter:(TNSApi*)object {
  NSAssert(object.property == 3, NSStringFromSelector(_cmd));
}

+ (void)apiOverrideWithCustomGetterAndSetter:(TNSApi*)object {
  NSAssert(object.property == -6, NSStringFromSelector(_cmd));
}

+ (void)apiReadonlyPropertyInProtocolAndOverrideWithSetterInInterface:(UIView*)object {
  NSAssert(CGRectEqualToRect([object bounds], CGRectMake(10, 20, 30, 40)),
           NSStringFromSelector(_cmd));
}

+ (void)apiDescriptionOverride:(id)object {
  NSAssert([[object description] isEqualToString:@"js description"], NSStringFromSelector(_cmd));
}

+ (void)apiNSErrorOverride:(TNSApi*)object {
  {
    NSError* error = nil;
    NSAssert([object method:0 error:&error] == false, NSStringFromSelector(_cmd));
    NSAssert(error == nil, NSStringFromSelector(_cmd));
  }

  NSAssert([object method:1 error:nil] == false, NSStringFromSelector(_cmd));

  {
    NSError* error = nil;
    NSAssert([object method:1 error:&error] == false, NSStringFromSelector(_cmd));
    TNSLog(error.domain);
  }
}

+ (void)apiNSErrorExpose:(TNSApi*)object {
  {
    NSError* error = nil;
    NSAssert(((BOOL (*)(id, SEL, int, NSError**))objc_msgSend)(
                 object, NSSelectorFromString(@"method:error2:"), 0, &error) == true,
             NSStringFromSelector(_cmd));
    NSAssert(error == nil, NSStringFromSelector(_cmd));
  }

  NSAssert(((BOOL (*)(id, SEL, int, NSError**))objc_msgSend)(
               object, NSSelectorFromString(@"method:error2:"), 1, nil) == false,
           NSStringFromSelector(_cmd));

  {
    NSError* error = nil;
    NSAssert(((BOOL (*)(id, SEL, int, NSError**))objc_msgSend)(
                 object, NSSelectorFromString(@"method:error2:"), 1, &error) == false,
             NSStringFromSelector(_cmd));
    TNSLog(error.domain);
  }
}

+ (void)protocolImplementationMethods:(id<TNSBaseProtocol1, NSObject>)object {
  NSAssert([object conformsToProtocol:@protocol(TNSBaseProtocol1)], NSStringFromSelector(_cmd));
  NSAssert([[object class] conformsToProtocol:@protocol(TNSBaseProtocol1)],
           NSStringFromSelector(_cmd));
  [object baseProtocolMethod1];
}

+ (void)categoryProtocolImplementationMethods:(id<TNSBaseCategoryProtocol1, NSObject>)object {
  NSAssert([object conformsToProtocol:@protocol(TNSBaseCategoryProtocol1)],
           NSStringFromSelector(_cmd));
  NSAssert([[object class] conformsToProtocol:@protocol(TNSBaseCategoryProtocol1)],
           NSStringFromSelector(_cmd));
  [object baseCategoryProtocolMethod1];
}

+ (void)protocolImplementationProtocolInheritance:(id<TNSBaseProtocol2, NSObject>)object {
  NSAssert([object conformsToProtocol:@protocol(TNSBaseProtocol1)], NSStringFromSelector(_cmd));
  NSAssert([[object class] conformsToProtocol:@protocol(TNSBaseProtocol1)],
           NSStringFromSelector(_cmd));
  [object baseProtocolMethod1];

  NSAssert([object conformsToProtocol:@protocol(TNSBaseProtocol2)], NSStringFromSelector(_cmd));
  NSAssert([[object class] conformsToProtocol:@protocol(TNSBaseProtocol2)],
           NSStringFromSelector(_cmd));
  [object baseProtocolMethod2];
}

+ (void)protocolImplementationOptionalMethods:(id<TNSBaseProtocol2, NSObject>)object {
  BOOL responds;

  responds = [object respondsToSelector:@selector(baseProtocolMethod1Optional)];
  NSAssert(responds, NSStringFromSelector(_cmd));
  [object baseProtocolMethod1Optional];

  responds = [object respondsToSelector:@selector(baseProtocolMethod2Optional)];
  NSAssert(!responds, NSStringFromSelector(_cmd));
}

+ (void)protocolImplementationProperties:(id<TNSBaseProtocol1, NSObject>)object {
  object.baseProtocolProperty1 = 0;
  UNUSED(object.baseProtocolProperty1);
  object.baseProtocolProperty1Optional = 0;
  UNUSED(object.baseProtocolProperty1Optional);
}

+ (BOOL)protocolWithNameConflict:(id<TNSPropertyMethodConflictProtocol, NSObject>)object {
  return object.conflict;
}

+ (TNSSimpleStruct)recordsSimpleStruct:(TNSSimpleStruct)object {
  TNSLog([NSString stringWithFormat:@"%d %d", object.x, object.y]);
  return object;
}

+ (TNSStruct16)recordsStruct16:(TNSStruct16)object {
  TNSLog([NSString stringWithFormat:@"%lld %d %d", object.x, object.y, object.z]);
  return object;
}

+ (TNSStruct24)recordsStruct24:(TNSStruct24)object {
  TNSLog([NSString stringWithFormat:@"%lld %d %lld", object.x, object.y, object.z]);
  return object;
}

+ (TNSStruct32)recordsStruct32:(TNSStruct32)object {
  TNSLog([NSString stringWithFormat:@"%lld %lld %lld", object.x, object.y, object.z]);
  return object;
}

+ (TNSNestedStruct)recordsNestedStruct:(TNSNestedStruct)object {
  TNSLog(
      [NSString stringWithFormat:@"%d %d %d %d", object.a.x, object.a.y, object.b.x, object.b.y]);
  return object;
}

+ (TNSStructWithArray)recordsStructWithArray:(TNSStructWithArray)object {
  TNSLog([NSString stringWithFormat:@"%d %d %d %d %d", object.x, object.arr[0], object.arr[1],
                                    object.arr[2], object.arr[3]]);
  return object;
}

+ (TNSNestedAnonymousStruct)recordsNestedAnonymousStruct:(TNSNestedAnonymousStruct)object {
  TNSLog([NSString stringWithFormat:@"%d %d %d", object.x1, object.y1.x2, object.y1.y2.x3]);
  return object;
}

+ (TNSComplexStruct)recordsComplexStruct:(TNSComplexStruct)object {
  TNSLog([NSString stringWithFormat:@"%d %d %d %d %d %d %d", object.x1, object.y1[0].x2,
                                    object.y1[0].y2.x3[0], object.y1[0].y2.x3[1], object.y1[1].x2,
                                    object.y1[1].y2.x3[0], object.y1[1].y2.x3[1]]);
  return object;
}

+ (void)recordsPointer:(TNSSimpleStruct*)object {
  TNSLog([NSString stringWithFormat:@"%d %d", object->x, object->y]);
}

+ (TNSSimpleStruct)recordsPointerEcho:(TNSSimpleStruct*)object {
  return *object;
}

+ (void)apiNSMutableArrayMethods:(NSMutableArray*)object {
  [object addObject:@"b"];
  [object addObject:@"x"];
  [object addObject:@"c"];
  [object addObject:@"y"];
  [object addObject:@"z"];
  [object insertObject:@"a" atIndex:0];
  [object removeObjectAtIndex:2];
  [object removeLastObject];
  object[3] = @"d";
  TNSLog([NSString stringWithFormat:@"%tu%tu", [object count], [object hash]]);

  for (id x in object) {
    TNSLog([NSString stringWithFormat:@"%@", x]);
  }
}

+ (void)apiSwizzle:(TNSSwizzleKlass*)object {
  object.aProperty = 3;
  TNSLog([NSString stringWithFormat:@"%d", object.aProperty]);
  TNSLog([NSString stringWithFormat:@"%d", [[object class] staticMethod:3]]);
  TNSLog([NSString stringWithFormat:@"%d", [object instanceMethod:3]]);
}

+ (NSString*)callRecursively:(NSString* (^)())block {
  return block();
}

+ (NSString*)callOnThread:(NSString* (^)())block {
  NSString* __block result = nil;

  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    result = block();
    dispatch_semaphore_signal(semaphore);
  });
  dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);

  return result;
}

+ (void)keepBlock:(void (^)(void))block releaseMode:(int)mode {
  static dispatch_queue_t serialQueue;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    serialQueue =
        dispatch_queue_create("org.nativescript.TestFixtures.blockRelease", DISPATCH_QUEUE_SERIAL);
  });

  __block void (^kept)(void) = block;
  if (mode == 2) {
    [[NSOperationQueue mainQueue] addOperationWithBlock:kept];
  }
  dispatch_queue_t queue =
      mode == 1 ? serialQueue : dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
  int64_t delay = (int64_t)arc4random_uniform(2 * NSEC_PER_MSEC + 1);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), queue, ^{
    kept = nil;
  });
}

static NSMutableArray* keptBlocks;

static NSArray* TakeKeptBlocks(void) {
  @synchronized([TNSTestNativeCallbacks class]) {
    NSArray* blocks = keptBlocks;
    keptBlocks = nil;
    return blocks;
  }
}

+ (void)keepBlockUntilReleased:(void (^)(void))block {
  @synchronized([TNSTestNativeCallbacks class]) {
    if (keptBlocks == nil) {
      keptBlocks = [NSMutableArray array];
    }
    [keptBlocks addObject:[block copy]];
  }
}

+ (int)releaseKeptBlocks {
  // The pool keeps autoreleased temporaries from outliving the release.
  @autoreleasepool {
    return (int)TakeKeptBlocks().count;
  }
}

+ (BOOL)releaseKeptBlocksAwaitingDispose:(int)ms {
  // A weak reference reads nil from the start of the block's last release, and
  // never touches the block's memory after it.
  NSPointerArray* weakBlocks = [NSPointerArray weakObjectsPointerArray];
  @autoreleasepool {
    __block NSArray* blocks = TakeKeptBlocks();
    for (id block in blocks) {
      [weakBlocks addPointer:(__bridge void*)block];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      blocks = nil;
    });
  }
  if (weakBlocks.count == 0) {
    return NO;
  }
  CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + ms / 1000.0;
  while (CFAbsoluteTimeGetCurrent() < deadline) {
    @autoreleasepool {
      if (weakBlocks.allObjects.count == 0) {
        return YES;
      }
    }
    usleep(100);
  }
  return NO;
}

+ (void)repeat:(int)count pausingAfter:(void (^)(int))step {
  for (int i = 0; i < count; i++) {
    @autoreleasepool {
      step(i);
    }
    usleep(arc4random_uniform(3001));
  }
}

static atomic_int queriesInFlight;

static void QueryFromThreads(id collection, int threads, int ms, void (^read)(id)) {
  uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (uint64_t)ms * NSEC_PER_MSEC;
  __block id held = collection;
  dispatch_group_t group = dispatch_group_create();
  atomic_fetch_add(&queriesInFlight, 1);
  for (int i = 0; i < threads; i++) {
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      id queried = held;
      while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline) {
        @autoreleasepool {
          read(queried);
        }
      }
    });
  }
  dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    held = nil;
    atomic_fetch_sub(&queriesInFlight, 1);
  });
}

+ (void)query:(id)collection fromThreads:(int)threads forMilliseconds:(int)ms {
  QueryFromThreads(collection, threads, ms, ^(id queried) {
    if ([queried isKindOfClass:[NSArray class]]) {
      NSArray* array = queried;
      if (array.count > 0) {
        UNUSED([array objectAtIndex:0]);
      }
    } else if ([queried isKindOfClass:[NSDictionary class]]) {
      NSDictionary* dictionary = queried;
      UNUSED(dictionary.count);
      for (id key in dictionary) {
        UNUSED([dictionary objectForKey:key]);
      }
    }
  });
}

+ (void)walk:(id)collection fromThreads:(int)threads forMilliseconds:(int)ms {
  QueryFromThreads(collection, threads, ms, ^(id queried) {
    for (id element in queried) {
      UNUSED(element);
    }
  });
}

+ (void)copyEntries:(id)collection fromThreads:(int)threads forMilliseconds:(int)ms {
  QueryFromThreads(collection, threads, ms, ^(id queried) {
    NSUInteger count = [queried count];
    NSArray* entries = [queried isKindOfClass:[NSArray class]]
                           ? [self objectsOf:queried from:0 count:(int)count]
                           : [self entriesOf:queried count:(int)count];
    for (id entry in entries) {
      UNUSED([entry hash]);
    }
  });
}

+ (int)queriesInFlight {
  return atomic_load(&queriesInFlight);
}

+ (id)firstKeyOf:(NSDictionary*)dictionary {
  return [[dictionary keyEnumerator] nextObject];
}

+ (BOOL)array:(NSArray*)array hasNSNullAt:(int)index {
  return [array objectAtIndex:index] == [NSNull null];
}

+ (BOOL)dictionary:(NSDictionary*)dictionary hasNilFor:(NSString*)key {
  return [dictionary objectForKey:key] == nil;
}

+ (NSArray<NSString*>*)joinsOf:(NSArray*)array {
  NSArray* copy = [array copy];
  return @[ [copy componentsJoinedByString:@","], [array componentsJoinedByString:@","] ];
}

+ (NSArray*)objectsOf:(NSArray*)array from:(int)start count:(int)count {
  id __unsafe_unretained* objects = (id __unsafe_unretained*)malloc(MAX(count, 1) * sizeof(id));
  memset((void*)objects, 0xAA, MAX(count, 1) * sizeof(id));
  NSMutableArray* result = [NSMutableArray array];
  @try {
    [array getObjects:objects range:NSMakeRange(start, count)];
    for (int i = 0; i < count; i++) {
      [result addObject:objects[i]];
    }
  } @finally {
    free((void*)objects);
  }
  return result;
}

+ (NSArray*)entriesOf:(NSDictionary*)dictionary count:(int)count {
  size_t size = MAX(count, 1) * sizeof(id);
  id __unsafe_unretained* objects = (id __unsafe_unretained*)malloc(size);
  id __unsafe_unretained* keys = (id __unsafe_unretained*)malloc(size);
  memset((void*)objects, 0xAA, size);
  memset((void*)keys, 0xAA, size);
  NSMutableArray* result = [NSMutableArray array];
  @try {
    [dictionary getObjects:objects andKeys:keys count:count];
    for (int i = 0; i < count; i++) {
      [result addObject:keys[i]];
      [result addObject:objects[i]];
    }
  } @finally {
    free((void*)objects);
    free((void*)keys);
  }
  return result;
}

+ (NSArray*)keysOf:(NSDictionary*)dictionary step:(void (^)(NSString*))step {
  NSMutableArray* keys = [NSMutableArray array];
  NSEnumerator* enumerator = [dictionary keyEnumerator];
  for (NSString* key = [enumerator nextObject]; key != nil; key = [enumerator nextObject]) {
    [keys addObject:key];
    step(key);
  }
  return keys;
}

+ (void)runOnBackgroundQueue:(void (^)(void))work completion:(void (^)(void))completion {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    work();
    dispatch_async(dispatch_get_main_queue(), completion);
  });
}

+ (void)initializeClassNamed:(NSString*)name completion:(void (^)(BOOL))completion {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    Class klass = NSClassFromString(name);
    [klass class];
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(klass != nil);
    });
  });
}

+ (NSUInteger)retainOnBackgroundQueueThenRelease:(__unsafe_unretained id)object {
  // ARC: the parameter and the block capture are unretained, so only the retain and release
  // below reach the object, and they are sent as plain messages so its own -retain/-release run.
  SEL retainSel = NSSelectorFromString(@"retain");
  SEL releaseSel = NSSelectorFromString(@"release");
  SEL retainCountSel = NSSelectorFromString(@"retainCount");
  __block NSUInteger countBeforeRetain = 0;
  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
    countBeforeRetain = ((NSUInteger (*)(id, SEL))objc_msgSend)(object, retainCountSel);
    ((id (*)(id, SEL))objc_msgSend)(object, retainSel);
    dispatch_semaphore_signal(semaphore);
  });
  dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
  ((void (*)(id, SEL))objc_msgSend)(object, releaseSel);
  return countBeforeRetain;
}

- (void (^)())getBlock {
  return nil;
}

- (void (^)())getBlockFromNative {
  return [self getBlock];
}

+ (NSException*)invokeBlockCatchingException:(void (^)(void))block {
  @try {
    block();
  } @catch (NSException* e) {
    return e;
  }
  return nil;
}

+ (NSString*)invokeAndDescribeException:(void (^)(void))block {
  NSException* e = [self invokeBlockCatchingException:block];
  return e ? e.reason : nil;
}

+ (NSString*)jsStackTraceForException:(NSException*)exception {
  if (exception == nil) {
    return nil;
  }
  SEL sel = NSSelectorFromString(@"tns_javascriptStackTrace");
  if (![exception respondsToSelector:sel]) {
    return nil;
  }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
  return [exception performSelector:sel];
#pragma clang diagnostic pop
}

+ (id)dictionaryValueForKey:(NSDictionary*)dictionary key:(NSString*)key {
  return [dictionary objectForKey:key];
}

static int AliveIn(NSPointerArray* weakObjects) {
  int alive = 0;
  for (NSUInteger i = 0; i < weakObjects.count; i++) {
    alive += [weakObjects pointerAtIndex:i] != NULL ? 1 : 0;
  }
  return alive;
}

+ (int)elementsOutlivingReadOf:(NSArray*)array {
  NSPointerArray* read = [NSPointerArray weakObjectsPointerArray];
  @autoreleasepool {
    for (NSUInteger i = 0; i < array.count; i++) {
      [read addPointer:(__bridge void*)[array objectAtIndex:i]];
    }
  }
  return AliveIn(read);
}

+ (int)valuesOutlivingReadOf:(NSDictionary*)dictionary {
  NSPointerArray* read = [NSPointerArray weakObjectsPointerArray];
  @autoreleasepool {
    for (NSString* key in dictionary) {
      [read addPointer:(__bridge void*)[dictionary objectForKey:key]];
    }
  }
  return AliveIn(read);
}

+ (void)readFirstOf:(NSArray*)array onTwoThreads:(void (^)(BOOL, BOOL))completion {
  dispatch_semaphore_t firstRead = dispatch_semaphore_create(0);
  dispatch_semaphore_t secondRead = dispatch_semaphore_create(0);
  dispatch_semaphore_t firstDrained = dispatch_semaphore_create(0);
  __block const void* first = NULL;
  [NSThread detachNewThreadWithBlock:^{
    @autoreleasepool {
      first = CFArrayGetValueAtIndex((__bridge CFArrayRef)array, 0);
      dispatch_semaphore_signal(firstRead);
      dispatch_semaphore_wait(secondRead, DISPATCH_TIME_FOREVER);
    }
    dispatch_semaphore_signal(firstDrained);
  }];
  [NSThread detachNewThreadWithBlock:^{
    BOOL shared;
    BOOL outlived;
    dispatch_semaphore_wait(firstRead, DISPATCH_TIME_FOREVER);
    @autoreleasepool {
      const void* second = CFArrayGetValueAtIndex((__bridge CFArrayRef)array, 0);
      __weak id element = (__bridge id)second;
      shared = second == first;
      dispatch_semaphore_signal(secondRead);
      dispatch_semaphore_wait(firstDrained, DISPATCH_TIME_FOREVER);
      outlived = element != nil;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(shared, outlived);
    });
  }];
}

+ (id)objectValueForKey:(id)object key:(NSString*)key {
  return [object valueForKey:key];
}

@end
