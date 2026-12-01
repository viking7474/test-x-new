#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "TLinkIOSLogging.h"
#import "IdentifierManager.h"
#import "UserDefaultsUUIDManager.h"
// #import <ellekit/ellekit.h> // Removed for rootful - using Substrate

#import "PXScope.h"
#import "PXPaths.h"
#import "PXRuntimeSnapshot.h"
#import "PXDeviceProfileSchema.h"
#import "PXP1AFilters.h"

// Function declarations
static NSString *getSpoofedUserDefaultsUUID(void);
static BOOL isUUIDKey(NSString *key);
static id processDictionaryValues(id object, NSString *spoofedUUID);

// Recursion guard to prevent infinite loops when getSpoofedUserDefaultsUUID accesses NSUserDefaults
static __thread BOOL isInsideHook = NO;

// Callback function for notifications that clear the cache
static void clearCacheCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    PXInvalidateScopeDecisionCache();
}

// Helper function to check if we should spoof for this bundle ID (with caching)
static BOOL shouldSpoofForBundle(NSString *bundleID) {
    PX_RUNTIME_READ_OPERATION;
    if (!bundleID) return NO;
    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!PXProcessIsAllowedForSpoofing(bundleID, proc, PXScopeOptionAllowSafariAuthStack)) return NO;
    if (!NSClassFromString(@"IdentifierManager")) return NO;
    IdentifierManager *manager = [NSClassFromString(@"IdentifierManager") sharedManager];
    if (![manager isIdentifierEnabled:@"UserDefaultsUUID"]) return NO;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    return getSpoofedUserDefaultsUUID().length > 0;
#else
    return YES;
#endif
}

// Add function to get spoofed UserDefaults UUID from manager
static NSString *getSpoofedUserDefaultsUUID(void) {
    PX_RUNTIME_READ_OPERATION;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    PXRuntimeReadSnapshot *runtimeView = PXCaptureRuntimeSnapshot();
    NSDictionary *runtimeIDs = runtimeView.deviceIDs;
    NSString *runtimeUUID = PXProfileString(runtimeIDs[@"UserDefaultsUUID"]);
    if (!runtimeUUID.length) {
        NSDictionary *runtimeArtifact = [runtimeView profileArtifact:@"userDefaultsUUID"];
        runtimeUUID = PXProfileString(runtimeArtifact[@"value"]);
    }
    if (runtimeUUID.length) return runtimeUUID;
    return nil;
#endif
    // Rootful / manager fallback: use the historical manager-backed storage.
    UserDefaultsUUIDManager *manager = [UserDefaultsUUIDManager sharedManager];
    NSString *uuid = [manager currentUserDefaultsUUID];
    
    if (uuid && uuid.length > 0) {
        return uuid;
    }
    
    // If UserDefaultsUUIDManager failed, read directly from the active profile.
    NSString *identityDir = PXActiveProfileIdentityPath();
    NSString *deviceIdsPath = PXActiveProfileDeviceIDsPath();
    NSDictionary *deviceIds = deviceIdsPath.length
        ? [NSDictionary dictionaryWithContentsOfFile:deviceIdsPath]
        : nil;
    NSString *profileUUID = PXProfileString(deviceIds[@"UserDefaultsUUID"]);
    if (profileUUID.length) return profileUUID;

    if (identityDir.length) {
        NSDictionary *userDefaultsInfo = [NSDictionary dictionaryWithContentsOfFile:
            [identityDir stringByAppendingPathComponent:@"userdefaults_uuid.plist"]];
        profileUUID = PXProfileString(userDefaultsInfo[@"value"]);
        if (profileUUID.length) return profileUUID;
    }

    // If all else fails, use a persistent fallback UUID
    NSString *fallbackUUIDPath = [PXWeaponXBasePath() stringByAppendingPathComponent:@"fallback_userdefaults_uuid.plist"];
    NSMutableDictionary *fallbackDict = [NSMutableDictionary dictionaryWithContentsOfFile:fallbackUUIDPath];
    
    if (!fallbackDict) {
        fallbackDict = [NSMutableDictionary dictionary];
    }
    
    NSString *fallbackUUID = fallbackDict[@"UserDefaultsUUID"];
    if (!fallbackUUID) {
        // Generate new UUID only if we don't have one saved
        fallbackUUID = [[NSUUID UUID] UUIDString];
        fallbackDict[@"UserDefaultsUUID"] = fallbackUUID;
        [fallbackDict writeToFile:fallbackUUIDPath atomically:YES];
        PXLog(@"[WeaponX] 🔍 Generated and saved persistent fallback UUID: %@", fallbackUUID);
    } else {
        PXLog(@"[WeaponX] 🔍 Using existing fallback UUID: %@", fallbackUUID);
    }
    
    return fallbackUUID;
}

// Per-read traversal: preserve the historical nested lowercase regex policy.
// An active-path identity set rejects cycles without rejecting shared DAG nodes.
static id PXProcessDefaultsCollection(id object, NSString *spoofedUUID, NSHashTable *active, NSUInteger depth) {
    NSMutableDictionary *dictionary = nil;
    NSMutableArray *array = nil;
    NSEnumerator *enumerator = nil;
    id value = nil, replacement = nil, key = nil, item = nil;
    BOOL entered = NO;
    @try {
        BOOL isDictionary = [object isKindOfClass:[NSDictionary class]];
        if (!isDictionary && ![object isKindOfClass:[NSArray class]]) return object;
        if (depth >= 128 || [active containsObject:object]) return nil;
        [active addObject:object];entered = YES;
        if (isDictionary) {
            dictionary = [NSMutableDictionary dictionaryWithCapacity:[object count]];
            enumerator = [object keyEnumerator];
            while ((key = [enumerator nextObject])) {
                value = [object objectForKey:key];
                if ([key isKindOfClass:[NSString class]] && isUUIDKey(key) && [value isKindOfClass:[NSString class]] &&
                    ([value rangeOfString:@"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" options:NSRegularExpressionSearch].location != NSNotFound ||
                     ([value length] > 8 && [value rangeOfString:@"^[0-9a-f]+$" options:NSRegularExpressionSearch].location != NSNotFound))) {
                    replacement = spoofedUUID;
                } else {
                    replacement = PXProcessDefaultsCollection(value, spoofedUUID, active, depth + 1);
                    if (!replacement) return nil;
                }
                dictionary[key] = replacement;
                value = nil;replacement = nil;
            }
            return [object isKindOfClass:[NSMutableDictionary class]] ? dictionary : [dictionary copy];
        }
        array = [NSMutableArray arrayWithCapacity:[object count]];
        enumerator = [object objectEnumerator];
        while ((item = [enumerator nextObject])) {
            replacement = PXProcessDefaultsCollection(item, spoofedUUID, active, depth + 1);
            if (!replacement) return nil;
            [array addObject:replacement];replacement = nil;
        }
        return [object isKindOfClass:[NSMutableArray class]] ? array : [array copy];
    } @finally {
        @try { if (entered) [active removeObject:object]; }
        @finally { object=nil;spoofedUUID=nil;active=nil;dictionary=nil;array=nil;enumerator=nil;value=nil;replacement=nil;key=nil;item=nil; }
    }
}

static id processDictionaryValues(id object, NSString *spoofedUUID) {
    NSHashTable *active = nil;
    id result = nil;
    @try {
        if (!spoofedUUID.length) return object;
        active = [NSHashTable hashTableWithOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality];
        result = PXProcessDefaultsCollection(object, spoofedUUID, active, 0);
        return result ?: object; // No partial projections on a cycle or excessive depth.
    } @finally { object=nil;spoofedUUID=nil;active=nil;result=nil; }
}

static BOOL looksLikeUUIDString(NSString *str) {
    @try { return PXUserDefaultsLooksLikeUUIDString(str); } @finally { str=nil; }
}
static BOOL isUUIDKey(NSString *key) {
    @try { return PXUserDefaultsIsUUIDKey(key); } @finally { key=nil; }
}

// Called only with the whole native/policy operation guarded by the adapter.
// Modes: object, string, dictionary, array, data. Native results are never retried.
static id PXProjectDefaultsValue(id original, NSString *key, NSUInteger mode) {
    NSString *bundleID = nil, *spoofedUUID = nil;
    NSUUID *uuid = nil;
    id result = nil;
    @try {
        if (!original || !isUUIDKey(key)) return original;
        BOOL string = [original isKindOfClass:[NSString class]];
        BOOL dictionary = [original isKindOfClass:[NSDictionary class]];
        BOOL array = [original isKindOfClass:[NSArray class]];
        BOOL data = [original isKindOfClass:[NSData class]];
        BOOL uuidObject = [original isKindOfClass:[NSUUID class]];
        if (mode == 1 && !string) return original;
        if (mode == 2 && !dictionary) return original;
        if (mode == 3 && !array) return original;
        if (mode == 4 && !data) return original;
        if (string && !looksLikeUUIDString(original)) return original;
        if (data && [original length] != 16) return original;
        if (!string && !dictionary && !array && !data && !uuidObject) return original;
        if ((mode == 2 || mode == 3) && [original count] == 0) return original;
        bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (!shouldSpoofForBundle(bundleID)) return original;
        spoofedUUID = getSpoofedUserDefaultsUUID();
        spoofedUUID = [spoofedUUID copy];
        if (!spoofedUUID.length) return original;
        if (string) return spoofedUUID;
        if (dictionary || array) {
            result = processDictionaryValues(original, spoofedUUID);
            return result;
        }
        uuid = [[NSUUID alloc] initWithUUIDString:spoofedUUID];
        if (!uuid) return original;
        if (uuidObject) return uuid;
        uuid_t bytes;
        [uuid getUUIDBytes:bytes];
        result = [NSData dataWithBytes:bytes length:sizeof(bytes)];
        return result;
    } @catch (__unused NSException *exception) {
        return original;
    } @finally { original=nil;key=nil;bundleID=nil;spoofedUUID=nil;uuid=nil;result=nil; }
}

#pragma mark - NSUserDefaults Hooks

%group UserDefaultsHooks
%hook NSUserDefaults

- (id)objectForKey:(NSString *)defaultName {
    PX_RUNTIME_READ_OPERATION;
    __attribute__((objc_precise_lifetime)) id receiver = self;
    id original = nil;
    BOOL previous = isInsideHook;
    @try {
        if (previous || PXScopeIsReadingSecuritySettings()) return %orig;
        isInsideHook = YES;
        original = %orig;
        return PXProjectDefaultsValue(original, defaultName, 0);
    } @finally { isInsideHook = previous;receiver=nil;original=nil;defaultName=nil; }
}

- (NSString *)stringForKey:(NSString *)defaultName {
    PX_RUNTIME_READ_OPERATION;
    __attribute__((objc_precise_lifetime)) id receiver = self;
    id original = nil;
    BOOL previous = isInsideHook;
    @try {
        if (previous || PXScopeIsReadingSecuritySettings()) return %orig;
        isInsideHook = YES;
        original = %orig;
        return PXProjectDefaultsValue(original, defaultName, 1);
    } @finally { isInsideHook = previous;receiver=nil;original=nil;defaultName=nil; }
}

- (NSDictionary *)dictionaryForKey:(NSString *)defaultName {
    PX_RUNTIME_READ_OPERATION;
    __attribute__((objc_precise_lifetime)) id receiver = self;
    id original = nil;
    BOOL previous = isInsideHook;
    @try {
        if (previous || PXScopeIsReadingSecuritySettings()) return %orig;
        isInsideHook = YES;
        original = %orig;
        return PXProjectDefaultsValue(original, defaultName, 2);
    } @finally { isInsideHook = previous;receiver=nil;original=nil;defaultName=nil; }
}

- (NSArray *)arrayForKey:(NSString *)defaultName {
    PX_RUNTIME_READ_OPERATION;
    __attribute__((objc_precise_lifetime)) id receiver = self;
    id original = nil;
    BOOL previous = isInsideHook;
    @try {
        if (previous || PXScopeIsReadingSecuritySettings()) return %orig;
        isInsideHook = YES;
        original = %orig;
        return PXProjectDefaultsValue(original, defaultName, 3);
    } @finally { isInsideHook = previous;receiver=nil;original=nil;defaultName=nil; }
}

- (NSData *)dataForKey:(NSString *)defaultName {
    PX_RUNTIME_READ_OPERATION;
    __attribute__((objc_precise_lifetime)) id receiver = self;
    id original = nil;
    BOOL previous = isInsideHook;
    @try {
        if (previous || PXScopeIsReadingSecuritySettings()) return %orig;
        isInsideHook = YES;
        original = %orig;
        return PXProjectDefaultsValue(original, defaultName, 4);
    } @finally { isInsideHook = previous;receiver=nil;original=nil;defaultName=nil; }
}

- (id)valueForKey:(NSString *)key {
    PX_RUNTIME_READ_OPERATION;
    __attribute__((objc_precise_lifetime)) id receiver = self;
    id result = nil;
    BOOL route = NO, previous = isInsideHook;
    @try {
        if (!previous && !PXScopeIsReadingSecuritySettings()) {
            isInsideHook = YES;
            @try { route = isUUIDKey(key); }
            @catch (__unused NSException *exception) { route = NO; }
            @finally { isInsideHook = previous; }
        }
        if (route) {
            result = [receiver objectForKey:key];
            if (result) return result;
        }
        isInsideHook = YES;
        return %orig;
    } @finally { isInsideHook = previous;receiver=nil;key=nil;result=nil; }
}

- (id)objectForKeyedSubscript:(NSString *)key {
    PX_RUNTIME_READ_OPERATION;
    __attribute__((objc_precise_lifetime)) id receiver = self;
    id result = nil;
    BOOL route = NO, previous = isInsideHook;
    @try {
        if (!previous && !PXScopeIsReadingSecuritySettings()) {
            isInsideHook = YES;
            @try { route = isUUIDKey(key); }
            @catch (__unused NSException *exception) { route = NO; }
            @finally { isInsideHook = previous; }
        }
        if (route) {
            result = [receiver objectForKey:key];
            return result;
        }
        isInsideHook = YES;
        return %orig;
    } @finally { isInsideHook = previous;receiver=nil;key=nil;result=nil; }
}

%end
%end // %group UserDefaultsHooks

#pragma mark - Constructor

%ctor {
    @autoreleasepool {
        if (!PXBootstrapAllows(PXHookCapabilityNative)) return;
        // Skip for system processes
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (PXIsWebKitHelperProcess(bundleID, proc)) {
            return;
        }
        if (!bundleID || !PXProcessIsAllowedForSpoofing(bundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
            return;
        }
        
        // Register for settings change notifications
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            clearCacheCallback,
            CFSTR("com.hydra.tlinkios.settings.changed"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        
        // Register for profile change notifications
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            clearCacheCallback,
            CFSTR("com.hydra.tlinkios.profileChanged"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        
        // Additional notification for profile switching
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            clearCacheCallback,
            CFSTR("com.hydra.tlinkios.profileSwitched"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            clearCacheCallback,
            CFSTR("com.hydra.tlinkios.scopedAppsChanged"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );

        // Activate NSUserDefaults hooks only after scope check
        %init(UserDefaultsHooks);
        
        PXLog(@"[WeaponX] 🔍 UserDefaults hooks initialized for %@", bundleID);
    }
}
