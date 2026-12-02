#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <os/lock.h>
#include <time.h>
#include <math.h>
#include <string.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdatomic.h>

static NSUInteger gChecks, gFailures;
static atomic_uint gMasterReads, gRandomReads, gClockReads, gBoxes, gScopeOps, gStages, gScopeClears, gDeallocs;
static atomic_bool gMaster, gFull;
static atomic_uint gRandomSequence;
static BOOL gMasterThrows, gRandomThrows, gClockFails, gBoxNil, gBoxThrows, gCodecThrows, gStageThrows, gTrack;
static double gNow = 1000;
static __thread void (*gMasterAction)(void);
static __thread void (*gRandomAction)(void);
static __thread void (*gCodecAction)(void);
static __thread BOOL gRepeatRandom;
static void (*gDeallocAction)(void);
static void (*gStageAction)(void);
#define CHECK(value, label) do { gChecks++; if (!(value)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
#define PX_RUNTIME_READ_OPERATION ((void)atomic_fetch_add(&gScopeOps, 1))
#define PXLog(...) ((void)0)

static BOOL shouldProtectBundle(NSString *bundleID);
static NSInteger getNoiseSeedForBundle(NSString *bundleID);
static void PXInvalidateCanvasCaches(BOOL rotateSessionSeed);
static BOOL PXCanvasCacheEpochMatches(BOOL seeds, uint64_t epoch);
static BOOL isCanvasFingerprintProtectionEnabledForCurrentApp(void) {
    atomic_fetch_add(&gMasterReads, 1); BOOL result = atomic_load(&gMaster);
    if (gMasterAction) { void (*action)(void) = gMasterAction; gMasterAction = NULL; action(); }
    if (gMasterThrows) [NSException raise:@"fixture" format:@"master"];
    return result;
}
static BOOL PXFullSpoofTestModeEnabled(void) { return atomic_load(&gFull); }
static void PXInvalidateScopeDecisionCache(void) { atomic_fetch_add(&gScopeClears, 1); }
static void PXStageDocumentStartScriptsForExistingWebViews(void) {
    atomic_fetch_add(&gStages, 1); if (gStageAction) gStageAction();
    if (gStageThrows) [NSException raise:@"fixture" format:@"stage"];
}
static uint32_t PXFixtureRandom(uint32_t bound) {
    atomic_fetch_add(&gRandomReads, 1); uint32_t result = atomic_fetch_add(&gRandomSequence, 1) % bound;
    if (gRandomAction) { void (*action)(void) = gRandomAction; if (!gRepeatRandom) gRandomAction = NULL; action(); }
    if (gRandomThrows) [NSException raise:@"fixture" format:@"random"];
    return result;
}
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static int PXFixtureClock(clockid_t clock, struct timespec *instant) {
    (void)clock; atomic_fetch_add(&gClockReads, 1);
    if (gClockFails) { errno = EIO; return -1; }
    instant->tv_sec = (time_t)floor(gNow); instant->tv_nsec = (long)((gNow - floor(gNow)) * 1e9); return 0;
}
#endif

@interface PXCacheValueProxy : NSObject
@property (nonatomic, strong) NSValue *value;
@property (nonatomic) BOOL tracked;
@end
static __weak PXCacheValueProxy *gLastBox;
@implementation PXCacheValueProxy
- (BOOL)isKindOfClass:(Class)cls { return cls == NSValue.class || [super isKindOfClass:cls]; }
- (const char *)objCType { return [_value objCType]; }
- (void)getValue:(void *)value size:(NSUInteger)size {
    [_value getValue:value size:size];
    if (gCodecAction) { void (*action)(void) = gCodecAction; gCodecAction = NULL; action(); }
    if (gCodecThrows) [NSException raise:@"fixture" format:@"unbox"];
}
- (void)dealloc {
    if (_tracked) { atomic_fetch_add(&gDeallocs, 1); if (gDeallocAction) gDeallocAction(); }
}
@end
@interface PXFixtureValue : NSObject
+ (NSValue *)valueWithBytes:(const void *)bytes objCType:(const char *)type;
@end
@implementation PXFixtureValue
+ (NSValue *)valueWithBytes:(const void *)bytes objCType:(const char *)type {
    PXCacheValueProxy *proxy = nil; NSValue *actual = nil;
    @try {
        atomic_fetch_add(&gBoxes, 1);
        if (gBoxThrows) [NSException raise:@"fixture" format:@"box"];
        if (gBoxNil) return nil;
        actual = [NSValue valueWithBytes:bytes objCType:type];
        proxy = [PXCacheValueProxy new]; proxy.value = actual; proxy.tracked = gTrack;
        if (gTrack) gLastBox = proxy;
        return (id)proxy;
    } @finally { proxy = nil; actual = nil; }
}
@end
#include "PXCanvasCaches.inc"

static void Reset(void) {
    gMasterAction = gRandomAction = gCodecAction = NULL; gRepeatRandom = NO;
    gDeallocAction = gStageAction = NULL; gMasterThrows = gRandomThrows = gClockFails = gBoxNil = gBoxThrows = gCodecThrows = gStageThrows = gTrack = NO;
    PXInvalidateCanvasCaches(YES); gNow = 1000; atomic_store(&gMaster, YES); atomic_store(&gFull, NO);
    atomic_store(&gMasterReads, 0); atomic_store(&gRandomReads, 0); atomic_store(&gClockReads, 0); atomic_store(&gBoxes, 0);
    atomic_store(&gStages, 0); atomic_store(&gScopeClears, 0); atomic_store(&gDeallocs, 0); atomic_store(&gRandomSequence, 100);
}
static void InvalidateDecision(void) { PXInvalidateCanvasCaches(NO); atomic_store(&gMaster, NO); }
static void InvalidateSeeds(void) { PXInvalidateCanvasCaches(YES); }
static void ClearDecisionsOnly(void) { PXInvalidateCanvasCaches(NO); }
static void ReenterDecision(void) {
    unsigned calls = atomic_load(&gMasterReads);
    CHECK(!shouldProtectBundle(@"recursive") && atomic_load(&gMasterReads) == calls && gCanvasDecisionReading,
          "recursive decision returns neutral result without clearing outer guard");
}
static void ReenterSeed(void) {
    unsigned calls = atomic_load(&gRandomReads);
    CHECK(getNoiseSeedForBundle(@"recursive") == 1 && atomic_load(&gRandomReads) == calls && gCanvasSeedReading,
          "recursive seed returns neutral result without polling random or clearing guard");
}
static NSMutableString *gMutableKey;
static void MutateKey(void) { [gMutableKey setString:@"changed-key"]; }
static void DecisionTests(void) {
    Reset(); CHECK(!shouldProtectBundle(nil) && !shouldProtectBundle(@""), "empty decision key remains disabled");
    gMasterAction = ReenterDecision; CHECK(shouldProtectBundle(@"decision") && !gCanvasDecisionReading, "outer decision survives reentry");
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    atomic_store(&gMaster, NO); CHECK(!shouldProtectBundle(@"decision"), "RootHide never reuses prior enabled decision");
    atomic_store(&gFull, YES); CHECK(shouldProtectBundle(@"decision"), "RootHide full mode still overrides master");
    CHECK(atomic_load(&gClockReads) == 0 && atomic_load(&gBoxes) == 0 && cachedBundleDecisions == nil, "RootHide decision has no clock boxed record or map publication");
#else
    unsigned reads = atomic_load(&gMasterReads), boxes = atomic_load(&gBoxes);
    atomic_store(&gMaster, NO); gNow = 1299;
    CHECK(shouldProtectBundle(@"decision") && atomic_load(&gMasterReads) == reads && atomic_load(&gBoxes) == boxes, "rootful warm decision remains cached within 300 seconds");
    gNow = 1300;
    CHECK(!shouldProtectBundle(@"decision") && atomic_load(&gMasterReads) == reads + 1, "300-second TTL boundary is exclusive");
    reads = atomic_load(&gMasterReads); atomic_store(&gMaster, YES);
    CHECK(!shouldProtectBundle(@"decision") && atomic_load(&gMasterReads) == reads, "false decision is a valid cache hit");
    gNow = 1299;
    CHECK(shouldProtectBundle(@"decision") && atomic_load(&gMasterReads) == reads + 1, "backward clock observation cannot extend stale negative-age entry");
    Reset(); gNow = 0; CHECK(shouldProtectBundle(@"zero"), "zero timestamp can be stored");
    atomic_store(&gMaster, NO); CHECK(shouldProtectBundle(@"zero"), "zero timestamp has a valid warm hit");
    Reset(); gClockFails = YES; errno = E2BIG;
    CHECK(shouldProtectBundle(@"clock") && errno == E2BIG && !cachedBundleDecisions, "clock error restores errno and does not cache current provider result");
    atomic_store(&gMaster, NO); CHECK(!shouldProtectBundle(@"clock"), "failed clock does not create immortal cache"); gClockFails = NO;
    Reset(); gMasterAction = InvalidateDecision;
    CHECK(!shouldProtectBundle(@"slow") && cachedBundleDecisions == nil, "observed clear rejects slow old decision result and publication");
    CHECK(!shouldProtectBundle(@"slow"), "next load observes disabled source after clear");
    Reset(); CHECK(shouldProtectBundle(@"A"), "first arbitrary key seeded"); atomic_store(&gMaster, NO);
    CHECK(!shouldProtectBundle(@"A_timestamp") && shouldProtectBundle(@"A"), "record keys cannot collide with derived timestamp suffix");
    Reset(); CHECK(shouldProtectBundle(@"hit-clear"), "warm clear fixture seeded"); gCodecAction = InvalidateDecision;
    CHECK(!shouldProtectBundle(@"hit-clear") && cachedBundleDecisions == nil, "unbox callback invalidation rejects stale warm decision too");
    for (int fault = 0; fault < 2; fault++) {
        Reset(); gBoxNil = fault == 0; gBoxThrows = fault == 1;
        CHECK(!shouldProtectBundle(@"box") && !cachedBundleDecisions && !gCanvasDecisionReading, "box failure neither publishes nor poisons guard");
        gBoxNil = gBoxThrows = NO; CHECK(shouldProtectBundle(@"box"), "box failure can recover");
    }
    Reset(); gMutableKey = [@"original-key" mutableCopy]; gMasterAction = MutateKey;
    CHECK(shouldProtectBundle(gMutableKey) && shouldProtectBundle(@"original-key") && atomic_load(&gMasterReads) == 1,
          "decision key is frozen before provider mutates caller string"); gMutableKey = nil;
#endif
    Reset(); gMasterThrows = YES;
    CHECK(!shouldProtectBundle(@"throws") && !gCanvasDecisionReading, "provider exception releases decision ownership");
    gMasterThrows = NO; CHECK(shouldProtectBundle(@"throws"), "provider exception can retry normally");
    gCanvasDecisionReading = YES; CHECK(!shouldProtectBundle(@"inherited") && gCanvasDecisionReading, "inherited decision guard remains set"); gCanvasDecisionReading = NO;
}
static void SeedTests(void) {
    Reset(); CHECK(getNoiseSeedForBundle(nil) == 1 && getNoiseSeedForBundle(@"") == 1, "empty seed key retains neutral default");
    gRandomAction = ReenterSeed; NSInteger seed = getNoiseSeedForBundle(@"seed");
    CHECK(seed == 101 && !gCanvasSeedReading && getNoiseSeedForBundle(@"seed") == seed && atomic_load(&gRandomReads) == 1, "seed remains stable without repeated random work");
    PXInvalidateCanvasCaches(NO); CHECK(getNoiseSeedForBundle(@"seed") == seed, "settings-only clear preserves session seeds");
    PXInvalidateCanvasCaches(YES); CHECK(getNoiseSeedForBundle(@"seed") == 102, "rotating clear draws for a new seed generation");
    Reset(); gRandomAction = InvalidateSeeds; seed = getNoiseSeedForBundle(@"reset-during-draw");
    CHECK(seed == 102 && atomic_load(&gRandomReads) == 2 && getNoiseSeedForBundle(@"reset-during-draw") == seed, "pre-reset candidate discarded and retried once in new epoch");
    Reset(); gRandomAction = ClearDecisionsOnly;
    CHECK(getNoiseSeedForBundle(@"settings-during-draw") == 101 && atomic_load(&gRandomReads) == 1, "nonrotating clear does not invalidate in-flight seed");
    Reset(); gRandomAction = InvalidateSeeds; gRepeatRandom = YES;
    CHECK(getNoiseSeedForBundle(@"reset-storm") == 1 && atomic_load(&gRandomReads) == 2 && noiseSeedCache == nil, "repeated reset is bounded and never publishes an old candidate");
    gRepeatRandom = NO; gRandomAction = NULL;
    Reset(); gRandomThrows = YES; CHECK(getNoiseSeedForBundle(@"rng-fault") == 1 && !noiseSeedCache && !gCanvasSeedReading, "random exception releases seed ownership without publication");
    gRandomThrows = NO; CHECK(getNoiseSeedForBundle(@"rng-fault") > 1, "random exception recovers next call");
    Reset(); gMutableKey = [@"original-key" mutableCopy]; gRandomAction = MutateKey;
    CHECK(getNoiseSeedForBundle(gMutableKey) == 101 && getNoiseSeedForBundle(@"original-key") == 101 && getNoiseSeedForBundle(@"changed-key") == 102,
          "seed key freezes before random callback mutates caller input"); gMutableKey = nil;
    gCanvasSeedReading = YES; CHECK(getNoiseSeedForBundle(@"inherited") == 1 && gCanvasSeedReading, "inherited seed guard remains set"); gCanvasSeedReading = NO;
}

static NSString *gPartnerKey;
static BOOL gPartnerSeeds;
static atomic_long gPartnerResult;
static void Partner(void) {
    NSString *key = [gPartnerKey copy]; BOOL seeds = gPartnerSeeds;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @autoreleasepool {
            long result = seeds ? getNoiseSeedForBundle(key) : shouldProtectBundle(key);
            atomic_store(&gPartnerResult, result);
        }
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) { fprintf(stderr, "FAIL: partner timed out\n"); exit(1); }
    key = nil;
}
static void PartnerDecision(void) { atomic_store(&gMaster, NO); Partner(); }
static void ConcurrencyTests(void) {
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    Reset(); gPartnerSeeds = NO; gPartnerKey = @"same-decision"; gMasterAction = PartnerDecision;
    CHECK(!shouldProtectBundle(gPartnerKey) && atomic_load(&gPartnerResult) == NO && atomic_load(&gMasterReads) == 2, "newer same-key decision wins over slower old provider without another read");
    Reset(); gPartnerSeeds = NO; gPartnerKey = @"other-decision"; gMasterAction = PartnerDecision;
    CHECK(shouldProtectBundle(@"outer-decision") && !shouldProtectBundle(gPartnerKey) && cachedBundleDecisions.count == 2 && atomic_load(&gMasterReads) == 2, "unrelated decision CAS conflict merges both keys without polling provider");
#endif
    Reset(); gPartnerSeeds = YES; gPartnerKey = @"same-seed"; gRandomAction = Partner;
    NSInteger result = getNoiseSeedForBundle(gPartnerKey);
    CHECK(result == atomic_load(&gPartnerResult) && result == 102 && atomic_load(&gRandomReads) == 2, "same-key concurrent seed loser adopts published winner");
    Reset(); gPartnerSeeds = YES; gPartnerKey = @"other-seed"; gRandomAction = Partner;
    result = getNoiseSeedForBundle(@"outer-seed");
    CHECK(result == 101 && getNoiseSeedForBundle(gPartnerKey) == 102 && noiseSeedCache.count == 2 && atomic_load(&gRandomReads) == 2, "unrelated seed CAS conflict preserves both keys and one draw per loader");
    gPartnerKey = nil;
}
static atomic_long gBurstSeed;
static atomic_uint gBurstBad;
static void BurstTests(void) {
    Reset(); atomic_store(&gBurstSeed, 0); atomic_store(&gBurstBad, 0);
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < 32; i++) dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @autoreleasepool {
            long seed = getNoiseSeedForBundle(@"burst"); long expected = 0;
            if (!atomic_compare_exchange_strong(&gBurstSeed, &expected, seed) && expected != seed) atomic_fetch_add(&gBurstBad, 1);
            if (!shouldProtectBundle(@"burst")) atomic_fetch_add(&gBurstBad, 1);
        }
    });
    if (dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) { fprintf(stderr, "FAIL: burst timed out\n"); exit(1); }
    CHECK(atomic_load(&gBurstBad) == 0 && getNoiseSeedForBundle(@"burst") == atomic_load(&gBurstSeed), "concurrent cold burst has one winning seed and untorn decisions");
}
static void InspectStage(void) {
    CHECK(cachedBundleDecisions == nil, "notification clears decisions before document staging");
}
static void RefreshTests(void) {
    Reset(); (void)shouldProtectBundle(@"refresh"); NSInteger seed = getNoiseSeedForBundle(@"refresh");
    gStageAction = InspectStage;
    refreshSettings(NULL, NULL, CFSTR("com.hydra.tlinkios.settings.changed"), NULL, NULL);
    CHECK(getNoiseSeedForBundle(@"refresh") == seed && atomic_load(&gStages) == 1 && atomic_load(&gScopeClears) == 1, "settings notification preserves seed and original downstream order");
    refreshSettings(NULL, NULL, CFSTR("com.hydra.tlinkios.resetCanvasNoise"), NULL, NULL);
    CHECK(getNoiseSeedForBundle(@"refresh") != seed, "reset notification rotates seed");
    seed = getNoiseSeedForBundle(@"refresh"); refreshSettings(NULL, NULL, CFSTR("com.hydra.tlinkios.profileChanged"), NULL, NULL);
    CHECK(getNoiseSeedForBundle(@"refresh") != seed, "profile notification rotates seed");
    gStageThrows = YES; BOOL caught = NO;
    @try { refreshSettings(NULL, NULL, CFSTR("com.hydra.tlinkios.settings.changed"), NULL, NULL); } @catch (__unused NSException *e) { caught = YES; }
    CHECK(caught && cachedBundleDecisions == nil, "downstream stage exception still propagates after cache invalidation");
    gStageThrows = NO; gStageAction = NULL;
}
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static void DeallocReentry(void) {
    gDeallocAction = NULL; uint64_t epoch = 0; NSDictionary *map = PXCanvasCaptureCache(NO, &epoch);
    CHECK(!map && PXCanvasCacheEpochMatches(NO, epoch), "displaced graph dealloc callback can acquire cache lock");
}
static void LifetimeTests(void) {
    Reset();
    @autoreleasepool { gTrack = YES; CHECK(shouldProtectBundle(@"dealloc"), "deallocation fixture loaded"); }
    gDeallocAction = DeallocReentry; PXInvalidateCanvasCaches(NO);
    CHECK(atomic_load(&gDeallocs) == 1, "reset releases old graph outside mutex");
    Reset(); __weak NSDictionary *weakMap; __weak PXCacheValueProxy *weakBox;
    @autoreleasepool {
        gTrack = YES; (void)shouldProtectBundle(@"unbox-fault");
        NSDictionary *map = PXCanvasCaptureCache(NO, NULL); weakMap = map; weakBox = gLastBox; map = nil;
    }
    @autoreleasepool {
        gCodecAction = InvalidateDecision; gCodecThrows = YES;
        CHECK(!shouldProtectBundle(@"unbox-fault") && !gCanvasDecisionReading, "decode exception after clear restores producer guard");
        gCodecThrows = NO;
    }
    CHECK(!weakMap && !weakBox, "plain ARC cache decode exception releases captured map and record after pool drain");
    Reset();
}
#endif
static void InputLifetimeTests(void) {
    Reset(); __weak NSMutableString *weakKey;
    @autoreleasepool {
        NSMutableString *key = [[NSMutableString alloc] initWithString:@"unique-mutable-seed-key-for-exception-lifetime"];
        weakKey = key; gRandomThrows = YES;
        CHECK(getNoiseSeedForBundle(key) == 1 && !gCanvasSeedReading, "seed input lifetime fixture executes provider exception");
        key = nil; gRandomThrows = NO;
    }
    CHECK(!weakKey, "plain ARC random fault releases original key after pool drain");
    Reset();
}
int main(void) {
    @autoreleasepool {
        DecisionTests(); SeedTests(); ConcurrencyTests(); BurstTests(); RefreshTests();
        InputLifetimeTests();
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        LifetimeTests();
#endif
        Reset();
    }
    fprintf(stdout, "Canvas cache lifecycle: %lu/%lu checks passed\n", (unsigned long)(gChecks - gFailures), (unsigned long)gChecks);
    return gFailures ? 1 : 0;
}
