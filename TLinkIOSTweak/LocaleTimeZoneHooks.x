// LocaleTimeZoneHooks.x
// Canonical locale + timezone projection for Target Region / Time Spoof modes.

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <time.h>
#import <locale.h>
#import <stdlib.h>
#import <os/lock.h>

#import "TLinkIOSLogging.h"
#import "PXScope.h"
#import "PXLocaleRuntimeProjection.h"

static NSString *const kSecuritySettingsPath_LTZ = @"/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist";
static char kPXLocaleTimeZoneControllerStateKey;
static os_unfair_lock gLTZProcessTimeZoneLock = OS_UNFAIR_LOCK_INIT;
static __thread BOOL gLTZInsideCLibTimeHook = NO;
static __thread BOOL gLTZProjecting = NO;

static BOOL LTZShouldApply(void) {
    NSString *bundleID = nil, *processName = nil;
    @try {
        bundleID = NSBundle.mainBundle.bundleIdentifier;
        processName = NSProcessInfo.processInfo.processName;
        BOOL bundleScoped = PXBundleIsEnabledInScope(bundleID);
        PXScopeOptions options = bundleScoped ? PXScopeOptionNone : PXScopeOptionAllowSafariAuthStack;
        return PXProcessIsAllowedForSpoofing(bundleID, processName, options);
    } @finally { bundleID = nil; processName = nil; }
}

static NSDictionary *LTZSecuritySettings(void) {
    NSDictionary *settings = nil;
    @try {
        settings = [NSDictionary dictionaryWithContentsOfFile:kSecuritySettingsPath_LTZ];
        return [settings isKindOfClass:[NSDictionary class]] ? settings : @{};
    } @finally { settings = nil; }
}

static BOOL LTZTargetRegionEnabled(NSDictionary *settings) {
    id value = nil;
    @try {
        value = settings[@"targetRegionFollowsIPEnabled"];
        return ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) && [value boolValue];
    } @finally { settings = nil; value = nil; }
}

static NSInteger LTZTimeSpoofingMode(NSDictionary *settings) {
    id value = nil;
    @try {
        value = settings[@"timeSpoofingMode"];
        if (![value isKindOfClass:NSNumber.class] && ![value isKindOfClass:NSString.class]) return 0;
        NSInteger mode = [value integerValue];
        return (mode >= 0 && mode <= 2) ? mode : 0;
    } @finally { settings = nil; value = nil; }
}

static NSString *LTZPinnedLocaleIdentifier(NSDictionary *settings) {
    id value = nil;
    @try {
        value = settings[@"targetRegionPinnedLocaleIdentifier"];
        return [value isKindOfClass:[NSString class]] && [value length] ? value : nil;
    } @finally { settings = nil; value = nil; }
}

static NSArray<NSString *> *LTZPinnedPreferredLanguages(NSDictionary *settings) {
    id value = nil, language = nil;
    @try {
        value = settings[@"targetRegionPinnedPreferredLanguages"];
        if (![value isKindOfClass:[NSArray class]] || ![value count]) return nil;
        for (NSUInteger i = 0; i < [value count]; i++) {
            language = value[i];
            if (![language isKindOfClass:NSString.class] || ![language length]) return nil;
        }
        return value;
    } @finally { settings = nil; value = nil; language = nil; }
}

static NSString *LTZEffectiveTimeZoneName(NSDictionary *settings) {
    id value = nil;
    @try {
        NSInteger mode = LTZTimeSpoofingMode(settings);
        if (mode == 1) {
            value = settings[@"timeSpoofIPAddressTimeZoneName"];
            if (![value isKindOfClass:[NSString class]] || ![value length]) {
                value = settings[@"targetRegionPinnedTimeZoneName"];
            }
        } else if (mode == 2) {
            value = settings[@"timeSpoofLocationTimeZoneName"];
        } else {
            return nil;
        }
        if (![value isKindOfClass:[NSString class]] || ![value length]) return nil;
        return [NSTimeZone timeZoneWithName:value] ? value : nil;
    } @finally { settings = nil; value = nil; }
}

typedef NS_ENUM(NSUInteger, LTZProjectionKind) {
    LTZProjectionLocale, LTZProjectionLanguages, LTZProjectionLocalizations,
    LTZProjectionTimeZone, LTZProjectionLocaleIdentifier, LTZProjectionTimeZoneName
};

// One live dictionary per projection, with no cross-call cache or authority
// change. Guard preparation (including scope/factories), never the native call.
static id LTZProject(LTZProjectionKind kind, NSArray *original) {
    BOOL previous = gLTZProjecting;
    NSDictionary *settings = nil;
    NSString *identifier = nil, *name = nil;
    NSArray *languages = nil;
    @try {
        if (previous) return nil;
        gLTZProjecting = YES;
        if (!LTZShouldApply()) return nil;
        settings = LTZSecuritySettings();
        if (kind == LTZProjectionTimeZone || kind == LTZProjectionTimeZoneName) {
            name = LTZEffectiveTimeZoneName(settings);
            if (kind == LTZProjectionTimeZoneName) return name;
            return name.length ? [NSTimeZone timeZoneWithName:name] : nil;
        }
        if (!LTZTargetRegionEnabled(settings)) return nil;
        if (kind == LTZProjectionLanguages) return LTZPinnedPreferredLanguages(settings);
        identifier = LTZPinnedLocaleIdentifier(settings);
        if (kind == LTZProjectionLocaleIdentifier) return identifier;
        if (kind == LTZProjectionLocale) return identifier.length ? [NSLocale localeWithLocaleIdentifier:identifier] : nil;
        if (kind == LTZProjectionLocalizations) {
            languages = LTZPinnedPreferredLanguages(settings);
            return PXPreferredLocalizationsProjection(original, languages, identifier, YES);
        }
        return nil;
    } @catch (__unused NSException *exception) {
        return nil;
    } @finally {
        settings = nil; identifier = nil; name = nil; languages = nil; original = nil;
        gLTZProjecting = previous;
    }
}

// Return a Create/Copy-owned result or NULL; callers invoke the original only
// on fallback. CF factory failure must not invent a successful NULL result.
static CFTypeRef LTZCopyCFProjection(LTZProjectionKind kind) {
    BOOL previous = gLTZProjecting;
    NSDictionary *settings = nil;
    NSString *identifier = nil, *name = nil;
    NSArray *languages = nil, *ownedLanguages = nil;
    CFTypeRef result = NULL;
    @try {
        if (previous) return NULL;
        gLTZProjecting = YES;
        if (!LTZShouldApply()) return NULL;
        settings = LTZSecuritySettings();
        if (kind == LTZProjectionTimeZone) {
            name = LTZEffectiveTimeZoneName(settings);
            if (name.length) result = CFTimeZoneCreateWithName(kCFAllocatorDefault, (__bridge CFStringRef)name, true);
        } else if (LTZTargetRegionEnabled(settings)) {
            if (kind == LTZProjectionLocale) {
                identifier = LTZPinnedLocaleIdentifier(settings);
                if (identifier.length) result = CFLocaleCreate(kCFAllocatorDefault, (__bridge CFStringRef)identifier);
            } else if (kind == LTZProjectionLanguages) {
                languages = LTZPinnedPreferredLanguages(settings);
                if (languages.count) {
                    ownedLanguages = [languages copy];
                    result = (__bridge_retained CFArrayRef)ownedLanguages;
                }
            }
        }
        return result;
    } @catch (__unused NSException *exception) {
        if (result) CFRelease(result);
        return NULL;
    } @finally {
        settings = nil; identifier = nil; name = nil; languages = nil; ownedLanguages = nil;
        gLTZProjecting = previous;
    }
}

static char *gLTZOriginalTZ = NULL;
static BOOL gLTZHadOriginalTZ = NO;
static void LTZCaptureOriginalTimeZone(void) {
    static dispatch_once_t onceToken;
    BOOL previous = gLTZInsideCLibTimeHook;
    gLTZInsideCLibTimeHook = YES;
    @try {
        dispatch_once(&onceToken, ^{
            const char *current = getenv("TZ");
            if (current) {
                gLTZOriginalTZ = strdup(current);
                gLTZHadOriginalTZ = YES;
            }
        });
    } @finally { gLTZInsideCLibTimeHook = previous; }
}

static void LTZApplyProcessTimeZoneName(NSString *name) {
    NSString * __attribute__((objc_precise_lifetime)) heldName = nil;
    BOOL previous = gLTZInsideCLibTimeHook;
    gLTZInsideCLibTimeHook = YES;
    @try {
        heldName = name;
        LTZCaptureOriginalTimeZone();

        const char *effectiveTZ = heldName.length ? heldName.UTF8String : NULL;

        // TZ/tzset is process-global. Serialize only our own mutations; do not hold
        // the lock while reading Foundation/profile state, which may re-enter hooks.
        os_unfair_lock_lock(&gLTZProcessTimeZoneLock);
        @try {
            if (effectiveTZ) {
                setenv("TZ", effectiveTZ, 1);
            } else if (gLTZHadOriginalTZ && gLTZOriginalTZ) {
                setenv("TZ", gLTZOriginalTZ, 1);
            } else {
                unsetenv("TZ");
            }
            tzset();
        } @finally { os_unfair_lock_unlock(&gLTZProcessTimeZoneLock); }
    } @finally { heldName = nil; name = nil; gLTZInsideCLibTimeHook = previous; }
}

static void LTZApplyProcessTimeZone(void) {
    NSString *name = nil;
    @try {
        // Preserve constructor/notification capture before any scope/provider work.
        LTZCaptureOriginalTimeZone();
        name = LTZProject(LTZProjectionTimeZoneName, nil);
        LTZApplyProcessTimeZoneName(name);
    }
    @finally { name = nil; }
}

%group PXLocaleTimeZoneRuntime

%hook NSLocale
+ (NSLocale *)currentLocale {
    NSLocale *original = %orig;
    return LTZProject(LTZProjectionLocale, nil) ?: original;
}
+ (NSLocale *)autoupdatingCurrentLocale {
    NSLocale *original = %orig;
    return LTZProject(LTZProjectionLocale, nil) ?: original;
}
+ (NSArray<NSString *> *)preferredLanguages {
    NSArray *original = %orig;
    return LTZProject(LTZProjectionLanguages, nil) ?: original;
}
%end

%hook NSBundle
- (NSArray<NSString *> *)preferredLocalizations {
    NSArray<NSString *> *original = %orig;
    return LTZProject(LTZProjectionLocalizations, original) ?: original;
}
%end

%hook NSTimeZone
+ (NSTimeZone *)localTimeZone {
    NSTimeZone *original = %orig;
    return LTZProject(LTZProjectionTimeZone, nil) ?: original;
}
+ (NSTimeZone *)systemTimeZone {
    NSTimeZone *original = %orig;
    return LTZProject(LTZProjectionTimeZone, nil) ?: original;
}
+ (NSTimeZone *)defaultTimeZone {
    NSTimeZone *original = %orig;
    return LTZProject(LTZProjectionTimeZone, nil) ?: original;
}
%end

%hookf(CFLocaleRef, CFLocaleCopyCurrent) {
    CFTypeRef projected = LTZCopyCFProjection(LTZProjectionLocale);
    if (projected) return (CFLocaleRef)projected;
    return %orig;
}

%hookf(CFArrayRef, CFLocaleCopyPreferredLanguages) {
    CFTypeRef projected = LTZCopyCFProjection(LTZProjectionLanguages);
    if (projected) return (CFArrayRef)projected;
    return %orig;
}

%hookf(CFTimeZoneRef, CFTimeZoneCopySystem) {
    CFTypeRef projected = LTZCopyCFProjection(LTZProjectionTimeZone);
    if (projected) return (CFTimeZoneRef)projected;
    return %orig;
}

%hookf(CFTimeZoneRef, CFTimeZoneCopyDefault) {
    CFTypeRef projected = LTZCopyCFProjection(LTZProjectionTimeZone);
    if (projected) return (CFTimeZoneRef)projected;
    return %orig;
}

%hookf(struct tm *, localtime, const time_t *timer) {
    if (gLTZInsideCLibTimeHook) return %orig;
    NSString *name = nil;
    gLTZInsideCLibTimeHook = YES;
    @try {
        @try {
            name = LTZProject(LTZProjectionTimeZoneName, nil);
            // Retain the existing reassert-before-localtime policy, using the
            // exact name admitted by this one settings read.
            if (name.length) LTZApplyProcessTimeZoneName(name);
        } @catch (__unused NSException *exception) {
            // Fail open to libc; native exceptions are outside this catch.
        }
        return %orig;
    } @finally { name = nil; gLTZInsideCLibTimeHook = NO; }
}

%hookf(struct tm *, localtime_r, const time_t *timer, struct tm *resultBuffer) {
    if (gLTZInsideCLibTimeHook) return %orig;
    NSString *name = nil;
    gLTZInsideCLibTimeHook = YES;
    @try {
        @try {
            name = LTZProject(LTZProjectionTimeZoneName, nil);
            if (name.length) LTZApplyProcessTimeZoneName(name);
        } @catch (__unused NSException *exception) {
            // Preserve the native caller-buffer result below.
        }
        return %orig;
    } @finally { name = nil; gLTZInsideCLibTimeHook = NO; }
}

%hookf(char *, setlocale, int category, const char *locale) {
    if (gLTZInsideCLibTimeHook) return %orig;
    // Queries and explicit requests need no settings I/O.
    if (!PXSetlocaleShouldUseCanonicalInput(category, locale)) return %orig;
    NSString *identifier = nil, *canonical = nil;
    @try {
        @try {
            identifier = LTZProject(LTZProjectionLocaleIdentifier, nil);
            canonical = PXCanonicalCLocaleName(identifier);
        } @catch (__unused NSException *exception) {
            canonical = nil;
        }
        if (!canonical.length) return %orig;
        gLTZInsideCLibTimeHook = YES;
        @try {
            char *projected = %orig(category, canonical.UTF8String);
            if (!projected) {
                // Preserve native environment fallback if the locale is absent.
                projected = %orig(category, locale);
            }
            return projected;
        } @finally { gLTZInsideCLibTimeHook = NO; }
    } @finally { identifier = nil; canonical = nil; }
}

%end

static NSString *LTZJavaScriptJSONValue(NSString *timeZoneName) {
    id value = nil;
    NSArray *packet = nil;
    NSData *data = nil;
    NSString *json = nil;
    @try {
        value = timeZoneName.length ? timeZoneName : [NSNull null];
        packet = @[value];
        data = [NSJSONSerialization dataWithJSONObject:packet options:0 error:NULL];
        if (!data) return nil;
        json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        return json;
    } @finally { timeZoneName = nil; value = nil; packet = nil; data = nil; json = nil; }
}

static NSString *LTZJavaScriptBaseSource(void) {
    NSString *base =
    @"// __weaponx_timezone_spoof__\n"
    @"(()=>{const g=globalThis;if(g.__weaponx_timezone_base__)return;"
    @"g.__weaponx_timezone_base__=true;g.__weaponx_timezone_value__=null;"
    @"const ro=Intl.DateTimeFormat.prototype.resolvedOptions;"
    @"Intl.DateTimeFormat.prototype.resolvedOptions=function(){const o=ro.call(this);const z=g.__weaponx_timezone_value__;return z?Object.assign({},o,{timeZone:z}):o;};"
    @"const go=Date.prototype.getTimezoneOffset;"
    @"Date.prototype.getTimezoneOffset=function(){const z=g.__weaponx_timezone_value__;if(!z)return go.call(this);try{"
    @"const p=new Intl.DateTimeFormat('en-US',{timeZone:z,year:'numeric',month:'2-digit',day:'2-digit',hour:'2-digit',minute:'2-digit',second:'2-digit',hourCycle:'h23'}).formatToParts(this);"
    @"const m={};for(const x of p)m[x.type]=x.value;const u=Date.UTC(+m.year,+m.month-1,+m.day,+m.hour,+m.minute,+m.second);return Math.round((this.getTime()-u)/60000);}catch(e){return go.call(this);}};})();";
    return base;
}

static char kPXLocaleTimeZoneInstallingKey;

// Called synchronously by the canonical document-start owner. No queue hop:
// unsupported background calls wait for a later main-thread installation pass.
void PXInstallLocaleTimeZoneUserScript(WKUserContentController *controller) {
    if (!controller || ![NSThread isMainThread]) return;
    if (objc_getAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey)) return;
    BOOL entered = NO;
    NSArray *scripts = nil, *memo = nil, *preparedMemo = nil;
    WKUserScript *script = nil, *baseScript = nil, *configScript = nil;
    NSString *source = nil, *lastConfig = nil, *timeZoneName = nil, *state = nil, *config = nil, *json = nil;
    id rawMemo = nil, memoState = nil, memoConfig = nil;
    @try {
        objc_setAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        entered = YES;
        scripts = controller.userScripts;
        if (![scripts isKindOfClass:NSArray.class]) return;
        NSUInteger baseIndex = NSNotFound, configIndex = NSNotFound;
        for (NSUInteger i = 0; i < scripts.count; i++) {
            script = scripts[i];
            if (![script isKindOfClass:WKUserScript.class]) continue;
            source = script.source;
            if (![source isKindOfClass:NSString.class]) continue;
            if (baseIndex == NSNotFound && [source hasPrefix:@"// __weaponx_timezone_spoof__\n"]) baseIndex = i;
            if ([source hasPrefix:@"// __weaponx_timezone_config__\n"]) { configIndex = i; lastConfig = source; }
        }
        BOOL scoped = LTZShouldApply();
        if (!scoped && baseIndex == NSNotFound && configIndex == NSNotFound) {
            objc_setAssociatedObject(controller, &kPXLocaleTimeZoneControllerStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        // Previously installed controllers must stage null on scope revocation.
        timeZoneName = scoped ? [LTZProject(LTZProjectionTimeZoneName, nil) copy] : nil;
        state = timeZoneName ?: @"<off>";
        rawMemo = objc_getAssociatedObject(controller, &kPXLocaleTimeZoneControllerStateKey);
        BOOL memoMatches = NO;
        if ([rawMemo isKindOfClass:NSArray.class] && [rawMemo count] == 2) {
            memo = rawMemo; memoState = memo[0]; memoConfig = memo[1];
            if ([memoState isKindOfClass:NSString.class] && [memoConfig isKindOfClass:NSString.class] && [state isEqualToString:memoState]) { config = memoConfig; memoMatches = YES; }
        }
        if (!config) {
            json = timeZoneName ? LTZJavaScriptJSONValue(timeZoneName) : @"[null]";
            if (!json) return;
            config = [NSString stringWithFormat:
                @"// __weaponx_timezone_config__\n(()=>{globalThis.__weaponx_timezone_value__=(%@)[0];})();", json];
        }
        BOOL hasOrderedBase = baseIndex != NSNotFound && baseIndex < configIndex;
        if ([lastConfig isEqualToString:config] && (hasOrderedBase || (!scoped && baseIndex == NSNotFound))) {
            // Validate actual scripts, even on a memo hit: apps may remove/reorder
            // scripts without touching our associated metadata.
            if (!memoMatches) {
                preparedMemo = @[state, config];
                objc_setAssociatedObject(controller, &kPXLocaleTimeZoneControllerStateKey, preparedMemo, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            return;
        }
        preparedMemo = @[state, config];
        BOOL needsBase = scoped && baseIndex == NSNotFound;
        if (needsBase) {
            baseScript = [[WKUserScript alloc] initWithSource:LTZJavaScriptBaseSource()
                                              injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO];
            if (!baseScript) return;
        }
        configScript = [[WKUserScript alloc] initWithSource:config
                                            injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO];
        if (!configScript) return;
        if (baseScript) [controller addUserScript:baseScript];
        [controller addUserScript:configScript];
        objc_setAssociatedObject(controller, &kPXLocaleTimeZoneControllerStateKey, preparedMemo, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (__unused NSException *exception) {
        // Optional staging failure is retryable; actual-script validation on the
        // next pass also handles addUserScript throwing after it appended.
    } @finally {
        if (entered) objc_setAssociatedObject(controller, &kPXLocaleTimeZoneInstallingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        scripts = nil; memo = nil; preparedMemo = nil; script = nil; baseScript = nil; configScript = nil;
        source = nil; lastConfig = nil; timeZoneName = nil; state = nil; config = nil; json = nil;
        rawMemo = nil; memoState = nil; memoConfig = nil; controller = nil;
    }
}

BOOL PXLocaleTimeZoneWebSpoofActive(void) {
    return [(NSString *)LTZProject(LTZProjectionTimeZoneName, nil) length] > 0;
}

static void LTZSettingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                               const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ LTZApplyProcessTimeZone(); });
}

%ctor {
    @autoreleasepool {
        if (!PXBootstrapAllows(PXHookCapabilityWebContent)) return;
        if (!LTZShouldApply()) return;
        %init(PXLocaleTimeZoneRuntime);
        LTZApplyProcessTimeZone();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                                        LTZSettingsChanged,
                                        CFSTR("com.hydra.tlinkios.settings.changed"), NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                                        LTZSettingsChanged,
                                        CFSTR("com.hydra.tlinkios.profileChanged"), NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        PXLog(@"[LocaleTimeZone] Locale, timezone, libc and WebKit surfaces initialized");
    }
}
