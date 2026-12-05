#import <Foundation/Foundation.h>
#import "LocationSpoofingManager.h"
#include <stdio.h>
#include <stdlib.h>

static unsigned gChecks, gFailures, gPhase, gFault, gStateCalls, gScopes, gPolicyCalls;
static BOOL gEnabled = YES, gAllowed = YES, gOffState, gReenter, gNoManager, gNoBundle;
static unsigned gNested;
static __weak id gWeakManager, gWeakBundle, gWeakSnapshot;
static NSException *gExpected;
static PXLocationSensorState Prepare(void);
#define CHECK(v, label) do { gChecks++; if (!(v)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
static BOOL IsOff(PXLocationSensorState value) {
    return !value.active && value.speed == 0 && value.course == 0 &&
        value.transportationMode == TransportationModeStationary && !value.generation;
}
static void Phase(unsigned phase) {
    if (gPhase == phase && gReenter) {
        gReenter = NO; gNested++;
        CHECK(IsOff(Prepare()), "provider preparation reentry declines before recursive dependency calls");
    }
    if (gFault == phase) @throw gExpected;
}
static void ScopeBegin(void) { gScopes++; Phase(6); }
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
#define PX_RUNTIME_READ_OPERATION ScopeBegin()
#else
#define PX_RUNTIME_READ_OPERATION ((void)0)
#endif
#include "PXSensorValue.inc"
@interface PXFixtureFaultSnapshot : PXLocationSpoofSnapshot @end
@implementation PXFixtureFaultSnapshot
- (CLLocationSpeed)sourceSpeed { Phase(7); return [super sourceSpeed]; }
- (CLLocationDirection)sourceHeading { Phase(8); return [super sourceHeading]; }
- (TransportationMode)sourceTransportationMode { Phase(9); return [super sourceTransportationMode]; }
- (NSUInteger)generation { Phase(10); return [super generation]; }
@end
@interface PXFixtureSensorManager : NSObject
+ (instancetype)sharedManager;
- (BOOL)isSpoofingEnabled;
- (PXLocationSensorState)currentSensorState;
- (PXLocationSpoofSnapshot *)currentSpoofSnapshot;
@end
@implementation PXFixtureSensorManager
+ (instancetype)sharedManager {
    Phase(1); if (gNoManager) return nil;
    PXFixtureSensorManager *owner = [self new]; gWeakManager = owner;
    return owner;
}
- (BOOL)isSpoofingEnabled { Phase(2); return gEnabled; }
#include "PXSensorManagerState.inc"
- (PXLocationSpoofSnapshot *)currentSpoofSnapshot {
    gStateCalls++; Phase(5); if (gOffState) return nil;
    PXFixtureFaultSnapshot *value = [PXFixtureFaultSnapshot new];
    value.sourceSpeed = -7; value.sourceHeading = -23;
    value.sourceTransportationMode = TransportationModeDriving; value.generation = 29;
    gWeakSnapshot = value; return value;
}
@end
static NSString *PXFixtureBundleID(void) {
    Phase(3); if (gNoBundle) return nil;
    NSString *bundle = [[NSMutableString alloc] initWithString:@"fixture.sensor.unique"];
    gWeakBundle = bundle; return bundle;
}
static BOOL PXLocationManagerShouldSpoof(PXFixtureSensorManager *owner, NSString *bundle) {
    @try { gPolicyCalls++; Phase(4); return gAllowed && owner && bundle.length > 0; }
    @finally { owner = nil; bundle = nil; }
}
#define LocationSpoofingManager PXFixtureSensorManager
#include "PXSensorPreparation.inc"
#undef LocationSpoofingManager
static PXLocationSensorState Prepare(void) { return PXCurrentSensorSnapshot(); }
static void Reset(void) {
    CHECK(!gPXSensorPreparing, "sensor preparation guard is reusable");
    gFault = gPhase = gNested = gStateCalls = gPolicyCalls = gScopes = 0;
    gEnabled = gAllowed = YES; gOffState = gReenter = gNoManager = gNoBundle = NO;
    gWeakManager = gWeakBundle = gWeakSnapshot = nil;
}
static void NormalAndFailureTests(void) {
    Reset(); PXLocationSensorState value = Prepare();
    CHECK(value.active && value.speed == -7 && value.course == -23 &&
        value.transportationMode == TransportationModeDriving && value.generation == 29 && gStateCalls == 1,
        "one manager checkpoint supplies all raw values without normalization");
    Reset(); gNoManager = YES;
    CHECK(IsOff(Prepare()) && !gPolicyCalls && !gStateCalls, "missing manager cannot activate sensor projection");
    Reset(); gNoBundle = YES;
    CHECK(IsOff(Prepare()) && !gStateCalls, "missing bundle declines before tuple construction");
    Reset(); gEnabled = NO;
    CHECK(IsOff(Prepare()) && !gPolicyCalls && !gStateCalls, "disabled manager declines before policy or tuple construction");
    Reset(); gAllowed = NO;
    CHECK(IsOff(Prepare()) && gPolicyCalls == 1 && !gStateCalls, "disallowed process declines before tuple construction");
    Reset(); gOffState = YES;
    CHECK(IsOff(Prepare()) && gStateCalls == 1, "toggle-off between policy and snapshot cannot leave a partially active tuple");
    for (unsigned fault = 1; fault <= 10; fault++) {
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        if (fault == 6) continue;
#endif
        Reset(); gFault = fault;
        @autoreleasepool { CHECK(IsOff(Prepare()), "every preparation exception returns a complete inactive tuple"); }
        CHECK(!gWeakManager && !gWeakBundle && !gWeakSnapshot && !gPXSensorPreparing,
            "preparation exceptions release named retained roots after pool drain in both ARC modes");
        gFault = 0; CHECK(Prepare().active, "exception does not poison the next ordinary sensor sample");
    }
}
static void ReentryTests(void) {
    for (unsigned phase = 1; phase <= 10; phase++) {
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        if (phase == 6) continue;
#endif
        Reset(); gPhase = phase; gReenter = YES;
        PXLocationSensorState value = Prepare();
        CHECK(value.active && value.generation == 29 && gNested == 1 && gStateCalls == 1,
            "nested preparation stays inactive while the admitted parent tuple remains intact");
        CHECK(!gPXSensorPreparing, "reentry exits release the admission guard");
    }
}
int main(void) {
    @autoreleasepool {
        gExpected = [NSException exceptionWithName:@"SensorTuple" reason:nil userInfo:nil];
        NormalAndFailureTests(); ReentryTests();
        printf("Sensor state tuple: %u/%u checks passed\n", gChecks - gFailures, gChecks);
    }
    return gFailures ? 1 : 0;
}
