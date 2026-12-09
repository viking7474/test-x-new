#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <dispatch/dispatch.h>
#import "LocationSpoofingManager.h"
#import "PXRuntimeSourceStore.h"
#import "PXGPSPreferencesWriter.h"
#include <time.h>
#include <math.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <stdio.h>
#include <stdint.h>

static atomic_uint gChecks, gFailures, gReads, gClocks, gRandoms;
static double gNow = 100;
static BOOL gClockFails, gReadThrows, gLogThrows, gPathThrows;
static BOOL gSourceBusy;
static NSString *gRoot, *gPath;
static NSException *gExpected;
static __weak NSDictionary *gObservedSettings;
static __thread void (*gReadAction)(void);
static __thread void (*gClockAction)(void);
static __thread BOOL gBlockRead;
static dispatch_semaphore_t gEntered, gProceed;
static LocationSpoofingManager *gManager;
static uint64_t PXFixtureReadEpoch(void) {
    uint64_t epoch = PXGPSPreferencesReadEpoch();
    return gSourceBusy ? (epoch | 1) : epoch;
}
#define CHECK(v, label) do { atomic_fetch_add(&gChecks, 1); if (!(v)) { atomic_fetch_add(&gFailures, 1); fprintf(stderr, "FAIL: %s\n", label); } } while (0)
static int PXFixtureClock(clockid_t clock, struct timespec *value) {
    (void)clock; atomic_fetch_add(&gClocks, 1); errno = EIO;
    if (gClockAction) { void (*action)(void) = gClockAction; gClockAction = NULL; action(); }
    if (gClockFails) return -1;
    value->tv_sec = (time_t)gNow; value->tv_nsec = (long)((gNow - value->tv_sec) * 1e9); return 0;
}
static NSDictionary *PXFixtureReadDictionary(NSString *path, NSError **error) {
    NSDictionary *settings = nil;
    @try {
        atomic_fetch_add(&gReads, 1);
        settings = PXReadRuntimeSourceDictionary(path, error); gObservedSettings = settings;
        if (gReadAction) { void (*action)(void) = gReadAction; gReadAction = NULL; action(); }
        if (gBlockRead) {
            gBlockRead = NO; dispatch_semaphore_signal(gEntered);
            if (dispatch_semaphore_wait(gProceed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
        }
        if (gReadThrows) @throw gExpected;
        return settings;
    } @finally { settings = nil; path = nil; }
}
static uint32_t PXFixtureRandom(uint32_t bound) { atomic_fetch_add(&gRandoms, 1); return bound ? 0 : 0; }
static void PXFixtureLog(NSString *format, ...) { @try { if (gLogThrows) @throw gExpected; } @finally { format = nil; } }
#define PXLog PXFixtureLog
#include "PXGPSHelpers.inc"
#include "PXGPSValue.inc"
#include "PXGPSPrivate.inc"
@interface LocationSpoofingManager (PXGPSFixture)
#include "PXGPSDeclarations.inc"
- (NSString *)spoofingPlistPath;
- (void)loadScopedApps;
- (void)fixtureCold:(BOOL)toggle;
- (BOOL)fixtureEnabled;
@end
@implementation LocationSpoofingManager
@synthesize positionVariationsEnabled = _positionVariationsEnabled;
#include "PXGPSBodies.inc"
- (NSString *)spoofingPlistPath { if (gPathThrows) @throw gExpected; return gPath; }
- (void)loadScopedApps { /* Actual legacy scope-loader remains outside this cohort. */ }
- (void)fixtureCold:(BOOL)toggle {
    @synchronized(self) {
        _spoofingToggleState = toggle; _spoofingEnabled = NO; _gpsCoordinateKnown = NO;
        _latitude = 0; _longitude = 0; _cachedPinnedLocation = nil; _lastPinnedLocationReadTime = NAN;
        _gpsStateEpoch++; _pinnedLocationCacheEpoch++; _locationSpoofSnapshot = nil;
    }
}
- (BOOL)fixtureEnabled { @synchronized(self) { return _spoofingEnabled; } }
- (void)fixtureReported:(double)speed course:(double)course mode:(TransportationMode)mode {
    @synchronized(self) {
        _lastReportedSpeed = speed; _lastReportedCourse = course; _transportationMode = mode;
    }
}
@end
static void Write(id value) {
    @try {
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        CHECK(data && [data writeToFile:gPath atomically:YES], "fixture source write succeeds");
    } @finally { value = nil; }
}
static NSDictionary *Packet(id latitude, id longitude) {
    @try { return @{@"GPSSpoofingToggleEnabled": @YES, @"PinnedLocation": @{@"latitude": latitude, @"longitude": longitude, @"extra": @[@"keep"]}}; }
    @finally { latitude = nil; longitude = nil; }
}
static void Reset(void) {
    CHECK(!gPXGPSReadingPreferences && !gPXGPSConvertingPin, "preference and scalar admission guards are reusable");
    gClockFails = gReadThrows = gLogThrows = gPathThrows = NO; gReadAction = gClockAction = NULL;
    gSourceBusy = NO;
    gNow = 100; gReads = gClocks = gRandoms = 0; gObservedSettings = nil;
    gExpected = [NSException exceptionWithName:@"GPSFixture" reason:nil userInfo:nil];
    Write(@{});
    gManager = [[LocationSpoofingManager alloc] init];
    gReads = gClocks = gRandoms = 0; gObservedSettings = nil;
}
static void TypedAndClockTests(void) {
    Reset(); Write(Packet(@"0", @"12.5"));
    NSDictionary *pin = [gManager directReadPinnedLocationFromFile];
    CHECK([pin[@"latitude"] isKindOfClass:NSString.class] && [pin[@"extra"] isEqual:@[@"keep"]], "valid numeric-string representation and extra pin metadata remain intact");
    CHECK([gManager loadSpoofingToggleState] && [[gManager loadSpoofingLocation][@"longitude"] doubleValue] == 12.5, "toggle and uncached pin readers use the real decoder");
    NSArray *badPins = @[@[], @{@"latitude": @[], @"longitude": @1}, @{@"latitude": @1}, @{@"latitude": @91, @"longitude": @0}, @{@"latitude": @0, @"longitude": @181}];
    for (id bad in badPins) {
        [gManager fixtureCold:YES]; Write(@{@"PinnedLocation": bad, @"GPSSpoofingToggleEnabled": @[]});
        CHECK(![gManager directReadPinnedLocationFromFile] && ![gManager loadSpoofingLocation].count && ![gManager loadSpoofingToggleState], "wrong pin/coordinate/toggle types and ranges fail closed");
    }
    CHECK(!PXGPSCopyValidatedPin(@{@"latitude": @(NAN), @"longitude": @1}) && !PXGPSCopyValidatedPin(@{@"latitude": @(INFINITY), @"longitude": @1}), "nonfinite coordinates are rejected before state adoption");
    double lat = 3, lon = 4;
    CHECK(!PXGPSPinCoordinates(@{}, &lat, &lon) && isnan(lat) && isnan(lon), "failed scalar output cannot reuse a stale coordinate");
    CHECK(PXGPSPinCoordinates(@{@"latitude": @"legacy-nonnumeric", @"longitude": @0}, &lat, &lon) && lat == 0 && lon == 0, "legacy NSString doubleValue conversion remains compatible");
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES]; gNow = 0;
    CHECK([gManager directReadPinnedLocationFromFile] != nil && gReads == 1, "continuous zero time is a valid first cache admission");
    Write(Packet(@3, @4)); gNow = 14;
    CHECK([[gManager directReadPinnedLocationFromFile][@"latitude"] doubleValue] == 1 && gReads == 1, "positive pin cache remains fresh before fifteen seconds");
    gNow = 15;
    CHECK([[gManager directReadPinnedLocationFromFile][@"latitude"] doubleValue] == 3 && gReads == 2, "fifteen-second boundary is exclusive");
    Write(Packet(@5, @6)); gNow = 10;
    CHECK([[gManager directReadPinnedLocationFromFile][@"latitude"] doubleValue] == 5 && gReads == 3, "negative age cannot prolong a positive cache");
    gClockFails = YES; Write(Packet(@7, @8)); NSUInteger before = gReads;
    CHECK([[gManager directReadPinnedLocationFromFile][@"latitude"] doubleValue] == 7, "clock failure still permits a validated source result");
    [gManager directReadPinnedLocationFromFile]; CHECK(gReads == before + 2, "clock failure cannot create a falsely fresh cache hit");
    errno = E2BIG; CHECK(isnan(PXGPSCacheNow()) && errno == E2BIG, "cache clock failure restores caller errno");
    Reset(); [gManager fixtureCold:YES];
    CHECK(![gManager directReadPinnedLocationFromFile] && ![gManager directReadPinnedLocationFromFile] && gReads == 2, "missing pin keeps prior no-negative-cache discovery cadence");
    Write(Packet(@9, @10)); CHECK([gManager directReadPinnedLocationFromFile] != nil, "a later pin is visible without waiting for a new negative TTL");
    Reset(); [[NSFileManager defaultManager] removeItemAtPath:gPath error:NULL];
    CHECK(![gManager directReadPinnedLocationFromFile], "absent source remains inactive");
    [@"broken plist" writeToFile:gPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    CHECK(![gManager directReadPinnedLocationFromFile], "malformed source cannot supply a pin");
    Write(@[@1]); CHECK(![gManager directReadPinnedLocationFromFile], "non-dictionary root is rejected by the shared decoder");
    pin = nil;
}
static void ReplaceFileAfterInitialRead(void) {
    Write(@{@"GPSSpoofingToggleEnabled": @NO, @"PinnedLocation": @{@"latitude": @30, @"longitude": @40}});
}
static void InitialMapTests(void) {
    Reset(); Write(Packet(@10, @20)); gReads = 0; gReadAction = ReplaceFileAfterInitialRead;
    LocationSpoofingManager *fresh = [[LocationSpoofingManager alloc] init];
    CHECK(gReads == 1 && [fresh isSpoofingToggleEnabled] && [fresh isSpoofingEnabled] && [fresh getSpoofedLatitude] == 10,
        "initial toggle and pin come from one admitted immutable map even if disk changes during delivery");
    CHECK(![fresh loadSpoofingToggleState], "public uncached toggle read still observes the later on-disk map");
    fresh = nil;
}
static void ZeroAndSnapshotTests(void) {
    Reset(); Write(Packet(@0, @0)); [gManager fixtureCold:YES];
    CHECK([gManager getSpoofedLatitude] == 0 && [gManager getSpoofedLongitude] == 0 && gReads == 1, "valid equator and prime meridian are known coordinates");
    gReads = gClocks = 0;
    for (NSUInteger i = 0; i < 100; i++) { [gManager getSpoofedLatitude]; [gManager getSpoofedLongitude]; }
    CHECK(!gReads && !gClocks, "known zero coordinates skip repeated cache/clock/file refresh work");
    [gManager enableSpoofingWithLatitude:0 longitude:0];
    CHECK([gManager isSpoofingEnabled] && [gManager isSpoofingToggleEnabled], "valid zero pin can enable active spoofing");
    PXLocationSpoofSnapshot *a = [gManager currentSpoofSnapshot], *b = [gManager currentSpoofSnapshot];
    CHECK(a && a == b && a.generation == 1 && gRandoms == 2, "read-only snapshot reuse does not consume additional jitter or generations");
    PXLocationSpoofSnapshot *c = [gManager advanceSpoofSnapshotForUpdate];
    CHECK(c.generation == 2 && c != a && gRandoms == 4, "explicit update keeps existing jitter/advance behavior");
    [gManager disableSpoofingToggle];
    CHECK(![gManager isSpoofingEnabled] && ![gManager isSpoofingToggleEnabled] && [gManager getSpoofedLatitude] == 0, "toggle off preserves the known pinned value without active projection");
    [gManager enableSpoofingToggle]; CHECK([gManager isSpoofingEnabled], "cold compatibility toggle command can reuse the pinned location");
    [gManager disableSpoofing]; CHECK(![gManager isSpoofingEnabled] && ![gManager directReadPinnedLocationFromFile], "disable removes pin and clears positive cache while retaining toggle policy");
}
static void SensorTupleTests(void) {
    Reset(); [gManager enableSpoofingWithLatitude:1 longitude:2];
    gManager.positionVariationsEnabled = NO;
    [gManager fixtureReported:-2 course:-37 mode:TransportationModeWalking];
    PXLocationSensorState raw = [gManager currentSensorState];
    PXLocationSpoofSnapshot *projected = [gManager currentSpoofSnapshot];
    CHECK(raw.active && raw.speed == -2 && raw.course == -37 && raw.transportationMode == TransportationModeWalking && raw.generation == projected.generation,
        "sensor tuple preserves raw scalar semantics and one immutable generation");
    CHECK(projected.speed == 0 && projected.heading == 323 && !gRandoms,
        "sensor tuple does not change CLLocation normalization or disabled jitter draw count");
    unsigned reads = gReads, clocks = gClocks;
    for (NSUInteger i = 0; i < 100; i++) {
        PXLocationSensorState cached = [gManager currentSensorState];
        CHECK(cached.generation == raw.generation && cached.speed == raw.speed && cached.course == raw.course,
            "warm sensor tuple reuses the admitted generation");
    }
    CHECK(gReads == reads && gClocks == clocks && !gRandoms,
        "warm tuple adds no file clock or random work");
    [gManager fixtureReported:NAN course:INFINITY mode:TransportationModeDriving];
    PXLocationSensorState invalid = [gManager currentSensorState];
    CHECK(invalid.active && isnan(invalid.speed) && isinf(invalid.course) && invalid.transportationMode == TransportationModeDriving,
        "raw nonfinite legacy sensor inputs retain their previous contract");
    [gManager fixtureReported:1 course:3 mode:TransportationModeWalking];
    dispatch_apply(800, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t index) {
        if ((index % 3) == 0) {
            double value = (double)(index + 1);
            [gManager fixtureReported:value course:value * 3 mode:(TransportationMode)((index + 1) % 3)];
        } else {
            PXLocationSensorState tuple = [gManager currentSensorState];
            CHECK(tuple.active && tuple.generation > 0 && tuple.course == tuple.speed * 3 &&
                tuple.transportationMode == (TransportationMode)((NSUInteger)tuple.speed % 3),
                "concurrent tuple readers never combine fields from different admitted models");
        }
    });
    [gManager disableSpoofingToggle]; PXLocationSensorState off = [gManager currentSensorState];
    CHECK(!off.active && !off.speed && !off.course && !off.generation && off.transportationMode == TransportationModeStationary,
        "off manager returns the complete zero sensor tuple");
}
static void NewPin(void) { [gManager enableSpoofingWithLatitude:44 longitude:55]; }
static void ToggleOff(void) { [gManager disableSpoofingToggle]; }
static void RemovePin(void) { [gManager disableSpoofing]; }
static void ReentrantCommand(void) {
    NSError *error = nil;
    CHECK(![gManager setSpoofingToggleEnabled:NO error:&error] && error != nil,
        "reentrant cold command fails explicitly without poisoning its active owner");
}
static void RecursiveRead(void) {
    CHECK(![gManager directReadPinnedLocationFromFile] && ![gManager loadSpoofingLocation].count && ![gManager loadSpoofingToggleState], "source reentry declines all three preference projections without recursion");
}
static void EpochTests(void) {
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES]; gReadAction = NewPin;
    CHECK(![gManager directReadPinnedLocationFromFile] && [gManager getSpoofedLatitude] == 44, "old loader cannot replace a newer explicit pin cache/state");
    CHECK([[gManager directReadPinnedLocationFromFile][@"longitude"] doubleValue] == 55, "new pin cache wins after the old loader is rejected");
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES]; gReadAction = RemovePin;
    CHECK(![gManager isSpoofingEnabled] && ![gManager directReadPinnedLocationFromFile], "old read cannot revive a pin removed during I/O");
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES]; gReadAction = ToggleOff;
    CHECK(![gManager isSpoofingEnabled] && ![gManager fixtureEnabled], "cache load cannot adopt coordinates or re-enable state after a newer toggle intent");
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES]; gReadAction = ToggleOff;
    CHECK([gManager getSpoofedLatitude] == 0 && ![gManager fixtureEnabled], "coordinate getter also checks its captured state epoch");
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES];
    CHECK([gManager directReadPinnedLocationFromFile] != nil, "warm invalidation fixture seeded");
    gClockAction = NewPin;
    CHECK(![gManager directReadPinnedLocationFromFile] && [gManager getSpoofedLatitude] == 44, "warm hit rechecks epoch after its clock checkpoint");
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:NO]; gClockAction = ReentrantCommand;
    [gManager enableSpoofingToggle];
    CHECK([gManager isSpoofingToggleEnabled] && [gManager loadSpoofingToggleState], "rejected nested cold command leaves the acknowledged owner toggle intact");
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES]; gReadAction = RecursiveRead;
    CHECK([gManager directReadPinnedLocationFromFile] != nil && gReads == 1, "outer preference read survives guarded provider reentry");
}
static void ProbeMonitor(void) {
    LocationSpoofingManager *owner = gManager;
    dispatch_semaphore_t acquired = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @synchronized(owner) { dispatch_semaphore_signal(acquired); }
    });
    CHECK(dispatch_semaphore_wait(acquired, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0, "source/native metadata callback runs without a caller-held manager monitor");
    owner = nil;
}
@interface PXMetadataLocation : NSObject
@property (nonatomic, strong) NSDate *timestamp;
@property (nonatomic) BOOL throwsMetadata;
- (CLLocationDistance)altitude;
- (CLLocationAccuracy)verticalAccuracy;
@end
@implementation PXMetadataLocation
- (CLLocationDistance)altitude { ProbeMonitor(); if (_throwsMetadata) @throw gExpected; return 123; }
- (CLLocationAccuracy)verticalAccuracy { return 37; }
@end
static void MonitorAndMetadataTests(void) {
    Reset(); Write(Packet(@10, @20)); [gManager fixtureCold:YES]; gReadAction = ProbeMonitor;
    CHECK([gManager isSpoofingEnabled], "hot enablement discovery releases its monitor before file read");
    [gManager fixtureCold:YES]; gReadAction = ProbeMonitor;
    CHECK([gManager getSpoofedLatitude] == 10, "coordinate refresh releases its monitor before file read");
    PXMetadataLocation *original = [PXMetadataLocation new]; original.timestamp = [NSDate dateWithTimeIntervalSince1970:12345];
    [gManager fixtureCold:YES]; gReadAction = ProbeMonitor;
    CLLocation *projected = [gManager modifySpoofedLocation:(CLLocation *)original];
    CHECK(projected && projected.altitude == 123 && projected.verticalAccuracy == 37 && [projected.timestamp isEqual:original.timestamp], "real CoreLocation result preserves native metadata and timestamp");
    CHECK(PXLocationSpoofSnapshotForObject(projected) != nil, "real projected result retains its admitted snapshot");
    [gManager disableSpoofingToggle];
    CHECK([gManager modifySpoofedLocation:(CLLocation *)original] == (id)original && ![gManager modifySpoofedLocation:nil], "off and nil inputs keep original identity and nil semantics");
    original = nil; projected = nil;
}
static void ConcurrencyAndLifetimeTests(void) {
    Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES];
    gEntered = dispatch_semaphore_create(0); gProceed = dispatch_semaphore_create(0);
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    __block BOOL oldResult = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @autoreleasepool { gBlockRead = YES; oldResult = [gManager isSpoofingEnabled]; }
        dispatch_semaphore_signal(finished);
    });
    if (dispatch_semaphore_wait(gEntered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
    [gManager disableSpoofingToggle];
    dispatch_semaphore_signal(gProceed);
    if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))) exit(2);
    CHECK(!oldResult && ![gManager fixtureEnabled] && ![gManager isSpoofingToggleEnabled], "cross-thread old source read cannot poison a newer toggle state");
    for (NSUInteger fault = 0; fault < 3; fault++) {
        Reset(); Write(Packet(@1, @2)); [gManager fixtureCold:YES];
        @autoreleasepool {
            if (fault == 0) gReadThrows = YES;
            if (fault == 1) gLogThrows = YES;
            if (fault == 2) gPathThrows = YES;
            CHECK(![gManager directReadPinnedLocationFromFile], "optional read/path/diagnostic exception returns nil");
        }
        CHECK(!gObservedSettings && !gPXGPSReadingPreferences, "selected decoded source roots and preference guard are released after exception/pool drain");
        gReadThrows = gLogThrows = gPathThrows = NO;
        CHECK([gManager directReadPinnedLocationFromFile] != nil, "failed reader is reusable on the next ordinary call");
    }
    Reset(); [gManager enableSpoofingWithLatitude:10 longitude:20]; __weak id weakOriginal;
    @autoreleasepool {
        PXMetadataLocation *original = [PXMetadataLocation new]; weakOriginal = original; original.throwsMetadata = YES;
        BOOL caught = NO;
        @try { [gManager modifySpoofedLocation:(CLLocation *)original]; } @catch (NSException *e) { caught = e == gExpected; }
        CHECK(caught, "native metadata exception propagates unchanged for caller fallback"); original = nil;
    }
    CHECK(!weakOriginal, "metadata exception releases the modifier input under both ARC modes");
}
static void SupersedeCommand(void) {
    CHECK(PXWriteGPSPreferences(gPath, @{@"PinnedLocation": @{@"latitude": @70, @"longitude": @80}, @"GPSSpoofingToggleEnabled": @YES}, @[], NULL) != nil,
        "newer enrolled source-only write is acknowledged at the adoption checkpoint");
}
static void VerifiedCommandTests(void) {
    Reset(); __block NSUInteger notices = 0;
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName:@"com.weaponx.locationSpoofingChanged" object:nil queue:nil usingBlock:^(NSNotification *note) {
        @try { notices++; } @finally { note = nil; }
    }];
    NSError *error = nil;
    Write(@[@1]); NSData *before = [NSData dataWithContentsOfFile:gPath];
    CHECK(![gManager enableSpoofingWithLatitude:10 longitude:20 error:&error] && error && ![gManager fixtureEnabled] && ![gManager isSpoofingToggleEnabled] && notices == 0,
        "unverified enable preserves prior RAM/toggle and suppresses notifications");
    CHECK([[NSData dataWithContentsOfFile:gPath] isEqual:before], "malformed source failure never silently repairs the existing file");
    Write(@{@"unrelated": @7}); error = nil;
    CHECK([gManager enableSpoofingWithLatitude:10 longitude:20 error:&error] && !error && [gManager isSpoofingEnabled] && notices == 1,
        "acknowledged pin/toggle command applies RAM and notifies once");
    NSDictionary *disk = PXReadRuntimeSourceDictionary(gPath, NULL);
    CHECK([disk[@"unrelated"] isEqual:@7] && [disk[@"GPSSpoofingToggleEnabled"] boolValue] && [disk[@"PinnedLocation"][@"latitude"] doubleValue] == 10,
        "verified manager command commits pin and toggle in one patch while preserving unknown keys");
    Write(@[@1]); error = nil;
    CHECK(![gManager disableSpoofingWithError:&error] && error && [gManager isSpoofingEnabled] && notices == 1,
        "failed remove does not pretend the active RAM pin was disabled or emit success");
    [[NSNotificationCenter defaultCenter] removeObserver:observer]; observer = nil;
    Reset(); Write(@{}); gClockAction = SupersedeCommand; error = nil;
    CHECK(![gManager enableSpoofingWithLatitude:10 longitude:20 error:&error] && [error.userInfo[@"gpsVerified"] boolValue] && ![gManager fixtureEnabled],
        "older acknowledged command declines RAM adoption after a newer GPS attempt without claiming rollback");
    Reset(); observer = [[NSNotificationCenter defaultCenter] addObserverForName:@"com.weaponx.locationSpoofingChanged" object:nil queue:nil usingBlock:^(NSNotification *note) {
        @try { @throw gExpected; } @finally { note = nil; }
    }];
    CHECK([gManager enableSpoofingWithLatitude:10 longitude:20 error:NULL] && [gManager isSpoofingEnabled],
        "observer exception cannot negate acknowledged source and RAM adoption");
    [[NSNotificationCenter defaultCenter] removeObserver:observer]; observer = nil;
}
static void RecursiveReload(void) {
    NSError *error = nil;
    CHECK(![gManager reloadSpoofingStateWithError:&error] && error,
        "nested reload declines before a second read without poisoning the owner");
}
static void NewFileOnlyPin(void) {
    CHECK(([gManager saveSpoofingLocation:@{@"latitude": @70, @"longitude": @80} error:NULL]),
        "newer source-only pin is acknowledged during the read checkpoint");
}
static void ReloadTests(void) {
    Reset(); [gManager enableSpoofingWithLatitude:10 longitude:20];
    LocationSpoofingManager *other = [[LocationSpoofingManager alloc] init];
    CHECK(PXWriteGPSPreferences(gPath, @{@"PinnedLocation": @{@"latitude": @0, @"longitude": @0},
        @"GPSSpoofingToggleEnabled": @NO}, @[], NULL) != nil, "file-only combined update acknowledged");
    CHECK([gManager getSpoofedLatitude] == 10 && [other getSpoofedLatitude] == 10 &&
        [gManager isSpoofingToggleEnabled] && [other isSpoofingToggleEnabled],
        "file-only writes preserve the explicit reload or app-reopen contract for existing managers");
    __block NSUInteger notices = 0;
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName:@"com.weaponx.locationSpoofingChanged" object:nil queue:nil
        usingBlock:^(__unused NSNotification *note) { notices++; }];
    gReads = gClocks = 0; NSError *error = nil;
    CHECK([gManager reloadSpoofingStateWithError:&error] && !error && gReads == 1 && gClocks == 1,
        "explicit reload admits pin and toggle with one uncached disk map and one clock checkpoint");
    CHECK(![gManager isSpoofingEnabled] && ![gManager isSpoofingToggleEnabled] && [gManager getSpoofedLatitude] == 0 &&
        [other getSpoofedLatitude] == 10 && !notices,
        "reload applies valid zero and OFF together without notifying or mutating another instance");
    CHECK([other reloadSpoofingStateWithError:NULL] && ![other isSpoofingEnabled] && [other getSpoofedLatitude] == 0,
        "each existing manager can explicitly refresh independently");
    LocationSpoofingManager *reopened = [[LocationSpoofingManager alloc] init];
    CHECK(![reopened isSpoofingToggleEnabled] && [reopened getSpoofedLatitude] == 0,
        "a newly initialized manager observes the persisted reopen state");
    [[NSNotificationCenter defaultCenter] removeObserver:observer]; observer = nil; other = nil; reopened = nil;
    Write(Packet(@5, @6)); CHECK([gManager reloadSpoofingStateWithError:NULL], "explicit reload can enable a newly persisted pin");
    PXLocationSpoofSnapshot *snapshot = [gManager currentSpoofSnapshot]; unsigned randoms = gRandoms;
    CHECK([gManager reloadSpoofingStateWithError:NULL] && [gManager currentSpoofSnapshot] == snapshot && gRandoms == randoms,
        "unchanged reload preserves snapshot identity generation and jitter draws");
    Write(Packet(@7, @8)); CHECK([gManager reloadSpoofingStateWithError:NULL], "changed pin map reload succeeds");
    PXLocationSpoofSnapshot *changed = [gManager currentSpoofSnapshot];
    CHECK(changed != snapshot && changed.generation == snapshot.generation + 1,
        "changed reload invalidates the current model without resetting generation history");
    snapshot = nil;
    NSArray *malformed = @[@[@1], @{@"PinnedLocation": @[]}, @{@"GPSSpoofingToggleEnabled": @[]}];
    for (id bad in malformed) {
        Write(bad); NSData *bytes = [NSData dataWithContentsOfFile:gPath]; error = nil;
        CHECK(![gManager reloadSpoofingStateWithError:&error] && error &&
            [gManager isSpoofingEnabled] && [gManager getSpoofedLatitude] == 7 && [gManager currentSpoofSnapshot] == changed &&
            [[NSData dataWithContentsOfFile:gPath] isEqual:bytes],
            "bad source reload preserves acknowledged RAM cache model and source bytes with an error");
    }
    Write(Packet(@9, @10)); gReadAction = ProbeMonitor;
    CHECK([gManager reloadSpoofingStateWithError:NULL], "reload source work occurs outside its manager monitor");
    gReadAction = RecursiveReload;
    CHECK([gManager reloadSpoofingStateWithError:NULL] && !gPXGPSReadingPreferences,
        "outer reload remains reusable after provider reentry");
    gClockAction = RecursiveReload;
    CHECK([gManager setSpoofingToggleEnabled:YES error:NULL] && [gManager isSpoofingEnabled],
        "reload reentry from command preparation declines without poisoning the command");
    gSourceBusy = YES; gReads = 0; error = nil;
    CHECK(![gManager reloadSpoofingStateWithError:&error] && error && !gReads && [gManager getSpoofedLatitude] == 9,
        "observed busy writer rejects reload before file I/O and preserves state"); gSourceBusy = NO;
    Write(Packet(@11, @12)); gReadAction = NewPin; error = nil;
    CHECK(![gManager reloadSpoofingStateWithError:&error] && error && [gManager getSpoofedLatitude] == 44,
        "reload cannot overwrite a newer explicit command admitted during its read");
    gReadAction = NewFileOnlyPin; error = nil;
    CHECK(![gManager reloadSpoofingStateWithError:&error] && error && [gManager getSpoofedLatitude] == 44,
        "read epoch rejects a newer source-only write even when manager epochs did not change");
    CHECK([gManager reloadSpoofingStateWithError:NULL] && [gManager getSpoofedLatitude] == 70,
        "a caller may retry a superseded reload without replaying any source write");
    CHECK(PXWriteGPSPreferences(gPath, @{}, @[@"PinnedLocation"], NULL) != nil &&
        [gManager setSpoofingToggleEnabled:YES error:NULL] && ![gManager isSpoofingEnabled] && [gManager getSpoofedLatitude] == 0,
        "toggle-on after file-only pin removal clears the stale known coordinate instead of exposing the old pin");
    Write(Packet(@70, @80)); CHECK([gManager reloadSpoofingStateWithError:NULL], "reload restores the next acknowledged read fixture");
    for (NSUInteger fault = 0; fault < 2; fault++) {
        gObservedSettings = nil; // Observe only this inner pool, not earlier autoreleased maps.
        gPathThrows = fault == 0; gReadThrows = fault == 1;
        @autoreleasepool {
            NSError *failure = nil;
            CHECK(![gManager reloadSpoofingStateWithError:&failure] && failure, "path and decoder exceptions report reload failure");
            failure = nil;
        }
        CHECK(!gObservedSettings && !gPXGPSReadingPreferences && [gManager getSpoofedLatitude] == 70,
            "reload exception releases selected decoded roots and its guard without dropping prior state");
        gPathThrows = gReadThrows = NO;
    }
    gClockFails = YES;
    CHECK([gManager reloadSpoofingStateWithError:NULL] && [gManager getSpoofedLatitude] == 70,
        "clock failure does not prevent an explicit valid disk reload"); gClockFails = NO;
    [[NSFileManager defaultManager] removeItemAtPath:gPath error:NULL];
    CHECK([gManager reloadSpoofingStateWithError:NULL] && ![gManager isSpoofingEnabled] &&
        ![gManager isSpoofingToggleEnabled] && ![gManager currentSpoofSnapshot],
        "absent file is an accepted empty map that clears active state without repairing disk");
    changed = nil; error = nil;
}
int main(void) {
    @autoreleasepool {
        gRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [[NSFileManager defaultManager] createDirectoryAtPath:gRoot withIntermediateDirectories:YES attributes:nil error:NULL];
        gPath = [gRoot stringByAppendingPathComponent:@"gps.plist"];
        TypedAndClockTests(); InitialMapTests(); ZeroAndSnapshotTests(); SensorTupleTests(); EpochTests(); MonitorAndMetadataTests(); ConcurrencyAndLifetimeTests(); VerifiedCommandTests(); ReloadTests();
        [[NSFileManager defaultManager] removeItemAtPath:gRoot error:NULL];
        gManager = nil; gRoot = nil; gPath = nil; gExpected = nil;
        printf("GPS manager read state: %u/%u checks passed\n", atomic_load(&gChecks) - atomic_load(&gFailures), atomic_load(&gChecks));
    }
    return atomic_load(&gFailures) ? 1 : 0;
}
