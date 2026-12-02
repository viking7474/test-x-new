#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <dispatch/dispatch.h>
#import "PXLocationDelegateHooks.h"
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

static atomic_uint gChecks, gFailures, gCurrent, gAdvance, gAccuracyCalls, gSetterCalls;
static NSUInteger gFault, gInstalls, gClients;
static BOOL gEnabled = YES, gAllowed = YES, gNativeThrows, gClientThrows, gInstallThrows;
static double gAccuracy;
static NSString *gBundle, *gProcess;
static NSException *gExpected;
static __thread void (*gAction)(void);
static __thread void (*gPolicyAction)(void);
static void Fire(void) { if (gAction) { void (*action)(void) = gAction; gAction = NULL; action(); } }
static void Fault(void) { @throw gExpected; }
#define CHECK(v, label) do { atomic_fetch_add(&gChecks, 1); if (!(v)) { atomic_fetch_add(&gFailures, 1); fprintf(stderr, "FAIL: %s\n", label); } } while (0)
typedef struct { NSUInteger previous; } PXScopeFixture;
static __thread NSUInteger gScopeDepth;
static void ScopeEnd(PXScopeFixture *s) { gScopeDepth = s->previous; }
static void ScopeBegin(PXScopeFixture *s) { s->previous = gScopeDepth++; Fire(); if (gFault == 8) Fault(); }
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
#define PX_RUNTIME_READ_OPERATION PXScopeFixture pxScope __attribute__((cleanup(ScopeEnd))) = {0}; ScopeBegin(&pxScope)
#else
#define PX_RUNTIME_READ_OPERATION ((void)0)
#endif
static NSString *PXFixtureBundleID(void) { if (gFault == 2) Fault(); return gBundle; }
static NSString *PXFixtureProcessName(void) { if (gFault == 4) Fault(); return gProcess; }
static const NSUInteger PXScopeOptionNone = 0;
static BOOL PXProcessIsAllowedForSpoofing(NSString *bundle, NSString *process, NSUInteger options) {
    @try {
        (void)options;
        if (gPolicyAction) { void (*action)(void) = gPolicyAction; gPolicyAction = NULL; action(); }
        Fire(); if (gFault == 5) Fault(); return gAllowed;
    }
    @finally { bundle = nil; process = nil; }
}
static void PXFixtureLog(NSString *format, ...) {
    @try { if (gFault == 7) Fault(); } @finally { format = nil; }
}
#define PXLog PXFixtureLog
static BOOL PXLogOnceClaim(NSString *channel, NSString *key) {
    @try { return YES; } @finally { channel = nil; key = nil; }
}
@interface PXLocationSnapshotFacade : NSObject @end
@implementation PXLocationSnapshotFacade @end
static PXLocationSnapshotFacade *gSnapshot;
@interface PXLocationManagerFacade : NSObject
@property (nonatomic) BOOL positionVariationsEnabled;
+ (instancetype)sharedManager;
- (BOOL)isSpoofingEnabled;
- (PXLocationSnapshotFacade *)currentSpoofSnapshot;
- (PXLocationSnapshotFacade *)advanceSpoofSnapshotForUpdate;
- (BOOL)jitterEnabled;
- (double)getSpoofedLatitude;
- (double)getSpoofedLongitude;
@end
static PXLocationManagerFacade *gManager;
@implementation PXLocationManagerFacade
+ (instancetype)sharedManager { if (gFault == 1) Fault(); return gManager; }
- (BOOL)isSpoofingEnabled { Fire(); if (gFault == 3) Fault(); return gEnabled; }
- (PXLocationSnapshotFacade *)currentSpoofSnapshot { atomic_fetch_add(&gCurrent, 1); Fire(); if (gFault == 6) Fault(); return gSnapshot; }
- (PXLocationSnapshotFacade *)advanceSpoofSnapshotForUpdate { atomic_fetch_add(&gAdvance, 1); Fire(); if (gFault == 6) Fault(); return gSnapshot; }
- (BOOL)jitterEnabled { return YES; }
- (double)getSpoofedLatitude { return 10; }
- (double)getSpoofedLongitude { return 20; }
@end
static void PXAttachLocationSpoofSnapshot(id object, id snapshot) { object = nil; snapshot = nil; }
#define LocationSpoofingManager PXLocationManagerFacade
#define PXLocationSpoofSnapshot PXLocationSnapshotFacade
#include "PXLocationPreparation.inc"
NSUInteger PXInstallLocationDelegateHooks(id delegate, PXLocationDelegateSnapshotProvider provider, PXLocationDelegateSnapshotAttacher attacher) {
    @try { (void)provider; (void)attacher; gInstalls++; if (gInstallThrows) Fault(); return 1; }
    @finally { delegate = nil; }
}
static void PXNativeSetAccuracy(__unsafe_unretained id receiver, double value) {
    (void)receiver; atomic_fetch_add(&gAccuracyCalls, 1); gAccuracy = value;
    if (gNativeThrows) Fault();
    gClients++; if (gClientThrows) Fault();
}
@interface PXLocationHookFixture : NSObject
@property (nonatomic, weak) id assigned;
#include "PXLocationHookDeclarations.inc"
@end
static void PXNativeSetDelegate(PXLocationHookFixture *receiver, id delegate) {
    @try {
        atomic_fetch_add(&gSetterCalls, 1); receiver.assigned = delegate;
        if (gNativeThrows) Fault();
        gClients++; if (gClientThrows) Fault();
    } @finally { receiver = nil; delegate = nil; }
}
@implementation PXLocationHookFixture
#include "PXLocationHookBodies.inc"
@end
#undef LocationSpoofingManager
#undef PXLocationSpoofSnapshot
static void Reset(void) {
    CHECK(!gPXLocationPreparingPolicy && !gPXLocationPreparingSnapshot && !gScopeDepth, "preparation and lexical scope guards are restored");
    gFault = 0; gInstalls = gClients = 0; gNativeThrows = gClientThrows = gInstallThrows = NO;
    gEnabled = gAllowed = YES; gAction = NULL; gPolicyAction = NULL;
    gCurrent = gAdvance = gAccuracyCalls = gSetterCalls = 0;
    gManager = [PXLocationManagerFacade new]; gSnapshot = [PXLocationSnapshotFacade new];
    gBundle = @"fixture.location"; gProcess = @"fixture-process";
    gExpected = [NSException exceptionWithName:@"BoundaryFixture" reason:nil userInfo:nil];
}
static void NestedPreparation(void) {
    CHECK(PXActiveLocationSnapshot(YES) == nil, "nested snapshot preparation falls back without recursively advancing generation");
}
static void NestedPolicy(void) {
    CHECK(!PXLocationManagerShouldSpoof(gManager, gBundle), "nested policy preparation falls back without recursion");
}
static void HookTests(void) {
    PXLocationHookFixture *fixture = [PXLocationHookFixture new];
    Reset(); [fixture setDesiredAccuracy:123];
    CHECK(gAccuracyCalls == 1 && gAccuracy == kCLLocationAccuracyBest && gClients == 1, "active accuracy setter uses native best-accuracy constant once");
    Reset(); gEnabled = NO; [fixture setDesiredAccuracy:-17];
    CHECK(gAccuracyCalls == 1 && gAccuracy == -17, "off state preserves arbitrary native accuracy/sentinel unchanged");
    Reset(); gAllowed = NO; [fixture setDesiredAccuracy:321];
    CHECK(gAccuracyCalls == 1 && gAccuracy == 321, "out-of-scope accuracy is passed unchanged once");
    for (NSUInteger fault = 1; fault <= 7; fault++) {
        Reset(); gFault = fault;
        [fixture setDesiredAccuracy:42];
        CHECK(gAccuracyCalls == 1 && gAccuracy == (fault == 6 ? kCLLocationAccuracyBest : 42), "preparation and diagnostic faults preserve one native setter with the correct fallback");
    }
    for (NSUInteger kind = 0; kind < 2; kind++) {
        Reset(); gNativeThrows = kind == 0; gClientThrows = kind == 1;
        BOOL caught = NO;
        @try { [fixture setDesiredAccuracy:42]; } @catch (NSException *e) { caught = e == gExpected; }
        CHECK(caught && gAccuracyCalls == 1 && gClients == kind, "native or synchronous client exception propagates identically without a second accuracy setter");
    }
    NSObject *delegate = [NSObject new];
    Reset(); gInstallThrows = YES; [fixture setDelegate:delegate];
    CHECK(gInstalls == 1 && gSetterCalls == 1 && fixture.assigned == delegate, "optional interceptor install failure preserves one native delegate assignment and identity");
    Reset(); [fixture setDelegate:nil];
    CHECK(gSetterCalls == 1 && fixture.assigned == nil, "nil delegate remains nil without a proxy");
    for (NSUInteger kind = 0; kind < 2; kind++) {
        Reset(); gNativeThrows = kind == 0; gClientThrows = kind == 1; BOOL caught = NO;
        @try { [fixture setDelegate:delegate]; } @catch (NSException *e) { caught = e == gExpected; }
        CHECK(caught && gSetterCalls == 1 && gClients == kind, "delegate native/client exception is propagated once");
    }
    fixture = nil; delegate = nil;
}
static void SnapshotTests(void) {
    Reset(); CHECK(PXActiveLocationSnapshot(NO) == gSnapshot && gCurrent == 1 && !gAdvance, "direct snapshot calls current provider without generation advance");
    CHECK(PXLocationDelegateSnapshot(YES) == gSnapshot && gAdvance == 1, "delegate provider retains the explicit advance contract");
    Reset(); gAction = NestedPreparation;
    CHECK(PXActiveLocationSnapshot(YES) == gSnapshot && gAdvance == 1, "preparation reentry does not consume an extra advanced snapshot");
    Reset(); gAction = NestedPolicy;
    CHECK(PXLocationManagerShouldSpoof(gManager, gBundle), "policy guard permits outer evaluation while rejecting recursive provider evaluation");
    for (NSUInteger fault = 1; fault <= 6; fault++) {
        Reset(); gFault = fault;
        CHECK(PXActiveLocationSnapshot(YES) == nil, "snapshot optional provider failure returns nil");
        gFault = 0;
        CHECK(PXActiveLocationSnapshot(NO) == gSnapshot, "snapshot preparation is reusable immediately after failure");
    }
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    Reset(); gFault = 8;
    CHECK(PXActiveLocationSnapshot(NO) == nil && !gScopeDepth, "RootHide facade operation-begin exception is contained with lexical and TLS cleanup");
#endif
}
static void DropInputs(void) { gManager = nil; gBundle = nil; gProcess = nil; }
static void LifetimeTests(void) {
    for (NSUInteger fault = 0; fault < 3; fault++) {
        Reset(); __weak id weakManager, weakBundle, weakProcess, weakDelegate;
        @autoreleasepool {
            gBundle = [[NSMutableString alloc] initWithString:@"unique-gps-bundle-lifetime-root"];
            gProcess = [[NSMutableString alloc] initWithString:@"unique-gps-process-lifetime-root"];
            weakManager = gManager; weakBundle = gBundle; weakProcess = gProcess;
            gPolicyAction = DropInputs; gFault = 5;
            if (fault == 0) CHECK(PXActiveLocationSnapshot(NO) == nil, "snapshot lifetime fixture reaches failed scope predicate");
            else if (fault == 1) CHECK(!PXLocationManagerShouldSpoof(gManager, gBundle), "direct policy lifetime fixture reaches failed predicate");
            else {
                PXLocationHookFixture *fixture = [PXLocationHookFixture new];
                [fixture setDesiredAccuracy:99]; fixture = nil;
            }
            gAction = NULL; gManager = nil; gBundle = nil; gProcess = nil;
        }
        CHECK(!weakManager && !weakBundle && !weakProcess, "failed policy/snapshot/accuracy preparation releases owned manager and string roots after pool drain");
        Reset();
        @autoreleasepool {
            PXLocationHookFixture *fixture = [PXLocationHookFixture new];
            NSObject *delegate = [NSObject new]; weakDelegate = delegate; gNativeThrows = YES;
            @try { [fixture setDelegate:delegate]; } @catch (NSException *e) { (void)e; }
            delegate = nil; fixture = nil;
        }
        CHECK(!weakDelegate, "throwing native delegate setter does not leave the hook argument retained");
    }
}
static dispatch_semaphore_t gEntered, gProceed;
static void BlockPreparation(void) {
    dispatch_semaphore_signal(gEntered);
    if (dispatch_semaphore_wait(gProceed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
}
static void ThreadTests(void) {
    Reset(); gEntered = dispatch_semaphore_create(0); gProceed = dispatch_semaphore_create(0);
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @autoreleasepool { gAction = BlockPreparation; CHECK(PXActiveLocationSnapshot(NO) == gSnapshot, "background snapshot completes on its native caller thread"); }
        dispatch_semaphore_signal(finished);
    });
    if (dispatch_semaphore_wait(gEntered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
    CHECK(PXActiveLocationSnapshot(NO) == gSnapshot, "one thread preparing a snapshot cannot suppress a different thread");
    dispatch_semaphore_signal(gProceed);
    if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
    CHECK(gCurrent == 2 && !gPXLocationPreparingSnapshot && !gScopeDepth, "TLS admission has no global contention or poisoned caller state");
}
int main(void) {
    @autoreleasepool {
        HookTests(); SnapshotTests(); LifetimeTests(); ThreadTests(); Reset();
        gManager = nil; gBundle = nil; gProcess = nil; gSnapshot = nil; gExpected = nil;
        printf("Location hook boundaries: %u/%u checks passed\n", atomic_load(&gChecks) - atomic_load(&gFailures), atomic_load(&gChecks));
    }
    return atomic_load(&gFailures) ? 1 : 0;
}
