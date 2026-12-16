#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <Security/Security.h>
#import <CoreFoundation/CoreFoundation.h>
#import "PXSecuritySettingsStore.h"
#import "PXRuntimeIdentifierWriter.h"
#import "PXRuntimeGeneration.h"
#import "PXRuntimeSnapshotReader.h"
#import "PXRuntimeProfileSelection.h"
#import "PXRuntimeArtifactPreparation.h"
#import "PXRuntimeScalarPreparation.h"
#import "PXProfileLifecycleLease.h"
#import "PXProfileArtifactMutation.h"
#import "PXProfileDeletionJournal.h"
#include <sys/sysctl.h>
#import "PXDeviceProfileSchema.h"
#import "PXIdentityValidator.h"
#import "VersionCompare.h"
#import "TLinkIOSLogging.h"
#import "DBDebugLogger.h"
#include <sys/stat.h>
#include <errno.h>
#include <math.h>
#include <unistd.h>

static NSUInteger gChecks, gFailures, gSelections, gCacheChanges;
static PXRuntimeSourceStore *gStore;
static NSString *gRoot, *gSelected, *gExpectedIdentity, *gBuild = @"B1";
static BOOL gFailDB, gNoHardware, gNoFirmware, gUnknownCellular, gDisabledCellular, gWebCompat;
static BOOL gNoCDMA, gNoTACs, gNoMEIDPrefixes;
static NSUInteger gTelephonyLookups, gPreparations, gMigrations;
static NSUInteger gBatchNotifications, gArtifactAdoptions, gBatteryNotifications;
static NSUInteger gToggleSecurityWrites, gToggleSecondaryNotices, gToggleSecurityFailures, gToggleGenerations;
static NSString *gToggleMissingValue;
static void (^gDuringToggleGeneration)(void);
static void (^gAfterFailedStandaloneWrite)(void);
static NSUInteger gStandaloneSourceAttempts;
static void (^gDuringToggleSecurityWrite)(void);
static void (^gDuringToggleSecurityPublication)(void);
static NSUInteger gToggleSecurityPublications;
static BOOL gFailNextToggleVerificationCapture, gLastToggleUpdateMirrors;
static id gLastTogglePublicationValue;
static void (^gDuringToggleSecondaryNotification)(void);
static BOOL gFailSerial, gThrowBatteryPublication;
static void (^gDuringPrepare)(void);
static void (^gDuringPublication)(void);
static void (^gDuringResolve)(void);
static void CheckLeaseFree(void);
static void ProbeDependencyPublication(void);
static BOOL gCheckDependencyPublication, gThrowDependencyPublication;
static BOOL gCheckDashboardPublication, gBadDashboardStorage, gFailDashboardTuple, gIncompleteDashboardTuple;
static NSDictionary *gDashboardStorage;
static NSString *gDashboardStorageModel;
static NSUInteger gDashboardStorageSelections;
static void ProbeDashboardStorage(NSDictionary *info);
static void (^gDuringDependencyPublication)(void);
static void (^gDuringScalarPublication)(void);
static void (^gDuringBatteryAdoption)(void);
static void (^gDuringRequiredNotification)(void);
#define CHECK(value, message) do { gChecks++; if (!(value)) { gFailures++; fprintf(stderr, "FAIL: %s\n", message); } } while (0)
static NSString *Path(NSString *root, NSString *name) { return [root stringByAppendingPathComponent:name]; }
static NSString *Identity(NSString *profile) { return Path(Path(gRoot, profile), @"identity"); }
static NSDictionary *IDs(NSString *identity) { return [NSDictionary dictionaryWithContentsOfFile:Path(identity, @"device_ids.plist")] ?: @{}; }
BOOL PXPerformRuntimeSourceWrite(BOOL (^body)(PXRuntimeSourceTransaction *, NSError **), NSError **error) { return [gStore performWrite:body error:error]; }
BOOL PXPerformStandaloneRuntimeSourceWrite(BOOL (^body)(PXRuntimeSourceTransaction *, NSError **), NSError **error) {
    gStandaloneSourceAttempts++;
    BOOL success = [gStore performStandaloneWrite:body error:error];
    // Model a competing owner scheduled after the source gate has been released.
    if (!success) {
        void (^callback)(void) = gAfterFailedStandaloneWrite; gAfterFailedStandaloneWrite = nil;
        if (callback) callback();
    }
    return success;
}
static BOOL gManagerLoadRole = YES;
static BOOL PXIdentifierManagerIsManagerProcess(void) { return gManagerLoadRole; }
static NSUInteger gVerificationCaptures, gVerificationSourceReads;
static PXRuntimeReadSnapshot *gAppEnabledReadView;
static NSUInteger gAppEnabledSnapshotCaptures;
static PXRuntimeReadSnapshot *PXFixtureAppEnabledSnapshot(void) {
    gAppEnabledSnapshotCaptures++; return gAppEnabledReadView;
}
static void (^gDuringVerificationRead)(NSString *path);
NSDictionary *PXCaptureRuntimeSources(NSDictionary *(^loader)(NSError **), NSError **error) {
    gVerificationCaptures++;
    if (gFailNextToggleVerificationCapture) {
        gFailNextToggleVerificationCapture = NO;
        if (error) *error = [NSError errorWithDomain:@"fixture.verification" code:6033 userInfo:nil];
        return nil;
    }
    return [gStore capture:loader error:error];
}
static NSDictionary *PXFixtureReadVerificationDictionary(NSString *path, NSError **error) {
    gVerificationSourceReads++;
    NSDictionary *value = PXReadRuntimeSourceDictionary(path, error);
    void (^callback)(NSString *) = gDuringVerificationRead;
    if (callback) callback(path);
    return value;
}
NSString *PXActiveProfileID(void) { return gSelected; }
NSString *PXValidatedProfileID(id value) { return [value isKindOfClass:NSString.class] && [@[@"a", @"b"] containsObject:value] ? [value copy] : nil; }
NSString *PXProfileIdentityPath(NSString *profile) { return PXValidatedProfileID(profile) ? Identity(profile) : nil; }
NSString *PXProfileRootPath(NSString *profile) { return PXValidatedProfileID(profile) ? Path(gRoot, profile) : nil; }
NSString *PXProfilesPath(void) { return gRoot; }
NSString *PXPreferencesPath(void) { return gRoot; }
NSString *PXProfileDeletionJournalPath(void) { return Path(gRoot, @".profile-delete-journal.plist"); }
NSString *PXTLinkIOSSettingsPath(void) { return Path(gRoot, @"settings.plist"); }
NSString *PXGlobalScopePath(void) { return Path(gRoot, @"scope.plist"); }
NSString *PXCurrentProfileInfoPath(void) { return Path(gRoot, @"selection.plist"); }
NSString *PXLegacyActiveProfileInfoPath(void) { return Path(gRoot, @"legacy-selection.plist"); }
NSString *PXSecuritySettingsPath(void) { return Path(gRoot, @"security.plist"); }
void PXPostSettingsChangedNotification(void) {
    gBatchNotifications++;
    CHECK([gStore capture:^NSDictionary *(NSError **error) { (void)error; return @{}; } error:NULL] != nil,
          "batch notification runs outside source gate after commit");
    void (^callback)(void) = gDuringRequiredNotification; gDuringRequiredNotification = nil;
    if (callback) callback();
}
// Controlled security collaborator: real source commit, no defaults daemon or
// Darwin delivery in this host fixture. Faults can leave an already matching value.
id PXReadSecuritySetting(NSString *key) {
    return [NSDictionary dictionaryWithContentsOfFile:PXSecuritySettingsPath()][key];
}
BOOL PXWriteSecurityBool(NSString *key, BOOL value, NSError **error) {
    gToggleSecurityWrites++;
    if (gToggleSecurityFailures) {
        gToggleSecurityFailures--;
        if (error) *error = [NSError errorWithDomain:@"fixture.toggle.security" code:71 userInfo:nil];
        void (^callback)(void) = gDuringToggleSecurityWrite; gDuringToggleSecurityWrite = nil;
        if (callback) callback();
        return NO;
    }
    BOOL success = [gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **failure) {
        NSDictionary *current = [tx dictionaryAtPath:PXSecuritySettingsPath() error:failure];
        if (!current) return NO;
        NSMutableDictionary *updated = [current mutableCopy]; updated[key] = @(value);
        return [tx setDictionary:updated atPath:PXSecuritySettingsPath() error:failure];
    } error:error];
    void (^callback)(void) = gDuringToggleSecurityWrite; gDuringToggleSecurityWrite = nil;
    if (callback) callback();
    return success;
}
BOOL PXWriteSecurityBoolWithRollbackAuthority(NSString *key, BOOL value, NSString *expectedIdentifier, NSString **rollbackIdentifier, NSError **error) {
    if (rollbackIdentifier) *rollbackIdentifier = nil;
    __block NSString *candidate = nil;
    gToggleSecurityWrites++;
    if (gToggleSecurityFailures) {
        gToggleSecurityFailures--;
        if (error) *error = [NSError errorWithDomain:@"fixture.toggle.security" code:71 userInfo:nil];
        void (^callback)(void) = gDuringToggleSecurityWrite; gDuringToggleSecurityWrite = nil;
        if (callback) callback();
        return NO;
    }
    BOOL success = [gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **failure) {
        NSString *base = [tx baseCommitIdentifierWithError:failure];
        if (!base) return NO;
        BOOL ownsChain = [base isEqual:expectedIdentifier];
        NSDictionary *current = [tx dictionaryAtPath:PXSecuritySettingsPath() error:failure];
        if (!current) return NO;
        NSMutableDictionary *updated = [current mutableCopy]; updated[key] = @(value);
        if (![tx setDictionary:updated atPath:PXSecuritySettingsPath() error:failure]) return NO;
        candidate = ownsChain ? [tx prospectiveCommitIdentifierWithError:failure] : nil;
        return !ownsChain || candidate != nil;
    } error:error];
    if (success && rollbackIdentifier) *rollbackIdentifier = candidate;
    void (^callback)(void) = gDuringToggleSecurityWrite; gDuringToggleSecurityWrite = nil;
    if (callback) callback();
    return success;
}
BOOL PXPublishSecurityBoolForSourceCommit(NSString *key, BOOL value, NSString *identifier) {
    return PXPublishSecurityValueForSourceCommit(key, @(value), YES, identifier);
}
BOOL PXPublishSecurityValueForSourceCommit(NSString *key, id value, BOOL updateMirrors, NSString *identifier) {
    BOOL (^current)(PXRuntimeSourceTransaction *, NSError **) = ^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx requireBaseCommitIdentifier:identifier error:error];
    };
    if (![gStore performStandaloneWrite:current error:NULL]) return NO;
    gToggleSecurityPublications++;
    gLastTogglePublicationValue = value; gLastToggleUpdateMirrors = updateMirrors;
    id stored = PXReadSecuritySetting(key);
    CHECK(value ? [stored isEqual:value] : stored == nil, "conditional rollback mirror sees exact restored security value or absence");
    (void)updateMirrors; // Source/mirror semantics are exercised by the real security fixture.
    void (^callback)(void) = gDuringToggleSecurityPublication; gDuringToggleSecurityPublication = nil;
    if (callback) callback();
    return [gStore performStandaloneWrite:current error:NULL];
}
static void PXToggleFixtureNotification(CFNotificationCenterRef center, CFStringRef name,
                                       const void *object, CFDictionaryRef info, Boolean immediately) {
    (void)center; (void)object; (void)info; (void)immediately;
    gToggleSecondaryNotices++;
    NSString *topic = (__bridge NSString *)name;
    CHECK(([@[@"com.hydra.tlinkios.toggleWifiSpoof", @"com.hydra.tlinkios.toggleBatterySpoof",
             @"com.hydra.tlinkios.toggleDeviceThemeSpoof"] containsObject:topic] &&
          [gStore capture:^NSDictionary *(NSError **error) { (void)error; return @{}; } error:NULL] != nil),
          "toggle secondary notification follows committed security write outside source gate");
    void (^callback)(void) = gDuringToggleSecondaryNotification; gDuringToggleSecondaryNotification = nil;
    if (callback) callback();
}
// Controlled private-framework collaborator for exact scope replacement methods.
static NSUInteger gScopeProxyLookups;
static void (^gScopeProxyLookup)(void);
static BOOL gScopeProxyMissingClass, gScopeProxyMissingFactory;
static BOOL gScopeProxyMissingVersion, gScopeProxyMissingBuild, gScopeProxyBadType, gScopeProxyNilValues;
static BOOL gScopeProxyMissingName, gScopeProxyBadName, gScopeKVCPrimaryThrows, gScopeKVCBothThrow;
static NSUInteger gScopeKVCCalls;
static NSUInteger gScopeProxyThrowAtLookup;
static NSUInteger gScopeProxyClassLookups;
static BOOL gScopeProxyBadBuild, gScopeProxyThrowingGetter;

@interface PXScopeThrowingGetterFixture : NSObject
- (NSString *)localizedName;
@end
@implementation PXScopeThrowingGetterFixture
- (NSString *)localizedName { [NSException raise:@"fixture.scope.getter" format:@"Metadata getter failed"]; return nil; }
@end

@interface PXScopeProxyFixture : NSObject
+ (instancetype)applicationProxyForIdentifier:(NSString *)identifier;
@property (nonatomic, copy) NSString *localizedName;
@property (nonatomic, copy) NSString *shortVersionString;
@property (nonatomic, copy) NSString *bundleVersion;
@end
@implementation PXScopeProxyFixture
+ (BOOL)respondsToSelector:(SEL)selector {
    if (gScopeProxyMissingFactory && selector == @selector(applicationProxyForIdentifier:)) return NO;
    return [super respondsToSelector:selector];
}
- (BOOL)respondsToSelector:(SEL)selector {
    if ((gScopeProxyMissingName && selector == @selector(localizedName)) ||
        (gScopeProxyMissingVersion && selector == @selector(shortVersionString)) ||
        (gScopeProxyMissingBuild && selector == @selector(bundleVersion))) return NO;
    return [super respondsToSelector:selector];
}
- (id)valueForKey:(NSString *)key {
    if ([key isEqual:@"bundleVersion"] || [key isEqual:@"CFBundleVersion"]) {
        gScopeKVCCalls++;
        if (gScopeKVCBothThrow || (gScopeKVCPrimaryThrows && [key isEqual:@"bundleVersion"]))
            [NSException raise:@"fixture.optional-kvc" format:@"Unknown optional key"];
        return [key isEqual:@"bundleVersion"] ? @"kvc-build" : @"cf-build";
    }
    return [super valueForKey:key];
}
+ (instancetype)applicationProxyForIdentifier:(NSString *)identifier {
    gScopeProxyLookups++;
    if (gScopeProxyThrowAtLookup && gScopeProxyLookups == gScopeProxyThrowAtLookup)
        [NSException raise:@"fixture.batch.metadata" format:@"Metadata factory failed"];
    void (^callback)(void) = gScopeProxyLookup; gScopeProxyLookup = nil;
    if (callback) callback();
    if (![identifier isEqual:@"fixture.installed"]) return nil;
    if (gScopeProxyThrowingGetter) return (id)[PXScopeThrowingGetterFixture new];
    PXScopeProxyFixture *proxy = [self new]; proxy.localizedName = gScopeProxyBadName ? (id)@42 : @"Installed";
    proxy.shortVersionString = gScopeProxyBadType ? (id)@[@"bad"] : (gScopeProxyNilValues ? nil : @"1.2");
    proxy.bundleVersion = gScopeProxyBadBuild ? (id)@99 : (gScopeProxyNilValues ? nil : @"12"); return proxy;
}
@end

static Class PXFixtureClassLookup(NSString *name) {
    if ([name isEqual:@"LSApplicationProxy"]) { gScopeProxyClassLookups++; return gScopeProxyMissingClass ? Nil : PXScopeProxyFixture.class; }
    return NSClassFromString(name);
}

// Only provider signatures are needed for unexercised legacy branches. Existing
// values skip them; the IDFA provider below exercises the missing-value path.
@interface NSObject (PXLegacyToggleProviderDeclarations)
- (NSString *)currentValueForIdentifier:(NSString *)type;
- (NSString *)generateIDFA;
- (NSString *)generateIDFV;
- (NSString *)generateDeviceName;
- (NSString *)generateSerialNumber;
- (NSString *)generateUDID;
- (NSString *)generateSystemBootUUID;
- (NSString *)generateDyldCacheUUID;
- (NSString *)generatePasteboardUUID;
- (NSString *)generateKeychainUUID;
- (NSString *)generateUserDefaultsUUID;
- (NSString *)generateAppGroupUUID;
- (NSString *)generateCoreDataUUID;
- (NSString *)generateAppInstallUUID;
- (NSString *)generateAppContainerUUID;
- (NSString *)generateDeviceTheme;
- (void)generateUptimeForProfile:(NSString *)path;
- (void)generateBootTimeForProfile:(NSString *)path;
- (void)generateWiFiInfo;
- (NSDictionary *)generateBatteryInfo;
- (NSString *)randomizeStorageCapacity;
- (void)setTotalStorageCapacity:(id)value;
- (void)setFreeStorageSpace:(id)value;
- (void)setFilesystemType:(id)value;
@end
void PXLog(NSString *format, ...) { (void)format; }
void PXDBLog(NSString *format, ...) { (void)format; }
static BOOL PXWebCompatIOSRangeEnabled(void) { return gWebCompat; }
static NSDictionary *Snapshot(NSString *identity) {
    return [gStore capture:^NSDictionary *(NSError **error) {
        (void)error;
        NSMutableDictionary *files = [NSMutableDictionary dictionary];
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:identity error:nil]) {
            if ([name hasSuffix:@".plist"]) files[name] = [NSData dataWithContentsOfFile:Path(identity, name)];
        }
        return @{ @"files": files };
    } error:NULL];
}
static BOOL Seed(NSString *identity, NSDictionary *ids, BOOL legacy) {
    return [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:ids atPath:Path(identity, @"device_ids.plist") error:error]) return NO;
        for (NSString *file in @[@"imei.plist", @"meid.plist"])
            if (legacy && ![tx setDictionary:@{ @"value": @"legacy" } atPath:Path(identity, file) error:error]) return NO;
        return YES;
    } error:NULL];
}
static void Preparation(void) {
    gPreparations++;
    CHECK(Snapshot(gExpectedIdentity) != nil, "DB and generation run outside source gate");
    void (^callback)(void) = gDuringPrepare;
    gDuringPrepare = nil;
    if (callback) callback();
}
static BOOL HasLegacy(NSString *identity) {
    return [NSFileManager.defaultManager fileExistsAtPath:Path(identity, @"imei.plist")] ||
           [NSFileManager.defaultManager fileExistsAtPath:Path(identity, @"meid.plist")];
}
static NSDictionary *Hardware(void) {
    return @{ @"name": @"Fixture phone", @"screenResolution": @"1170x2532", @"viewportResolution": @"390x844",
        @"devicePixelRatio": @3, @"nativeScale": @3, @"screenDensity": @460, @"cpuArchitecture": @"arm64",
        @"cpuProfileKey": @"fixture-cpu", @"deviceMemory": @6, @"cpuCoreCount": @6,
        @"hasFrontCamera": @YES, @"hasRearCamera": @YES, @"storageCapacitiesGB": @[@128, @256] };
}
static NSDictionary *Model(NSString *product) {
    return @{ @"productType": product, @"name": @"Fixture phone", @"minIOS": @"13.0", @"maxIOS": @"17.0",
        @"variants": @[@{ @"boardID": @"D37AP", @"hwModel": @"D37AP", @"regulatoryModelNumbers": @[@"A2846"] }] };
}
@interface IPhoneModelDB : NSObject
+ (instancetype)sharedManager;
- (BOOL)loadIfNeeded:(NSError **)error;
- (NSDictionary *)randomModelMinIOS:(NSString *)min error:(NSError **)error;
- (BOOL)containsProductType:(NSString *)product;
- (NSDictionary *)specForProductType:(NSString *)product;
- (NSDictionary *)canonicalHardwareSpecForProductType:(NSString *)product;
- (NSDictionary *)cellularSpecForProductType:(NSString *)product regulatoryModelNumber:(NSString *)regulatory;
- (NSDictionary *)basebandMetaForProductType:(NSString *)product regulatoryModelNumber:(NSString *)regulatory iosBuild:(NSString *)build;
@end
@implementation IPhoneModelDB
+ (instancetype)sharedManager { static id instance; static dispatch_once_t once; dispatch_once(&once, ^{ instance = [self new]; }); return instance; }
- (BOOL)loadIfNeeded:(NSError **)error {
    Preparation(); if (gFailDB && error) *error = [NSError errorWithDomain:@"fixture" code:1 userInfo:nil]; return !gFailDB;
}
- (NSDictionary *)randomModelMinIOS:(NSString *)min error:(NSError **)error { (void)min; (void)error; return Model(@"iPhone15,4"); }
- (BOOL)containsProductType:(NSString *)product { return [product hasPrefix:@"iPhone"]; }
- (NSDictionary *)specForProductType:(NSString *)product { Preparation(); return [product hasPrefix:@"iPhone"] ? Model(product) : nil; }
- (NSDictionary *)canonicalHardwareSpecForProductType:(NSString *)product { (void)product; Preparation(); return gNoHardware ? nil : Hardware(); }
- (NSDictionary *)cellularSpecForProductType:(NSString *)product regulatoryModelNumber:(NSString *)regulatory {
    (void)product; (void)regulatory; gTelephonyLookups++; Preparation();
    return @{ @"known": @(!gUnknownCellular), @"enabled": @(!gDisabledCellular), @"dualSIM": @YES,
        @"cdma": @(!gNoCDMA), @"imeiTACs": gNoTACs ? @[] : @[@"12345678"],
        @"meidPrefixes": gNoMEIDPrefixes ? @[] : @[@"A00000"] };
}
- (NSDictionary *)basebandMetaForProductType:(NSString *)product regulatoryModelNumber:(NSString *)regulatory iosBuild:(NSString *)build {
    (void)product; (void)regulatory; Preparation();
    return gNoFirmware ? nil : @{ @"basebandFamily": @"fixture-modem", @"basebandVersion": [@"firmware-" stringByAppendingString:build] };
}
@end
@interface IOSBuildDB : NSObject
+ (instancetype)sharedManager;
- (BOOL)loadIfNeeded:(NSError **)error;
- (NSDictionary *)randomMetaForDevice:(NSString *)product min:(NSString *)min max:(NSString *)max error:(NSError **)error;
@end
@implementation IOSBuildDB
+ (instancetype)sharedManager { static id instance; static dispatch_once_t once; dispatch_once(&once, ^{ instance = [self new]; }); return instance; }
- (BOOL)loadIfNeeded:(NSError **)error { (void)error; Preparation(); return YES; }
- (NSDictionary *)randomMetaForDevice:(NSString *)product min:(NSString *)min max:(NSString *)max error:(NSError **)error {
    (void)product; (void)min; (void)max; (void)error; Preparation();
    if (gFailDashboardTuple) { if (error) *error = [NSError errorWithDomain:@"fixture.tuple" code:1 userInfo:nil]; return nil; }
    if (gIncompleteDashboardTuple) return @{ @"version": @"17.0", @"build": gBuild };
    return @{ @"version": @"17.0", @"build": gBuild, @"darwin": @"23.0", @"xnu": @"fixture-xnu", @"kernel_version": @"fixture-kernel" };
}
@end
@interface DeviceModelManager : NSObject
+ (instancetype)sharedManager;
- (BOOL)isValidDeviceModel:(NSString *)value;
- (NSDictionary *)deviceSpecificationsForModel:(NSString *)product;
- (NSString *)deviceModelNameForString:(NSString *)product;
- (NSDictionary *)webGLInfoForModel:(NSString *)product;
- (void)setCurrentDeviceModel:(NSString *)product;
@end
@implementation DeviceModelManager
+ (instancetype)sharedManager { static id instance; static dispatch_once_t once; dispatch_once(&once, ^{ instance = [self new]; }); return instance; }
- (BOOL)isValidDeviceModel:(NSString *)value { return [value isEqual:@"iPad1,1"]; }
- (NSDictionary *)deviceSpecificationsForModel:(NSString *)product { (void)product; Preparation(); return Hardware(); }
- (NSString *)deviceModelNameForString:(NSString *)product { (void)product; return @"Fixture phone"; }
- (NSDictionary *)webGLInfoForModel:(NSString *)product { (void)product; return @{}; }
- (void)setCurrentDeviceModel:(NSString *)product {
    gCacheChanges++;
    CHECK(Snapshot(gExpectedIdentity) != nil && [IDs(gExpectedIdentity)[@"DeviceModel"] isEqual:product] && !HasLegacy(gExpectedIdentity),
          "model compatibility callback runs after complete commit outside gate");
    ProbeDependencyPublication();
}
@end
@interface IOSVersionInfo : NSObject
+ (instancetype)sharedManager;
- (void)setCurrentIOSVersionInfo:(NSDictionary *)value;
@end
@implementation IOSVersionInfo
+ (instancetype)sharedManager { static id instance; static dispatch_once_t once; dispatch_once(&once, ^{ instance = [self new]; }); return instance; }
- (void)setCurrentIOSVersionInfo:(NSDictionary *)value {
    gCacheChanges++;
    CHECK(Snapshot(gExpectedIdentity) != nil && [IDs(gExpectedIdentity)[@"IOSBuild"] isEqual:value[@"build"]] && !HasLegacy(gExpectedIdentity),
          "software compatibility callback runs after complete commit outside gate");
    ProbeDependencyPublication();
}
@end
#define ARTIFACT_SINGLETON + (instancetype)sharedManager { static id instance; static dispatch_once_t once; dispatch_once(&once, ^{ instance = [self new]; }); return instance; }
static void Adopt(void) {
    void (^callback)(void) = gDuringPublication; gDuringPublication = nil; if (callback) callback();
    gArtifactAdoptions++;
    CHECK(Snapshot(gExpectedIdentity) != nil && IDs(gExpectedIdentity)[@"SSID"] != nil,
          "batch compatibility adoption follows source commit outside gate");
}
@interface SerialNumberManager : NSObject
+ (instancetype)sharedManager;
- (NSString *)prepareSerialNumber;
- (NSError *)lastError;
@end
@implementation SerialNumberManager
ARTIFACT_SINGLETON
- (NSString *)prepareSerialNumber { Preparation(); return gFailSerial ? nil : PXPrepareRuntimeSerial(@"FVF", NULL); }
- (NSError *)lastError { return [NSError errorWithDomain:@"fixture.serial" code:1 userInfo:nil]; }
@end
@interface WiFiManager : NSObject
+ (instancetype)sharedManager;
- (void)adoptCommittedWiFiInfo:(NSDictionary *)info profileID:(NSString *)profile;
@end
@implementation WiFiManager
ARTIFACT_SINGLETON
- (void)adoptCommittedWiFiInfo:(NSDictionary *)info profileID:(NSString *)profile { (void)info; (void)profile; Adopt(); }
@end
@interface StorageManager : NSObject
+ (instancetype)sharedManager;
- (void)adoptCommittedStorageInfo:(NSDictionary *)info;
- (NSDictionary *)currentStorageInfo;
- (NSString *)randomizeStorageCapacityForDeviceModel:(NSString *)model;
- (NSDictionary *)generateStorageForCapacity:(NSString *)capacity;
@end
@implementation StorageManager
ARTIFACT_SINGLETON
- (NSDictionary *)currentStorageInfo { return gDashboardStorage ?: @{}; }
- (NSString *)randomizeStorageCapacityForDeviceModel:(NSString *)model {
    gDashboardStorageModel = [model copy]; gDashboardStorageSelections++; Preparation(); return @"128";
}
- (NSDictionary *)generateStorageForCapacity:(NSString *)capacity { Preparation(); return gBadDashboardStorage ? @{} : PXPrepareRuntimeStorage(capacity); }
- (void)adoptCommittedStorageInfo:(NSDictionary *)info { gDashboardStorage = [info copy]; Adopt(); ProbeDashboardStorage(info); }
@end
@interface UptimeManager : NSObject
+ (instancetype)sharedManager;
- (void)adoptCommittedUptimeInfo:(NSDictionary *)info timestamp:(NSDate *)timestamp;
@end
@implementation UptimeManager
ARTIFACT_SINGLETON
- (void)adoptCommittedUptimeInfo:(NSDictionary *)info timestamp:(NSDate *)timestamp { (void)info; (void)timestamp; Adopt(); }
@end
@interface BatteryManager : NSObject
+ (instancetype)sharedManager;
- (void)adoptCommittedBatteryInfo:(NSDictionary *)info;
- (void)publishCommittedBatteryInfo:(NSDictionary *)info timestamp:(NSDate *)timestamp;
@end
@implementation BatteryManager
ARTIFACT_SINGLETON
- (void)adoptCommittedBatteryInfo:(NSDictionary *)info {
    (void)info; Adopt();
    void (^callback)(void) = gDuringBatteryAdoption; gDuringBatteryAdoption = nil;
    if (callback) callback();
}
- (void)publishCommittedBatteryInfo:(NSDictionary *)info timestamp:(NSDate *)timestamp {
    (void)timestamp; gBatteryNotifications++;
    CHECK([info[@"LowPowerMode"] boolValue] && [IDs(gExpectedIdentity)[@"LowPowerMode"] boolValue], "batch battery preserves captured target LPM");
    if (gThrowBatteryPublication) [NSException raise:@"fixture" format:@"post commit observer failure"];
}
@end
#include "PXDeviceGroupStatics.inc"
// Compile the exact production constructor/state as well as the reader used below.
@interface PXAppEnabledInitFixture : NSObject
@property (nonatomic, strong) NSMutableDictionary *settings;
@property (nonatomic, strong) NSMutableDictionary *scopedApps;
@property (nonatomic, strong) NSMutableDictionary *spoofCache;
#include "PXAppEnabledState.inc"
@end
@implementation PXAppEnabledInitFixture
#include "PXIdentifierManagerInit.inc"
@end
@interface PXDeviceGroupFixture : NSObject
@property (nonatomic, strong) NSError *error;
@property (nonatomic, strong) NSMutableDictionary *settings;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *identifierToggleOperations;
@property (nonatomic, strong) NSMutableDictionary *scopedApps;
@property (nonatomic, strong) NSMutableDictionary *spoofCache;
#include "PXAppEnabledState.inc"
- (NSString *)profileIdentityPath;
- (NSString *)profileIdentityPathWithLifecycleLease:(PXProfileLifecycleLease *)lease;
- (BOOL)isIdentifierEnabled:(NSString *)type;
- (BOOL)migrateProfileSchemaAtIdentityDirectory:(NSString *)identity;
- (BOOL)migrateProfileSchemaAtIdentityDirectory:(NSString *)identity lifecycleLease:(PXProfileLifecycleLease *)lease;
- (void)publishPreparedIdentifier:(NSString *)value type:(NSString *)type includeNameAndSerial:(BOOL)includeNameAndSerial;
- (void)seedPersistenceCaches;
- (NSDictionary *)persistenceCaches;
#include "PXDeviceGroupDeclarations.inc"
@end
@implementation PXDeviceGroupFixture
- (instancetype)init {
    if ((self = [super init])) {
        _settings = [@{ @"IMEI": @YES, @"MEID": @YES } mutableCopy];
        _scopedApps = [NSMutableDictionary dictionary]; _spoofCache = [NSMutableDictionary dictionary];
        _appEnabledCache = [NSMutableDictionary dictionary];
    }
    return self;
}
- (NSString *)profileIdentityPath {
    gSelections++;
    void (^callback)(void) = gDuringResolve; gDuringResolve = nil;
    if (callback) callback();
    return gSelected ? Identity(gSelected) : nil;
}
- (NSString *)profileIdentityPathWithLifecycleLease:(PXProfileLifecycleLease *)lease {
    CHECK([lease validateForDirectory:gRoot error:NULL], "group target resolver receives held lifecycle capability");
    return [self profileIdentityPath];
}
- (BOOL)migrateProfileSchemaAtIdentityDirectory:(NSString *)identity lifecycleLease:(PXProfileLifecycleLease *)lease {
    CHECK([lease validateForDirectory:gRoot error:NULL], "group migration composes existing lifecycle capability");
    return [self migrateProfileSchemaAtIdentityDirectory:identity];
}
- (BOOL)isIdentifierEnabled:(NSString *)type { return [self.settings[type] boolValue]; }
- (void)seedPersistenceCaches { self.spoofCache[@"keep"] = @YES; _appEnabledCache[@"keep"] = @YES; }
- (NSDictionary *)persistenceCaches { return @{ @"spoof": [self.spoofCache copy], @"enabled": [_appEnabledCache copy] }; }
- (BOOL)migrateProfileSchemaAtIdentityDirectory:(NSString *)identity { gMigrations++; CHECK([identity isEqual:Identity(@"a")] || [identity isEqual:Identity(@"b")], "explicit wrapper migrates only supplied target"); return YES; }
- (void)publishPreparedIdentifier:(NSString *)value type:(NSString *)type includeNameAndSerial:(BOOL)includeNameAndSerial {
    (void)includeNameAndSerial; gCacheChanges++;
    CHECK([IDs(gExpectedIdentity)[type] isEqual:value] && Snapshot(gExpectedIdentity) != nil,
          "batch scalar publisher sees committed value outside gate");
    void (^callback)(void) = gDuringScalarPublication; gDuringScalarPublication = nil;
    if (callback) callback();
}
- (NSString *)currentValueForIdentifier:(NSString *)type { return [type isEqual:gToggleMissingValue] ? nil : @"existing"; }
- (NSString *)generateIDFA {
    gToggleGenerations++; gToggleMissingValue = nil;
    void (^callback)(void) = gDuringToggleGeneration; gDuringToggleGeneration = nil;
    if (callback) callback();
    return @"generated-idfa";
}
#define CFNotificationCenterPostNotification PXToggleFixtureNotification
#define PXReadRuntimeSourceDictionary PXFixtureReadVerificationDictionary
#define PX_IDENTIFIER_RUNTIME_READ_OPERATION ((void)0)
#define PXCaptureRuntimeSnapshot() PXFixtureAppEnabledSnapshot()
#define LSApplicationProxy PXScopeProxyFixture
#define NSClassFromString PXFixtureClassLookup
#include "PXDeviceGroupMethods.inc"
#undef NSClassFromString
#undef LSApplicationProxy
#undef PXCaptureRuntimeSnapshot
#undef PX_IDENTIFIER_RUNTIME_READ_OPERATION
#undef PXReadRuntimeSourceDictionary
#undef CFNotificationCenterPostNotification
@end

static NSArray *gScopeExpandedIDs, *gScopeExpansionRoots;
static NSUInteger gScopeExpansionCalls, gScopeFilterCalls;
static BOOL gScopeFilterSuccess = YES;
static NSDictionary *gScopeFilterObserved;
static NSArray *PXFixtureScopeExpansion(NSArray *roots) {
    gScopeExpansionCalls++; gScopeExpansionRoots = [roots copy];
    return gScopeExpandedIDs ?: roots;
}
static BOOL PXFixtureScopeFilterSync(void) {
    gScopeFilterCalls++;
    gScopeFilterObserved = [gStore capture:^NSDictionary *(NSError **error) {
        NSDictionary *scope = PXReadRuntimeSourceDictionary(PXGlobalScopePath(), error);
        return scope ? @{ @"scope": scope } : nil;
    } error:NULL];
    CHECK(gScopeFilterObserved != nil, "extension filter sync observes complete canonical scope outside source gate");
    return gScopeFilterSuccess;
}

// Foundation-only adapter compiling the exact production switch action.
@interface PXScopeSwitchFixture : NSObject
@property (nonatomic, getter=isOn) BOOL on;
@property (nonatomic) NSUInteger restorations;
- (void)setOn:(BOOL)on animated:(BOOL)animated;
@end
@implementation PXScopeSwitchFixture
- (void)setOn:(BOOL)on animated:(BOOL)animated { (void)animated; self.on = on; self.restorations++; }
@end
@interface PXAppScopeToggleUIFixture : NSObject
@property (nonatomic, strong) PXDeviceGroupFixture *manager;
@property (nonatomic, strong) NSDictionary *appSwitches;
@property (nonatomic, strong) NSError *presentedError;
@property (nonatomic) NSUInteger errors;
- (void)showError:(NSError *)error;
- (void)appSwitchChanged:(PXScopeSwitchFixture *)sender;
- (BOOL)persistScopedApplicationRemoval:(NSString *)bundleID manager:(PXDeviceGroupFixture *)manager;
- (BOOL)persistScopedApplicationAddition:(NSString *)bundleID manager:(PXDeviceGroupFixture *)manager;
- (BOOL)persistScopedApplicationExtensions:(NSString *)bundleID manager:(PXDeviceGroupFixture *)manager;
@end
@implementation PXAppScopeToggleUIFixture
- (void)showError:(NSError *)error { self.presentedError = error; self.errors++; }
#define UISwitch PXScopeSwitchFixture
#include "PXAppScopeToggleUI.inc"
#undef UISwitch
#define IdentifierManager PXDeviceGroupFixture
#include "PXAppScopeRemovalUI.inc"
#include "PXAppScopeAdditionUI.inc"
#define PXExpandedResetBundleIDs PXFixtureScopeExpansion
#define PXWriteSubstrateFilterPlists PXFixtureScopeFilterSync
#include "PXAppScopeExtensionsUI.inc"
#undef PXWriteSubstrateFilterPlists
#undef PXExpandedResetBundleIDs
#undef IdentifierManager
@end

static void TestGroups(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"a"; gExpectedIdentity = a; gSelections = 0;
    CHECK(Seed(a, @{ @"GenerationCounter": @7, @"SSID": @"old", @"ModelNumber": @"stale", @"WebGLMaxRenderBufferSize": @99 }, YES) &&
          Seed(b, @{ @"keep": @YES }, NO), "group fixtures seeded");
    gDuringPrepare = ^{
        NSMutableDictionary *latest = [IDs(a) mutableCopy]; latest[@"SSID"] = @"concurrent";
        CHECK(Seed(a, latest, NO), "competing unrelated source write committed"); gSelected = @"b";
    };
    CHECK([[manager regenerateDeviceProfileGroup] isEqual:@"iPhone15,4"] && gSelections == 1 && !IDs(b)[@"DeviceModel"], "fixed target survives profile switch");
    NSDictionary *ids = IDs(a);
    CHECK([ids[@"SSID"] isEqual:@"concurrent"] && [ids[@"GenerationCounter"] isEqual:@8], "unrelated update survives preparation and counter increments once");
    CHECK([ids[@"IOSBuild"] isEqual:@"B1"] && [ids[@"BasebandVersion"] isEqual:@"firmware-B1"] &&
          PXValidateIdentityValue(ids[@"IMEI"], PXIdentityValueKindIMEI, NO) &&
          PXValidateIdentityValue(ids[@"MEID"], PXIdentityValueKindMEID, NO) && ![ids[@"IMEI"] isEqual:ids[@"IMEI2"]], "production regional generation creates distinct validated identities with matching build");
    CHECK(!ids[@"ModelNumber"] && !ids[@"WebGLMaxRenderBufferSize"] && !HasLegacy(a), "replacement removes stale fields and legacy sidecars");
    gSelected = @"a";
    CHECK(Seed(a, ids, YES), "rollback legacy files seeded");
    chmod(Path(a, @"imei.plist").fileSystemRepresentation, 0600);
    NSDictionary *before = Snapshot(a); NSUInteger caches = gCacheChanges;
    __block NSUInteger writes = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"] && ++writes == 2) [NSException raise:@"fixture" format:@"after deletion"]; };
    CHECK([manager regenerateDeviceProfileGroup] == nil && manager.error != nil, "group commit failure reported");
    gStore.testCheckpoint = nil;
    struct stat st = {0}; stat(Path(a, @"imei.plist").fileSystemRepresentation, &st);
    CHECK([before isEqual:Snapshot(a)] && (st.st_mode & 0777) == 0600 && caches == gCacheChanges, "model rollback restores removed sidecars bytes modes counter and cache");
    CHECK([manager setCustomDeviceModel:@"iPhone16,1"], "custom model commits");
    ids = IDs(a);
    CHECK([ids[@"GenerationCounter"] isEqual:@8] && [ids[@"DeviceModel"] isEqual:@"iPhone16,1"] &&
          !ids[@"IOSBuild"] && !ids[@"BasebandVersion"] && !ids[@"IMEI"] && !HasLegacy(a), "custom model preserves counter and invalidates old dependent tuple");
    CHECK([manager regenerateDeviceProfileGroup] != nil, "coherent baseline restored");
    gNoHardware = YES; before = Snapshot(a); caches = gCacheChanges;
    CHECK([manager regenerateDeviceProfileGroup] == nil && [before isEqual:Snapshot(a)] && caches == gCacheChanges, "missing authoritative hardware cannot mutate group");
    gNoHardware = NO; gNoFirmware = YES;
    CHECK([manager regenerateDeviceProfileGroup] == nil && [before isEqual:Snapshot(a)], "known cellular without firmware fails closed");
    gNoFirmware = NO; gUnknownCellular = YES;
    CHECK([manager regenerateDeviceProfileGroup] != nil && !IDs(a)[@"CellularCapable"] && !IDs(a)[@"IMEI"], "unknown cellular stays absent");
    gUnknownCellular = NO;
    gFailDB = YES; before = Snapshot(a);
    CHECK([manager regenerateDeviceProfileGroup] == nil && [before isEqual:Snapshot(a)], "database load failure leaves persisted sources intact");
    gFailDB = NO;
    CHECK(Seed(a, @{ @"GenerationCounter": @(NSIntegerMax) }, YES), "counter exhaustion fixture seeded");
    before = Snapshot(a); caches = gCacheChanges;
    CHECK([manager regenerateDeviceProfileGroup] == nil && [before isEqual:Snapshot(a)] && caches == gCacheChanges, "counter exhaustion leaves entire group intact");
}
static void TestDependentRefresh(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"a"; gExpectedIdentity = a; gBuild = @"B1";
    CHECK(Seed(a, @{ @"GenerationCounter": @10 }, YES) && [manager regenerateDeviceProfileGroup] != nil, "software baseline seeded");
    NSString *imei = IDs(a)[@"IMEI"];
    gBuild = @"B2"; gSelections = 0;
    gDuringPrepare = ^{ gSelected = @"b"; NSMutableDictionary *latest = [IDs(a) mutableCopy]; latest[@"SSID"] = @"new"; CHECK(Seed(a, latest, NO), "unrelated software preparation write committed"); };
    CHECK([manager generateIOSVersion] != nil && gSelections == 1 && !IDs(b)[@"IOSBuild"] &&
          [IDs(a)[@"IOSBuild"] isEqual:@"B2"] && [IDs(a)[@"BasebandVersion"] isEqual:@"firmware-B2"] &&
          [IDs(a)[@"GenerationCounter"] isEqual:@11] && [IDs(a)[@"SSID"] isEqual:@"new"], "software refresh includes matching baseband preserves counter and captured target");
    CHECK([IDs(a)[@"IMEI"] isEqual:imei], "software refresh keeps valid regional identity");
    gSelected = @"a"; gBuild = @"B3";
    __block NSDictionary *competitor;
    NSUInteger caches = gCacheChanges;
    gDuringPrepare = ^{ NSMutableDictionary *latest = [IDs(a) mutableCopy]; latest[@"RegulatoryModelNumber"] = @"changed"; CHECK(Seed(a, latest, NO), "competing dependency update seeded"); competitor = Snapshot(a); };
    CHECK([manager generateIOSVersion] == nil && manager.error != nil && [competitor isEqual:Snapshot(a)] && caches == gCacheChanges,
          "dependency drift rejects prepared software without overwriting competitor");
    CHECK([manager regenerateDeviceProfileGroup] != nil, "cellular refresh baseline restored");
    imei = IDs(a)[@"IMEI"]; NSNumber *counter = IDs(a)[@"GenerationCounter"];
    CHECK([manager refreshCanonicalCellularIdentityForCurrentProfile] && [IDs(a)[@"IMEI"] isEqual:imei] &&
          [IDs(a)[@"GenerationCounter"] integerValue] == counter.integerValue + 1, "cellular refresh preserves valid IMEI and increments once");
    gDuringPrepare = ^{ NSMutableDictionary *latest = [IDs(a) mutableCopy]; latest[@"IOSBuild"] = @"competing-build"; CHECK(Seed(a, latest, NO), "competing cellular tuple seeded"); competitor = Snapshot(a); };
    CHECK(![manager refreshCanonicalCellularIdentityForCurrentProfile] && [competitor isEqual:Snapshot(a)], "cellular dependency drift cannot overwrite competing build");
    CHECK([manager regenerateDeviceProfileGroup] != nil, "coherent tuple restored after conflict");
    gNoFirmware = YES;
    NSDictionary *before = Snapshot(a);
    CHECK([manager generateIOSVersion] == nil && [before isEqual:Snapshot(a)], "software refresh with missing firmware cannot commit mixed tuple");
    gNoFirmware = NO;
    CHECK(Seed(a, @{ @"GenerationCounter": @0 }, YES), "fallback fixture seeded");
    gSelections = 0; gDuringPrepare = ^{ gSelected = @"b"; };
    CHECK([manager generateIOSVersion] != nil && gSelections == 1 && [IDs(a)[@"IOSBuild"] isEqual:gBuild] && !IDs(b)[@"DeviceModel"], "missing model fallback keeps captured target");
}
static NSString *InvokeTelephony(PXDeviceGroupFixture *manager, BOOL imei, BOOL generate, NSString *value) {
    if (generate) return imei ? [manager generateIMEI] : [manager generateMEID];
    BOOL saved = imei ? [manager setCustomIMEI:value] : [manager setCustomMEID:value];
    return saved ? value : nil;
}
static void TestTelephony(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"a"; gExpectedIdentity = a;
    NSString *imei = PXGenerateIMEIFromAuthoritativeTACs(@[@"12345678"]);
    NSString *meid = [PXGenerateMEIDFromAuthoritativePrefixes(@[@"A00000"]) lowercaseString];
    NSDictionary *baseline = @{ @"DeviceModel": @"iPhone15,4", @"RegulatoryModelNumber": @"A2846", @"IOSBuild": @"B1",
        @"IMEI": imei, @"MEID": meid, @"GenerationCounter": @12, @"SSID": @"before" };
    for (NSUInteger mode = 0; mode < 4; mode++) {
        BOOL isIMEI = mode < 2, generate = (mode % 2) == 1;
        NSString *key = isIMEI ? @"IMEI" : @"MEID";
        NSString *file = isIMEI ? @"imei.plist" : @"meid.plist";
        NSString *otherKey = isIMEI ? @"MEID" : @"IMEI";
        NSString *otherFile = isIMEI ? @"meid.plist" : @"imei.plist";
        NSString *input = isIMEI ? imei : meid;
        CHECK(Seed(a, baseline, YES), "standalone telephony fixture seeded");
        NSData *otherSidecar = [NSData dataWithContentsOfFile:Path(a, otherFile)];
        NSDictionary *otherIDs = IDs(b);
        gSelected = @"a"; gSelections = 0; gTelephonyLookups = 0;
        gDuringPrepare = ^{
            NSMutableDictionary *latest = [IDs(a) mutableCopy]; latest[@"SSID"] = @"concurrent";
            CHECK(Seed(a, latest, NO), "telephony unrelated update committed"); gSelected = @"b";
        };
        NSString *result = InvokeTelephony(manager, isIMEI, generate, input);
        CHECK(result != nil && gSelections == 1 && gTelephonyLookups == 1 && [otherIDs isEqual:IDs(b)],
              "four telephony APIs keep one target and one regional lookup");
        NSDictionary *sidecar = [NSDictionary dictionaryWithContentsOfFile:Path(a, file)];
        CHECK([IDs(a)[key] isEqual:result] && [sidecar[@"value"] isEqual:result] &&
              [sidecar[@"lastUpdated"] isKindOfClass:NSDate.class] && [IDs(a)[@"GenerationCounter"] isEqual:@13] &&
              [IDs(a)[@"SSID"] isEqual:@"concurrent"], "telephony pair merges unrelated fields and increments once");
        CHECK([IDs(a)[otherKey] isEqual:baseline[otherKey]] && [otherSidecar isEqual:[NSData dataWithContentsOfFile:Path(a, otherFile)]],
              "standalone IMEI and MEID keep independent fields and sidecars");
        if (!isIMEI && !generate) CHECK([IDs(a)[key] isEqual:meid], "manual lowercase MEID spelling preserved");
        gSelected = @"a";
        CHECK(Seed(a, baseline, YES), "telephony drift fixture seeded");
        __block NSDictionary *competitor;
        gDuringPrepare = ^{
            NSMutableDictionary *latest = [IDs(a) mutableCopy]; latest[@"RegulatoryModelNumber"] = @"changed";
            CHECK(Seed(a, latest, NO), "competing telephony region committed"); competitor = Snapshot(a);
        };
        CHECK(InvokeTelephony(manager, isIMEI, generate, input) == nil && manager.error != nil && [competitor isEqual:Snapshot(a)],
              "four telephony APIs reject dependency drift without sidecar writes");
        CHECK(Seed(a, baseline, YES), "telephony rollback fixture seeded");
        NSDictionary *before = Snapshot(a);
        __block BOOL interrupted = NO;
        gStore.testCheckpoint = ^(NSString *stage) { if (!interrupted && [stage isEqual:@"source-written"]) {
            interrupted = YES; [NSException raise:@"fixture" format:@"telephony pair failure"];
        } };
        CHECK(InvokeTelephony(manager, isIMEI, generate, input) == nil && manager.error != nil, "telephony persistence error returned");
        gStore.testCheckpoint = nil;
        CHECK([before isEqual:Snapshot(a)], "telephony pair failure restores bytes counter and commit identity");
    }
    CHECK(Seed(a, baseline, YES), "telephony policy baseline seeded");
    gSelections = 0; NSDictionary *before = Snapshot(a);
    CHECK(![manager setCustomIMEI:nil] && ![manager setCustomMEID:@"invalid"] && gSelections == 0 && [before isEqual:Snapshot(a)],
          "invalid manual formats reject before target lookup");
    gUnknownCellular = YES;
    CHECK(![manager setCustomIMEI:imei] && ![manager setCustomMEID:meid] && [manager generateIMEI] == nil &&
          [manager generateMEID] == nil && [before isEqual:Snapshot(a)], "unknown cellular rejects all standalone APIs");
    gUnknownCellular = NO; gDisabledCellular = YES;
    CHECK(![manager setCustomIMEI:imei] && ![manager setCustomMEID:meid] && [manager generateIMEI] == nil &&
          [manager generateMEID] == nil && [before isEqual:Snapshot(a)], "disabled cellular rejects all standalone APIs");
    gDisabledCellular = NO; gNoCDMA = YES;
    CHECK(![manager setCustomMEID:meid] && [manager generateMEID] == nil && [before isEqual:Snapshot(a)], "non CDMA rejects standalone MEID");
    CHECK([manager setCustomIMEI:imei], "non CDMA still permits valid IMEI");
    gNoCDMA = NO;
    before = Snapshot(a);
    CHECK(![manager setCustomIMEI:PXGenerateIMEIFromAuthoritativeTACs(@[@"87654321"])] &&
          ![manager setCustomMEID:PXGenerateMEIDFromAuthoritativePrefixes(@[@"B00000"])] && [before isEqual:Snapshot(a)],
          "valid checksums cannot bypass regional prefix policy");
    gNoTACs = YES; gNoMEIDPrefixes = YES;
    CHECK([manager generateIMEI] == nil && [manager generateMEID] == nil && [before isEqual:Snapshot(a)],
          "missing authoritative prefixes never use generic generation");
    gNoTACs = NO; gNoMEIDPrefixes = NO;
    CHECK(Seed(a, baseline, YES), "manual input lifetime fixture seeded");
    NSMutableString *mutableInput = [imei mutableCopy];
    gDuringPrepare = ^{ [mutableInput setString:@"changed-after-validation"]; };
    CHECK([manager setCustomIMEI:mutableInput] && [IDs(a)[@"IMEI"] isEqual:imei], "manual input copy survives provider callbacks");
    for (NSString *key in @[@"DeviceModel", @"IOSBuild", @"IMEI", @"IMEI2"]) {
        CHECK(Seed(a, baseline, YES), "telephony dependency field fixture seeded");
        __block NSDictionary *changed;
        gDuringPrepare = ^{
            NSMutableDictionary *latest = [IDs(a) mutableCopy]; latest[key] = @"changed-dependency";
            CHECK(Seed(a, latest, NO), "telephony dependency field changed"); changed = Snapshot(a);
        };
        CHECK(![manager setCustomIMEI:imei] && [changed isEqual:Snapshot(a)], "captured model build and existing identities reject drift including absence");
    }
    CHECK(Seed(a, @{ @"DeviceModel": @"iPhone15,4", @"GenerationCounter": @0 }, YES), "missing regulatory fixture seeded");
    before = Snapshot(a);
    CHECK(![manager setCustomIMEI:imei] && ![manager setCustomMEID:meid] && [manager generateIMEI] == nil &&
          [manager generateMEID] == nil && [before isEqual:Snapshot(a)], "iPhone writes reject missing regulatory slot");
    CHECK(Seed(a, @{ @"DeviceModel": @"iPad1,1", @"GenerationCounter": @0 }, YES), "legacy non iPhone fixture seeded");
    CHECK([manager setCustomIMEI:imei] && [manager setCustomMEID:meid] && [IDs(a)[@"GenerationCounter"] isEqual:@2],
          "manual non iPhone compatibility policy preserved");
    before = Snapshot(a);
    CHECK([manager generateIMEI] == nil && [manager generateMEID] == nil && [before isEqual:Snapshot(a)],
          "generation requires canonical slot even for legacy model");
    NSMutableDictionary *exhausted = [baseline mutableCopy]; exhausted[@"GenerationCounter"] = @(NSIntegerMax);
    CHECK(Seed(a, exhausted, YES), "telephony exhausted counter fixture seeded"); before = Snapshot(a);
    CHECK(![manager setCustomIMEI:imei] && [manager generateMEID] == nil && [before isEqual:Snapshot(a)],
          "telephony counter exhaustion preserves complete pair");
    CHECK(Seed(a, baseline, YES), "telephony malformed sidecar fixture seeded");
    NSString *sidecarPath = Path(a, @"imei.plist");
    NSData *savedSidecar = [NSData dataWithContentsOfFile:sidecarPath];
    NSDictionary *clean = Snapshot(a);
    CHECK(savedSidecar != nil, "telephony malformed fixture captures original sidecar bytes");
    NSData *badBytes = [@"malformed sidecar" dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        CHECK([badBytes writeToFile:sidecarPath atomically:YES], "malformed telephony sidecar prepared");
        before = Snapshot(a);
        CHECK(![manager setCustomIMEI:imei] && [before isEqual:Snapshot(a)], "malformed telephony sidecar is never silently replaced");
    } @finally {
        // Only fixture teardown restores the injected corruption. A source
        // writer must keep rejecting this malformed before-image; Seed cannot
        // overwrite it for the next suite sharing the same store.
        CHECK([savedSidecar writeToFile:sidecarPath atomically:YES], "telephony malformed fixture restores original sidecar bytes");
    }
    CHECK([clean isEqual:Snapshot(a)], "telephony corruption teardown restores files and global commit identity before later suites");
    CheckLeaseFree();
}
static void TestModelPreparation(PXDeviceGroupFixture *manager, NSString *identity) {
    gExpectedIdentity = identity; gSelected = @"a";
    CHECK(Seed(identity, @{ @"GenerationCounter": @0, @"keep": @YES }, YES), "model preparation fixture seeded");
    NSDictionary *before = Snapshot(identity); NSUInteger caches = gCacheChanges;
    NSMutableDictionary *options = [@{ @"webCompat": @NO, @"wantsIMEI": @YES, @"wantsMEID": @YES } mutableCopy];
    gSelections = 0;
    gDuringPrepare = ^{ options[@"wantsIMEI"] = @NO; gSelected = @"b"; };
    NSError *error = nil;
    PXPreparedDeviceProfileGroup *prepared = [manager prepareDeviceProfileGroupWithOptions:options error:&error];
    CHECK(prepared != nil && error == nil && prepared.updates[@"IMEI"] != nil && gSelections == 0 &&
          gCacheChanges == caches && [before isEqual:Snapshot(identity)], "model prepare captures options without source writes selection or cache publication");
    CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
        return PXStageRuntimeIdentifierReplacement(tx, identity, prepared.updates, prepared.replacedKeys, nil, YES, YES, writeError);
    } error:NULL] && gCacheChanges == caches, "prepared model stages independently without publishing callbacks");
    [manager publishPreparedDeviceProfileGroup:prepared];
    CHECK(gCacheChanges == caches + 2 && [IDs(identity)[@"GenerationCounter"] isEqual:@1], "prepared model publishes caches only after explicit commit");
    NSMutableString *model = [@"iPhone15,4" mutableCopy];
    NSMutableArray *capacities = [@[@128] mutableCopy], *keys = [@[@"DeviceModel"] mutableCopy];
    NSMutableDictionary *updates = [@{ @"DeviceModel": model, @"StorageCapacitiesGB": capacities } mutableCopy];
    NSMutableDictionary *version = [@{ @"version": @"17.0" } mutableCopy];
    PXPreparedDeviceProfileGroup *detached = [[PXPreparedDeviceProfileGroup alloc] initWithUpdates:updates replacedKeys:keys versionInfo:version error:&error];
    [model setString:@"changed"]; [capacities addObject:@256]; [keys addObject:@"IMEI"]; version[@"version"] = @"changed";
    CHECK([detached.updates[@"DeviceModel"] isEqual:@"iPhone15,4"] && [detached.updates[@"StorageCapacitiesGB"] count] == 1 &&
          detached.replacedKeys.count == 1 && [detached.versionInfo[@"version"] isEqual:@"17.0"], "prepared model deep detaches mutable provider graphs");
    CHECK([[PXPreparedDeviceProfileGroup alloc] initWithUpdates:@{} replacedKeys:(id)@[@1] versionInfo:@{} error:&error] == nil && error != nil,
          "prepared model rejects malformed ownership keys");
    CHECK([manager prepareDeviceProfileGroupWithOptions:@{ @"wantsIMEI": NSNull.null } error:&error] == nil && error != nil,
          "model preparation rejects malformed flags before DB work");
    gSelected = @"a";
}
static NSDictionary *BatchSnapshot(void) {
    return [gStore capture:^NSDictionary *(NSError **error) {
        (void)error; NSMutableDictionary *files = [NSMutableDictionary dictionary];
        for (NSString *relative in [NSFileManager.defaultManager subpathsAtPath:gRoot])
            if (![relative hasPrefix:@"control/"] && [relative hasSuffix:@".plist"])
                files[relative] = [NSData dataWithContentsOfFile:Path(gRoot, relative)];
        return @{ @"files": files };
    } error:NULL];
}
static BOOL SetSource(NSString *path, NSString *key, id value) {
    return [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        NSMutableDictionary *record = [[tx dictionaryAtPath:path error:error] mutableCopy];
        if (!record) return NO;
        record[key] = value;
        return [tx setDictionary:record atPath:path error:error];
    } error:NULL];
}
static void TestBatchGeneration(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"a"; gExpectedIdentity = a; gFailDB = NO; gBuild = @"B1";
    NSMutableDictionary *flags = [NSMutableDictionary dictionary];
    for (NSString *key in PXCanonicalIdentifierToggleKeys()) flags[key] = @YES;
    manager.settings = [flags mutableCopy];
    manager.scopedApps = [@{ @"fixture.app": [@{ @"enabled": @YES } mutableCopy] } mutableCopy];
    CHECK(Seed(a, @{ @"GenerationCounter": @20, @"DeviceTheme": @"Light" }, YES), "batch IDs seeded");
    NSString *batteryPath = Path(a, @"battery_info.plist");
    NSString *storagePath = Path(a.stringByDeletingLastPathComponent, @"storage.plist");
    CHECK(SetSource(batteryPath, @"LowPowerMode", @YES) && SetSource(storagePath, @"TotalStorage", @"128") &&
          SetSource(PXTLinkIOSSettingsPath(), @"UnrelatedFeature", @YES), "batch artifact and settings bases seeded");
    __block NSUInteger commits = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"commit-written"]) commits++; };
    NSUInteger notices = gBatchNotifications, batteryNotices = gBatteryNotifications;
    gSelections = 0; NSError *error = nil;
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && error == nil && commits == 1 && gSelections == 1,
          "whole regenerate commits once at one captured target");
    gStore.testCheckpoint = nil;
    NSDictionary *ids = IDs(a);
    for (NSString *type in PXRuntimeGenerationScalarTypes()) {
        NSDictionary *sidecar = [NSDictionary dictionaryWithContentsOfFile:Path(a, PXRuntimeIdentifierSidecar(type))];
        CHECK([ids[type] isEqual:sidecar[@"value"]], "batch scalar and sidecar agree");
    }
    NSDictionary *wifi = [NSDictionary dictionaryWithContentsOfFile:Path(a, @"wifi_info.plist")];
    NSDictionary *battery = [NSDictionary dictionaryWithContentsOfFile:batteryPath];
    NSDictionary *storage = [NSDictionary dictionaryWithContentsOfFile:storagePath];
    NSDictionary *uptime = [NSDictionary dictionaryWithContentsOfFile:Path(a, @"system_uptime.plist")];
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()];
    CHECK([ids[@"GenerationCounter"] isEqual:@21] && [ids[@"SSID"] isEqual:wifi[@"ssid"]] &&
          [ids[@"BatteryLevel"] isEqual:battery[@"BatteryLevel"]] && [ids[@"SystemUptime"] isEqual:uptime[@"value"]] &&
          [storage[@"TotalStorage"] isEqual:@"256"] && [settings[@"EnabledIdentifiers"] isEqual:flags] &&
          [settings[@"UnrelatedFeature"] boolValue] && gBatchNotifications == notices + 1 && gBatteryNotifications == batteryNotices + 1,
          "whole batch joins artifacts settings scope and counter before publication");
    NSDictionary *before = BatchSnapshot(); NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions;
    notices = gBatchNotifications; batteryNotices = gBatteryNotifications;
    for (NSNumber *cut in @[@1, @3, @10]) {
        __block NSUInteger writes = 0;
        gStore.testCheckpoint = ^(NSString *stage) {
            if ([stage isEqual:@"source-written"] && ++writes == cut.unsignedIntegerValue) [NSException raise:@"fixture" format:@"batch write failure"];
        };
        CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error != nil, "batch source failure reported");
        gStore.testCheckpoint = nil;
        CHECK([before isEqual:BatchSnapshot()] && caches == gCacheChanges && adoptions == gArtifactAdoptions &&
              notices == gBatchNotifications && batteryNotices == gBatteryNotifications,
              "whole batch rollback restores artifacts settings scope without cache or notification");
    }
    gFailDB = YES;
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && [before isEqual:BatchSnapshot()], "batch DB preparation failure writes nothing");
    gFailDB = NO; gFailSerial = YES;
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && [before isEqual:BatchSnapshot()] && caches == gCacheChanges,
          "batch scalar preparation failure leaves all source and caches intact");
    gFailSerial = NO;
    NSArray *changes = @[
        @[Path(a, @"device_ids.plist"), @"DeviceModel", @"changed-model"],
        @[Path(a, @"device_ids.plist"), @"IMEI", @"changed-imei"],
        @[Path(a, @"device_ids.plist"), @"SSID", @"changed-ssid"],
        @[Path(a, @"device_ids.plist"), @"IDFA", @"changed-idfa"],
        @[PXTLinkIOSSettingsPath(), @"EnabledIdentifiers", @{}],
        @[PXGlobalScopePath(), @"ScopedApps", @{}],
        @[PXSecuritySettingsPath(), @"webCompatIOSRangeEnabled", @YES],
        @[storagePath, @"TotalStorage", @"64"], @[batteryPath, @"LowPowerMode", @NO]
    ];
    for (NSArray *change in changes) {
        __block NSDictionary *competitor = nil;
        gDuringPrepare = ^{ CHECK(SetSource(change[0], change[1], change[2]), "batch competing dependency write commits"); competitor = BatchSnapshot(); };
        CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error != nil && competitor &&
              [competitor isEqual:BatchSnapshot()] && caches == gCacheChanges && notices == gBatchNotifications,
              "batch dependency drift rejects entire candidate including absence");
    }
    __block NSDictionary *presenceCompetitor = nil;
    gDuringPrepare = ^{
        CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
            return [tx setDictionary:@{} atPath:Path(a.stringByDeletingLastPathComponent, @"battery_info.plist") error:writeError];
        } error:NULL], "empty legacy battery source appears during preparation");
        presenceCompetitor = BatchSnapshot();
    };
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && [presenceCompetitor isEqual:BatchSnapshot()],
          "batch source presence drift rejects even without field differences");
    CHECK(SetSource(batteryPath, @"LowPowerMode", @YES), "batch target LPM restored");
    NSInteger expectedCounter = [IDs(a)[@"GenerationCounter"] integerValue] + 6;
    gDuringPrepare = ^{
        manager.settings[@"IDFA"] = @NO;
        manager.scopedApps[@"fixture.app"][@"enabled"] = @NO;
        CHECK(SetSource(Path(a, @"device_ids.plist"), @"CarrierName", @"concurrent-carrier"), "batch disjoint writer commits");
        CHECK(SetSource(Path(a, @"device_ids.plist"), @"GenerationCounter", @(expectedCounter - 1)), "batch competing counter advances");
    };
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && [IDs(a)[@"CarrierName"] isEqual:@"concurrent-carrier"] &&
          [IDs(a)[@"GenerationCounter"] integerValue] == expectedCounter &&
          [[[NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()] objectForKey:@"EnabledIdentifiers"][@"IDFA"] boolValue] &&
          [[[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()] objectForKey:@"ScopedApps"][@"fixture.app"][@"enabled"] boolValue],
          "batch freezes nested caller intent and merges unrelated updates");
    manager.settings = [flags mutableCopy]; manager.scopedApps[@"fixture.app"][@"enabled"] = @YES;
    NSDictionary *other = Snapshot(b); caches = gCacheChanges; adoptions = gArtifactAdoptions; notices = gBatchNotifications;
    gSelections = 0; gDuringPrepare = ^{ gSelected = @"b"; };
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && gSelections == 1 && [other[@"files"] isEqual:Snapshot(b)[@"files"]] &&
          caches == gCacheChanges && adoptions == gArtifactAdoptions && gBatchNotifications == notices + 1,
          "batch target switch commits A and skips inactive compatibility caches");
    // Snapshot carries the global source token, which legitimately advances for A.
    gSelected = @"a";
    gThrowBatteryPublication = YES; notices = gBatchNotifications;
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && error == nil && gBatchNotifications == notices + 1,
          "post commit callback exception cannot report a false rollback");
    gThrowBatteryPublication = NO;
    NSMutableDictionary *exhausted = [IDs(a) mutableCopy]; exhausted[@"GenerationCounter"] = @(NSIntegerMax);
    CHECK(Seed(a, exhausted, YES), "batch counter exhaustion seeded"); before = BatchSnapshot(); notices = gBatchNotifications;
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "batch counter exhaustion prevents every artifact and notification");
    exhausted[@"GenerationCounter"] = @0; CHECK(Seed(a, exhausted, YES), "batch counter restored");
    NSString *sidecarPath = Path(a, @"advertising_id.plist"); NSData *saved = [NSData dataWithContentsOfFile:sidecarPath];
    CHECK([[@"malformed" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:sidecarPath atomically:YES], "batch malformed sidecar injected");
    before = BatchSnapshot();
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && [before isEqual:BatchSnapshot()], "batch malformed beforeimage fails without replacing any source");
    CHECK([saved writeToFile:sidecarPath atomically:YES], "batch scalar sidecar restored");
    [manager.settings removeAllObjects];
    NSNumber *counter = IDs(a)[@"GenerationCounter"]; NSString *build = IDs(a)[@"IOSBuild"];
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && [IDs(a)[@"GenerationCounter"] isEqual:counter] &&
          [IDs(a)[@"IOSBuild"] isEqual:build] && IDs(a)[@"SSID"] != nil, "batch disabled options preserve tuple and unconditional WiFi policy");
    manager.settings[@"IMEI"] = @YES;
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && [IDs(a)[@"IOSBuild"] isEqual:build] &&
          [IDs(a)[@"GenerationCounter"] integerValue] == counter.integerValue + 1, "batch cellular only refresh preserves model and build");
    [manager.settings removeAllObjects]; CHECK(Seed(a, @{}, YES), "batch missing baseline seeded");
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && [IDs(a)[@"GenerationCounter"] isEqual:@1] &&
          IDs(a)[@"DeviceModel"] && !IDs(a)[@"IMEI"] && IDs(a)[@"DeviceTheme"], "batch missing baseline seeds canonical group with frozen cellular policy");
    gSelected = nil; before = BatchSnapshot(); notices = gBatchNotifications;
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error != nil &&
          [before isEqual:BatchSnapshot()] && notices == gBatchNotifications, "batch missing target fails before any source write");
    gSelected = @"a";
    NSMutableDictionary *savedScope = manager.scopedApps;
    manager.scopedApps = nil; before = BatchSnapshot();
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error != nil && [before isEqual:BatchSnapshot()],
          "batch missing scope intent fails instead of revoking existing scope");
    manager.scopedApps = savedScope;
    manager.settings = [@{ @"IMEI": @YES, @"MEID": @YES } mutableCopy];
}


static void CheckLeaseFree(void) {
    NSError *error = nil;
    PXProfileLifecycleLease *lease = [PXProfileLifecycleLease acquireInDirectory:gRoot error:&error];
    CHECK(lease != nil && error == nil, "owned batch releases lifecycle lease before callbacks and failures return");
    [lease invalidate];
}
static BOOL ClearDeletionIntent(void) {
    return [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx removeDictionaryAtPath:PXProfileDeletionJournalPath() error:error];
    } error:NULL];
}
static void CheckTelephonyLeaseHeld(void) {
    NSError *error = nil;
    PXProfileLifecycleLease *other = [PXProfileLifecycleLease acquireInDirectory:gRoot error:&error];
    CHECK(!other && error.code == 12, "telephony owns lifecycle throughout target lookup and provider callbacks");
    [other invalidate];
    CHECK(Snapshot(gExpectedIdentity) != nil, "telephony lifecycle never holds source gate across provider work");
}
static void TestTelephonyLifecycle(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"a"; gExpectedIdentity = a;
    NSString *imei = PXGenerateIMEIFromAuthoritativeTACs(@[@"12345678"]);
    NSString *meid = [PXGenerateMEIDFromAuthoritativePrefixes(@[@"A00000"]) lowercaseString];
    NSDictionary *baseline = @{ @"DeviceModel": @"iPhone15,4", @"RegulatoryModelNumber": @"A2846", @"IOSBuild": @"B1",
        @"IMEI": imei, @"MEID": meid, @"GenerationCounter": @12, @"SSID": @"owned" };
    CHECK(Seed(a, baseline, YES), "owned telephony baseline seeded");
    PXProfileLifecycleLease *owner = [PXProfileLifecycleLease acquireInDirectory:gRoot error:NULL];
    CHECK(owner != nil, "competing telephony lifecycle owner acquired");
    NSUInteger selections = gSelections, preparations = gPreparations, lookups = gTelephonyLookups;
    NSDictionary *before = BatchSnapshot();
    for (NSUInteger mode = 0; mode < 4; mode++)
        CHECK(!InvokeTelephony(manager, mode < 2, mode % 2, mode < 2 ? imei : meid) && manager.error.code == 12,
              "all telephony APIs reject busy lifecycle before target and DB lookup");
    CHECK(selections == gSelections && preparations == gPreparations && lookups == gTelephonyLookups && [before isEqual:BatchSnapshot()],
          "busy telephony preserves every source byte and commit identity");
    [owner invalidate]; CheckLeaseFree();
    CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"pending"), "telephony pending delete seeded");
    before = BatchSnapshot();
    for (NSUInteger mode = 0; mode < 4; mode++)
        CHECK(!InvokeTelephony(manager, mode < 2, mode % 2, mode < 2 ? imei : meid) && manager.error.code == 27,
              "all telephony APIs reject pending deletion before target and DB lookup");
    CHECK(selections == gSelections && preparations == gPreparations && lookups == gTelephonyLookups && [before isEqual:BatchSnapshot()],
          "pending telephony preserves source selection and preparation counts");
    CHECK(ClearDeletionIntent(), "telephony pending delete cleared"); CheckLeaseFree();
    for (NSUInteger mode = 0; mode < 4; mode++) {
        CHECK(Seed(a, baseline, YES), "owned telephony mode seeded");
        gDuringResolve = ^{ CheckTelephonyLeaseHeld(); };
        gDuringPrepare = ^{
            CheckTelephonyLeaseHeld();
            CHECK(![manager setCustomIMEI:imei] && manager.error.code == 12, "telephony provider reentry fails busy without deadlock");
        };
        CHECK(InvokeTelephony(manager, mode < 2, mode % 2, mode < 2 ? imei : meid) && !manager.error &&
              [IDs(a)[@"GenerationCounter"] isEqual:@13], "telephony owned success clears reentry error and increments once");
        CheckLeaseFree();
        before = BatchSnapshot();
        gDuringPrepare = ^{ CheckTelephonyLeaseHeld(); [NSException raise:@"fixture" format:@"telephony provider exception"]; };
        BOOL threw = NO;
        @try { (void)InvokeTelephony(manager, mode < 2, mode % 2, mode < 2 ? imei : meid); }
        @catch (NSException *exception) { (void)exception; threw = YES; }
        CHECK(threw && [before isEqual:BatchSnapshot()], "telephony provider exception preserves sources and releases lease"); CheckLeaseFree();
        __block NSDictionary *competitor = nil;
        gDuringPrepare = ^{
            CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"late"), "telephony late delete committed by bypass writer");
            competitor = BatchSnapshot();
        };
        CHECK(!InvokeTelephony(manager, mode < 2, mode % 2, mode < 2 ? imei : meid) && manager.error.code == 27 && [competitor isEqual:BatchSnapshot()],
              "late deletion blocks telephony sidecar IDs counter and commit token together");
        CHECK(ClearDeletionIntent(), "telephony late delete cleared"); CheckLeaseFree();
        for (NSUInteger kind = 0; kind < 3; kind++) {
            NSString *old = Path(a.stringByDeletingLastPathComponent, @"owned-old-identity");
            __block BOOL moved = NO; competitor = nil;
            gDuringPrepare = ^{
                moved = [NSFileManager.defaultManager moveItemAtPath:a toPath:old error:NULL];
                if (kind == 1) moved = moved && [NSFileManager.defaultManager createDirectoryAtPath:a withIntermediateDirectories:NO attributes:nil error:NULL];
                if (kind == 2) moved = moved && [NSFileManager.defaultManager createSymbolicLinkAtPath:a withDestinationPath:b error:NULL];
                competitor = BatchSnapshot();
            };
            CHECK(!InvokeTelephony(manager, mode < 2, mode % 2, mode < 2 ? imei : meid) && manager.error && moved && [competitor isEqual:BatchSnapshot()],
                  "telephony rejects missing replaced and symlink identity without touching competitor bytes");
            if (kind != 0) CHECK([NSFileManager.defaultManager removeItemAtPath:a error:NULL], "telephony replacement fixture removed");
            CHECK([NSFileManager.defaultManager moveItemAtPath:old toPath:a error:NULL], "telephony original identity restored"); CheckLeaseFree();
        }
    }
    before = BatchSnapshot();
    gDuringResolve = ^{ CheckTelephonyLeaseHeld(); [NSException raise:@"fixture" format:@"telephony resolver exception"]; };
    BOOL threw = NO;
    @try { [manager generateIMEI]; } @catch (NSException *exception) { (void)exception; threw = YES; }
    CHECK(threw && [before isEqual:BatchSnapshot()], "telephony resolver exception releases acquired ownership"); CheckLeaseFree();
    gSelected = nil; preparations = gPreparations;
    CHECK(![manager generateMEID] && manager.error && preparations == gPreparations && [before isEqual:BatchSnapshot()],
          "telephony missing selection fails before provider and releases lease"); CheckLeaseFree(); gSelected = @"a";
    CHECK(Seed(a, baseline, YES), "telephony mutable type fixture seeded");
    NSMutableString *mutableType = [@"IMEI" mutableCopy];
    gDuringPrepare = ^{ [mutableType setString:@"MEID"]; };
    CHECK([manager prepareAndPersistTelephonyValue:imei type:mutableType generate:NO] && !manager.error &&
          [IDs(a)[@"IMEI"] isEqual:imei] && [IDs(a)[@"MEID"] isEqual:meid], "telephony copies type before provider can mutate caller input");
    CheckLeaseFree();
}
static void ProbeDependencyPublication(void) {
    if (!gCheckDependencyPublication) return;
    CheckLeaseFree();
    void (^callback)(void) = gDuringDependencyPublication; gDuringDependencyPublication = nil;
    if (callback) callback();
    if (gThrowDependencyPublication) [NSException raise:@"fixture" format:@"dependency publication exception"];
}
static BOOL InvokeDependency(PXDeviceGroupFixture *manager, NSUInteger mode) {
    if (mode == 0) return [manager regenerateDeviceProfileGroup] != nil;
    if (mode == 1) return [manager setCustomDeviceModel:@"iPhone16,1"];
    if (mode == 2 || mode == 4) return [manager generateIOSVersion] != nil;
    return [manager refreshCanonicalCellularIdentityForCurrentProfile];
}
static void CheckDependencyLeaseHeld(void) {
    NSError *error = nil;
    PXProfileLifecycleLease *lease = [PXProfileLifecycleLease acquireInDirectory:gRoot error:&error];
    CHECK(!lease && error.code == 12, "model software cellular hold lifecycle across target and preparation");
    [lease invalidate];
    CHECK(Snapshot(gExpectedIdentity) != nil, "dependency providers run outside source gate");
}
static void TestDependencyLifecycle(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"a"; gExpectedIdentity = a; gBuild = @"B1";
    manager.settings = [@{ @"IMEI": @YES, @"MEID": @YES } mutableCopy];
    NSString *imei = PXGenerateIMEIFromAuthoritativeTACs(@[@"12345678"]);
    NSString *meid = PXGenerateMEIDFromAuthoritativePrefixes(@[@"A00000"]);
    NSDictionary *full = @{ @"DeviceModel": @"iPhone15,4", @"RegulatoryModelNumber": @"A2846", @"IOSBuild": @"B1",
        @"GenerationCounter": @12, @"IMEI": imei, @"MEID": meid, @"SSID": @"before" };
    NSDictionary *empty = @{ @"GenerationCounter": @12, @"SSID": @"fallback" };
    for (NSUInteger mode = 0; mode < 8; mode++) {
        NSMutableDictionary *baseline = [(mode == 4 || mode == 5 ? empty : full) mutableCopy];
        if (mode == 6) [baseline removeObjectForKey:@"RegulatoryModelNumber"];
        if (mode == 7) [baseline removeObjectForKey:@"IOSBuild"];
        gSelected = @"a";
        CHECK(Seed(a, baseline, YES), "dependency lifecycle baseline seeded");
        PXProfileLifecycleLease *owner = [PXProfileLifecycleLease acquireInDirectory:gRoot error:NULL];
        CHECK(owner != nil, "dependency competing owner acquired");
        NSUInteger selections = gSelections, preparations = gPreparations, caches = gCacheChanges;
        NSDictionary *before = BatchSnapshot();
        CHECK(!InvokeDependency(manager, mode) && manager.error.code == 12 && selections == gSelections && preparations == gPreparations &&
              caches == gCacheChanges && [before isEqual:BatchSnapshot()], "dependency APIs including fallbacks fail busy before target preparation and publication");
        CHECK([owner validateForDirectory:gRoot error:NULL], "busy dependency writer preserves competing capability");
        [owner invalidate]; CheckLeaseFree();
        CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"pending"), "dependency pending deletion seeded");
        before = BatchSnapshot();
        CHECK(!InvokeDependency(manager, mode) && manager.error.code == 27 && selections == gSelections && preparations == gPreparations &&
              caches == gCacheChanges && [before isEqual:BatchSnapshot()], "dependency APIs including fallbacks stop at pending deletion");
        CHECK(ClearDeletionIntent(), "dependency pending deletion cleared"); CheckLeaseFree();
        gDuringResolve = ^{ CheckDependencyLeaseHeld(); };
        gDuringPrepare = ^{
            CheckDependencyLeaseHeld();
            CHECK(![manager refreshCanonicalCellularIdentityForCurrentProfile] && manager.error.code == 12,
                  "dependency preparation reentry fails busy instead of acquiring recursively");
        };
        gCheckDependencyPublication = YES;
        CHECK(InvokeDependency(manager, mode) && !manager.error && [IDs(a)[@"GenerationCounter"] isEqual:((mode == 1 || mode == 2) ? @12 : @13)],
              "dependency success and missing tuple fallbacks share scope without changing counter policy");
        gCheckDependencyPublication = NO; CheckLeaseFree();
        CHECK(Seed(a, baseline, YES), "dependency exception baseline seeded"); before = BatchSnapshot(); caches = gCacheChanges;
        gDuringPrepare = ^{ CheckDependencyLeaseHeld(); [NSException raise:@"fixture" format:@"dependency provider exception"]; };
        BOOL threw = NO;
        @try { (void)InvokeDependency(manager, mode); } @catch (NSException *exception) { (void)exception; threw = YES; }
        CHECK(threw && caches == gCacheChanges && [before isEqual:BatchSnapshot()], "dependency preparation exception preserves sources caches and releases ownership"); CheckLeaseFree();
        __block NSDictionary *competitor = nil;
        gDuringPrepare = ^{
            CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"late"), "dependency late journal committed by bypass writer");
            competitor = BatchSnapshot();
        };
        CHECK(!InvokeDependency(manager, mode) && manager.error.code == 27 && caches == gCacheChanges && [competitor isEqual:BatchSnapshot()],
              "dependency late deletion prevents tuple sidecar removal and publication");
        CHECK(ClearDeletionIntent(), "dependency late journal cleared"); CheckLeaseFree();
        for (NSUInteger kind = 0; kind < 3; kind++) {
            NSString *old = Path(a.stringByDeletingLastPathComponent, @"owned-old-dependency");
            __block BOOL moved = NO; competitor = nil;
            gDuringPrepare = ^{
                moved = [NSFileManager.defaultManager moveItemAtPath:a toPath:old error:NULL];
                if (kind == 1) moved = moved && [NSFileManager.defaultManager createDirectoryAtPath:a withIntermediateDirectories:NO attributes:nil error:NULL];
                if (kind == 2) moved = moved && [NSFileManager.defaultManager createSymbolicLinkAtPath:a withDestinationPath:b error:NULL];
                competitor = BatchSnapshot();
            };
            CHECK(!InvokeDependency(manager, mode) && manager.error && moved && caches == gCacheChanges && [competitor isEqual:BatchSnapshot()],
                  "dependency namespace replacement never stages or removes competitor files");
            if (kind != 0) CHECK([NSFileManager.defaultManager removeItemAtPath:a error:NULL], "dependency replacement fixture removed");
            CHECK([NSFileManager.defaultManager moveItemAtPath:old toPath:a error:NULL], "dependency identity restored"); CheckLeaseFree();
        }
        before = BatchSnapshot();
        __block BOOL interrupted = NO;
        gStore.testCheckpoint = ^(NSString *stage) {
            if (!interrupted && [stage isEqual:@"source-written"]) { interrupted = YES; [NSException raise:@"fixture" format:@"owned dependency commit fault"]; }
        };
        CHECK(!InvokeDependency(manager, mode) && manager.error && interrupted && caches == gCacheChanges && [before isEqual:BatchSnapshot()],
              "owned dependency commit fault restores complete tuple sidecars counter and token");
        gStore.testCheckpoint = nil; CheckLeaseFree();
    }
    CHECK(Seed(a, full, YES), "dependency callback baseline seeded");
    gCheckDependencyPublication = YES;
    __block BOOL reentered = NO;
    gDuringDependencyPublication = ^{
        reentered = [manager refreshCanonicalCellularIdentityForCurrentProfile];
        CHECK(reentered, "dependency compatibility callback can acquire fresh scope after release");
    };
    CHECK([manager regenerateDeviceProfileGroup] && reentered, "dependency callback reentry completes without recursive ownership");
    gThrowDependencyPublication = YES; gBuild = @"B2";
    BOOL threw = NO;
    @try { [manager generateIOSVersion]; } @catch (NSException *exception) { (void)exception; threw = YES; }
    CHECK(threw && [IDs(a)[@"IOSBuild"] isEqual:@"B2"], "throwing software publication preserves already committed source");
    gThrowDependencyPublication = NO; gCheckDependencyPublication = NO; CheckLeaseFree();
    CHECK(Seed(a, full, YES), "mutable custom model baseline seeded");
    NSMutableString *input = [@"iPhone16,1" mutableCopy];
    gDuringPrepare = ^{ [input setString:@"iPhone-mutated"]; };
    CHECK([manager setCustomDeviceModel:input] && [IDs(a)[@"DeviceModel"] isEqual:@"iPhone16,1"],
          "custom model detaches mutable caller before DB callbacks and publication"); CheckLeaseFree();
    CHECK([manager setCustomDeviceModel:@"iPad1,1"] && [IDs(a)[@"GenerationCounter"] isEqual:@12] && !IDs(a)[@"IOSBuild"],
          "owned custom model preserves non iPhone validation fallback and counter"); CheckLeaseFree();
    NSUInteger selections = gSelections;
    CHECK(![manager setCustomDeviceModel:@"invalid-model"] && manager.error.code == 2003 && selections == gSelections,
          "invalid custom model keeps validation before target ownership");
    gSelected = nil;
    NSUInteger preparations = gPreparations; NSDictionary *before = BatchSnapshot();
    for (NSUInteger mode = 0; mode < 4; mode++) {
        CHECK(!InvokeDependency(manager, mode) && manager.error && preparations == gPreparations && [before isEqual:BatchSnapshot()],
              "missing dependency selection rejects before provider work"); CheckLeaseFree();
    }
    gSelected = @"a";
}
static void ProbeDashboardStorage(NSDictionary *info) {
    if (!gCheckDashboardPublication) return;
    CheckLeaseFree();
    NSDictionary *persisted = [NSDictionary dictionaryWithContentsOfFile:Path(gExpectedIdentity.stringByDeletingLastPathComponent, @"storage.plist")];
    CHECK([persisted isEqual:info], "dashboard storage cache sees complete committed record after ownership release");
}
static BOOL SeedDashboard(NSString *identity, NSInteger generation) {
    gDashboardStorageModel = nil;
    gDashboardStorage = @{ @"TotalStorage": @"64", @"FreeStorage": @"32", @"FilesystemType": @"old", @"cacheExtra": @"preserved" };
    NSDictionary *ids = @{ @"DeviceModel": @"iPhone15,4", @"RegulatoryModelNumber": @"A2846", @"IOSBuild": @"B1",
        @"GenerationCounter": @(generation), @"keep": @YES, @"SSID": @"dashboard-before" };
    if (!Seed(identity, ids, YES)) return NO;
    return [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx setDictionary:@{ @"value": @"old-name" } atPath:Path(identity, @"device_name.plist") error:error] &&
            [tx setDictionary:@{ @"value": @"old-serial" } atPath:Path(identity, @"serial_number.plist") error:error] &&
            [tx setDictionary:@{ @"diskExtra": @"old-source" } atPath:Path(identity.stringByDeletingLastPathComponent, @"storage.plist") error:error];
    } error:NULL];
}
static NSDictionary *DashboardPreview(void) {
    return @{ @"DeviceModel": @"iPhone15,4", @"DeviceModelName": @"Preview name", @"DeviceName": @"Preview device",
        @"SerialNumber": @"FVF12345678", @"IOSProductType": @"iPhone15,4", @"IOSVersion": @"17.0", @"IOSBuild": @"B1",
        @"Darwin": @"23.0", @"XNU": @"preview-xnu", @"KernelVersion": @"preview-kernel", @"MACAddress": @"02:11:22:33:44:55",
        @"CountryCode": @"us", @"CarrierName": @"Preview carrier" };
}
static void TestDashboardPreview(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"a"; gExpectedIdentity = a; gBuild = @"B1";
    manager.settings = [@{ @"StorageSystem": @YES } mutableCopy];
    NSError *error = nil;
    CHECK(SeedDashboard(a, 7), "dashboard baseline seeded");
    NSDictionary *before = BatchSnapshot(); NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions;
    PXPreparedDeviceProfileGroup *custom = [manager prepareCustomDeviceModel:@"iPhone15,4" error:&error];
    CHECK(custom && !error && custom.versionInfo.count == 0 && [before isEqual:BatchSnapshot()] && caches == gCacheChanges && adoptions == gArtifactAdoptions,
          "custom model builder prepares detached replacement without source or cache effects");
    PXProfileLifecycleLease *owner = [PXProfileLifecycleLease acquireInDirectory:gRoot error:NULL];
    NSUInteger selections = gSelections, preparations = gPreparations, notices = gBatchNotifications;
    CHECK(owner && ![manager applyDashboardPreview:DashboardPreview() error:&error] && error.code == 12 && selections == gSelections && preparations == gPreparations &&
          [before isEqual:BatchSnapshot()], "busy dashboard stops before target providers and all candidate writes");
    [owner invalidate]; CheckLeaseFree();
    CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"pending"), "dashboard pending intent seeded"); before = BatchSnapshot();
    CHECK(![manager applyDashboardPreview:DashboardPreview() error:&error] && error.code == 27 && selections == gSelections && preparations == gPreparations &&
          [before isEqual:BatchSnapshot()], "pending deletion blocks dashboard without partial setters");
    CHECK(ClearDeletionIntent(), "dashboard pending intent cleared");
    gCheckDashboardPublication = YES; gCheckDependencyPublication = YES;
    __block NSUInteger commits = 0, writes = 0;
    gStore.testCheckpoint = ^(NSString *phase) { if ([phase isEqual:@"commit-written"]) commits++; if ([phase isEqual:@"source-written"]) writes++; };
    CHECK([manager applyDashboardPreview:DashboardPreview() error:&error] && !error && commits == 1 && [IDs(a)[@"GenerationCounter"] isEqual:@10] &&
          [IDs(a)[@"DeviceModelName"] isEqual:@"Preview name"] && [IDs(a)[@"DeviceName"] isEqual:@"Preview device"] &&
          [IDs(a)[@"IOSBuild"] isEqual:@"B1"] && [IDs(a)[@"WiFiAddress"] isEqual:@"02:11:22:33:44:55"] && !IDs(a)[@"IOSProductType"] && !HasLegacy(a) &&
          caches + 1 == gCacheChanges && adoptions + 1 == gArtifactAdoptions && notices == gBatchNotifications,
          "dashboard model sidecars tuple storage and legacy counter policy commit together once before caches");
    gStore.testCheckpoint = nil;
    NSDictionary *storage = [NSDictionary dictionaryWithContentsOfFile:Path(a.stringByDeletingLastPathComponent, @"storage.plist")];
    CHECK([storage[@"TotalStorage"] isEqual:@"128"] && [storage[@"cacheExtra"] isEqual:@"preserved"] && !storage[@"diskExtra"] &&
          [storage isEqual:gDashboardStorage] && [gDashboardStorageModel isEqual:@"iPhone15,4"], "dashboard storage keeps legacy cache authority and unrelated cached fields");
    NSUInteger totalWrites = writes; CHECK(totalWrites >= 6, "dashboard complete transaction includes all sidecar and storage changes");
    gCheckDashboardPublication = NO; gCheckDependencyPublication = NO;
    for (NSUInteger fault = 1; fault <= totalWrites; fault++) {
        CHECK(SeedDashboard(a, 7), "dashboard rollback baseline seeded"); before = BatchSnapshot(); caches = gCacheChanges; adoptions = gArtifactAdoptions;
        __block NSUInteger step = 0;
        gStore.testCheckpoint = ^(NSString *phase) { if ([phase isEqual:@"source-written"] && ++step == fault) [NSException raise:@"fixture" format:@"dashboard source fault"]; };
        CHECK(![manager applyDashboardPreview:DashboardPreview() error:&error] && error && step == fault && [before isEqual:BatchSnapshot()] &&
              caches == gCacheChanges && adoptions == gArtifactAdoptions && notices == gBatchNotifications,
              "dashboard fault at each written source restores hardware tuple sidecars storage counter and token");
        gStore.testCheckpoint = nil; CheckLeaseFree();
    }
    CHECK(SeedDashboard(a, 7), "dashboard preparation failure baseline seeded"); before = BatchSnapshot(); caches = gCacheChanges; adoptions = gArtifactAdoptions;
    gBadDashboardStorage = YES;
    CHECK(![manager applyDashboardPreview:DashboardPreview() error:&error] && error && [before isEqual:BatchSnapshot()], "dashboard storage preparation failure writes no source");
    gBadDashboardStorage = NO; gNoHardware = YES;
    CHECK(![manager applyDashboardPreview:DashboardPreview() error:&error] && error && [before isEqual:BatchSnapshot()] && caches == gCacheChanges && adoptions == gArtifactAdoptions,
          "dashboard model preparation failure has no partial model name serial or storage write");
    gNoHardware = NO;
    NSDictionary *partial = @{ @"IOSVersion": @"17.0", @"DeviceModel": @"iPhone15,4" };
    gFailDashboardTuple = YES;
    CHECK(![manager applyDashboardPreview:partial error:&error] && error && [before isEqual:BatchSnapshot()], "dashboard unavailable tuple resolution preserves every source");
    gFailDashboardTuple = NO; gIncompleteDashboardTuple = YES;
    CHECK(![manager applyDashboardPreview:partial error:&error] && error && [before isEqual:BatchSnapshot()], "dashboard malformed DB tuple never publishes a partial software identity");
    gIncompleteDashboardTuple = NO;
    CHECK([manager applyDashboardPreview:partial error:&error] && !error && [IDs(a)[@"IOSBuild"] isEqual:@"B1"] && [IDs(a)[@"KernelVersion"] isEqual:@"fixture-kernel"],
          "dashboard resolves complete tuple for requested model and version");
    CHECK(SeedDashboard(a, 7), "dashboard immutable intent baseline seeded");
    NSMutableString *name = [@"Frozen name" mutableCopy]; NSMutableDictionary *preview = [DashboardPreview() mutableCopy]; preview[@"DeviceName"] = name;
    NSDictionary *otherBefore = Snapshot(b)[@"files"]; gSelections = 0;
    gDuringPrepare = ^{
        CheckDependencyLeaseHeld(); [name setString:@"changed"]; preview[@"SerialNumber"] = @"changed"; gSelected = @"b";
        CHECK(SetSource(Path(a, @"device_ids.plist"), @"SSID", @"disjoint-winner"), "dashboard bypass disjoint update committed");
        NSError *busy = nil;
        CHECK(![manager applyDashboardPreview:DashboardPreview() error:&busy] && busy.code == 12, "dashboard provider reentry fails busy without recursive setters");
    };
    CHECK([manager applyDashboardPreview:preview error:&error] && !error && gSelections == 1 && [IDs(a)[@"DeviceName"] isEqual:@"Frozen name"] &&
          [IDs(a)[@"SerialNumber"] isEqual:@"FVF12345678"] && [IDs(a)[@"SSID"] isEqual:@"disjoint-winner"] && [otherBefore isEqual:Snapshot(b)[@"files"]],
          "dashboard freezes mutable intent merges unrelated updates and keeps one captured target");
    gSelected = @"a";
    CHECK(SeedDashboard(a, 7), "dashboard provider exception baseline seeded"); before = BatchSnapshot(); caches = gCacheChanges; adoptions = gArtifactAdoptions;
    gDuringPrepare = ^{ CheckDependencyLeaseHeld(); [NSException raise:@"fixture" format:@"dashboard provider exception"]; };
    BOOL threw = NO;
    @try { [manager applyDashboardPreview:DashboardPreview() error:&error]; } @catch (NSException *exception) { (void)exception; threw = YES; }
    CHECK(threw && [before isEqual:BatchSnapshot()] && caches == gCacheChanges && adoptions == gArtifactAdoptions, "dashboard provider exception releases ownership without mutation"); CheckLeaseFree();
    __block NSDictionary *competitor = nil;
    gDuringPrepare = ^{ CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"late"), "dashboard late deletion intent seeded"); competitor = BatchSnapshot(); };
    CHECK(![manager applyDashboardPreview:DashboardPreview() error:&error] && error.code == 27 && [competitor isEqual:BatchSnapshot()], "late deletion rejects entire dashboard candidate before staging");
    CHECK(ClearDeletionIntent(), "dashboard late intent cleared"); CheckLeaseFree();
    for (NSUInteger kind = 0; kind < 3; kind++) {
        NSString *old = Path(a.stringByDeletingLastPathComponent, @"old-dashboard-identity"); __block BOOL moved = NO;
        gDuringPrepare = ^{
            moved = [NSFileManager.defaultManager moveItemAtPath:a toPath:old error:NULL];
            if (kind == 1) moved = moved && [NSFileManager.defaultManager createDirectoryAtPath:a withIntermediateDirectories:NO attributes:nil error:NULL];
            if (kind == 2) moved = moved && [NSFileManager.defaultManager createSymbolicLinkAtPath:a withDestinationPath:b error:NULL];
            competitor = BatchSnapshot();
        };
        CHECK(![manager applyDashboardPreview:DashboardPreview() error:&error] && error && moved && [competitor isEqual:BatchSnapshot()] && caches == gCacheChanges && adoptions == gArtifactAdoptions,
              "dashboard rejects missing replaced or symlink identity without source or cache publication");
        if (kind != 0) CHECK([NSFileManager.defaultManager removeItemAtPath:a error:NULL], "dashboard replacement fixture removed");
        CHECK([NSFileManager.defaultManager moveItemAtPath:old toPath:a error:NULL], "dashboard identity restored"); CheckLeaseFree();
    }
    NSDictionary *softwareOnly = @{ @"IOSVersion": @"17.0" };
    gDuringPrepare = ^{ CHECK(SetSource(Path(a, @"device_ids.plist"), @"DeviceModel", @"iPhone16,1"), "dashboard model dependency drift seeded"); competitor = BatchSnapshot(); };
    CHECK(![manager applyDashboardPreview:softwareOnly error:&error] && error && [competitor isEqual:BatchSnapshot()], "dashboard software resolution rejects captured model drift without overwriting competitor");
    CHECK(SeedDashboard(a, NSIntegerMax - 2), "dashboard exhausted counter seeded"); before = BatchSnapshot();
    CHECK(![manager applyDashboardPreview:DashboardPreview() error:&error] && error && [before isEqual:BatchSnapshot()], "dashboard counter exhaustion rolls back all intermediate increments");
    CHECK(SeedDashboard(a, 7), "dashboard invalid input baseline seeded"); before = BatchSnapshot();
    NSDictionary *shortSerial = @{ @"DeviceName": @"valid-name", @"SerialNumber": @"short" };
    CHECK(![manager applyDashboardPreview:shortSerial error:&error] && error.code == 7003 && [before isEqual:BatchSnapshot()], "dashboard rejects short serial rather than writing unpaired invalid scalar");
    selections = gSelections;
    CHECK(![manager applyDashboardPreview:(id)@[] error:&error] && error && ![manager applyDashboardPreview:@{} error:&error] && error && selections == gSelections,
          "dashboard empty or non dictionary input fails before ownership and lookup");
    NSArray *scalarCases = @[
        @{ @"preview": @{ @"DeviceName": @"only-name" }, @"increment": @2 },
        @{ @"preview": @{ @"SerialNumber": @"FVF12345678" }, @"increment": @2 },
        @{ @"preview": @{ @"DeviceName": @"both", @"SerialNumber": @"FVF12345678" }, @"increment": @3 },
        @{ @"preview": @{ @"CountryCode": @"vn" }, @"increment": @1 },
        @{ @"preview": @{ @"MACAddress": @42 }, @"increment": @1 }
    ];
    for (NSDictionary *row in scalarCases) {
        CHECK(SeedDashboard(a, 7), "dashboard scalar-only case seeded");
        NSData *storageBefore = [NSData dataWithContentsOfFile:Path(a.stringByDeletingLastPathComponent, @"storage.plist")];
        adoptions = gArtifactAdoptions;
        NSUInteger storageSelections = gDashboardStorageSelections;
        NSInteger expectedGeneration = 7 + [row[@"increment"] integerValue];
        CHECK([manager applyDashboardPreview:row[@"preview"] error:&error] && !error && [IDs(a)[@"GenerationCounter"] integerValue] == expectedGeneration &&
              adoptions == gArtifactAdoptions && storageSelections == gDashboardStorageSelections && [storageBefore isEqual:[NSData dataWithContentsOfFile:Path(a.stringByDeletingLastPathComponent, @"storage.plist")]],
              "dashboard scalar-only and metadata cases preserve counters without preparing or saving storage");
    }
    CHECK(SeedDashboard(a, 7), "dashboard changed model storage case seeded");
    NSMutableDictionary *changedModel = [DashboardPreview() mutableCopy];
    changedModel[@"DeviceModel"] = @"iPhone16,1"; changedModel[@"IOSProductType"] = @"iPhone16,1";
    NSUInteger storageSelections = gDashboardStorageSelections;
    CHECK([manager applyDashboardPreview:changedModel error:&error] && !error && [IDs(a)[@"DeviceModel"] isEqual:@"iPhone16,1"] &&
          [gDashboardStorageModel isEqual:@"iPhone16,1"] && storageSelections + 1 == gDashboardStorageSelections &&
          [[NSDictionary dictionaryWithContentsOfFile:Path(a.stringByDeletingLastPathComponent, @"storage.plist")] isEqual:gDashboardStorage],
          "dashboard storage selection uses final preview model instead of previous persisted model");
    CHECK(SeedDashboard(a, 7), "dashboard software-only marker seeded");
    NSDictionary *softwareMarker = @{ @"IOSVersion": @"17.0", @"IOSBuild": @"B1", @"Darwin": @"23.0", @"XNU": @"xnu", @"KernelVersion": @"kernel", @"IOSProductType": @"iPhone16,1" };
    storageSelections = gDashboardStorageSelections;
    CHECK([manager applyDashboardPreview:softwareMarker error:&error] && !error && [IDs(a)[@"DeviceModel"] isEqual:@"iPhone16,1"] && !IDs(a)[@"IOSProductType"] &&
          [gDashboardStorageModel isEqual:@"iPhone16,1"] && storageSelections + 1 == gDashboardStorageSelections,
          "dashboard software-only marker restores prepared model instead of transient generated model");
    CHECK(SeedDashboard(a, 7), "dashboard disabled storage case seeded");
    manager.settings[@"StorageSystem"] = @NO;
    NSData *unchangedStorage = [NSData dataWithContentsOfFile:Path(a.stringByDeletingLastPathComponent, @"storage.plist")]; adoptions = gArtifactAdoptions;
    storageSelections = gDashboardStorageSelections;
    CHECK([manager applyDashboardPreview:DashboardPreview() error:&error] && !error && adoptions == gArtifactAdoptions && storageSelections == gDashboardStorageSelections &&
          [unchangedStorage isEqual:[NSData dataWithContentsOfFile:Path(a.stringByDeletingLastPathComponent, @"storage.plist")]], "dashboard honors disabled storage while applying model tuple");
    manager.settings[@"StorageSystem"] = @YES;
    CHECK(SeedDashboard(a, 7), "dashboard callback exception baseline seeded");
    gCheckDependencyPublication = YES; gThrowDependencyPublication = YES; gCheckDashboardPublication = YES;
    CHECK([manager applyDashboardPreview:DashboardPreview() error:&error] && !error && [IDs(a)[@"GenerationCounter"] isEqual:@10],
          "dashboard committed source remains success after compatibility callback exception");
    gCheckDependencyPublication = NO; gThrowDependencyPublication = NO; gCheckDashboardPublication = NO; CheckLeaseFree();
}
static void TestGenerationLifecycle(PXDeviceGroupFixture *manager, NSString *a) {
    gSelected = @"a"; gExpectedIdentity = a;
    manager.settings = [@{ @"DeviceModel": @YES, @"IMEI": @YES, @"MEID": @YES } mutableCopy];
    NSError *error = nil;
    PXProfileLifecycleLease *lease = [PXProfileLifecycleLease acquireInDirectory:gRoot error:&error];
    CHECK(lease && !error, "batch contention owner acquired");
    NSString *alias = Path(gRoot, @"profiles-alias");
    CHECK([NSFileManager.defaultManager createSymbolicLinkAtPath:alias withDestinationPath:gRoot error:&error] &&
          [lease validateForDirectory:alias error:&error], "borrowed capability accepts configured root aliases by inode");
    CHECK([NSFileManager.defaultManager removeItemAtPath:alias error:&error], "fixture root alias removed");
    NSUInteger selections = gSelections, preparations = gPreparations, migrations = gMigrations;
    NSUInteger notices = gBatchNotifications, caches = gCacheChanges, adoptions = gArtifactAdoptions;
    NSDictionary *before = BatchSnapshot();
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error.code == 12,
          "held lifecycle lease blocks current batch before target lookup");
    CHECK(![manager regenerateAllEnabledIdentifiersForProfileID:@"a" networkArtifacts:nil error:&error] && error.code == 12,
          "held lifecycle lease blocks explicit batch before migration");
    CHECK(![manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:nil error:&error] && error.code == 12,
          "held lifecycle lease blocks standalone deferred generation");
    CHECK(selections == gSelections && preparations == gPreparations && migrations == gMigrations &&
          notices == gBatchNotifications && caches == gCacheChanges && adoptions == gArtifactAdoptions && [before isEqual:BatchSnapshot()],
          "busy generation leaves source providers target resolution and caches untouched");
    PXCommittedRuntimeGeneration *receipt = [manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:nil lifecycleLease:lease error:&error];
    CHECK(receipt && !error && [lease validateWithError:NULL] && notices == gBatchNotifications && caches == gCacheChanges,
          "borrowed generation succeeds without recursively acquiring or releasing caller lease");
    PXProfileLifecycleLease *competitor = [PXProfileLifecycleLease acquireInDirectory:gRoot error:&error];
    CHECK(!competitor && error.code == 12, "borrowed generation leaves caller ownership held after success");
    [competitor invalidate];
    before = BatchSnapshot();
    gDuringPrepare = ^{ [NSException raise:@"fixture" format:@"provider preparation exception"]; };
    CHECK(![manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:nil lifecycleLease:lease error:&error] && error &&
          [lease validateWithError:NULL] && [before isEqual:BatchSnapshot()], "borrowed generation exception preserves source and caller lease");
    [lease invalidate];
    preparations = gPreparations; migrations = gMigrations;
    CHECK(![manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:nil lifecycleLease:lease error:&error] && error &&
          preparations == gPreparations && migrations == gMigrations, "invalidated capability rejected before migration and providers");
    NSString *otherRoot = Path(gRoot, @"unrelated-root");
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:otherRoot withIntermediateDirectories:NO attributes:nil error:&error], "unrelated lease root created");
    lease = [PXProfileLifecycleLease acquireInDirectory:otherRoot error:&error];
    CHECK(lease && ![manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:nil lifecycleLease:lease error:&error] && error &&
          preparations == gPreparations && migrations == gMigrations && [lease validateWithError:NULL],
          "wrong root capability rejected while preserving its ownership");
    [lease invalidate];
    CHECK([NSFileManager.defaultManager removeItemAtPath:otherRoot error:&error], "unrelated fixture lease root removed");
    // Presence alone blocks mutation, including unknown/malformed logical intents.
    CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"fixture-pending"), "pending deletion intent seeded");
    before = BatchSnapshot(); selections = gSelections;
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error.code == 27 &&
          ![manager regenerateAllEnabledIdentifiersForProfileID:@"a" networkArtifacts:nil error:&error] && error.code == 27 &&
          ![manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:nil error:&error] && error.code == 27 &&
          preparations == gPreparations && migrations == gMigrations && selections == gSelections && [before isEqual:BatchSnapshot()],
          "pending deletion blocks all owned batch APIs before target lookup migration or preparation");
    lease = [PXProfileLifecycleLease acquireInDirectory:gRoot error:&error];
    CHECK(lease && ![manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:nil lifecycleLease:lease error:&error] && error.code == 27 &&
          [lease validateWithError:NULL], "pending deletion also blocks borrowed batch without releasing caller");
    [lease invalidate]; CHECK(ClearDeletionIntent(), "pending deletion fixture cleared"); CheckLeaseFree();
    before = BatchSnapshot();
    gDuringPrepare = ^{ [NSException raise:@"fixture" format:@"owned provider exception"]; };
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error && [before isEqual:BatchSnapshot()] &&
          notices == gBatchNotifications && caches == gCacheChanges, "owned provider exception leaves source and callbacks untouched");
    CheckLeaseFree();
    __block BOOL preparationObserved = NO, publicationObserved = NO;
    gDuringPrepare = ^{
        NSError *busy = nil;
        PXProfileLifecycleLease *other = [PXProfileLifecycleLease acquireInDirectory:gRoot error:&busy];
        preparationObserved = !other && busy.code == 12; [other invalidate];
    };
    gDuringPublication = ^{ CheckLeaseFree(); publicationObserved = YES; };
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && !error && preparationObserved && publicationObserved,
          "batch holds lifecycle during providers and releases before compatibility publication");
    // Simulate a writer that ignores the lifecycle contract during preparation.
    __block NSDictionary *competitorState = nil;
    gDuringPrepare = ^{
        CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"late-pending"), "bypass writer installs deletion during preparation");
        competitorState = BatchSnapshot();
    };
    notices = gBatchNotifications; caches = gCacheChanges;
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error.code == 27 && competitorState &&
          [competitorState isEqual:BatchSnapshot()] && notices == gBatchNotifications && caches == gCacheChanges,
          "late deletion intent rejects batch before staging any artifact");
    CHECK(ClearDeletionIntent(), "late intent fixture cleared"); CheckLeaseFree();
    NSString *profilePath = a.stringByDeletingLastPathComponent, *displaced = Path(gRoot, @"displaced-a");
    __block BOOL replaced = NO;
    competitorState = nil;
    gDuringPrepare = ^{
        replaced = [NSFileManager.defaultManager moveItemAtPath:profilePath toPath:displaced error:NULL];
        if (replaced) replaced = [NSFileManager.defaultManager createDirectoryAtPath:a withIntermediateDirectories:YES attributes:nil error:NULL];
        competitorState = BatchSnapshot();
    };
    CHECK(![manager regenerateAllEnabledIdentifiersWithError:&error] && error && replaced &&
          [competitorState isEqual:BatchSnapshot()] && notices == gBatchNotifications && caches == gCacheChanges,
          "directory replacement rejects prepared batch without writing replacement or old target");
    CHECK([NSFileManager.defaultManager removeItemAtPath:profilePath error:&error] &&
          [NSFileManager.defaultManager moveItemAtPath:displaced toPath:profilePath error:&error], "original batch directory restored after bypass fixture");
    CheckLeaseFree();
}

static void TestExplicitCreationGeneration(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"b"; gExpectedIdentity = a; gSelections = 0;
    manager.settings = [@{ @"DeviceModel": @YES, @"IMEI": @YES, @"MEID": @YES } mutableCopy];
    CHECK(Seed(a, @{ @"GenerationCounter": @0 }, NO), "explicit creation target seeded");
    NSDictionary *other = Snapshot(b); NSUInteger caches = gCacheChanges;
    NSDictionary *network = @{ @"carrier": @{ @"carrierName": @"creation-carrier", @"mcc": @"310", @"mnc": @"260" },
        @"ipv4": @"192.168.1.77", @"ipv6": @"fd00::77" };
    NSError *error = nil;
    __block NSUInteger commits = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"commit-written"]) commits++; };
    CHECK([manager regenerateAllEnabledIdentifiersForProfileID:@"a" networkArtifacts:network error:&error] && !error &&
          gSelections == 0 && commits == 1 && caches == gCacheChanges && [other[@"files"] isEqual:Snapshot(b)[@"files"]],
          "explicit creation generation never retargets to active profile");
    gStore.testCheckpoint = nil;
    NSDictionary *record = [NSDictionary dictionaryWithContentsOfFile:Path(a, @"network_settings.plist")];
    CHECK([IDs(a)[@"CarrierName"] isEqual:@"creation-carrier"] && [IDs(a)[@"LocalIPAddress"] isEqual:@"192.168.1.77"] &&
          [record[@"localIPv6Address"] isEqual:@"fd00::77"] && [IDs(a)[@"LocalIPv6Address"] isEqual:record[@"localIPv6Address"]],
          "creation network and identifier artifacts share one source commit");
    NSDictionary *before = BatchSnapshot();
    __block NSUInteger writes = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"] && ++writes == 4) [NSException raise:@"fixture" format:@"creation group fault"]; };
    CHECK(![manager regenerateAllEnabledIdentifiersForProfileID:@"a" networkArtifacts:network error:&error], "explicit creation source fault reported");
    gStore.testCheckpoint = nil;
    CHECK([before isEqual:BatchSnapshot()], "creation network rollback restores entire generated tuple");
    CHECK(![manager regenerateAllEnabledIdentifiersForProfileID:@"../b" networkArtifacts:network error:&error] &&
          [before isEqual:BatchSnapshot()], "explicit creation rejects invalid target before migration or staging");
    CHECK(![manager regenerateAllEnabledIdentifiersForProfileID:@"a" networkArtifacts:(id)@[] error:&error] &&
          [before isEqual:BatchSnapshot()], "explicit creation rejects malformed prepared network");
    CHECK(SetSource(Path(a, @"network_settings.plist"), @"localIPv6Address", @"fd00::99"), "existing creation IPv6 seeded");
    CHECK([manager regenerateAllEnabledIdentifiersForProfileID:@"a" networkArtifacts:network error:&error] &&
          [IDs(a)[@"LocalIPv6Address"] isEqual:@"fd00::99"], "creation preserves existing IPv6 pair policy");
    gSelected = @"a";
}

static void TestDeferredActivation(PXDeviceGroupFixture *manager, NSString *a) {
    gSelected = @"b"; gExpectedIdentity = a; gSelections = 0;
    manager.settings[@"IDFA"] = @YES;
    CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return PXStageRuntimeProfileSelection(tx, @{ @"ProfileId": @"b", @"SelectionRevision": @"initial" }, PXCurrentProfileInfoPath(), PXLegacyActiveProfileInfoPath(), error);
    } error:NULL], "deferred activation initial selection seeded");
    NSData *settings = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()], *scope = [NSData dataWithContentsOfFile:PXGlobalScopePath()];
    NSUInteger caches = gCacheChanges, notices = gBatchNotifications;
    NSError *error = nil;
    PXCommittedRuntimeGeneration *receipt = [manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:@{} error:&error];
    CHECK(receipt && !error && [receipt.payload[@"deferSettings"] boolValue] && gSelections == 0 &&
          caches == gCacheChanges && notices == gBatchNotifications && [settings isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]] &&
          [scope isEqual:[NSData dataWithContentsOfFile:PXGlobalScopePath()]], "inactive generation defers settings scope caches and notification");
    CHECK(SetSource(Path(a, @"device_ids.plist"), @"concurrent", @YES), "committed target changed before activation");
    CHECK(![gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
        return PXRuntimeGenerationMatchesProof(tx, receipt.proof, writeError) && PXStageRuntimeGenerationSettings(tx, receipt.payload, writeError);
    } error:&error] && [settings isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]], "receipt proof rejects artifact drift without global writes");
    receipt = [manager commitRuntimeGenerationForProfileID:@"a" networkArtifacts:@{} error:&error];
    CHECK(receipt && notices == gBatchNotifications, "fresh receipt remains unpublished");
    __block NSDictionary *expected = nil;
    CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
        expected = PXReadRuntimeProfileSelection(tx, PXCurrentProfileInfoPath(), PXLegacyActiveProfileInfoPath(), writeError);
        return expected != nil;
    } error:NULL], "activation basis captured");
    CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
        return PXRuntimeGenerationMatchesProof(tx, receipt.proof, writeError) &&
            PXStageRuntimeGenerationSettings(tx, receipt.payload, writeError) &&
            PXStageRuntimeProfileSelectionIfUnchanged(tx, @{ @"ProfileId": @"a", @"SelectionRevision": @"activated" }, expected,
                PXCurrentProfileInfoPath(), PXLegacyActiveProfileInfoPath(), writeError);
    } error:&error] && !error && caches == gCacheChanges && notices == gBatchNotifications,
          "activation commits deferred settings scope selection before publication");
    gSelected = @"a";
    [manager publishCommittedRuntimeGeneration:receipt];
    CHECK(caches < gCacheChanges && notices + 1 == gBatchNotifications &&
          [[[NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()] objectForKey:@"EnabledIdentifiers"][@"IDFA"] boolValue],
          "committed receipt publishes only after deferred global activation");
    NSMutableDictionary *flags = [@{ @"IDFA": @YES } mutableCopy];
    NSMutableDictionary *info = [@{ @"keep": @YES } mutableCopy];
    PXCommittedRuntimeGeneration *detached = [[PXCommittedRuntimeGeneration alloc] initWithIdentityDirectory:a
        payload:@{ @"flags": flags } proof:@{ Path(a, @"device_ids.plist"): @{ @"exists": @YES, @"info": info } } model:nil error:&error];
    flags[@"IDFA"] = @NO; info[@"keep"] = @NO;
    CHECK([detached.payload[@"flags"][@"IDFA"] boolValue] && [detached.proof[Path(a, @"device_ids.plist")][@"info"][@"keep"] boolValue],
          "committed receipt deep detaches publication and activation proof");
    CHECK([[PXCommittedRuntimeGeneration alloc] initWithIdentityDirectory:a payload:(id)@[] proof:@{} model:nil error:&error] == nil && error,
          "receipt rejects malformed payload without throwing");
}

static BOOL SelectExpectedSource(NSString *profileID, NSString *revision) {
    return PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        NSDictionary *info = @{ @"ProfileId": profileID, @"SelectionRevision": revision };
        return PXStageRuntimeProfileSelection(tx, info, PXCurrentProfileInfoPath(), PXLegacyActiveProfileInfoPath(), error);
    }, NULL);
}
static BOOL ApplyExpectedOwner(PXDeviceGroupFixture *manager, BOOL preview, NSString *profileID, NSError **error) {
    return preview ? [manager applyDashboardPreview:DashboardPreview() expectedActiveProfileID:profileID error:error] :
        [manager regenerateAllEnabledIdentifiersForExpectedActiveProfileID:profileID error:error];
}
static void TestExpectedActiveOwners(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    gSelected = @"a"; gExpectedIdentity = a; gBuild = @"B1"; gFailDB = gNoHardware = gNoFirmware = NO;
    gUnknownCellular = gDisabledCellular = gNoCDMA = gNoTACs = gNoMEIDPrefixes = NO;
    gFailSerial = gBadDashboardStorage = gFailDashboardTuple = gIncompleteDashboardTuple = NO;
    gCheckDashboardPublication = gCheckDependencyPublication = gThrowDependencyPublication = NO;
    gDuringPublication = gDuringDependencyPublication = nil; gThrowBatteryPublication = NO;
    manager.settings = [@{ @"DeviceModel": @YES, @"StorageSystem": @YES } mutableCopy]; manager.scopedApps = [NSMutableDictionary dictionary];
    CHECK(SeedDashboard(a, 3) && SeedDashboard(b, 8) && SelectExpectedSource(@"b", @"admission-newer"), "expected owners seed independent targets and newer selection");
    for (NSUInteger preview = 0; preview < 2; preview++) {
        NSDictionary *before = BatchSnapshot(); NSUInteger resolve = gSelections, prepare = gPreparations, migrate = gMigrations;
        NSUInteger caches = gCacheChanges, notices = gBatchNotifications, adoptions = gArtifactAdoptions; NSError *error = nil;
        CHECK(!ApplyExpectedOwner(manager, preview, @"a", &error) && error.code == 20 && resolve == gSelections && prepare == gPreparations && migrate == gMigrations &&
            caches == gCacheChanges && notices == gBatchNotifications && adoptions == gArtifactAdoptions && [before isEqual:BatchSnapshot()],
            "expected active mismatch rejects before target lookup migration providers writes or caches");
        CheckLeaseFree();
        PXProfileLifecycleLease *lease = [PXProfileLifecycleLease acquireInDirectory:gRoot error:NULL];
        CHECK(lease && !ApplyExpectedOwner(manager, preview, @"a", &error) && error.code == 12 && [before isEqual:BatchSnapshot()], "expected owners reject busy lifecycle before resolving target"); [lease invalidate];
        CHECK(!ApplyExpectedOwner(manager, preview, @"../a", &error) && error.code == 10 && [before isEqual:BatchSnapshot()], "expected owners reject invalid IDs without selection repair");
        CHECK(!ApplyExpectedOwner(manager, preview, @"../a", NULL), "expected owners support null error output on failure");
    }
    for (NSUInteger missing = 0; missing < 2; missing++) {
        CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            if (missing) return [tx removeDictionaryAtPath:PXCurrentProfileInfoPath() error:error] && [tx removeDictionaryAtPath:PXLegacyActiveProfileInfoPath() error:error];
            return [tx setDictionary:@{ @"ProfileId": @7 } atPath:PXCurrentProfileInfoPath() error:error];
        }, NULL), "expected owner fixture seeds invalid or absent selection");
        NSDictionary *before = BatchSnapshot(); NSUInteger migrations = gMigrations, resolves = gSelections;
        for (NSUInteger preview = 0; preview < 2; preview++) {
            NSError *error = nil;
            CHECK(!ApplyExpectedOwner(manager, preview, @"a", &error) && error.code == 20 && migrations == gMigrations && resolves == gSelections && [before isEqual:BatchSnapshot()],
                "expected owners preserve invalid or absent selection instead of defaulting to another profile");
        }
    }
    for (NSUInteger preview = 0; preview < 2; preview++) {
        CHECK(SelectExpectedSource(@"a", @"matching"), "expected target selected independently of stale resolver cache");
        gSelected = @"b"; NSDictionary *other = Snapshot(b); NSUInteger resolve = gSelections; NSError *error = nil;
        NSMutableString *expectedID = [@"a" mutableCopy];
        gDuringPrepare = ^{ [expectedID setString:@"b"]; };
        BOOL committed = ApplyExpectedOwner(manager, preview, expectedID, &error);
        NSDictionary *after = Snapshot(b);
        // A committed A operation advances the store-wide marker returned by
        // capture. Only B's file bytes are expected to remain unchanged.
        CHECK(committed && !error && resolve == gSelections && [other[@"files"] isEqual:after[@"files"]] && [expectedID isEqual:@"b"],
            "expected owners freeze caller ID and never resolve the stale current profile");
        CHECK(committed && [other[@"sourceCommitID"] length] && [after[@"sourceCommitID"] length] && ![other[@"sourceCommitID"] isEqual:after[@"sourceCommitID"]],
            "expected owner A commit advances the global marker while preserving inactive B file bytes");
        CheckLeaseFree();
    }
    gSelected = @"a";
    for (NSUInteger preview = 0; preview < 2; preview++) {
        CHECK(SelectExpectedSource(@"a", @"fault-rollback"), "expected selection before fault fixture");
        NSDictionary *before = BatchSnapshot(); NSUInteger caches = gCacheChanges, notices = gBatchNotifications, adoptions = gArtifactAdoptions;
        __block NSUInteger writes = 0;
        gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"] && ++writes == 2) [NSException raise:@"fixture.expected" format:@"expected target commit fault"]; };
        NSError *failure = nil; BOOL committed = ApplyExpectedOwner(manager, preview, @"a", &failure); gStore.testCheckpoint = nil;
        CHECK(!committed && failure && writes == 2 && [before isEqual:BatchSnapshot()] && caches == gCacheChanges && notices == gBatchNotifications && adoptions == gArtifactAdoptions,
            "expected owner source fault rolls back artifacts without cache or notification effects"); CheckLeaseFree();
    }
    gSelected = @"a";
    for (NSUInteger preview = 0; preview < 2; preview++) for (NSUInteger drift = 0; drift < 4; drift++) {
        CHECK(SelectExpectedSource(@"a", @"before-preparation"), "expected selection receipt seeded");
        NSUInteger caches = gCacheChanges, notices = gBatchNotifications, adoptions = gArtifactAdoptions;
        __block NSDictionary *competitor = nil;
        gDuringPrepare = ^{
            NSError *busy = nil; PXProfileLifecycleLease *probe = [PXProfileLifecycleLease acquireInDirectory:gRoot error:&busy];
            CHECK(!probe && busy.code == 12, "expected owner retains lifecycle through provider preparation"); [probe invalidate];
            if (drift == 0) CHECK(SelectExpectedSource(@"b", @"changed-target"), "raw target change seeded under source gate");
            else if (drift == 1) CHECK(SelectExpectedSource(@"a", @"changed-same-id"), "same ID new selection revision seeded");
            else if (drift == 2) { CHECK(SelectExpectedSource(@"b", @"away") && SelectExpectedSource(@"a", @"back-with-new-revision"), "selection ABA with new revision seeded"); }
            else CHECK(SetSource(PXLegacyActiveProfileInfoPath(), @"SelectionRevision", @"legacy-only-change"), "legacy-only selection drift seeded");
            competitor = BatchSnapshot();
        };
        NSError *error = nil;
        CHECK(!ApplyExpectedOwner(manager, preview, @"a", &error) && error.code == 20 && competitor && [competitor isEqual:BatchSnapshot()] && caches == gCacheChanges && notices == gBatchNotifications && adoptions == gArtifactAdoptions,
            "expected selection receipt drift aborts complete generation or preview before source commit and publication");
        CheckLeaseFree();
    }
    CHECK(SelectExpectedSource(@"a", @"legacy-fallback") && PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx removeDictionaryAtPath:PXCurrentProfileInfoPath() error:error];
    }, NULL), "expected owner fixture removes canonical selection for legacy fallback");
    NSError *error = nil;
    CHECK([manager applyDashboardPreview:DashboardPreview() expectedActiveProfileID:@"a" error:&error] && !error && ![NSFileManager.defaultManager fileExistsAtPath:PXCurrentProfileInfoPath()],
        "expected owners preserve legacy fallback without creating or repairing canonical selection");
    CHECK(SelectExpectedSource(@"a", @"restored"), "expected owner fixture restores selection");
}

@interface PXPreviewPublicationFixture : PXDeviceGroupFixture
@property (nonatomic, copy) dispatch_block_t beforePublicationCheck;
@property (nonatomic) NSUInteger publicationChecks;
@end
@implementation PXPreviewPublicationFixture
- (BOOL)dashboardPreviewPublicationIsCurrentAtIdentity:(NSString *)identity model:(NSString *)model storage:(NSDictionary *)storage {
    self.publicationChecks++;
    dispatch_block_t callback = self.beforePublicationCheck; self.beforePublicationCheck = nil;
    if (callback) callback();
    return [super dashboardPreviewPublicationIsCurrentAtIdentity:identity model:model storage:storage];
}
@end
static void TestExpectedPreviewPublication(NSString *a, NSString *b) {
    gExpectedIdentity = a; gSelected = @"a"; gBuild = @"B1";
    gFailDB = gNoHardware = gNoFirmware = NO; gDuringPrepare = gDuringResolve = nil;
    gBadDashboardStorage = gFailDashboardTuple = gIncompleteDashboardTuple = NO;
    gCheckDashboardPublication = gCheckDependencyPublication = gThrowDependencyPublication = NO;
    gDuringPublication = gDuringDependencyPublication = nil;
    for (NSUInteger drift = 0; drift < 5; drift++) {
        CHECK(SeedDashboard(a, 7) && SeedDashboard(b, 8) && SelectExpectedSource(@"a", @"publication-before"), "expected preview publication baseline seeded");
        PXPreviewPublicationFixture *manager = [PXPreviewPublicationFixture new]; manager.settings = [@{ @"StorageSystem": @YES } mutableCopy];
        NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions;
        __block NSDictionary *afterCommit = nil;
        manager.beforePublicationCheck = ^{
            CheckLeaseFree();
            if (drift == 0) CHECK(SelectExpectedSource(@"b", @"after-commit"), "publication observes newer active profile");
            else if (drift == 1) CHECK(SelectExpectedSource(@"a", @"newer-same-id"), "publication observes newer selection revision");
            else if (drift == 2) CHECK(SetSource(Path(a, @"device_ids.plist"), @"DeviceModel", @"iPhone16,1"), "publication observes newer model field");
            else if (drift == 3) CHECK(SetSource(Path(a.stringByDeletingLastPathComponent, @"storage.plist"), @"TotalStorage", @"512"), "publication observes newer storage source");
            else CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
                return [tx removeDictionaryAtPath:PXCurrentProfileInfoPath() error:error] && [tx removeDictionaryAtPath:PXLegacyActiveProfileInfoPath() error:error];
            }, NULL), "publication observes missing selection");
            afterCommit = BatchSnapshot();
        };
        NSError *error = nil; BOOL applied = [manager applyDashboardPreview:DashboardPreview() expectedActiveProfileID:@"a" error:&error];
        CHECK(applied && !error && !manager.error && manager.publicationChecks == 2 && [afterCommit isEqual:BatchSnapshot()] && gArtifactAdoptions == adoptions + (drift == 1 ? 1 : 0) && gCacheChanges == caches + (drift == 1 || drift == 3 ? 1 : 0),
            "expected preview publication suppression preserves source success and released ownership");
        if (drift == 3) CHECK(gCacheChanges == caches + 1 && adoptions == gArtifactAdoptions, "expected preview publishes matching model but skips newer storage values");
        else if (drift == 1) CHECK(gCacheChanges == caches + 1 && gArtifactAdoptions == adoptions + 1, "same-profile metadata changes preserve matching preview cache adoption");
        else CHECK(caches == gCacheChanges && adoptions == gArtifactAdoptions, "expected preview skips stale publication after post-commit selection or model changes");
        CheckLeaseFree();
    }
    for (NSUInteger mode = 0; mode < 3; mode++) {
        CHECK(SeedDashboard(a, 7) && SeedDashboard(b, 8) && SelectExpectedSource(@"a", @"callback-before"), "model callback publication baseline seeded");
        PXPreviewPublicationFixture *manager = [PXPreviewPublicationFixture new]; manager.settings = [@{ @"StorageSystem": @YES } mutableCopy];
        NSDictionary *newerStorage = @{ @"TotalStorage": @"512", @"FreeStorage": @"300", @"FilesystemType": @"newer" };
        NSUInteger adoptions = gArtifactAdoptions;
        gCheckDependencyPublication = YES; gThrowDependencyPublication = mode == 2;
        gDuringDependencyPublication = ^{
            CheckLeaseFree();
            NSString *target = mode == 1 ? a : b;
            if (mode != 1) CHECK(SelectExpectedSource(@"b", @"model-callback"), "model callback changes active target");
            else CHECK(SetSource(Path(a, @"device_ids.plist"), @"DeviceModel", @"iPhone16,1"), "model callback commits a newer same-profile model");
            CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
                return [tx setDictionary:newerStorage atPath:Path(target.stringByDeletingLastPathComponent, @"storage.plist") error:error];
            }, NULL), "model callback commits newer storage source");
            [[StorageManager sharedManager] adoptCommittedStorageInfo:newerStorage];
        };
        NSError *error = nil;
        CHECK([manager applyDashboardPreview:DashboardPreview() expectedActiveProfileID:@"a" error:&error] && !error && adoptions + 1 == gArtifactAdoptions && [gDashboardStorage isEqual:newerStorage] && manager.publicationChecks == 2,
            "preview model callback may publish newer target without stale storage overwrite");
        gCheckDependencyPublication = gThrowDependencyPublication = NO; gDuringDependencyPublication = nil; CheckLeaseFree();
    }
    CHECK(SeedDashboard(a, 7) && SelectExpectedSource(@"a", @"publication-matching"), "matching preview publication baseline seeded");
    PXPreviewPublicationFixture *manager = [PXPreviewPublicationFixture new]; manager.settings = [@{ @"StorageSystem": @YES } mutableCopy];
    NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions; NSError *error = nil;
    CHECK([manager applyDashboardPreview:DashboardPreview() expectedActiveProfileID:@"a" error:&error] && !error && manager.publicationChecks == 2 && caches + 1 == gCacheChanges && adoptions + 1 == gArtifactAdoptions,
        "matching expected preview still adopts model and storage once");
    manager.beforePublicationCheck = ^{ CHECK(NO, "generic preview must not read targeted publication checkpoints"); };
    NSUInteger checks = manager.publicationChecks;
    CHECK([manager applyDashboardPreview:DashboardPreview() error:&error] && !error && manager.publicationChecks == checks && manager.beforePublicationCheck,
        "generic preview preserves legacy cache publication without checkpoint reads");
    manager.beforePublicationCheck = nil; CheckLeaseFree();
}

@interface PXGenerationPublicationFixture : PXDeviceGroupFixture
@property (nonatomic, copy) void (^beforePublicationCheck)(PXCommittedRuntimeGeneration *, NSArray *, NSArray *);
@property (nonatomic) NSUInteger publicationChecks;
@end
@implementation PXGenerationPublicationFixture
- (BOOL)runtimeGenerationPublicationIsCurrent:(PXCommittedRuntimeGeneration *)generation identifierKeys:(NSArray *)keys artifactPaths:(NSArray *)paths {
    self.publicationChecks++;
    void (^callback)(PXCommittedRuntimeGeneration *, NSArray *, NSArray *) = self.beforePublicationCheck;
    self.beforePublicationCheck = nil;
    if (callback) callback(generation, keys, paths);
    return [super runtimeGenerationPublicationIsCurrent:generation identifierKeys:keys artifactPaths:paths];
}
@end
static PXGenerationPublicationFixture *GenerationPublicationFixture(NSString *a, NSString *b) {
    gExpectedIdentity = a; gSelected = @"a"; gBuild = @"B1";
    gFailDB = gNoHardware = gNoFirmware = gUnknownCellular = gDisabledCellular = NO;
    gFailSerial = gThrowBatteryPublication = NO;
    gCheckDependencyPublication = gThrowDependencyPublication = gCheckDashboardPublication = NO;
    gDuringPrepare = gDuringResolve = gDuringPublication = gDuringDependencyPublication = nil;
    gDuringScalarPublication = gDuringBatteryAdoption = nil;
    CHECK(SeedDashboard(a, 7) && SeedDashboard(b, 8) && SelectExpectedSource(@"a", @"generation-before") &&
          SetSource(Path(a, @"battery_info.plist"), @"LowPowerMode", @YES), "expected generation publication bases seeded");
    PXGenerationPublicationFixture *manager = [PXGenerationPublicationFixture new];
    manager.settings = [@{ @"DeviceModel": @YES, @"IDFA": @YES, @"IDFV": @YES, @"StorageSystem": @YES,
        @"BootTime": @YES, @"Battery": @YES } mutableCopy];
    return manager;
}
static void TestExpectedGenerationPublication(NSString *a, NSString *b) {
    for (NSUInteger drift = 0; drift < 4; drift++) {
        PXGenerationPublicationFixture *manager = GenerationPublicationFixture(a, b);
        NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions, battery = gBatteryNotifications, notices = gBatchNotifications;
        __block NSDictionary *afterCommit = nil;
        manager.beforePublicationCheck = ^(PXCommittedRuntimeGeneration *generation, NSArray *keys, NSArray *paths) {
            (void)generation; (void)keys; (void)paths; CheckLeaseFree();
            if (drift == 0) CHECK(SelectExpectedSource(@"b", @"generation-after"), "generation publication observes post-commit handoff");
            else if (drift == 1) CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
                return [tx removeDictionaryAtPath:PXCurrentProfileInfoPath() error:error] && [tx removeDictionaryAtPath:PXLegacyActiveProfileInfoPath() error:error];
            }, NULL), "generation publication observes missing authoritative selection");
            else if (drift == 2) CHECK(SelectExpectedSource(@"a", @"metadata-only"), "generation publication observes same-ID metadata change");
            else CHECK(SetSource(Path(a, @"device_ids.plist"), @"Unrelated", @"newer"), "generation publication observes unrelated ID merge");
            afterCommit = BatchSnapshot();
        };
        NSError *error = nil;
        CHECK([manager regenerateAllEnabledIdentifiersForExpectedActiveProfileID:@"a" error:&error] && !error && !manager.error &&
              [afterCommit isEqual:BatchSnapshot()] && gBatchNotifications == notices + 1 &&
              gCacheChanges == caches + (drift < 2 ? 0 : 4) && gArtifactAdoptions == adoptions + (drift < 2 ? 0 : 4) &&
              gBatteryNotifications == battery + (drift < 2 ? 0 : 1),
              "expected generation checks authoritative post-commit selection without negating source success or matching metadata merges");
        CheckLeaseFree();
    }
    // Field and sidecar drift are independent: do not reject unaffected groups
    // merely because device_ids carries some other writer's newer fields.
    NSArray *cases = @[
        @[@"device_ids.plist", @"IDFA", @"newer-scalar", @3, @4, @1],
        @[PXRuntimeIdentifierSidecar(@"IDFA"), @"value", @"newer-sidecar", @3, @4, @1],
        @[PXRuntimeIdentifierSidecar(@"IDFV"), NSNull.null, NSNull.null, @3, @4, @1],
        @[@"device_ids.plist", @"SSID", @"newer-wifi", @4, @3, @1],
        @[@"wifi_info.plist", @"ssid", @"newer-wifi", @4, @3, @1],
        @[@"storage.plist", @"TotalStorage", @"512", @4, @3, @1],
        @[@"device_ids.plist", @"SystemUptime", @"newer-uptime", @4, @3, @1],
        @[@"boot_time.plist", @"value", @"newer-boot", @4, @3, @1],
        @[@"device_ids.plist", @"BatteryLevel", @0.11, @4, @3, @0],
        @[@"battery_info.plist", @"BatteryLevel", @0.11, @4, @3, @0],
        @[@"device_ids.plist", @"IOSBuild", @"B2", @3, @4, @1],
        @[@"device_ids.plist", @"DeviceModel", @"iPhone16,1", @2, @3, @1]
    ];
    for (NSArray *entry in cases) {
        PXGenerationPublicationFixture *manager = GenerationPublicationFixture(a, b);
        NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions, battery = gBatteryNotifications;
        __block NSDictionary *newer = nil;
        manager.beforePublicationCheck = ^(PXCommittedRuntimeGeneration *generation, NSArray *keys, NSArray *paths) {
            (void)generation; (void)keys; (void)paths; CheckLeaseFree();
            NSString *root = [entry[0] isEqual:@"storage.plist"] ? a.stringByDeletingLastPathComponent : a;
            if (entry[1] == NSNull.null) CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
                return [tx removeDictionaryAtPath:Path(root, entry[0]) error:error];
            }, NULL), "generation callback sidecar removed after commit");
            else CHECK(SetSource(Path(root, entry[0]), entry[1], entry[2]), "newer generation callback input committed");
            newer = BatchSnapshot();
        };
        NSError *error = nil;
        CHECK([manager regenerateAllEnabledIdentifiersForExpectedActiveProfileID:@"a" error:&error] && !error &&
              [newer isEqual:BatchSnapshot()] && gCacheChanges == caches + [entry[3] unsignedIntegerValue] &&
              gArtifactAdoptions == adoptions + [entry[4] unsignedIntegerValue] && gBatteryNotifications == battery + [entry[5] unsignedIntegerValue],
              "generation field and sidecar checkpoints skip only stale callback inputs");
    }
    for (NSUInteger mode = 0; mode < 3; mode++) {
        PXGenerationPublicationFixture *manager = GenerationPublicationFixture(a, b);
        NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions, battery = gBatteryNotifications;
        gCheckDependencyPublication = YES; gThrowDependencyPublication = mode == 2;
        gDuringDependencyPublication = ^{
            CheckLeaseFree();
            if (mode == 1) CHECK(SetSource(Path(a, @"device_ids.plist"), @"DeviceModel", @"iPhone16,1"), "software callback commits newer same-profile hardware");
            else CHECK(SelectExpectedSource(@"b", @"software-callback"), "software callback selects newer target");
        };
        NSError *error = nil;
        CHECK([manager regenerateAllEnabledIdentifiersForExpectedActiveProfileID:@"a" error:&error] && !error &&
              gCacheChanges == caches + (mode == 1 ? 3 : 1) && gArtifactAdoptions == adoptions + (mode == 1 ? 3 : 0) &&
              gBatteryNotifications == battery + (mode == 1 ? 1 : 0),
              "generation rechecks between software and model callbacks including throwing reentry");
        gCheckDependencyPublication = gThrowDependencyPublication = NO;
    }
    for (NSUInteger mode = 0; mode < 3; mode++) {
        PXGenerationPublicationFixture *manager = GenerationPublicationFixture(a, b);
        NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions, battery = gBatteryNotifications;
        if (mode == 0) gDuringScalarPublication = ^{
            CheckLeaseFree();
            CHECK(SetSource(Path(a, @"device_ids.plist"), @"IDFA", @"newer-idfa") && SetSource(Path(a, @"device_ids.plist"), @"IDFV", @"newer-idfv"), "scalar callback changes remaining scalar inputs");
        };
        else gDuringBatteryAdoption = ^{
            CheckLeaseFree();
            if (mode == 1) CHECK(SelectExpectedSource(@"b", @"battery-callback"), "battery adoption changes authoritative target");
            else CHECK(SetSource(Path(a, @"battery_info.plist"), @"BatteryLevel", @0.11), "battery adoption changes its source packet");
        };
        NSError *error = nil;
        CHECK([manager regenerateAllEnabledIdentifiersForExpectedActiveProfileID:@"a" error:&error] && !error &&
              gCacheChanges == caches + (mode == 0 ? 3 : 4) && gArtifactAdoptions == adoptions + 4 &&
              gBatteryNotifications == battery + (mode == 0 ? 1 : 0),
              "generation rechecks each scalar and battery publication after reentrant adoption");
        CheckLeaseFree();
    }
    PXGenerationPublicationFixture *manager = GenerationPublicationFixture(a, b);
    gSelected = @"b"; // Stale resolver cache must not defeat authoritative A.
    NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions;
    __block NSUInteger commits = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"commit-written"]) commits++; };
    NSError *error = nil;
    CHECK([manager regenerateAllEnabledIdentifiersForExpectedActiveProfileID:@"a" error:&error] && !error && commits == 1 && gCacheChanges == caches + 4 && gArtifactAdoptions == adoptions + 4,
          "expected generation publication uses source selection even when resolver cache is stale");
    gStore.testCheckpoint = nil;
    manager = GenerationPublicationFixture(a, b);
    manager.beforePublicationCheck = ^(PXCommittedRuntimeGeneration *generation, NSArray *keys, NSArray *paths) {
        (void)generation; (void)keys; (void)paths; CHECK(NO, "generic generation must not read expected publication checkpoints");
    };
    CHECK([manager regenerateAllEnabledIdentifiersWithError:&error] && !error && manager.publicationChecks == 0 && manager.beforePublicationCheck,
          "generic generation retains legacy publication without targeted checkpoint reads");
    manager.beforePublicationCheck = nil; gSelected = @"a"; CheckLeaseFree();
}

@interface PXRequiredIdentifiersFixture : PXDeviceGroupFixture
@property (nonatomic, copy) dispatch_block_t afterSelection;
@property (nonatomic) NSUInteger selectionCaptures;
@end
@implementation PXRequiredIdentifiersFixture
- (NSDictionary *)captureExpectedActiveSelection:(NSString *)profileID lifecycleLease:(PXProfileLifecycleLease *)lease error:(NSError **)error {
    self.selectionCaptures++;
    NSDictionary *selection = [super captureExpectedActiveSelection:profileID lifecycleLease:lease error:error];
    dispatch_block_t callback = self.afterSelection; self.afterSelection = nil;
    if (callback) callback();
    return selection;
}
@end
static NSDictionary *RequiredArtifactSnapshot(NSString *a, NSString *b) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSDictionary *all = BatchSnapshot()[@"files"];
    NSString *aRoot = [a.stringByDeletingLastPathComponent.lastPathComponent stringByAppendingString:@"/"], *bRoot = [b.stringByDeletingLastPathComponent.lastPathComponent stringByAppendingString:@"/"];
    for (NSString *path in all) if ([path hasPrefix:aRoot] || [path hasPrefix:bRoot]) result[path] = all[path];
    return result;
}
static PXRequiredIdentifiersFixture *RequiredIdentifiersFixture(void) {
    CHECK(SelectExpectedSource(@"a", @"required-before"), "required flag active selection seeded");
    PXRequiredIdentifiersFixture *manager = [PXRequiredIdentifiersFixture new];
    manager.settings = [@{ @"IDFA": @YES, @"Battery": @NO, @"StorageSystem": @NO } mutableCopy];
    manager.scopedApps = [@{ @"fixture.required": @YES } mutableCopy];
    return manager;
}
static void TestRequiredIdentifiers(NSString *a, NSString *b) {
    NSArray *types = @[@"IOSVersion", @"DeviceModel", @"StorageSystem", @"DeviceName"];
    PXRequiredIdentifiersFixture *manager = RequiredIdentifiersFixture();
    CHECK(SetSource(PXTLinkIOSSettingsPath(), @"KeepTopLevel", @YES), "required settings merge basis seeded");
    NSDictionary *artifacts = RequiredArtifactSnapshot(a, b);
    CHECK(artifacts.count > 0, "required artifact oracle includes real profile file bytes");
    NSUInteger preparations = gPreparations, migrations = gMigrations, selections = gSelections;
    NSUInteger caches = gCacheChanges, adoptions = gArtifactAdoptions, notices = gBatchNotifications;
    __block NSUInteger commits = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"commit-written"]) commits++; };
    gSelected = @"b"; NSError *error = nil;
    gDuringRequiredNotification = ^{ CheckLeaseFree(); };
    CHECK([manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:&error] && !error && !manager.error && commits == 1 &&
          gBatchNotifications == notices + 1 && gPreparations == preparations && gMigrations == migrations && gSelections == selections &&
          gCacheChanges == caches && gArtifactAdoptions == adoptions && [artifacts isEqual:RequiredArtifactSnapshot(a, b)],
          "required flags commit once without target resolution providers migration or profile artifact writes");
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()];
    BOOL allEnabled = YES;
    for (NSString *type in types) if (![settings[@"EnabledIdentifiers"][type] boolValue] || ![manager.settings[type] boolValue]) allEnabled = NO;
    CHECK(allEnabled && [settings[@"StorageSystemEnabled"] boolValue] && [settings[@"KeepTopLevel"] boolValue] &&
          [settings[@"EnabledIdentifiers"][@"IDFA"] boolValue] && ![settings[@"EnabledIdentifiers"][@"Battery"] boolValue] &&
          [[[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()] objectForKey:@"ScopedApps"] isEqual:manager.scopedApps],
          "required packet keeps enable-only policy unrelated flags top-level keys scope and storage alias");
    NSDictionary *before = BatchSnapshot(); notices = gBatchNotifications;
    CHECK([manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:NULL] && commits == 1 && notices == gBatchNotifications && [before isEqual:BatchSnapshot()],
          "already enabled required packet validates selection without writes or notification");
    gStore.testCheckpoint = nil;
    CHECK(SelectExpectedSource(@"b", @"required-mismatch"), "required mismatch source installed"); before = BatchSnapshot();
    CHECK(![manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:&error] && error && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "required packet rejects authoritative mismatch even when all flags are already enabled");
    for (id invalid in @[@[@"Battery"], @[@"WiFi"], @[@1], @"IOSVersion", NSNull.null]) {
        before = BatchSnapshot();
        CHECK(![manager enableRequiredIdentifiers:invalid forExpectedActiveProfileID:@"a" error:&error] && error && [before isEqual:BatchSnapshot()],
              "required packet rejects unsupported secondary toggles and malformed requests");
    }
    for (NSUInteger cut = 1; cut <= 2; cut++) {
        manager = RequiredIdentifiersFixture();
        if (cut == 2) CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
            return [tx removeDictionaryAtPath:PXGlobalScopePath() error:writeError];
        }, NULL), "required rollback fixture has absent scope source");
        before = BatchSnapshot(); NSDictionary *memory = [manager.settings copy]; notices = gBatchNotifications;
        __block NSUInteger writes = 0;
        gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"] && ++writes == cut) [NSException raise:@"fixture.required" format:@"flag packet fault"]; };
        CHECK(![manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:&error] && error && [before isEqual:BatchSnapshot()] &&
              [memory isEqual:manager.settings] && notices == gBatchNotifications, "required flag fault rolls back settings scope and memory without publication");
        gStore.testCheckpoint = nil; CheckLeaseFree();
    }
    for (NSUInteger drift = 0; drift < 4; drift++) {
        manager = RequiredIdentifiersFixture(); __block NSDictionary *competitor = nil;
        NSDictionary *memory = [manager.settings copy]; notices = gBatchNotifications;
        manager.afterSelection = ^{
            if (drift == 0) CHECK(SelectExpectedSource(@"b", @"required-new-target"), "required competitor selects B");
            else if (drift == 1) CHECK(SelectExpectedSource(@"a", @"required-new-revision"), "required competitor replaces same-ID selection receipt");
            else if (drift == 2) CHECK(SetSource(PXLegacyActiveProfileInfoPath(), @"SelectionRevision", @"legacy-drift"), "required legacy selection drifts");
            else CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"pending"), "required late deletion intent installed");
            competitor = BatchSnapshot();
        };
        CHECK(![manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:&error] && error && [competitor isEqual:BatchSnapshot()] &&
              [memory isEqual:manager.settings] && notices == gBatchNotifications, "required packet revalidates selection receipt and deletion before staging any flag");
        if (drift == 3) CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
            return [tx removeDictionaryAtPath:PXProfileDeletionJournalPath() error:writeError];
        }, NULL), "required deletion fixture removed");
        CheckLeaseFree();
    }
    manager = RequiredIdentifiersFixture(); before = BatchSnapshot();
    PXProfileLifecycleLease *held = [PXProfileLifecycleLease acquireInDirectory:gRoot error:NULL];
    CHECK(held && ![manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:&error] && error.code == 12 && !manager.selectionCaptures && [before isEqual:BatchSnapshot()],
          "busy required packet rejects before selection capture and settings mutation");
    [held invalidate];
    CHECK(SetSource(PXProfileDeletionJournalPath(), @"state", @"pending"), "required early deletion intent installed"); before = BatchSnapshot();
    CHECK(![manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:&error] && error && !manager.selectionCaptures && [before isEqual:BatchSnapshot()],
          "pending deletion blocks required flags before selection capture or writes");
    CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
        return [tx removeDictionaryAtPath:PXProfileDeletionJournalPath() error:writeError];
    }, NULL), "required early deletion fixture removed");
    NSMutableString *mutableID = [@"a" mutableCopy], *mutableType = [@"DeviceName" mutableCopy];
    NSMutableArray *mutableTypes = [NSMutableArray arrayWithObject:mutableType];
    manager.afterSelection = ^{ [mutableID setString:@"b"]; [mutableType setString:@"Battery"]; [mutableTypes removeAllObjects]; };
    CHECK([manager enableRequiredIdentifiers:mutableTypes forExpectedActiveProfileID:mutableID error:&error] && !error && [manager.settings[@"DeviceName"] boolValue] && ![manager.settings[@"Battery"] boolValue],
          "required packet freezes caller ID container and strings before source callbacks");
    manager = RequiredIdentifiersFixture(); notices = gBatchNotifications;
    gDuringRequiredNotification = ^{ CheckLeaseFree(); [NSException raise:@"fixture.required" format:@"notification observer exception"]; };
    CHECK([manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:&error] && !error && !manager.error && notices + 1 == gBatchNotifications,
          "required flag notification exception after ownership release preserves committed success");
    for (NSUInteger noOp = 0; noOp < 2; noOp++) {
        manager = RequiredIdentifiersFixture();
        if (noOp) for (NSString *type in types) manager.settings[type] = @YES;
        before = BatchSnapshot(); NSDictionary *memory = [manager.settings copy]; notices = gBatchNotifications;
        __block BOOL accepted = YES;
        BOOL outer = PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
            if (![tx setDictionary:@{ @"uncommitted": @YES } atPath:PXTLinkIOSSettingsPath() error:writeError]) return NO;
            accepted = [manager enableRequiredIdentifiers:types forExpectedActiveProfileID:@"a" error:NULL];
            return YES; // Swallowing the failure must still poison outer staging.
        }, &error);
        CHECK(!outer && error && !accepted && [before isEqual:BatchSnapshot()] && [memory isEqual:manager.settings] && notices == gBatchNotifications,
              "required packet including no-op rejects nested source acknowledgement before publication");
        CheckLeaseFree();
    }
    gSelected = @"a"; CheckLeaseFree();
}

static void TestDashboardHardwareCapture(PXDeviceGroupFixture *manager, NSString *a, NSString *b) {
    NSDictionary *aHardware = @{ @"DeviceModel": @"iPhone15,4", @"DeviceModelName": @"A name", @"RegulatoryModelNumber": @"A2846", @"BoardID": @"A-board", @"HwModel": @"A-hw" };
    NSDictionary *bHardware = @{ @"DeviceModel": @"iPhone16,1", @"DeviceModelName": @"B name", @"RegulatoryModelNumber": @"B-number", @"BoardID": @"B-board", @"HwModel": @"B-hw" };
    CHECK(Seed(a, aHardware, NO) && Seed(b, bHardware, NO) && SelectExpectedSource(@"a", @"hardware-capture"), "dashboard hardware capture independent sources seeded");
    gSelected = @"b";
    NSDictionary *before = BatchSnapshot();
    NSUInteger resolves = gSelections, migrations = gMigrations, preparations = gPreparations, caches = gCacheChanges, adoptions = gArtifactAdoptions, notices = gBatchNotifications;
    NSError *error = [NSError errorWithDomain:@"old" code:9 userInfo:nil];
    NSDictionary *captured = [manager captureCurrentDashboardHardwareWithError:&error];
    CHECK([captured isEqual:aHardware] && !error && [before isEqual:BatchSnapshot()] && resolves == gSelections && migrations == gMigrations && preparations == gPreparations && caches == gCacheChanges && adoptions == gArtifactAdoptions && notices == gBatchNotifications,
          "hardware capture reads authoritative selection and one source without cache resolver migration provider or commit effects");
    CHECK(SelectExpectedSource(@"b", @"hardware-after") && SetSource(Path(a, @"device_ids.plist"), @"BoardID", @"newer-board"), "hardware source changes after capture");
    CHECK([captured isEqual:aHardware] && [[manager captureCurrentDashboardHardwareWithError:NULL] isEqual:bHardware],
          "hardware packet remains detached when selection or captured source changes later");
    CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
        return [tx removeDictionaryAtPath:PXCurrentProfileInfoPath() error:writeError];
    }, NULL), "hardware legacy fallback fixture seeded");
    before = BatchSnapshot();
    CHECK([[manager captureCurrentDashboardHardwareWithError:&error] isEqual:bHardware] && !error && [before isEqual:BatchSnapshot()], "hardware capture preserves legacy fallback without selection repair");
    CHECK(SetSource(PXCurrentProfileInfoPath(), @"ProfileId", @7), "hardware invalid canonical selection seeded"); before = BatchSnapshot();
    CHECK(![manager captureCurrentDashboardHardwareWithError:&error] && error.code == 20 && [before isEqual:BatchSnapshot()], "hardware capture does not fall back past invalid canonical selection");
    CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
        return [tx removeDictionaryAtPath:PXCurrentProfileInfoPath() error:writeError] && [tx removeDictionaryAtPath:PXLegacyActiveProfileInfoPath() error:writeError];
    }, NULL), "hardware missing selection fixture seeded"); before = BatchSnapshot();
    CHECK(![manager captureCurrentDashboardHardwareWithError:NULL] && [before isEqual:BatchSnapshot()], "hardware capture rejects missing selection without creating a profile");
    CHECK(SelectExpectedSource(@"a", @"hardware-model-validation"), "hardware model validation target seeded");
    for (id model in @[@7, @"", NSNull.null]) {
        CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
            return model == NSNull.null ? [tx removeDictionaryAtPath:Path(a, @"device_ids.plist") error:writeError] : [tx setDictionary:@{ @"DeviceModel": model } atPath:Path(a, @"device_ids.plist") error:writeError];
        }, NULL), "hardware invalid or missing identity source seeded"); before = BatchSnapshot();
        CHECK(![manager captureCurrentDashboardHardwareWithError:&error] && error.code == 6032 && [before isEqual:BatchSnapshot()], "hardware capture rejects missing empty or malformed model before preview work");
    }
    CHECK(Seed(a, aHardware, NO), "hardware malformed plist baseline restored");
    NSString *path = Path(a, @"device_ids.plist"); NSData *saved = [NSData dataWithContentsOfFile:path]; NSDictionary *clean = BatchSnapshot();
    @try {
        CHECK([[@"invalid hardware plist" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:YES], "hardware malformed plist injected");
        before = BatchSnapshot();
        CHECK(![manager captureCurrentDashboardHardwareWithError:&error] && error && [before isEqual:BatchSnapshot()], "hardware capture preserves corrupt source bytes on failure");
    } @finally { CHECK([saved writeToFile:path atomically:YES], "hardware malformed fixture restores original bytes"); }
    CHECK([clean isEqual:BatchSnapshot()], "hardware malformed teardown restores shared files and commit identity");
    CHECK(SetSource(path, @"DeviceModelName", @7) && SetSource(path, @"BoardID", @[]) && SetSource(path, @"HwModel", @""), "hardware optional field type fixture seeded");
    captured = [manager captureCurrentDashboardHardwareWithError:&error];
    CHECK(captured && !error && [captured[@"DeviceModel"] isEqual:aHardware[@"DeviceModel"]] && !captured[@"DeviceModelName"] && !captured[@"BoardID"] && !captured[@"HwModel"], "hardware capture keeps legacy optional string omission policy");
    before = BatchSnapshot(); __block NSDictionary *uncommitted = nil;
    BOOL outer = PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
        if (![tx setDictionary:bHardware atPath:path error:writeError]) return NO;
        uncommitted = [manager captureCurrentDashboardHardwareWithError:NULL];
        return YES;
    }, &error);
    CHECK(!outer && error && !uncommitted && [before isEqual:BatchSnapshot()], "hardware capture rejects nested uncommitted source views and poisons outer staging");
    gSelected = @"a";
}

static void InvokeSettingsSave(PXDeviceGroupFixture *manager, BOOL scopeOnly) {
    if (scopeOnly) [manager saveScopedApps]; else [manager saveSettings];
}
static void TestStandaloneSettingsSaves(PXDeviceGroupFixture *manager, NSString *a) {
    for (NSUInteger mode = 0; mode < 2; mode++) {
        BOOL scopeOnly = mode == 1;
        manager.settings = [@{ @"IDFA": @YES, @"StorageSystem": @YES, @"NotAnIdentifier": @YES } mutableCopy];
        manager.scopedApps = [@{ @"settings.fixture": @{ @"enabled": @YES, @"name": @"fixture" } } mutableCopy];
        CHECK(SetSource(PXTLinkIOSSettingsPath(), @"UnrelatedFeature", @YES), "settings save top-level merge fixture seeded");
        [manager seedPersistenceCaches]; manager.error = nil;
        NSData *settingsBefore = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
        NSUInteger notices = gBatchNotifications; __block NSUInteger commits = 0, delivered = 0;
        gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"commit-written"]) commits++; };
        gDuringRequiredNotification = ^{
            NSDictionary *scope = [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()];
            NSDictionary *caches = [manager persistenceCaches];
            CHECK([scope[@"ScopedApps"] isEqual:manager.scopedApps] && ![caches[@"spoof"] count] && ![caches[@"enabled"] count], "settings notification sees committed scope and invalidated caches outside source gate");
            delivered++;
        };
        InvokeSettingsSave(manager, scopeOnly); gStore.testCheckpoint = nil;
        NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()];
        CHECK(!manager.error && commits == 1 && delivered == 1 && notices + 1 == gBatchNotifications,
              "standalone settings and scope saves commit once before one compatibility notification");
        if (scopeOnly) CHECK([settingsBefore isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]], "scope-only save preserves settings source bytes");
        else CHECK([settings[@"EnabledIdentifiers"][@"IDFA"] boolValue] && [settings[@"EnabledIdentifiers"][@"StorageSystem"] boolValue] && !settings[@"EnabledIdentifiers"][@"NotAnIdentifier"] && [settings[@"StorageSystemEnabled"] boolValue] && [settings[@"SettingsInitialized"] boolValue] && [settings[@"UnrelatedFeature"] boolValue], "standalone settings save preserves canonical map storage alias and unrelated top-level policy");
        for (NSUInteger finish = 0; finish < 3; finish++) {
            CHECK(chmod(PXGlobalScopePath().fileSystemRepresentation, 0600) == 0, "nested settings scope permission fixture seeded");
            [manager seedPersistenceCaches]; manager.error = nil;
            NSDictionary *before = BatchSnapshot(), *cacheBefore = [manager persistenceCaches];
            notices = gBatchNotifications; NSError *error = nil; __block BOOL attempted = NO;
            BOOL outer = PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
                if (![tx setDictionary:@{ @"uncommitted": @YES } atPath:Path(a, @"device_ids.plist") error:writeError]) return NO;
                attempted = YES; InvokeSettingsSave(manager, scopeOnly);
                if (finish == 2) [NSException raise:@"fixture.settings" format:@"outer source exception after save"];
                return finish == 1; // An ignored nested failure must poison outer staging.
            }, &error);
            struct stat st = {0}; BOOL hasMode = stat(PXGlobalScopePath().fileSystemRepresentation, &st) == 0;
            CHECK(attempted && !outer && error && manager.error.code == 4006 && [before isEqual:BatchSnapshot()] && [cacheBefore isEqual:[manager persistenceCaches]] && notices == gBatchNotifications && hasMode && (st.st_mode & 0777) == 0600,
                  "nested settings helpers reject before permissions caches or notification and poison ignored outer staging");
        }
        for (NSUInteger cut = 1; cut <= (scopeOnly ? 1 : 2); cut++) {
            if (!scopeOnly && cut == 2) CHECK(PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **writeError) {
                return [tx removeDictionaryAtPath:PXGlobalScopePath() error:writeError];
            }, NULL), "settings fault fixture includes absent scope source");
            [manager seedPersistenceCaches]; manager.error = nil;
            NSDictionary *before = BatchSnapshot(), *cacheBefore = [manager persistenceCaches]; notices = gBatchNotifications;
            __block NSUInteger writes = 0;
            gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"] && ++writes == cut) [NSException raise:@"fixture.settings" format:@"settings physical source fault"]; };
            InvokeSettingsSave(manager, scopeOnly); gStore.testCheckpoint = nil;
            CHECK(manager.error.code == 4006 && writes == cut && [before isEqual:BatchSnapshot()] && [cacheBefore isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
                  "standalone settings source faults preserve bytes commit identity caches and notification count");
        }
        NSString *path = scopeOnly ? PXGlobalScopePath() : PXTLinkIOSSettingsPath();
        NSData *saved = [NSData dataWithContentsOfFile:path]; NSDictionary *clean = BatchSnapshot();
        @try {
            CHECK([[@"malformed settings source" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:YES], "settings malformed source fixture injected");
            [manager seedPersistenceCaches]; manager.error = nil;
            NSDictionary *before = BatchSnapshot(), *cacheBefore = [manager persistenceCaches]; notices = gBatchNotifications;
            InvokeSettingsSave(manager, scopeOnly);
            CHECK(manager.error.code == 4006 && [before isEqual:BatchSnapshot()] && [cacheBefore isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
                  "settings helpers preserve corrupt source without cache or notification effects");
        } @finally { CHECK([saved writeToFile:path atomically:YES], "settings malformed fixture restores original bytes"); }
        CHECK([clean isEqual:BatchSnapshot()], "settings corruption teardown restores shared files and commit identity");
    }
}

static void TestIdentifierToggleAcknowledgement(void) {
    PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new];
    manager.settings = [@{ @"IDFA": @NO, @"WiFi": @NO, @"Battery": @NO, @"DeviceTheme": @NO,
                            @"StorageSystem": @NO } mutableCopy];
    [manager saveSettings];
    CHECK(PXWriteSecurityBool(@"wifiSpoofEnabled", NO, NULL) &&
          PXWriteSecurityBool(@"batterySpoofEnabled", NO, NULL) &&
          PXWriteSecurityBool(@"deviceThemeSpoofEnabled", NO, NULL), "toggle already matching baseline seeded");
    // Fault each primary file even though the old value already equals NO.
    // No compensating write is permitted when the primary has not committed.
    for (NSUInteger cut = 1; cut <= 2; cut++) {
        [manager seedPersistenceCaches]; manager.error = nil;
        NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches];
        NSUInteger notices = gBatchNotifications; __block NSUInteger writes = 0;
        gStore.testCheckpoint = ^(NSString *stage) {
            if ([stage isEqual:@"source-written"] && ++writes % cut == 0)
                [NSException raise:@"fixture.toggle" format:@"primary fault"];
        };
        BOOL success = [manager setIdentifierEnabledAndPersist:NO forType:@"IDFA"];
        gStore.testCheckpoint = nil;
        CHECK(!success && manager.error.code == 4006 && [before isEqual:BatchSnapshot()] &&
              [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "matching old primary value never acknowledges a failed forward write");
    }
    NSUInteger restoredNotices = gBatchNotifications; __block BOOL faulted = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!faulted && [stage isEqual:@"source-written"]) {
            faulted = YES; [NSException raise:@"fixture.toggle" format:@"one shot primary fault"];
        }
    };
    BOOL restoredSuccess = [manager setIdentifierEnabledAndPersist:NO forType:@"IDFA"];
    gStore.testCheckpoint = nil;
    CHECK(faulted && !restoredSuccess && manager.error.code == 4006 && gBatchNotifications == restoredNotices,
          "primary forward failure restores memory without a compensating commit or notification");
    // A failed secondary write also cannot be inferred from its matching old value.
    for (NSString *type in @[@"WiFi", @"Battery", @"DeviceTheme"]) {
        gToggleSecurityFailures = 1;
        NSUInteger writes = gToggleSecurityWrites, topics = gToggleSecondaryNotices, notices = gBatchNotifications;
        CHECK(![manager setIdentifierEnabledAndPersist:NO forType:type] && manager.error.code == 71 &&
              [manager.error.domain isEqual:@"fixture.toggle.security"] &&
              gToggleSecurityWrites == writes + 1 && gToggleSecondaryNotices == topics + 1 &&
              gBatchNotifications == notices + 2,
              "matching old secondary value cannot hide forward failure and rollback retains original error");
        // Stale shared error is intentionally irrelevant to the next local receipt.
        CHECK([manager setIdentifierEnabledAndPersist:NO forType:type], "toggle success uses local receipt despite stale shared manager error");
        CHECK([manager setIdentifierEnabledAndPersist:YES forType:type] && [manager.settings[type] boolValue] &&
              [manager setIdentifierEnabledAndPersist:NO forType:type] && ![manager.settings[type] boolValue],
              "verified secondary toggles retain successful enable and disable behavior");
    }
    NSUInteger writes = gToggleSecurityWrites, topics = gToggleSecondaryNotices, notices = gBatchNotifications;
    NSError *failure = nil; __block NSUInteger physicalWrites = 0;
    gStore.testCheckpoint = ^(NSString *stage) {
        if ([stage isEqual:@"source-written"] && ++physicalWrites == 1)
            [NSException raise:@"fixture.toggle" format:@"skip secondary"];
    };
    BOOL applied = [manager applyIdentifierEnabled:NO forType:@"WiFi" error:&failure];
    gStore.testCheckpoint = nil;
    CHECK(!applied && failure.code == 4006 && writes == gToggleSecurityWrites && topics == gToggleSecondaryNotices && notices == gBatchNotifications,
          "failed primary receipt stops secondary writes even when old enabled flag matches");

    NSDictionary *before = BatchSnapshot(); notices = gBatchNotifications;
    __block BOOL innerSuccess = YES;
    BOOL outer = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:@{ @"uncommitted": @YES } atPath:Path(gRoot, @"toggle-outer.plist") error:error]) return NO;
        innerSuccess = [manager setIdentifierEnabledAndPersist:NO forType:@"IDFA"];
        return YES; // Ignoring the inner failure must not commit staged work.
    } error:&failure];
    CHECK(!outer && !innerSuccess && failure && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "nested toggle matching old primary rejects acknowledgement and poisons ignored outer staging");

    // Preserve the existing post-notification value guard: a reentrant change
    // must prevent the older secondary write, even after a successful primary commit.
    writes = gToggleSecurityWrites; topics = gToggleSecondaryNotices;
    gDuringRequiredNotification = ^{
        CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            NSMutableDictionary *settings = [[tx dictionaryAtPath:PXTLinkIOSSettingsPath() error:error] mutableCopy];
            NSMutableDictionary *flags = [settings[@"EnabledIdentifiers"] mutableCopy]; flags[@"WiFi"] = @YES;
            settings[@"EnabledIdentifiers"] = flags;
            return [tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error];
        } error:NULL], "toggle notification reentry changes committed primary flag");
    };
    CHECK(![manager applyIdentifierEnabled:NO forType:@"WiFi" error:&failure] && failure.code == 6033 &&
          writes == gToggleSecurityWrites && topics == gToggleSecondaryNotices,
          "toggle receipt retains readback guard before secondary publication after notification reentry");
    [manager saveSettings];

    NSMutableString *type = [@"IDFA" mutableCopy]; gToggleMissingValue = @"IDFA";
    NSUInteger generations = gToggleGenerations;
    gDuringToggleGeneration = ^{ [type setString:@"Battery"]; };
    CHECK([manager setIdentifierEnabledAndPersist:YES forType:type] && gToggleGenerations == generations + 1 &&
          [type isEqual:@"Battery"] && [manager.settings[@"IDFA"] boolValue] && ![manager.settings[@"Battery"] boolValue],
          "toggle freezes mutable caller key before legacy provider callbacks without changing generation policy");
    generations = gToggleGenerations;
    [manager setIdentifierEnabled:YES forType:@"IDFA"];
    CHECK(generations == gToggleGenerations && [manager setIdentifierEnabledAndPersist:YES forType:@"StorageSystem"] &&
          [[NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()][@"StorageSystemEnabled"] boolValue],
          "legacy void setter skips existing generation and verified storage retains atomic alias");
    before = BatchSnapshot(); notices = gBatchNotifications;
    CHECK(![manager setIdentifierEnabledAndPersist:YES forType:nil] &&
          ![manager setIdentifierEnabledAndPersist:YES forType:(id)@7] &&
          ![manager setIdentifierEnabledAndPersist:YES forType:@""] &&
          [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "invalid toggle keys fail before settings source or notification work");
}

static PXDeviceGroupFixture *ToggleReentryFixture(void) {
    PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new];
    manager.settings = [@{ @"IDFA": @NO, @"WiFi": @NO, @"Battery": @NO, @"DeviceTheme": @NO } mutableCopy];
    [manager saveSettings];
    CHECK(PXWriteSecurityBool(@"wifiSpoofEnabled", NO, NULL) && PXWriteSecurityBool(@"batterySpoofEnabled", NO, NULL),
          "toggle reentry fixture seeds primary and secondary sources");
    return manager;
}
static void TestIdentifierToggleReentry(void) {
    PXDeviceGroupFixture *manager = ToggleReentryFixture();
    __block BOOL inner = NO; __block NSDictionary *latest = nil, *cache = nil;
    NSUInteger notices = gBatchNotifications, writes = gToggleSecurityWrites, topics = gToggleSecondaryNotices;
    gDuringRequiredNotification = ^{
        inner = [manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"];
        manager.error = [NSError errorWithDomain:@"fixture.newer" code:995 userInfo:nil];
        [manager seedPersistenceCaches]; latest = BatchSnapshot(); cache = [manager persistenceCaches];
    };
    BOOL success = [manager setIdentifierEnabledAndPersist:NO forType:@"WiFi"];
    CHECK(!success && inner && [manager.settings[@"WiFi"] boolValue] && [PXReadSecuritySetting(@"wifiSpoofEnabled") boolValue] &&
          [latest isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && manager.error.code == 995 &&
          notices + 2 == gBatchNotifications && writes + 1 == gToggleSecurityWrites && topics + 1 == gToggleSecondaryNotices &&
          !manager.identifierToggleOperations.count,
          "newer same identifier notification call survives older forward path rollback caches and shared error");

    manager = ToggleReentryFixture(); notices = gBatchNotifications; writes = gToggleSecurityWrites;
    gDuringRequiredNotification = ^{
        CHECK([manager setIdentifierEnabledAndPersist:NO forType:@"WiFi"] &&
              [manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"], "toggle ABA successors both commit");
        latest = BatchSnapshot();
    };
    CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && [latest isEqual:BatchSnapshot()] &&
          notices + 3 == gBatchNotifications && writes + 2 == gToggleSecurityWrites && !manager.identifierToggleOperations.count,
          "matching ABA values never restore superseded toggle ownership or permit stale secondary publication");

    manager = ToggleReentryFixture();
    gDuringRequiredNotification = ^{ inner = [manager setIdentifierEnabledAndPersist:YES forType:@"Battery"]; };
    CHECK([manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && inner &&
          [manager.settings[@"Battery"] boolValue] && [PXReadSecuritySetting(@"wifiSpoofEnabled") boolValue] &&
          [PXReadSecuritySetting(@"batterySpoofEnabled") boolValue] && !manager.identifierToggleOperations.count,
          "different identifier reentry preserves both successful operations");

    manager = ToggleReentryFixture(); notices = gBatchNotifications;
    gToggleMissingValue = @"IDFA";
    gDuringToggleGeneration = ^{
        inner = [manager setIdentifierEnabledAndPersist:NO forType:@"IDFA"]; latest = BatchSnapshot();
    };
    CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"IDFA"] && inner &&
          [latest isEqual:BatchSnapshot()] && notices + 1 == gBatchNotifications && ![manager.settings[@"IDFA"] boolValue],
          "provider reentry supersedes older toggle before its settings commit");

    for (NSUInteger boundary = 0; boundary < 2; boundary++) {
        manager = ToggleReentryFixture(); notices = gBatchNotifications; writes = gToggleSecurityWrites; topics = gToggleSecondaryNotices;
        BOOL requested = boundary == 1;
        if (!requested) gToggleSecurityFailures = 1;
        gDuringToggleSecurityWrite = ^{
            inner = [manager setIdentifierEnabledAndPersist:!requested forType:@"WiFi"];
            manager.error = [NSError errorWithDomain:@"fixture.newer" code:995 userInfo:nil]; latest = BatchSnapshot();
        };
        CHECK(![manager setIdentifierEnabledAndPersist:requested forType:@"WiFi"] && inner &&
              [latest isEqual:BatchSnapshot()] && manager.error.code == 995 &&
              [manager.settings[@"WiFi"] boolValue] == !requested &&
              [PXReadSecuritySetting(@"wifiSpoofEnabled") boolValue] == !requested &&
              writes + 2 == gToggleSecurityWrites && topics + 1 == gToggleSecondaryNotices && notices + 2 == gBatchNotifications,
              "secondary return reentry suppresses older failure rollback or obsolete success notification");
    }

    // Arrange the successor after recovery starts, at either primary rollback
    // notification or the secondary rollback writer's post-commit callback.
    for (NSUInteger boundary = 0; boundary < 2; boundary++) {
        manager = ToggleReentryFixture(); writes = gToggleSecurityWrites; topics = gToggleSecondaryNotices;
        gToggleSecurityFailures = 1;
        void (^newer)(void) = ^{
            inner = [manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"];
            manager.error = [NSError errorWithDomain:@"fixture.newer" code:995 userInfo:nil];
            [manager seedPersistenceCaches]; latest = BatchSnapshot(); cache = [manager persistenceCaches];
        };
        gDuringToggleSecurityWrite = ^{
            if (boundary == 0) gDuringRequiredNotification = newer;
            else gDuringToggleSecurityPublication = newer;
        };
        CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && inner &&
              [latest isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && manager.error.code == 995 &&
              [manager.settings[@"WiFi"] boolValue] && [PXReadSecuritySetting(@"wifiSpoofEnabled") boolValue] &&
              writes + 2 == gToggleSecurityWrites && topics + 1 == gToggleSecondaryNotices &&
              !manager.identifierToggleOperations.count,
              "successor during rollback keeps newer sources caches error and skips remaining stale effects");
    }

    manager = ToggleReentryFixture(); writes = gToggleSecurityWrites; topics = gToggleSecondaryNotices;
    gDuringToggleSecondaryNotification = ^{
        inner = [manager setIdentifierEnabledAndPersist:NO forType:@"WiFi"]; latest = BatchSnapshot();
    };
    CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && inner && [latest isEqual:BatchSnapshot()] &&
          writes + 2 == gToggleSecurityWrites && topics + 2 == gToggleSecondaryNotices && !manager.identifierToggleOperations.count,
          "secondary notification successor prevents older verification rollback");

    manager = ToggleReentryFixture(); gToggleMissingValue = @"IDFA";
    NSDictionary *before = BatchSnapshot(); BOOL threw = NO;
    gDuringToggleGeneration = ^{ [NSException raise:@"fixture.toggle.reentry" format:@"provider exception"]; };
    @try { [manager setIdentifierEnabledAndPersist:YES forType:@"IDFA"]; }
    @catch (NSException *exception) { (void)exception; threw = YES; }
    CHECK(threw && !manager.identifierToggleOperations.count && [before isEqual:BatchSnapshot()] &&
          [manager setIdentifierEnabledAndPersist:NO forType:@"IDFA"],
          "throwing provider releases toggle token without changing legacy exception policy");

    manager = ToggleReentryFixture(); threw = NO;
    gDuringRequiredNotification = ^{ [NSException raise:@"fixture.toggle.reentry" format:@"observer exception"]; };
    @try { [manager setIdentifierEnabled:YES forType:@"WiFi"]; }
    @catch (NSException *exception) { (void)exception; threw = YES; }
    CHECK(threw && !manager.identifierToggleOperations.count && [manager setIdentifierEnabledAndPersist:NO forType:@"WiFi"],
          "throwing void setter observer releases toggle token and preserves later operations");

    id oldOperation = [manager beginIdentifierToggleForType:@"WiFi"];
    id newOperation = [manager beginIdentifierToggleForType:@"WiFi"];
    [manager finishIdentifierToggle:oldOperation forType:@"WiFi"];
    CHECK([manager validateIdentifierToggle:newOperation forType:@"WiFi" error:NULL] &&
          ![manager validateIdentifierToggle:oldOperation forType:@"WiFi" error:NULL], "stale toggle cleanup cannot revoke newer owner token");
    [manager finishIdentifierToggle:newOperation forType:@"WiFi"];
    CHECK(!manager.identifierToggleOperations.count, "toggle token registry removes completed keys");
    __weak PXDeviceGroupFixture *weakOwner = nil; id retainedToken = nil;
    @autoreleasepool {
        PXDeviceGroupFixture *owner = [PXDeviceGroupFixture new]; weakOwner = owner;
        retainedToken = [owner beginIdentifierToggleForType:@"WiFi"];
    }
    CHECK(!weakOwner && retainedToken, "bare toggle token never retains its manager owner");
}

static void TestToggleFailedPrimaryOwnership(void) {
    for (NSString *type in @[@"IDFA", @"WiFi", @"Battery", @"DeviceTheme"]) {
        for (NSUInteger cut = 1; cut <= 2; cut++) {
            PXDeviceGroupFixture *manager = ToggleReentryFixture();
            [manager seedPersistenceCaches];
            NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches];
            NSUInteger attempts = gStandaloneSourceAttempts, writes = gToggleSecurityWrites;
            NSUInteger notices = gBatchNotifications, topics = gToggleSecondaryNotices;
            __block NSUInteger physicalWrites = 0;
            gStore.testCheckpoint = ^(NSString *stage) {
                if ([stage isEqual:@"source-written"] && ++physicalWrites == cut)
                    [NSException raise:@"fixture.toggle.primary" format:@"one shot primary source fault"];
            };
            BOOL success = [manager setIdentifierEnabledAndPersist:YES forType:type];
            gStore.testCheckpoint = nil;
            CHECK(!success && manager.error.code == 4006 && ![manager.settings[type] boolValue] &&
                  physicalWrites == cut && attempts + 1 == gStandaloneSourceAttempts &&
                  [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] &&
                  writes == gToggleSecurityWrites && notices == gBatchNotifications && topics == gToggleSecondaryNotices &&
                  !manager.identifierToggleOperations.count,
                  "failed primary uses one source attempt without compensation security cache or notification effects");
        }
    }
    for (NSUInteger cut = 1; cut <= 2; cut++) {
        PXDeviceGroupFixture *manager = ToggleReentryFixture();
        CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx removeDictionaryAtPath:PXTLinkIOSSettingsPath() error:error] &&
                   [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
        } error:NULL], "missing primary settings and scope fixture seeded");
        [manager seedPersistenceCaches];
        NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches];
        NSUInteger attempts = gStandaloneSourceAttempts, writes = gToggleSecurityWrites, notices = gBatchNotifications;
        __block NSUInteger physicalWrites = 0;
        gStore.testCheckpoint = ^(NSString *stage) {
            if ([stage isEqual:@"source-written"] && ++physicalWrites == cut)
                [NSException raise:@"fixture.toggle.primary" format:@"missing source write fault"];
        };
        BOOL success = [manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"];
        gStore.testCheckpoint = nil;
        CHECK(!success && manager.error.code == 4006 && attempts + 1 == gStandaloneSourceAttempts &&
              [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] &&
              ![NSFileManager.defaultManager fileExistsAtPath:PXTLinkIOSSettingsPath()] &&
              ![NSFileManager.defaultManager fileExistsAtPath:PXGlobalScopePath()] &&
              writes == gToggleSecurityWrites && notices == gBatchNotifications,
              "failed primary preserves exact missing sources instead of creating rollback settings or scope");
    }
    for (NSUInteger kind = 0; kind < 2; kind++) {
        PXDeviceGroupFixture *manager = ToggleReentryFixture();
        PXDeviceGroupFixture *competitor = [PXDeviceGroupFixture new];
        competitor.settings = [manager.settings mutableCopy];
        competitor.scopedApps = [@{ @"newer.scope": @{ @"enabled": @YES, @"name": @"newer writer" } } mutableCopy];
        [manager seedPersistenceCaches]; NSDictionary *cache = [manager persistenceCaches];
        __block BOOL faulted = NO, competitorSuccess = NO;
        __block NSDictionary *latest = nil;
        __block NSUInteger latestAttempts = 0, latestWrites = 0, latestNotices = 0, latestTopics = 0;
        gStore.testCheckpoint = ^(NSString *stage) {
            if (!faulted && [stage isEqual:@"source-written"]) {
                faulted = YES; [NSException raise:@"fixture.toggle.primary" format:@"primary fault before competing owner"];
            }
        };
        gAfterFailedStandaloneWrite = ^{
            CHECK(BatchSnapshot() != nil, "primary failure scheduling fixture runs after gate release");
            if (kind == 0) competitorSuccess = [competitor setIdentifierEnabledAndPersist:YES forType:@"WiFi"];
            else competitorSuccess = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
                NSMutableDictionary *settings = [[tx dictionaryAtPath:PXTLinkIOSSettingsPath() error:error] mutableCopy];
                if (!settings) return NO;
                NSMutableDictionary *flags = [settings[@"EnabledIdentifiers"] mutableCopy];
                flags[@"WiFi"] = @YES; flags[@"IDFA"] = @YES; settings[@"EnabledIdentifiers"] = flags;
                NSMutableDictionary *security = [[tx dictionaryAtPath:PXSecuritySettingsPath() error:error] mutableCopy];
                if (!security) return NO;
                security[@"wifiSpoofEnabled"] = @YES;
                return [tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error] &&
                       [tx setDictionary:@{ @"ScopedApps": competitor.scopedApps } atPath:PXGlobalScopePath() error:error] &&
                       [tx setDictionary:security atPath:PXSecuritySettingsPath() error:error];
            } error:NULL];
            latest = BatchSnapshot(); latestAttempts = gStandaloneSourceAttempts; latestWrites = gToggleSecurityWrites;
            latestNotices = gBatchNotifications; latestTopics = gToggleSecondaryNotices;
        };
        BOOL success = [manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"];
        gStore.testCheckpoint = nil;
        CHECK(faulted && competitorSuccess && !success && manager.error.code == 4006 && latest &&
              [latest isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] &&
              latestAttempts == gStandaloneSourceAttempts && latestWrites == gToggleSecurityWrites &&
              latestNotices == gBatchNotifications && latestTopics == gToggleSecondaryNotices &&
              !manager.identifierToggleOperations.count && ![manager.settings[@"WiFi"] boolValue],
              "uncommitted primary failure never overwrites a later manager or direct writer commit");
    }
    // The separate acknowledgement is true even if a later secondary write fails.
    // The verified wrapper must retain its existing compensation policy for that case.
    PXDeviceGroupFixture *manager = ToggleReentryFixture();
    id operation = [manager beginIdentifierToggleForType:@"WiFi"];
    BOOL primaryCommitted = NO; NSError *failure = nil;
    gToggleSecurityFailures = 1;
    BOOL success = [manager applyIdentifierEnabled:YES forType:@"WiFi" operation:operation primaryCommitted:&primaryCommitted sourceCommitIdentifier:NULL beforeImage:NULL error:&failure];
    [manager finishIdentifierToggle:operation forType:@"WiFi"];
    CHECK(!success && primaryCommitted && failure.code == 71 && [manager.settings[@"WiFi"] boolValue],
          "primary acknowledgement survives a later secondary failure independently of whole apply result");
    primaryCommitted = YES; failure = nil; NSDictionary *before = BatchSnapshot();
    CHECK(![manager applyIdentifierEnabled:NO forType:@"WiFi" operation:[NSObject new] primaryCommitted:&primaryCommitted sourceCommitIdentifier:NULL beforeImage:NULL error:&failure] &&
          !primaryCommitted && failure.code == 6035 && [before isEqual:BatchSnapshot()],
          "primary acknowledgement resets before rejected owner admission");
}

static void TestConditionalToggleRollback(void) {
    for (NSUInteger kind = 0; kind < 3; kind++) {
        PXDeviceGroupFixture *manager = ToggleReentryFixture(), *other = [PXDeviceGroupFixture new];
        other.settings = [manager.settings mutableCopy];
        other.scopedApps = [@{ @"newer.scope": @{ @"enabled": @YES } } mutableCopy];
        __block NSDictionary *latest = nil, *cache = nil; __block NSUInteger notices = 0, topics = 0;
        NSUInteger publications = gToggleSecurityPublications;
        gDuringRequiredNotification = ^{
            if (kind == 0) {
                CHECK([other setIdentifierEnabledAndPersist:YES forType:@"WiFi"], "foreign toggle after primary commits");
            } else if (kind == 1) {
                CHECK([other setIdentifierEnabledAndPersist:NO forType:@"WiFi"] &&
                      [other setIdentifierEnabledAndPersist:YES forType:@"WiFi"], "foreign toggle ABA commits");
                gToggleSecurityFailures = 1;
            } else {
                CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
                NSMutableDictionary *settings = [[tx dictionaryAtPath:PXTLinkIOSSettingsPath() error:error] mutableCopy];
                NSMutableDictionary *flags = [settings[@"EnabledIdentifiers"] mutableCopy]; flags[@"WiFi"] = @{};
                settings[@"EnabledIdentifiers"] = flags;
                return [tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error];
                } error:NULL], "foreign malformed toggle field committed for defensive readback");
            }
            latest = BatchSnapshot(); [manager seedPersistenceCaches]; cache = [manager persistenceCaches];
            notices = gBatchNotifications; topics = gToggleSecondaryNotices;
        };
        CHECK(![manager setIdentifierEnabledAndPersist:kind != 0 forType:@"WiFi"] && [latest isEqual:BatchSnapshot()] &&
              [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications && topics == gToggleSecondaryNotices &&
              publications == gToggleSecurityPublications && !manager.identifierToggleOperations.count,
              "conditional rollback preserves foreign primary ABA and malformed-field successors without stale effects");
        if (kind < 2) CHECK([manager.settings[@"WiFi"] boolValue], "conflicted rollback refreshes requested memory flag from authoritative source");
    }
    PXDeviceGroupFixture *manager = ToggleReentryFixture(), *other = [PXDeviceGroupFixture new];
    other.settings = [manager.settings mutableCopy];
    __block NSDictionary *latest = nil, *cache = nil; __block NSUInteger notices = 0, topics = 0;
    gDuringToggleSecurityWrite = ^{
        CHECK([other setIdentifierEnabledAndPersist:NO forType:@"WiFi"], "foreign successor after secondary commit");
        latest = BatchSnapshot(); [manager seedPersistenceCaches]; cache = [manager persistenceCaches];
        notices = gBatchNotifications; topics = gToggleSecondaryNotices;
    };
    CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && [latest isEqual:BatchSnapshot()] &&
          [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications && topics + 1 == gToggleSecondaryNotices &&
          ![manager.settings[@"WiFi"] boolValue], "secondary rollback authority preserves foreign successor after legacy forward notification");

    for (NSUInteger cut = 1; cut <= 2; cut++) {
        manager = ToggleReentryFixture(); gToggleSecurityFailures = 1;
        NSUInteger publications = gToggleSecurityPublications; __block NSUInteger writes = 0;
        gDuringToggleSecurityWrite = ^{
            latest = BatchSnapshot(); [manager seedPersistenceCaches]; cache = [manager persistenceCaches];
            notices = gBatchNotifications; topics = gToggleSecondaryNotices;
            gStore.testCheckpoint = ^(NSString *stage) {
                if ([stage isEqual:@"source-written"] && ++writes == cut)
                    [NSException raise:@"fixture.rollback" format:@"atomic compensation fault"];
            };
        };
        BOOL success = [manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"];
        gStore.testCheckpoint = nil;
        CHECK(!success && manager.error.code == 71 && writes == cut && [latest isEqual:BatchSnapshot()] &&
              [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications && topics == gToggleSecondaryNotices &&
              publications == gToggleSecurityPublications && [manager.settings[@"WiFi"] boolValue],
              "conditional rollback physical fault restores complete forward tuple marker caches and notifications");
    }
    manager = ToggleReentryFixture(); other = [PXDeviceGroupFixture new]; other.settings = [manager.settings mutableCopy];
    gToggleSecurityFailures = 1; NSUInteger publications = gToggleSecurityPublications;
    gDuringToggleSecurityWrite = ^{
        gDuringRequiredNotification = ^{
            CHECK([other setIdentifierEnabledAndPersist:YES forType:@"WiFi"], "foreign successor during rollback notification commits");
            latest = BatchSnapshot(); notices = gBatchNotifications; topics = gToggleSecondaryNotices;
        };
    };
    CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && [latest isEqual:BatchSnapshot()] &&
          notices == gBatchNotifications && topics == gToggleSecondaryNotices && publications == gToggleSecurityPublications,
          "rollback notification successor suppresses obsolete security mirror and topic");

    manager = ToggleReentryFixture(); manager.settings[@"StorageSystem"] = @NO; [manager saveSettings];
    id operation = [manager beginIdentifierToggleForType:@"StorageSystem"];
    NSString *identifier = nil; BOOL committed = NO; NSError *failure = nil; NSDictionary *beforeImage = nil;
    CHECK([manager applyIdentifierEnabled:YES forType:@"StorageSystem" operation:operation primaryCommitted:&committed sourceCommitIdentifier:&identifier beforeImage:&beforeImage error:&failure] && committed && identifier,
          "storage conditional rollback owns exact primary receipt");
    NSData *scope = [NSData dataWithContentsOfFile:PXGlobalScopePath()];
    [manager rollbackIdentifier:@"StorageSystem" previous:NO beforeImage:beforeImage secondaryKey:nil notificationName:NULL operation:operation sourceCommitIdentifier:identifier];
    [manager finishIdentifierToggle:operation forType:@"StorageSystem"];
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()];
    CHECK(![settings[@"EnabledIdentifiers"][@"StorageSystem"] boolValue] && ![settings[@"StorageSystemEnabled"] boolValue] &&
          [scope isEqual:[NSData dataWithContentsOfFile:PXGlobalScopePath()]], "conditional rollback keeps storage alias atomic and never rewrites scope");
}

static void TestTogglePostCommitAcknowledgement(void) {
    for (NSString *phase in @[@"commit-written", @"journal-cleanup", @"transaction-recovery"]) {
        PXDeviceGroupFixture *manager = ToggleReentryFixture(); manager.error = nil;
        NSUInteger notices = gBatchNotifications, topics = gToggleSecondaryNotices, writes = gToggleSecurityWrites;
        NSUInteger publications = gToggleSecurityPublications; __block NSUInteger faults = 0, commits = 0;
        gStore.testCheckpoint = ^(NSString *stage) {
            if ([stage isEqual:@"commit-written"]) commits++;
            if ([stage isEqual:phase]) { faults++; [NSException raise:@"fixture.toggle.ack" format:@"post marker failure"]; }
        };
        BOOL success = [manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"];
        gStore.testCheckpoint = nil;
        CHECK(success && !manager.error && commits == 2 && faults == 2 && notices + 1 == gBatchNotifications &&
              topics + 1 == gToggleSecondaryNotices && writes + 1 == gToggleSecurityWrites && publications == gToggleSecurityPublications &&
              [manager.settings[@"WiFi"] boolValue] && [PXReadSecuritySetting(@"wifiSpoofEnabled") boolValue] &&
              !manager.identifierToggleOperations.count,
              "verified toggle acknowledges both committed writes without spurious compensation after housekeeping exceptions");
        manager = ToggleReentryFixture(); gToggleSecurityFailures = 1;
        notices = gBatchNotifications; topics = gToggleSecondaryNotices; publications = gToggleSecurityPublications;
        __block BOOL recovering = NO; faults = 0;
        gDuringToggleSecurityWrite = ^{ recovering = YES; };
        gStore.testCheckpoint = ^(NSString *stage) {
            if (recovering && [stage isEqual:phase]) { faults++; [NSException raise:@"fixture.toggle.ack" format:@"committed compensation cleanup failed"]; }
        };
        success = [manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"];
        gStore.testCheckpoint = nil;
        NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()];
        CHECK(!success && manager.error.code == 71 && faults == 1 &&
              ![manager.settings[@"WiFi"] boolValue] && ![settings[@"EnabledIdentifiers"][@"WiFi"] boolValue] &&
              ![PXReadSecuritySetting(@"wifiSpoofEnabled") boolValue] && notices + 2 == gBatchNotifications &&
              topics + 1 == gToggleSecondaryNotices && publications + 1 == gToggleSecurityPublications && !manager.identifierToggleOperations.count,
              "acknowledged compensation publishes restored tuple while retaining original forward failure");
    }
}

static void TestToggleAuthoritativeBeforeImages(void) {
    NSArray *cases = @[
        @{ @"primary": @YES, @"secondary": @NO, @"memory": @NO, @"request": @YES },
        @{ @"primary": @NO, @"secondary": @YES, @"memory": @YES, @"request": @NO },
        @{ @"primary": @"YES", @"secondary": @"0", @"memory": @NO, @"request": @YES },
        @{ @"memory": @YES, @"request": @YES }
    ];
    for (NSDictionary *test in cases) {
        PXDeviceGroupFixture *manager = ToggleReentryFixture();
        CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            NSMutableDictionary *settings = [[tx dictionaryAtPath:PXTLinkIOSSettingsPath() error:error] mutableCopy];
            NSMutableDictionary *flags = [settings[@"EnabledIdentifiers"] mutableCopy];
            if (test[@"primary"]) flags[@"WiFi"] = test[@"primary"]; else [flags removeObjectForKey:@"WiFi"];
            settings[@"EnabledIdentifiers"] = flags;
            if (![tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error]) return NO;
            NSMutableDictionary *security = [[tx dictionaryAtPath:PXSecuritySettingsPath() error:error] mutableCopy];
            if (test[@"secondary"]) security[@"wifiSpoofEnabled"] = test[@"secondary"]; else [security removeObjectForKey:@"wifiSpoofEnabled"];
            return [tx setDictionary:security atPath:PXSecuritySettingsPath() error:error];
        } error:NULL], "authoritative toggle before-image fixture seeded");
        manager.settings[@"WiFi"] = test[@"memory"];
        gToggleSecurityFailures = 1; NSUInteger publications = gToggleSecurityPublications;
        __block NSData *scope = nil;
        gDuringToggleSecurityWrite = ^{ scope = [NSData dataWithContentsOfFile:PXGlobalScopePath()]; };
        BOOL success = [manager setIdentifierEnabledAndPersist:[test[@"request"] boolValue] forType:@"WiFi"];
        NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()];
        id primary = settings[@"EnabledIdentifiers"][@"WiFi"], secondary = PXReadSecuritySetting(@"wifiSpoofEnabled");
        CHECK(!success && manager.error.code == 71 && (test[@"primary"] ? [primary isEqual:test[@"primary"]] : primary == nil) &&
              (test[@"secondary"] ? [secondary isEqual:test[@"secondary"]] : secondary == nil) &&
              (test[@"primary"] ? [manager.settings[@"WiFi"] boolValue] == [test[@"primary"] boolValue] : manager.settings[@"WiFi"] == nil) &&
              [scope isEqual:[NSData dataWithContentsOfFile:PXGlobalScopePath()]] && publications + 1 == gToggleSecurityPublications &&
              gLastToggleUpdateMirrors == (test[@"secondary"] != nil) &&
              (test[@"secondary"] ? [gLastTogglePublicationValue isEqual:test[@"secondary"]] : gLastTogglePublicationValue == nil),
              "compensation restores source scalar types and absence independently of stale memory or divergent secondary");
    }
    // A transient verification read failure after successful secondary commit
    // exercises restoration/removal of the forward mirror and newly created file.
    PXDeviceGroupFixture *manager = nil;
    for (NSUInteger filePresent = 0; filePresent < 2; filePresent++) {
        manager = ToggleReentryFixture();
        CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return filePresent ? [tx setDictionary:@{} atPath:PXSecuritySettingsPath() error:error] :
                                 [tx removeDictionaryAtPath:PXSecuritySettingsPath() error:error];
        } error:NULL], "before-image security namespace presence fixture seeded");
        gDuringToggleSecurityWrite = ^{ gFailNextToggleVerificationCapture = YES; };
        NSUInteger publications = gToggleSecurityPublications;
        CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && manager.error.code == 6033 &&
              [NSFileManager.defaultManager fileExistsAtPath:PXSecuritySettingsPath()] == (filePresent != 0) &&
              !PXReadSecuritySetting(@"wifiSpoofEnabled") && publications + 1 == gToggleSecurityPublications &&
              gLastToggleUpdateMirrors && !gLastTogglePublicationValue && ![manager.settings[@"WiFi"] boolValue],
              "successful secondary followed by failed readback restores source file presence and removes introduced key and mirror");
    }

    NSArray *values = @[NSNull.null, @"YES", @NO];
    for (id primary in values) for (id alias in values) {
        manager = ToggleReentryFixture(); manager.settings[@"StorageSystem"] = @YES;
        CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            NSMutableDictionary *settings = [[tx dictionaryAtPath:PXTLinkIOSSettingsPath() error:error] mutableCopy];
            NSMutableDictionary *flags = [settings[@"EnabledIdentifiers"] mutableCopy];
            if (primary != NSNull.null) flags[@"StorageSystem"] = primary; else [flags removeObjectForKey:@"StorageSystem"];
            settings[@"EnabledIdentifiers"] = flags;
            if (alias != NSNull.null) settings[@"StorageSystemEnabled"] = alias; else [settings removeObjectForKey:@"StorageSystemEnabled"];
            return [tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error];
        } error:NULL], "independent storage before-image fixture seeded");
        id operation = [manager beginIdentifierToggleForType:@"StorageSystem"];
        NSString *identifier = nil; NSDictionary *image = nil; BOOL committed = NO; NSError *failure = nil;
        CHECK([manager applyIdentifierEnabled:NO forType:@"StorageSystem" operation:operation primaryCommitted:&committed sourceCommitIdentifier:&identifier beforeImage:&image error:&failure] && committed,
              "storage before-image owner commits candidate");
        [manager rollbackIdentifier:@"StorageSystem" previous:YES beforeImage:image secondaryKey:nil notificationName:NULL operation:operation sourceCommitIdentifier:identifier];
        [manager finishIdentifierToggle:operation forType:@"StorageSystem"];
        NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()];
        id stored = settings[@"EnabledIdentifiers"][@"StorageSystem"], storedAlias = settings[@"StorageSystemEnabled"];
        CHECK((primary == NSNull.null ? !stored : [stored isEqual:primary]) &&
              (alias == NSNull.null ? !storedAlias : [storedAlias isEqual:alias]),
              "storage compensation restores independent alias value type and presence without forcing equality");
    }
    for (NSUInteger bad = 0; bad < 3; bad++) {
        manager = ToggleReentryFixture();
        CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            if (bad == 2) return [tx setDictionary:@{ @"wifiSpoofEnabled": NSData.data } atPath:PXSecuritySettingsPath() error:error];
            NSMutableDictionary *settings = [[tx dictionaryAtPath:PXTLinkIOSSettingsPath() error:error] mutableCopy];
            if (bad == 0) settings[@"EnabledIdentifiers"] = @[@"invalid"];
            else { NSMutableDictionary *flags = [settings[@"EnabledIdentifiers"] mutableCopy]; flags[@"WiFi"] = @{}; settings[@"EnabledIdentifiers"] = flags; }
            return [tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error];
        } error:NULL], "malformed before-image fixture seeded without corrupting plist root");
        [manager seedPersistenceCaches]; NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches];
        NSUInteger notices = gBatchNotifications, writes = gToggleSecurityWrites;
        CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && manager.error.code == 4006 &&
              [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications && writes == gToggleSecurityWrites,
              "malformed canonical before-image rejects before primary staging or publication");
    }
    // Repair the intentionally malformed security scalar for following suites.
    CHECK(PXWriteSecurityBool(@"wifiSpoofEnabled", NO, NULL), "before-image corruption fixture teardown repairs owned scalar");
    for (id memory in @[NSNull.null, @"YES"]) {
        manager = ToggleReentryFixture();
        if (memory == NSNull.null) [manager.settings removeObjectForKey:@"WiFi"]; else manager.settings[@"WiFi"] = memory;
        __block BOOL faulted = NO;
        gStore.testCheckpoint = ^(NSString *stage) {
            if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.image" format:@"memory undo primary failed"]; }
        };
        BOOL success = [manager setIdentifierEnabledAndPersist:NO forType:@"WiFi"];
        gStore.testCheckpoint = nil;
        CHECK(!success && faulted && (memory == NSNull.null ? manager.settings[@"WiFi"] == nil : [manager.settings[@"WiFi"] isEqual:memory]),
              "unacknowledged primary restores exact memory scalar or missing key without materializing false");
    }
    manager = ToggleReentryFixture(); gToggleMissingValue = @"IDFA";
    gDuringToggleGeneration = ^{
        CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            NSMutableDictionary *settings = [[tx dictionaryAtPath:PXTLinkIOSSettingsPath() error:error] mutableCopy];
            NSMutableDictionary *flags = [settings[@"EnabledIdentifiers"] mutableCopy]; flags[@"IDFA"] = @"YES";
            settings[@"EnabledIdentifiers"] = flags;
            return [tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error];
        } error:NULL], "provider commits fresh canonical flag before primary admission");
    };
    id operation = [manager beginIdentifierToggleForType:@"IDFA"];
    NSString *identifier = nil; NSDictionary *image = nil; BOOL committed = NO; NSError *failure = nil;
    CHECK([manager applyIdentifierEnabled:YES forType:@"IDFA" operation:operation primaryCommitted:&committed sourceCommitIdentifier:&identifier beforeImage:&image error:&failure] &&
          committed && [image[@"primary"][@"value"] isEqual:@"YES"], "before-image captures source after providers at primary admission");
    [manager seedPersistenceCaches]; NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; NSUInteger notices = gBatchNotifications;
    [manager rollbackIdentifier:@"IDFA" previous:NO beforeImage:nil secondaryKey:nil notificationName:NULL operation:operation sourceCommitIdentifier:identifier];
    CHECK([before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
          "missing before-image fails closed without using stale memory fallback for source writes");
    [manager rollbackIdentifier:@"IDFA" previous:NO beforeImage:image secondaryKey:nil notificationName:NULL operation:operation sourceCommitIdentifier:identifier];
    [manager finishIdentifierToggle:operation forType:@"IDFA"];
    CHECK([[NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()][@"EnabledIdentifiers"][@"IDFA"] isEqual:@"YES"],
          "fresh provider before-image survives later compensation independently of caller previous memory");
}

static BOOL SeedVerificationPair(BOOL primary, BOOL secondary) {
    return [gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        NSMutableDictionary *settings = [[tx dictionaryAtPath:PXTLinkIOSSettingsPath() error:error] mutableCopy];
        if (!settings) return NO;
        NSMutableDictionary *flags = [settings[@"EnabledIdentifiers"] mutableCopy]; flags[@"WiFi"] = @(primary);
        settings[@"EnabledIdentifiers"] = flags;
        NSMutableDictionary *security = [[tx dictionaryAtPath:PXSecuritySettingsPath() error:error] mutableCopy];
        if (!security) return NO; security[@"wifiSpoofEnabled"] = @(secondary);
        return [tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error] &&
               [tx setDictionary:security atPath:PXSecuritySettingsPath() error:error];
    } error:NULL];
}
static void TestCoherentToggleVerification(void) {
    PXDeviceGroupFixture *manager = ToggleReentryFixture();
    CHECK(SeedVerificationPair(YES, NO), "mixed verification baseline seeded");
    // Demonstrate the old two-read failure without relying on thread scheduling.
    gDuringVerificationRead = ^(NSString *path) {
        if ([path isEqual:PXTLinkIOSSettingsPath()]) {
            gDuringVerificationRead = nil;
            CHECK(SeedVerificationPair(NO, YES), "writer interleaves legacy primary and secondary reads");
        }
    };
    NSDictionary *oldPrimary = PXFixtureReadVerificationDictionary(PXTLinkIOSSettingsPath(), NULL);
    NSDictionary *newSecondary = PXFixtureReadVerificationDictionary(PXSecuritySettingsPath(), NULL);
    CHECK([oldPrimary[@"EnabledIdentifiers"][@"WiFi"] boolValue] && [newSecondary[@"wifiSpoofEnabled"] boolValue] &&
          ![[NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()][@"EnabledIdentifiers"][@"WiFi"] boolValue],
          "independent legacy reads can falsely accept a mixed primary and secondary pair");
    CHECK(SeedVerificationPair(YES, NO), "coherent verification baseline restored");
    NSDictionary *before = BatchSnapshot(); __block NSUInteger reads = 0, rejections = 0;
    gDuringVerificationRead = ^(NSString *path) {
        (void)path; reads++;
        if (!SeedVerificationPair(NO, YES)) rejections++;
    };
    NSError *failure = nil;
    NSDictionary *view = [manager captureIdentifierVerification:@"WiFi" enabled:YES secondaryKey:@"wifiSpoofEnabled" error:&failure];
    gDuringVerificationRead = nil;
    CHECK(view && !failure && reads == 2 && rejections == 2 && [view[@"primarySuccess"] boolValue] &&
          ![view[@"secondarySuccess"] boolValue] && [view[@"sourceCommitID"] isEqual:before[@"sourceCommitID"]] &&
          [before isEqual:BatchSnapshot()], "paired verification holds capture through both reads and cannot mix source versions");
    CHECK(SeedVerificationPair(NO, YES), "writer proceeds after verification capture releases gate");
    view = [manager captureIdentifierVerification:@"WiFi" enabled:YES secondaryKey:@"wifiSpoofEnabled" error:&failure];
    CHECK(view && ![view[@"primarySuccess"] boolValue] && [view[@"secondarySuccess"] boolValue],
          "next verification observes the complete newer pair");
    CHECK(SeedVerificationPair(YES, YES), "unrelated verification metadata baseline seeded");
    CHECK(SetSource(PXTLinkIOSSettingsPath(), @"UnrelatedVerificationMetadata", @YES), "unrelated verification metadata commit succeeds");
    view = [manager captureIdentifierVerification:@"WiFi" enabled:YES secondaryKey:@"wifiSpoofEnabled" error:&failure];
    CHECK(view && [view[@"primarySuccess"] boolValue] && [view[@"secondarySuccess"] boolValue],
          "matching verification accepts newer unrelated metadata without requiring the old receipt");
    // A missing canonical key cannot be confirmed by a compatibility read/fallback.
    CHECK([gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx setDictionary:@{} atPath:PXSecuritySettingsPath() error:error];
    } error:NULL], "missing verification security key seeded");
    view = [manager captureIdentifierVerification:@"WiFi" enabled:YES secondaryKey:@"wifiSpoofEnabled" error:&failure];
    CHECK(view && ![view[@"secondarySuccess"] boolValue], "verification never substitutes defaults for a missing canonical secondary key");
    NSUInteger sourceReads = gVerificationSourceReads;
    view = [manager captureIdentifierVerification:@"WiFi" enabled:YES secondaryKey:nil error:&failure];
    CHECK(view && [view[@"primarySuccess"] boolValue] && [view[@"secondarySuccess"] boolValue] &&
          sourceReads + 1 == gVerificationSourceReads, "primary-only verification does not read security source");
    view = [manager captureIdentifierVerification:@"WiFi" enabled:NO secondaryKey:@"wifiSpoofEnabled" error:&failure];
    CHECK(view && ![view[@"secondarySuccess"] boolValue], "missing secondary cannot verify a requested false value");
    CHECK(SetSource(PXTLinkIOSSettingsPath(), @"EnabledIdentifiers", @{}), "missing primary verification fixture seeded");
    view = [manager captureIdentifierVerification:@"WiFi" enabled:NO secondaryKey:nil error:&failure];
    CHECK(view && ![view[@"primarySuccess"] boolValue], "missing primary cannot verify a requested false value");
    CHECK(SetSource(PXTLinkIOSSettingsPath(), @"EnabledIdentifiers", @"malformed"), "malformed verification container seeded");
    @try {
        CHECK(![manager captureIdentifierVerification:@"WiFi" enabled:NO secondaryKey:nil error:&failure] && failure.code == 6038,
              "malformed verification container fails with a typed error");
    } @finally { CHECK(SetSource(PXTLinkIOSSettingsPath(), @"EnabledIdentifiers", @{}), "verification container teardown restores dictionary schema"); }
    manager = ToggleReentryFixture(); gToggleSecurityFailures = 1;
    NSUInteger captures = gVerificationCaptures;
    CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && manager.error.code == 71 && captures == gVerificationCaptures,
          "known forward failure skips final verification capture and preserves original error");
    manager = ToggleReentryFixture(); captures = gVerificationCaptures;
    gDuringToggleSecurityWrite = ^{ gFailNextToggleVerificationCapture = YES; };
    CHECK(![manager setIdentifierEnabledAndPersist:YES forType:@"WiFi"] && manager.error.code == 6033 && captures + 1 == gVerificationCaptures &&
          ![manager.settings[@"WiFi"] boolValue] && ![PXReadSecuritySetting(@"wifiSpoofEnabled") boolValue],
          "failed coherent capture never acknowledges a write and still uses owned compensation");
}

static BOOL SeedManagerLoading(NSDictionary *settings, NSDictionary *scope) {
    return [gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx setDictionary:settings atPath:PXTLinkIOSSettingsPath() error:error] &&
               [tx setDictionary:scope atPath:PXGlobalScopePath() error:error];
    } error:NULL];
}
static void TestManagerSettingsLoading(void) {
    PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new];
    NSDictionary *settings = @{ @"SettingsInitialized": @"YES", @"EnabledIdentifiers": @{
        @"WiFi": @NO, @"Battery": @NO, @"DeviceTheme": @NO, @"StorageSystem": @NO, @"SystemVersion": @"YES" } };
    NSDictionary *scope = @{ @"ScopedApps": @{ @"fixture.loaded": @{ @"enabled": @"NO", @"name": @"Loaded" } } };
    CHECK(SeedManagerLoading(settings, scope), "manager load canonical baseline seeded");
    NSDictionary *before = BatchSnapshot(); NSUInteger notices = gBatchNotifications;
    [manager loadSettings];
    CHECK(!manager.error && [manager.settings[@"IOSVersion"] boolValue] && ![manager.settings[@"WiFi"] boolValue] &&
          [manager.scopedApps[@"fixture.loaded"][@"enabled"] isEqual:@"NO"] && notices == gBatchNotifications && [before isEqual:BatchSnapshot()],
          "valid manager load preserves scalar compatibility aliases and source bytes without notification");
    manager.scopedApps[@"fixture.loaded"][@"name"] = @"Memory edit";
    CHECK([manager.scopedApps[@"fixture.loaded"] isKindOfClass:NSMutableDictionary.class] &&
          [[[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()] objectForKey:@"ScopedApps"][@"fixture.loaded"][@"name"] isEqual:@"Loaded"],
          "loaded scope records are independently mutable without modifying source data");
    NSArray *invalidSettings = @[
        @{ @"SettingsInitialized": @[], @"EnabledIdentifiers": @{} },
        @{ @"SettingsInitialized": @YES, @"EnabledIdentifiers": @"bad" } ];
    NSArray *invalidScopes = @[
        @{ @"ScopedApps": @[] }, @{ @"ScopedApps": @{ @"fixture.bad": @YES } },
        @{ @"ScopedApps": @{ @"fixture.bad": @{ @"enabled": @[] } } } ];
    for (NSUInteger index = 0; index < invalidSettings.count + invalidScopes.count; index++) {
        NSDictionary *badSettings = index < invalidSettings.count ? invalidSettings[index] : settings;
        NSDictionary *badScope = index < invalidSettings.count ? scope : invalidScopes[index - invalidSettings.count];
        CHECK(SeedManagerLoading(badSettings, badScope), "manager malformed structural fixture seeded");
        manager.error = nil;
        NSMutableDictionary *oldFlags = manager.settings, *oldScope = manager.scopedApps;
        before = BatchSnapshot(); [manager loadSettings];
        CHECK(manager.error.code == 6039 && manager.settings == oldFlags && manager.scopedApps == oldScope &&
              [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
              "malformed load packet preserves both live dictionaries and source bytes");
    }
    NSError *failure = nil;
    CHECK((!PXValidateManagerSettingsSources(@{ @"SettingsInitialized": NSNull.null }, scope, &failure) && failure.code == 6039),
          "null initialization scalar is rejected before boolValue");
    CHECK(SeedManagerLoading(settings, scope), "manager decoder fixtures restore valid source schema");
    for (NSString *path in @[PXTLinkIOSSettingsPath(), PXGlobalScopePath()]) {
        NSData *saved = [NSData dataWithContentsOfFile:path];
        @try {
            CHECK([[@"broken plist" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:path atomically:YES], "manager malformed bytes fixture seeded");
            NSMutableDictionary *oldFlags = manager.settings, *oldScope = manager.scopedApps;
            before = BatchSnapshot(); manager.error = nil; [manager loadSettings];
            CHECK(manager.error && manager.settings == oldFlags && manager.scopedApps == oldScope && [before isEqual:BatchSnapshot()],
                  "malformed manager plist is never converted to an empty successful load");
        } @finally { CHECK([saved writeToFile:path atomically:YES], "manager malformed bytes teardown restores exact source"); }
    }
    // Existing legacy file fallback remains read-only and is selected under capture.
    NSString *legacyPath = Path(gRoot, @"com.hydra.tlinkios.plist");
    NSData *canonical = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
    NSData *legacy = [NSData dataWithContentsOfFile:legacyPath];
    @try {
        CHECK([settings writeToFile:legacyPath atomically:YES] && [NSFileManager.defaultManager removeItemAtPath:PXTLinkIOSSettingsPath() error:NULL],
              "manager legacy fallback fixture seeded");
        before = BatchSnapshot(); manager.error = nil; [manager loadSettings];
        CHECK(!manager.error && [manager.settings[@"IOSVersion"] boolValue] && [before isEqual:BatchSnapshot()],
              "manager legacy fallback loads without canonical repair or marker writes");
    } @finally {
        CHECK([canonical writeToFile:PXTLinkIOSSettingsPath() atomically:YES], "manager legacy teardown restores canonical bytes");
        if (legacy) CHECK([legacy writeToFile:legacyPath atomically:YES], "manager legacy teardown restores previous legacy bytes");
        else CHECK([NSFileManager.defaultManager removeItemAtPath:legacyPath error:NULL], "manager legacy teardown restores absence");
    }
    CHECK(SeedManagerLoading(@{}, @{}), "manager missing legacy fields fixture seeded");
    manager.error = nil; [manager loadSettings];
    CHECK(!manager.error && ![manager.settings[@"IDFA"] boolValue] && !manager.scopedApps.count,
          "missing optional load fields preserve legacy defaults policy");
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx removeDictionaryAtPath:PXTLinkIOSSettingsPath() error:error] && [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
    } error:NULL], "manager absent sources fixture seeded");
    before = BatchSnapshot(); manager.error = nil; [manager loadSettings];
    CHECK(!manager.error && ![manager.settings[@"IDFA"] boolValue] && !manager.scopedApps.count && [before isEqual:BatchSnapshot()] &&
          ![NSFileManager.defaultManager fileExistsAtPath:PXTLinkIOSSettingsPath()] && ![NSFileManager.defaultManager fileExistsAtPath:PXGlobalScopePath()],
          "absent manager sources retain defaults without materializing files");
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    gManagerLoadRole = NO; NSUInteger captures = gVerificationCaptures;
    NSMutableDictionary *oldFlags = manager.settings, *oldScope = manager.scopedApps;
    [manager loadSettings]; gManagerLoadRole = YES;
    CHECK(captures == gVerificationCaptures && manager.settings == oldFlags && manager.scopedApps == oldScope,
          "RootHide injected load still exits before source access");
#endif
}

static PXDeviceGroupFixture *ScopeReplacementFixture(void) {
    PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new];
    manager.scopedApps = [@{ @"fixture.old": [@{ @"enabled": @NO, @"name": @"Old", @"custom": @"keep" } mutableCopy] } mutableCopy];
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx setDictionary:@{ @"ScopedApps": manager.scopedApps } atPath:PXGlobalScopePath() error:error];
    } error:NULL], "scope replacement canonical baseline seeded");
    [manager seedPersistenceCaches]; return manager;
}
static void TestScopeReplacementAcknowledgement(void) {
    for (NSUInteger absent = 0; absent < 2; absent++) {
        PXDeviceGroupFixture *manager = ScopeReplacementFixture();
        if (absent) CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
        } error:NULL], "scope replacement absent source seeded");
        NSMutableDictionary *old = manager.scopedApps;
        NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; NSUInteger notices = gBatchNotifications;
        __block BOOL faulted = NO;
        gStore.testCheckpoint = ^(NSString *stage) {
            if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.scope" format:@"source fault"]; }
        };
        BOOL success = [manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]]; gStore.testCheckpoint = nil;
        CHECK(!success && faulted && manager.error.code == 4006 && manager.scopedApps == old && [before isEqual:BatchSnapshot()] &&
              [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "failed scope replacement preserves prior memory source absence caches and notification");
        CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]] &&
              [manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@"1.2"] &&
              [manager.scopedApps[@"fixture.installed"][@"build"] isEqual:@"12"] && !manager.scopedApps[@"fixture.old"] &&
              [[[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()] objectForKey:@"ScopedApps"] isEqual:manager.scopedApps] &&
              notices + 1 == gBatchNotifications,
              "retry after failed scope replacement performs a real acknowledged source write");
        [manager seedPersistenceCaches]; before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications;
        CHECK(chmod(PXGlobalScopePath().fileSystemRepresentation, 0600) == 0, "scope no-op mode baseline seeded");
        CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]] && [before isEqual:BatchSnapshot()] &&
              [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "canonical scope no-op preserves marker caches and notification count");
        struct stat st = {0}; CHECK(stat(PXGlobalScopePath().fileSystemRepresentation, &st) == 0 && (st.st_mode & 0777) == 0600,
              "canonical scope no-op skips permission repair");
        NSError *failure = nil; __block BOOL inner = YES;
        BOOL outer = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"scope-outer.plist") error:error]) return NO;
            inner = [manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]]; return YES;
        } error:&failure];
        CHECK(!outer && !inner && failure && [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "scope replacement no-op rejects nested acknowledgement and poisons outer staging");
        // Matching manager memory is insufficient after another source owner changes scope.
        CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx setDictionary:@{ @"ScopedApps": @{} } atPath:PXGlobalScopePath() error:error];
        } error:NULL], "scope source drift seeded");
        CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]] && notices + 1 == gBatchNotifications &&
              [[[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()] objectForKey:@"ScopedApps"] isEqual:manager.scopedApps],
              "matching memory cannot bypass replacement of a drifted canonical scope");
        // Conversely source equality is a real no-op even when local memory is stale.
        manager.scopedApps = old; [manager seedPersistenceCaches]; before = BatchSnapshot(); notices = gBatchNotifications;
        CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]] && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications &&
              ![[manager persistenceCaches][@"spoof"] count] && !manager.scopedApps[@"fixture.old"],
              "matching canonical scope adopts fresh memory and clears stale caches without a write");
    }
    PXDeviceGroupFixture *manager = ScopeReplacementFixture();
    NSMutableString *mutableName = [@"Before capture" mutableCopy];
    manager.scopedApps[@"fixture.old"][@"name"] = mutableName;
    __block BOOL mutated = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!mutated && [stage isEqual:@"source-written"]) { mutated = YES; [mutableName setString:@"After capture"]; }
    };
    BOOL detachedSuccess = [manager replaceApplicationScopeWithBundleIDs:@[@"fixture.old"]]; gStore.testCheckpoint = nil;
    CHECK(detachedSuccess && mutated && [manager.scopedApps[@"fixture.old"][@"name"] isEqual:@"Before capture"] &&
          [manager.scopedApps[@"fixture.old"][@"custom"] isEqual:@"keep"] && [manager.scopedApps[@"fixture.old"] isKindOfClass:NSMutableDictionary.class] &&
          [[[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()] objectForKey:@"ScopedApps"] isEqual:manager.scopedApps],
          "scope replacement deep detaches metadata and adopts mutable records after source commit");
    __block BOOL postMarker = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!postMarker && [stage isEqual:@"commit-written"]) { postMarker = YES; [NSException raise:@"fixture.scope" format:@"post-marker cleanup fault"]; }
    };
    BOOL committedSuccess = [manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]]; gStore.testCheckpoint = nil;
    CHECK(committedSuccess && postMarker && manager.scopedApps[@"fixture.installed"] &&
          [[[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()] objectForKey:@"ScopedApps"] isEqual:manager.scopedApps],
          "scope replacement keeps source acknowledgement through post-marker housekeeping failure");
    manager = ScopeReplacementFixture();
    __block BOOL notificationSawCandidate = NO;
    gDuringRequiredNotification = ^{
        notificationSawCandidate = [manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue];
        manager.error = [NSError errorWithDomain:@"fixture.scope.callback" code:995 userInfo:nil];
    };
    CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]] && notificationSawCandidate && manager.error.code == 995,
          "scope success uses local acknowledgement despite shared error changed by publication");
    __block BOOL successor = NO;
    gDuringRequiredNotification = ^{ successor = [manager replaceApplicationScopeWithBundleIDs:@[@"fixture.successor"]]; };
    CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.other"]] && successor && manager.scopedApps[@"fixture.successor"] &&
          !manager.scopedApps[@"fixture.other"] &&
          [[[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()] objectForKey:@"ScopedApps"] isEqual:manager.scopedApps],
          "scope adopts before notification and never overwrites a publication successor");
    NSMutableString *requested = [@"fixture.Mutable" mutableCopy];
    gScopeProxyLookup = ^{ [requested setString:@"changed.by.provider"]; };
    CHECK(([manager replaceApplicationScopeWithBundleIDs:@[requested, @7, @"com.hydra.tlinkios", @"fixture.Mutable"]] &&
          manager.scopedApps[@"fixture.Mutable"] && !manager.scopedApps[@"changed.by.provider"] && manager.scopedApps.count == 1),
          "scope replacement freezes caller keys while preserving filtering deduplication and case");
    NSData *saved = [NSData dataWithContentsOfFile:PXGlobalScopePath()];
    @try {
        CHECK([[@"malformed scope" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:PXGlobalScopePath() atomically:YES], "scope replacement corrupt source seeded");
        NSMutableDictionary *old = manager.scopedApps; NSDictionary *before = BatchSnapshot(); NSUInteger notices = gBatchNotifications;
        CHECK(![manager replaceApplicationScopeWithBundleIDs:@[@"fixture.Mutable"]] && manager.scopedApps == old &&
              manager.error.code == 4006 && notices == gBatchNotifications && [before isEqual:BatchSnapshot()],
              "matching memory cannot acknowledge a malformed canonical scope");
    } @finally { CHECK([saved writeToFile:PXGlobalScopePath() atomically:YES], "scope replacement corrupt source teardown restores exact bytes"); }
    manager = ScopeReplacementFixture(); manager.scopedApps[@"fixture.old"] = @7;
    NSDictionary *before = BatchSnapshot(); NSUInteger lookups = gScopeProxyLookups;
    CHECK(![manager replaceApplicationScopeWithBundleIDs:@[@"fixture.old"]] && manager.error.code == 6040 &&
          ![manager replaceApplicationScopeWithBundleIDs:(id)@7] && [before isEqual:BatchSnapshot()] && lookups == gScopeProxyLookups,
          "invalid scope requests or existing records fail before lookup or source writes");
    manager = ScopeReplacementFixture();
    CHECK([manager replaceApplicationScopeWithBundleIDs:nil] && !manager.scopedApps.count &&
          ![[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"] count],
          "nil scope replacement retains explicit empty-scope policy");
}

static PXDeviceGroupFixture *ScopeMetadataFixture(BOOL current) {
    gScopeProxyBadBuild = gScopeProxyThrowingGetter = NO;
    gScopeProxyMissingClass = gScopeProxyMissingFactory = gScopeProxyMissingVersion = gScopeProxyMissingBuild = gScopeProxyBadType = gScopeProxyNilValues = NO;
    gScopeProxyMissingName = gScopeProxyBadName = gScopeKVCPrimaryThrows = gScopeKVCBothThrow = NO;
    gScopeProxyThrowAtLookup = 0;
    PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new];
    manager.scopedApps = [@{
        @"fixture.installed": [@{ @"enabled": @NO, @"name": @"Original", @"version": current ? @"1.2" : @"old", @"build": current ? @"12" : @"1", @"custom": @"keep" } mutableCopy],
        @"fixture.unresolved": [@{ @"enabled": @YES, @"version": @"keep", @"build": @"keep" } mutableCopy]
    } mutableCopy];
    CHECK(([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx setDictionary:@{ @"ScopedApps": manager.scopedApps, @"RootMetadata": @"keep" } atPath:PXGlobalScopePath() error:error] &&
               [tx setDictionary:@{ @"SettingsInitialized": @YES, @"EnabledIdentifiers": @{ @"IDFA": @YES }, @"Unrelated": @YES } atPath:PXTLinkIOSSettingsPath() error:error];
    } error:NULL]), "scope metadata baseline seeded");
    [manager seedPersistenceCaches]; return manager;
}
static void TestScopeMetadataRefresh(void) {
    PXDeviceGroupFixture *manager = ScopeMetadataFixture(NO);
    NSData *settingsBytes = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
    NSUInteger notices = gBatchNotifications; __block NSUInteger writes = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"]) writes++; };
    NSError *failure = nil; BOOL success = [manager refreshScopedAppsMetadataWithError:&failure]; gStore.testCheckpoint = nil;
    NSDictionary *source = [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()];
    CHECK(success && !failure && writes == 1 && notices + 1 == gBatchNotifications &&
          [source[@"ScopedApps"][@"fixture.installed"][@"version"] isEqual:@"1.2"] &&
          [source[@"ScopedApps"][@"fixture.installed"][@"build"] isEqual:@"12"] &&
          ![source[@"ScopedApps"][@"fixture.installed"][@"enabled"] boolValue] &&
          [source[@"RootMetadata"] isEqual:@"keep"] && [source[@"ScopedApps"][@"fixture.installed"][@"custom"] isEqual:@"keep"] &&
          [source[@"ScopedApps"][@"fixture.unresolved"][@"version"] isEqual:@"keep"] &&
          [settingsBytes isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]] && [source[@"ScopedApps"] isEqual:manager.scopedApps],
          "metadata refresh writes only version build in one scope file and preserves flags unknown fields and unresolved apps");
    [manager seedPersistenceCaches]; NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; notices = gBatchNotifications;
    NSUInteger attempts = gStandaloneSourceAttempts;
    [manager refreshScopedAppsInfoIfNeeded];
    CHECK([before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications && attempts + 1 == gStandaloneSourceAttempts,
          "unchanged refresh wrapper performs one read admission without writes cache invalidation or notification");
    manager = ScopeMetadataFixture(NO); gScopeProxyNilValues = YES;
    CHECK([manager refreshScopedAppsMetadataWithError:NULL] && [manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@""] &&
          [manager.scopedApps[@"fixture.installed"][@"build"] isEqual:@""], "nil proxy metadata normalizes to empty strings once");
    before = BatchSnapshot(); notices = gBatchNotifications;
    CHECK([manager refreshScopedAppsMetadataWithError:NULL] && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "normalized nil proxy metadata does not trigger repeated writes");
    for (NSUInteger unavailable = 0; unavailable < 5; unavailable++) {
        manager = ScopeMetadataFixture(NO);
        gScopeProxyMissingClass = unavailable == 0; gScopeProxyMissingFactory = unavailable == 1;
        gScopeProxyMissingVersion = unavailable == 2; gScopeProxyMissingBuild = unavailable == 3; gScopeProxyBadType = unavailable == 4;
        before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications;
        CHECK([manager refreshScopedAppsMetadataWithError:NULL] && [before isEqual:BatchSnapshot()] &&
              [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications &&
              [manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@"old"],
              "missing private class factory getters or malformed optional metadata leave records untouched");
    }
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications;
    NSMutableDictionary *old = manager.scopedApps; __block BOOL faulted = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.metadata" format:@"source fault"]; }
    };
    failure = nil; success = [manager refreshScopedAppsMetadataWithError:&failure]; gStore.testCheckpoint = nil;
    CHECK(!success && failure && faulted && manager.scopedApps == old && [before isEqual:BatchSnapshot()] &&
          [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications &&
          [old[@"fixture.installed"][@"version"] isEqual:@"old"],
          "metadata source failure preserves memory bytes marker caches and notification before retry");
    CHECK([manager refreshScopedAppsMetadataWithError:NULL] && [manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@"1.2"],
          "metadata refresh retry persists and adopts after a failed write");
    for (NSUInteger drift = 0; drift < 4; drift++) {
        manager = ScopeMetadataFixture(NO); notices = gBatchNotifications;
        __block NSDictionary *competitor = nil;
        gScopeProxyLookup = ^{
            CHECK([gStore capture:^NSDictionary *(NSError **error) { (void)error; return @{}; } error:NULL] != nil,
                  "private metadata callbacks run outside the source gate");
            if (drift < 3) {
                CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
                    NSMutableDictionary *scope = [[tx dictionaryAtPath:PXGlobalScopePath() error:error] mutableCopy];
                    NSMutableDictionary *apps = [scope[@"ScopedApps"] mutableCopy];
                    NSMutableDictionary *record = [apps[@"fixture.installed"] mutableCopy];
                    if (drift == 0) [apps removeObjectForKey:@"fixture.installed"];
                    else {
                        if (drift == 1) { record[@"version"] = @"newer"; record[@"build"] = @"99"; }
                        else { record[@"enabled"] = @YES; record[@"name"] = @"New name"; }
                        apps[@"fixture.installed"] = record;
                    }
                    scope[@"ScopedApps"] = apps;
                    return [tx setDictionary:scope atPath:PXGlobalScopePath() error:error];
                } error:NULL], "competing scope owner commits during metadata callback");
                if (drift == 0) [manager.scopedApps removeObjectForKey:@"fixture.installed"];
                if (drift == 1) { manager.scopedApps[@"fixture.installed"][@"version"] = @"newer"; manager.scopedApps[@"fixture.installed"][@"build"] = @"99"; }
                competitor = BatchSnapshot();
            } else { manager.scopedApps[@"fixture.installed"][@"version"] = @"memory edit"; }
        };
        CHECK([manager refreshScopedAppsMetadataWithError:NULL], "metadata refresh tolerates cooperative source drift");
        source = [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()];
        if (drift < 2) CHECK([competitor isEqual:BatchSnapshot()] && notices == gBatchNotifications &&
                            (drift == 0 ? !manager.scopedApps[@"fixture.installed"] : [manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@"newer"]),
                            "metadata refresh never resurrects removed apps or overwrites newer version fields");
        else if (drift == 2) CHECK([source[@"ScopedApps"][@"fixture.installed"][@"enabled"] boolValue] &&
                                 [source[@"ScopedApps"][@"fixture.installed"][@"name"] isEqual:@"New name"] &&
                                 [source[@"ScopedApps"][@"fixture.installed"][@"version"] isEqual:@"1.2"],
                                 "metadata refresh merges current source while preserving newer enablement and names");
        else CHECK([manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@"memory edit"] &&
                   [source[@"ScopedApps"][@"fixture.installed"][@"version"] isEqual:@"1.2"],
                   "metadata adoption preserves newer local version edits after provider callbacks");
    }
    manager = ScopeMetadataFixture(YES); manager.scopedApps[@"fixture.installed"][@"version"] = @"stale memory";
    before = BatchSnapshot(); notices = gBatchNotifications;
    CHECK([manager refreshScopedAppsMetadataWithError:NULL] && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications &&
          [manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@"1.2"] && ![[manager persistenceCaches][@"spoof"] count],
          "matching canonical metadata refreshes stale memory without source writes or notification");
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot(); NSUInteger lookups = gScopeProxyLookups;
    __block BOOL inner = YES; failure = nil;
    success = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"metadata-outer.plist") error:error]) return NO;
        inner = [manager refreshScopedAppsMetadataWithError:NULL]; return YES;
    } error:&failure];
    CHECK(!success && !inner && failure && [before isEqual:BatchSnapshot()] && lookups == gScopeProxyLookups,
          "nested metadata refresh rejects before private lookup and poisons ignored outer staging");
    NSData *saved = [NSData dataWithContentsOfFile:PXGlobalScopePath()];
    @try {
        CHECK([[@"malformed scope" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:PXGlobalScopePath() atomically:YES], "metadata corrupt scope fixture seeded");
        before = BatchSnapshot(); old = manager.scopedApps;
        CHECK(![manager refreshScopedAppsMetadataWithError:NULL] && [before isEqual:BatchSnapshot()] && manager.scopedApps == old && lookups == gScopeProxyLookups,
              "malformed metadata source fails before callbacks without replacing live scope");
    } @finally { CHECK([saved writeToFile:PXGlobalScopePath() atomically:YES], "metadata corrupt scope teardown restores exact bytes"); }
    manager = ScopeMetadataFixture(NO);
    manager.scopedApps[@"fixture.installed"][@"version"] = @42;
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx setDictionary:@{ @"ScopedApps": manager.scopedApps } atPath:PXGlobalScopePath() error:error];
    } error:NULL] && [manager refreshScopedAppsMetadataWithError:NULL] && [manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@"1.2"],
          "non string stored version is safely replaced by valid installed metadata");
}

static void TestPerApplicationScopeToggle(void) {
    PXDeviceGroupFixture *manager = ScopeMetadataFixture(NO);
    manager.scopedApps[@"fixture.installed"][@"name"] = @"Dirty name";
    manager.scopedApps[@"fixture.installed"][@"version"] = @"Dirty version";
    NSData *settingsBytes = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
    NSUInteger notices = gBatchNotifications, lookups = gScopeProxyLookups; __block NSUInteger writes = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"]) writes++; };
    NSError *failure = nil; BOOL success = [manager setApplicationEnabledAndPersist:YES forBundleID:@"fixture.installed" error:&failure]; gStore.testCheckpoint = nil;
    NSDictionary *source = [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()];
    CHECK(success && !failure && writes == 1 && notices + 1 == gBatchNotifications && lookups == gScopeProxyLookups &&
          [source[@"ScopedApps"][@"fixture.installed"][@"enabled"] boolValue] &&
          [source[@"ScopedApps"][@"fixture.installed"][@"name"] isEqual:@"Original"] && [source[@"RootMetadata"] isEqual:@"keep"] &&
          [source[@"ScopedApps"][@"fixture.unresolved"][@"enabled"] boolValue] &&
          [manager.scopedApps[@"fixture.installed"][@"name"] isEqual:@"Dirty name"] &&
          [manager.scopedApps[@"fixture.installed"][@"version"] isEqual:@"Dirty version"] &&
          [settingsBytes isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]],
          "per-app toggle writes only target enabled while preserving other apps root metadata settings and dirty memory fields");
    [manager seedPersistenceCaches]; NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; notices = gBatchNotifications;
    CHECK([manager setApplicationEnabledAndPersist:YES forBundleID:@"fixture.installed" error:NULL] && [before isEqual:BatchSnapshot()] &&
          [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
          "matching canonical per-app toggle is a verified no-op without cache or topic effects");
    manager.scopedApps[@"fixture.installed"][@"enabled"] = @NO;
    CHECK([manager setApplicationEnabledAndPersist:YES forBundleID:@"fixture.installed" error:NULL] && [before isEqual:BatchSnapshot()] &&
          [manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue] && ![[manager persistenceCaches][@"spoof"] count] && notices == gBatchNotifications,
          "per-app canonical no-op repairs stale memory and cache without source write");
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications;
    NSMutableDictionary *old = manager.scopedApps, *oldRecord = manager.scopedApps[@"fixture.installed"]; __block BOOL faulted = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.scope-toggle" format:@"source fault"]; }
    };
    failure = nil; success = [manager setApplicationEnabledAndPersist:YES forBundleID:@"fixture.installed" error:&failure]; gStore.testCheckpoint = nil;
    CHECK(!success && failure && faulted && manager.scopedApps == old && manager.scopedApps[@"fixture.installed"] == oldRecord &&
          ![oldRecord[@"enabled"] boolValue] && [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
          "failed per-app toggle preserves memory records source marker caches and notification");
    [manager setApplication:@"fixture.installed" enabled:YES];
    CHECK([manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue] && notices + 1 == gBatchNotifications &&
          [[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"][@"enabled"] boolValue],
          "legacy void app toggle delegates to acknowledged scope-only persistence and retries safely");
    before = BatchSnapshot(); notices = gBatchNotifications; __block BOOL inner = YES; failure = nil;
    success = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"app-toggle-outer.plist") error:error]) return NO;
        inner = [manager setApplicationEnabledAndPersist:YES forBundleID:@"fixture.installed" error:NULL]; return YES;
    } error:&failure];
    CHECK(!success && !inner && failure && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "nested per-app no-op rejects acknowledgement and poisons ignored outer staging");
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
    } error:NULL], "per-app absent scope fixture seeded");
    before = BatchSnapshot(); old = manager.scopedApps; failure = nil;
    CHECK(![manager setApplicationEnabledAndPersist:NO forBundleID:@"fixture.installed" error:&failure] && failure.code == 6043 &&
          manager.scopedApps == old && [before isEqual:BatchSnapshot()], "per-app toggle never recreates an absent source from stale manager memory");
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot();
    CHECK(![manager setApplicationEnabledAndPersist:YES forBundleID:@"fixture.missing" error:&failure] && failure.code == 6043 &&
          ![manager setApplicationEnabledAndPersist:YES forBundleID:(id)@7 error:&failure] && failure.code == 6042 && [before isEqual:BatchSnapshot()],
          "missing app and invalid toggle ID fail without new membership or source mutation");
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        NSMutableDictionary *scope = [[tx dictionaryAtPath:PXGlobalScopePath() error:error] mutableCopy];
        NSMutableDictionary *apps = [scope[@"ScopedApps"] mutableCopy];
        NSMutableDictionary *record = [apps[@"fixture.installed"] mutableCopy];
        [record removeObjectForKey:@"enabled"]; apps[@"fixture.installed"] = record; scope[@"ScopedApps"] = apps;
        return [tx setDictionary:scope atPath:PXGlobalScopePath() error:error];
    } error:NULL] && [manager setApplicationEnabledAndPersist:NO forBundleID:@"fixture.installed" error:NULL] &&
          [[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"][@"enabled"] isEqual:@NO],
          "missing enabled key is explicitly persisted for a false request");
    manager = ScopeMetadataFixture(NO); NSMutableString *requested = [@"fixture.installed" mutableCopy];
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"]) [requested setString:@"changed.by.callback"]; };
    success = [manager setApplicationEnabledAndPersist:YES forBundleID:requested error:NULL]; gStore.testCheckpoint = nil;
    CHECK(success && [requested isEqual:@"changed.by.callback"] && [manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue] && !manager.scopedApps[requested],
          "per-app toggle freezes mutable caller ID before source callbacks");
    manager = ScopeMetadataFixture(NO); failure = [NSError errorWithDomain:@"stale" code:1 userInfo:nil];
    gDuringRequiredNotification = ^{ manager.error = [NSError errorWithDomain:@"successor" code:995 userInfo:nil]; };
    CHECK([manager setApplicationEnabledAndPersist:YES forBundleID:@"fixture.installed" error:&failure] && !failure && manager.error.code == 995,
          "per-app success uses local receipt and does not erase newer publication error");
    NSData *saved = [NSData dataWithContentsOfFile:PXGlobalScopePath()];
    @try {
        CHECK([[@"malformed scope" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:PXGlobalScopePath() atomically:YES], "per-app corrupt scope fixture seeded");
        old = manager.scopedApps; before = BatchSnapshot();
        CHECK(![manager setApplicationEnabledAndPersist:NO forBundleID:@"fixture.installed" error:&failure] && failure && old == manager.scopedApps &&
              [before isEqual:BatchSnapshot()], "malformed canonical scope is never replaced by a per-app toggle");
    } @finally { CHECK([saved writeToFile:PXGlobalScopePath() atomically:YES], "per-app corrupt scope teardown restores exact bytes"); }
    manager.scopedApps[@"fixture.installed"] = @7;
    CHECK([manager getApplicationInfo:@"fixture.installed"] == nil, "single-app info rejects malformed live records for safe UI restoration");
}
static void TestAppScopeToggleUI(void) {
    PXAppScopeToggleUIFixture *ui = [PXAppScopeToggleUIFixture new];
    ui.manager = ScopeMetadataFixture(NO);
    PXScopeSwitchFixture *control = [PXScopeSwitchFixture new]; control.on = YES;
    ui.appSwitches = @{ @"fixture.installed": control };
    __block BOOL faulted = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.scope-ui" format:@"source fault"]; }
    };
    [ui appSwitchChanged:control]; gStore.testCheckpoint = nil;
    CHECK(faulted && !control.isOn && control.restorations == 1 && ui.errors == 1 && ui.presentedError &&
          ![ui.manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue],
          "app switch restores manager state and reports the local persistence failure");
    control.on = YES; [ui appSwitchChanged:control];
    CHECK(control.isOn && ui.errors == 1 && [ui.manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue],
          "app switch successful retry reflects committed manager state");
    [ui.manager setApplicationEnabledAndPersist:NO forBundleID:@"fixture.installed" error:NULL];
    gDuringRequiredNotification = ^{ CHECK([ui.manager setApplicationEnabledAndPersist:NO forBundleID:@"fixture.installed" error:NULL], "UI publication successor commits"); };
    control.on = YES; [ui appSwitchChanged:control];
    CHECK(!control.isOn && ui.errors == 1 && ![ui.manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue],
          "app switch reflects publication successor instead of reversing an obsolete intent");
    NSUInteger attempts = gStandaloneSourceAttempts;
    [ui appSwitchChanged:[PXScopeSwitchFixture new]];
    CHECK(attempts == gStandaloneSourceAttempts && ui.errors == 1, "unknown app switch does not issue source work");
}

static void TestPerApplicationScopeRemoval(void) {
    PXDeviceGroupFixture *manager = ScopeMetadataFixture(NO);
    manager.scopedApps[@"fixture.unresolved"][@"version"] = @"dirty memory";
    NSData *settingsBytes = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
    NSUInteger notices = gBatchNotifications, lookups = gScopeProxyLookups; __block NSUInteger writes = 0;
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"]) writes++; };
    NSError *failure = nil; BOOL success = [manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:&failure]; gStore.testCheckpoint = nil;
    NSDictionary *source = [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()];
    CHECK(success && !failure && writes == 1 && notices + 1 == gBatchNotifications && lookups == gScopeProxyLookups &&
          !source[@"ScopedApps"][@"fixture.installed"] && !manager.scopedApps[@"fixture.installed"] &&
          [source[@"RootMetadata"] isEqual:@"keep"] && [source[@"ScopedApps"][@"fixture.unresolved"][@"version"] isEqual:@"keep"] &&
          [manager.scopedApps[@"fixture.unresolved"][@"version"] isEqual:@"dirty memory"] &&
          [settingsBytes isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]],
          "per-app removal preserves settings other records root metadata and dirty memory in one scope write");
    [manager seedPersistenceCaches]; NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; notices = gBatchNotifications;
    CHECK([manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:NULL] && [before isEqual:BatchSnapshot()] &&
          [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications, "canonical absence is a verified removal no-op without cache or topic effects");
    manager.scopedApps[@"fixture.installed"] = [@{ @"enabled": @YES } mutableCopy];
    CHECK([manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:NULL] && !manager.scopedApps[@"fixture.installed"] &&
          [before isEqual:BatchSnapshot()] && ![[manager persistenceCaches][@"spoof"] count] && notices == gBatchNotifications,
          "verified absence removes stale local membership without rewriting source");
    manager = ScopeMetadataFixture(NO); [manager.scopedApps removeObjectForKey:@"fixture.installed"];
    CHECK([manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:NULL] &&
          ![NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"], "missing memory cannot hide a remaining canonical app");
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications;
    NSMutableDictionary *old = manager.scopedApps; id oldRecord = manager.scopedApps[@"fixture.installed"]; __block BOOL faulted = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.remove" format:@"source fault"]; }
    };
    failure = nil; success = [manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:&failure]; gStore.testCheckpoint = nil;
    CHECK(!success && failure && faulted && manager.scopedApps == old && manager.scopedApps[@"fixture.installed"] == oldRecord &&
          [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
          "failed removal preserves live membership source marker caches and notification");
    [manager removeApplicationFromScope:@"fixture.installed"];
    CHECK(!manager.scopedApps[@"fixture.installed"] && ![NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"],
          "legacy void removal retries through acknowledged canonical deletion");
    for (NSUInteger absent = 0; absent < 2; absent++) {
        manager = ScopeMetadataFixture(NO);
        if (absent) CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
        } error:NULL], "removal absent source fixture seeded");
        before = BatchSnapshot(); old = manager.scopedApps; __block BOOL inner = YES; failure = nil;
        success = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"remove-outer.plist") error:error]) return NO;
            inner = [manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:NULL]; return YES;
        } error:&failure];
        CHECK(!success && !inner && failure && manager.scopedApps == old && manager.scopedApps[@"fixture.installed"] && [before isEqual:BatchSnapshot()],
              "removal including absent no-op rejects nested acknowledgement and poisons outer staging");
        if (absent) CHECK([manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:NULL] && !manager.scopedApps[@"fixture.installed"] &&
                          [before isEqual:BatchSnapshot()] && ![NSFileManager.defaultManager fileExistsAtPath:PXGlobalScopePath()],
                          "removal never materializes an absent canonical scope file");
    }
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot(); notices = gBatchNotifications;
    for (id invalid in @[NSNull.null, @7, @""]) {
        failure = nil;
        CHECK(![manager removeApplicationFromScopeAndPersist:(invalid == NSNull.null ? nil : invalid) error:&failure] && failure.code == 6044 &&
              [before isEqual:BatchSnapshot()] && notices == gBatchNotifications, "invalid removal IDs fail before memory or source mutation");
    }
    CHECK([manager removeApplicationFromScopeAndPersist:@"fixture.Installed" error:NULL] && [before isEqual:BatchSnapshot()] && manager.scopedApps[@"fixture.installed"],
          "scope removal retains exact case-sensitive key policy");
    NSData *saved = [NSData dataWithContentsOfFile:PXGlobalScopePath()];
    @try {
        CHECK([[@"malformed scope" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:PXGlobalScopePath() atomically:YES], "removal corrupt scope fixture seeded");
        before = BatchSnapshot(); old = manager.scopedApps;
        CHECK(![manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:&failure] && failure && manager.scopedApps == old &&
              manager.scopedApps[@"fixture.installed"] && [before isEqual:BatchSnapshot()], "malformed scope is preserved instead of deleting live memory");
    } @finally { CHECK([saved writeToFile:PXGlobalScopePath() atomically:YES], "removal corrupt source teardown restores exact bytes"); }
    manager = ScopeMetadataFixture(NO); NSMutableString *requested = [@"fixture.installed" mutableCopy];
    gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"]) [requested setString:@"changed.by.callback"]; };
    success = [manager removeApplicationFromScopeAndPersist:requested error:NULL]; gStore.testCheckpoint = nil;
    CHECK(success && [requested isEqual:@"changed.by.callback"] && !manager.scopedApps[@"fixture.installed"] &&
          ![NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"], "removal freezes caller ID through source callbacks");
    manager = ScopeMetadataFixture(NO); __block BOOL postMarker = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!postMarker && [stage isEqual:@"commit-written"]) { postMarker = YES; [NSException raise:@"fixture.remove" format:@"post-marker housekeeping"]; }
    };
    success = [manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:NULL]; gStore.testCheckpoint = nil;
    CHECK(success && postMarker && !manager.scopedApps[@"fixture.installed"] && ![NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"],
          "removal adopts acknowledged deletion despite post-marker housekeeping failure");
    manager = ScopeMetadataFixture(NO); __block BOOL successor = NO;
    gDuringRequiredNotification = ^{
        CHECK(!manager.scopedApps[@"fixture.installed"], "removal publication observes post-commit memory deletion");
        successor = [gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            NSMutableDictionary *scope = [[tx dictionaryAtPath:PXGlobalScopePath() error:error] mutableCopy];
            NSMutableDictionary *apps = [scope[@"ScopedApps"] mutableCopy];
            apps[@"fixture.installed"] = @{ @"enabled": @YES, @"name": @"Successor" }; scope[@"ScopedApps"] = apps;
            return [tx setDictionary:scope atPath:PXGlobalScopePath() error:error];
        } error:NULL];
        manager.scopedApps[@"fixture.installed"] = [@{ @"enabled": @YES, @"name": @"Successor" } mutableCopy];
        manager.error = [NSError errorWithDomain:@"successor" code:995 userInfo:nil];
    };
    failure = [NSError errorWithDomain:@"stale" code:1 userInfo:nil];
    CHECK([manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:&failure] && !failure && successor && manager.error.code == 995 &&
          [manager.scopedApps[@"fixture.installed"][@"name"] isEqual:@"Successor"] &&
          [[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"][@"name"] isEqual:@"Successor"],
          "removal receipt preserves publication successor membership and shared error");
}
static void TestAppScopeRemovalUI(void) {
    PXAppScopeToggleUIFixture *ui = [PXAppScopeToggleUIFixture new];
    ui.manager = ScopeMetadataFixture(NO); PXDeviceGroupFixture *chosen = ScopeMetadataFixture(NO); __block BOOL faulted = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.remove-ui" format:@"source fault"]; }
    };
    BOOL saved = [ui persistScopedApplicationRemoval:@"fixture.installed" manager:chosen]; gStore.testCheckpoint = nil;
    CHECK(!saved && faulted && ui.errors == 1 && ui.presentedError && chosen.scopedApps[@"fixture.installed"],
          "removal UI helper returns failure with local error and preserved membership");
    CHECK([ui persistScopedApplicationRemoval:@"fixture.installed" manager:chosen] && !chosen.scopedApps[@"fixture.installed"] &&
          ui.manager.scopedApps[@"fixture.installed"] && ui.errors == 1, "removal UI helper retries using supplied manager and local receipt");
}

static void TestPerApplicationScopeAddition(void) {
    PXDeviceGroupFixture *manager = ScopeMetadataFixture(NO);
    manager.scopedApps[@"fixture.installed"][@"extensionPattern"] = @"fixture.*";
    manager.scopedApps[@"fixture.unresolved"][@"version"] = @"dirty memory";
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        NSMutableDictionary *scope = [[tx dictionaryAtPath:PXGlobalScopePath() error:error] mutableCopy];
        NSMutableDictionary *apps = [scope[@"ScopedApps"] mutableCopy];
        NSMutableDictionary *record = [apps[@"fixture.installed"] mutableCopy]; record[@"extensionPattern"] = @"fixture.*";
        apps[@"fixture.installed"] = record; scope[@"ScopedApps"] = apps;
        return [tx setDictionary:scope atPath:PXGlobalScopePath() error:error];
    } error:NULL], "add legacy pattern fixture seeded");
    NSData *settingsBytes = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
    gScopeProxyLookup = ^{
        CHECK([gStore capture:^NSDictionary *(NSError **error) { (void)error; return @{}; } error:NULL] != nil,
              "add metadata lookup executes outside source gate");
        CHECK(([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            NSMutableDictionary *scope = [[tx dictionaryAtPath:PXGlobalScopePath() error:error] mutableCopy];
            NSMutableDictionary *apps = [scope[@"ScopedApps"] mutableCopy];
            apps[@"fixture.concurrent"] = @{ @"enabled": @YES, @"name": @"Concurrent" }; scope[@"ScopedApps"] = apps;
            return [tx setDictionary:scope atPath:PXGlobalScopePath() error:error];
        } error:NULL]), "other scope owner commits during add metadata lookup");
        manager.scopedApps[@"fixture.concurrent"] = [@{ @"enabled": @YES, @"name": @"Concurrent" } mutableCopy];
    };
    NSError *failure = nil; NSUInteger notices = gBatchNotifications;
    CHECK([manager addApplicationToScopeAndPersist:@"fixture.installed" error:&failure] && !failure, "verified add acknowledges source commit");
    NSDictionary *source = [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()];
    CHECK([source[@"ScopedApps"][@"fixture.installed"][@"enabled"] boolValue] &&
          [source[@"ScopedApps"][@"fixture.installed"][@"version"] isEqual:@"1.2"] &&
          [source[@"ScopedApps"][@"fixture.installed"][@"build"] isEqual:@"12"] &&
          !source[@"ScopedApps"][@"fixture.installed"][@"extensionPattern"] && !source[@"ScopedApps"][@"fixture.installed"][@"custom"] &&
          !manager.scopedApps[@"fixture.installed"][@"extensionPattern"] && source[@"ScopedApps"][@"fixture.concurrent"] &&
          manager.scopedApps[@"fixture.concurrent"] && [manager.scopedApps[@"fixture.unresolved"][@"version"] isEqual:@"dirty memory"] &&
          [source[@"RootMetadata"] isEqual:@"keep"] && [settingsBytes isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]] && notices + 1 == gBatchNotifications,
          "add rebuilds the legacy target record while preserving newer other members root metadata settings and dirty memory");
    [manager seedPersistenceCaches]; NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; notices = gBatchNotifications;
    CHECK([manager addApplicationToScopeAndPersist:@"fixture.installed" error:NULL] && [before isEqual:BatchSnapshot()] &&
          [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications, "matching canonical add is a no-write no-topic no-cache-change observation");
    [manager.scopedApps removeObjectForKey:@"fixture.installed"];
    CHECK([manager addApplicationToScopeAndPersist:@"fixture.installed" error:NULL] && [before isEqual:BatchSnapshot()] &&
          manager.scopedApps[@"fixture.installed"] && ![[manager persistenceCaches][@"spoof"] count] && notices == gBatchNotifications,
          "canonical add no-op adopts missing local membership without a source rewrite");
    for (NSUInteger absent = 0; absent < 2; absent++) {
        manager = ScopeMetadataFixture(NO);
        if (absent) CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
        } error:NULL], "add absent canonical scope seeded");
        before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications;
        NSMutableDictionary *old = manager.scopedApps; id oldRecord = manager.scopedApps[@"fixture.installed"]; __block BOOL faulted = NO;
        gStore.testCheckpoint = ^(NSString *stage) {
            if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.add" format:@"source fault"]; }
        };
        failure = nil; BOOL saved = [manager addApplicationToScopeAndPersist:@"fixture.installed" error:&failure]; gStore.testCheckpoint = nil;
        CHECK(!saved && failure && faulted && old == manager.scopedApps && oldRecord == manager.scopedApps[@"fixture.installed"] &&
              [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "failed add preserves memory source bytes or absence marker caches and notifications");
        [manager addApplicationToScope:@"fixture.installed"];
        CHECK([manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue] &&
              [[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"][@"enabled"] boolValue],
              "void add retries through acknowledged scope-only upsert");
        if (absent) CHECK(![NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.unresolved"] &&
                          manager.scopedApps[@"fixture.unresolved"], "add to absent source does not resurrect other stale memory apps");
    }
    for (NSUInteger mode = 0; mode < 10; mode++) {
        manager = ScopeMetadataFixture(NO);
        gScopeProxyMissingClass = mode == 0; gScopeProxyMissingFactory = mode == 1; gScopeProxyMissingName = mode == 2;
        gScopeProxyMissingVersion = mode == 3; gScopeProxyMissingBuild = mode >= 4 && mode <= 6;
        gScopeKVCPrimaryThrows = mode == 5; gScopeKVCBothThrow = mode == 6;
        gScopeProxyBadType = mode == 7; gScopeProxyBadName = mode == 8; gScopeProxyNilValues = mode == 9;
        NSUInteger calls = gScopeKVCCalls;
        CHECK([manager addApplicationToScopeAndPersist:@"fixture.installed" error:NULL], "optional metadata variants still allow explicit add");
        NSDictionary *record = manager.scopedApps[@"fixture.installed"];
        NSString *name = mode < 3 || mode == 8 ? @"fixture.installed" : @"Installed";
        NSString *version = mode < 2 ? @"Helper/Extension" : (mode == 3 || mode == 7 || mode == 9 ? @"Unknown" : @"1.2");
        NSString *build = mode == 4 ? @"kvc-build" : (mode == 5 ? @"cf-build" : (mode < 2 || mode == 6 || mode == 9 ? @"Unknown" : @"12"));
        CHECK([record[@"name"] isEqual:name] && [record[@"version"] isEqual:version] && [record[@"build"] isEqual:build] &&
              [record[@"installed"] boolValue] && [record[@"enabled"] boolValue] && gScopeKVCCalls == calls + (mode == 4 ? 1 : (mode == 5 || mode == 6 ? 2 : 0)),
              "add guards optional classes selectors KVC exceptions and malformed or nil metadata with compatible fallbacks");
    }
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot(); NSUInteger lookups = gScopeProxyLookups; failure = nil;
    CHECK(![manager addApplicationToScopeAndPersist:(id)@7 error:&failure] && failure.code == 3001 &&
          ![manager addApplicationToScopeAndPersist:@"" error:&failure] && failure.code == 3001 &&
          ![manager addApplicationToScopeAndPersist:@"com.hydra.tlinkios" error:&failure] && failure.code == 3003 &&
          [before isEqual:BatchSnapshot()] && lookups == gScopeProxyLookups, "invalid or self add fails before lookup source or memory changes");
    __block BOOL inner = YES; failure = nil;
    BOOL outer = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"add-outer.plist") error:error]) return NO;
        inner = [manager addApplicationToScopeAndPersist:@"fixture.installed" error:NULL]; return YES;
    } error:&failure];
    CHECK(!outer && !inner && failure && [before isEqual:BatchSnapshot()] && lookups == gScopeProxyLookups,
          "nested add rejects before metadata callbacks and poisons ignored outer staging");
    NSData *saved = [NSData dataWithContentsOfFile:PXGlobalScopePath()];
    @try {
        CHECK([[@"malformed scope" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:PXGlobalScopePath() atomically:YES], "add corrupt source seeded");
        before = BatchSnapshot(); id old = manager.scopedApps;
        CHECK(![manager addApplicationToScopeAndPersist:@"fixture.installed" error:&failure] && failure && manager.scopedApps == old &&
              [before isEqual:BatchSnapshot()] && lookups == gScopeProxyLookups, "malformed add source fails before metadata and preserves live scope");
    } @finally { CHECK([saved writeToFile:PXGlobalScopePath() atomically:YES], "add corrupt source teardown restores exact bytes"); }
    manager = ScopeMetadataFixture(NO); NSMutableString *requested = [@"fixture.installed" mutableCopy];
    gScopeProxyLookup = ^{ [requested setString:@"changed.by.provider"]; };
    CHECK([manager addApplicationToScopeAndPersist:requested error:NULL] && [requested isEqual:@"changed.by.provider"] &&
          manager.scopedApps[@"fixture.installed"] && !manager.scopedApps[requested], "add freezes caller ID before private metadata callbacks");
    manager = ScopeMetadataFixture(NO); __block BOOL removed = NO;
    gDuringRequiredNotification = ^{
        CHECK(manager.scopedApps[@"fixture.installed"] != nil, "add publication sees post-commit adopted membership");
        removed = [manager removeApplicationFromScopeAndPersist:@"fixture.installed" error:NULL];
        manager.error = [NSError errorWithDomain:@"successor" code:995 userInfo:nil];
    };
    failure = [NSError errorWithDomain:@"stale" code:1 userInfo:nil];
    CHECK([manager addApplicationToScopeAndPersist:@"fixture.installed" error:&failure] && !failure && removed &&
          !manager.scopedApps[@"fixture.installed"] && manager.error.code == 995 &&
          ![NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"],
          "add local receipt preserves newer publication removal and shared error");
}
static void TestAppScopeAdditionUI(void) {
    PXAppScopeToggleUIFixture *ui = [PXAppScopeToggleUIFixture new]; ui.manager = ScopeMetadataFixture(NO); __block BOOL faulted = NO;
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.add-ui" format:@"source fault"]; }
    };
    BOOL saved = [ui persistScopedApplicationAddition:@"fixture.installed" manager:ui.manager]; gStore.testCheckpoint = nil;
    CHECK(!saved && faulted && ui.errors == 1 && ui.presentedError && ![ui.manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue],
          "addition UI helper reports local failure without adopting uncommitted metadata");
    CHECK([ui persistScopedApplicationAddition:@"fixture.installed" manager:ui.manager] && ui.errors == 1 &&
          [ui.manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue], "addition UI helper retries without stale shared-error inference");
}

static void TestAtomicScopeAdditionBatch(void) {
    PXDeviceGroupFixture *manager = ScopeMetadataFixture(NO);
    NSMutableString *extension = [@"fixture.MutableExt" mutableCopy];
    NSMutableArray *ids = [@[@"fixture.installed", extension, @"fixture.installed"] mutableCopy];
    NSData *settings = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
    NSUInteger notices = gBatchNotifications, lookups = gScopeProxyLookups; __block NSUInteger writes = 0;
    gScopeProxyLookup = ^{
        CHECK([gStore capture:^NSDictionary *(NSError **error) { (void)error; return @{}; } error:NULL] != nil,
              "batch metadata callbacks run outside source gate");
        [extension setString:@"changed.by.provider"]; [ids removeAllObjects]; [ids addObject:@"unrequested"];
        CHECK(([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            NSMutableDictionary *scope = [[tx dictionaryAtPath:PXGlobalScopePath() error:error] mutableCopy];
            NSMutableDictionary *apps = [scope[@"ScopedApps"] mutableCopy]; apps[@"fixture.concurrent"] = @{ @"enabled": @YES };
            scope[@"ScopedApps"] = apps; scope[@"ConcurrentRoot"] = @YES;
            return [tx setDictionary:scope atPath:PXGlobalScopePath() error:error];
        } error:NULL]), "batch competing scope owner writes before final merge");
        // Count only the batch commit, excluding this controlled competing write.
        gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"]) writes++; };
    };
    NSError *failure = nil; BOOL saved = [manager addApplicationsToScopeAndPersist:ids error:&failure]; gStore.testCheckpoint = nil;
    NSDictionary *source = [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()];
    CHECK(saved && !failure && writes == 1 && lookups + 2 == gScopeProxyLookups && notices + 1 == gBatchNotifications &&
          source[@"ScopedApps"][@"fixture.installed"] && source[@"ScopedApps"][@"fixture.MutableExt"] && source[@"ScopedApps"][@"fixture.concurrent"] &&
          !source[@"ScopedApps"][@"changed.by.provider"] && !source[@"ScopedApps"][@"unrequested"] &&
          manager.scopedApps[@"fixture.MutableExt"] && [source[@"RootMetadata"] isEqual:@"keep"] && [source[@"ConcurrentRoot"] boolValue] &&
          [settings isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]],
          "batch freezes deduplicated case-sensitive IDs and commits all members once preserving current unrelated source");
    NSArray *requested = @[@"fixture.installed", @"fixture.MutableExt"];
    [manager seedPersistenceCaches]; NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; notices = gBatchNotifications;
    CHECK([manager addApplicationsToScopeAndPersist:requested error:NULL] && [before isEqual:BatchSnapshot()] &&
          [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
          "matching additive batch is a canonical no-write no-cache no-topic observation");
    lookups = gScopeProxyLookups; NSUInteger attempts = gStandaloneSourceAttempts;
    CHECK([manager addApplicationsToScopeAndPersist:@[] error:NULL] && [before isEqual:BatchSnapshot()] && attempts + 1 == gStandaloneSourceAttempts && lookups == gScopeProxyLookups,
          "empty additive batch validates standalone admission without metadata or writes");
    for (NSUInteger absent = 0; absent < 2; absent++) {
        manager = ScopeMetadataFixture(NO);
        if (absent) CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
        } error:NULL], "batch absent scope fixture seeded");
        before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications; id old = manager.scopedApps; __block BOOL faulted = NO;
        gStore.testCheckpoint = ^(NSString *stage) {
            if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.add-batch" format:@"source fault"]; }
        };
        failure = nil; saved = [manager addApplicationsToScopeAndPersist:requested error:&failure]; gStore.testCheckpoint = nil;
        CHECK(!saved && failure && faulted && old == manager.scopedApps && !manager.scopedApps[@"fixture.MutableExt"] &&
              [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "batch source fault preserves full old tuple or absence and all live memory without partial additions");
        CHECK([manager addApplicationsToScopeAndPersist:requested error:NULL] && manager.scopedApps[@"fixture.MutableExt"] &&
              [manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue], "batch retries all members after failed source commit");
    }
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications;
    gScopeProxyThrowAtLookup = gScopeProxyLookups + 2; failure = nil;
    CHECK(![manager addApplicationsToScopeAndPersist:requested error:&failure] && failure.code == 6046 &&
          [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications &&
          ![manager.scopedApps[@"fixture.installed"][@"enabled"] boolValue] && !manager.scopedApps[@"fixture.MutableExt"],
          "later metadata exception returns local failure before any batch source or memory publication");
    manager = ScopeMetadataFixture(NO); before = BatchSnapshot(); lookups = gScopeProxyLookups; attempts = gStandaloneSourceAttempts;
    for (id invalid in @[NSNull.null, @[@"fixture.installed", @7], @[@"fixture.installed", @"com.hydra.tlinkios"], @[@"fixture.installed", @""]]) {
        CHECK(![manager addApplicationsToScopeAndPersist:(invalid == NSNull.null ? nil : invalid) error:NULL] &&
              [before isEqual:BatchSnapshot()] && lookups == gScopeProxyLookups && attempts == gStandaloneSourceAttempts,
              "invalid batch member or self ID rejects the complete packet before admission and lookup");
    }
    __block BOOL inner = YES; failure = nil;
    saved = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"batch-outer.plist") error:error]) return NO;
        inner = [manager addApplicationsToScopeAndPersist:@[] error:NULL]; return YES;
    } error:&failure];
    CHECK(!saved && !inner && failure && [before isEqual:BatchSnapshot()] && lookups == gScopeProxyLookups,
          "empty batch cannot acknowledge nested uncommitted staging and poisons outer transaction");
    manager = ScopeMetadataFixture(NO); __block BOOL successor = NO;
    gDuringRequiredNotification = ^{
        CHECK(manager.scopedApps[@"fixture.installed"] && manager.scopedApps[@"fixture.MutableExt"], "batch notification sees all adopted members");
        successor = [manager removeApplicationFromScopeAndPersist:@"fixture.MutableExt" error:NULL];
        manager.error = [NSError errorWithDomain:@"successor" code:995 userInfo:nil];
    };
    failure = nil;
    CHECK([manager addApplicationsToScopeAndPersist:requested error:&failure] && !failure && successor && manager.error.code == 995 &&
          !manager.scopedApps[@"fixture.MutableExt"] && ![NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.MutableExt"],
          "batch acknowledgement preserves publication successor and never reapplies later members");
}
static void TestExtensionScopeWorkflowUI(void) {
    PXAppScopeToggleUIFixture *ui = [PXAppScopeToggleUIFixture new]; ui.manager = ScopeMetadataFixture(NO);
    gScopeExpandedIDs = @[@"fixture.installed", @"fixture.extension", @"fixture.extension"]; gScopeFilterSuccess = YES;
    NSUInteger filters = gScopeFilterCalls, notices = gBatchNotifications; __block BOOL faulted = NO;
    NSDictionary *before = BatchSnapshot();
    gStore.testCheckpoint = ^(NSString *stage) {
        if (!faulted && [stage isEqual:@"source-written"]) { faulted = YES; [NSException raise:@"fixture.extension-ui" format:@"source fault"]; }
    };
    BOOL saved = [ui persistScopedApplicationExtensions:@"fixture.installed" manager:ui.manager]; gStore.testCheckpoint = nil;
    CHECK(!saved && faulted && ui.errors == 1 && filters == gScopeFilterCalls && notices == gBatchNotifications && [before isEqual:BatchSnapshot()],
          "extension source failure suppresses filter sync and success receipt without partial scope");
    gScopeFilterSuccess = NO;
    CHECK(![ui persistScopedApplicationExtensions:@"fixture.installed" manager:ui.manager] && ui.presentedError.code == 6047 &&
          [ui.presentedError.localizedDescription containsString:@"Scope was saved"] && ui.manager.scopedApps[@"fixture.extension"] &&
          filters + 1 == gScopeFilterCalls && gScopeFilterObserved[@"scope"][@"ScopedApps"][@"fixture.extension"],
          "extension filter failure reports committed scope as partial and never rolls back source");
    before = BatchSnapshot(); notices = gBatchNotifications; NSUInteger errors = ui.errors; gScopeFilterSuccess = YES;
    CHECK([ui persistScopedApplicationExtensions:@"fixture.installed" manager:ui.manager] && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications &&
          filters + 2 == gScopeFilterCalls && errors == ui.errors, "extension filter retry reruns sync after source no-op without duplicate writes or topics");
    gScopeExpandedIDs = @[]; before = BatchSnapshot(); filters = gScopeFilterCalls; NSUInteger attempts = gStandaloneSourceAttempts;
    CHECK(![ui persistScopedApplicationExtensions:@"fixture.installed" manager:ui.manager] && filters == gScopeFilterCalls && attempts == gStandaloneSourceAttempts &&
          [before isEqual:BatchSnapshot()], "empty extension expansion cannot report success or invoke source and filter writers");
    NSMutableString *root = [@"fixture.installed" mutableCopy]; gScopeExpandedIDs = @[@"fixture.installed", @"fixture.OtherExt"];
    gScopeProxyLookup = ^{ [root setString:@"changed.root"]; };
    CHECK([ui persistScopedApplicationExtensions:root manager:ui.manager] && [root isEqual:@"changed.root"] &&
          [gScopeExpansionRoots[0] isEqual:@"fixture.installed"] && ui.manager.scopedApps[@"fixture.OtherExt"],
          "extension workflow freezes root identity before expansion and metadata callbacks");
    gScopeExpandedIDs = nil; gScopeFilterSuccess = YES;
}

static void TestExplicitScopeReload(void) {
    gManagerLoadRole = YES;
    PXDeviceGroupFixture *manager = ScopeMetadataFixture(NO);
    NSDictionary *desired = @{ @"fixture.reload": @{ @"enabled": @"YES", @"name": @"Reloaded", @"custom": @"keep" } };
    CHECK(SetSource(PXGlobalScopePath(), @"ScopedApps", desired), "scope reload source seeded");
    NSData *settings = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
    NSDictionary *before = BatchSnapshot(); NSUInteger notices = gBatchNotifications, lookups = gScopeProxyLookups;
    NSError *failure = nil;
    CHECK([manager reloadScopedAppsWithError:&failure] && !failure && [manager.scopedApps isEqual:desired] &&
          [manager.scopedApps isKindOfClass:NSMutableDictionary.class] && [manager.scopedApps[@"fixture.reload"] isKindOfClass:NSMutableDictionary.class] &&
          ![[manager persistenceCaches][@"spoof"] count] && ![[manager persistenceCaches][@"enabled"] count] &&
          [before isEqual:BatchSnapshot()] && notices == gBatchNotifications && lookups == gScopeProxyLookups &&
          [settings isEqual:[NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()]],
          "changed scope reload adopts typed mutable records and invalidates both decision caches without source writes or topics");
    [manager seedPersistenceCaches]; NSDictionary *cache = [manager persistenceCaches]; before = BatchSnapshot();
    [manager loadScopedApps];
    CHECK([cache isEqual:[manager persistenceCaches]] && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "matching scope reload wrapper preserves caches marker and notification count");
    manager.scopedApps[@"fixture.reload"][@"name"] = @"Memory edit";
    CHECK([[NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.reload"][@"name"] isEqual:@"Reloaded"],
          "reloaded app records are independently mutable without changing source values");
    for (NSDictionary *invalid in @[@{ @"ScopedApps": @[] }, @{ @"ScopedApps": @{ @"bad": @YES } }, @{ @"ScopedApps": @{ @"bad": @{ @"enabled": @[] } } }]) {
        CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx setDictionary:invalid atPath:PXGlobalScopePath() error:error];
        } error:NULL], "malformed scope reload structure seeded");
        [manager seedPersistenceCaches]; id old = manager.scopedApps; id record = manager.scopedApps[@"fixture.reload"];
        cache = [manager persistenceCaches]; before = BatchSnapshot(); failure = nil;
        CHECK(![manager reloadScopedAppsWithError:&failure] && failure.code == 6039 && manager.scopedApps == old &&
              manager.scopedApps[@"fixture.reload"] == record && [cache isEqual:[manager persistenceCaches]] && [before isEqual:BatchSnapshot()],
              "malformed scope structures preserve exact live map records caches and source tuple");
    }
    manager = ScopeMetadataFixture(NO);
    NSData *saved = [NSData dataWithContentsOfFile:PXGlobalScopePath()]; NSDictionary *clean = BatchSnapshot();
    NSArray *badBytes = @[[@"malformed scope" dataUsingEncoding:NSUTF8StringEncoding],
        [NSPropertyListSerialization dataWithPropertyList:@[@"wrong root"] format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL]];
    for (NSData *bytes in badBytes) {
        @try {
            CHECK([bytes writeToFile:PXGlobalScopePath() atomically:YES], "scope reload malformed bytes seeded");
            [manager seedPersistenceCaches]; id old = manager.scopedApps; cache = [manager persistenceCaches]; before = BatchSnapshot(); failure = nil;
            CHECK(![manager reloadScopedAppsWithError:&failure] && failure && manager.scopedApps == old &&
                  [cache isEqual:[manager persistenceCaches]] && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
                  "malformed or non-dictionary plist never becomes a successful empty reload");
        } @finally { CHECK([saved writeToFile:PXGlobalScopePath() atomically:YES], "scope reload teardown restores exact source bytes"); }
        CHECK([clean isEqual:BatchSnapshot()], "scope reload malformed teardown preserves original marker and tuple");
    }
    before = BatchSnapshot(); id old = manager.scopedApps; cache = [manager persistenceCaches];
    gFailNextToggleVerificationCapture = YES; failure = nil;
    CHECK(![manager reloadScopedAppsWithError:&failure] && failure && manager.scopedApps == old &&
          [cache isEqual:[manager persistenceCaches]] && [before isEqual:BatchSnapshot()], "failed scope capture retains memory and caches");
    NSUInteger reads = gVerificationSourceReads; __block BOOL inner = YES; failure = nil;
    BOOL outer = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"reload-outer.plist") error:error]) return NO;
        inner = [manager reloadScopedAppsWithError:NULL]; return YES;
    } error:&failure];
    CHECK(!outer && !inner && failure && manager.scopedApps == old && reads == gVerificationSourceReads && [before isEqual:BatchSnapshot()],
          "nested manager reload rejects before decoding and poisons ignored outer staging");
    __block BOOL attempted = NO, rejected = NO;
    gDuringVerificationRead = ^(NSString *path) {
        (void)path; attempted = YES;
        rejected = ![gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx setDictionary:@{} atPath:PXGlobalScopePath() error:error];
        } error:NULL];
    };
    CHECK([manager reloadScopedAppsWithError:NULL], "scope capture reload succeeds during rejected writer probe"); gDuringVerificationRead = nil;
    CHECK(attempted && rejected && [before isEqual:BatchSnapshot()], "manager scope decoder runs under source capture and rejects interleaved writer");
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
    } error:NULL], "scope reload missing file seeded");
    [manager seedPersistenceCaches]; before = BatchSnapshot();
    CHECK([manager reloadScopedAppsWithError:NULL] && !manager.scopedApps.count && ![[manager persistenceCaches][@"spoof"] count] &&
          ![[manager persistenceCaches][@"enabled"] count] &&
          [before isEqual:BatchSnapshot()] && ![NSFileManager.defaultManager fileExistsAtPath:PXGlobalScopePath()],
          "missing scope retains legacy empty policy without materializing source file");
    [manager seedPersistenceCaches]; cache = [manager persistenceCaches];
    CHECK([manager reloadScopedAppsWithError:NULL] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
          "matching missing scope reload does not repeatedly invalidate caches or notify");
    manager = ScopeMetadataFixture(NO);
    CHECK(SetSource(PXGlobalScopePath(), @"ScopedApps", desired), "injected reload changed scope seeded");
    reads = gVerificationSourceReads;
    NSUInteger captures = gVerificationCaptures, attempts = gStandaloneSourceAttempts; old = manager.scopedApps; cache = [manager persistenceCaches];
    gManagerLoadRole = NO;
    @try {
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        failure = [NSError errorWithDomain:@"stale" code:1 userInfo:nil];
        CHECK([manager reloadScopedAppsWithError:&failure] && !failure && manager.scopedApps == old && reads == gVerificationSourceReads &&
              captures == gVerificationCaptures && attempts == gStandaloneSourceAttempts && [cache isEqual:[manager persistenceCaches]],
              "RootHide injected scope reload still exits before decoder recovery capture or cache work");
#else
        CHECK([manager reloadScopedAppsWithError:NULL] && captures == gVerificationCaptures && attempts == gStandaloneSourceAttempts &&
              reads + 1 == gVerificationSourceReads && [manager.scopedApps isEqual:desired] &&
              ![[manager persistenceCaches][@"spoof"] count] && ![[manager persistenceCaches][@"enabled"] count],
              "rootful legacy reader uses bounded decode without source owner recovery or capture");
        [manager seedPersistenceCaches];
        saved = [NSData dataWithContentsOfFile:PXGlobalScopePath()]; old = manager.scopedApps; cache = [manager persistenceCaches];
        @try {
            CHECK([[@"malformed legacy scope" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:PXGlobalScopePath() atomically:YES], "legacy reload malformed file seeded");
            failure = nil;
            CHECK(![manager reloadScopedAppsWithError:&failure] && failure && old == manager.scopedApps &&
                  [cache isEqual:[manager persistenceCaches]] && captures == gVerificationCaptures && attempts == gStandaloneSourceAttempts,
                  "rootful legacy malformed file preserves memory and caches without escalating to owner APIs");
        } @finally { CHECK([saved writeToFile:PXGlobalScopePath() atomically:YES], "legacy reload teardown restores exact bytes"); }
#endif
    } @finally { gManagerLoadRole = YES; }
}

static void TestApplicationEnabledCacheOwnership(void) {
    gManagerLoadRole = YES;
    __weak NSMutableDictionary *released = nil;
    @autoreleasepool {
        PXAppEnabledInitFixture *one = [PXAppEnabledInitFixture new], *two = [PXAppEnabledInitFixture new];
        CHECK([one.appEnabledCache isKindOfClass:NSMutableDictionary.class] && one.appEnabledCache != two.appEnabledCache &&
              !one.appEnabledLastReloadTime && !two.appEnabledLastLoggedBundleID,
              "exact manager constructor owns separate initialized reader state");
        released = one.appEnabledCache;
    }
    CHECK(released == nil, "enabled cache lifetime follows its manager without static retention");
    PXDeviceGroupFixture *one = [PXDeviceGroupFixture new], *two = [PXDeviceGroupFixture new];
    one.scopedApps[@"fixture.cache"] = [@{ @"enabled": @YES } mutableCopy];
    two.scopedApps[@"fixture.cache"] = [@{ @"enabled": @NO } mutableCopy];
    NSUInteger reads = gVerificationSourceReads, captures = gVerificationCaptures, attempts = gStandaloneSourceAttempts;
    CHECK([one isApplicationEnabled:@"fixture.cache"] && ![two isApplicationEnabled:@"fixture.cache"] &&
          [one isApplicationEnabled:@"fixture.cache"] && ![two isApplicationEnabled:@"fixture.cache"] &&
          one.appEnabledCache != two.appEnabledCache && reads == gVerificationSourceReads && captures == gVerificationCaptures && attempts == gStandaloneSourceAttempts,
          "same bundle ID keeps independent cached decisions for different manager scope views");
    NSDictionary *before = [one.appEnabledCache copy]; NSString *logged = one.appEnabledLastLoggedBundleID;
    NSUInteger snapshots = gAppEnabledSnapshotCaptures;
    CHECK(![one isApplicationEnabled:nil] && ![one isApplicationEnabled:@""] && ![one isApplicationEnabled:(id)@1] &&
          [before isEqual:one.appEnabledCache] && [logged isEqual:one.appEnabledLastLoggedBundleID] &&
          reads == gVerificationSourceReads && attempts == gStandaloneSourceAttempts && snapshots == gAppEnabledSnapshotCaptures,
          "invalid enabled-reader IDs fail before cache logging reload or snapshot work");
    one.scopedApps[@"fixture.cache"][@"enabled"] = @NO;
    CHECK([one isApplicationEnabled:@"fixture.cache"], "fresh enabled cache retains existing thirty second policy");
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    one.appEnabledCache[@"fixture.cache"] = @{ @"enabled": @YES, @"timestamp": @(now - 31.0) };
    CHECK(![one isApplicationEnabled:@"fixture.cache"] && ![two isApplicationEnabled:@"fixture.cache"],
          "expired enabled cache rechecks its own scope without borrowing sibling values");
    CHECK(![one isApplicationEnabled:@"com.hydra.tlinkios"], "enabled reader retains exact self-app exclusion");
    one.scopedApps[@"fixture.Case"] = [@{ @"enabled": @"YES" } mutableCopy];
    one.appEnabledLastReloadTime = now;
    CHECK([one isApplicationEnabled:@"fixture.case"], "enabled reader retains case insensitive fallback and string scalar policy");

    PXDeviceGroupFixture *seed = ScopeMetadataFixture(NO);
    (void)seed;
    one = [PXDeviceGroupFixture new]; two = [PXDeviceGroupFixture new];
    reads = gVerificationSourceReads; captures = gVerificationCaptures;
    NSUInteger notices = gBatchNotifications;
    CHECK([one isApplicationEnabled:@"fixture.unresolved"] && [two isApplicationEnabled:@"fixture.unresolved"] &&
          reads + 2 == gVerificationSourceReads && captures + 2 == gVerificationCaptures &&
          one.appEnabledLastReloadTime > 0 && two.appEnabledLastReloadTime > 0 && notices == gBatchNotifications,
          "each manager gets its own first miss reload instead of sharing another instance throttle");
    reads = gVerificationSourceReads;
    CHECK(![one isApplicationEnabled:@"fixture.missing.one"] && ![one isApplicationEnabled:@"fixture.missing.two"] &&
          ![two isApplicationEnabled:@"fixture.missing.three"] && reads == gVerificationSourceReads,
          "different negative keys retain the sixty second reload throttle within each manager");
    one = [PXDeviceGroupFixture new]; reads = gVerificationSourceReads;
    gFailNextToggleVerificationCapture = YES;
    CHECK(![one isApplicationEnabled:@"fixture.failed.reload"] && one.appEnabledLastReloadTime > 0 &&
          ![one isApplicationEnabled:@"fixture.failed.next"] && reads == gVerificationSourceReads,
          "failed manager reload still consumes only its own existing reload interval");
    two = [PXDeviceGroupFixture new];
    CHECK([two isApplicationEnabled:@"fixture.unresolved"] && reads + 1 == gVerificationSourceReads,
          "one manager reload failure cannot suppress another manager first reload");

    one = ScopeMetadataFixture(NO); two = [PXDeviceGroupFixture new];
    CHECK([two reloadScopedAppsWithError:NULL] && ![one isApplicationEnabled:@"fixture.installed"] && ![two isApplicationEnabled:@"fixture.installed"],
          "writer invalidation reader caches seeded");
    NSDictionary *otherCache = [two.appEnabledCache copy];
    CHECK([one setApplicationEnabledAndPersist:YES forBundleID:@"fixture.installed" error:NULL] && !one.appEnabledCache.count &&
          [otherCache isEqual:two.appEnabledCache] && [one isApplicationEnabled:@"fixture.installed"] && ![two isApplicationEnabled:@"fixture.installed"],
          "scope writer invalidates its owner cache without reinterpreting another manager local view");
    CHECK([two reloadScopedAppsWithError:NULL] && !two.appEnabledCache.count && [two isApplicationEnabled:@"fixture.installed"],
          "explicit sibling reload adopts canonical change and invalidates its own stale decision");
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    NSDictionary *runtime = @{ @"schemaVersion": @1, @"globalScope": @{ @"ScopedApps": @{
        @"fixture.cache": @{ @"enabled": @YES }, @"fixture.Case": @{ @"enabled": @"YES" }, @"fixture.bad": @[],
        @"fixture.scalar": @{ @"enabled": @[] } } } };
    gAppEnabledReadView = [[PXRuntimeReadSnapshot alloc] initWithPropertyList:runtime readerGeneration:1];
    one = [PXDeviceGroupFixture new]; one.scopedApps[@"fixture.cache"] = [@{ @"enabled": @NO } mutableCopy];
    one.appEnabledCache[@"fixture.cache"] = @{ @"enabled": @NO, @"timestamp": @(NSDate.date.timeIntervalSince1970) };
    before = [one.appEnabledCache copy]; reads = gVerificationSourceReads; captures = gVerificationCaptures;
    attempts = gStandaloneSourceAttempts; snapshots = gAppEnabledSnapshotCaptures;
    gManagerLoadRole = NO;
    @try {
        CHECK([one isApplicationEnabled:@"fixture.cache"] && [one isApplicationEnabled:@"fixture.case"] &&
              ![one isApplicationEnabled:@"fixture.bad"] && ![one isApplicationEnabled:@"fixture.scalar"] &&
              ![one isApplicationEnabled:@"fixture.absent"] && ![one isApplicationEnabled:@"com.hydra.tlinkios"] &&
              [before isEqual:one.appEnabledCache] && !one.appEnabledLastReloadTime && !one.appEnabledLastLoggedBundleID &&
              reads == gVerificationSourceReads && captures == gVerificationCaptures && attempts == gStandaloneSourceAttempts &&
              snapshots + 5 == gAppEnabledSnapshotCaptures,
              "RootHide injected enabled reader keeps snapshot authority before owner cache throttle and file paths");
        snapshots = gAppEnabledSnapshotCaptures;
        CHECK(![one isApplicationEnabled:nil] && ![one isApplicationEnabled:(id)@[]] && snapshots == gAppEnabledSnapshotCaptures,
              "RootHide invalid IDs do not capture snapshots or mutate instance state");
    } @finally { gManagerLoadRole = YES; gAppEnabledReadView = nil; }
#endif
}

static void TestScopeDecisionReaderPackets(void) {
    gManagerLoadRole = YES;
    PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new];
    manager.appEnabledLastReloadTime = NSDate.date.timeIntervalSince1970;
    manager.scopedApps[@"fixture.packet"] = [@{ @"enabled": @YES } mutableCopy];
    manager.scopedApps[@"fixture.packet_timestamp"] = [@{ @"enabled": @NO } mutableCopy];
    NSUInteger reads = gVerificationSourceReads, captures = gVerificationCaptures, attempts = gStandaloneSourceAttempts, notices = gBatchNotifications;
    for (NSUInteger i = 0; i < 3; i++)
        CHECK([manager shouldSpoofForBundle:@"fixture.packet"] && ![manager shouldSpoofForBundle:@"fixture.packet_timestamp"],
              "spoof decisions and dates never collide with another accepted caller ID");
    CHECK(manager.spoofCache.count == 2 && [manager.spoofCache[@"fixture.packet"] isKindOfClass:NSDictionary.class] &&
          [manager.spoofCache[@"fixture.packet"][@"timestamp"] isKindOfClass:NSDate.class],
          "spoof cache owns one typed packet per ID without derived timestamp keys");
    manager.scopedApps[@"fixture.packet"][@"enabled"] = @NO;
    CHECK([manager shouldSpoofForBundle:@"fixture.packet"], "spoof packet retains fresh thirty second cached decision");
    manager.spoofCache[@"fixture.packet"] = @{ @"enabled": @YES, @"timestamp": [NSDate dateWithTimeIntervalSinceNow:-31.0] };
    CHECK(![manager shouldSpoofForBundle:@"fixture.packet"], "expired spoof packet recomputes current local scope");
    manager.spoofCache[@"fixture.packet"] = @{ @"enabled": @YES, @"timestamp": [NSDate dateWithTimeIntervalSinceNow:3600] };
    manager.appEnabledCache[@"fixture.packet"] = @{ @"enabled": @YES, @"timestamp": @(NSDate.date.timeIntervalSince1970 + 3600) };
    CHECK(![manager shouldSpoofForBundle:@"fixture.packet"] && ![manager isApplicationEnabled:@"fixture.packet"],
          "future decision dates cannot preserve stale positive scope after wall clock rollback");
    manager.scopedApps[@"fixture.packet"][@"enabled"] = @YES;
    manager.spoofCache[@"fixture.packet"] = @{ @"enabled": @NO, @"timestamp": [NSDate dateWithTimeIntervalSinceNow:3600] };
    manager.appEnabledCache[@"fixture.packet"] = @{ @"enabled": @NO, @"timestamp": @(NSDate.date.timeIntervalSince1970 + 3600) };
    CHECK([manager shouldSpoofForBundle:@"fixture.packet"] && [manager isApplicationEnabled:@"fixture.packet"],
          "future negative decisions cannot hide newly enabled direct scope");
    manager.scopedApps[@"fixture.packet"][@"enabled"] = @NO;
    NSArray *badPackets = @[@YES, @[], NSNull.null, @{ @"enabled": @YES },
        @{ @"enabled": @YES, @"timestamp": @1 }, @{ @"enabled": @[], @"timestamp": NSDate.date }];
    for (id packet in badPackets) {
        manager.spoofCache[@"fixture.packet"] = packet;
        CHECK(![manager shouldSpoofForBundle:@"fixture.packet"] && [manager.spoofCache[@"fixture.packet"][@"timestamp"] isKindOfClass:NSDate.class] &&
              [manager.spoofCache[@"fixture.packet"][@"enabled"] isKindOfClass:NSNumber.class],
              "malformed or legacy spoof packets miss safely and are replaced by current decisions");
    }
    NSArray *badEnabledPackets = @[@YES, @[], NSNull.null, @{ @"enabled": @YES, @"timestamp": NSDate.date },
        @{ @"enabled": @[], @"timestamp": @(NSDate.date.timeIntervalSince1970) }];
    for (id packet in badEnabledPackets) {
        manager.appEnabledCache[@"fixture.packet"] = packet;
        CHECK(![manager isApplicationEnabled:@"fixture.packet"] &&
              [manager.appEnabledCache[@"fixture.packet"][@"enabled"] isKindOfClass:NSNumber.class] &&
              [manager.appEnabledCache[@"fixture.packet"][@"timestamp"] isKindOfClass:NSNumber.class],
              "malformed enabled packets never reach unsupported scalar selectors");
    }
    for (id invalid in @[@YES, @[], NSNull.null, @{ @"enabled": @[] }, @{ @"enabled": NSNull.null }]) {
        manager.scopedApps[@"fixture.invalid"] = invalid;
        [manager.spoofCache removeAllObjects]; [manager.appEnabledCache removeAllObjects];
        CHECK(![manager shouldSpoofForBundle:@"fixture.invalid"] && ![manager isApplicationEnabled:@"fixture.invalid"],
              "malformed direct scope record or flag fails closed in both manager readers");
    }
    manager.scopedApps = [@{ @"fixture.Case": @{ @"enabled": @"YES" }, @1: @{ @"enabled": @YES } } mutableCopy];
    [manager.spoofCache removeAllObjects]; [manager.appEnabledCache removeAllObjects];
    CHECK([manager isApplicationEnabled:@"fixture.case"] && ![manager shouldSpoofForBundle:@"fixture.case"],
          "case fallback skips malformed keys while exact spoof lookup keeps its existing policy");
    for (id root in @[@YES, @[], NSNull.null]) {
        manager.scopedApps = root;
        [manager.spoofCache removeAllObjects]; [manager.appEnabledCache removeAllObjects];
        CHECK(![manager shouldSpoofForBundle:@"fixture.invalid.root"] && ![manager isApplicationEnabled:@"fixture.invalid.root"] &&
              ![manager isExtensionEnabled:@"fixture.invalid.root"], "non dictionary local scope cannot reach unsafe subscripting or enumeration");
    }
    manager.scopedApps = [NSMutableDictionary dictionary]; [manager.spoofCache removeAllObjects];
    manager.scopedApps[@"fixture.parent"] = @{ @"enabled": @"YES", @"extensionPattern": @"fixture.parent.*" };
    CHECK([manager isExtensionEnabled:@"fixture.parent.child"] && [manager shouldSpoofForBundle:@"fixture.parent.child"] &&
          [manager isExtensionEnabled:@"FIXTURE.PARENTSuffix"], "extension matching preserves existing case insensitive and permissive wildcard conversion");
    manager.scopedApps[@"fixture.parent.child"] = @[]; [manager.spoofCache removeAllObjects];
    CHECK(![manager shouldSpoofForBundle:@"fixture.parent.child"], "present malformed direct member cannot fall through to an enabled extension pattern");
    manager.scopedApps[@"com.hydra.tlinkios"] = @{ @"enabled": @YES };
    CHECK([manager shouldSpoofForBundle:@"com.hydra.tlinkios"] && ![manager isExtensionEnabled:@"com.hydra.tlinkios"] &&
          ![manager isExtensionEnabled:@"com.apple.fixture"], "direct spoof policy and extension self system exclusions remain distinct");
    CHECK([manager isBundleIDMatch:@"" withPattern:@""] && [manager isBundleIDMatch:@"FIXTURE.Parent" withPattern:@"fixture.parent"] &&
          ![manager isBundleIDMatch:@"fixtureXparent" withPattern:@"fixture.parent"] && ![manager isBundleIDMatch:@"anything" withPattern:@"["],
          "regex helper keeps empty exact dot case and invalid regex behavior");
    NSDictionary *cache = [manager.spoofCache copy]; NSUInteger snapshots = gAppEnabledSnapshotCaptures;
    CHECK(![manager shouldSpoofForBundle:nil] && ![manager shouldSpoofForBundle:@""] && ![manager shouldSpoofForBundle:(id)@1] &&
          ![manager isExtensionEnabled:nil] && ![manager isExtensionEnabled:@""] && ![manager isExtensionEnabled:(id)@[]] &&
          ![manager isBundleIDMatch:(id)@1 withPattern:@"fixture"] && ![manager isBundleIDMatch:@"fixture" withPattern:(id)@[]] &&
          [cache isEqual:manager.spoofCache] && snapshots == gAppEnabledSnapshotCaptures,
          "scope helper invalid IDs reject before cache snapshot or string operations");
    CHECK(reads == gVerificationSourceReads && captures == gVerificationCaptures && attempts == gStandaloneSourceAttempts && notices == gBatchNotifications,
          "scope reader packet and shape checks add no file source writes or notifications");
    manager = ScopeMetadataFixture(NO);
    CHECK(![manager shouldSpoofForBundle:@"fixture.installed"] && manager.spoofCache.count == 2,
          "scope writer invalidation starts with prior fixture cache and fresh spoof packet");
    CHECK([manager setApplicationEnabledAndPersist:YES forBundleID:@"fixture.installed" error:NULL] && !manager.spoofCache.count &&
          [manager shouldSpoofForBundle:@"fixture.installed"], "existing source writer clears new spoof packets before subsequent decisions");
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    NSDictionary *runtime = @{ @"schemaVersion": @1, @"globalScope": @{ @"ScopedApps": @{
        @"fixture.direct": @{ @"enabled": @YES }, @"fixture.parent": @{ @"enabled": @YES, @"extensionPattern": @"fixture.parent.*" },
        @"fixture.bad": @[], @"fixture.parent.blocked": @{ @"enabled": @[] } } } };
    gAppEnabledReadView = [[PXRuntimeReadSnapshot alloc] initWithPropertyList:runtime readerGeneration:1];
    manager = [PXDeviceGroupFixture new];
    manager.scopedApps[@"fixture.direct"] = @{ @"enabled": @NO };
    manager.spoofCache[@"fixture.direct"] = @{ @"enabled": @NO, @"timestamp": NSDate.date };
    cache = [manager.spoofCache copy]; reads = gVerificationSourceReads; captures = gVerificationCaptures; attempts = gStandaloneSourceAttempts;
    gManagerLoadRole = NO;
    @try {
        CHECK([manager shouldSpoofForBundle:@"fixture.direct"] && [manager shouldSpoofForBundle:@"fixture.parent.child"] &&
              ![manager shouldSpoofForBundle:@"fixture.bad"] && ![manager shouldSpoofForBundle:@"fixture.parent.blocked"] &&
              [manager isExtensionEnabled:@"fixture.parent.child"] && [cache isEqual:manager.spoofCache],
              "RootHide spoof and extension readers keep snapshot authority over stale local packets and scope");
        manager.spoofCache[@"fixture.direct"] = @{ @"enabled": @YES, @"timestamp": NSDate.date };
        cache = [manager.spoofCache copy];
        NSDictionary *broken = @{ @"schemaVersion": @1, @"globalScope": @{ @"ScopedApps": @[] } };
        gAppEnabledReadView = [[PXRuntimeReadSnapshot alloc] initWithPropertyList:broken readerGeneration:2];
        CHECK(![manager shouldSpoofForBundle:@"fixture.direct"] && ![manager isExtensionEnabled:@"fixture.parent.child"] &&
              [cache isEqual:manager.spoofCache], "malformed injected scope fails closed without reviving local spoof cache");
        snapshots = gAppEnabledSnapshotCaptures;
        CHECK(![manager shouldSpoofForBundle:(id)@1] && ![manager isExtensionEnabled:(id)@1] && snapshots == gAppEnabledSnapshotCaptures &&
              reads == gVerificationSourceReads && captures == gVerificationCaptures && attempts == gStandaloneSourceAttempts,
              "RootHide scope helper guards and snapshot paths never enter owner source I O");
    } @finally { gManagerLoadRole = YES; gAppEnabledReadView = nil; }
#endif
}

static PXDeviceGroupFixture *ReplacementPreparationFixture(void) {
    gScopeProxyMissingClass = gScopeProxyMissingFactory = gScopeProxyMissingName = gScopeProxyMissingVersion = gScopeProxyMissingBuild = NO;
    gScopeProxyBadName = gScopeProxyBadType = gScopeProxyBadBuild = gScopeProxyNilValues = gScopeProxyThrowingGetter = NO;
    gScopeProxyThrowAtLookup = 0; gScopeProxyLookup = nil;
    return ScopeReplacementFixture();
}
static void TestReplacementPreparationAdmission(void) {
    NSArray *newIDs = @[@"fixture.installed", @"fixture.helper"];
    NSArray *mixedIDs = @[@"fixture.installed", @"fixture.old"];
    for (NSUInteger mode = 0; mode < 9; mode++) {
        PXDeviceGroupFixture *manager = ReplacementPreparationFixture();
        gScopeProxyMissingClass = mode == 0; gScopeProxyMissingFactory = mode == 1; gScopeProxyMissingName = mode == 2;
        gScopeProxyMissingVersion = mode == 3; gScopeProxyMissingBuild = mode == 4; gScopeProxyNilValues = mode == 5;
        gScopeProxyBadName = mode == 6; gScopeProxyBadType = mode == 7; gScopeProxyBadBuild = mode == 8;
        NSUInteger classes = gScopeProxyClassLookups, lookups = gScopeProxyLookups, kvc = gScopeKVCCalls;
        __block NSUInteger writes = 0; gStore.testCheckpoint = ^(NSString *stage) { if ([stage isEqual:@"source-written"]) writes++; };
        BOOL success = [manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]]; gStore.testCheckpoint = nil;
        NSDictionary *record = manager.scopedApps[@"fixture.installed"];
        NSString *name = mode == 0 || mode == 1 || mode == 2 || mode == 6 ? @"fixture.installed" : @"Installed";
        NSString *version = mode < 2 ? @"Helper/Extension" : (mode == 3 || mode == 5 || mode == 7 ? @"Unknown" : @"1.2");
        NSString *build = mode < 2 || mode == 4 || mode == 5 || mode == 8 ? @"Unknown" : @"12";
        CHECK(success && writes == 1 && [record[@"name"] isEqual:name] && [record[@"version"] isEqual:version] && [record[@"build"] isEqual:build] &&
              [record[@"enabled"] boolValue] && classes + 1 == gScopeProxyClassLookups && lookups + (mode < 2 ? 0 : 1) == gScopeProxyLookups && kvc == gScopeKVCCalls,
              "replacement optional class factory getters and metadata types preserve fallback values without KVC");
    }
    PXDeviceGroupFixture *manager = ReplacementPreparationFixture();
    NSUInteger classes = gScopeProxyClassLookups, lookups = gScopeProxyLookups;
    gScopeProxyMissingClass = YES;
    CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.old"]] && classes == gScopeProxyClassLookups && lookups == gScopeProxyLookups &&
          [manager.scopedApps[@"fixture.old"][@"custom"] isEqual:@"keep"], "retained replacement records need no private class or factory lookup");

    manager = ReplacementPreparationFixture();
    NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; id old = manager.scopedApps;
    classes = gScopeProxyClassLookups; lookups = gScopeProxyLookups; NSUInteger notices = gBatchNotifications;
    __block BOOL inner = YES; NSError *failure = nil;
    BOOL outer = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"replacement-outer.plist") error:error]) return NO;
        inner = [manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]]; return YES;
    } error:&failure];
    CHECK(!outer && !inner && failure && classes == gScopeProxyClassLookups && lookups == gScopeProxyLookups && manager.scopedApps == old &&
          [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
          "replacement nested admission poisons ignored outer staging before metadata lookup or live effects");
    for (NSUInteger mode = 0; mode < 2; mode++) {
        manager = ReplacementPreparationFixture(); old = manager.scopedApps; before = BatchSnapshot(); cache = [manager persistenceCaches]; notices = gBatchNotifications;
        gScopeProxyThrowAtLookup = mode == 0 ? gScopeProxyLookups + 2 : 0; gScopeProxyThrowingGetter = mode == 1;
        CHECK(![manager replaceApplicationScopeWithBundleIDs:newIDs] && manager.error.code == 6048 && manager.scopedApps == old &&
              [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "late factory or getter exceptions fail replacement before source staging memory adoption and notification");
    }
    manager = ReplacementPreparationFixture();
    classes = gScopeProxyClassLookups; __block BOOL outside = NO;
    gScopeProxyLookup = ^{
        outside = [gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
            return [tx setDictionary:@{ @"provider": @YES } atPath:Path(gRoot, @"replacement-provider.plist") error:error];
        } error:NULL];
    };
    CHECK([manager replaceApplicationScopeWithBundleIDs:newIDs] && outside && classes + 1 == gScopeProxyClassLookups,
          "replacement metadata callbacks run outside source gate with one lazy class lookup for all new IDs");

    manager = ReplacementPreparationFixture();
    NSMutableString *name = [@"Frozen name" mutableCopy]; NSMutableArray *notes = [@[@"frozen"] mutableCopy];
    manager.scopedApps[@"fixture.old"][@"name"] = name; manager.scopedApps[@"fixture.old"][@"notes"] = notes;
    gScopeProxyLookup = ^{ [name setString:@"Changed name"]; [notes addObject:@"changed"]; [manager.scopedApps removeObjectForKey:@"fixture.old"]; };
    CHECK([manager replaceApplicationScopeWithBundleIDs:mixedIDs] &&
          [manager.scopedApps[@"fixture.old"][@"name"] isEqual:@"Frozen name"] && [manager.scopedApps[@"fixture.old"][@"notes"] count] == 1 &&
          [manager.scopedApps[@"fixture.old"][@"custom"] isEqual:@"keep"] && [name isEqual:@"Changed name"],
          "replacement freezes retained nested metadata before callbacks even when a later requested live record is removed");
    manager = ReplacementPreparationFixture();
    manager.scopedApps[@"fixture.old"][@"enabled"] = (id)@[]; manager.scopedApps[@"fixture.old"][@"bundleID"] = @7;
    manager.scopedApps[@"unrequested.invalid"] = @YES;
    CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.old"]] && [manager.scopedApps[@"fixture.old"][@"enabled"] boolValue] &&
          [manager.scopedApps[@"fixture.old"][@"bundleID"] isEqual:@"fixture.old"] && !manager.scopedApps[@"unrequested.invalid"],
          "replacement still repairs fields replaced by intent and ignores dropped malformed local members");
    manager = ReplacementPreparationFixture(); old = manager.scopedApps; before = BatchSnapshot(); cache = [manager persistenceCaches]; classes = gScopeProxyClassLookups;
    manager.scopedApps[@"fixture.old"][@"nonplist"] = [NSObject new];
    CHECK(![manager replaceApplicationScopeWithBundleIDs:mixedIDs] && manager.scopedApps == old && manager.error &&
          classes == gScopeProxyClassLookups && [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]],
          "invalid retained metadata rejects before private lookup without altering canonical source or live map");
    manager = ReplacementPreparationFixture();
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx setDictionary:@{ @"ScopedApps": @[] } atPath:PXGlobalScopePath() error:error];
    } error:NULL], "replacement malformed canonical schema seeded");
    CHECK([manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]] &&
          [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()][@"ScopedApps"][@"fixture.installed"],
          "replacement admission keeps full replacement repair of a decodable malformed canonical schema");

    manager = ReplacementPreparationFixture(); NSData *saved = [NSData dataWithContentsOfFile:PXGlobalScopePath()];
    @try {
        CHECK([[@"malformed canonical replacement" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:PXGlobalScopePath() atomically:YES], "replacement undecodable bytes seeded");
        before = BatchSnapshot(); old = manager.scopedApps; classes = gScopeProxyClassLookups; lookups = gScopeProxyLookups;
        CHECK(![manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]] && manager.error.code == 4006 && manager.scopedApps == old &&
              classes == gScopeProxyClassLookups && lookups == gScopeProxyLookups && [before isEqual:BatchSnapshot()],
              "undecodable canonical replacement fails before private metadata while preserving source error code");
    } @finally { CHECK([saved writeToFile:PXGlobalScopePath() atomically:YES], "replacement corrupt source teardown restores exact bytes"); }
    manager = ReplacementPreparationFixture(); manager.scopedApps = (id)NSNull.null; before = BatchSnapshot(); classes = gScopeProxyClassLookups;
    CHECK(![manager replaceApplicationScopeWithBundleIDs:@[@"fixture.installed"]] && manager.error.code == 6040 && classes == gScopeProxyClassLookups &&
          [before isEqual:BatchSnapshot()], "non dictionary local replacement map rejects selected IDs before lookup");
    CHECK([manager replaceApplicationScopeWithBundleIDs:nil] && !manager.scopedApps.count && classes == gScopeProxyClassLookups,
          "empty replacement retains clear policy and safely adopts after a malformed old local root");
    (void)ReplacementPreparationFixture();
}

static void TestScopeInfoExportOwnership(void) {
    PXDeviceGroupFixture *manager = ScopeMetadataFixture(NO);
    NSMutableString *name = [@"Original name" mutableCopy];
    NSMutableArray *items = [@[@"initial"] mutableCopy];
    NSMutableData *data = [[@"abc" dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    NSMutableDictionary *nested = [@{ @"items": items, @"data": data } mutableCopy];
    manager.scopedApps = [@{
        @"fixture.Mixed": [@{ @"name": name, @"enabled": @"YES", @"installed": @YES, @"bundleID": @"raw.ID",
            @"originalBundleID": @"Fixture.Original", @"nested": nested } mutableCopy],
        @"fixture.disabled": [@{ @"enabled": @NO, @"installed": @"NO" } mutableCopy],
        @"fixture.empty-record": [NSMutableDictionary dictionary],
        @"fixture.empty-original": [@{ @"bundleID": @"raw.empty", @"originalBundleID": @"" } mutableCopy],
        @"": [@{ @"name": @"Empty key" } mutableCopy]
    } mutableCopy];
    NSError *sentinel = [NSError errorWithDomain:@"fixture.export" code:91 userInfo:nil]; manager.error = sentinel;
    NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches];
    NSUInteger reads = gVerificationSourceReads, captures = gVerificationCaptures, attempts = gStandaloneSourceAttempts;
    NSUInteger notices = gBatchNotifications, classes = gScopeProxyClassLookups, snapshots = gAppEnabledSnapshotCaptures;
    NSMutableDictionary *one = (id)[manager getApplicationInfo:@"fixture.Mixed"];
    NSMutableDictionary *all = (id)[manager getApplicationInfo:nil];
    NSMutableDictionary *display = all[@"fixture.Mixed"];
    CHECK([one isKindOfClass:NSMutableDictionary.class] && [all isKindOfClass:NSMutableDictionary.class] && [display isKindOfClass:NSMutableDictionary.class] &&
          [one[@"bundleID"] isEqual:@"raw.ID"] && [display[@"bundleID"] isEqual:@"Fixture.Original"] && !all[@"Fixture.Original"] &&
          [one[@"enabled"] isEqual:@"YES"] && [all[@"fixture.disabled"][@"enabled"] isEqual:@NO] && [all[@"fixture.disabled"][@"installed"] isEqual:@"NO"] &&
          [all[@"fixture.empty-original"][@"bundleID"] isEqual:@""] && all[@"fixture.empty-record"] && [manager getApplicationInfo:@""] &&
          [all[@"fixture.Mixed"][@"nested"][@"data"] isEqual:data],
          "info exports preserve mutable map records raw flags unknown fields exact keys and single versus bulk display projection");
    [name setString:@"Manager newer"]; [items addObject:@"new"]; [data appendData:[@"d" dataUsingEncoding:NSUTF8StringEncoding]];
    CHECK([one[@"name"] isEqual:@"Original name"] && [display[@"name"] isEqual:@"Original name"] &&
          [one[@"nested"][@"items"] count] == 1 && [display[@"nested"][@"items"] count] == 1 &&
          [one[@"nested"][@"data"] length] == 3 && [display[@"nested"][@"data"] length] == 3,
          "single and bulk exports detach nested strings containers and data from later manager mutation");
    one[@"name"] = @"Caller one"; display[@"name"] = @"Caller bulk";
    NSMutableDictionary *editedNested = [one[@"nested"] isKindOfClass:NSMutableDictionary.class] ? one[@"nested"] : [one[@"nested"] mutableCopy];
    editedNested[@"items"] = @[@"caller"];
    one[@"nested"] = editedNested; [all removeObjectForKey:@"fixture.disabled"];
    CHECK([manager.scopedApps[@"fixture.Mixed"][@"name"] isEqual:@"Manager newer"] && [items count] == 2 &&
          [manager.scopedApps[@"fixture.Mixed"][@"nested"][@"items"] count] == 2 && manager.scopedApps[@"fixture.disabled"] &&
          [[manager getApplicationInfo:@"fixture.Mixed"][@"name"] isEqual:@"Manager newer"] && [display[@"nested"][@"items"] count] == 1,
          "caller edits to exported maps records and replaced nested values never mutate manager or other exports");
    CHECK([manager getApplicationInfo:@"fixture.missing"] == nil && [manager getApplicationInfo:(id)@1] == nil && [manager getApplicationInfo:(id)@[]] == nil,
          "single info lookup rejects missing or non string IDs without treating them as bulk requests");
    manager.scopedApps = [@{ @"fixture.good": @{ @"name": @"Good", @"installed": @YES, @"enabled": @NO } } mutableCopy];
    for (id bad in @[@YES, @[], NSNull.null]) {
        manager.scopedApps[@"fixture.bad"] = bad;
        CHECK([manager getApplicationInfo:@"fixture.bad"] == nil && [manager getApplicationInfo:nil][@"fixture.good"] && ![manager getApplicationInfo:nil][@"fixture.bad"],
              "malformed info records are skipped independently while valid disabled installed rows remain visible");
    }
    for (NSString *field in @[@"enabled", @"installed", @"name", @"version", @"build", @"bundleID", @"originalBundleID", @"extensionPattern"]) {
        NSMutableDictionary *bad = [@{ @"name": @"Bad", @"enabled": @YES } mutableCopy]; bad[field] = @[];
        manager.scopedApps[@"fixture.bad"] = bad;
        CHECK([manager getApplicationInfo:@"fixture.bad"] == nil && [manager getApplicationInfo:nil][@"fixture.good"] && ![manager getApplicationInfo:nil][@"fixture.bad"],
              "unsafe known metadata scalar and string fields cannot escape through info export");
    }
    manager.scopedApps[@"fixture.bad"] = @{ @"custom": [NSObject new] };
    manager.scopedApps[(id)@7] = @{ @"name": @"Non string key" };
    all = (id)[manager getApplicationInfo:nil];
    CHECK(all.count == 1 && all[@"fixture.good"] && [manager getApplicationInfo:@"fixture.bad"] == nil && [manager getApplicationInfo:(id)@7] == nil,
          "non plist record and non string map key do not poison unrelated valid info rows");
    for (id root in @[@YES, @[], NSNull.null]) {
        manager.scopedApps = root;
        CHECK([manager getApplicationInfo:@"fixture.good"] == nil && [[manager getApplicationInfo:nil] isKindOfClass:NSMutableDictionary.class] && ![manager getApplicationInfo:nil].count,
              "malformed info root returns absent single record and mutable empty bulk map");
    }
    manager.scopedApps = nil;
    CHECK([manager getApplicationInfo:@"fixture.good"] == nil && ![manager getApplicationInfo:nil].count, "missing info root retains empty bulk policy");
    manager.scopedApps = [@{ @"fixture.local": @{ @"name": @"Local" } } mutableCopy];
    gManagerLoadRole = NO;
    @try {
        NSDictionary *runtime = @{ @"schemaVersion": @1, @"globalScope": @{ @"ScopedApps": @{ @"fixture.foreign": @{ @"name": @"Snapshot" } } } };
        gAppEnabledReadView = [[PXRuntimeReadSnapshot alloc] initWithPropertyList:runtime readerGeneration:1];
        CHECK([manager getApplicationInfo:@"fixture.local"] && ![manager getApplicationInfo:@"fixture.foreign"] && ![manager getApplicationInfo:nil][@"fixture.foreign"],
              "info export keeps local manager authority without introducing injected snapshot or disk reads");
    } @finally { gManagerLoadRole = YES; gAppEnabledReadView = nil; }
    CHECK([before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && manager.error == sentinel && reads == gVerificationSourceReads &&
          captures == gVerificationCaptures && attempts == gStandaloneSourceAttempts && notices == gBatchNotifications && classes == gScopeProxyClassLookups && snapshots == gAppEnabledSnapshotCaptures,
          "info export preserves source marker caches error notifications and provider counters");
}

static void TestScopeRollbackReload(void) {
    gManagerLoadRole = YES;
    NSDictionary *records = @{ @"fixture.clock.reload": @{ @"enabled": @YES } };
    CHECK(SetSource(PXGlobalScopePath(), @"ScopedApps", records), "clock rollback discovery source seeded");
    PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new];
    manager.scopedApps = [NSMutableDictionary dictionary];
    manager.appEnabledLastReloadTime = NSDate.date.timeIntervalSince1970 + 3600;
    NSUInteger reads = gVerificationSourceReads;
    NSDictionary *before = BatchSnapshot(); NSUInteger notices = gBatchNotifications;
    CHECK([manager isApplicationEnabled:@"fixture.clock.reload"] && gVerificationSourceReads > reads &&
          [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "rollback throttle permits actual source discovery without source writes or notifications");
    manager.scopedApps = [NSMutableDictionary dictionary]; [manager.appEnabledCache removeAllObjects];
    manager.appEnabledLastReloadTime = NAN; reads = gVerificationSourceReads;
    CHECK([manager isApplicationEnabled:@"fixture.clock.reload"] && gVerificationSourceReads > reads && isfinite(manager.appEnabledLastReloadTime),
          "malformed prior reload time is repaired by one accepted source read");
}

static void TestFullSettingsLoadCacheAdmission(void) {
    gManagerLoadRole = YES;
    NSDictionary *flags = @{ @"IDFA": @NO, @"WiFi": @NO, @"Battery": @NO, @"DeviceTheme": @NO, @"StorageSystem": @NO, @"IOSVersion": @NO };
    NSDictionary *settings = @{ @"SettingsInitialized": @YES, @"EnabledIdentifiers": flags };
    NSDictionary *off = @{ @"fixture.full.load": @{ @"enabled": @NO, @"name": @"Full load" } };
    NSDictionary *on = @{ @"fixture.full.load": @{ @"enabled": @YES, @"name": @"Full load" } };
    CHECK(SeedManagerLoading(settings, @{ @"ScopedApps": off }), "full loader cache baseline seeded");
    PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new]; [manager loadSettings];
    CHECK(![manager isApplicationEnabled:@"fixture.full.load"] && ![manager shouldSpoofForBundle:@"fixture.full.load"] &&
          manager.appEnabledCache.count == 1 && manager.spoofCache.count == 1, "full loader warms independent negative decision caches");
    CHECK(SetSource(PXGlobalScopePath(), @"ScopedApps", on), "full loader external scope enable committed");
    NSDictionary *before = BatchSnapshot(); NSUInteger notices = gBatchNotifications;
    [manager loadSettings];
    CHECK([manager.scopedApps isEqual:on] && !manager.appEnabledCache.count && !manager.spoofCache.count && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications &&
          [manager isApplicationEnabled:@"fixture.full.load"] && [manager shouldSpoofForBundle:@"fixture.full.load"],
          "full settings load invalidates both stale decisions only after changed scope adoption");
    NSError *sentinel = [NSError errorWithDomain:@"fixture.full.load" code:81 userInfo:nil]; manager.error = sentinel;
    NSDictionary *cache = [manager persistenceCaches]; before = BatchSnapshot();
    [manager loadSettings];
    CHECK([cache isEqual:[manager persistenceCaches]] && manager.error == sentinel && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "matching full load preserves decision caches marker notifications and legacy shared error policy");
    NSMutableDictionary *changedFlags = [flags mutableCopy]; changedFlags[@"IDFA"] = @YES;
    CHECK(SetSource(PXTLinkIOSSettingsPath(), @"EnabledIdentifiers", changedFlags), "full loader settings only change seeded");
    cache = [manager persistenceCaches]; before = BatchSnapshot(); [manager loadSettings];
    CHECK([manager.settings[@"IDFA"] boolValue] && [cache isEqual:[manager persistenceCaches]] && [before isEqual:BatchSnapshot()],
          "settings only reload leaves scope decision caches intact");
    CHECK(SetSource(PXGlobalScopePath(), @"ScopedApps", off), "full loader external scope disable committed");
    before = BatchSnapshot(); [manager loadSettings];
    CHECK(!manager.appEnabledCache.count && !manager.spoofCache.count && [before isEqual:BatchSnapshot()] &&
          ![manager isApplicationEnabled:@"fixture.full.load"] && ![manager shouldSpoofForBundle:@"fixture.full.load"],
          "full loader revokes warmed positive decisions without waiting for cache expiry");
    CHECK(SetSource(PXGlobalScopePath(), @"ScopedApps", on), "full loader enabled scope restored");
    [manager loadSettings];
    CHECK([manager isApplicationEnabled:@"fixture.full.load"] && [manager shouldSpoofForBundle:@"fixture.full.load"],
          "full loader decision cache recovery works in both scope directions");
    NSDictionary *renamed = @{ @"fixture.full.load": @{ @"enabled": @YES, @"name": @"Renamed" } };
    CHECK(SetSource(PXGlobalScopePath(), @"ScopedApps", renamed), "full loader metadata change seeded");
    before = BatchSnapshot(); [manager loadSettings];
    CHECK(!manager.appEnabledCache.count && !manager.spoofCache.count && [manager.scopedApps isEqual:renamed] && [before isEqual:BatchSnapshot()],
          "full loader conservatively invalidates on scope metadata changes without a source write");
    [manager seedPersistenceCaches]; cache = [manager persistenceCaches];
    id oldSettings = manager.settings, oldScope = manager.scopedApps;
    CHECK(SeedManagerLoading(settings, @{ @"ScopedApps": @[] }), "full loader malformed scope seeded");
    before = BatchSnapshot(); manager.error = nil; [manager loadSettings];
    CHECK(manager.error.code == 6039 && manager.settings == oldSettings && manager.scopedApps == oldScope &&
          [cache isEqual:[manager persistenceCaches]] && [before isEqual:BatchSnapshot()] && notices == gBatchNotifications,
          "failed full load validation preserves exact memory and both decision caches");
    CHECK(SeedManagerLoading(settings, @{ @"ScopedApps": renamed }), "full loader capture failure baseline restored");
    before = BatchSnapshot(); gFailNextToggleVerificationCapture = YES; manager.error = nil; [manager loadSettings];
    CHECK(manager.error.code == 6033 && manager.settings == oldSettings && manager.scopedApps == oldScope &&
          [cache isEqual:[manager persistenceCaches]] && [before isEqual:BatchSnapshot()],
          "failed full capture never invalidates prior decisions or adopts partial state");
    NSUInteger reads = gVerificationSourceReads, captures = gVerificationCaptures;
    __block BOOL errorObserved = NO; NSError *failure = nil;
    BOOL outer = [gStore performWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        if (![tx setDictionary:@{ @"outer": @YES } atPath:Path(gRoot, @"full-load-outer.plist") error:error]) return NO;
        manager.error = nil; [manager loadSettings]; errorObserved = manager.error != nil; return YES;
    } error:&failure];
    CHECK(!outer && failure && errorObserved && reads == gVerificationSourceReads && captures == gVerificationCaptures &&
          manager.settings == oldSettings && manager.scopedApps == oldScope && [cache isEqual:[manager persistenceCaches]] && [before isEqual:BatchSnapshot()],
          "full loader standalone recovery poisons ignored parent staging before source capture or cache effects");
    manager.scopedApps = [@{ @"fixture.full.load": [@{ @"enabled": @NO } mutableCopy] } mutableCopy];
    [manager.appEnabledCache removeAllObjects]; [manager.spoofCache removeAllObjects];
    CHECK(![manager isApplicationEnabled:@"fixture.full.load"] && ![manager shouldSpoofForBundle:@"fixture.full.load"], "legacy role decision cache baseline seeded");
    oldSettings = manager.settings; oldScope = manager.scopedApps; cache = [manager persistenceCaches]; manager.error = sentinel;
    NSUInteger attempts = gStandaloneSourceAttempts; reads = gVerificationSourceReads; captures = gVerificationCaptures;
    before = BatchSnapshot(); gManagerLoadRole = NO;
    @try {
        [manager loadSettings];
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        CHECK(manager.settings == oldSettings && manager.scopedApps == oldScope && [cache isEqual:[manager persistenceCaches]] && manager.error == sentinel &&
              attempts == gStandaloneSourceAttempts && reads == gVerificationSourceReads && captures == gVerificationCaptures,
              "RootHide injected full load keeps early source and cache no op");
#else
        CHECK([manager.scopedApps isEqual:renamed] && !manager.appEnabledCache.count && !manager.spoofCache.count && manager.error == sentinel &&
              attempts == gStandaloneSourceAttempts && reads + 2 == gVerificationSourceReads && captures == gVerificationCaptures && [before isEqual:BatchSnapshot()],
              "rootful legacy full load invalidates adopted scope caches without source owner recovery or capture");
        NSData *readableSettings = [NSData dataWithContentsOfFile:PXTLinkIOSSettingsPath()];
        id retainedSettings = manager.settings, retainedScope = manager.scopedApps;
        [manager seedPersistenceCaches]; NSDictionary *retainedCaches = [manager persistenceCaches];
        CHECK([@"malformed canonical" writeToFile:PXTLinkIOSSettingsPath() atomically:YES encoding:NSUTF8StringEncoding error:NULL],
              "rootful full-load malformed canonical fixture seeded");
        attempts = gStandaloneSourceAttempts; captures = gVerificationCaptures;
        [manager loadSettings];
        CHECK(manager.error && manager.error != sentinel && manager.settings == retainedSettings && manager.scopedApps == retainedScope &&
              [retainedCaches isEqual:[manager persistenceCaches]] && attempts == gStandaloneSourceAttempts && captures == gVerificationCaptures,
              "rootful full loader rejects corrupt canonical without defaults adoption or clearing prior decision caches");
        CHECK([readableSettings writeToFile:PXTLinkIOSSettingsPath() atomically:YES], "rootful full-load valid source restored");
        manager.error = sentinel;
#endif
    } @finally { gManagerLoadRole = YES; }
    CHECK([gStore performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
        return [tx removeDictionaryAtPath:PXTLinkIOSSettingsPath() error:error] && [tx removeDictionaryAtPath:PXGlobalScopePath() error:error];
    } error:NULL], "full loader missing sources seeded");
    [manager seedPersistenceCaches]; before = BatchSnapshot(); [manager loadSettings];
    CHECK(!manager.scopedApps.count && !manager.appEnabledCache.count && !manager.spoofCache.count && ![manager.settings[@"IDFA"] boolValue] &&
          [before isEqual:BatchSnapshot()] && ![NSFileManager.defaultManager fileExistsAtPath:PXGlobalScopePath()] && notices == gBatchNotifications,
          "full load missing sources clears stale scope decisions without materializing defaults");
}

@interface PXSettingsBoolProbe : NSObject
@property (nonatomic) NSUInteger reads;
@property (nonatomic) BOOL initialValue;
@property (nonatomic) BOOL flip;
@property (nonatomic) BOOL throws;
@property (nonatomic, copy) void (^duringRead)(void);
- (BOOL)boolValue;
@end
@implementation PXSettingsBoolProbe
- (BOOL)boolValue {
    self.reads++;
    void (^callback)(void) = self.duringRead; self.duringRead = nil; if (callback) callback();
    if (self.throws) [NSException raise:@"fixture.settings.scalar" format:@"Scalar conversion failed"];
    return self.flip && self.reads > 1 ? !self.initialValue : self.initialValue;
}
@end
static PXDeviceGroupFixture *SettingsPayloadFixture(void) {
    PXDeviceGroupFixture *manager = ScopeMetadataFixture(NO);
    manager.settings = [@{ @"IDFA": @YES, @"StorageSystem": @NO, @"WiFi": @NO, @"Battery": @NO, @"DeviceTheme": @NO } mutableCopy];
    manager.scopedApps = [@{ @"fixture.save": [@{ @"enabled": @YES, @"name": @"Saved" } mutableCopy] } mutableCopy];
    NSDictionary *baseline = @{ @"SettingsInitialized": @YES, @"EnabledIdentifiers": @{ @"StorageSystem": @"YES", @"IDFA": @"NO" },
        @"StorageSystemEnabled": @"NO", @"UnrelatedFeature": @7 };
    CHECK(SeedManagerLoading(baseline, @{ @"ScopedApps": @{ @"fixture.old": @{ @"enabled": @NO } } }), "full save payload canonical baseline seeded");
    [manager seedPersistenceCaches]; return manager;
}
static void TestFullSettingsSavePayload(void) {
    NSArray *invalidScopes = @[@[], NSNull.null, @{ @"bad": @YES }, @{ @"bad": @{ @"enabled": @[] } }];
    for (id invalid in invalidScopes) {
        PXDeviceGroupFixture *manager = SettingsPayloadFixture(); manager.scopedApps = invalid;
        PXSettingsBoolProbe *probe = [PXSettingsBoolProbe new]; manager.settings[@"StorageSystem"] = probe;
        NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; NSUInteger notices = gBatchNotifications;
        NSString *receipt = @"stale"; NSDictionary *image = @{ @"stale": @YES }; NSError *failure = nil;
        CHECK(![manager saveSettingsWithSourceCommitIdentifier:&receipt forIdentifier:@"StorageSystem" beforeImage:&image error:&failure] &&
              failure.code == 4006 && manager.error == failure && !receipt && !image && !probe.reads &&
              [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "full save rejects unloadable scope before scalar conversion without source receipt cache or publication effects");
    }
    PXDeviceGroupFixture *manager = SettingsPayloadFixture();
    PXSettingsBoolProbe *probe = [PXSettingsBoolProbe new]; probe.flip = YES;
    manager.settings[@"StorageSystem"] = probe; manager.settings[@"NotAnIdentifier"] = [NSObject new];
    NSMutableString *name = [@"Captured" mutableCopy]; manager.scopedApps[@"fixture.save"][@"name"] = name;
    probe.duringRead = ^{ [name setString:@"Newer local name"]; manager.settings[@"IDFA"] = @NO; manager.scopedApps[@"fixture.newer"] = @{ @"enabled": @YES }; };
    NSUInteger notices = gBatchNotifications; NSString *receipt = nil; NSDictionary *image = nil; NSError *failure = nil;
    CHECK([manager saveSettingsWithSourceCommitIdentifier:&receipt forIdentifier:@"StorageSystem" beforeImage:&image error:&failure] && !failure && receipt.length && image,
          "full save publishes outputs only after a readable prepared payload commits");
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()];
    NSDictionary *scope = [NSDictionary dictionaryWithContentsOfFile:PXGlobalScopePath()];
    CHECK(probe.reads == 1 && [saved[@"EnabledIdentifiers"][@"StorageSystem"] isEqual:@NO] && [saved[@"StorageSystemEnabled"] isEqual:@NO] &&
          [saved[@"EnabledIdentifiers"][@"IDFA"] isEqual:@YES] && !saved[@"EnabledIdentifiers"][@"NotAnIdentifier"] && [saved[@"UnrelatedFeature"] isEqual:@7] &&
          [scope[@"ScopedApps"][@"fixture.save"][@"name"] isEqual:@"Captured"] && !scope[@"ScopedApps"][@"fixture.newer"] &&
          ![manager.settings[@"IDFA"] boolValue] && manager.scopedApps[@"fixture.newer"] && [name isEqual:@"Newer local name"] &&
          [image[@"primary"][@"value"] isEqual:@"YES"] && [image[@"storage"][@"value"] isEqual:@"NO"] && notices + 1 == gBatchNotifications &&
          !manager.appEnabledCache.count && !manager.spoofCache.count,
          "full save uses one normalized storage value and frozen staged scope while preserving before images unrelated features and newer dirty memory");
    PXDeviceGroupFixture *reader = [PXDeviceGroupFixture new]; [reader loadSettings];
    CHECK(!reader.error && [reader.scopedApps isEqual:scope[@"ScopedApps"]], "full settings save round trips through the production loader");
    for (NSUInteger mode = 0; mode < 2; mode++) {
        manager = SettingsPayloadFixture(); probe = [PXSettingsBoolProbe new]; probe.throws = mode == 0;
        manager.settings[@"StorageSystem"] = probe;
        __block BOOL nested = NO;
        if (mode == 1) probe.duringRead = ^{
            nested = PXPerformRuntimeSourceWrite(^BOOL(PXRuntimeSourceTransaction *tx, NSError **error) {
                return [tx setDictionary:@{ @"ScopedApps": @[] } atPath:PXGlobalScopePath() error:error];
            }, NULL);
        };
        NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; notices = gBatchNotifications;
        receipt = @"stale"; image = @{ @"stale": @YES }; failure = nil;
        CHECK(![manager saveSettingsWithSourceCommitIdentifier:&receipt forIdentifier:@"StorageSystem" beforeImage:&image error:&failure] &&
              failure.code == 4006 && !receipt && !image && probe.reads == 1 && (mode == 0 || nested) &&
              [before isEqual:BatchSnapshot()] && [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications,
              "normalizer exception or nested invalid scope aborts the full staged group without acknowledging partial work");
    }
    manager = SettingsPayloadFixture(); manager.settings[@"StorageSystem"] = @[];
    NSDictionary *before = BatchSnapshot(), *cache = [manager persistenceCaches]; notices = gBatchNotifications;
    CHECK(![manager saveSettingsWithError:&failure] && failure.code == 4006 && [before isEqual:BatchSnapshot()] &&
          [cache isEqual:[manager persistenceCaches]] && notices == gBatchNotifications, "unsupported storage scalar still fails full save instead of inventing an alias value");
    manager = SettingsPayloadFixture(); manager.settings = nil;
    CHECK([manager saveSettingsWithError:NULL] && ![[NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()][@"EnabledIdentifiers"] count] &&
          [[NSDictionary dictionaryWithContentsOfFile:PXTLinkIOSSettingsPath()][@"StorageSystemEnabled"] isEqual:@"NO"],
          "nil settings retains empty flag map and absent storage intent preserves existing alias");
    manager = SettingsPayloadFixture(); manager.settings = (id)@[]; before = BatchSnapshot();
    CHECK(![manager saveSettingsWithError:&failure] && failure.code == 4006 && [before isEqual:BatchSnapshot()], "malformed settings root fails without publishing an empty replacement");
    manager = SettingsPayloadFixture(); manager.scopedApps = nil; before = BatchSnapshot();
    CHECK(![manager saveSettingsWithError:&failure] && failure.code == 4006 && [before isEqual:BatchSnapshot()], "nil scope keeps full save failure policy without materializing empty membership");
}

int main(void) {
    @autoreleasepool {
        gRoot = Path(NSTemporaryDirectory(), NSUUID.UUID.UUIDString);
        for (NSString *profile in @[@"a", @"b"])
            [NSFileManager.defaultManager createDirectoryAtPath:Identity(profile) withIntermediateDirectories:YES attributes:nil error:nil];
        gStore = [[PXRuntimeSourceStore alloc] initWithDirectory:Path(gRoot, @"control") owner:geteuid() group:getegid()
            allowsPath:^BOOL(NSString *path) { return [path hasPrefix:[gRoot stringByAppendingString:@"/"]] && [path hasSuffix:@".plist"] && ![path hasPrefix:Path(gRoot, @"control/")]; } error:NULL];
        CHECK(gStore != nil, "device group source backend initialized");
        PXDeviceGroupFixture *manager = [PXDeviceGroupFixture new];
        TestModelPreparation(manager, Identity(@"a"));
        TestGroups(manager, Identity(@"a"), Identity(@"b"));
        TestDependentRefresh(manager, Identity(@"a"), Identity(@"b"));
        TestBatchGeneration(manager, Identity(@"a"), Identity(@"b"));
        TestGenerationLifecycle(manager, Identity(@"a"));
        TestExplicitCreationGeneration(manager, Identity(@"a"), Identity(@"b"));
        TestDeferredActivation(manager, Identity(@"a"));
        TestDependencyLifecycle(manager, Identity(@"a"), Identity(@"b"));
        TestDashboardPreview(manager, Identity(@"a"), Identity(@"b"));
        TestTelephonyLifecycle(manager, Identity(@"a"), Identity(@"b"));
        TestTelephony(manager, Identity(@"a"), Identity(@"b"));
        TestExpectedActiveOwners(manager, Identity(@"a"), Identity(@"b"));
        TestExpectedPreviewPublication(Identity(@"a"), Identity(@"b"));
        TestExpectedGenerationPublication(Identity(@"a"), Identity(@"b"));
        TestRequiredIdentifiers(Identity(@"a"), Identity(@"b"));
        TestDashboardHardwareCapture(manager, Identity(@"a"), Identity(@"b"));
        TestStandaloneSettingsSaves(manager, Identity(@"a"));
        TestIdentifierToggleAcknowledgement();
        TestIdentifierToggleReentry();
        TestToggleFailedPrimaryOwnership();
        TestConditionalToggleRollback();
        TestTogglePostCommitAcknowledgement();
        TestToggleAuthoritativeBeforeImages();
        TestCoherentToggleVerification();
        TestManagerSettingsLoading();
        TestScopeReplacementAcknowledgement();
        TestScopeMetadataRefresh();
        TestPerApplicationScopeToggle();
        TestAppScopeToggleUI();
        TestPerApplicationScopeRemoval();
        TestAppScopeRemovalUI();
        TestPerApplicationScopeAddition();
        TestAppScopeAdditionUI();
        TestAtomicScopeAdditionBatch();
        TestExtensionScopeWorkflowUI();
        TestExplicitScopeReload();
        TestApplicationEnabledCacheOwnership();
        TestScopeDecisionReaderPackets();
        TestScopeRollbackReload();
        TestReplacementPreparationAdmission();
        TestScopeInfoExportOwnership();
        TestFullSettingsLoadCacheAdmission();
        TestFullSettingsSavePayload();
        gStore = nil;
        [NSFileManager.defaultManager removeItemAtPath:gRoot error:nil];
        printf("Runtime device group and telephony writers: %lu/%lu checks passed\n", (unsigned long)(gChecks-gFailures), (unsigned long)gChecks);
        return gFailures ? 1 : 0;
    }
}
