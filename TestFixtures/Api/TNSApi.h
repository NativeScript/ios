#import <simd/simd.h>

typedef NS_ENUM(NSInteger, TNSEnums) {
  TNSEnum1 = -1,
  TNSEnum2,
  TNSEnum3,
};

typedef NS_OPTIONS(NSInteger, TNSOptions) {
  TNSOption1 = 1 << 0,
  TNSOption2 = 1 << 1,
  TNSOption3 = 1 << 2,
};

typedef NS_ENUM(int64_t, TNSWideEnum) {
  TNSWideEnumLowest = INT64_MIN,
  TNSWideEnumHighBit = 1LL << 62,
  TNSWideEnumFortyBits = 1LL << 40,
  TNSWideEnumMinusTwo = -2,
  TNSWideEnumMinusTwoAlias = TNSWideEnumMinusTwo,
};

typedef NS_ENUM(NSInteger, TNSUntouchedEnum) {
  TNSUntouchedEnumOnly = 7,
};

// The first member's name without the enum prefix is the last member's full name.
typedef NS_ENUM(NSInteger, TNSNestedEnum) {
  TNSNestedEnumTNSNestedEnumA = 1,
  TNSNestedEnumB = 2,
  TNSNestedEnumA = 1,
};

enum { AnonymousEnumField = -1 };

extern NSString* const TNSConstant;

extern NSString* const TNSUnavailableConstant;

static const NSInteger TNSStaticConstant = -42;

void functionThrowsException();

// Declared for the metadata generator but never implemented, so the class is
// listed in metadata yet absent at runtime.
@interface TNSClassMissingAtRuntime : NSObject
@end

@interface TNSApi : NSObject

@property(getter=customGetter, setter=customSetter:) int property;

typedef UIColor NIKColor;
@property(strong, nonatomic) NIKColor* strokeColor;  // ^{UIColor=#}

+ (void)methodThrowsException;
- (void)methodThrowsException;

- (void)methodCalledInDealloc;

- (BOOL)method:(NSInteger)errorCode error:(NSError**)outError;
- (BOOL)methodNullable:(NSInteger)errorCode error:(NSError* _Nullable* _Nullable)outError;

// The typedef carries its own nullability, so the parameter type ends up with
// nested nullability annotations (like BNNSFilterCreateLayerPadding in the SDK)
typedef NSError* _Nullable TNSNullableError;
- (BOOL)methodTypedefNullable:(NSInteger)errorCode
                        error:(TNSNullableError _Nullable* _Nullable)outError;
@end

@interface TNSConflictingSelectorTypes1 : NSObject
+ (void)method:(long long)x;
- (void)method:(long long)x;
@end

@interface TNSConflictingSelectorTypes2 : NSObject
+ (id)method:(id)x;
- (id)method:(id)x;
@end

@interface TNSSwizzleKlass : NSObject
@property(assign) int aProperty;
+ (int)staticMethod:(int)x;
- (int)instanceMethod:(int)x;
@end

@interface TNSNativeMemberGuard : NSObject
- (int)value:(int)x;
- (int)other:(int)x;
- (int)nested:(int)x;
+ (int)callValue:(TNSNativeMemberGuard*)object with:(int)x;
+ (int)callOther:(TNSNativeMemberGuard*)object with:(int)x;
+ (int)callNested:(TNSNativeMemberGuard*)object with:(int)x;
@end

@interface TNSNativeMemberGuardChild : TNSNativeMemberGuard
@end

@protocol TNSPropertyMethodConflictProtocol
- (BOOL)conflict;
@end

@interface TNSPropertyMethodConflictClass : NSObject <TNSPropertyMethodConflictProtocol>
@property BOOL conflict;
@end

@protocol TNSUnusedProtocol
- (void)someMethod:(int)a;
@end

@protocol RectProtocol
@optional
- (CGRect)getRect;
@end

@interface RectClass : NSObject <RectProtocol>
@end

@interface TNSAccessorTypes : NSObject
@property(nonatomic) BOOL boolProperty;
@property(nonatomic) NSUInteger unsignedProperty;
@property(nonatomic) NSInteger integerProperty;
@property(nonatomic) short shortProperty;
@property(nonatomic) unichar unicharProperty;
@property(nonatomic) char charProperty;
@property(nonatomic) unsigned char unsignedCharProperty;
@property(nonatomic) long long longLongProperty;
@property(nonatomic) float floatProperty;
@property(nonatomic) double doubleProperty;
@property(nonatomic) CGRect rectProperty;
@property(nonatomic) CGPoint pointProperty;
@property(nonatomic) SEL selectorProperty;
@property(nonatomic, strong) Class classProperty;
@property(nonatomic, copy) void (^blockProperty)(void);
@property(nonatomic) void* pointerProperty;
@property(nonatomic) int (*functionPointerProperty)(int);
@property(nonatomic) simd_float4 vectorProperty;
@property(nonatomic, copy) NSString* objectProperty;
@property(nonatomic, strong) id<NSCopying> protocolObjectProperty;
@end

@interface TNSAccessorSwizzleBase : NSObject
@property(nonatomic, readonly) double doubleProperty;
@property(nonatomic, readonly) BOOL boolProperty;
@end

// Readwrite redeclarations keep these properties in this class's metadata,
// while their getters stay implemented by the superclass only.
@interface TNSAccessorSwizzleDerived : TNSAccessorSwizzleBase
@property(nonatomic, readwrite) double doubleProperty;
@property(nonatomic, readwrite) BOOL boolProperty;
@end

@interface TNSInheritedSwizzleBase : NSObject
@property(nonatomic, strong) id objectValue;
@property(nonatomic) NSInteger scalarValue;
- (id)describeValue:(int)value;
- (id)storedObjectValue;
- (NSInteger)storedScalarValue;
@end

@interface TNSInheritedSwizzleDerived : TNSInheritedSwizzleBase
@end

// Compatible redeclarations with other types keep these members in this
// class's metadata, while only the superclass implements them.
@interface TNSInheritedSwizzleDerived (Redeclared)
@property(nonatomic, strong) NSString* objectValue;
@property(nonatomic) TNSEnums scalarValue;
- (NSString*)describeValue:(int)value;
@end

@interface TNSInheritedSwizzleSubclass : TNSInheritedSwizzleDerived
@end

@interface TNSInheritedSwizzleTwice : TNSInheritedSwizzleBase
@end

@interface TNSInheritedSwizzleTwice (Redeclared)
@property(nonatomic) TNSEnums scalarValue;
@end

// Families for specs that replace members on a class and on its subclass.
@interface TNSSwizzleChainBase : NSObject
@property(nonatomic, strong) id objectValue;
@property(nonatomic) NSInteger scalarValue;
- (id)describeValue:(int)value;
- (id)storedObjectValue;
- (NSInteger)storedScalarValue;
@end

@interface TNSSwizzleChainDerived : TNSSwizzleChainBase
@end

@interface TNSSwizzleChainDerived (Redeclared)
@property(nonatomic, strong) NSString* objectValue;
@property(nonatomic) TNSEnums scalarValue;
- (NSString*)describeValue:(int)value;
@end

@interface TNSSwizzleReverseBase : NSObject
@property(nonatomic, strong) id objectValue;
@property(nonatomic) NSInteger scalarValue;
- (id)describeValue:(int)value;
- (id)storedObjectValue;
- (NSInteger)storedScalarValue;
@end

@interface TNSSwizzleReverseDerived : TNSSwizzleReverseBase
@end

@interface TNSSwizzleReverseDerived (Redeclared)
@property(nonatomic, strong) NSString* objectValue;
@property(nonatomic) TNSEnums scalarValue;
- (NSString*)describeValue:(int)value;
@end

@interface TNSSwizzleRepeatBase : NSObject
@property(nonatomic, strong) id objectValue;
@property(nonatomic) NSInteger scalarValue;
- (id)describeValue:(int)value;
- (id)storedObjectValue;
- (NSInteger)storedScalarValue;
@end

@interface TNSSwizzleRepeatDerived : TNSSwizzleRepeatBase
@end

@interface TNSSwizzleRepeatDerived (Redeclared)
@property(nonatomic, strong) NSString* objectValue;
@property(nonatomic) TNSEnums scalarValue;
- (NSString*)describeValue:(int)value;
@end

@interface TNSSwizzleMiddleBase : NSObject
@property(nonatomic, strong) id objectValue;
@property(nonatomic) NSInteger scalarValue;
- (id)describeValue:(int)value;
- (id)storedObjectValue;
- (NSInteger)storedScalarValue;
@end

// Overrides every member of its superclass natively, without calling it.
@interface TNSSwizzleMiddle : TNSSwizzleMiddleBase
@end

@interface TNSSwizzleMiddleLeaf : TNSSwizzleMiddle
@end

@interface TNSSwizzleMiddleLeaf (Redeclared)
@property(nonatomic, strong) NSString* objectValue;
@property(nonatomic) TNSEnums scalarValue;
- (NSString*)describeValue:(int)value;
@end

@interface TNSSwizzleSuperBase : NSObject
@property(nonatomic, strong) id objectValue;
@property(nonatomic) NSInteger scalarValue;
- (id)describeValue:(int)value;
- (id)storedObjectValue;
- (NSInteger)storedScalarValue;
@end

// Overrides every member of its superclass natively, calling it.
@interface TNSSwizzleSuperMiddle : TNSSwizzleSuperBase
@end

@interface TNSSwizzleSuperLeaf : TNSSwizzleSuperMiddle
@end

@interface TNSSwizzleSuperLeaf (Redeclared)
@property(nonatomic, strong) NSString* objectValue;
@property(nonatomic) TNSEnums scalarValue;
- (NSString*)describeValue:(int)value;
@end

typedef struct TNSLinkedNode {
  int value;
  struct TNSLinkedNode* next;
} TNSLinkedNode;

typedef struct TNSLinkedLeaf {
  int value;
} TNSLinkedLeaf;

typedef struct TNSLinkedHolder {
  TNSLinkedNode* node;
  TNSLinkedLeaf* leaf;
  int count;
} TNSLinkedHolder;

@interface TNSLinkedTypes : NSObject
@property(nonatomic) TNSLinkedNode* nodeProperty;
@property(nonatomic) TNSLinkedHolder holderProperty;
@property(nonatomic) TNSLinkedLeaf* leafProperty;
- (TNSLinkedNode*)nextOf:(TNSLinkedNode*)node;
- (TNSLinkedHolder)holderWithLeaf:(TNSLinkedLeaf*)leaf;
@end

// Selectors that share a JS name. The two that also take the same number of
// arguments cannot both keep it: the generator renames one of them.
@interface TNSMemberNames : NSObject
- (NSString*)fooBar;
- (NSString*)fooBar:(int)value;
- (NSString*)foo:(int)value bar:(int)other;
- (NSString*)foo:(int)value Bar:(int)other;
@end

// Properties whose accessors are not the ones the property alone implies.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wproperty-attribute-mismatch"
#pragma clang diagnostic ignored "-Wmismatched-parameter-types"
@interface TNSAccessorForms : NSObject
@property(nonatomic) int implied;
@property(nonatomic, getter=isRenamed, setter=assignRenamed:) BOOL renamed;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@property(nonatomic, readonly) int readonlyValue;
@property(class, nonatomic) int shared;
@property(nonatomic) int lateSetter;
- (void)setLateSetter:(int)value __attribute__((availability(ios, introduced = 31.7)));
@property(nonatomic) int lateGetter;
- (int)lateGetter __attribute__((availability(ios, introduced = 31.7)));
@property(nonatomic, copy) NSString* looseSetter;
- (void)setLooseSetter:(id)value;
@property(nonatomic) int availableLater __attribute__((availability(ios, introduced=31.7)));
@end
#pragma clang diagnostic pop

// Members of this module on a class of another one.
@interface NSDateComponents (TNSOtherModule)
@property(nonatomic, readonly) int tnsCategoryProperty;
- (int)tnsCategoryMethod:(int)value;
+ (int)tnsCategoryStaticMethod;
@end

typedef NS_ENUM(uint64_t, TNSUnsignedEnum) {
  TNSUnsignedEnumHighest = UINT64_MAX,
  TNSUnsignedEnumHighBit = 1ULL << 63,
  TNSUnsignedEnumThirtyTwoBits = 1ULL << 32,
};

typedef NS_ENUM(NSInteger, TNSPartlyAvailableEnum) {
  TNSPartlyAvailableEnumAlways = 1,
  TNSPartlyAvailableEnumLater __attribute__((availability(ios, introduced = 31.7))) = 2,
  TNSPartlyAvailableEnumSoon __attribute__((availability(ios, introduced = 9.0))) = 3,
};
