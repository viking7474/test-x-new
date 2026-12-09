#import "LocationSpoofingManager.h"
#import "TLinkIOSLogging.h"
#import "PXPaths.h"
#import "PXRuntimeSourceStore.h"
#import "PXGPSPreferencesWriter.h"
#import <objc/runtime.h>
#include <errno.h>
#include <math.h>
#include <time.h>
#include <stdint.h>

// GPS remains a separate live preference file under both package schemes.
// These helpers do not enroll it into the captured runtime snapshot schema.
static __thread BOOL gPXGPSReadingPreferences, gPXGPSConvertingPin;
static __thread BOOL gPXGPSCommandPreparing;
typedef NS_ENUM(NSUInteger, PXGPSCommandKind) {
    PXGPSSaveOnly, PXGPSEnablePin, PXGPSRemovePin, PXGPSToggleOn, PXGPSToggleOff
};

static double PXGPSCacheNow(void) {
    int savedErrno = errno;
    struct timespec value = {0};
    int result = clock_gettime(CLOCK_MONOTONIC_RAW, &value);
    errno = savedErrno;
    return result == 0 ? (double)value.tv_sec + (double)value.tv_nsec / 1e9 : NAN;
}

static BOOL PXGPSCoordinatesValid(double latitude, double longitude) {
    return isfinite(latitude) && isfinite(longitude) &&
        CLLocationCoordinate2DIsValid(CLLocationCoordinate2DMake(latitude, longitude));
}

static BOOL PXGPSPinCoordinates(NSDictionary *pin, double *latitude, double *longitude) {
    if (latitude) *latitude = NAN;
    if (longitude) *longitude = NAN;
    if (gPXGPSConvertingPin) return NO;
    gPXGPSConvertingPin = YES;
    id lat = nil, lon = nil;
    @try {
        if (![pin isKindOfClass:NSDictionary.class]) return NO;
        lat = pin[@"latitude"]; lon = pin[@"longitude"];
        if ((![(id)lat isKindOfClass:NSNumber.class] && ![(id)lat isKindOfClass:NSString.class]) ||
            (![(id)lon isKindOfClass:NSNumber.class] && ![(id)lon isKindOfClass:NSString.class])) return NO;
        double y = [lat doubleValue], x = [lon doubleValue];
        if (!PXGPSCoordinatesValid(y, x)) return NO;
        if (latitude) *latitude = y;
        if (longitude) *longitude = x;
        return YES;
    } @catch (__unused NSException *exception) { return NO; }
    @finally { lat = nil; lon = nil; pin = nil; gPXGPSConvertingPin = NO; }
}

static NSDictionary *PXGPSReadSettingsAtPath(NSString *path) {
    NSDictionary *settings = nil;
    @try {
        settings = PXReadRuntimeSourceDictionary(path, NULL);
        return [settings isKindOfClass:NSDictionary.class] ? settings : nil;
    } @catch (__unused NSException *exception) { return nil; }
    @finally { path = nil; settings = nil; }
}

static NSDictionary *PXGPSCopyValidatedPin(id pin) {
    NSDictionary *frozen = nil;
    @try {
        if (![pin isKindOfClass:NSDictionary.class]) return nil;
        // The real decoder already makes the entire property-list graph immutable.
        // Preserve string/number representations and additional pin metadata.
        frozen = [pin copy];
        return PXGPSPinCoordinates(frozen, NULL, NULL) ? frozen : nil;
    } @catch (__unused NSException *exception) { return nil; }
    @finally { pin = nil; frozen = nil; }
}

static NSError *PXGPSReloadError(NSInteger code, NSString *message) {
    @try { return [NSError errorWithDomain:@"WeaponXGPSReload" code:code userInfo:@{NSLocalizedDescriptionKey: message}]; }
    @finally { message = nil; }
}

// Constants
static NSString *PLIST_NAME = @"com.weaponx.gpsspoofing.plist";
static NSString *GLOBAL_SCOPE_PLIST = @"com.hydra.tlinkios.global_scope.plist";

// File-scope variables for caching
NSMutableDictionary *appSpoofingCache = nil;
NSDate *lastCacheRefreshTime = nil;  // Shared between shouldSpoofApp and refreshAppSpoofingCache methods 
                                     // to fix "set but not used" compiler warning

@interface PXLocationSpoofSnapshot ()
@property (nonatomic, readwrite, assign) CLLocationCoordinate2D coordinate;
@property (nonatomic, readwrite, assign) CLLocationDirection heading;
@property (nonatomic, readwrite, assign) CLLocationSpeed speed;
@property (nonatomic, readwrite, assign) NSUInteger generation;
@property (nonatomic, readwrite, strong) NSDate *timestamp;
@property (nonatomic, assign) CLLocationDegrees sourceLatitude;
@property (nonatomic, assign) CLLocationDegrees sourceLongitude;
@property (nonatomic, assign) BOOL sourceJitterEnabled;
@property (nonatomic, assign) BOOL sourceVariationsEnabled;
@property (nonatomic, assign) TransportationMode sourceTransportationMode;
@property (nonatomic, assign) CLLocationDirection sourceHeading;
@property (nonatomic, assign) CLLocationSpeed sourceSpeed;
@end

@implementation PXLocationSpoofSnapshot
@end

@interface LocationSpoofingManager ()
@property (nonatomic, assign) BOOL spoofingEnabled;
@property (nonatomic, assign) double latitude;
@property (nonatomic, assign) double longitude;
@property (nonatomic, strong) NSDictionary *cachedPinnedLocation; // Add persistent cache for pinned location
@property (nonatomic, assign) NSTimeInterval lastPinnedLocationReadTime; // Continuous-clock cache admission time
@property (nonatomic, assign) BOOL gpsCoordinateKnown;
@property (nonatomic, assign) uint64_t gpsStateEpoch;
@property (nonatomic, assign) uint64_t pinnedLocationCacheEpoch;
@property (nonatomic, assign) BOOL spoofingToggleState; // Explicit toggle state
@property (nonatomic, readwrite, assign) TransportationMode transportationMode;
@property (nonatomic, readwrite, assign) double maxMovementSpeed;
@property (nonatomic, readwrite, assign) double jitterAmount;
@property (nonatomic, readwrite, assign) double accuracyValue;
@property (nonatomic, readwrite, assign) BOOL jitterEnabled;
@property (nonatomic, readwrite, assign) double lastReportedSpeed;
@property (nonatomic, readwrite, assign) double lastReportedCourse;

// Path-based movement properties
@property (nonatomic, readwrite, assign) BOOL isMovingAlongPath;

@property (nonatomic, strong) NSTimer *pathMovementTimer;
@property (nonatomic, strong) NSArray<CLLocation *> *pathLocations;
@property (nonatomic, copy) void (^pathCompletionHandler)(BOOL);
@property (nonatomic, assign) double pathSpeed;
@property (nonatomic, strong) PXLocationSpoofSnapshot *locationSpoofSnapshot;
@property (nonatomic, assign) NSUInteger locationSpoofGeneration;

- (CLLocationCoordinate2D)resolvedSpoofCoordinate;
- (void)loadInitialGPSState;
- (BOOL)commitGPSUpdates:(NSDictionary *)updates removing:(NSArray *)keys kind:(PXGPSCommandKind)kind error:(NSError **)error;
- (void)publishGPSLocationChange:(NSDictionary *)info;

@end

@implementation LocationSpoofingManager

@synthesize positionVariationsEnabled = _positionVariationsEnabled;

#pragma mark - Singleton

+ (instancetype)sharedManager {
    static LocationSpoofingManager *sharedManager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedManager = [[self alloc] init];
    });
    return sharedManager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        // Initialize properties with defaults
        _spoofingEnabled = NO;
        _spoofingToggleState = NO;
        _latitude = 0.0;
        _longitude = 0.0;
        _cachedPinnedLocation = nil;
        _lastPinnedLocationReadTime = 0;
        _gpsCoordinateKnown = NO; _gpsStateEpoch = 0; _pinnedLocationCacheEpoch = 0;
        self.cachedScopedApps = [NSMutableDictionary dictionary];
        
        // Initialize advanced spoofing properties with defaults
        _transportationMode = TransportationModeStationary;
        _maxMovementSpeed = 0.2; // m/s (very slight drift for stationary)
        _jitterAmount = 1.0;     // Minimal jitter
        _accuracyValue = 10.0;   // Default accuracy (meters)
        _jitterEnabled = YES;    // Enable jitter by default
        _lastReportedSpeed = 0.0;
        _lastReportedCourse = 0.0;
        _positionVariationsEnabled = YES; // Enable position variations by default for realistic movement
        
        PXLog(@"[WeaponX] LocationSpoofingManager initialized with position variations %@", 
              _positionVariationsEnabled ? @"ENABLED" : @"DISABLED");
        
        @try {
            // One immutable settings map supplies both toggle and pin.
            [self loadInitialGPSState];
            [self loadScopedApps];
        } @catch (NSException *exception) {
            // Reset to default values if initialization fails
            _spoofingEnabled = NO;
            _spoofingToggleState = NO;
            _latitude = 0.0;
            _longitude = 0.0;
            _cachedPinnedLocation = nil;
            _gpsCoordinateKnown = NO;
            PXLog(@"[WeaponX] LocationSpoofingManager initialization exception: %@", exception);
        }
    }
    return self;
}

#pragma mark - Core Functionality

- (void)loadInitialGPSState {
    if (gPXGPSReadingPreferences) return;
    gPXGPSReadingPreferences = YES;
    NSString *path = nil;
    NSDictionary *settings = nil, *pin = nil, *retired = nil;
    id toggle = nil;
    uint64_t stateEpoch = 0, pinEpoch = 0;
    @try {
        @synchronized(self) { stateEpoch = _gpsStateEpoch; pinEpoch = _pinnedLocationCacheEpoch; }
        double now = PXGPSCacheNow();
        path = [self spoofingPlistPath];
        settings = PXGPSReadSettingsAtPath(path);
        pin = PXGPSCopyValidatedPin(settings[@"PinnedLocation"]);
        toggle = settings[@"GPSSpoofingToggleEnabled"];
        BOOL enabled = ([toggle isKindOfClass:NSNumber.class] || [toggle isKindOfClass:NSString.class]) && [toggle boolValue];
        double latitude = NAN, longitude = NAN;
        BOOL valid = PXGPSPinCoordinates(pin, &latitude, &longitude);
        @synchronized(self) {
            if (stateEpoch != _gpsStateEpoch || pinEpoch != _pinnedLocationCacheEpoch) return;
            retired = _cachedPinnedLocation;
            _spoofingToggleState = enabled; _spoofingEnabled = enabled && valid;
            _latitude = valid ? latitude : 0; _longitude = valid ? longitude : 0;
            _gpsCoordinateKnown = valid; _cachedPinnedLocation = pin; _lastPinnedLocationReadTime = now;
            _gpsStateEpoch++; _pinnedLocationCacheEpoch++;
        }
    } @finally {
        path = nil; settings = nil; pin = nil; retired = nil; toggle = nil;
        gPXGPSReadingPreferences = NO;
    }
}

- (BOOL)reloadSpoofingStateWithError:(NSError **)error {
    if (error) *error = nil;
    if (gPXGPSReadingPreferences || gPXGPSCommandPreparing) {
        if (error) *error = PXGPSReloadError(1, @"Reentrant GPS reload rejected");
        return NO;
    }
    gPXGPSReadingPreferences = YES;
    NSString *path = nil;
    NSDictionary *settings = nil, *pin = nil, *retiredPin = nil;
    PXLocationSpoofSnapshot *retiredSnapshot = nil;
    id rawPin = nil, toggle = nil;
    NSError *failure = nil;
    uint64_t stateEpoch = 0, pinEpoch = 0, sourceEpoch = 0;
    @try {
        sourceEpoch = PXGPSPreferencesReadEpoch();
        if (!PXGPSPreferencesReadEpochIsCurrent(sourceEpoch)) {
            if (error) *error = PXGPSReloadError(2, @"GPS writer is busy; retry reload");
            return NO;
        }
        @synchronized(self) { stateEpoch = _gpsStateEpoch; pinEpoch = _pinnedLocationCacheEpoch; }
        double now = PXGPSCacheNow();
        path = [self spoofingPlistPath];
        settings = PXReadRuntimeSourceDictionary(path, &failure);
        if (!settings) {
            if (error) *error = failure ?: PXGPSReloadError(3, @"GPS source could not be read");
            return NO;
        }
        rawPin = settings[@"PinnedLocation"]; toggle = settings[@"GPSSpoofingToggleEnabled"];
        pin = PXGPSCopyValidatedPin(rawPin);
        if ((rawPin && !pin) || (toggle && ![toggle isKindOfClass:NSNumber.class] && ![toggle isKindOfClass:NSString.class])) {
            if (error) *error = PXGPSReloadError(4, @"Invalid GPS pin or toggle");
            return NO;
        }
        double latitude = NAN, longitude = NAN;
        BOOL valid = PXGPSPinCoordinates(pin, &latitude, &longitude);
        BOOL enabled = [toggle boolValue];
        BOOL superseded = NO;
        @synchronized(self) {
            // The source checkpoint is scalar-only; never acquire writer gate
            // or read disk while holding the manager monitor.
            superseded = stateEpoch != _gpsStateEpoch || pinEpoch != _pinnedLocationCacheEpoch ||
                !PXGPSPreferencesReadEpochIsCurrent(sourceEpoch);
            if (!superseded) {
                BOOL changed = _spoofingToggleState != enabled || _spoofingEnabled != (enabled && valid) ||
                    _gpsCoordinateKnown != valid || (valid && (_latitude != latitude || _longitude != longitude));
                retiredPin = _cachedPinnedLocation;
                if (changed) { retiredSnapshot = _locationSpoofSnapshot; _locationSpoofSnapshot = nil; }
                _spoofingToggleState = enabled; _spoofingEnabled = enabled && valid;
                _gpsCoordinateKnown = valid; _latitude = valid ? latitude : 0; _longitude = valid ? longitude : 0;
                _cachedPinnedLocation = pin; _lastPinnedLocationReadTime = now;
                _gpsStateEpoch++; _pinnedLocationCacheEpoch++;
            }
        }
        if (superseded) {
            if (error) *error = PXGPSReloadError(5, @"GPS state changed during reload; retry");
            return NO;
        }
        return YES;
    } @catch (__unused NSException *exception) {
        if (error) *error = PXGPSReloadError(6, @"GPS reload failed");
        return NO;
    } @finally {
        path = nil; settings = nil; pin = nil; retiredPin = nil; retiredSnapshot = nil;
        rawPin = nil; toggle = nil; failure = nil; gPXGPSReadingPreferences = NO;
    }
}

- (BOOL)isSpoofingEnabled {
    uint64_t epoch = 0;
    @synchronized(self) {
        if (!_spoofingToggleState) {
            if (_spoofingEnabled) { _spoofingEnabled = NO; _gpsStateEpoch++; }
            return NO;
        }
        if (_spoofingEnabled && _gpsCoordinateKnown && PXGPSCoordinatesValid(_latitude, _longitude)) return YES;
        epoch = _gpsStateEpoch;
    }
    NSDictionary *pin = nil;
    @try {
        // No caller-held manager monitor on this hot admission path.
        pin = [self directReadPinnedLocationFromFile];
        double latitude = NAN, longitude = NAN;
        BOOL valid = PXGPSPinCoordinates(pin, &latitude, &longitude);
        @synchronized(self) {
            if (epoch == _gpsStateEpoch) {
                if (valid) {
                    _latitude = latitude; _longitude = longitude;
                    _gpsCoordinateKnown = YES; _spoofingEnabled = YES; _gpsStateEpoch++;
                } else { _spoofingEnabled = NO; }
            }
            return _spoofingToggleState && _spoofingEnabled && _gpsCoordinateKnown &&
                PXGPSCoordinatesValid(_latitude, _longitude);
        }
    } @finally { pin = nil; }
}

- (void)enableSpoofingWithLatitude:(double)latitude longitude:(double)longitude {
    NSError *error = nil;
    @try {
        if (![self enableSpoofingWithLatitude:latitude longitude:longitude error:&error]) PXLog(@"[WeaponX] GPS command failed: %@", error);
    } @finally { error = nil; }
}

- (void)disableSpoofing {
    NSError *error = nil;
    @try {
        if (![self disableSpoofingWithError:&error]) PXLog(@"[WeaponX] GPS command failed: %@", error);
    } @finally { error = nil; }
}

- (BOOL)commitGPSUpdates:(NSDictionary *)updates removing:(NSArray *)keys kind:(PXGPSCommandKind)kind error:(NSError **)error {
    if (error) *error = nil;
    if (gPXGPSCommandPreparing) {
        if (error) *error = [NSError errorWithDomain:@"WeaponXGPS" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Reentrant GPS command rejected"}];
        return NO;
    }
    gPXGPSCommandPreparing = YES;
    NSString *path = nil;
    PXGPSWriteReceipt *receipt = nil;
    NSDictionary *pin = nil, *retiredPin = nil;
    PXLocationSpoofSnapshot *retiredSnapshot = nil;
    @try {
        if (kind > PXGPSToggleOff) {
            if (error) *error = [NSError errorWithDomain:@"WeaponXGPS" code:5 userInfo:@{NSLocalizedDescriptionKey: @"Invalid GPS command"}];
            return NO;
        }
        path = [self spoofingPlistPath];
        receipt = PXWriteGPSPreferences(path, updates, keys, error);
        if (!receipt) return NO;
        if (kind == PXGPSSaveOnly) return YES;
        pin = PXGPSCopyValidatedPin(receipt.settings[@"PinnedLocation"]);
        double latitude = NAN, longitude = NAN;
        BOOL valid = PXGPSPinCoordinates(pin, &latitude, &longitude);
        if (kind == PXGPSEnablePin && !valid) {
            if (error) *error = [NSError errorWithDomain:@"WeaponXGPS" code:2 userInfo:@{NSLocalizedDescriptionKey: @"GPS saved but state adoption failed", @"gpsVerified": @YES}];
            return NO;
        }
        double now = PXGPSCacheNow();
        @synchronized(self) {
            // Atomic scalar receipt check: never wait for writer I/O while
            // holding this manager's monitor. No writer gate acquires self.
            if (!PXGPSWriteReceiptIsCurrent(receipt)) {
                if (error) *error = [NSError errorWithDomain:@"WeaponXGPS" code:3 userInfo:@{NSLocalizedDescriptionKey: @"GPS command superseded after save", @"gpsVerified": @YES}];
                return NO;
            }
            retiredPin = _cachedPinnedLocation; retiredSnapshot = _locationSpoofSnapshot;
            _gpsStateEpoch++; _pinnedLocationCacheEpoch++;
            if (kind == PXGPSEnablePin) {
                _spoofingToggleState = YES; _spoofingEnabled = YES; _gpsCoordinateKnown = YES;
                _latitude = latitude; _longitude = longitude;
                _cachedPinnedLocation = pin; _lastPinnedLocationReadTime = now; _locationSpoofSnapshot = nil;
            } else if (kind == PXGPSRemovePin) {
                _spoofingEnabled = NO; _gpsCoordinateKnown = NO; _latitude = 0; _longitude = 0;
                _cachedPinnedLocation = nil; _lastPinnedLocationReadTime = 0; _locationSpoofSnapshot = nil;
            } else if (kind == PXGPSToggleOn) {
                _spoofingToggleState = YES; _spoofingEnabled = valid;
                _gpsCoordinateKnown = valid;
                _latitude = valid ? latitude : 0; _longitude = valid ? longitude : 0;
                if (!valid) _locationSpoofSnapshot = nil;
                _cachedPinnedLocation = pin; _lastPinnedLocationReadTime = now;
            } else {
                _spoofingToggleState = NO; _spoofingEnabled = NO;
            }
        }
        return YES;
    } @catch (__unused NSException *exception) {
        if (error) *error = [NSError errorWithDomain:@"WeaponXGPS" code:4 userInfo:@{NSLocalizedDescriptionKey: @"GPS command failed"}];
        return NO;
    } @finally {
        path = nil; receipt = nil; pin = nil; retiredPin = nil; retiredSnapshot = nil;
        updates = nil; keys = nil; gPXGPSCommandPreparing = NO;
    }
}

- (void)publishGPSLocationChange:(NSDictionary *)info {
    @try {
        [[NSNotificationCenter defaultCenter] postNotificationName:@"com.weaponx.locationSpoofingChanged" object:nil userInfo:info];
    } @catch (__unused NSException *exception) {
        // Source/RAM commit already succeeded; observer failure is not rollback.
    } @finally { info = nil; }
}

- (BOOL)enableSpoofingWithLatitude:(double)latitude longitude:(double)longitude error:(NSError **)error {
    NSDictionary *pin = nil, *updates = nil, *info = nil;
    @try {
        pin = @{@"latitude": @(latitude), @"longitude": @(longitude)};
        updates = @{@"PinnedLocation": pin, @"GPSSpoofingToggleEnabled": @YES};
        info = @{@"latitude": @(latitude), @"longitude": @(longitude), @"enabled": @YES};
        if (![self commitGPSUpdates:updates removing:@[] kind:PXGPSEnablePin error:error]) return NO;
        [self publishGPSLocationChange:info];
        return YES;
    } @finally { pin = nil; updates = nil; info = nil; }
}

- (BOOL)disableSpoofingWithError:(NSError **)error {
    NSDictionary *info = nil;
    @try {
        info = @{@"enabled": @NO};
        if (![self commitGPSUpdates:@{} removing:@[@"PinnedLocation"] kind:PXGPSRemovePin error:error]) return NO;
        [self publishGPSLocationChange:info];
        return YES;
    } @finally { info = nil; }
}

- (BOOL)setSpoofingToggleEnabled:(BOOL)enabled error:(NSError **)error {
    return [self commitGPSUpdates:@{@"GPSSpoofingToggleEnabled": @(enabled)} removing:@[]
        kind:enabled ? PXGPSToggleOn : PXGPSToggleOff error:error];
}

- (BOOL)saveSpoofingLocation:(NSDictionary *)location error:(NSError **)error {
    @try {
        return [self commitGPSUpdates:location ? @{@"PinnedLocation": location} : @{@"PinnedLocation": @[]}
            removing:@[] kind:PXGPSSaveOnly error:error];
    } @finally { location = nil; }
}

- (BOOL)saveSpoofingToggleState:(BOOL)enabled error:(NSError **)error {
    return [self commitGPSUpdates:@{@"GPSSpoofingToggleEnabled": @(enabled)} removing:@[] kind:PXGPSSaveOnly error:error];
}

#pragma mark - Settings Management

- (NSString *)spoofingPlistPath {
    @try {
        NSString *plistPath = [PXPreferencesPath() stringByAppendingPathComponent:PLIST_NAME];
        
        PXLog(@"[WeaponX] Using GPS spoofing plist path: %@", plistPath);
        return plistPath;
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception getting spoofing plist path: %@", exception);
        // Fallback to default path
        return [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:PLIST_NAME];
    }
}

- (NSString *)globalScopePlistPath {
    @try {
        return PXGlobalScopePath();
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception getting global scope plist path: %@", exception);
        // Fallback to default path
        return [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:GLOBAL_SCOPE_PLIST];
    }
}

- (void)saveSpoofingLocation:(NSDictionary *)location {
    NSError *error = nil;
    @try {
        if (![self saveSpoofingLocation:location error:&error]) PXLog(@"[WeaponX] GPS command failed: %@", error);
    } @finally { error = nil; location = nil; }
}

- (NSDictionary *)loadSpoofingLocation {
    if (gPXGPSReadingPreferences) return @{};
    gPXGPSReadingPreferences = YES;
    NSString *path = nil;
    NSDictionary *settings = nil, *pin = nil;
    @try {
        path = [self spoofingPlistPath];
        settings = PXGPSReadSettingsAtPath(path);
        pin = PXGPSCopyValidatedPin(settings[@"PinnedLocation"]);
        return pin ?: @{};
    } @catch (__unused NSException *exception) { return @{}; }
    @finally { path = nil; settings = nil; pin = nil; gPXGPSReadingPreferences = NO; }
}

- (void)loadScopedApps {
    @try {
        // Add a cooldown timer to prevent excessive reloading
        static NSTimeInterval lastLoadTime = 0;
        NSTimeInterval currentTime = [[NSDate date] timeIntervalSince1970];
        
        // Only allow reloading once every 30 seconds
        if (currentTime - lastLoadTime < 30.0 && self.cachedScopedApps.count > 0) {
            PXLog(@"[WeaponX] LocationSpoofingManager: Skipping reload of scoped apps (cooldown active)");
            return;
        }
        
        lastLoadTime = currentTime;
        
        // Try rootless path first
        NSString *prefsPath = @"/var/mobile/Library/Preferences";
        NSString *scopedAppsFile = [prefsPath stringByAppendingPathComponent:@"com.hydra.tlinkios.global_scope.plist"];
        PXLog(@"[WeaponX] LocationSpoofingManager: Trying to load scoped apps from: %@", scopedAppsFile);
        
        // Fallback to standard path if rootless path doesn't exist
        NSFileManager *fileManager = [NSFileManager defaultManager];
        if (![fileManager fileExistsAtPath:scopedAppsFile]) {
            PXLog(@"[WeaponX] LocationSpoofingManager: First path not found, trying Dopamine 2 path");
            // Try Dopamine 2 path
            prefsPath = @"/private/var/mobile/Library/Preferences";
            scopedAppsFile = [prefsPath stringByAppendingPathComponent:@"com.hydra.tlinkios.global_scope.plist"];
            
            // Fallback to older paths if needed
            if (![fileManager fileExistsAtPath:scopedAppsFile]) {
                PXLog(@"[WeaponX] LocationSpoofingManager: Dopamine 2 path not found, trying legacy path");
                prefsPath = @"/var/mobile/Library/Preferences";
                scopedAppsFile = [prefsPath stringByAppendingPathComponent:@"com.hydra.tlinkios.global_scope.plist"];
            }
        }
        
        PXLog(@"[WeaponX] LocationSpoofingManager: Loading scoped apps from: %@", scopedAppsFile);
        PXLog(@"[WeaponX] LocationSpoofingManager: File exists: %@", [fileManager fileExistsAtPath:scopedAppsFile] ? @"YES" : @"NO");
        
        // Load scoped apps from the global scope file
        NSDictionary *scopedAppsDict = [NSDictionary dictionaryWithContentsOfFile:scopedAppsFile];
        PXLog(@"[WeaponX] LocationSpoofingManager: Loaded dictionary: %@", scopedAppsDict ? @"YES" : @"NO");
        
        NSDictionary *savedApps = scopedAppsDict[@"ScopedApps"];
        PXLog(@"[WeaponX] LocationSpoofingManager: Scoped apps entry found in dictionary: %@", savedApps ? @"YES" : @"NO");
        
        if (savedApps) {
            PXLog(@"[WeaponX] LocationSpoofingManager: Number of scoped apps found: %lu", (unsigned long)savedApps.count);
            if (savedApps.count > 0) {
                PXLog(@"[WeaponX] LocationSpoofingManager: App list includes: %@", [savedApps allKeys]);
            }
            
            // Retain old apps if loading fails
            NSMutableDictionary *oldApps = [NSMutableDictionary dictionaryWithDictionary:self.cachedScopedApps];
            
            // Make sure we properly update the cached scoped apps dictionary
            if (!self.cachedScopedApps) {
                self.cachedScopedApps = [NSMutableDictionary dictionaryWithDictionary:savedApps];
            } else {
                [self.cachedScopedApps removeAllObjects];
                [self.cachedScopedApps addEntriesFromDictionary:savedApps];
            }
            
            // Validate we successfully loaded apps
            if (self.cachedScopedApps.count == 0 && oldApps.count > 0) {
                // Loading failed, restore old apps
                self.cachedScopedApps = oldApps;
                PXLog(@"[WeaponX] LocationSpoofingManager: Failed to load scoped apps, restored previous list with %lu items", 
                      (unsigned long)oldApps.count);
            } else {
                PXLog(@"[WeaponX] LocationSpoofingManager: Loaded %lu scoped apps from %@", 
                      (unsigned long)savedApps.count, scopedAppsFile);
            }
        } else {
            // Keep the existing apps if loading failed
            if (self.cachedScopedApps.count == 0) {
                self.cachedScopedApps = [NSMutableDictionary dictionary];
                
                // Add common location apps as a fallback
                NSArray *commonLocationApps = @[
                    @"com.apple.Maps",
                    @"com.google.Maps",
                    @"com.waze.iphone",
                    @"com.ubercab.UberClient",
                    @"com.ubercab.UberPartner",
                    @"com.zimride.instant",
                    @"com.yelp.yelpiphone",
                    @"com.seatgeek.SeatGeek"
                ];
                
                for (NSString *app in commonLocationApps) {
                    self.cachedScopedApps[app] = @{@"enabled": @YES};
                }
                
                PXLog(@"[WeaponX] LocationSpoofingManager: ⚠️ Failed to load scoped apps, using fallback list with common apps");
            } else {
                PXLog(@"[WeaponX] LocationSpoofingManager: ⚠️ Failed to load new scoped apps, keeping existing list with %lu items",
                      (unsigned long)self.cachedScopedApps.count);
            }
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] LocationSpoofingManager: Exception loading scoped apps: %@", exception);
        // Maintain existing dictionary on error
        if (!self.cachedScopedApps) {
            self.cachedScopedApps = [NSMutableDictionary dictionary];
        }
    }
}

#pragma mark - GPS Data Modification

- (CLLocation *)modifySpoofedLocation:(CLLocation *)originalLocation {
    PXLocationSpoofSnapshot *snapshot = nil;
    CLLocation *spoofedLocation = nil;
    NSDate *timestamp = nil;
    @try {
        if (!originalLocation || ![self isSpoofingEnabled]) return originalLocation;
        double accuracy = 0;
        @synchronized(self) {
            snapshot = [self currentSpoofSnapshot];
            accuracy = _accuracyValue;
        }
        if (!snapshot) return originalLocation;
        // Native metadata getters and construction may call app code. Keep them
        // outside the manager monitor, retaining the admitted immutable snapshot.
        CLLocationDistance altitude = originalLocation.altitude;
        CLLocationAccuracy verticalAccuracy = originalLocation.verticalAccuracy;
        timestamp = originalLocation.timestamp ?: snapshot.timestamp;
        spoofedLocation = [[CLLocation alloc] initWithCoordinate:snapshot.coordinate
            altitude:altitude horizontalAccuracy:accuracy verticalAccuracy:verticalAccuracy
            course:snapshot.heading speed:snapshot.speed timestamp:timestamp];
        PXAttachLocationSpoofSnapshot(spoofedLocation, snapshot);
        return spoofedLocation;
    } @finally { originalLocation = nil; snapshot = nil; spoofedLocation = nil; timestamp = nil; }
}

- (PXLocationSpoofSnapshot *)buildSpoofSnapshotAdvancingGeneration:(BOOL)advance {
    @synchronized(self) {
        if (!_spoofingToggleState || !_spoofingEnabled) return nil;

        CLLocationCoordinate2D base = CLLocationCoordinate2DMake(_latitude, _longitude);
        if (!CLLocationCoordinate2DIsValid(base) || !isfinite(base.latitude) || !isfinite(base.longitude)) {
            return nil;
        }

        PXLocationSpoofSnapshot *cached = self.locationSpoofSnapshot;
        BOOL sourceMatches = cached &&
            cached.sourceLatitude == base.latitude &&
            cached.sourceLongitude == base.longitude &&
            cached.sourceJitterEnabled == _jitterEnabled &&
            cached.sourceVariationsEnabled == _positionVariationsEnabled &&
            cached.sourceTransportationMode == _transportationMode &&
            cached.sourceHeading == _lastReportedCourse &&
            cached.sourceSpeed == _lastReportedSpeed;
        if (!advance && sourceMatches) return cached;

        CLLocationCoordinate2D projected = base;
        if (_jitterEnabled && _positionVariationsEnabled) {
            double minimumMeters = 0.5;
            double spanMeters = 1.5;
            if (_transportationMode == TransportationModeWalking) {
                minimumMeters = 1.0;
                spanMeters = 4.0;
            } else if (_transportationMode == TransportationModeDriving) {
                minimumMeters = 2.0;
                spanMeters = 6.0;
            }
            double unit = (double)arc4random_uniform(10000) / 9999.0;
            double distanceMeters = minimumMeters + (spanMeters * unit);
            double angle = ((double)arc4random_uniform(36000) / 100.0) * M_PI / 180.0;
            double latitudeRadians = base.latitude * M_PI / 180.0;
            double longitudeScale = MAX(0.01, fabs(cos(latitudeRadians)));
            projected.latitude += (distanceMeters * cos(angle)) / 111000.0;
            projected.longitude += (distanceMeters * sin(angle)) / (111000.0 * longitudeScale);
        }
        if (!CLLocationCoordinate2DIsValid(projected)) projected = base;

        double heading = isfinite(_lastReportedCourse) ? _lastReportedCourse : 0.0;
        heading = fmod(heading, 360.0);
        if (heading < 0.0) heading += 360.0;
        double speed = (isfinite(_lastReportedSpeed) && _lastReportedSpeed >= 0.0) ? _lastReportedSpeed : 0.0;

        PXLocationSpoofSnapshot *snapshot = [PXLocationSpoofSnapshot new];
        snapshot.coordinate = projected;
        snapshot.heading = heading;
        snapshot.speed = speed;
        snapshot.generation = ++self.locationSpoofGeneration;
        snapshot.timestamp = [NSDate date];
        snapshot.sourceLatitude = base.latitude;
        snapshot.sourceLongitude = base.longitude;
        snapshot.sourceJitterEnabled = _jitterEnabled;
        snapshot.sourceVariationsEnabled = _positionVariationsEnabled;
        snapshot.sourceTransportationMode = _transportationMode;
        snapshot.sourceHeading = _lastReportedCourse;
        snapshot.sourceSpeed = _lastReportedSpeed;
        self.locationSpoofSnapshot = snapshot;
        return snapshot;
    }
}

- (PXLocationSpoofSnapshot *)currentSpoofSnapshot {
    return [self buildSpoofSnapshotAdvancingGeneration:NO];
}

- (PXLocationSensorState)currentSensorState {
    PXLocationSpoofSnapshot *snapshot = nil;
    @try {
        snapshot = [self currentSpoofSnapshot];
        if (!snapshot) return (PXLocationSensorState){0};
        // Every scalar comes from this immutable generation, including raw
        // speed/course. Do not mix current manager getters with an older model.
        return (PXLocationSensorState){
            .active = YES,
            .speed = snapshot.sourceSpeed,
            .course = snapshot.sourceHeading,
            .transportationMode = snapshot.sourceTransportationMode,
            .generation = snapshot.generation,
        };
    } @finally { snapshot = nil; }
}

- (BOOL)positionVariationsEnabled {
    @synchronized(self) { return _positionVariationsEnabled; }
}

- (void)setPositionVariationsEnabled:(BOOL)enabled {
    @synchronized(self) { _positionVariationsEnabled = enabled; }
}

- (PXLocationSpoofSnapshot *)advanceSpoofSnapshotForUpdate {
    return [self buildSpoofSnapshotAdvancingGeneration:YES];
}

- (CLLocationCoordinate2D)resolvedSpoofCoordinate {
    uint64_t epoch = 0;
    @synchronized(self) {
        if (_gpsCoordinateKnown && PXGPSCoordinatesValid(_latitude, _longitude))
            return CLLocationCoordinate2DMake(_latitude, _longitude);
        epoch = _gpsStateEpoch;
    }
    NSDictionary *pin = nil;
    @try {
        pin = [self directReadPinnedLocationFromFile];
        double latitude = NAN, longitude = NAN;
        BOOL valid = PXGPSPinCoordinates(pin, &latitude, &longitude);
        @synchronized(self) {
            if (valid && epoch == _gpsStateEpoch) {
                _latitude = latitude; _longitude = longitude;
                _gpsCoordinateKnown = YES; _spoofingEnabled = YES; _gpsStateEpoch++;
            }
            return CLLocationCoordinate2DMake(_latitude, _longitude);
        }
    } @finally { pin = nil; }
}

- (double)getSpoofedLatitude {
    CLLocationCoordinate2D coordinate = [self resolvedSpoofCoordinate];
    return coordinate.latitude;
}

- (double)getSpoofedLongitude {
    CLLocationCoordinate2D coordinate = [self resolvedSpoofCoordinate];
    return coordinate.longitude;
}

#pragma mark - App Scoping

- (BOOL)shouldSpoofApp:(NSString *)bundleID {
    if (!bundleID) {
        return NO;
    }
    
    // Early check - if not enabled, no need to check scoped apps
    if (![self isSpoofingEnabled]) {
        return NO;
    }
    
    @try {
        // Use an in-memory cache with time expiration to avoid constant plist checks
        // Use file scope variables for sharing
        extern NSMutableDictionary *appSpoofingCache;
        extern NSDate *lastCacheRefreshTime;
        
        // Initialize cache if needed
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            if (appSpoofingCache == nil) {
                appSpoofingCache = [NSMutableDictionary dictionary];
                lastCacheRefreshTime = [NSDate date];
            }
        });
        
        // Check if we have a valid cached result
        NSDate *currentDate = [NSDate date];
        NSNumber *cachedResult = appSpoofingCache[bundleID];
        
        // Cache is valid for longer time (2 minutes) to avoid excessive file reads
        if (cachedResult && lastCacheRefreshTime && [currentDate timeIntervalSinceDate:lastCacheRefreshTime] < 120.0) {
            return [cachedResult boolValue];
        }
        
        // Direct check against the cached dictionary
        if (self.cachedScopedApps[bundleID]) {
            BOOL isEnabled = [self.cachedScopedApps[bundleID][@"enabled"] boolValue];
            // Update cache
            appSpoofingCache[bundleID] = @(isEnabled);
            return isEnabled;
        }
        
        // Try case-insensitive comparison
        NSString *lowercaseBundleID = [bundleID lowercaseString];
        for (NSString *key in self.cachedScopedApps) {
            if ([[key lowercaseString] isEqualToString:lowercaseBundleID]) {
                BOOL isEnabled = [self.cachedScopedApps[key][@"enabled"] boolValue];
                // Add to case-sensitive cache for future lookups
                appSpoofingCache[bundleID] = @(isEnabled);
                return isEnabled;
            }
        }
        
        // As a fallback for location apps, check common location-based apps
        NSArray *commonLocationApps = @[
            @"com.apple.Maps",
            @"com.google.Maps",
            @"com.waze.iphone",
            @"com.ubercab.UberClient",
            @"com.ubercab.UberPartner",
            @"com.zimride.instant",
            @"com.yelp.yelpiphone",
            @"com.seatgeek.SeatGeek"
        ];
        
        if ([commonLocationApps containsObject:bundleID]) {
            // Add to cache for future lookups
            appSpoofingCache[bundleID] = @YES;
            return YES;
        }
        
        // Log the failure only occasionally to avoid log spam
        static NSTimeInterval lastLogTime = 0;
        NSTimeInterval currentTime = [[NSDate date] timeIntervalSince1970];
        if (currentTime - lastLogTime > 60.0) {
            PXLog(@"[WeaponX] App %@ not found in scoped apps, spoofing disabled for this app", bundleID);
            lastLogTime = currentTime;
        }
        
        // Not found after all attempts - cache negative result
        appSpoofingCache[bundleID] = @NO;
        return NO;
    } @catch (NSException *exception) {
        // Only log occasionally to reduce overhead
        static NSTimeInterval lastLogTime = 0;
        NSTimeInterval currentTime = [[NSDate date] timeIntervalSince1970];
        if (currentTime - lastLogTime > 60.0) {
            PXLog(@"[WeaponX] Exception in shouldSpoofApp: %@", exception);
            lastLogTime = currentTime;
        }
        return NO;
    }
}

// Helper method to refresh the app spoofing cache
- (void)refreshAppSpoofingCache {
    static BOOL isRefreshing = NO;
    
    // Prevent concurrent refreshes
    @synchronized(self) {
        if (isRefreshing) return;
        isRefreshing = YES;
    }
    
    @try {
        // Load scoped apps from disk
        [self loadScopedApps];
        
        // Create or update the static cache - use extern variables for access from shouldSpoofApp
        extern NSMutableDictionary *appSpoofingCache;
        extern NSDate *lastCacheRefreshTime;
        
        if (!appSpoofingCache) {
            appSpoofingCache = [NSMutableDictionary dictionary];
        } else {
            [appSpoofingCache removeAllObjects];
        }
        
        // Rebuild the cache
        for (NSString *bundleID in self.cachedScopedApps) {
            BOOL isEnabled = [self.cachedScopedApps[bundleID][@"enabled"] boolValue];
            appSpoofingCache[bundleID] = @(isEnabled);
        }
        
        // Add common location apps as enabled by default
        NSArray *commonLocationApps = @[
            @"com.apple.Maps",
            @"com.google.Maps",
            @"com.waze.iphone",
            @"com.ubercab.UberClient",
            @"com.ubercab.UberPartner",
            @"com.zimride.instant",
            @"com.yelp.yelpiphone",
            @"com.seatgeek.SeatGeek"
        ];
        
        for (NSString *app in commonLocationApps) {
            if (!appSpoofingCache[app]) {
                appSpoofingCache[app] = @YES;
            }
        }
        
        // Update refresh timestamp and make it accessible to shouldSpoofApp
        lastCacheRefreshTime = [NSDate date];
        
        PXLog(@"[WeaponX] App spoofing cache refreshed with %lu apps at %@", 
              (unsigned long)appSpoofingCache.count, 
              lastCacheRefreshTime ? [NSDateFormatter localizedStringFromDate:lastCacheRefreshTime 
                                                                    dateStyle:NSDateFormatterShortStyle 
                                                                    timeStyle:NSDateFormatterMediumStyle] : @"unknown time");
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Error refreshing app spoofing cache: %@", exception);
    } @finally {
        // Always reset the refreshing flag
        @synchronized(self) {
            isRefreshing = NO;
        }
    }
}

/**
 * Directly reads pinned location from plist file with caching.
 * Returns nil if no pinned location is found.
 */
- (NSDictionary *)directReadPinnedLocationFromFile {
    if (gPXGPSReadingPreferences) return nil;
    gPXGPSReadingPreferences = YES;
    NSDictionary *basis = nil, *settings = nil, *pin = nil, *retired = nil;
    NSString *path = nil;
    uint64_t epoch = 0;
    double now = NAN, loadedAt = NAN;
    BOOL captured = NO;
    @try {
        @synchronized(self) {
            basis = _cachedPinnedLocation; loadedAt = _lastPinnedLocationReadTime;
            epoch = _pinnedLocationCacheEpoch; captured = YES;
        }
        now = PXGPSCacheNow();
        if (basis && isfinite(now) && isfinite(loadedAt) && now >= loadedAt && now - loadedAt < 15.0) {
            @synchronized(self) {
                return epoch == _pinnedLocationCacheEpoch && basis == _cachedPinnedLocation ? basis : nil;
            }
        }
        path = [self spoofingPlistPath];
        settings = PXGPSReadSettingsAtPath(path);
        pin = PXGPSCopyValidatedPin(settings[@"PinnedLocation"]);
        if (pin) {
            double latitude = NAN, longitude = NAN;
            PXGPSPinCoordinates(pin, &latitude, &longitude);
            PXLog(@"[WeaponX] Loaded pinned location from file: %.6f, %.6f (lat, lon)", latitude, longitude);
        }
        @synchronized(self) {
            if (epoch != _pinnedLocationCacheEpoch || basis != _cachedPinnedLocation) return nil;
            retired = _cachedPinnedLocation;
            _cachedPinnedLocation = pin; _lastPinnedLocationReadTime = now;
            _pinnedLocationCacheEpoch++;
        }
        return pin;
    } @catch (__unused NSException *exception) {
        @synchronized(self) {
            if (captured && epoch == _pinnedLocationCacheEpoch && basis == _cachedPinnedLocation) {
                retired = _cachedPinnedLocation;
                _cachedPinnedLocation = nil; _lastPinnedLocationReadTime = now;
                _pinnedLocationCacheEpoch++;
            }
        }
        return nil;
    } @finally {
        basis = nil; settings = nil; pin = nil; retired = nil; path = nil;
        gPXGPSReadingPreferences = NO;
    }
}

- (void)saveSpoofingToggleState:(BOOL)enabled {
    NSError *error = nil;
    @try {
        if (![self saveSpoofingToggleState:enabled error:&error]) PXLog(@"[WeaponX] GPS command failed: %@", error);
    } @finally { error = nil; }
}

- (BOOL)loadSpoofingToggleState {
    if (gPXGPSReadingPreferences) return NO;
    gPXGPSReadingPreferences = YES;
    NSString *path = nil;
    NSDictionary *settings = nil;
    id value = nil;
    @try {
        path = [self spoofingPlistPath];
        settings = PXGPSReadSettingsAtPath(path);
        value = settings[@"GPSSpoofingToggleEnabled"];
        if (![value isKindOfClass:NSNumber.class] && ![value isKindOfClass:NSString.class]) return NO;
        return [value boolValue];
    } @catch (__unused NSException *exception) { return NO; }
    @finally { path = nil; settings = nil; value = nil; gPXGPSReadingPreferences = NO; }
}

- (void)enableSpoofingToggle {
    NSError *error = nil;
    @try {
        if (![self setSpoofingToggleEnabled:YES error:&error]) PXLog(@"[WeaponX] GPS command failed: %@", error);
    } @finally { error = nil; }
}

- (void)disableSpoofingToggle {
    NSError *error = nil;
    @try {
        if (![self setSpoofingToggleEnabled:NO error:&error]) PXLog(@"[WeaponX] GPS command failed: %@", error);
    } @finally { error = nil; }
}

// Get the current toggle state
- (BOOL)isSpoofingToggleEnabled {
    @synchronized(self) { return _spoofingToggleState; }
}

#pragma mark - Advanced Spoofing Methods

- (void)setTransportationMode:(TransportationMode)mode {
    @synchronized(self) {
        // Set the transportation mode using direct ivar access instead of property
        _transportationMode = mode;
        
        // Set appropriate movement parameters based on mode
        switch(mode) {
            case TransportationModeStationary:
                // Almost no movement, just tiny jitter
                _maxMovementSpeed = 0.2; // m/s (very slight drift)
                _jitterAmount = 1.0;     // Minimal jitter
                break;
                
            case TransportationModeWalking:
                // Walking pace with natural variations
                // Average human walking speed is about 1.4 m/s (5 km/h)
                // Use a narrower range with a more accurate center point
                _maxMovementSpeed = 1.4 + ((arc4random() % 60) / 100.0); // 1.4-2.0 m/s
                
                // Increase jitter for more realistic path wandering
                _jitterAmount = 4.5;     // More pronounced jitter - humans don't walk in straight lines
                break;
                
            case TransportationModeDriving:
                // Driving speed with appropriate smoothness
                _maxMovementSpeed = 13.0 + ((arc4random() % 700) / 100.0); // 13-20 m/s (47-72 km/h)
                _jitterAmount = 1.5;     // Less jitter - cars follow roads more precisely
                break;
        }
        
        PXLog(@"[WeaponX] Set transportation mode to %ld, speed: %.2f m/s, jitter: %.1f", 
              (long)mode, _maxMovementSpeed, _jitterAmount);
    }
}

- (void)setAccuracyValue:(double)accuracy {
    @synchronized(self) {
        // Clamp accuracy between 5-15 meters using direct ivar access
        _accuracyValue = MAX(5.0, MIN(15.0, accuracy));
        PXLog(@"[WeaponX] Set GPS accuracy to %.1f meters", _accuracyValue);
    }
}

- (void)setJitterEnabled:(BOOL)enabled {
    @synchronized(self) {
        _jitterEnabled = enabled;
        PXLog(@"[WeaponX] GPS position jitter %@", enabled ? @"enabled" : @"disabled");
    }
}

// Helper method to calculate bearing between two coordinates
- (double)calculateBearingFromCoordinate:(CLLocationCoordinate2D)fromCoord toCoordinate:(CLLocationCoordinate2D)toCoord {
    double lat1 = fromCoord.latitude * M_PI / 180.0;
    double lon1 = fromCoord.longitude * M_PI / 180.0;
    double lat2 = toCoord.latitude * M_PI / 180.0;
    double lon2 = toCoord.longitude * M_PI / 180.0;
    
    double dLon = lon2 - lon1;
    
    double y = sin(dLon) * cos(lat2);
    double x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon);
    double bearing = atan2(y, x);
    
    // Convert to degrees
    bearing = bearing * 180.0 / M_PI;
    
    // Normalize to 0-360
    bearing = fmod(bearing + 360.0, 360.0);
    
    return bearing;
}

- (CLLocation *)createRealisticSpoofedLocation:(CLLocationCoordinate2D)baseCoordinate {
    static CLLocationCoordinate2D lastCoord = {0,0};
    static NSDate *lastTime = nil;
    static double lastHeadingChange = 0;  // Track accumulated heading changes for more natural direction changes
    
    // Calculate realistic speed and course if we have previous data
    double speed = 0;
    double course = 0;
    NSDate *now = [NSDate date];
    
    if (lastTime != nil && CLLocationCoordinate2DIsValid(lastCoord)) {
        NSTimeInterval timeDiff = [now timeIntervalSinceDate:lastTime];
        
        // Calculate distance between points
        CLLocation *lastLocation = [[CLLocation alloc] initWithLatitude:lastCoord.latitude 
                                                              longitude:lastCoord.longitude];
        CLLocation *newLocation = [[CLLocation alloc] initWithLatitude:baseCoordinate.latitude 
                                                             longitude:baseCoordinate.longitude];
        CLLocationDistance distance = [newLocation distanceFromLocation:lastLocation];
        
        // Calculate speed (m/s)
        speed = (timeDiff > 0) ? distance / timeDiff : 0;
        
        // If speed is too high, cap it based on transportation mode
        if (speed > _maxMovementSpeed) {
            speed = _maxMovementSpeed;
        }
        
        // Calculate bearing/course
        course = [self calculateBearingFromCoordinate:lastCoord toCoordinate:baseCoordinate];
        
        // For walking mode, make direction changes more natural
        if (_transportationMode == TransportationModeWalking) {
            // Add small random direction variations for walking
            // Use a different pattern based on time to avoid unnatural zigzagging
            double timeFactor = fmod(timeDiff * 10.0, 6.28);  // 0 to 2π
            double dirChange = sin(timeFactor) * 5.0;  // Smooth variation pattern
            
            // Accumulate changes to create a more meandering path
            lastHeadingChange = lastHeadingChange * 0.8 + dirChange * 0.2;
            
            // Apply the accumulated heading change
            course += lastHeadingChange;
            
            // 5% chance of more significant direction change (like avoiding obstacle)
            if (arc4random() % 100 < 5) {
                course += ((arc4random() % 40) - 20);
            }
            
            // Normalize to 0-360
            course = fmod(course + 360.0, 360.0);
        }
    } else {
        // First time or invalid last coord, use a default speed based on transportation mode
        speed = _transportationMode == TransportationModeStationary ? 0 : 
                _transportationMode == TransportationModeWalking ? 1.4 : 15.0;
        
        // Random initial course
        course = arc4random() % 360;
        lastHeadingChange = 0;
    }
    
    // Store the reported values
    // Publish the pair under the same monitor used by snapshot construction.
    // Legacy trajectory history/configuration below remains a separate audit.
    @synchronized(self) {
        _lastReportedSpeed = speed;
        _lastReportedCourse = course;
    }
    
    // Add realistic jitter if enabled
    double jitterLat = 0.0;
    double jitterLon = 0.0;
    
    if (_jitterEnabled) {
        // Walking mode has more natural jitter variations
        if (_transportationMode == TransportationModeWalking) {
            // Use a truly random angle approach instead of sine waves for omnidirectional movement
            double jitterScale = _jitterAmount / 10000.0;
            double randomAngle = (arc4random_uniform(360) * M_PI) / 180.0; // Random angle in radians
            double jitterMagnitude = ((arc4random_uniform(30) + 10) * jitterScale * 20.0); // Random magnitude
            
            // Convert polar coordinates (angle + magnitude) to Cartesian (x,y)
            jitterLat = jitterMagnitude * cos(randomAngle);
            jitterLon = jitterMagnitude * sin(randomAngle);
            
            // Add some extra randomness to break any patterns
            jitterLat += ((arc4random() % 20) - 10) * jitterScale;
            jitterLon += ((arc4random() % 20) - 10) * jitterScale;
        } else {
            // Scale jitter based on jitterAmount setting - standard method for non-walking modes
            double jitterScale = _jitterAmount / 10000.0;
            
            // Use random angle for all modes to ensure omnidirectional movement
            double randomAngle = (arc4random_uniform(360) * M_PI) / 180.0;
            double jitterMagnitude = ((arc4random() % 40) + 5) * jitterScale;
            
            jitterLat = jitterMagnitude * cos(randomAngle);
            jitterLon = jitterMagnitude * sin(randomAngle);
        }
    }
    
    // Calculate accuracy based on user setting with slight variation
    double accuracy = _accuracyValue;
    
    // Walking mode has variable accuracy with occasional spikes
    if (_transportationMode == TransportationModeWalking) {
        // Add variations typical of phone GPS when walking (buildings, etc.)
        accuracy += ((arc4random() % 200) / 100.0) - 1.0;  // ±1.0m variation
        
        // Occasional GPS accuracy spikes (10% chance)
        if (arc4random() % 100 < 10) {
            accuracy *= 1.5; // 50% worse accuracy occasionally
        }
    } else {
        // Standard accuracy variation for other modes
        accuracy += ((arc4random() % 100) / 50.0) - 1.0; // ±1.0m variation
    }
    
    // Store values for next calculation
    lastCoord = baseCoordinate;
    lastTime = now;
    
    // Create location with all properties properly set
    return [[CLLocation alloc] initWithCoordinate:CLLocationCoordinate2DMake(
                                                baseCoordinate.latitude + jitterLat,
                                                baseCoordinate.longitude + jitterLon)
                                        altitude:arc4random() % 10 + 0.0
                              horizontalAccuracy:accuracy
                                verticalAccuracy:accuracy * 1.5
                                          course:course
                                           speed:speed
                                       timestamp:now];
}

// Calculate points for simple linear movement between two coordinates
- (NSArray<CLLocation *> *)calculateSimpleMovement:(CLLocationCoordinate2D)start 
                                               end:(CLLocationCoordinate2D)end
                                  speedMetersPerSecond:(double)speed {
    NSMutableArray *points = [NSMutableArray array];
    
    // Calculate distance
    CLLocation *startLoc = [[CLLocation alloc] initWithLatitude:start.latitude longitude:start.longitude];
    CLLocation *endLoc = [[CLLocation alloc] initWithLatitude:end.latitude longitude:end.longitude];
    CLLocationDistance distance = [endLoc distanceFromLocation:startLoc];
    
    // Calculate number of points based on speed and update frequency
    double updateFrequencySeconds = 1.0; // Update every second
    int numberOfPoints = MAX(2, ceil(distance / (speed * updateFrequencySeconds)));
    
    // For walking mode, add more points to create more natural path
    BOOL isWalking = (_transportationMode == TransportationModeWalking);
    if (isWalking && numberOfPoints > 3) {
        // Add more intermediate points for walking
        numberOfPoints = numberOfPoints * 1.5;
    }
    
    // Generate intermediate points
    double lastCourse = -1;  // Track last course for more natural changes
    double lastSpeed = speed;
    
    for (int i = 0; i < numberOfPoints; i++) {
        double fraction = (double)i / (numberOfPoints - 1);
        
        // Base position - linear interpolation between points
        double lat = start.latitude + fraction * (end.latitude - start.latitude);
        double lon = start.longitude + fraction * (end.longitude - start.longitude);
        
        // Add natural variation based on transportation mode
        if (i > 0 && i < numberOfPoints - 1) {  // Don't modify start and end points
            double variationFactor;
            
            if (_transportationMode == TransportationModeWalking) {
                // Walking has more natural meandering
                variationFactor = 0.00003; // ±0.003 degrees - significantly higher variation
                
                // Create a more organic path with higher deflection around the midpoint
                double deflectionFactor = sin(fraction * M_PI); // Peak at the middle of the path
                lat += ((arc4random() % 200) - 100) / 10000.0 * deflectionFactor; 
                lon += ((arc4random() % 200) - 100) / 10000.0 * deflectionFactor;
                
                // Add occasional slight pause or direction change (10% chance)
                if (arc4random() % 100 < 10) {
                    // More dramatic direction change
                    lat += ((arc4random() % 100) - 50) / 20000.0;
                    lon += ((arc4random() % 100) - 50) / 20000.0;
                }
            } else if (_transportationMode == TransportationModeDriving) {
                // Driving follows more direct path with slight variations (like a road)
                variationFactor = 0.000015; // ±0.0015 degrees
            } else {
                // Stationary mode has less variation
                variationFactor = 0.000008; // ±0.0008 degrees
            }
            
            // Apply base variation for all modes
            lat += ((arc4random() % 20) - 10) * variationFactor;
            lon += ((arc4random() % 20) - 10) * variationFactor;
        }
        
        // Vary the speed for more realism
        double currentSpeed = speed;
        if (i > 0 && i < numberOfPoints - 1) {
            if (_transportationMode == TransportationModeWalking) {
                // Walking speed naturally varies by about ±20%
                double variation = ((arc4random() % 40) - 20) / 100.0;
                currentSpeed = speed * (1.0 + variation);
                
                // Occasionally slow down significantly (5% chance)
                if (arc4random() % 100 < 5) {
                    currentSpeed *= 0.7; // 70% of normal speed
                }
            } else if (_transportationMode == TransportationModeDriving) {
                // Driving speed varies less on straightaways, more on turns
                double variation = ((arc4random() % 20) - 10) / 100.0;
                currentSpeed = speed * (1.0 + variation);
            }
            
            // Smooth speed changes - don't change drastically from last speed
            if (lastSpeed > 0) {
                currentSpeed = lastSpeed * 0.7 + currentSpeed * 0.3;
            }
            lastSpeed = currentSpeed;
        }
        
        // Create the location with realistic properties
        CLLocationCoordinate2D coordinate = CLLocationCoordinate2DMake(lat, lon);
        
        // Calculate bearing/course more naturally
        double course;
        if (i == 0) {
            // Initial course is direct bearing to next point
            course = [self calculateBearingFromCoordinate:start toCoordinate:end];
        } else if (i == numberOfPoints - 1) {
            // Final point keeps the approach course
            course = lastCourse >= 0 ? lastCourse : [self calculateBearingFromCoordinate:start toCoordinate:end];
        } else {
            // Intermediate points - calculate course to next interpolated point
            double nextFraction = (double)(i+1) / (numberOfPoints - 1);
            double nextLat = start.latitude + nextFraction * (end.latitude - start.latitude);
            double nextLon = start.longitude + nextFraction * (end.longitude - start.longitude);
            
            course = [self calculateBearingFromCoordinate:coordinate 
                                           toCoordinate:CLLocationCoordinate2DMake(nextLat, nextLon)];
            
            // Make direction changes more gradual for walking
            if (lastCourse >= 0 && _transportationMode == TransportationModeWalking) {
                // Blend current course with previous course for smoother transitions
                // The closer to the endpoint, the more we align with the target direction
                double blendFactor = 0.3; // How much of previous course to keep
                course = lastCourse * blendFactor + course * (1.0 - blendFactor);
                
                // Add small random course variations for walking (human walking isn't perfectly straight)
                course += ((arc4random() % 20) - 10);
                // Normalize to 0-360
                course = fmod(course + 360.0, 360.0);
            }
        }
        lastCourse = course;
        
        // Create the location with our parameters
        CLLocation *location = [[CLLocation alloc] initWithCoordinate:coordinate
                                                         altitude:arc4random() % 10 + 0.0
                                               horizontalAccuracy:_accuracyValue
                                                 verticalAccuracy:_accuracyValue * 1.5
                                                           course:course
                                                            speed:currentSpeed
                                                        timestamp:[NSDate dateWithTimeIntervalSinceNow:i * updateFrequencySeconds]];
        
        [points addObject:location];
    }
    
    PXLog(@"[WeaponX] Calculated movement path with %lu points over %.1f meters at %.1f m/s (%@)", 
          (unsigned long)points.count, distance, speed, 
          _transportationMode == TransportationModeWalking ? @"walking" : 
          _transportationMode == TransportationModeDriving ? @"driving" : @"stationary");
    
    return points;
}

// Adjust location updates based on transportation mode
- (void)applyTransportationMode:(TransportationMode)mode toLocation:(CLLocation *)location {
    @synchronized(self) {
        // Set appropriate movement parameters based on mode
        switch(mode) {
            case TransportationModeStationary:
                // Almost no movement, just tiny jitter
                _maxMovementSpeed = 0.2; // m/s (very slight drift)
                _jitterAmount = 1.0;     // Minimal jitter
                break;
            case TransportationModeWalking:
                // Walking pace with natural variations
                _maxMovementSpeed = 1.2 + ((arc4random() % 80) / 100.0); // 1.2-2.0 m/s
                _jitterAmount = 3.0;     // Moderate jitter
                break;
            case TransportationModeDriving:
                // Driving speed with appropriate smoothness
                _maxMovementSpeed = 13.0 + ((arc4random() % 700) / 100.0); // 13-20 m/s (47-72 km/h)
                _jitterAmount = 1.5;     // Less jitter
                break;
        }
        return;
    }
}

- (void)startMovementAlongPath:(NSArray *)waypoints
                     withSpeed:(double)metersPerSecond
                    completion:(void(^)(BOOL completed))completion {
    [self startMovementAlongPath:waypoints withSpeed:metersPerSecond startIndex:0 completion:completion];
}

// Overloaded method to start from a specific index
- (void)startMovementAlongPath:(NSArray *)waypoints
                     withSpeed:(double)metersPerSecond
                    startIndex:(NSInteger)startIndex
                    completion:(void(^)(BOOL completed))completion {
    @synchronized(self) {
        if (!waypoints || waypoints.count < 2) {
            PXLog(@"[WeaponX] Cannot start movement: Invalid waypoints array (need at least 2 points)");
            if (completion) {
                completion(NO);
            }
            return;
        }
        if (self.isMovingAlongPath) {
            [self stopMovementAlongPath];
        }
        self.currentPath = waypoints;
        self.pathCompletionHandler = completion;
        self.pathSpeed = metersPerSecond;
        self.isMovingAlongPath = YES;
        // Generate detailed path by connecting all waypoints with intermediate points
        NSMutableArray<CLLocation *> *allPathLocations = [NSMutableArray array];
        for (NSUInteger i = 0; i < waypoints.count - 1; i++) {
            id startObj = [waypoints objectAtIndex:i];
            id endObj = [waypoints objectAtIndex:i+1];
            CLLocationCoordinate2D start = CLLocationCoordinate2DMake(0, 0);
            CLLocationCoordinate2D end = CLLocationCoordinate2DMake(0, 0);
            // Extract coordinates from start
            if ([startObj isKindOfClass:[CLLocation class]]) {
                start = PXLocationOriginalCoordinate((CLLocation *)startObj);
            } else if ([startObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *dict = (NSDictionary *)startObj;
                start.latitude = [dict[@"latitude"] doubleValue];
                start.longitude = [dict[@"longitude"] doubleValue];
            } else if ([startObj isKindOfClass:[NSValue class]]) {
                CGPoint point;
                [(NSValue *)startObj getValue:&point];
                start.latitude = point.x;
                start.longitude = point.y;
            }

            // Extract coordinates from the end waypoint object
            if ([endObj isKindOfClass:[CLLocation class]]) {
                // CLLocation object
                end = PXLocationOriginalCoordinate((CLLocation *)endObj);
            } else if ([endObj isKindOfClass:[NSDictionary class]]) {
                // Dictionary with latitude/longitude keys
                NSDictionary *dict = (NSDictionary *)endObj;
                end.latitude = [dict[@"latitude"] doubleValue];
                end.longitude = [dict[@"longitude"] doubleValue];
            } else if ([endObj isKindOfClass:[NSValue class]]) {
                // NSValue containing CGPoint
                CGPoint point;
                [(NSValue *)endObj getValue:&point];
                end.latitude = point.x;
                end.longitude = point.y;
            }
            
            // Validate coordinates before using them
            if (!CLLocationCoordinate2DIsValid(start) || !CLLocationCoordinate2DIsValid(end)) {
                PXLog(@"[WeaponX] Invalid coordinates in waypoints: start=(%.6f, %.6f), end=(%.6f, %.6f)",
                     start.latitude, start.longitude, end.latitude, end.longitude);
                
                if (completion) {
                    completion(NO);
                }
                [self stopMovementAlongPath];
                return;
            }
            
            // Calculate points for this segment
            NSArray<CLLocation *> *segmentLocations = [self calculateSimpleMovement:start 
                                                                              end:end
                                                             speedMetersPerSecond:metersPerSecond];
            
            // Add all points except the last one (which will be the start of the next segment)
            if (i < waypoints.count - 2) {
                [allPathLocations addObjectsFromArray:[segmentLocations subarrayWithRange:NSMakeRange(0, segmentLocations.count - 1)]];
            } else {
                // For the last segment, include the final point
                [allPathLocations addObjectsFromArray:segmentLocations];
            }
        }
        
        self.pathLocations = allPathLocations;
        
        PXLog(@"[WeaponX] Starting movement along path with %lu waypoints and %lu total locations at %.1f m/s", 
              (unsigned long)waypoints.count, (unsigned long)allPathLocations.count, metersPerSecond);
        
        // Start the movement timer (update every second)
        self.pathMovementTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 
                                                                 target:self 
                                                               selector:@selector(updatePathMovement) 
                                                               userInfo:nil 
                                                                repeats:YES];
        
        // Ensure GPS spoofing is enabled
        if (!self.spoofingEnabled) {
            // Use the first waypoint as the initial location
            id firstObj = [waypoints firstObject];
            CLLocationCoordinate2D firstPoint = CLLocationCoordinate2DMake(0, 0);

            // Extract coordinates from the first waypoint
            if ([firstObj isKindOfClass:[CLLocation class]]) {
                firstPoint = PXLocationOriginalCoordinate((CLLocation *)firstObj);
            } else if ([firstObj isKindOfClass:[NSDictionary class]]) {
                NSDictionary *dict = (NSDictionary *)firstObj;
                firstPoint.latitude = [dict[@"latitude"] doubleValue];
                firstPoint.longitude = [dict[@"longitude"] doubleValue];
            } else if ([firstObj isKindOfClass:[NSValue class]]) {
                CGPoint point;
                [(NSValue *)firstObj getValue:&point];
                firstPoint.latitude = point.x;
                firstPoint.longitude = point.y;
            }
            
            if (CLLocationCoordinate2DIsValid(firstPoint)) {
                [self enableSpoofingWithLatitude:firstPoint.latitude longitude:firstPoint.longitude];
            }
        }
    }
}

- (void)updatePathMovement {
    @synchronized(self) {
        if (!_isMovingAlongPath || !self.pathLocations || _currentPathIndex >= self.pathLocations.count) {
            [self stopMovementAlongPath];
            return;
        }
        
        // Get the current location in the path
        CLLocation *currentLoc = [self.pathLocations objectAtIndex:_currentPathIndex];
        
        // Update spoofed coordinates
        CLLocationCoordinate2D currentCoordinate = PXLocationOriginalCoordinate(currentLoc);
        _latitude = currentCoordinate.latitude;
        _longitude = currentCoordinate.longitude;
        self.locationSpoofSnapshot = nil;
        
        // Store reported speed and course
        _lastReportedSpeed = PXLocationOriginalSpeed(currentLoc);
        _lastReportedCourse = PXLocationOriginalCourse(currentLoc);
        
        // Notify about location update
        [[NSNotificationCenter defaultCenter] postNotificationName:@"com.weaponx.locationUpdated" 
                                                            object:nil 
                                                          userInfo:@{
                                                              @"latitude": @(_latitude),
                                                              @"longitude": @(_longitude),
                                                              @"speed": @(currentLoc.speed),
                                                              @"course": @(currentLoc.course)
                                                          }];
        
        // Move to next location
        _currentPathIndex++;
        // Persist currentPathIndex after increment
        [self persistCurrentPathIndexToDefaults];
        
        // Check if we've reached the end of the path
        if (_currentPathIndex >= self.pathLocations.count) {
            PXLog(@"[WeaponX] Reached end of movement path");
            [self stopMovementAlongPath];
            
            if (self.pathCompletionHandler) {
                self.pathCompletionHandler(YES);
            }
        }
    }
}

// Helper to persist currentPathIndex
- (void)persistCurrentPathIndexToDefaults {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setInteger:self.currentPathIndex forKey:@"com.weaponx.pathCurrentIndex"];
    [defaults synchronize];
}

- (void)stopMovementAlongPath {
    @synchronized(self) {
        if (self.pathMovementTimer) {
            [self.pathMovementTimer invalidate];
            self.pathMovementTimer = nil;
        }
        
        self.isMovingAlongPath = NO;
        // Do NOT clear currentPath or currentPathIndex here; let controller handle clearing if needed
        self.pathLocations = nil;
        
        // Don't call completion handler when manually stopped
        self.pathCompletionHandler = nil;
        
        PXLog(@"[WeaponX] Stopped movement along path");
    }
}

- (BOOL)isCurrentlyMoving {
    return self.isMovingAlongPath;
}

- (double)estimatedTimeToCompleteCurrentPath {
    @synchronized(self) {
        if (!self.isMovingAlongPath || !self.pathLocations || self.currentPathIndex >= self.pathLocations.count) {
            return 0.0;
        }
        
        // Calculate remaining locations
        NSInteger remainingLocations = self.pathLocations.count - self.currentPathIndex;
        
        // Each location represents approximately 1 second at configured speed
        return (double)remainingLocations;
    }
}

@end
