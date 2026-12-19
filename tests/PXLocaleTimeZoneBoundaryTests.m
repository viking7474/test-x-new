#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <os/lock.h>
#import "PXLocaleRuntimeProjection.h"
#include <locale.h>
#include <time.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdatomic.h>

static NSUInteger gChecks, gFailures;
#define CHECK(value, label) do { gChecks++; if (!(value)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
typedef NS_OPTIONS(NSUInteger, PXScopeOptions) { PXScopeOptionNone = 0, PXScopeOptionAllowSafariAuthStack = 1 };
static BOOL gScoped = YES, gReadThrows, gScopeThrows, gScalarReentry, gNativeThrows;
static BOOL gCFFactoryFails, gCFFactoryThrows, gTzThrows, gRejectCanonical;
static atomic_uint gReads, gNatives, gFactories, gSets, gTzsets;
static NSDictionary *gSettings;
static NSLocale *gOriginalLocale;
static NSTimeZone *gOriginalZone;
static NSArray *gOriginalArray;
static void (*gReadAction)(void);
static void (*gFactoryAction)(void);
static void (*gMutationAction)(void);
static void (*gCaptureAction)(void);
static const time_t *gTimer;
static struct tm *gBuffer;
static struct tm gStaticTM;
static char gEnv[256] = "Original/Fixture", gLocaleResult[] = "native-locale";
static NSString *gLastLocale;
static int gLastCategory;
static const char *gLastLocalePointer;
static NSString *gBundleIDOverride, *gProcessNameOverride;

static NSString *PXFixtureBundleID(void) { return gBundleIDOverride ?: @"com.fixture.locale"; }
static NSString *PXFixtureProcessName(void) { return gProcessNameOverride ?: @"locale-fixture"; }
static BOOL PXBundleIsEnabledInScope(NSString *bundle) { (void)bundle; return gScoped; }
static BOOL PXProcessIsAllowedForSpoofing(NSString *bundle, NSString *process, PXScopeOptions options) {
    @try {
        (void)options;
        if (gScopeThrows) [NSException raise:@"fixture" format:@"scope"];
        return gScoped;
    } @finally { bundle = nil; process = nil; }
}
static NSDictionary *PXFixtureReadSettings(NSString *path) {
    NSDictionary *captured = nil;
    @try {
        (void)path; atomic_fetch_add(&gReads, 1); captured = gSettings;
        if (gReadAction) gReadAction();
        if (gReadThrows) [NSException raise:@"fixture" format:@"read"];
        return captured;
    } @finally { path = nil; captured = nil; }
}
static CFLocaleRef PXFixtureCFLocaleCreate(CFAllocatorRef allocator, CFStringRef identifier) {
    atomic_fetch_add(&gFactories, 1);
    if (gFactoryAction) gFactoryAction();
    if (gCFFactoryThrows) [NSException raise:@"fixture" format:@"CF locale factory"];
    return gCFFactoryFails ? NULL : CFLocaleCreate(allocator, identifier);
}
static CFTimeZoneRef PXFixtureCFZoneCreate(CFAllocatorRef allocator, CFStringRef name, Boolean abbreviations) {
    atomic_fetch_add(&gFactories, 1);
    if (gFactoryAction) gFactoryAction();
    if (gCFFactoryThrows) [NSException raise:@"fixture" format:@"CF timezone factory"];
    return gCFFactoryFails ? NULL : CFTimeZoneCreateWithName(allocator, name, abbreviations);
}
static char *PXFixtureGetenv(const char *key) { (void)key; if (gCaptureAction) gCaptureAction(); return gEnv; }
static int PXFixtureSetenv(const char *key, const char *value, int overwrite) {
    (void)key; (void)overwrite; atomic_fetch_add(&gSets, 1);
    snprintf(gEnv, sizeof(gEnv), "%s", value); return 0;
}
static int PXFixtureUnsetenv(const char *key) { (void)key; atomic_fetch_add(&gSets, 1); gEnv[0] = 0; return 0; }
static void PXFixtureTzset(void) {
    atomic_fetch_add(&gTzsets, 1);
    if (gMutationAction) gMutationAction();
    if (gTzThrows) [NSException raise:@"fixture" format:@"tzset"];
}
#include "PXLTZPreparation.inc"

static void NativeEntry(void) {
    atomic_fetch_add(&gNatives, 1);
    if (gNativeThrows) [NSException raise:@"fixture" format:@"native"];
}
static NSLocale *PXNativeLocale(void) { NativeEntry(); return gOriginalLocale; }
static NSArray *PXNativeArray(void) { NativeEntry(); return gOriginalArray; }
static NSTimeZone *PXNativeZone(void) { NativeEntry(); return gOriginalZone; }
static CFLocaleRef PXNativeCFLocale(void) { NativeEntry(); return CFLocaleCreate(NULL, CFSTR("en_US")); }
static CFArrayRef PXNativeCFLanguages(void) { NativeEntry(); return (__bridge_retained CFArrayRef)gOriginalArray; }
static CFTimeZoneRef PXNativeCFZone(void) { NativeEntry(); return CFTimeZoneCreateWithName(NULL, CFSTR("UTC"), true); }
static struct tm *PXNativeLocaltime(const time_t *timer) { gTimer = timer; NativeEntry(); return &gStaticTM; }
static struct tm *PXNativeLocaltimeR(const time_t *timer, struct tm *buffer) { gTimer = timer; gBuffer = buffer; NativeEntry(); return buffer; }
static char *PXNativeSetlocale(int category, const char *locale) {
    gLastCategory = category; gLastLocalePointer = locale;
    gLastLocale = locale ? [NSString stringWithUTF8String:locale] : nil;
    NativeEntry();
    return gRejectCanonical && locale && locale[0] ? NULL : gLocaleResult;
}
#include "PXLTZHooks.inc"

@interface PXThrowingLocaleScalar : NSObject
@end
@implementation PXThrowingLocaleScalar
- (BOOL)isKindOfClass:(Class)cls { return cls == NSNumber.class || [super isKindOfClass:cls]; }
- (BOOL)boolValue {
    if (gScalarReentry) return PXHookCurrentLocale() == gOriginalLocale;
    [NSException raise:@"fixture" format:@"bool conversion"]; return NO;
}
- (NSInteger)integerValue { [NSException raise:@"fixture" format:@"integer conversion"]; return 0; }
@end

static NSDictionary *Valid(void) {
    return @{@"targetRegionFollowsIPEnabled": @YES, @"targetRegionPinnedLocaleIdentifier": @"vi_VN",
             @"targetRegionPinnedPreferredLanguages": @[@"vi-VN", @"en-US"], @"timeSpoofingMode": @1,
             @"timeSpoofIPAddressTimeZoneName": @"Asia/Ho_Chi_Minh", @"targetRegionPinnedTimeZoneName": @"UTC",
             @"timeSpoofLocationTimeZoneName": @"Asia/Tokyo"};
}
static NSDictionary *Changing(NSString *key, id value) {
    NSMutableDictionary *settings = [Valid() mutableCopy];
    if (value) settings[key] = value; else [settings removeObjectForKey:key];
    return settings;
}
static void CheckOneRead(unsigned before, const char *label) { CHECK(atomic_load(&gReads) == before + 1, label); }
static void FoundationTests(void) {
    gSettings = Valid();
    unsigned reads = atomic_load(&gReads), natives = atomic_load(&gNatives);
    CHECK([[PXHookCurrentLocale() localeIdentifier] isEqualToString:@"vi_VN"], "current locale projects canonical value");
    CheckOneRead(reads, "current locale reads exactly once");
    CHECK(atomic_load(&gNatives) == natives + 1, "ObjC native getter is called exactly once before projection");
    reads = atomic_load(&gReads); CHECK([[PXHookAutoupdatingLocale() localeIdentifier] isEqualToString:@"vi_VN"], "autoupdating surface preserves fixed projection");
    CheckOneRead(reads, "autoupdating locale reads exactly once");
    CHECK(PXHookLanguages() == gSettings[@"targetRegionPinnedPreferredLanguages"], "valid language array identity and order preserved");
    CHECK([PXHookLocalizations() isEqual:@[@"vi-VN"]], "bundle projection uses first canonical preferred language");
    NSTimeZone *(*zones[])(void) = {PXHookLocalZone, PXHookSystemZone, PXHookDefaultZone};
    for (NSUInteger i = 0; i < 3; i++) {
        reads = atomic_load(&gReads); natives = atomic_load(&gNatives);
        CHECK([[zones[i]() name] isEqualToString:@"Asia/Ho_Chi_Minh"], "ObjC timezone projects the admitted mode");
        CheckOneRead(reads, "ObjC timezone reads exactly once");
        CHECK(atomic_load(&gNatives) == natives + 1, "timezone original called once");
    }
    CHECK(PXLocaleTimeZoneWebSpoofActive(), "Web active predicate shares typed timezone projection");
    NSArray *bad = @[@[], @{}, NSNull.null, @"", @NO];
    for (id value in bad) {
        gSettings = Changing(@"targetRegionFollowsIPEnabled", value);
        CHECK(PXHookCurrentLocale() == gOriginalLocale && PXHookLanguages() == gOriginalArray && PXHookLocalizations() == gOriginalArray,
              "invalid or false target-region flag preserves original objects");
        gSettings = Changing(@"timeSpoofingMode", value);
        CHECK(PXHookSystemZone() == gOriginalZone && !PXLocaleTimeZoneWebSpoofActive(), "invalid or zero mode cannot send scalar selector to collection");
    }
    for (id value in @[@[@"vi", @42], @[@""], @[], @{}, NSNull.null]) {
        gSettings = Changing(@"targetRegionPinnedPreferredLanguages", value);
        CHECK(PXHookLanguages() == gOriginalArray, "malformed preferred-language list fails open as a whole");
        CHECK([PXHookLocalizations() isEqual:@[@"vi"]], "bundle keeps established locale-component fallback for invalid list");
    }
    gSettings = Changing(@"targetRegionPinnedLocaleIdentifier", @42);
    CHECK(PXHookCurrentLocale() == gOriginalLocale, "invalid locale identifier preserves original");
    gSettings = Changing(@"targetRegionFollowsIPEnabled", @"YES");
    CHECK([[PXHookCurrentLocale() localeIdentifier] isEqualToString:@"vi_VN"], "legacy string boolean remains accepted");
    for (id value in @[@(-1), @3, @99, @"bad"]) {
        gSettings = Changing(@"timeSpoofingMode", value);
        CHECK(PXHookSystemZone() == gOriginalZone, "out-of-range mode preserves native timezone");
    }
    gSettings = Changing(@"timeSpoofingMode", @"2");
    CHECK([[PXHookSystemZone() name] isEqualToString:@"Asia/Tokyo"], "legacy string location mode preserved");
    gSettings = Changing(@"timeSpoofIPAddressTimeZoneName", @[]);
    CHECK([[PXHookSystemZone() name] isEqualToString:[[NSTimeZone timeZoneWithName:@"UTC"] name]], "IP mode falls back to pinned zone for empty or wrong type");
    gSettings = Changing(@"timeSpoofIPAddressTimeZoneName", @"Fixture/UnknownZone");
    CHECK(PXHookSystemZone() == gOriginalZone, "nonempty unrecognized IP zone does not introduce new pinned fallback");
    gSettings = Changing(@"timeSpoofingMode", @2);
    NSMutableDictionary *missingLocation = [gSettings mutableCopy];
    missingLocation[@"timeSpoofLocationTimeZoneName"] = @[]; gSettings = missingLocation; missingLocation = nil;
    CHECK(PXHookSystemZone() == gOriginalZone, "location mode does not fall back to IP or pinned zone");
    gSettings = nil;
    CHECK(PXHookCurrentLocale() == gOriginalLocale && PXHookSystemZone() == gOriginalZone, "absent settings preserve native objects");
    gSettings = (id)@[@"wrong root"];
    CHECK(PXHookLanguages() == gOriginalArray, "invalid dictionary root preserves native array");
    gSettings = Valid(); gScoped = NO; reads = atomic_load(&gReads);
    CHECK(PXHookCurrentLocale() == gOriginalLocale && PXHookLanguages() == gOriginalArray && PXHookSystemZone() == gOriginalZone && PXHookLocalizations() == gOriginalArray,
          "unscoped getters preserve exact native objects");
    CHECK(atomic_load(&gReads) == reads && !PXLocaleTimeZoneWebSpoofActive(), "unscoped operation performs no file read");
    gScoped = YES;
}

static void CFTests(void) {
    gSettings = Valid(); unsigned reads = atomic_load(&gReads), natives = atomic_load(&gNatives);
    CFLocaleRef locale = PXHookCFLocale();
    CHECK(locale && CFEqual(CFLocaleGetIdentifier(locale), CFSTR("vi_VN")), "CF locale projection valid");
    if (locale) CFRelease(locale);
    CheckOneRead(reads, "CF locale reads once"); CHECK(atomic_load(&gNatives) == natives, "CF override skips native exactly when result exists");
    CFArrayRef languages = PXHookCFLanguages(); CHECK(languages && CFArrayGetCount(languages) == 2, "CF preferred languages projects typed list");
    if (languages) CFRelease(languages);
    CFTimeZoneRef (*zones[])(void) = {PXHookCFSystemZone, PXHookCFDefaultZone};
    for (NSUInteger i = 0; i < 2; i++) {
        reads = atomic_load(&gReads); CFTimeZoneRef zone = zones[i]();
        CHECK(zone && CFEqual(CFTimeZoneGetName(zone), CFSTR("Asia/Ho_Chi_Minh")), "CF timezone override valid");
        if (zone) CFRelease(zone); CheckOneRead(reads, "CF timezone reads once");
    }
    for (int fault = 0; fault < 2; fault++) {
        gCFFactoryFails = fault == 0; gCFFactoryThrows = fault == 1;
        natives = atomic_load(&gNatives); locale = PXHookCFLocale();
        CHECK(locale && CFEqual(CFLocaleGetIdentifier(locale), CFSTR("en_US")) && atomic_load(&gNatives) == natives + 1,
              "NULL or throwing CF locale factory falls back to native exactly once");
        if (locale) CFRelease(locale);
        for (NSUInteger i = 0; i < 2; i++) {
            natives = atomic_load(&gNatives); CFTimeZoneRef zone = zones[i]();
            CFTimeZoneRef expected = CFTimeZoneCreateWithName(NULL, CFSTR("UTC"), true);
            CHECK(zone && expected && CFEqual(zone, expected) && atomic_load(&gNatives) == natives + 1,
                  "NULL or throwing CF timezone factory falls back to native exactly once");
            if (expected) CFRelease(expected);
            if (zone) CFRelease(zone);
        }
        CHECK(!gLTZProjecting, "CF factory fault restores preparation guard");
    }
    gCFFactoryFails = gCFFactoryThrows = NO;
    gSettings = Changing(@"targetRegionPinnedPreferredLanguages", @[@"vi", @42]); natives = atomic_load(&gNatives);
    languages = PXHookCFLanguages();
    CHECK((__bridge NSArray *)languages == gOriginalArray && atomic_load(&gNatives) == natives + 1, "CF malformed languages preserve original ownership and array");
    if (languages) CFRelease(languages);
    gSettings = Valid();
    gScoped = NO; reads = atomic_load(&gReads);
    locale = PXHookCFLocale(); languages = PXHookCFLanguages();
    CHECK(locale && CFEqual(CFLocaleGetIdentifier(locale), CFSTR("en_US")) && (__bridge NSArray *)languages == gOriginalArray,
          "unscoped CF surfaces return native results");
    if (locale) CFRelease(locale); if (languages) CFRelease(languages);
    CHECK(atomic_load(&gReads) == reads, "unscoped CF preparation does not read source");
    gScoped = YES;
}

static void SwapDuringRead(void) {
    static BOOL entered;
    if (entered) return;
    entered = YES; unsigned reads = atomic_load(&gReads);
    CHECK(PXHookCurrentLocale() == gOriginalLocale && atomic_load(&gReads) == reads && gLTZProjecting,
          "reentrant getter uses original without recursive read or clearing outer guard");
    entered = NO;
}
static void ReenterCFFactory(void) {
    unsigned reads = atomic_load(&gReads);
    CFLocaleRef nested = PXHookCFLocale();
    CHECK(nested && CFEqual(CFLocaleGetIdentifier(nested), CFSTR("en_US")) && atomic_load(&gReads) == reads && gLTZProjecting,
          "CF factory reentry uses native result without reading or clearing outer guard");
    if (nested) CFRelease(nested);
}
static void ReplaceAfterRead(void) {
    gReadAction = NULL;
    gSettings = @{@"targetRegionFollowsIPEnabled": @NO, @"targetRegionPinnedLocaleIdentifier": @"en_GB", @"timeSpoofingMode": @0};
}
static void SnapshotTests(void) {
    gSettings = Valid(); gReadAction = ReplaceAfterRead; unsigned reads = atomic_load(&gReads);
    CHECK([[PXHookCurrentLocale() localeIdentifier] isEqualToString:@"vi_VN"], "locale flag and identifier use the same captured dictionary");
    CheckOneRead(reads, "locale does not read newer provider state for payload");
    gSettings = Valid(); gReadAction = ReplaceAfterRead; reads = atomic_load(&gReads);
    CHECK([PXHookLocalizations() isEqual:@[@"vi-VN"]], "bundle flag languages and locale use the same captured dictionary");
    CheckOneRead(reads, "bundle projection has one read across all inputs");
    gSettings = Valid(); gReadAction = ReplaceAfterRead; reads = atomic_load(&gReads);
    CFTimeZoneRef zone = PXHookCFSystemZone();
    CHECK(zone && CFEqual(CFTimeZoneGetName(zone), CFSTR("Asia/Ho_Chi_Minh")), "CF timezone gate and name use the same dictionary");
    if (zone) CFRelease(zone); CheckOneRead(reads, "CF timezone does not consult a newer mode for payload");
    gSettings = Valid();
}
static void FaultTests(void) {
    gSettings = Valid();
    for (int fault = 0; fault < 2; fault++) {
        gReadThrows = fault == 0; gScopeThrows = fault == 1;
        CHECK(PXHookCurrentLocale() == gOriginalLocale && PXHookSystemZone() == gOriginalZone, "optional provider exception preserves original");
        CHECK(!gLTZProjecting, "optional exception restores preparation guard");
        gReadThrows = gScopeThrows = NO;
        CHECK(PXHookCurrentLocale() != gOriginalLocale, "normal projection recovers after optional fault");
    }
    gSettings = Changing(@"targetRegionFollowsIPEnabled", [PXThrowingLocaleScalar new]);
    CHECK(PXHookCurrentLocale() == gOriginalLocale && !gLTZProjecting, "throwing bool converter falls open");
    gScalarReentry = YES;
    CHECK(PXHookCurrentLocale() != gOriginalLocale && !gLTZProjecting, "recursive bool converter sees native nested getter and outer projection survives");
    gScalarReentry = NO;
    gSettings = Changing(@"timeSpoofingMode", [PXThrowingLocaleScalar new]);
    CHECK(PXHookSystemZone() == gOriginalZone && !gLTZProjecting, "throwing integer converter falls open");
    gSettings = Valid(); gReadAction = SwapDuringRead;
    CHECK(PXHookCurrentLocale() != gOriginalLocale && !gLTZProjecting, "file-provider reentry preserves outer operation");
    gReadAction = NULL;
    gFactoryAction = ReenterCFFactory;
    CFLocaleRef locale = PXHookCFLocale();
    CHECK(locale && CFEqual(CFLocaleGetIdentifier(locale), CFSTR("vi_VN")) && !gLTZProjecting, "outer CF projection survives factory reentry");
    if (locale) CFRelease(locale);
    gFactoryAction = NULL;
    gNativeThrows = YES; BOOL caught = NO;
    @try { (void)PXHookCurrentLocale(); } @catch (__unused NSException *e) { caught = YES; }
    CHECK(caught && !gLTZProjecting, "native ObjC getter exception is not swallowed by optional preparation");
    caught = NO; gCFFactoryFails = YES;
    @try { CFLocaleRef value = PXHookCFLocale(); if (value) CFRelease(value); } @catch (__unused NSException *e) { caught = YES; }
    CHECK(caught && !gLTZProjecting, "native CF fallback exception propagates after preparation guard release");
    gNativeThrows = gCFFactoryFails = NO;
    gLTZProjecting = YES;
    CHECK(!LTZProject(LTZProjectionLocale, nil) && !LTZCopyCFProjection(LTZProjectionLocale) && gLTZProjecting,
          "direct nested preparation retains inherited guard");
    gLTZProjecting = NO;
}

static void ReenterDuringMutation(void) {
    gMutationAction = gCaptureAction = NULL;
    unsigned reads = atomic_load(&gReads), sets = atomic_load(&gSets);
    time_t timer = 123; struct tm buffer = {0};
    CHECK(PXHookLocaltime(&timer) == &gStaticTM && PXHookLocaltimeR(&timer, &buffer) == &buffer && PXHookSetlocale(LC_TIME, "") == gLocaleResult,
          "TZ mutation callback may enter libc hooks without reacquiring mutation lock");
    CHECK(atomic_load(&gReads) == reads && atomic_load(&gSets) == sets && gLTZInsideCLibTimeHook,
          "TZ mutation reentry retains inherited C guard and performs no projection");
}
static void CTests(void) {
    gSettings = Valid(); time_t timer = 123; struct tm buffer = {0};
    gCaptureAction = ReenterDuringMutation; LTZCaptureOriginalTimeZone();
    CHECK(!gLTZInsideCLibTimeHook, "first TZ capture also guards libc reentry and restores inherited state");
    unsigned reads = atomic_load(&gReads), natives = atomic_load(&gNatives), sets = atomic_load(&gSets);
    CHECK(PXHookLocaltime(&timer) == &gStaticTM && gTimer == &timer, "localtime forwards exact timer and native static buffer");
    CheckOneRead(reads, "localtime reads once including TZ reassertion");
    CHECK(atomic_load(&gNatives) == natives + 1 && atomic_load(&gSets) == sets + 1 && !strcmp(gEnv, "Asia/Ho_Chi_Minh"), "localtime reasserts admitted TZ exactly once before native");
    reads = atomic_load(&gReads); CHECK(PXHookLocaltimeR(&timer, &buffer) == &buffer && gTimer == &timer && gBuffer == &buffer, "localtime_r preserves caller buffer");
    CheckOneRead(reads, "localtime_r reads once");
    gReadAction = ReplaceAfterRead; reads = atomic_load(&gReads); sets = atomic_load(&gSets);
    (void)PXHookLocaltime(&timer);
    CHECK(atomic_load(&gSets) == sets + 1 && !strcmp(gEnv, "Asia/Ho_Chi_Minh"), "TZ reassert uses admitted name even if provider changes after read");
    CheckOneRead(reads, "TZ apply does not reopen settings after projection"); gSettings = Valid();
    gLTZInsideCLibTimeHook = YES; reads = atomic_load(&gReads); sets = atomic_load(&gSets);
    CHECK(PXHookLocaltime(NULL) == &gStaticTM && PXHookLocaltimeR(NULL, NULL) == NULL && gLTZInsideCLibTimeHook,
          "inherited C guard forwards raw arguments and remains set");
    CHECK(atomic_load(&gReads) == reads && atomic_load(&gSets) == sets, "nested libc call performs no projection or TZ mutation");
    gLTZInsideCLibTimeHook = NO;
    gTzThrows = YES;
    CHECK(PXHookLocaltime(&timer) == &gStaticTM && !gLTZInsideCLibTimeHook, "optional tzset fault still calls native and clears C guard");
    gTzThrows = NO;
    CHECK(PXHookLocaltimeR(&timer, &buffer) == &buffer, "TZ lock releases after optional callback fault");
    gNativeThrows = YES; BOOL caught = NO;
    @try { (void)PXHookLocaltime(&timer); } @catch (__unused NSException *e) { caught = YES; }
    CHECK(caught && !gLTZInsideCLibTimeHook, "native localtime exception propagates while C guard clears");
    caught = NO;
    @try { (void)PXHookLocaltimeR(&timer, &buffer); } @catch (__unused NSException *e) { caught = YES; }
    CHECK(caught && !gLTZInsideCLibTimeHook, "native localtime_r exception propagates while C guard clears");
    gNativeThrows = NO;
    reads = atomic_load(&gReads); const char *explicit = "C";
    CHECK(PXHookSetlocale(LC_ALL, NULL) == gLocaleResult && !gLastLocalePointer, "setlocale query forwarded unchanged");
    CHECK(PXHookSetlocale(LC_ALL, explicit) == gLocaleResult && gLastLocalePointer == explicit, "setlocale explicit request forwarded unchanged");
    CHECK(PXHookSetlocale(-999, "") == gLocaleResult && gLastCategory == -999, "unknown category forwarded unchanged");
    CHECK(atomic_load(&gReads) == reads, "setlocale query explicit and unknown category need no file read");
    reads = atomic_load(&gReads); natives = atomic_load(&gNatives);
    CHECK(PXHookSetlocale(LC_TIME, "") == gLocaleResult && [gLastLocale isEqual:@"vi_VN.UTF-8"], "setlocale environment request receives canonical locale");
    CHECK(atomic_load(&gNatives) == natives + 1 && !gLTZInsideCLibTimeHook, "successful canonical setlocale calls native once");
    CheckOneRead(reads, "setlocale environment request reads once");
    gRejectCanonical = YES; natives = atomic_load(&gNatives);
    CHECK(PXHookSetlocale(LC_TIME, "") == gLocaleResult && [gLastLocale isEqual:@""] && atomic_load(&gNatives) == natives + 2,
          "uninstalled canonical locale falls back to original empty request exactly once");
    gRejectCanonical = NO; gNativeThrows = YES; caught = NO;
    @try { (void)PXHookSetlocale(LC_TIME, ""); } @catch (__unused NSException *e) { caught = YES; }
    CHECK(caught && !gLTZInsideCLibTimeHook, "native setlocale exception propagates and restores guard");
    gNativeThrows = NO;
    gMutationAction = ReenterDuringMutation;
    LTZApplyProcessTimeZone(); CHECK(!strcmp(gEnv, "Asia/Ho_Chi_Minh") && !gLTZInsideCLibTimeHook, "notification wrapper applies zone and restores mutation guard");
    gSettings = @{}; sets = atomic_load(&gSets);
    (void)PXHookLocaltime(&timer); CHECK(atomic_load(&gSets) == sets, "disabled C getter does not introduce TZ restoration");
    LTZApplyProcessTimeZone(); CHECK(!strcmp(gEnv, "Original/Fixture"), "notification wrapper keeps original TZ restoration policy");
}

static void LifetimeTests(void) {
    NSString * __weak weakBundle;
    NSString * __weak weakProcess;
    @autoreleasepool {
        NSMutableString *bundle = nil, *process = nil;
        @try {
            bundle = [[NSMutableString alloc] initWithString:@"com.fixture.unique.bundle-id-for-scope-lifetime"];
            process = [[NSMutableString alloc] initWithString:@"unique-process-name-for-scope-lifetime"];
            weakBundle = bundle; weakProcess = process;
            gBundleIDOverride = bundle; gProcessNameOverride = process; gScopeThrows = YES;
            CHECK(PXHookCurrentLocale() == gOriginalLocale, "lifetime fixture executes scope exception");
        } @finally {
            gBundleIDOverride = nil; gProcessNameOverride = nil; gScopeThrows = NO;
            bundle = nil; process = nil;
        }
    }
    CHECK(!weakBundle && !weakProcess, "plain ARC scope exception releases role inputs after pool drain");
    __weak NSDictionary *weakSettings; __weak NSObject *weakScalar;
    @autoreleasepool {
        PXThrowingLocaleScalar *scalar = nil; NSDictionary *settings = nil;
        @try {
            scalar = [PXThrowingLocaleScalar new]; settings = Changing(@"targetRegionFollowsIPEnabled", scalar);
            weakSettings = settings; weakScalar = scalar; gSettings = settings;
            CHECK(PXHookCurrentLocale() == gOriginalLocale, "lifetime fixture executes scalar exception");
        } @finally { gSettings = nil; scalar = nil; settings = nil; }
    }
    CHECK(!weakSettings && !weakScalar, "plain ARC optional exception releases settings and scalar after pool drain");
    __weak NSMutableString *weakLanguage;
    CFArrayRef output = NULL;
    @autoreleasepool {
        NSMutableString *language = nil; NSDictionary *settings = nil;
        @try {
            language = [[NSMutableString alloc] initWithString:@"fixture-language-object-with-unique-lifetime"];
            weakLanguage = language; settings = Changing(@"targetRegionPinnedPreferredLanguages", @[language]);
            gSettings = settings; output = PXHookCFLanguages();
        } @finally { gSettings = nil; language = nil; settings = nil; }
    }
    @autoreleasepool { CHECK(output && weakLanguage, "CF Copy result owns projected language until caller release"); }
    @autoreleasepool { if (output) CFRelease(output); output = NULL; }
    CHECK(!weakLanguage, "CF Copy result has no extra ownership after caller release and pool drain");
}

int main(void) {
    @autoreleasepool {
        (void)kPXLocaleTimeZoneControllerStateKey;
        gOriginalLocale = [NSLocale localeWithLocaleIdentifier:@"en_US"];
        gOriginalZone = [NSTimeZone timeZoneWithName:@"UTC"]; gOriginalArray = @[@"native-language"];
        FoundationTests(); CFTests(); SnapshotTests(); FaultTests(); CTests(); LifetimeTests();
        gSettings = nil; gOriginalLocale = nil; gOriginalZone = nil; gOriginalArray = nil; gLastLocale = nil;
    }
    fprintf(stdout, "Locale/timezone boundaries: %lu/%lu checks passed\n", (unsigned long)(gChecks - gFailures), (unsigned long)gChecks);
    return gFailures ? 1 : 0;
}
