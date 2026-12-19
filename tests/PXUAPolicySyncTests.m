#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import <os/lock.h>
#import "PXRuntimeSourceStore.h"
#include <sys/stat.h>
#include <errno.h>
#include <unistd.h>
#include <math.h>
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>

static NSUInteger gChecks, gFailures;
static atomic_uint gFileReads, gSuites, gDefaultReads, gClockReads;
static double gTime = 1000;
static NSDictionary *gFirst, *gSecond, *gDefaults;
static void (*gReadAction)(void);
static os_unfair_lock gFixtureReadLock = OS_UNFAIR_LOCK_INIT;
static BOOL gReadThrows, gViewThrows, gDefaultsThrow;
static BOOL gDecodeFails, gDiskMode;
static int gPrimaryPresenceError, gAliasPresenceError;
static NSString *gPrimaryPath, *gAliasPath;
#define CHECK(value, label) do { gChecks++; if (!(value)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
#define PX_RUNTIME_READ_OPERATION ((void)0)

@interface PXFixtureDefaults : NSObject
- (instancetype)initWithSuiteName:(NSString *)name;
- (id)objectForKey:(NSString *)key;
@end
@implementation PXFixtureDefaults
- (instancetype)initWithSuiteName:(NSString *)name {
    (void)name; atomic_fetch_add(&gSuites, 1); return [super init];
}
- (id)objectForKey:(NSString *)key {
    atomic_fetch_add(&gDefaultReads, 1);
    if (gDefaultsThrow) [NSException raise:@"fixture" format:@"defaults read"];
    return gDefaults[key];
}
@end

@interface PXRuntimeReadSnapshot : NSObject
@property (nonatomic) BOOL valid;
@property (nonatomic, copy) NSDictionary *securitySettings;
@end
@implementation PXRuntimeReadSnapshot
@synthesize securitySettings = _securitySettings;
- (NSDictionary *)securitySettings {
    if (gViewThrows) [NSException raise:@"fixture" format:@"view read"];
    return _securitySettings;
}
@end
static PXRuntimeReadSnapshot *gView;
static PXRuntimeReadSnapshot *PXCaptureRuntimeSnapshot(void) { return gView; }
static double PXIOSVersionCacheTime(void) { atomic_fetch_add(&gClockReads, 1); return gTime; }
// Only dependency calls are substituted in the extracted policy. These paths
// never address user preferences; disk mode exercises the real source decoder.
static int PXFixtureLstat(const char *rawPath, struct stat *st) {
    NSString *path = nil, *mapped = nil;
    @try {
        path = [NSString stringWithUTF8String:rawPath];
        atomic_fetch_add(&gFileReads, 1);
        BOOL alias = [path hasPrefix:@"/private/"];
        os_unfair_lock_lock(&gFixtureReadLock);
        void (*action)(void) = gReadAction; gReadAction = NULL;
        os_unfair_lock_unlock(&gFixtureReadLock);
        if (action) action();
        if (gReadThrows) [NSException raise:@"fixture" format:@"file read"];
        int fault = alias ? gAliasPresenceError : gPrimaryPresenceError;
        if (fault) { errno = fault; return -1; }
        if (gDiskMode) {
            mapped = alias ? gAliasPath : gPrimaryPath;
            return lstat(mapped.fileSystemRepresentation, st);
        }
        if (!(alias ? gSecond : gFirst)) { errno = ENOENT; return -1; }
        st->st_mode = S_IFREG | 0600;
        return 0;
    } @finally { path = nil; mapped = nil; }
}
static NSDictionary *PXFixtureDictionary(NSString *path, NSError **error) {
    NSString *mapped = nil;
    @try {
        if (error) *error = nil;
        if (gDecodeFails) return nil;
        BOOL alias = [path hasPrefix:@"/private/"];
        if (!gDiskMode) return alias ? gSecond : gFirst;
        mapped = alias ? gAliasPath : gPrimaryPath;
        return PXReadRuntimeSourceDictionary(mapped, error);
    } @finally { path = nil; mapped = nil; }
}
#include "PXUAPolicy.inc"

// A Foundation facade, not a WebKit replacement/runtime acceptance test.
@interface WKWebView : NSObject
@property (nonatomic, strong) NSURL *URL;
@property (nonatomic, copy) NSString *customUserAgent;
@property (nonatomic, copy) NSString *lastScript;
@property (nonatomic, strong) NSURL *navigateDuringSetter;
@property (nonatomic) BOOL invalidateDuringSetter, throwSetter, throwScript;
@property (nonatomic) NSUInteger setters, scripts, offMain;
- (void)evaluateJavaScript:(NSString *)script completionHandler:(void (^)(id, NSError *))completion;
@end
@implementation WKWebView
@synthesize URL = _URL, customUserAgent = _customUserAgent;
- (NSURL *)URL { if (![NSThread isMainThread]) _offMain++; return _URL; }
- (void)setCustomUserAgent:(NSString *)ua {
    if (![NSThread isMainThread]) _offMain++;
    _setters++; _customUserAgent = [ua copy];
    if (_navigateDuringSetter) _URL = _navigateDuringSetter;
    if (_invalidateDuringSetter) PXUAPolicyInvalidate();
    if (_throwSetter) [NSException raise:@"fixture" format:@"setter"];
}
- (void)evaluateJavaScript:(NSString *)script completionHandler:(void (^)(id, NSError *))completion {
    (void)completion;
    if (![NSThread isMainThread]) _offMain++;
    _scripts++; _lastScript = [script copy];
    if (_throwScript) [NSException raise:@"fixture" format:@"script"];
}
@end
#include "PXUASync.inc"

static void SetSettings(NSDictionary *settings) {
    gFirst = settings; gSecond = nil; gDefaults = nil;
    gView = [PXRuntimeReadSnapshot new]; gView.valid = YES; gView.securitySettings = settings;
    PXUAPolicyInvalidate();
}
static void PumpMain(void) {
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; });
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 5;
    while (!done && CFAbsoluteTimeGetCurrent() < end) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    CHECK(done, "main queue drains within bound");
}
static void SetSync(BOOL all, BOOL js) {
    SetSettings(@{@"uaSyncHeaderAndJS": @YES, @"uaSyncApplyAllWebViews": @(all), @"uaSyncInjectJS": @(js)});
}
static WKWebView *View(NSString *host) {
    WKWebView *view = [WKWebView new];
    view.URL = [NSURL URLWithString:[@"https://" stringByAppendingString:host]];
    PXUASyncRegisterWKWebView(view); return view;
}
static void Apply(NSString *host, NSString *ua) { PXUASyncApplyToWebViewsForHost(host, ua, PXUASyncEpoch()); }
static void InvalidateInRead(void) { PXUAPolicyInvalidate(); }
static void ReenterInRead(void) {
    PXUAPolicyValues nested = PXUACurrentPolicy();
    CHECK(!nested.syncEnabled && nested.applyAll && !nested.debug.masterEnabled, "recursive policy provider receives pure defaults");
}

static void PolicyTests(void) {
    SetSettings(@{});
    PXUAPolicyValues p = PXUACurrentPolicy();
    CHECK(!p.debug.masterEnabled && !p.debug.traceEnabled && !p.mobileBuild && !p.syncEnabled, "disabled defaults preserved");
    CHECK(p.debug.scopeSafari && p.debug.scopeSafariViewService && p.debug.scopeWebKit, "scope defaults preserved");
    CHECK(p.debug.hook_init && p.debug.hook_setCustomUserAgent && p.debug.hook_appNameUA && p.debug.hook_requestHeaderUA && p.debug.hook_sfUserAgentWithDomain && p.debug.hook_sfDefaultUA, "hook defaults preserved");
    CHECK(p.debug.sensitiveHostExemptionsEnabled && p.fileLog && p.applyAll && p.injectJS, "sensitive host and sync defaults preserved");
    SetSettings(@{@"debugSafariUAMasterEnabled": @YES, @"debugSafariUATraceEnabled": @YES,
        @"debugSafariUAScope_applySafari": @NO, @"debugSafariUAScope_applySafariViewService": @NO, @"debugSafariUAScope_applyWebKit": @NO,
        @"debugSafariUA_WKWebView_init": @NO, @"debugSafariUA_WKWebView_setCustomUserAgent": @NO,
        @"debugSafariUA_WKWebViewConfiguration_appNameUA": @NO, @"debugSafariUA_NSURLRequest_setHeaderUA": @NO,
        @"debugSafariUA_SFUserAgentController_userAgentWithDomain": @NO, @"debugSafariUA_SFUserAgentController_defaultUA": @NO,
        @"debugSafariUA_SensitiveHostExemptionsEnabled": @NO, @"uaSpoofMobileBuildEnabled": @YES,
        @"uaSyncJSOnlyFromRequests": @YES, @"debugSafariUA_LogFileEnabled": @NO, @"uaSyncApplyAllWebViews": @NO, @"uaSyncInjectJS": @NO});
    p = PXUACurrentPolicy();
    CHECK(p.debug.masterEnabled && p.debug.traceEnabled && p.mobileBuild && p.syncEnabled, "explicit enables and JS-only OR preserved");
    CHECK(!p.debug.scopeSafari && !p.debug.scopeSafariViewService && !p.debug.scopeWebKit, "explicit scope disables preserved");
    CHECK(!p.debug.hook_init && !p.debug.hook_setCustomUserAgent && !p.debug.hook_appNameUA && !p.debug.hook_requestHeaderUA && !p.debug.hook_sfUserAgentWithDomain && !p.debug.hook_sfDefaultUA, "explicit hook disables preserved");
    CHECK(!p.debug.sensitiveHostExemptionsEnabled && !p.fileLog && !p.applyAll && !p.injectJS, "explicit secondary disables preserved");
    SetSettings(@{@"uaSyncHeaderAndJS": @"YES", @"uaSpoofMobileBuildEnabled": @"1", @"uaSyncInjectJS": @"0"});
    p = PXUACurrentPolicy();
    CHECK(p.syncEnabled && p.mobileBuild && !p.injectJS, "legacy string booleans accepted");
    SetSettings(@{@"uaSyncHeaderAndJS": @[], @"debugSafariUAMasterEnabled": @{}, @"uaSyncInjectJS": NSNull.null});
    gDefaults = @{@"debugSafariUAMasterEnabled": @YES, @"uaSyncHeaderAndJS": @YES};
    p = PXUACurrentPolicy();
    CHECK(!p.syncEnabled && !p.debug.masterEnabled && p.injectJS, "malformed present values use defaults without fallback or selector crash");
    // Unrelated direct helpers must also release provider inputs under plain ARC exceptions.
    CHECK(PXIOSVersionTimeIsFresh(0, 0, YES, 1), "zero timestamp valid");
    CHECK(!PXIOSVersionTimeIsFresh(0, 1, YES, 1) && !PXIOSVersionTimeIsFresh(NAN, 0, YES, 1), "rollback and unavailable clock rejected");
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    unsigned files = atomic_load(&gFileReads), suites = atomic_load(&gSuites), clocks = atomic_load(&gClockReads);
    SetSettings(@{@"uaSyncHeaderAndJS": @YES});
    p = PXUACurrentPolicy();
    gView.securitySettings = @{}; // Same-view association stays immutable.
    CHECK(PXUACurrentPolicy().syncEnabled, "RootHide packet memo belongs to captured view");
    SetSettings(@{});
    CHECK(!PXUACurrentPolicy().syncEnabled, "RootHide new view cannot reuse old policy");
    gView = nil; gDefaults = @{@"uaSyncHeaderAndJS": @YES};
    CHECK(!PXUACurrentPolicy().syncEnabled, "RootHide pending view has no live defaults fallback");
    SetSettings(@{}); gView.valid = NO;
    CHECK(!PXUACurrentPolicy().syncEnabled, "RootHide invalid view has pure defaults");
    SetSettings(@{}); gViewThrows = YES;
    BOOL caught = NO;
    @try { (void)PXUACurrentPolicy(); } @catch (__unused NSException *e) { caught = YES; }
    gViewThrows = NO;
    CHECK(caught && !gUALoadingPolicy && !PXUACurrentPolicy().syncEnabled, "RootHide provider exception restores reentry guard");
    CHECK(files == atomic_load(&gFileReads) && suites == atomic_load(&gSuites) && clocks == atomic_load(&gClockReads), "RootHide never probes files defaults suites or clock");
#else
    SetSettings(@{}); gSecond = @{@"uaSyncHeaderAndJS": @YES}; gDefaults = @{@"uaSyncInjectJS": @NO};
    unsigned files = atomic_load(&gFileReads), suites = atomic_load(&gSuites);
    p = PXUACurrentPolicy();
    CHECK(!p.syncEnabled && !p.injectJS, "first empty dictionary wins; missing key falls back per defaults");
    CHECK(atomic_load(&gFileReads) == files + 1 && atomic_load(&gSuites) == suites + 1, "one file probe and one suite on cold packet");
    files = atomic_load(&gFileReads); suites = atomic_load(&gSuites);
    for (int i = 0; i < 100; i++) (void)PXUACurrentPolicy();
    CHECK(files == atomic_load(&gFileReads) && suites == atomic_load(&gSuites), "warm packet has zero file or suite work");
    gTime = 1000.5; (void)PXUACurrentPolicy();
    CHECK(files == atomic_load(&gFileReads), "one-second cache remains fresh inside TTL");
    gTime = 1001; (void)PXUACurrentPolicy();
    CHECK(files + 1 == atomic_load(&gFileReads), "TTL boundary is exclusive");
    SetSettings(nil); gSecond = @{@"uaSyncHeaderAndJS": @YES};
    files = atomic_load(&gFileReads); CHECK(PXUACurrentPolicy().syncEnabled, "second file used only when first absent");
    CHECK(files + 2 == atomic_load(&gFileReads), "cold miss probes at most two paths");
    SetSettings(nil); gDefaults = @{@"uaSyncHeaderAndJS": @YES};
    CHECK(PXUACurrentPolicy().syncEnabled, "both absent paths preserve defaults compatibility");
    for (int fault = 0; fault < 3; fault++) {
        SetSettings(@{}); gSecond = @{@"uaSyncHeaderAndJS": @YES};
        gDefaults = @{@"uaSyncHeaderAndJS": @YES, @"uaSyncInjectJS": @NO};
        gDecodeFails = fault == 0;
        gPrimaryPresenceError = fault == 1 ? EACCES : fault == 2 ? ENOTDIR : 0;
        files = atomic_load(&gFileReads); suites = atomic_load(&gSuites);
        unsigned reads = atomic_load(&gDefaultReads);
        p = PXUACurrentPolicy();
        CHECK(!p.syncEnabled && p.injectJS && !p.debug.masterEnabled, "failed canonical source uses existing policy defaults");
        CHECK(atomic_load(&gFileReads) == files + 1 && atomic_load(&gSuites) == suites && atomic_load(&gDefaultReads) == reads,
              "failed canonical source skips pathname alias and defaults backend");
        gDecodeFails = NO; gPrimaryPresenceError = 0;
        files = atomic_load(&gFileReads);
        CHECK(!PXUACurrentPolicy().syncEnabled, "failed source policy retains ordinary packet TTL");
        CHECK(atomic_load(&gFileReads) == files && atomic_load(&gSuites) == suites,
              "warm failed-source packet does not poll disk or defaults repeatedly");
        PXUAPolicyInvalidate();
        CHECK(PXUACurrentPolicy().syncEnabled, "invalidation allows valid source missing-key compatibility recovery");
    }
    SetSettings(nil); gDefaults = @{@"uaSyncHeaderAndJS": @YES}; gAliasPresenceError = EACCES;
    CHECK(!PXUACurrentPolicy().syncEnabled, "unreadable alias after canonical absence skips defaults");
    gAliasPresenceError = 0;
    SetSettings(@{@"uaSyncHeaderAndJS": @YES}); gReadAction = InvalidateInRead;
    CHECK(!PXUACurrentPolicy().syncEnabled && !gUAPolicyValid, "invalidated loader cannot publish or return stale policy");
    CHECK(PXUACurrentPolicy().syncEnabled, "next load recovers after canceled publication");
    SetSettings(@{}); gReadAction = ReenterInRead; (void)PXUACurrentPolicy();
    SetSettings(@{}); gReadThrows = YES; BOOL caught = NO;
    @try { (void)PXUACurrentPolicy(); } @catch (__unused NSException *e) { caught = YES; }
    gReadThrows = NO;
    CHECK(caught && !gUALoadingPolicy && !PXUACurrentPolicy().syncEnabled, "rootful provider exception restores reentry guard");
    SetSettings(@{}); gTime = NAN; (void)PXUACurrentPolicy();
    CHECK(!gUAPolicyValid, "failed monotonic clock never leaves immortal cache");
    gTime = 2000;
#endif
    SetSettings(@{@"debugSafariUAMasterEnabled": @YES, @"debugSafariUATraceEnabled": @YES, @"uaSyncHeaderAndJS": @YES});
    dispatch_group_t group = dispatch_group_create();
    atomic_uint torn = 0;
    // Stable immutable provider roots; only packet publication/invalidation is concurrent.
    atomic_uint *tornPointer = &torn;
    for (int i = 0; i < 64; i++) dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @autoreleasepool {
            PXUAPolicyValues sample = PXUACurrentPolicy();
            if (!(sample.debug.masterEnabled == sample.debug.traceEnabled && sample.debug.traceEnabled == sample.syncEnabled)) atomic_fetch_add(tornPointer, 1);
        }
    });
    CHECK(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, "concurrent policy loads complete");
    CHECK(atomic_load(&torn) == 0, "concurrent readers see whole policy packets");
}

static void PolicyLifetimeTests(void) {
    __weak NSDictionary *weakSettings;
    __weak PXFixtureDefaults *weakDefaults;
    __weak NSObject *weakToken;
    BOOL caught = NO;
    @autoreleasepool {
        NSDictionary *settings = nil;
        PXFixtureDefaults *defaults = nil;
        NSObject *token = nil;
        @try {
            token = [NSObject new]; settings = @{@"held-token": token}; defaults = [PXFixtureDefaults new];
            weakSettings = settings; weakDefaults = defaults; weakToken = token;
            gDefaultsThrow = YES;
            (void)PXUABuildPolicy(settings, defaults);
        } @catch (__unused NSException *e) { caught = YES; }
        @finally { settings = nil; defaults = nil; token = nil; gDefaultsThrow = NO; }
    }
    CHECK(caught && !weakSettings && !weakDefaults && !weakToken, "policy builder and typed helper release provider inputs after exception and pool drain");
}

#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static void WriteSource(id value, NSString *path) {
    NSData *data = nil;
    @try {
        data = [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        CHECK(data && [data writeToFile:path atomically:YES], "disk fixture writes property list");
    } @finally { value = nil; path = nil; data = nil; }
}

static void PolicyDiskTests(void) {
    NSString *root = nil;
    NSFileManager *files = nil;
    @try {
        files = NSFileManager.defaultManager;
        root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        CHECK([files createDirectoryAtPath:root withIntermediateDirectories:NO attributes:nil error:NULL], "UA disk fixture creates private root");
        gPrimaryPath = [root stringByAppendingPathComponent:@"primary.plist"];
        gAliasPath = [root stringByAppendingPathComponent:@"alias.plist"];
        gDiskMode = YES;
        SetSettings(nil); gDefaults = @{@"uaSyncHeaderAndJS": @YES, @"uaSyncInjectJS": @NO};
        PXUAPolicyValues p = PXUACurrentPolicy();
        CHECK(p.syncEnabled && !p.injectJS, "real absent sources retain per-key defaults");
        WriteSource(@{@"uaSyncHeaderAndJS": @YES}, gAliasPath);
        PXUAPolicyInvalidate();
        CHECK(PXUACurrentPolicy().syncEnabled, "real alias is accepted after canonical ENOENT");
        WriteSource(@{@"uaSyncHeaderAndJS": @NO, @"uaSyncInjectJS": @YES}, gPrimaryPath);
        PXUAPolicyInvalidate(); p = PXUACurrentPolicy();
        CHECK(!p.syncEnabled && p.injectJS, "real canonical false wins over legacy true");
        WriteSource(@{}, gPrimaryPath); PXUAPolicyInvalidate();
        CHECK(PXUACurrentPolicy().syncEnabled, "real empty canonical dictionary permits missing-key defaults");
        WriteSource(@{@"uaSyncHeaderAndJS": @[], @"uaSyncInjectJS": @{}}, gPrimaryPath);
        PXUAPolicyInvalidate(); p = PXUACurrentPolicy();
        CHECK(!p.syncEnabled && p.injectJS, "real malformed present fields keep typed policy defaults");
        for (int fault = 0; fault < 7; fault++) {
            CHECK([files removeItemAtPath:gPrimaryPath error:NULL], "disk case removes previous source");
            switch (fault) {
                case 0:
                    CHECK([[@"broken" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:gPrimaryPath atomically:YES], "disk case writes corrupt bytes");
                    break;
                case 1:
                    CHECK([[NSData data] writeToFile:gPrimaryPath atomically:YES], "disk case writes empty file");
                    break;
                case 2:
                    WriteSource(@[@"wrong root"], gPrimaryPath);
                    break;
                case 3:
                    CHECK([files createDirectoryAtPath:gPrimaryPath withIntermediateDirectories:NO attributes:nil error:NULL], "disk case creates nonregular source");
                    break;
                case 4:
                    CHECK(symlink(gAliasPath.fileSystemRepresentation, gPrimaryPath.fileSystemRepresentation) == 0, "disk case creates source symlink");
                    break;
                case 5:
                    CHECK([[NSData data] writeToFile:gPrimaryPath atomically:YES] && truncate(gPrimaryPath.fileSystemRepresentation, 64 * 1024 * 1024 + 1) == 0,
                          "disk case creates oversized sparse source");
                    break;
                case 6:
                    WriteSource(@{}, gPrimaryPath); gPrimaryPresenceError = EACCES;
                    break;
            }
            unsigned probes = atomic_load(&gFileReads), suites = atomic_load(&gSuites), reads = atomic_load(&gDefaultReads);
            PXUAPolicyInvalidate(); p = PXUACurrentPolicy();
            CHECK(!p.syncEnabled && p.injectJS && !p.debug.masterEnabled, "real failed canonical source cannot restore stale enablement");
            CHECK(atomic_load(&gFileReads) == probes + 1 && atomic_load(&gSuites) == suites && atomic_load(&gDefaultReads) == reads,
                  "real failed canonical source performs no alias or legacy defaults lookup");
            gPrimaryPresenceError = 0;
        }
        CHECK([files removeItemAtPath:gPrimaryPath error:NULL], "disk case removes canonical for bad alias");
        CHECK([[NSData data] writeToFile:gAliasPath atomically:YES], "disk case corrupts alias after canonical absence");
        unsigned suites = atomic_load(&gSuites);
        PXUAPolicyInvalidate();
        CHECK(!PXUACurrentPolicy().syncEnabled && atomic_load(&gSuites) == suites, "real malformed alias also suppresses defaults");
        WriteSource(@{@"uaSyncHeaderAndJS": @YES}, gPrimaryPath);
        PXUAPolicyInvalidate();
        CHECK(PXUACurrentPolicy().syncEnabled, "real repaired canonical source recovers after invalidation");
    } @finally {
        gDiskMode = NO; gPrimaryPresenceError = gAliasPresenceError = 0;
        if (root) [files removeItemAtPath:root error:NULL];
        gPrimaryPath = nil; gAliasPath = nil; files = nil; root = nil;
        SetSettings(@{});
    }
}
#endif

// NSHashTable.count may include zeroed weak slots until internal compaction.
// Enumerate live objects and drain the temporary strong snapshot immediately.
static NSUInteger LiveViewCount(void) {
    @autoreleasepool { return gWKWebViews.allObjects.count; }
}
// Declare each weak pointer separately so its ownership is unambiguous.
static WKWebView * __weak gWeakOneEnd;
static WKWebView * __weak gWeakTwoEnd;

static void SyncTests(void) {
    gWKWebViews = nil; SetSettings(@{});
    WKWebView *one = View(@"example.com"); PXUASyncRegisterWKWebView(one);
    WKWebView *two = View(@"other.com");
    CHECK(LiveViewCount() == 2, "weak pointer-identity registry deduplicates views");
    Apply(@"example.com", @"disabled"); PumpMain();
    CHECK(one.setters == 0 && two.setters == 0, "disabled sync tracks without applying");
    SetSync(NO, YES); Apply(@"EXAMPLE.COM", @"first"); PumpMain();
    CHECK(one.setters == 1 && one.scripts == 1 && two.setters == 0, "later enable reaches existing matching view only");
    CHECK([one.customUserAgent isEqualToString:@"first"], "sync passes exact frozen UA to setter");
    SetSync(YES, NO); Apply(@"example.com", @"all"); PumpMain();
    CHECK(one.setters == 2 && two.setters == 1 && one.scripts == 1 && two.scripts == 0, "apply-all and JS-off policies preserved");
    SetSync(NO, YES);
    NSUInteger before = one.setters;
    Apply(@"example.com", @"canceled"); PXUAPolicyInvalidate(); PumpMain();
    CHECK(one.setters == before, "invalidation revokes queued job even when sync remains enabled");
    Apply(@"example.com", @"navigation"); one.URL = [NSURL URLWithString:@"https://new.example/"]; PumpMain();
    CHECK(one.setters == before, "host checked on main after navigation before job");
    one.URL = [NSURL URLWithString:@"https://example.com/"];
    one.navigateDuringSetter = [NSURL URLWithString:@"https://new.example/"];
    NSUInteger scripts = one.scripts;
    Apply(@"example.com", @"nav-in-setter"); PumpMain();
    CHECK(one.setters == before + 1 && one.scripts == scripts, "host rechecked after setter navigation before JS");
    one.navigateDuringSetter = nil; one.URL = [NSURL URLWithString:@"https://example.com/"];
    one.invalidateDuringSetter = YES;
    Apply(@"example.com", @"invalidate-in-setter"); PumpMain();
    CHECK(one.scripts == scripts && !gUASyncApplying, "setter invalidation suppresses JS and restores TLS");
    one.invalidateDuringSetter = NO;
    one.throwSetter = YES;
    Apply(@"example.com", @"throw"); PumpMain();
    CHECK(!gUASyncApplying && one.scripts == scripts, "setter exception restores TLS without JS");
    // Per-view failure cannot stop the remaining registry entries (unordered table).
    SetSync(YES, NO);
    NSUInteger otherBefore = two.setters;
    Apply(@"example.com", @"continue-after-throw"); PumpMain();
    CHECK(two.setters == otherBefore + 1, "one throwing view does not suppress other views");
    SetSync(NO, YES);
    one.throwSetter = NO; one.throwScript = YES;
    Apply(@"example.com", @"throw-js"); PumpMain();
    CHECK(!gUASyncApplying && one.scripts == scripts + 1, "JS exception restores TLS");
    one.throwScript = NO;
    gUASyncApplying = YES;
    PXUASyncApplyToView(one, @"example.com", @"nested", PXUACurrentPolicy(), PXUASyncEpoch());
    CHECK(gUASyncApplying, "nested sync restores previous true guard"); gUASyncApplying = NO;
    one.throwSetter = YES; gUASyncApplying = YES;
    @try { PXUASyncApplyToView(one, @"example.com", @"nested-throw", PXUACurrentPolicy(), PXUASyncEpoch()); }
    @catch (__unused NSException *e) { }
    CHECK(gUASyncApplying, "nested throwing sync restores previous true guard");
    gUASyncApplying = NO; one.throwSetter = NO;
    NSMutableString *host = [@"example.com" mutableCopy], *ua = [@"immutable-job" mutableCopy];
    Apply(host, ua); [host setString:@"other.com"]; [ua setString:@"mutated"]; PumpMain();
    CHECK([one.customUserAgent isEqualToString:@"immutable-job"], "queued job copies mutable host and UA inputs");
    NSString *special = @"quote'\"\\\n\r\t\u2028\u2029";
    NSString *script = PXUASyncScript(special);
    NSString *prefix = @"(function(){try{var value=";
    NSRange tail = [script rangeOfString:@";Object.defineProperty"];
    NSString *literal = [script substringWithRange:NSMakeRange(prefix.length, tail.location - prefix.length)];
    NSString *array = [NSString stringWithFormat:@"[%@]", literal];
    NSArray *decoded = [NSJSONSerialization JSONObjectWithData:[array dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    CHECK([decoded.firstObject isEqualToString:special], "JS literal roundtrips quotes slash newlines and Unicode separators");
    CHECK([script rangeOfString:@"\u2028"].location == NSNotFound && [script rangeOfString:@"\u2029"].location == NSNotFound, "legacy JS source has no raw separator characters");
    SetSync(NO, YES);
    before = one.setters;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    gViewThrows = YES;
#else
    gReadThrows = YES;
#endif
    Apply(@"example.com", @"policy-exception"); PumpMain();
    gViewThrows = NO; gReadThrows = NO;
    CHECK(one.setters == before && !gUALoadingPolicy && !gUASyncApplying, "queued policy exception is contained without poisoning guards");
    __weak WKWebView *weakView;
    @autoreleasepool {
        WKWebView *temporary = View(@"example.com"); weakView = temporary;
        Apply(@"example.com", @"pending"); temporary = nil;
    }
    CHECK(!weakView, "pending job does not retain registered view before main execution"); PumpMain();
    CHECK(LiveViewCount() == 2, "weak registry drops deallocated views");
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @autoreleasepool {
            WKWebView *temporary = [WKWebView new];
            PXUASyncRegisterWKWebView(temporary); temporary = nil;
            PXUASyncApplyToWebViewsForHost(@"example.com", @"background", PXUASyncEpoch());
        }
        dispatch_semaphore_signal(finished);
    });
    CHECK(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, "background caller returns without waiting for main");
    PumpMain();
    CHECK([one.customUserAgent isEqualToString:@"background"] && one.offMain == 0 && two.offMain == 0, "background apply touches all UI only on main");
    CHECK(LiveViewCount() == 2, "background weak registration does not resurrect expired view");
    // Direct helper also rejects a background caller without touching the facade.
    before = one.setters;
    __weak WKWebView *weakOne = one;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        WKWebView *owner = nil;
        @try { owner = weakOne; PXUASyncApplyToView(owner, @"example.com", @"wrong-thread", PXUADefaultPolicy(), PXUASyncEpoch()); }
        @finally { owner = nil; }
        dispatch_semaphore_signal(finished);
    });
    CHECK(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0 && one.setters == before, "direct helper rejects background UI access");
    gWeakOneEnd = one; gWeakTwoEnd = two;
    one = nil; two = nil; script = nil; decoded = nil; literal = nil; array = nil; special = nil; host = nil; ua = nil;
    // An autoreleasepool around SyncTests in main drains temporary allObjects snapshots.
    // main checks both weak references after this pool drains.
}

int main(void) {
    @autoreleasepool { PolicyTests(); }
    @autoreleasepool { PolicyLifetimeTests(); }
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    @autoreleasepool { PolicyDiskTests(); }
#endif
    @autoreleasepool { SyncTests(); }
    NSUInteger remaining = LiveViewCount();
    BOOL oneAlive = gWeakOneEnd != nil, twoAlive = gWeakTwoEnd != nil;
    if (oneAlive || twoAlive || remaining) fprintf(stderr, "UA lifetime: one=%d two=%d live=%lu\n", oneAlive, twoAlive, (unsigned long)remaining);
    CHECK(!oneAlive && !twoAlive && remaining == 0, "registry owns no views after caller and pool release");
    gWKWebViews = nil; gView = nil; gFirst = nil; gSecond = nil; gDefaults = nil;
    fprintf(stdout, "UA policy/sync: %lu/%lu checks passed\n", (unsigned long)(gChecks - gFailures), (unsigned long)gChecks);
    return gFailures ? 1 : 0;
}
