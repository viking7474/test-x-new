#import <Foundation/Foundation.h>
#import "PXRuntimeSnapshotReader.h"
#include <math.h>
#include <float.h>
#include <stdio.h>

static unsigned gChecks, gFailures, gClockReads, gReloads, gSnapshotCaptures;
static double gNow = 1000;
static BOOL gManagerRole = YES;
static NSDictionary *gDiskScope;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static PXRuntimeReadSnapshot *gView;
#endif
#define CHECK(v, label) do { gChecks++; if (!(v)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static BOOL PXIdentifierManagerIsManagerProcess(void) { return gManagerRole; }
static PXRuntimeReadSnapshot *PXCaptureRuntimeSnapshot(void) { gSnapshotCaptures++; return gView; }
#endif
static void PXFixtureLog(NSString *message, ...) { @try { } @finally { message = nil; } }
#define PXLog PXFixtureLog
#define PX_IDENTIFIER_RUNTIME_READ_OPERATION ((void)0)
@interface PXScopeFixtureClock : NSObject
+ (NSDate *)date;
@end
@implementation PXScopeFixtureClock
+ (NSDate *)date { gClockReads++; return [NSDate dateWithTimeIntervalSince1970:gNow]; }
@end
#include "PXScopeClockHelpers.inc"
@interface PXScopeDecisionFixture : NSObject
@property (nonatomic, strong) NSMutableDictionary *scopedApps;
@property (nonatomic, strong) NSMutableDictionary *spoofCache;
@property (nonatomic, strong) NSMutableDictionary *appEnabledCache;
@property (nonatomic) NSTimeInterval appEnabledLastReloadTime;
@property (nonatomic, copy) NSString *appEnabledLastLoggedBundleID;
@property (nonatomic) NSTimeInterval appEnabledLastLogTime;
- (BOOL)isApplicationEnabled:(NSString *)bundleID;
- (BOOL)shouldSpoofForBundle:(NSString *)bundleID;
- (void)loadScopedApps;
- (BOOL)isExtensionEnabled:(NSString *)bundleID;
@end
@implementation PXScopeDecisionFixture
- (instancetype)init {
    if ((self = [super init])) {
        _scopedApps = [NSMutableDictionary new]; _spoofCache = [NSMutableDictionary new]; _appEnabledCache = [NSMutableDictionary new];
        _appEnabledLastReloadTime = gNow;
    }
    return self;
}
- (void)loadScopedApps { gReloads++; self.scopedApps = [gDiskScope mutableCopy]; }
- (BOOL)isExtensionEnabled:(NSString *)bundleID { @try { return NO; } @finally { bundleID = nil; } }
#include "PXScopeClockMethods.inc"
@end
static NSDictionary *Scope(BOOL enabled) { return @{@"fixture.clock": @{@"enabled": @(enabled)}}; }
static PXScopeDecisionFixture *Fixture(BOOL enabled) {
    gManagerRole = YES; gNow = 1000; gReloads = gClockReads = gSnapshotCaptures = 0;
    gDiskScope = Scope(enabled); PXScopeDecisionFixture *owner = [PXScopeDecisionFixture new]; owner.scopedApps = [gDiskScope mutableCopy]; return owner;
}
static void ScalarTests(void) {
    CHECK(PXScopeDecisionAgeIsFresh(0) && PXScopeDecisionAgeIsFresh(29.999), "zero and strictly-under-thirty ages remain fresh");
    for (NSNumber *value in @[@30, @31, @(-0.001), @(NAN), @(INFINITY), @(-INFINITY), @(DBL_MAX)])
        CHECK(!PXScopeDecisionAgeIsFresh(value.doubleValue), "expired negative and nonfinite ages cannot serve cached decisions");
    CHECK(!PXScopeReloadIsDue(1000, 940) && PXScopeReloadIsDue(1000.001, 940), "ordinary reload threshold preserves its strict greater-than-sixty boundary");
    CHECK(PXScopeReloadIsDue(1000, 2000) && PXScopeReloadIsDue(1000, NAN) && PXScopeReloadIsDue(1000, INFINITY),
        "rollback and malformed prior throttles permit reload at a valid clock");
    CHECK(!PXScopeReloadIsDue(NAN, 0) && !PXScopeReloadIsDue(INFINITY, 0), "invalid current clock cannot drive source reload churn");
}
static void DecisionTests(void) {
    PXScopeDecisionFixture *owner = nil;
    for (unsigned desired = 0; desired < 2; desired++) {
        owner = Fixture(desired);
        owner.appEnabledCache[@"fixture.clock"] = @{@"enabled": @(!desired), @"timestamp": @2000};
        owner.spoofCache[@"fixture.clock"] = @{@"enabled": @(!desired), @"timestamp": [NSDate dateWithTimeIntervalSince1970:2000]};
        CHECK([owner isApplicationEnabled:@"fixture.clock"] == desired && [owner shouldSpoofForBundle:@"fixture.clock"] == desired && !gReloads,
            "future cached positive and negative decisions recompute current direct scope");
        CHECK([owner.appEnabledCache[@"fixture.clock"][@"timestamp"] doubleValue] == gNow &&
            [owner.spoofCache[@"fixture.clock"][@"timestamp"] timeIntervalSince1970] == gNow,
            "recomputation replaces both cache packet timestamps with the current clock");
    }
    for (NSNumber *age in @[@0, @29.999, @30, @31]) {
        owner = Fixture(NO); double timestamp = gNow - age.doubleValue; BOOL fresh = age.doubleValue < 30;
        owner.appEnabledCache[@"fixture.clock"] = @{@"enabled": @YES, @"timestamp": @(timestamp)};
        owner.spoofCache[@"fixture.clock"] = @{@"enabled": @YES, @"timestamp": [NSDate dateWithTimeIntervalSince1970:timestamp]};
        CHECK([owner isApplicationEnabled:@"fixture.clock"] == fresh && [owner shouldSpoofForBundle:@"fixture.clock"] == fresh,
            "both production readers retain the same exclusive thirty-second TTL");
    }
    for (NSNumber *timestamp in @[@(NAN), @(INFINITY), @(-INFINITY)]) {
        owner = Fixture(NO); owner.appEnabledCache[@"fixture.clock"] = @{@"enabled": @YES, @"timestamp": timestamp};
        CHECK(![owner isApplicationEnabled:@"fixture.clock"], "nonfinite numeric timestamps cannot keep a positive enabled cache alive");
    }
    owner = Fixture(NO);
    owner.appEnabledCache[@"fixture.clock"] = @{@"enabled": @YES, @"timestamp": @1000};
    owner.spoofCache[@"fixture.clock"] = @{@"enabled": @YES, @"timestamp": [NSDate dateWithTimeIntervalSince1970:1000]};
    gNow = 900;
    CHECK(![owner isApplicationEnabled:@"fixture.clock"] && ![owner shouldSpoofForBundle:@"fixture.clock"], "clock rollback invalidates previously fresh positive decisions");
    owner = nil;
}
static void ReloadTests(void) {
    PXScopeDecisionFixture *owner = nil;
    for (NSNumber *previous in @[@2000, @(NAN), @(INFINITY)]) {
        owner = Fixture(YES); owner.scopedApps = [NSMutableDictionary new]; owner.appEnabledLastReloadTime = previous.doubleValue;
        CHECK([owner isApplicationEnabled:@"fixture.clock"] && gReloads == 1 && owner.appEnabledLastReloadTime == gNow,
            "future and malformed throttle timestamps cannot prevent discovery of newly scoped apps");
        CHECK([owner isApplicationEnabled:@"fixture.clock"] && gReloads == 1, "accepted reload re-arms the throttle and normal warm cache");
    }
    owner = Fixture(YES); owner.scopedApps = [NSMutableDictionary new]; owner.appEnabledLastReloadTime = 940;
    CHECK(![owner isApplicationEnabled:@"fixture.clock"] && !gReloads, "exact sixty seconds does not newly force a reload");
    [owner.appEnabledCache removeAllObjects]; gNow = 1000.001;
    CHECK([owner isApplicationEnabled:@"fixture.clock"] && gReloads == 1, "source discovery resumes strictly after sixty seconds");
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    owner = Fixture(YES); gManagerRole = NO;
    gView = [[PXRuntimeReadSnapshot alloc] initWithPropertyList:@{@"schemaVersion": @1, @"globalScope": @{@"ScopedApps": Scope(NO)}} readerGeneration:1];
    owner.appEnabledLastReloadTime = NAN;
    owner.appEnabledCache[@"fixture.clock"] = @{@"enabled": @YES, @"timestamp": @2000};
    owner.spoofCache[@"fixture.clock"] = @{@"enabled": @YES, @"timestamp": [NSDate dateWithTimeIntervalSince1970:2000]};
    CHECK(![owner isApplicationEnabled:@"fixture.clock"] && ![owner shouldSpoofForBundle:@"fixture.clock"] &&
        !gClockReads && !gReloads && gSnapshotCaptures == 2 && isnan(owner.appEnabledLastReloadTime),
        "RootHide injected captured readers bypass legacy clocks caches and reload throttle unchanged");
    gManagerRole = YES; gView = nil;
#endif
    owner = nil;
}
int main(void) {
    @autoreleasepool {
        ScalarTests(); DecisionTests(); ReloadTests(); gDiskScope = nil;
        printf("Scope cache clock: %u/%u checks passed\n", gChecks - gFailures, gChecks);
    }
    return gFailures ? 1 : 0;
}
