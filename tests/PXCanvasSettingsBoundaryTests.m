#import <Foundation/Foundation.h>
#import "PXRuntimeSourceStore.h"
#import "PXDeviceProfileSchema.h"
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdarg.h>

static NSUInteger gChecks, gFailures, gReads, gDecodes, gCaptures, gSeedCalls;
static BOOL gReadThrows, gIDsThrow, gFullMode, gFullThrows, gRecursive;
static NSString *gRoot, *gPrimary, *gLegacy, *gPrivate;
static BOOL gLiteralPrimary;
static int gPathError;
static NSInteger gFormatFault;
static NSDictionary *gIDs;
static void (*gAfterRead)(void);
#define CHECK(value, label) do { gChecks++; if (!(value)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
#define PX_RUNTIME_READ_OPERATION ((void)0)

@interface PXRuntimeReadSnapshot : NSObject
@property (nonatomic) BOOL valid;
@property (nonatomic, copy) NSDictionary *securitySettings;
@end
@implementation PXRuntimeReadSnapshot
@synthesize securitySettings = _securitySettings;
- (NSDictionary *)securitySettings {
    if (gAfterRead) { void (*action)(void) = gAfterRead; gAfterRead = NULL; action(); }
    if (gReadThrows) [NSException raise:@"fixture" format:@"snapshot field"];
    return _securitySettings;
}
@end
static PXRuntimeReadSnapshot *gView;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static PXRuntimeReadSnapshot *PXCaptureRuntimeSnapshot(void) { gCaptures++; return gView; }
#else
static NSString *PXSecuritySettingsPath(void) {
    return gLiteralPrimary ? @"/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist" : gPrimary;
}
static NSString *Mapped(NSString *path) {
    if ([path hasPrefix:@"/var/mobile/"]) return gLegacy;
    if ([path hasPrefix:@"/private/var/mobile/"]) return gPrivate;
    return path;
}
static int PXFixtureLstat(const char *raw, struct stat *st) {
    NSString *path = nil, *mapped = nil;
    @try {
        gReads++;
        if (gPathError) { errno = gPathError; return -1; }
        path = [NSString stringWithUTF8String:raw]; mapped = Mapped(path);
        return lstat(mapped.fileSystemRepresentation, st);
    } @finally { path = nil; mapped = nil; }
}
static NSDictionary *PXFixtureDecode(NSString *path, NSError **error) {
    NSString *mapped = nil; NSDictionary *captured = nil;
    @try {
        gDecodes++; mapped = Mapped(path); captured = PXReadRuntimeSourceDictionary(mapped, error);
        if (gAfterRead) { void (*action)(void) = gAfterRead; gAfterRead = NULL; action(); }
        if (gReadThrows) [NSException raise:@"fixture" format:@"decoded read"];
        return captured;
    } @finally { path = nil; mapped = nil; captured = nil; }
}
#endif
#include "PXCanvasSettings.inc"

static NSDictionary *PXReadCurrentDeviceIdsForFingerprint(void) {
    if (gIDsThrow) [NSException raise:@"fixture" format:@"identity"];
    return gIDs;
}
static BOOL PXFullSpoofTestModeEnabled(void) {
    if (gFullThrows) [NSException raise:@"fixture" format:@"full mode"];
    return gFullMode;
}
static NSInteger getNoiseSeedForBundle(NSString *bundleID) { (void)bundleID; gSeedCalls++; return 12345; }
@interface PXCanvasFixtureString : NSObject
+ (NSString *)stringWithFormat:(NSString *)format, ...;
@end
@implementation PXCanvasFixtureString
+ (NSString *)stringWithFormat:(NSString *)format, ... {
    NSString *result = nil; va_list args; va_start(args, format);
    @try {
        if ((gFormatFault == 1 && [format hasPrefix:@"__weaponx_fp_runtime_update__"]) ||
            (gFormatFault == 2 && [format containsString:@"g.__weaponx_fp_update__"])) return nil;
        result = [[NSString alloc] initWithFormat:format arguments:args]; return result;
    } @finally { va_end(args); format = nil; result = nil; }
}
@end
#include "PXCanvasRuntimePacket.inc"

@interface PXCanvasThrowingScalar : NSObject
@end
@implementation PXCanvasThrowingScalar
- (BOOL)isKindOfClass:(Class)cls { return cls == NSNumber.class || [super isKindOfClass:cls]; }
- (BOOL)boolValue {
    if (gRecursive) return PXCanvasSettingBool(@{}, @"nested", YES);
    [NSException raise:@"fixture" format:@"bool"]; return NO;
}
- (NSInteger)integerValue {
    if (gRecursive) return PXCanvasNoiseLevel(@{});
    [NSException raise:@"fixture" format:@"integer"]; return 0;
}
- (unsigned int)unsignedIntValue {
    if (gRecursive) return PXCanvasSeedNonce(@{});
    [NSException raise:@"fixture" format:@"unsigned"]; return 0;
}
@end

static void Write(id value, NSString *path) {
    NSData *data = nil;
    @try {
        data = [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        CHECK(data && [data writeToFile:path atomically:YES], "fixture persists plist in private directory");
    } @finally { value = nil; path = nil; data = nil; }
}
static void SetSource(NSDictionary *value) {
    @try {
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        gView = [PXRuntimeReadSnapshot new]; gView.valid = YES; gView.securitySettings = value;
#else
        gLiteralPrimary = NO; Write(value, gPrimary);
#endif
    } @finally { value = nil; }
}
static NSUInteger Reads(void) {
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    return gCaptures;
#else
    return gReads;
#endif
}
static void ScalarTests(void) {
    CHECK(PXCanvasWebKitScopeEnabled(@{}) && !PXCanvasNativeScopeEnabled(@{}) && PXCanvasStableSeedEnabled(@{}), "existing scope/stable defaults preserved");
    CHECK(PXCanvasNoiseLevel(@{}) == 1 && PXCanvasSeedNonce(@{}) == 0 && !PXCanvasMasterEnabled(@{}), "missing fields preserve existing defaults");
    for (id value in @[@[], @{}, NSNull.null, [NSData data], [NSDate date]]) {
        NSDictionary *map = @{@"flag": value, @"canvasNoiseLevel": value, @"canvasNoiseSeedNonce": value, @"canvasFingerprintingEnabled": value, @"CanvasFingerprint": @YES};
        CHECK(PXCanvasSettingBool(map, @"flag", YES) && !PXCanvasSettingBool(map, @"flag", NO), "wrong scalar bool type uses caller default");
        CHECK(PXCanvasNoiseLevel(map) == 1 && PXCanvasSeedNonce(map) == 0 && !PXCanvasMasterEnabled(map), "malformed fields avoid converters and legacy enablement");
    }
    CHECK(PXCanvasSettingBool(@{@"flag": @"YES"}, @"flag", NO) && !PXCanvasSettingBool(@{@"flag": @"0"}, @"flag", YES), "NSString bool semantics preserved");
    CHECK(PXCanvasNoiseLevel(@{@"canvasNoiseLevel": @"2tail"}) == 2 && PXCanvasNoiseLevel(@{@"canvasNoiseLevel": @""}) == 0, "NSString integer conversion preserved without stricter parsing");
    CHECK(PXCanvasNoiseLevel(@{@"canvasNoiseLevel": @(-5)}) == 0 && PXCanvasNoiseLevel(@{@"canvasNoiseLevel": @99}) == 3, "noise level clamp unchanged");
    CHECK(PXCanvasMasterEnabled(@{@"CanvasFingerprint": @"YES"}) && !PXCanvasMasterEnabled(@{@"canvasFingerprintingEnabled": @NO, @"CanvasFingerprint": @YES}), "legacy fallback only for absent primary");
    CHECK(PXCanvasSeedNonce(@{@"canvasNoiseSeedNonce": @(-1)}) == UINT32_MAX && PXCanvasSeedNonce(@{@"canvasNoiseSeedNonce": @(UINT64_C(4294967296))}) == 0, "NSNumber uint32 conversion and wrap preserved");
    CHECK(PXCanvasSeedNonce(@{@"canvasNoiseSeedNonce": @"7"}) == 0, "unsupported string nonce does not assume unsignedIntValue selector");
    CHECK(PXCanvasNoiseIntensityForLevel(0) == 0 && PXCanvasNoiseIntensityForLevel(1) == 0.02 && PXCanvasNoiseIntensityForLevel(2) == 0.04 && PXCanvasNoiseIntensityForLevel(3) == 0.08, "four noise intensities unchanged");
    PXCanvasThrowingScalar *scalar = [PXCanvasThrowingScalar new];
    NSDictionary *map = @{@"flag": scalar, @"canvasNoiseLevel": scalar, @"canvasNoiseSeedNonce": scalar, @"canvasFingerprintingEnabled": scalar};
    CHECK(PXCanvasSettingBool(map, @"flag", YES) && PXCanvasNoiseLevel(map) == 1 && PXCanvasSeedNonce(map) == 0 && !PXCanvasMasterEnabled(map) && !gCanvasConvertingSetting, "throwing converters preserve defaults and restore guard");
    gRecursive = YES;
    CHECK(PXCanvasSettingBool(map, @"flag", NO) && PXCanvasNoiseLevel(map) == 1 && PXCanvasSeedNonce(map) == 0 && PXCanvasMasterEnabled(map) && !gCanvasConvertingSetting, "recursive scalar conversion uses nested defaults without poisoning outer read");
    gRecursive = NO; gCanvasConvertingSetting = YES;
    CHECK(PXCanvasSettingBool(map, @"flag", YES) && PXCanvasNoiseLevel(map) == 1 && PXCanvasSeedNonce(map) == 0 && !PXCanvasMasterEnabled(map) && gCanvasConvertingSetting, "inherited scalar guard stays owned by caller");
    gCanvasConvertingSetting = NO; scalar = nil; map = nil;
}
static void ReenterReader(void) {
    NSUInteger reads = Reads(); NSDictionary *nested = PXCanvasSettingsDictionary();
    CHECK(nested.count == 0 && Reads() == reads && gCanvasReadingSettings, "recursive settings read uses empty map without recapture or clearing outer guard");
}
static void ReaderTests(void) {
    SetSource(@{@"canvasFingerprintingEnabled": @YES});
    NSUInteger reads = Reads(); gAfterRead = ReenterReader;
    CHECK(isCanvasFingerprintProtectionEnabledForCurrentApp() && Reads() == reads + 1 && !gCanvasReadingSettings, "master wrapper uses one admitted read and survives provider reentry");
    gReadThrows = YES;
    CHECK(!isCanvasFingerprintProtectionEnabledForCurrentApp() && !gCanvasReadingSettings, "optional settings provider exception returns defaults and restores reader");
    gReadThrows = NO; CHECK(isCanvasFingerprintProtectionEnabledForCurrentApp(), "reader recovers after optional fault");
    gCanvasReadingSettings = YES; reads = Reads();
    CHECK(PXCanvasSettingsDictionary().count == 0 && Reads() == reads && gCanvasReadingSettings, "direct nested read preserves inherited guard");
    gCanvasReadingSettings = NO;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    gView.valid = NO;
    CHECK(!isCanvasFingerprintProtectionEnabledForCurrentApp(), "invalid captured view cannot expose its security map");
    gView = nil; CHECK(!isCanvasFingerprintProtectionEnabledForCurrentApp(), "pending captured view has no live fallback");
    CHECK(gReads == 0 && gDecodes == 0, "RootHide never accesses live settings paths or decoder");
#else
    NSFileManager *files = NSFileManager.defaultManager;
    Write(@{@"canvasFingerprintingEnabled": @YES}, gLegacy); Write(@{@"canvasFingerprintingEnabled": @YES}, gPrivate);
    for (int fault = 0; fault < 8; fault++) {
        CHECK([files removeItemAtPath:gPrimary error:NULL], "disk fixture removes previous primary");
        switch (fault) {
            case 0: CHECK([[@"corrupt" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:gPrimary atomically:YES], "corrupt primary written"); break;
            case 1: CHECK([[NSData data] writeToFile:gPrimary atomically:YES], "empty primary written"); break;
            case 2: Write(@[@"wrong root"], gPrimary); break;
            case 3: CHECK([files createDirectoryAtPath:gPrimary withIntermediateDirectories:NO attributes:nil error:NULL], "directory primary created"); break;
            case 4: CHECK(symlink(gLegacy.fileSystemRepresentation, gPrimary.fileSystemRepresentation) == 0, "symlink primary created"); break;
            case 5: CHECK([[NSData data] writeToFile:gPrimary atomically:YES] && truncate(gPrimary.fileSystemRepresentation, 64 * 1024 * 1024 + 1) == 0, "oversized sparse primary created"); break;
            case 6: Write(@{}, gPrimary); gPathError = EACCES; break;
            case 7: Write(@{}, gPrimary); gPathError = ENOTDIR; break;
        }
        reads = Reads();
        CHECK(!isCanvasFingerprintProtectionEnabledForCurrentApp() && Reads() == reads + 1, "failed primary cannot resurrect legacy enabled value"); gPathError = 0;
    }
    Write(@{}, gPrimary); reads = Reads();
    CHECK(!isCanvasFingerprintProtectionEnabledForCurrentApp() && Reads() == reads + 1, "valid empty primary remains authoritative");
    CHECK([files removeItemAtPath:gPrimary error:NULL], "primary removed for legacy absence case"); reads = Reads();
    CHECK(isCanvasFingerprintProtectionEnabledForCurrentApp() && Reads() == reads + 2, "primary ENOENT permits first legacy pathname");
    gLiteralPrimary = YES; CHECK([files removeItemAtPath:gLegacy error:NULL], "literal primary removed for duplicate path case"); reads = Reads();
    CHECK(isCanvasFingerprintProtectionEnabledForCurrentApp() && Reads() == reads + 2, "duplicate primary pathname skipped before private alias"); gLiteralPrimary = NO;
    Write(@[@"invalid legacy root"], gLegacy); reads = Reads();
    CHECK(!isCanvasFingerprintProtectionEnabledForCurrentApp() && Reads() == reads + 2, "failed first legacy alias cannot fall through to newer alias enablement");
    CHECK([files removeItemAtPath:gLegacy error:NULL] && [files removeItemAtPath:gPrivate error:NULL], "aliases removed for full absence case"); reads = Reads();
    CHECK(!isCanvasFingerprintProtectionEnabledForCurrentApp() && Reads() == reads + 3, "full absence preserves empty settings defaults");
#endif
}
static NSDictionary *PacketSource(void) {
    return @{@"canvasFingerprintingEnabled": @YES, @"canvasNoiseLevel": @3, @"canvasNoiseSeedNonce": @7};
}
static void ReplaceSourceAfterRead(void) { SetSource(@{@"canvasFingerprintingEnabled": @NO, @"canvasNoiseLevel": @0, @"canvasNoiseSeedNonce": @1}); }
static void PacketTests(void) {
    gIDs = @{@"DeviceModel": @"iPhone15,2", @"IOSBuild": @"21A329"};
    uint32_t nonces[] = {0, 1, 7, UINT32_MAX}, expected[] = {3644824466u, 3661602085u, 3560936371u, 1484101109u};
    for (NSUInteger i = 0; i < 4; i++) CHECK(PXStableSeedForBundle(@"com.fixture.canvas", gIDs, nonces[i]) == expected[i], "FNV golden vector preserves bundle/model/build/nonce algorithm");
    NSUInteger calls = gSeedCalls;
    CHECK(PXEffectiveCanvasSeed(@"com.fixture.canvas", gIDs, @{}) == expected[0] && gSeedCalls == calls, "stable default does not consult session provider");
    CHECK(PXEffectiveCanvasSeed(@"com.fixture.canvas", gIDs, @{@"canvasStableSeedEnabled": @NO}) == 12345 && gSeedCalls == calls + 1, "session provider selected only when stable disabled");
    SetSource(PacketSource()); gAfterRead = ReplaceSourceAfterRead;
    NSUInteger reads = Reads(); NSString *marker = nil, *script = PXBuildFingerprintRuntimeUpdateScript(@"com.fixture.canvas", &marker);
    CHECK(script && [marker isEqual:@"__weaponx_fp_runtime_update__:1:3:7:3560936371:1"] && Reads() == reads + 1,
          "runtime master rate nonce seed and marker use one settings read despite source replacement");
    SetSource(@{@"canvasFingerprintingEnabled": @NO}); gFullMode = YES;
    script = PXBuildFingerprintRuntimeUpdateScript(@"com.fixture.canvas", &marker);
    CHECK(script && [marker hasPrefix:@"__weaponx_fp_runtime_update__:1:"], "full test mode still explicitly overrides disabled master"); gFullMode = NO;
    marker = @"old"; CHECK(!PXBuildFingerprintRuntimeUpdateScript(@"", &marker) && !marker, "empty-bundle failure clears marker output");
    for (int fault = 0; fault < 2; fault++) {
        SetSource(@{}); gIDsThrow = fault == 0; gFullThrows = fault == 1; marker = @"old";
        CHECK(!PXBuildFingerprintRuntimeUpdateScript(@"com.fixture.canvas", &marker) && !marker, "optional builder failure cannot expose success marker");
        gIDsThrow = gFullThrows = NO;
    }
    for (NSInteger fault = 1; fault <= 2; fault++) {
        SetSource(PacketSource()); gFormatFault = fault; marker = @"old";
        CHECK(!PXBuildFingerprintRuntimeUpdateScript(@"com.fixture.canvas", &marker) && !marker, "nil marker or script formatter cannot publish a stale success marker");
        gFormatFault = 0;
    }
    gIDs = nil; marker = nil; script = nil;
}
static void LifetimeTests(void) {
    for (int field = 0; field < 4; field++) {
        __weak NSDictionary *weakSettings; __weak PXCanvasThrowingScalar *weakScalar;
        @autoreleasepool {
            PXCanvasThrowingScalar *scalar = nil; NSDictionary *settings = nil;
            @try {
                scalar = [PXCanvasThrowingScalar new]; settings = @{@"flag": scalar, @"canvasNoiseLevel": scalar, @"canvasNoiseSeedNonce": scalar, @"canvasFingerprintingEnabled": scalar};
                weakSettings = settings; weakScalar = scalar;
                if (field == 0) (void)PXCanvasSettingBool(settings, @"flag", YES);
                if (field == 1) (void)PXCanvasNoiseLevel(settings);
                if (field == 2) (void)PXCanvasSeedNonce(settings);
                if (field == 3) (void)PXCanvasMasterEnabled(settings);
            } @finally { scalar = nil; settings = nil; }
        }
        CHECK(!weakSettings && !weakScalar, "scalar exception releases map and converter after pool drain under plain ARC");
    }
}
int main(void) {
    @autoreleasepool {
        gRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        CHECK([NSFileManager.defaultManager createDirectoryAtPath:gRoot withIntermediateDirectories:NO attributes:nil error:NULL], "private fixture root created");
        gPrimary = [gRoot stringByAppendingPathComponent:@"primary.plist"]; gLegacy = [gRoot stringByAppendingPathComponent:@"legacy.plist"]; gPrivate = [gRoot stringByAppendingPathComponent:@"private.plist"];
        ScalarTests(); ReaderTests(); PacketTests(); LifetimeTests();
        [NSFileManager.defaultManager removeItemAtPath:gRoot error:NULL]; gView = nil; gIDs = nil;
        gRoot = nil; gPrimary = nil; gLegacy = nil; gPrivate = nil;
    }
    fprintf(stdout, "Canvas settings boundaries: %lu/%lu checks passed\n", (unsigned long)(gChecks - gFailures), (unsigned long)gChecks);
    return gFailures ? 1 : 0;
}
