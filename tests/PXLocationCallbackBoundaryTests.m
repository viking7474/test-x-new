#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import "PXLocationDelegateHooks.h"
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

static atomic_uint gChecks, gFailures, gProviders, gAdvances, gAttachments;
static NSUInteger gFault;
static NSException *gExpected;
static __weak id gLastSnapshot;
static char kSnapshot;
static void (*gPrepareAction)(void), (*gAttachAction)(void);
static __thread BOOL gBlockProvider;
static dispatch_semaphore_t gEntered, gProceed;
static NSMutableArray *gMutationTarget;
#define CHECK(v, label) do { atomic_fetch_add(&gChecks, 1); if (!(v)) { atomic_fetch_add(&gFailures, 1); fprintf(stderr, "FAIL: %s\n", label); } } while (0)
@interface PXCallbackSnapshot : NSObject
@property (nonatomic) NSUInteger generation;
@end
@implementation PXCallbackSnapshot @end
static id Provider(BOOL advance) {
    PXCallbackSnapshot *snapshot = nil;
    @try {
        atomic_fetch_add(&gProviders, 1);
        snapshot = [PXCallbackSnapshot new]; gLastSnapshot = snapshot;
        snapshot.generation = advance ? atomic_fetch_add(&gAdvances, 1) + 1 : atomic_load(&gAdvances);
        if (gBlockProvider) {
            gBlockProvider = NO; dispatch_semaphore_signal(gEntered);
            if (dispatch_semaphore_wait(gProceed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
        }
        if (gPrepareAction) { void (*action)(void) = gPrepareAction; gPrepareAction = NULL; action(); }
        if (gFault == 1) @throw gExpected;
        return snapshot;
    } @finally { snapshot = nil; }
}
static void Attach(id object, id snapshot) {
    @try {
        atomic_fetch_add(&gAttachments, 1);
        if (gAttachAction) { void (*action)(void) = gAttachAction; gAttachAction = NULL; action(); }
        if (gFault == 2) @throw gExpected;
        if (object && snapshot) objc_setAssociatedObject(object, &kSnapshot, snapshot, OBJC_ASSOCIATION_RETAIN);
    } @finally { object = nil; snapshot = nil; }
}
@class PXCallbackReceiver;
@interface PXCallbackManager : NSObject
@property (nonatomic, weak) PXCallbackReceiver *client;
- (id)delegate;
@end
@implementation PXCallbackManager
- (id)delegate { if (gFault == 3) @throw gExpected; return _client; }
@end
@interface PXCallbackReceiver : NSObject
@property (nonatomic) NSUInteger calls;
@property (nonatomic) BOOL originalThrows, reenterOriginal;
@property (nonatomic, unsafe_unretained) id lastFirst, lastSecond, lastManager;
@property (nonatomic, strong) NSThread *thread;
- (void)locationManager:(id)manager didUpdateLocations:(id)locations;
- (void)locationManager:(id)manager didUpdateToLocation:(id)location fromLocation:(id)old;
- (void)locationManager:(id)manager didUpdateHeading:(id)heading;
- (void)locationManager:(id)manager didEnterRegion:(id)region;
- (void)locationManager:(id)manager didExitRegion:(id)region;
@end
static __unsafe_unretained PXCallbackReceiver *gReentrantReceiver;
static __unsafe_unretained PXCallbackManager *gReentrantManager;
static id gNestedFirst;
static void Invoke(PXCallbackReceiver *receiver, PXCallbackManager *manager, id first, id second, NSUInteger kind) {
    @try {
        switch (kind) {
            case 0: [receiver locationManager:manager didUpdateLocations:first]; break;
            case 1: [receiver locationManager:manager didUpdateToLocation:first fromLocation:second]; break;
            case 2: [receiver locationManager:manager didUpdateHeading:first]; break;
            case 3: [receiver locationManager:manager didEnterRegion:first]; break;
            case 4: [receiver locationManager:manager didExitRegion:first]; break;
        }
    } @finally { receiver = nil; manager = nil; first = nil; second = nil; }
}
static void Record(PXCallbackReceiver *receiver, id manager, id first, id second) {
    @try {
        receiver.calls++; receiver.lastManager = manager; receiver.lastFirst = first; receiver.lastSecond = second;
        receiver.thread = NSThread.currentThread;
        if (receiver.reenterOriginal) { receiver.reenterOriginal = NO; Invoke(receiver, manager, gNestedFirst, nil, 0); }
        if (receiver.originalThrows) @throw gExpected;
    } @finally { receiver = nil; manager = nil; first = nil; second = nil; }
}
@implementation PXCallbackReceiver
- (void)locationManager:(id)m didUpdateLocations:(id)a {
    @try { Record(self, m, a, nil); } @finally { m = nil; a = nil; }
}
- (void)locationManager:(id)m didUpdateToLocation:(id)a fromLocation:(id)b {
    @try { Record(self, m, a, b); } @finally { m = nil; a = nil; b = nil; }
}
- (void)locationManager:(id)m didUpdateHeading:(id)a {
    @try { Record(self, m, a, nil); } @finally { m = nil; a = nil; }
}
- (void)locationManager:(id)m didEnterRegion:(id)a {
    @try { Record(self, m, a, nil); } @finally { m = nil; a = nil; }
}
- (void)locationManager:(id)m didExitRegion:(id)a {
    @try { Record(self, m, a, nil); } @finally { m = nil; a = nil; }
}
@end
static void Reset(void) {
    gProviders = gAdvances = gAttachments = 0; gFault = 0;
    gPrepareAction = gAttachAction = NULL; gLastSnapshot = nil;
    gReentrantReceiver = nil; gReentrantManager = nil; gNestedFirst = nil; gMutationTarget = nil;
    gExpected = [NSException exceptionWithName:@"CallbackFixture" reason:nil userInfo:nil];
}
static void BasicTests(void) {
    for (NSUInteger kind = 0; kind < 5; kind++) {
        Reset(); PXCallbackReceiver *receiver = [PXCallbackReceiver new]; PXCallbackManager *manager = [PXCallbackManager new];
        manager.client = receiver;
        CHECK(PXInstallLocationDelegateHooks(receiver, Provider, Attach) == 5, "all compatible concrete selectors remain installed idempotently");
        id first = kind ? [NSObject new] : @[[NSObject new], [NSObject new]];
        id second = kind == 1 ? [NSObject new] : nil;
        Invoke(receiver, manager, first, second, kind);
        CHECK(receiver.calls == 1 && receiver.lastFirst == first && receiver.lastSecond == second && receiver.lastManager == manager,
            "each callback preserves manager argument order and original collection/object identity");
        CHECK(receiver.thread == NSThread.currentThread && gProviders == 1 && gAdvances == (kind < 2 ? 1u : 0u),
            "callback keeps its native thread and batch/legacy versus heading/region generation policy");
        CHECK(gAttachments == (kind < 2 ? 2u : kind == 2 ? 1u : 0u), "attachment cardinality remains unchanged on all five selectors");
        receiver.originalThrows = YES; BOOL caught = NO;
        @try { Invoke(receiver, manager, first, second, kind); } @catch (NSException *e) { caught = e == gExpected; }
        CHECK(caught && receiver.calls == 2, "original delegate exception propagates identically after one invocation");
        receiver.originalThrows = NO;
        Invoke(receiver, manager, first, second, kind);
        CHECK(receiver.calls == 3 && gProviders == 3, "exception cleanup leaves callback frame and projection admission reusable");
        manager.client = nil; NSUInteger before = gProviders;
        Invoke(receiver, manager, first, second, kind);
        CHECK(receiver.calls == 4 && gProviders == before, "old callback relationship forwards without new projection after delegate replacement");
        receiver = nil; manager = nil; first = nil; second = nil;
    }
    Reset(); PXCallbackReceiver *receiver = [PXCallbackReceiver new]; PXCallbackManager *manager = [PXCallbackManager new];
    manager.client = receiver; PXInstallLocationDelegateHooks(receiver, Provider, Attach);
    NSDictionary *wrong = @{@"not-an-array": @1};
    Invoke(receiver, manager, wrong, nil, 0); Invoke(receiver, manager, nil, nil, 0); Invoke(receiver, manager, @[], nil, 0);
    CHECK(receiver.calls == 3 && !gProviders, "malformed nil and empty batch payloads forward unchanged without preparing a snapshot");
    for (NSUInteger fault = 1; fault <= 3; fault++) {
        gFault = fault; NSUInteger before = receiver.calls;
        Invoke(receiver, manager, @[[NSObject new]], nil, 0);
        CHECK(receiver.calls == before + 1, "provider attacher or relationship exception cannot suppress native delegate delivery");
    }
    receiver = nil; manager = nil;
}
static void NestedPreparation(void) { Invoke(gReentrantReceiver, gReentrantManager, gNestedFirst, nil, 0); }
static void ReentryTests(void) {
    for (NSUInteger stage = 0; stage < 2; stage++) {
        Reset(); PXCallbackReceiver *receiver = [PXCallbackReceiver new]; PXCallbackManager *manager = [PXCallbackManager new];
        manager.client = receiver; PXInstallLocationDelegateHooks(receiver, Provider, Attach);
        gReentrantReceiver = receiver; gReentrantManager = manager; gNestedFirst = @[[NSObject new]];
        if (stage == 0) gPrepareAction = NestedPreparation; else gAttachAction = NestedPreparation;
        Invoke(receiver, manager, @[[NSObject new]], nil, 0);
        CHECK(receiver.calls == 2 && gProviders == 1 && gAdvances == 1,
            "provider or attacher reentry forwards the nested app callback without recursively preparing another generation");
        receiver.calls = 0; gProviders = gAdvances = 0; receiver.reenterOriginal = YES;
        Invoke(receiver, manager, @[[NSObject new]], nil, 0);
        CHECK(receiver.calls == 2 && gProviders == 2 && gAdvances == 2, "a genuine new callback from original app code still prepares its own generation");
        gReentrantReceiver = nil; gReentrantManager = nil; gNestedFirst = nil; receiver = nil; manager = nil;
    }
}
static void MutateBatch(void) { [gMutationTarget removeAllObjects]; }
static void LifetimeTests(void) {
    for (NSUInteger fault = 0; fault < 6; fault++) {
        Reset(); __weak id weakReceiver, weakManager, weakFirst, weakSecond;
        @autoreleasepool {
            PXCallbackReceiver *receiver = [PXCallbackReceiver new]; PXCallbackManager *manager = [PXCallbackManager new];
            manager.client = receiver; PXInstallLocationDelegateHooks(receiver, Provider, Attach);
            NSUInteger kind = fault == 1 ? 1 : 0;
            id first = kind ? [NSObject new] : [NSMutableArray arrayWithObject:[NSObject new]];
            id second = kind ? [NSObject new] : nil;
            weakReceiver = receiver; weakManager = manager; weakFirst = first; weakSecond = second;
            if (fault < 2) receiver.originalThrows = YES;
            if (fault >= 2 && fault <= 4) gFault = fault - 1;
            if (fault == 5) { gMutationTarget = first; gPrepareAction = MutateBatch; }
            BOOL caught = NO;
            @try { Invoke(receiver, manager, first, second, kind); } @catch (NSException *e) { caught = e == gExpected; }
            CHECK(caught == (fault < 2) && receiver.calls == 1, "lifetime fault preserves exact original exception/cardinality contract");
            gMutationTarget = nil; receiver = nil; manager = nil; first = nil; second = nil;
        }
        CHECK(!weakReceiver && !weakManager && !weakFirst && !weakSecond && !gLastSnapshot,
            "both trampolines forwarding and preparation scopes release selected payload/receiver/manager/snapshot roots after pool drain");
    }
}
static void ThreadTests(void) {
    Reset(); PXCallbackReceiver *background = [PXCallbackReceiver new], *foreground = [PXCallbackReceiver new];
    PXCallbackManager *a = [PXCallbackManager new], *b = [PXCallbackManager new]; a.client = background; b.client = foreground;
    PXInstallLocationDelegateHooks(background, Provider, Attach);
    gEntered = dispatch_semaphore_create(0); gProceed = dispatch_semaphore_create(0);
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @autoreleasepool { gBlockProvider = YES; Invoke(background, a, @[[NSObject new]], nil, 0); }
        dispatch_semaphore_signal(finished);
    });
    if (dispatch_semaphore_wait(gEntered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
    Invoke(foreground, b, @[[NSObject new]], nil, 0);
    CHECK(foreground.calls == 1 && gProviders == 2, "projection preparation on another thread does not suppress foreground callback projection");
    dispatch_semaphore_signal(gProceed);
    if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
    CHECK(background.calls == 1 && background.thread != NSThread.mainThread && foreground.thread == NSThread.mainThread,
        "real runtime trampoline preserves independent native callback threads");
}
int main(void) {
    @autoreleasepool {
        BasicTests(); ReentryTests(); LifetimeTests(); ThreadTests(); Reset(); gExpected = nil;
        printf("Location callback boundaries: %u/%u checks passed\n", atomic_load(&gChecks) - atomic_load(&gFailures), atomic_load(&gChecks));
    }
    return atomic_load(&gFailures) ? 1 : 0;
}
