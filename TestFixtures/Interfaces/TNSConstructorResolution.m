#import "TNSConstructorResolution.h"
#import "../Marshalling/TNSAllocLog.h"

@implementation TNSCInterface
- (id)init {
    TNSLog([NSString stringWithFormat:@"%@ called", NSStringFromSelector(_cmd)]);
    return [super init];
}

- (id)initWithEmpty {
    TNSLog([NSString stringWithFormat:@"%@ called", NSStringFromSelector(_cmd)]);
    return [super init];
}

- (id)initWithPrimitive:(int)x {
    TNSLog([NSString stringWithFormat:@"%@%d called", NSStringFromSelector(_cmd), x]);
    return [super init];
}
- (id)initWithStructure:(TNSCStructure)x {
    TNSLog([NSString stringWithFormat:@"%@%d.%d called", NSStringFromSelector(_cmd), x.x, x.y]);
    return [super init];
}
- (id)initWithString:(NSString*)x {
    TNSLog([NSString stringWithFormat:@"%@%@ called", NSStringFromSelector(_cmd), x]);
    return [super init];
}
- (id)initWithParameter1:(NSString*)x parameter2:(NSString*)y error:(NSError**)error {
    TNSLog([NSString stringWithFormat:@"%@ %@ %@ called", NSStringFromSelector(_cmd), x, y]);
    if (error) {
        *error = [NSError errorWithDomain:@"TNSErrorDomain" code:1 userInfo:nil];
    }
    return [super init];
}

- (id)initWithInt:(int)x andInt:(int)y {
    TNSLog([NSString stringWithFormat:@"%@ %d %d called", NSStringFromSelector(_cmd), x, y]);
    return [super init];
}

- (id)initWithStringOptional:(NSString*)x andString:(NSString*)y {
    TNSLog([NSString stringWithFormat:@"%@ %@ %@ called", NSStringFromSelector(_cmd), x, y]);
    return [super init];
}

@end

@implementation TNSTestObject

- (id)initWithURL:(NSURL*)x {
    TNSLog([NSString stringWithFormat:@"%@%@ called", NSStringFromSelector(_cmd), x]);
    return [super init];
}

@end

@interface TNSPrivateInitializerObject ()
- (instancetype)initPrivately;
@end

@implementation TNSPrivateInitializerObject

+ (instancetype)createPrivately {
  return [[self alloc] initPrivately];
}

+ (instancetype)createPrivatelyKeptIn:(NSMutableArray*)owner {
  TNSPrivateInitializerObject* object = [[self alloc] initPrivately];
  [owner addObject:object];
  return object;
}

- (instancetype)initPrivately {
  self = [super init];
  if (self) {
    _initializedPrivately = YES;
    TNSLog(@"initPrivately called");
  }
  return self;
}

@end

@implementation TNSRaisingInitializerObject

- (instancetype)initRaising {
  @throw [NSException exceptionWithName:@"TNSInitializerException"
                                 reason:@"initRaising raised"
                               userInfo:nil];
}

@end

@implementation TNSNilInitializerObject

- (instancetype)initReturningNil {
  return nil;
}

@end

@implementation TNSInitializerSender

+ (NSString*)errorDomainFromInitWithParametersOf:(Class)cls {
  NSError* error = nil;
  id object = [[cls alloc] initWithParameter1:@"a" parameter2:@"b" error:&error];
  (void)object;
  return error.domain;
}

+ (BOOL)initReturningNilAnswersNil:(Class)cls {
  return [[cls alloc] initReturningNil] == nil;
}

+ (id)initWithObjectSelfOf:(Class)cls {
  id object = [cls alloc];
  return [object initWithObject:object];
}

@end
