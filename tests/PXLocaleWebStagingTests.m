#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#include <stdio.h>
#include <stdatomic.h>

static NSUInteger gChecks, gFailures, gFactories, gFactoryNilAt;
static atomic_uint gOperations, gProjections, gJSONs, gOffMain;
static BOOL gScoped = YES, gScopeThrows, gProjectionThrows, gDeviceThrows, gScreenEnabled, gFingerprintEnabled, gDeviceAdds;
static NSInteger gJSONFault;
static NSString *gZone, *gBundleOverride;
static NSUInteger gDevices;
#define CHECK(value, label) do { gChecks++; if (!(value)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
#define PX_RUNTIME_READ_OPERATION ((void)atomic_fetch_add(&gOperations, 1))
typedef NS_ENUM(NSUInteger, LTZProjectionKind) { LTZProjectionTimeZoneName = 5 };
typedef NS_ENUM(NSInteger, WKUserScriptInjectionTime) { WKUserScriptInjectionTimeAtDocumentStart = 0 };

@interface WKUserScript : NSObject
@property (nonatomic, readonly, copy) NSString *source;
@property (nonatomic, readonly) WKUserScriptInjectionTime injectionTime;
@property (nonatomic, readonly) BOOL forMainFrameOnly;
@property (nonatomic) BOOL sourceThrows;
- (instancetype)initWithSource:(NSString *)source injectionTime:(WKUserScriptInjectionTime)time forMainFrameOnly:(BOOL)only;
@end
@implementation WKUserScript
@synthesize source = _source, injectionTime = _injectionTime, forMainFrameOnly = _forMainFrameOnly;
- (instancetype)initWithSource:(NSString *)source injectionTime:(WKUserScriptInjectionTime)time forMainFrameOnly:(BOOL)only {
    @try {
        self = [super init]; gFactories++;
        if (gFactoryNilAt && gFactories == gFactoryNilAt) { self = nil; return nil; }
        if (self) { _source = [source copy]; _injectionTime = time; _forMainFrameOnly = only; }
        return self;
    } @finally { source = nil; }
}
- (NSString *)source {
    if (_sourceThrows) [NSException raise:@"fixture" format:@"script source"];
    return _source;
}
@end

@class WKUserContentController;
static void (*gAddAction)(WKUserContentController *);
static void (*gGetAction)(WKUserContentController *);
@interface WKUserContentController : NSObject
@property (nonatomic, strong) NSMutableArray<WKUserScript *> *storage;
@property (nonatomic, readonly, copy) NSArray<WKUserScript *> *userScripts;
@property (nonatomic) NSUInteger gets, adds, removes, throwBeforeAt, throwAfterAt;
@property (nonatomic) BOOL getThrows, getNil;
- (void)addUserScript:(WKUserScript *)script;
- (void)removeAllUserScripts;
@end
@implementation WKUserContentController
- (instancetype)init { if ((self = [super init])) _storage = [NSMutableArray new]; return self; }
- (NSArray *)userScripts {
    _gets++; if (![NSThread isMainThread]) atomic_fetch_add(&gOffMain, 1);
    if (gGetAction) { void (*action)(WKUserContentController *) = gGetAction; gGetAction = NULL; action(self); }
    if (_getThrows) [NSException raise:@"fixture" format:@"userScripts"];
    return _getNil ? nil : [_storage copy];
}
- (void)addUserScript:(WKUserScript *)script {
    @try {
        _adds++; if (![NSThread isMainThread]) atomic_fetch_add(&gOffMain, 1);
        if (_throwBeforeAt == _adds) [NSException raise:@"fixture" format:@"before add"];
        [_storage addObject:script];
        if (gAddAction) { void (*action)(WKUserContentController *) = gAddAction; gAddAction = NULL; action(self); }
        if (_throwAfterAt == _adds) [NSException raise:@"fixture" format:@"after add"];
    } @finally { script = nil; }
}
- (void)removeAllUserScripts { _removes++; [_storage removeAllObjects]; }
@end

static BOOL LTZShouldApply(void) {
    if (gScopeThrows) [NSException raise:@"fixture" format:@"scope"];
    return gScoped;
}
static id LTZProject(LTZProjectionKind kind, NSArray *original) {
    @try {
        (void)kind; atomic_fetch_add(&gProjections, 1);
        if (gProjectionThrows) [NSException raise:@"fixture" format:@"projection"];
        return gZone;
    } @finally { original = nil; }
}
static NSData *PXFixtureJSON(NSArray *packet) {
    @try {
        atomic_fetch_add(&gJSONs, 1);
        if (gJSONFault == 2) [NSException raise:@"fixture" format:@"JSON"];
        return gJSONFault == 1 ? nil : [NSJSONSerialization dataWithJSONObject:packet options:0 error:NULL];
    } @finally { packet = nil; }
}
#include "PXLTZWeb.inc"

static WKUserScript *Script(NSString *source) {
    @try { return [[WKUserScript alloc] initWithSource:source injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO]; }
    @finally { source = nil; }
}
static void PXInstallDeviceSpecUserScripts(WKUserContentController *controller) {
    WKUserScript *script = nil;
    @try {
        gDevices++;
        if (gDeviceThrows) [NSException raise:@"fixture" format:@"device child"];
        if (gDeviceAdds) { script = Script(@"// fixture device"); [controller addUserScript:script]; }
    } @finally { controller = nil; script = nil; }
}
static NSString *PXFixtureBundleID(void) { return gBundleOverride ?: @"com.fixture.web"; }
static BOOL PXDisplayWebScreenSpoofEnabled(void) { return gScreenEnabled; }
static NSDictionary *PXReadCurrentDeviceIdsForFingerprint(void) { return @{}; }
static NSString *PXBuildWebScreenSpoofScript(NSDictionary *ids) { (void)ids; return @"// __weaponx_screen_spoof__"; }
static BOOL shouldProtectBundle(NSString *bundle) { (void)bundle; return gFingerprintEnabled; }
static NSString *PXBuildSeededFingerprintProtectionScript(NSString *bundle) { (void)bundle; return @"// __weaponx_fp_spoof__"; }
static NSString *PXBuildFingerprintRuntimeUpdateScript(NSString *bundle, NSString **marker) {
    (void)bundle; if (marker) *marker = @"fixture-runtime"; return @"// fixture-runtime";
}
#include "PXDocumentStartOwner.inc"

static NSUInteger Count(WKUserContentController *controller, NSString *prefix) {
    NSUInteger count = 0;
    for (WKUserScript *script in controller.storage) if ([script.source hasPrefix:prefix]) count++;
    return count;
}
static id LastValue(WKUserContentController *controller) {
    NSString *source = nil, *json = nil; NSData *data = nil; NSArray *packet = nil;
    @try {
        source = controller.storage.lastObject.source;
        if (!source) return nil;
        NSRange start = [source rangeOfString:@"=("], end = [source rangeOfString:@")[0]" options:NSBackwardsSearch];
        if (start.location == NSNotFound || end.location == NSNotFound || end.location < NSMaxRange(start)) return nil;
        json = [source substringWithRange:NSMakeRange(NSMaxRange(start), end.location - NSMaxRange(start))];
        data = [json dataUsingEncoding:NSUTF8StringEncoding];
        packet = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        return packet.firstObject;
    } @finally { controller = nil; source = nil; json = nil; data = nil; packet = nil; }
}
static BOOL LastIsNull(WKUserContentController *controller) { return LastValue(controller) == NSNull.null; }
static void Reset(void) {
    gScoped = YES; gZone = @"Asia/Tokyo"; gScopeThrows = gProjectionThrows = gDeviceThrows = NO;
    gScreenEnabled = gFingerprintEnabled = gDeviceAdds = NO; gJSONFault = 0; gFactoryNilAt = 0;
    gAddAction = gGetAction = NULL; gBundleOverride = nil;
}
static void JSONTests(void) {
    Reset();
    for (id raw in @[@"Asia/Tokyo", @"quote\"slash\\line\n\u2028\u2029", NSNull.null]) {
        NSString *json = LTZJavaScriptJSONValue(raw == NSNull.null ? nil : raw);
        NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
        NSArray *packet = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        CHECK(packet.count == 1 && [packet.firstObject isEqual:raw], "Foundation JSON payload roundtrip does not depend on slash or Unicode escape spelling");
    }
}
static void BasicTests(void) {
    Reset(); WKUserContentController *controller = [WKUserContentController new];
    WKUserScript *foreign = Script(@"// foreign: untouched"); [controller.storage addObject:foreign];
    PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(controller.storage.count == 3 && controller.storage[0] == foreign, "first stage appends base and config without touching foreign script");
    CHECK(Count(controller, @"// __weaponx_timezone_spoof__") == 1 && Count(controller, @"// __weaponx_timezone_config__") == 1, "first stage owns one base and config");
    CHECK(controller.storage[1].injectionTime == WKUserScriptInjectionTimeAtDocumentStart && !controller.storage[1].forMainFrameOnly && !controller.storage[2].forMainFrameOnly,
          "owned scripts remain document-start and all-frame");
    NSUInteger factories = gFactories, adds = controller.adds; unsigned json = atomic_load(&gJSONs);
    for (int i = 0; i < 20; i++) PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(controller.adds == adds && gFactories == factories && atomic_load(&gJSONs) == json, "unchanged actual scripts reuse memo without script factory or JSON allocation");
    [controller removeAllUserScripts]; PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(controller.storage.count == 2, "removeAll at unchanged state repairs base and config despite old memo");
    [controller.storage removeObjectAtIndex:0]; PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(controller.storage.count == 3 && [controller.storage[1].source hasPrefix:@"// __weaponx_timezone_spoof__"], "partial base removal stages base followed by fresh config");
    gZone = @"America/New_York"; PXInstallLocaleTimeZoneUserScript(controller);
    CHECK([LastValue(controller) isEqual:@"America/New_York"], "changed timezone stages latest configuration");
    adds = controller.adds; gScoped = NO; gJSONFault = 2; unsigned projections = atomic_load(&gProjections); json = atomic_load(&gJSONs);
    PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(LastIsNull(controller) && controller.adds == adds + 1 && atomic_load(&gProjections) == projections, "scope revocation stages null without reading timezone source");
    CHECK(atomic_load(&gJSONs) == json, "null revocation packet needs no JSON provider"); gJSONFault = 0;
    adds = controller.adds; PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(controller.adds == adds, "repeated disabled state does not append duplicate null config");
    WKUserContentController *pristine = [WKUserContentController new]; [pristine.storage addObject:foreign];
    PXInstallLocaleTimeZoneUserScript(pristine);
    CHECK(pristine.storage.count == 1 && pristine.adds == 0, "unscoped pristine controller receives no owned scripts");
    gScoped = YES; gZone = @"Asia/Tokyo"; PXInstallLocaleTimeZoneUserScript(controller);
    CHECK([LastValue(controller) isEqual:@"Asia/Tokyo"], "reenablement stages current config");
    CHECK(controller.removes == 1, "installer itself never removes user scripts");
    // Mutable projection values must not mutate memo state while leaving source stale.
    WKUserContentController *mutableController = [WKUserContentController new];
    NSMutableString *mutableZone = [@"Asia/Tokyo" mutableCopy]; gZone = mutableZone;
    PXInstallLocaleTimeZoneUserScript(mutableController); [mutableZone setString:@"Europe/London"];
    PXInstallLocaleTimeZoneUserScript(mutableController);
    CHECK([LastValue(mutableController) isEqual:@"Europe/London"], "memo detaches mutable desired timezone before publication");
    controller = nil; foreign = nil; pristine = nil; mutableController = nil; mutableZone = nil; Reset();
}
static void ReenterInstaller(WKUserContentController *controller) {
    @try {
        NSUInteger gets = controller.gets;
        PXInstallLocaleTimeZoneUserScript(controller);
        CHECK(controller.gets == gets && objc_getAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey), "nested LTZ stage preserves inherited busy guard without reading controller");
    } @finally { controller = nil; }
}
static void ReenterOwner(WKUserContentController *controller) {
    @try {
        unsigned operations = atomic_load(&gOperations); NSUInteger devices = gDevices, gets = controller.gets;
        PXInstallDocumentStartSpoofScripts(controller);
        CHECK(atomic_load(&gOperations) == operations && gDevices == devices && controller.gets == gets,
              "nested canonical owner does not repeat capture or child pipeline");
    } @finally { controller = nil; }
}
static void FaultTests(void) {
    Reset();
    for (int fault = 0; fault < 7; fault++) {
        WKUserContentController *controller = [WKUserContentController new];
        controller.getThrows = fault == 0; gScopeThrows = fault == 1; gProjectionThrows = fault == 2;
        gJSONFault = fault == 3 ? 1 : fault == 4 ? 2 : 0;
        gFactoryNilAt = fault == 5 ? gFactories + 1 : fault == 6 ? gFactories + 2 : 0;
        PXInstallLocaleTimeZoneUserScript(controller);
        CHECK(!objc_getAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey) && !objc_getAssociatedObject(controller, &kPXLocaleTimeZoneControllerStateKey),
              "optional pre-mutation fault neither acknowledges state nor poisons busy flag");
        CHECK(controller.storage.count == 0, "all scripts are prepared before first mutation");
        controller.getThrows = NO; gScopeThrows = gProjectionThrows = NO; gJSONFault = 0; gFactoryNilAt = 0;
        PXInstallLocaleTimeZoneUserScript(controller);
        CHECK(controller.storage.count == 2, "preparation fault can retry normally"); controller = nil;
    }
    for (int fault = 0; fault < 4; fault++) {
        WKUserContentController *controller = [WKUserContentController new];
        if (fault < 2) controller.throwBeforeAt = fault + 1; else controller.throwAfterAt = fault - 1;
        PXInstallLocaleTimeZoneUserScript(controller);
        CHECK(!objc_getAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey), "add fault releases busy flag");
        controller.throwBeforeAt = controller.throwAfterAt = 0;
        PXInstallLocaleTimeZoneUserScript(controller);
        CHECK(Count(controller, @"// __weaponx_timezone_spoof__") == 1 && Count(controller, @"// __weaponx_timezone_config__") == 1,
              "retry adopts successful partial staging without duplicate owned scripts"); controller = nil;
    }
    WKUserContentController *controller = [WKUserContentController new];
    gAddAction = ReenterInstaller; PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(controller.storage.count == 2 && !objc_getAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey), "add callback reentry finishes outer LTZ stage once");
    [controller removeAllUserScripts]; controller.getNil = YES; PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(controller.adds == 2, "nil unknown userScripts result does not guess a new installation");
    controller.getNil = NO; PXInstallLocaleTimeZoneUserScript(controller); CHECK(controller.storage.count == 2, "nil userScripts recovery repairs unchanged memo");
    controller.storage[0].sourceThrows = YES; PXInstallLocaleTimeZoneUserScript(controller);
    CHECK(!objc_getAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey), "source getter fault restores LTZ busy guard");
    controller.storage[0].sourceThrows = NO;
    controller = nil; Reset();
}
static void OwnerTests(void) {
    Reset(); WKUserContentController *controller = [WKUserContentController new];
    gScreenEnabled = gFingerprintEnabled = gDeviceAdds = YES;
    gGetAction = ReenterOwner; PXInstallDocumentStartSpoofScripts(controller);
    CHECK(controller.storage.count == 6 && [controller.storage[0].source hasPrefix:@"// fixture device"] && [controller.storage[1].source hasPrefix:@"// __weaponx_timezone_spoof__"] && [controller.storage[3].source hasPrefix:@"// __weaponx_screen_spoof__"],
          "canonical owner preserves DeviceSpec LTZ screen fingerprint runtime staging order");
    CHECK(!objc_getAssociatedObject(controller, &kPXDocumentStartInstallingKey), "canonical owner releases busy guard after success");
    gDeviceAdds = NO; gDeviceThrows = YES; BOOL caught = NO;
    @try { PXInstallDocumentStartSpoofScripts(controller); } @catch (__unused NSException *e) { caught = YES; }
    CHECK(caught && !objc_getAssociatedObject(controller, &kPXDocumentStartInstallingKey), "other child exception preserves propagation and releases owner guard");
    gDeviceThrows = NO; gScoped = NO; PXInstallDocumentStartSpoofScripts(controller);
    CHECK(Count(controller, @"// __weaponx_timezone_config__") == 2, "canonical owner reaches LTZ null staging after revocation");
    controller.storage[0].sourceThrows = YES; caught = NO;
    @try { PXInstallDocumentStartSpoofScripts(controller); } @catch (__unused NSException *e) { caught = YES; }
    CHECK(caught && !objc_getAssociatedObject(controller, &kPXDocumentStartInstallingKey), "marker source exception also propagates after owner guard release");
    controller.storage[0].sourceThrows = NO;
    controller = nil; Reset();
}
static void ThreadTests(void) {
    Reset(); WKUserContentController *controller = [WKUserContentController new]; __weak WKUserContentController *weak = controller;
    unsigned operations = atomic_load(&gOperations), projections = atomic_load(&gProjections); NSUInteger devices = gDevices;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        WKUserContentController *owner = nil;
        @try { owner = weak; PXInstallDocumentStartSpoofScripts(owner); PXInstallLocaleTimeZoneUserScript(owner); }
        @finally { owner = nil; dispatch_semaphore_signal(done); }
    });
    CHECK(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, "background staging call returns without a main-queue dependency");
    CHECK(controller.gets == 0 && controller.adds == 0 && atomic_load(&gOffMain) == 0 && atomic_load(&gOperations) == operations && atomic_load(&gProjections) == projections && gDevices == devices,
          "background staging touches no controller source capture or child installer");
    PXInstallDocumentStartSpoofScripts(controller);
    CHECK(controller.storage.count == 2, "next main pass stages synchronously"); controller = nil;
}
static void LifetimeTests(void) {
    for (int fault = 0; fault < 3; fault++) {
        __weak WKUserContentController *weakController; __weak WKUserScript *weakScript; __weak NSMutableString *weakZone;
        @autoreleasepool {
            WKUserContentController *controller = nil; NSMutableString *zone = nil;
            @try {
                Reset(); controller = [WKUserContentController new]; weakController = controller;
                zone = [[NSMutableString alloc] initWithString:@"unique-zone-fixture-source-for-lifetime"]; weakZone = zone; gZone = zone;
                if (fault == 0) gJSONFault = 2;
                if (fault == 1) controller.throwAfterAt = 1;
                if (fault == 2) controller.throwAfterAt = 2;
                PXInstallLocaleTimeZoneUserScript(controller); weakScript = controller.storage.lastObject;
                CHECK(!objc_getAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey), "fault lifetime exits restore LTZ busy guard");
            } @finally { controller = nil; zone = nil; Reset(); }
        }
        CHECK(!weakController && !weakScript && !weakZone, "plain ARC staging faults release controller partial scripts and source inputs after pool drain");
    }
    __weak WKUserContentController *weakController; __weak WKUserScript *weakScript;
    @autoreleasepool {
        WKUserContentController *controller = [WKUserContentController new]; weakController = controller;
        Reset(); gDeviceThrows = YES;
        @try { PXInstallDocumentStartSpoofScripts(controller); } @catch (__unused NSException *e) { }
        @finally { controller = nil; Reset(); }
    }
    CHECK(!weakController, "canonical owner exception does not retain controller through its guard");
    @autoreleasepool {
        WKUserContentController *controller = nil; WKUserScript *script = nil;
        @try {
            Reset(); controller = [WKUserContentController new]; weakController = controller;
            script = Script(@"// fixture source exception lifetime"); weakScript = script;
            [controller.storage addObject:script]; script.sourceThrows = YES;
            @try { PXInstallDocumentStartSpoofScripts(controller); } @catch (__unused NSException *e) { }
        } @finally { controller = nil; script = nil; Reset(); }
    }
    CHECK(!weakController && !weakScript, "marker scan exception releases its array script and owner after pool drain");
}
int main(void) {
    @autoreleasepool {
        JSONTests(); BasicTests(); FaultTests(); OwnerTests(); ThreadTests(); LifetimeTests();
        Reset(); gZone = nil;
    }
    fprintf(stdout, "Locale Web staging: %lu/%lu checks passed\n", (unsigned long)(gChecks - gFailures), (unsigned long)gChecks);
    return gFailures ? 1 : 0;
}
