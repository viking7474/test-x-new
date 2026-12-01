#import <Foundation/Foundation.h>
#import "PXP1AFilters.h"
#include <stdio.h>
#include <string.h>

static NSUInteger checks, failures;
#define CHECK(condition, message) do { checks++; if (!(condition)) { failures++; fprintf(stderr,"FAIL: %s\n",message); } } while (0)
#define PX_RUNTIME_READ_OPERATION do {} while (0)
static __thread BOOL isInsideHook;
static BOOL enabled, securityRead, nativeThrows, policyThrows, providerThrows;
static NSUInteger nativeCalls[7], policies, providers;
static id nativeValue;
static NSString *candidate;
static void (^nativeCallback)(void), (^policyCallback)(void), (^providerCallback)(void);
static id PXCall(NSUInteger route, id receiver, NSString *key);
static BOOL isUUIDKey(NSString *key);
static BOOL PXScopeIsReadingSecuritySettings(void) { return securityRead; }
static void Fail(void) { @throw [NSException exceptionWithName:@"FixtureFault" reason:@"boundary" userInfo:nil]; }
static void Deliver(void (^callback)(void)) { if (callback) callback(); }
static BOOL shouldSpoofForBundle(NSString *bundleID) {
    (void)bundleID;policies++;Deliver(policyCallback);if (policyThrows) Fail();return enabled;
}
static NSString *getSpoofedUserDefaultsUUID(void) {
    providers++;Deliver(providerCallback);if (providerThrows) Fail();return candidate;
}
static id PXDefaultsOriginal(id receiver, SEL selector, NSString *key, NSUInteger route) {
    (void)receiver;(void)selector;(void)key;nativeCalls[route]++;
    Deliver(nativeCallback);if (nativeThrows) Fail();return nativeValue;
}
@interface PXDefaultsFacade : NSObject
- (id)objectForKey:(NSString *)key;
@end
#include "PXUserDefaultsBoundaries.inc"
@implementation PXDefaultsFacade
- (id)objectForKey:(NSString *)key { return PXCall(0,self,key); }
@end
static id PXCall(NSUInteger route, id receiver, NSString *key) {
    switch (route) {
        case 0:return PXDefaultsHook0(receiver,@selector(objectForKey:),key);
        case 1:return PXDefaultsHook1(receiver,@selector(stringForKey:),key);
        case 2:return PXDefaultsHook2(receiver,@selector(dictionaryForKey:),key);
        case 3:return PXDefaultsHook3(receiver,@selector(arrayForKey:),key);
        case 4:return PXDefaultsHook4(receiver,@selector(dataForKey:),key);
        case 5:return PXDefaultsHook5(receiver,@selector(valueForKey:),key);
        default:return PXDefaultsHook6(receiver,@selector(objectForKeyedSubscript:),key);
    }
}
static NSString *const originalUUID=@"12345678-1234-1234-1234-123456789abc";
static NSString *const spoofUUID=@"ABCDEF01-2345-6789-ABCD-EF0123456789";
static void Reset(void) {
    enabled=YES;securityRead=NO;nativeThrows=NO;policyThrows=NO;providerThrows=NO;
    policies=0;providers=0;memset(nativeCalls,0,sizeof(nativeCalls));
    nativeValue=originalUUID;candidate=spoofUUID;
    nativeCallback=nil;policyCallback=nil;providerCallback=nil;isInsideHook=NO;
}
static id Sample(NSUInteger route) {
    if (route==2) return @{ @"uuid":originalUUID };
    if (route==3) return @[ @{ @"uuid":originalUUID } ];
    if (route==4) return [NSMutableData dataWithLength:16];
    return originalUUID;
}

// Independent baseline regex oracle, including the intentionally different nested policy.
static BOOL BaselineUUID(NSString *s) {
    if (s.length==36) return [s rangeOfString:@"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$" options:NSRegularExpressionSearch].location!=NSNotFound;
    if (s.length==32) return [s rangeOfString:@"^[0-9a-fA-F]{32}$" options:NSRegularExpressionSearch].location!=NSNotFound;
    return NO;
}
static void PureHelpers(void) {
    NSArray *samples=@[originalUUID,spoofUUID,@"12345678123412341234123456789abc",@"",@"fffffffff",
        @"12345678_1234-1234-1234-123456789abc",@"12345678-1234-1234-1234-123456789abZ",
        @"１２３４５６７８１２３４１２３４１２３４１２３４５６７８９abc",@"12345678-1234-1234-1234-123456789ab\n"];
    for (NSString *s in samples) CHECK(PXUserDefaultsLooksLikeUUIDString(s)==BaselineUUID(s),"UUID scanner preserves baseline regex language");
    for (NSUInteger position=0;position<36;position++) {
        NSMutableString *s=[originalUUID mutableCopy];[s replaceCharactersInRange:NSMakeRange(position,1) withString:@"g"];
        CHECK(PXUserDefaultsLooksLikeUUIDString(s)==BaselineUUID(s),"UUID scanner rejects a nonhex character at every position");
    }
    NSArray *keys=@[@"uuid",@"UDID",@"deviceuuid",@"device_uuid",@"device-uuid",@"uniqueid",@"unique-id",@"unique_id",
        @"vendorid",@"vendor-id",@"vendor_id",@"idfa",@"idfv",@"adid",@"advertisingid",@"advertising_id",@"installationid",@"installation_id"];
    for (NSString *key in keys) CHECK(PXUserDefaultsIsUUIDKey(key),"all historical exact key patterns remain accepted");
    for (NSString *separator in @[@".",@"-",@"_"]) for (NSString *suffix in @[@"uuid",@"udid",@"idfv",@"idfa"])
        CHECK(PXUserDefaultsIsUUIDKey([NSString stringWithFormat:@"app%@%@",separator,suffix]),"all historical suffixes remain accepted");
    for (NSString *key in @[@"token",@"device",@"identifier",@"myuuid",@"uuidvalue",@"",@"uuid.extra"])
        CHECK(!PXUserDefaultsIsUUIDKey(key),"unrelated keys remain excluded");
    CHECK(!PXUserDefaultsIsUUIDKey((id)@[]) && !PXUserDefaultsLooksLikeUUIDString((id)@[]),"malformed helper inputs do not receive string selectors");
}
static void Dispatch(PXDefaultsFacade *owner) {
    for (NSUInteger route=0;route<7;route++) {
        Reset();enabled=NO;nativeValue=Sample(route);id result=PXCall(route,owner,@"uuid");
        CHECK(result==nativeValue && !isInsideHook && providers==0,"disabled adapters preserve native values and guard state");
        CHECK(nativeCalls[route<5?route:0]==1,"disabled routing calls its selected native getter once");
        Reset();nativeValue=Sample(route);nativeThrows=YES;BOOL threw=NO;
        @try { PXCall(route,owner,@"uuid"); } @catch (__unused NSException *e) { threw=YES; }
        CHECK(threw && nativeCalls[route<5?route:0]==1 && !isInsideHook,"native failures propagate once and restore TLS including routed getters");
        if (route>=5) CHECK(nativeCalls[route]==0,"routed native failure cannot retry KVC or subscript original");
        Reset();nativeValue=Sample(route);policyThrows=YES;result=PXCall(route,owner,@"uuid");
        CHECK(result==nativeValue && providers==0 && !isInsideHook,"policy failure falls back without retry");
        Reset();nativeValue=Sample(route);providerThrows=YES;result=PXCall(route,owner,@"uuid");
        CHECK(result==nativeValue && providers==1 && !isInsideHook,"provider failure preserves native result and TLS");
        Reset();nativeValue=Sample(route);candidate=nil;result=PXCall(route,owner,@"uuid");
        CHECK(result==nativeValue && !isInsideHook,"missing UUID cannot erase native results");
        Reset();nativeValue=Sample(route);securityRead=YES;result=PXCall(route,owner,@"uuid");
        CHECK(result==nativeValue && policies==0 && providers==0,"every adapter bypasses scope-security reads");
        Reset();nativeValue=Sample(route);result=PXCall(route,owner,@"username");
        CHECK(result==nativeValue && policies==0 && providers==0,"unrelated keys avoid scope and UUID work");
    }
    Reset();nativeValue=nil;CHECK(PXCall(5,owner,@"uuid")==nil && nativeCalls[0]==1 && nativeCalls[5]==1,"nil KVC route retains established original fallback");
    Reset();nativeValue=nil;CHECK(PXCall(6,owner,@"uuid")==nil && nativeCalls[0]==1 && nativeCalls[6]==0,"nil subscript route preserves established objectForKey result");
    Reset();nativeCallback=^{ CHECK(isInsideHook,"native execution is guarded"); };
    CHECK([PXCall(1,owner,@"uuid") isEqual:spoofUUID],"string adapter projects valid UUID");
    nativeCallback=nil;
    Reset();__block BOOL entered=NO;
    nativeCallback=^{ if (!entered) { entered=YES;CHECK(PXCall(0,owner,@"uuid")==nativeValue,"native getter delegation bypasses projection"); } };
    CHECK([PXCall(1,owner,@"uuid") isEqual:spoofUUID] && policies==1 && providers==1 && nativeCalls[0]==1,"outer delegated read projects once");
    nativeCallback=nil;
    Reset();policyCallback=^{ CHECK(PXCall(0,owner,@"uuid")==nativeValue,"policy reentry uses original value"); };
    CHECK([PXCall(1,owner,@"uuid") isEqual:spoofUUID] && policies==1 && providers==1,"policy preparation cannot recursively evaluate policy");
    policyCallback=nil;
    Reset();providerCallback=^{ CHECK(PXCall(0,owner,@"uuid")==nativeValue,"provider reentry uses original value"); };
    CHECK([PXCall(1,owner,@"uuid") isEqual:spoofUUID] && providers==1,"provider reentry cannot recursively resolve UUID");
    providerCallback=nil;
    Reset();isInsideHook=YES;CHECK(PXCall(0,owner,@"uuid")==nativeValue && isInsideHook && policies==0,"nested guard preserves true outer state");isInsideHook=NO;
}
static void Values(PXDefaultsFacade *owner) {
    Reset();nativeValue=[[NSUUID alloc] initWithUUIDString:originalUUID];
    CHECK([[PXCall(0,owner,@"uuid") UUIDString] isEqual:spoofUUID],"object getter retains NSUUID result type");
    Reset();nativeValue=[NSMutableData dataWithLength:16];uuid_t bytes;[[[NSUUID alloc] initWithUUIDString:spoofUUID] getUUIDBytes:bytes];
    NSData *expected=[NSData dataWithBytes:bytes length:sizeof(bytes)];
    CHECK([PXCall(4,owner,@"uuid") isEqual:expected],"data getter preserves exact UUID byte format");
    Reset();nativeValue=[NSMutableData dataWithLength:15];CHECK(PXCall(4,owner,@"uuid")==nativeValue && policies==0,"non UUID-length data avoids optional work");
    Reset();nativeValue=@{ @"uuid":originalUUID };CHECK(PXCall(1,owner,@"uuid")==nativeValue && policies==0,"typed string getter preserves unexpected native collection");
    Reset();nativeValue=@"ordinary";CHECK(PXCall(1,owner,@"uuid")==nativeValue && policies==0,"ordinary string avoids optional work");
    Reset();candidate=@"not-parseable";nativeValue=[NSMutableData dataWithLength:16];CHECK(PXCall(4,owner,@"uuid")==nativeValue,"invalid binary UUID candidate preserves native data");
    Reset();candidate=@"";CHECK(PXCall(0,owner,@"uuid")==nativeValue,"empty string candidate preserves native UUID string");
    Reset();candidate=@"legacy-raw";CHECK([PXCall(1,owner,@"uuid") isEqual:candidate],"nonempty string candidates keep legacy raw spelling policy");
    Reset();
    NSDictionary *nested=@{ @"uuid":originalUUID,@"device_uuid":@"abcdefabc",@"vendor_id":[originalUUID uppercaseString],
        @"installation_id":[@"prefix" stringByAppendingString:originalUUID],@"token":originalUUID,@"nested":@[ @{ @"uuid":originalUUID } ] };
    nativeValue=nested;NSDictionary *result=PXCall(2,owner,@"uuid");
    CHECK([result[@"uuid"] isEqual:spoofUUID] && [result[@"device_uuid"] isEqual:spoofUUID] && [result[@"installation_id"] isEqual:spoofUUID],"nested lowercase substring and short-hex policies are preserved");
    CHECK([result[@"vendor_id"] isEqual:[originalUUID uppercaseString]] && result[@"token"]==originalUUID,"uppercase nested strings and non UUID keys keep original values");
    CHECK([result[@"nested"][0][@"uuid"] isEqual:spoofUUID] && providers==1,"entire nested graph shares one provider result");
    CHECK(![result isKindOfClass:[NSMutableDictionary class]] && ![result[@"nested"] isKindOfClass:[NSMutableArray class]],"immutable collection result contracts are preserved");
    Reset();NSMutableDictionary *mutable=[@{ @"uuid":originalUUID } mutableCopy];nativeValue=[NSMutableArray arrayWithObject:mutable];
    NSArray *array=PXCall(3,owner,@"uuid");
    CHECK([array isKindOfClass:[NSMutableArray class]] && [array[0] isKindOfClass:[NSMutableDictionary class]] && [array[0][@"uuid"] isEqual:spoofUUID],"mutable containers retain their mutable contract");
    Reset();nativeValue=@[@"abcdefabc",originalUUID];array=PXCall(3,owner,@"uuid");
    CHECK(array[0]==nativeValue[0] && array[1]==nativeValue[1],"bare array strings keep historical key-required behavior");
    Reset();nativeValue=@[nested,nested];array=PXCall(3,owner,@"uuid");CHECK(array!=nativeValue && [array[0] isEqual:array[1]],"shared DAG nodes do not look like cycles");
    Reset();NSMutableArray *cycle=[NSMutableArray array];[cycle addObject:cycle];nativeValue=cycle;
    CHECK(PXCall(3,owner,@"uuid")==nativeValue && !isInsideHook,"cyclic collection returns entire original graph");[cycle removeAllObjects];nativeValue=nil;
    Reset();id deep=@{ @"uuid":originalUUID };for (NSUInteger i=0;i<130;i++) deep=@[deep];nativeValue=deep;
    CHECK(PXCall(3,owner,@"uuid")==nativeValue,"excessive depth returns original without a partial projection");
    Reset();NSMutableString *mutableCandidate=[spoofUUID mutableCopy];candidate=mutableCandidate;
    providerCallback=^{ /* provider returns a caller-owned mutable NSString */ };
    nativeValue=nested;result=PXCall(2,owner,@"uuid");[mutableCandidate setString:originalUUID];
    CHECK([result[@"uuid"] isEqual:spoofUUID],"one read freezes its mutable candidate string");providerCallback=nil;
}

static __weak id weakEnumerator;
@interface PXThrowingDefaultsEnumerator : NSEnumerator
@property NSUInteger calls;
@end
@implementation PXThrowingDefaultsEnumerator
- (id)nextObject { if (self.calls++==0) return @"uuid";Fail();return nil; }
@end
@interface PXThrowingDefaultsDictionary : NSDictionary
@property (strong) id held;
@property BOOL enumerationFault;
@end
@implementation PXThrowingDefaultsDictionary
- (NSUInteger)count { if (self.enumerationFault) return 1;Fail();return 0; }
- (id)objectForKey:(id)key { (void)key;return originalUUID; }
- (NSEnumerator *)keyEnumerator {
    PXThrowingDefaultsEnumerator *enumerator=[PXThrowingDefaultsEnumerator new];weakEnumerator=enumerator;return enumerator;
}
@end
static void Lifetime(void) {
    __weak id weakInput=nil,weakPayload=nil,weakOwner=nil;
    for (NSUInteger fault=0;fault<2;fault++) {
    @autoreleasepool {
        Reset();PXDefaultsFacade *owner=[PXDefaultsFacade new];weakOwner=owner;
        PXThrowingDefaultsDictionary *input=[PXThrowingDefaultsDictionary new];NSObject *payload=[NSObject new];input.held=payload;
        input.enumerationFault=(fault==1);
        weakInput=input;weakPayload=payload;nativeValue=input;
        CHECK(PXCall(0,owner,@"uuid")==input && !isInsideHook,"projection collection failure is contained");
        nativeValue=nil;input=nil;payload=nil;owner=nil;
    }
    CHECK(!weakInput && !weakPayload && !weakOwner && !weakEnumerator,"selected exceptional projection and enumeration roots release after pool drain");
    }
}
int main(void) {
    @autoreleasepool {
        PureHelpers();PXDefaultsFacade *owner=[PXDefaultsFacade new];Dispatch(owner);Values(owner);Lifetime();Reset();nativeValue=nil;candidate=nil;
        fprintf(stdout,"UserDefaults boundaries: %lu/%lu checks passed\n",(unsigned long)(checks-failures),(unsigned long)checks);
    }
    return failures?1:0;
}
