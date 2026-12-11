typedef struct TNSCStructure {
    int x;
    int y;
} TNSCStructure;

@protocol TNSCProtocol
// Ensure we have unimplemented methods before and after
// the implemented ones (in alphabetical order)
@optional
- (id)initAWithIntNotImplemented:(int)x andInt:(int)y andInt:(int)z;

@required
- (id)initWithInt:(int)x andInt:(int)y;

@optional
- (id)initWithStringOptional:(NSString*)x andString:(NSString*)y;
- (id)initZWithIntNotImplemented:(int)x andInt:(int)y andInt:(int)z;
@end

@interface TNSCInterface : NSObject <TNSCProtocol>
- (id)initWithEmpty;
- (id)initWithPrimitive:(int)x;
- (id)initWithStructure:(TNSCStructure)x;
- (id)initWithString:(NSString*)x;
- (id)initWithParameter1:(NSString*)x parameter2:(NSString*)y error:(NSError**)error;
@end

@interface TNSTestObject : NSObject
- (id)initWithURL:(NSURL*)x;
@end

// Instances come only from a factory that runs an initializer this header does not declare, so
// the metadata never lists it (the shape of +[UIButton buttonWithType:]).
@interface TNSPrivateInitializerObject : NSObject
+ (instancetype)createPrivately;
// Adds the instance to `owner` before answering it.
+ (instancetype)createPrivatelyKeptIn:(NSMutableArray*)owner;
@property(readonly) BOOL initializedPrivately;
@end

@interface TNSNilInitializerObject : NSObject
// Answers nil.
- (instancetype)initReturningNil;
@end

// Sends initializers to classes from Objective-C.
@interface TNSInitializerSender : NSObject
// Sends -initWithParameter1:parameter2:error: to a new instance of `cls`; answers the domain of
// the error it reports, or nil.
+ (NSString*)errorDomainFromInitWithParametersOf:(Class)cls;
// Whether -initReturningNil, sent to a new instance of `cls`, answers nil.
+ (BOOL)initReturningNilAnswersNil:(Class)cls;
// Sends -initWithObject: to a new instance of `cls`, passing that instance itself.
+ (id)initWithObjectSelfOf:(Class)cls;
@end

@interface TNSRaisingInitializerObject : NSObject
// Raises an NSException named TNSInitializerException.
- (instancetype)initRaising;
@end
