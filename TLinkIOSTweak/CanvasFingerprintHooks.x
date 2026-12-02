#import "PXRuntimeSnapshot.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import "TLinkIOSLogging.h"
#import "PXUIKitCompat.h"
#import <objc/runtime.h>
// #import <ellekit/ellekit.h> // Removed for rootful - using Substrate

#import "PXScope.h"
#import "PXPaths.h"
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
#import "PXRuntimeSourceStore.h"
#include <sys/stat.h>
#include <errno.h>
#endif
#import "PXDeviceProfileSchema.h"
#import "PXIdentitySnapshot.h"
#import "PXFileDebug.h"
#import <os/lock.h>
#include <time.h>
#include <math.h>
#include <string.h>

extern void PXInstallDeviceSpecUserScripts(WKUserContentController *userContentController);
extern void PXInstallLocaleTimeZoneUserScript(WKUserContentController *userContentController);
extern BOOL PXLocaleTimeZoneWebSpoofActive(void);

// Immutable roots; nil is the empty initial/reset state. Only pointer/epoch
// operations run under this lock. Foundation lookups/copies run outside it.
static os_unfair_lock gCanvasCacheLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary *cachedBundleDecisions = nil;
static NSDictionary *noiseSeedCache = nil;
static uint64_t gCanvasDecisionEpoch, gCanvasSeedEpoch;
static __thread BOOL gCanvasDecisionReading, gCanvasSeedReading;

static NSDictionary *PXCanvasCaptureCache(BOOL seeds, uint64_t *epoch) {
    NSDictionary *captured = nil;
    @try {
        os_unfair_lock_lock(&gCanvasCacheLock);
        @try {
            captured = seeds ? noiseSeedCache : cachedBundleDecisions;
            if (epoch) *epoch = seeds ? gCanvasSeedEpoch : gCanvasDecisionEpoch;
        } @finally { os_unfair_lock_unlock(&gCanvasCacheLock); }
        return captured;
    } @finally { captured = nil; }
}

static BOOL PXCanvasCacheEpochMatches(BOOL seeds, uint64_t epoch) {
    os_unfair_lock_lock(&gCanvasCacheLock);
    @try { return epoch == (seeds ? gCanvasSeedEpoch : gCanvasDecisionEpoch); }
    @finally { os_unfair_lock_unlock(&gCanvasCacheLock); }
}

// -1 means invalidated, 0 means another immutable root won, 1 means published.
// Caller holds basis/next through the swap, so displaced graphs release outside.
static int PXCanvasPublishCache(BOOL seeds, NSDictionary *basis, NSDictionary *next, uint64_t epoch) {
    @try {
        os_unfair_lock_lock(&gCanvasCacheLock);
        @try {
            if (epoch != (seeds ? gCanvasSeedEpoch : gCanvasDecisionEpoch)) return -1;
            if ((seeds ? noiseSeedCache : cachedBundleDecisions) != basis) return 0;
            if (seeds) noiseSeedCache = next; else cachedBundleDecisions = next;
            return 1;
        } @finally { os_unfair_lock_unlock(&gCanvasCacheLock); }
    } @finally { basis = nil; next = nil; }
}

static void PXInvalidateCanvasCaches(BOOL rotateSessionSeed) {
    NSDictionary *oldDecisions = nil, *oldSeeds = nil;
    @try {
        os_unfair_lock_lock(&gCanvasCacheLock);
        @try {
            oldDecisions = cachedBundleDecisions; cachedBundleDecisions = nil;
            gCanvasDecisionEpoch++;
            if (rotateSessionSeed) {
                oldSeeds = noiseSeedCache; noiseSeedCache = nil; gCanvasSeedEpoch++;
            }
        } @finally { os_unfair_lock_unlock(&gCanvasCacheLock); }
    } @finally { oldDecisions = nil; oldSeeds = nil; }
}

#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static const NSTimeInterval kCacheValidityDuration = 300.0;
typedef struct { double loadedAt; BOOL enabled; } PXCanvasDecisionRecord;

static double PXCanvasCacheNow(void) {
    struct timespec instant = {0};
    int savedErrno = errno;
    int result = clock_gettime(CLOCK_MONOTONIC_RAW, &instant);
    errno = savedErrno;
    return result == 0 ? (double)instant.tv_sec + (double)instant.tv_nsec / 1e9 : NAN;
}

static BOOL PXCanvasDecisionFresh(double now, PXCanvasDecisionRecord record) {
    return isfinite(now) && isfinite(record.loadedAt) && now >= record.loadedAt && now - record.loadedAt < kCacheValidityDuration;
}

static BOOL PXCanvasReadDecision(id boxed, PXCanvasDecisionRecord *record) {
    @try {
        if (![boxed isKindOfClass:NSValue.class]) return NO;
        const char *type = [boxed objCType];
        if (!type || strcmp(type, @encode(PXCanvasDecisionRecord)) != 0) return NO;
        [boxed getValue:record size:sizeof(*record)]; return YES;
    } @finally { boxed = nil; }
}
#endif

#pragma mark - Canvas Settings

static __thread BOOL gCanvasReadingSettings;
static __thread BOOL gCanvasConvertingSetting;

#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static NSDictionary *PXCanvasReadSettingsAtPath(NSString *path, BOOL *absent) {
    @try {
        if (absent) *absent = NO;
        struct stat st = {0};
        if (lstat(path.fileSystemRepresentation, &st) != 0) {
            if (errno != ENOENT) return nil;
            if (absent) *absent = YES;
            return @{};
        }
        return PXReadRuntimeSourceDictionary(path, NULL);
    } @finally { path = nil; }
}
#endif

static NSDictionary *PXCanvasSettingsDictionary(void) {
    BOOL previous = gCanvasReadingSettings;
    NSDictionary *settings = nil;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    PXRuntimeReadSnapshot *view = nil;
#else
    NSString *primary = nil, *path = nil;
    NSArray *possiblePaths = nil;
#endif
    @try {
        if (previous) return @{};
        gCanvasReadingSettings = YES;
        PX_RUNTIME_READ_OPERATION;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        view = PXCaptureRuntimeSnapshot();
        settings = view.valid ? view.securitySettings : nil;
        return [settings isKindOfClass:NSDictionary.class] ? settings : @{};
#else
        primary = [PXSecuritySettingsPath() copy];
        if (!primary.length) return @{};
        possiblePaths = @[primary, @"/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist",
                           @"/private/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist"];
        for (NSUInteger i = 0; i < possiblePaths.count; i++) {
            path = possiblePaths[i];
            if (i && [path isEqualToString:primary]) continue;
            BOOL absent = NO;
            settings = PXCanvasReadSettingsAtPath(path, &absent);
            // A failed/present source is authoritative. Only genuine absence
            // permits the next legacy pathname, never a corrupt/read-error nil.
            if (!absent) return settings ?: @{};
        }
        return @{};
#endif
    } @catch (__unused NSException *exception) {
        return @{};
    } @finally {
        settings = nil;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        view = nil;
#else
        primary = nil; path = nil; possiblePaths = nil;
#endif
        gCanvasReadingSettings = previous;
    }
}

static BOOL PXCanvasSettingBool(NSDictionary *settings, NSString *key, BOOL defaultValue) {
    BOOL previous = gCanvasConvertingSetting;
    id value = nil;
    @try {
        if (previous) return defaultValue;
        gCanvasConvertingSetting = YES;
        value = settings[key];
        return ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) ? [value boolValue] : defaultValue;
    } @catch (__unused NSException *exception) {
        return defaultValue;
    } @finally { settings = nil; key = nil; value = nil; gCanvasConvertingSetting = previous; }
}

static NSInteger PXCanvasNoiseLevel(NSDictionary *settings) {
    BOOL previous = gCanvasConvertingSetting;
    id raw = nil;
    @try {
        if (previous) return 1;
        gCanvasConvertingSetting = YES;
        raw = settings[@"canvasNoiseLevel"];
        if (![raw isKindOfClass:NSNumber.class] && ![raw isKindOfClass:NSString.class]) return 1;
        NSInteger level = [raw integerValue];
        return MAX(0, MIN(3, level));
    } @catch (__unused NSException *exception) {
        return 1;
    } @finally { settings = nil; raw = nil; gCanvasConvertingSetting = previous; }
}

static CGFloat PXCanvasNoiseIntensityForLevel(NSInteger level) {
    switch (MAX(0, MIN(3, level))) {
        case 0: return 0.0;
        case 1: return 0.02;
        case 2: return 0.04;
        case 3: return 0.08;
        default: return 0.02;
    }
}

static BOOL PXCanvasWebKitScopeEnabled(NSDictionary *settings) {
    return PXCanvasSettingBool(settings, @"canvasWebKitNoiseEnabled", YES);
}

static BOOL PXCanvasNativeScopeEnabled(NSDictionary *settings) {
    return PXCanvasSettingBool(settings, @"canvasNativeNoiseEnabled", NO);
}

static BOOL PXCanvasStableSeedEnabled(NSDictionary *settings) {
    return PXCanvasSettingBool(settings, @"canvasStableSeedEnabled", YES);
}

static uint32_t PXCanvasSeedNonce(NSDictionary *settings) {
    BOOL previous = gCanvasConvertingSetting;
    id raw = nil;
    @try {
        if (previous) return 0;
        gCanvasConvertingSetting = YES;
        raw = settings[@"canvasNoiseSeedNonce"];
        // Persisted nonce is an NSNumber. NSString has no public unsignedIntValue;
        // unsupported values keep the existing nil/absent nonce default, zero.
        return [raw isKindOfClass:NSNumber.class] ? (uint32_t)[raw unsignedIntValue] : 0;
    } @catch (__unused NSException *exception) {
        return 0;
    } @finally { settings = nil; raw = nil; gCanvasConvertingSetting = previous; }
}

#pragma mark - Helper Functions

// Helper: Always read enablement from profile/plist, not IdentifierManager
static BOOL PXCanvasMasterEnabled(NSDictionary *settings) {
    BOOL previous = gCanvasConvertingSetting;
    id enabled = nil;
    @try {
        if (previous) return NO;
        gCanvasConvertingSetting = YES;
        enabled = settings[@"canvasFingerprintingEnabled"];
        if (!enabled) enabled = settings[@"CanvasFingerprint"];
        // A present false or malformed primary never consults the legacy key.
        return ([enabled isKindOfClass:NSNumber.class] || [enabled isKindOfClass:NSString.class]) && [enabled boolValue];
    } @catch (__unused NSException *exception) {
        return NO;
    } @finally { settings = nil; enabled = nil; gCanvasConvertingSetting = previous; }
}

static BOOL isCanvasFingerprintProtectionEnabledForCurrentApp(void) {
    PX_RUNTIME_READ_OPERATION;
    NSDictionary *settings = nil;
    @try { settings = PXCanvasSettingsDictionary(); return PXCanvasMasterEnabled(settings); }
    @finally { settings = nil; }
}

static NSDictionary *PXReadCurrentDeviceIdsForFingerprint(void) {
    PX_RUNTIME_READ_OPERATION;
    @try {
        PXIdentitySnapshot *snapshot = PXCurrentIdentitySnapshot();
        return snapshot.valid ? snapshot.deviceIDs : nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static NSInteger getNoiseSeedForBundle(NSString *bundleID);

static uint32_t PXStableSeedForBundle(NSString *bundleID, NSDictionary *deviceIds, uint32_t nonce) {
    // FNV-1a 32-bit. The persisted nonce is intentionally part of the seed so
    // Reset Noise produces a genuinely new observable fingerprint.
    uint32_t h = 2166136261u;
    NSString *model = PXProfileString(deviceIds[@"DeviceModel"]) ?: @"";
    NSString *build = PXProfileString(deviceIds[@"IOSBuild"]) ?: @"";
    NSString *s = [NSString stringWithFormat:@"%@|%@|%@|%u", bundleID ?: @"", model, build, nonce];
    NSData *data = [s dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        h ^= bytes[i];
        h *= 16777619u;
    }
    if (h == 0) h = 1;
    return h;
}

static uint32_t PXEffectiveCanvasSeed(NSString *bundleID, NSDictionary *deviceIds, NSDictionary *settings) {
    if (PXCanvasStableSeedEnabled(settings)) {
        return PXStableSeedForBundle(bundleID, deviceIds ?: @{}, PXCanvasSeedNonce(settings));
    }
    uint32_t seed = (uint32_t)getNoiseSeedForBundle(bundleID);
    return seed == 0 ? 1u : seed;
}

static BOOL PXParseResolutionString(NSString *res, NSInteger *outW, NSInteger *outH) {
    if (!outW || !outH) return NO;
    *outW = 0; *outH = 0;
    if (![res isKindOfClass:[NSString class]] || res.length == 0) return NO;
    NSArray *parts = [res componentsSeparatedByString:@"x"];
    if (parts.count != 2) return NO;
    NSInteger w = [parts[0] integerValue];
    NSInteger h = [parts[1] integerValue];
    if (w <= 0 || h <= 0) return NO;
    *outW = w; *outH = h;
    return YES;
}

static NSString *PXBuildWebScreenSpoofScript(NSDictionary *deviceIds) {
    PX_RUNTIME_READ_OPERATION;
    if (!PXDisplayWebScreenSpoofEnabled()) return nil;

    NSString *viewportRes = PXProfileString(deviceIds[@"ViewportResolution"]);
    NSString *screenRes = PXProfileString(deviceIds[@"ScreenResolution"]);
    NSNumber *dprNum = PXProfilePositiveNumber(deviceIds[@"DevicePixelRatio"]);
    CGFloat dpr = dprNum ? [dprNum floatValue] : 0.0;
    if (dpr <= 0.0) dpr = 1.0;

    NSInteger vwPx = 0, vhPx = 0;
    if (!PXParseResolutionString(viewportRes, &vwPx, &vhPx)) {
        return nil;
    }

    NSInteger swPx = 0, shPx = 0;
    BOOL hasScreenRes = PXParseResolutionString(screenRes, &swPx, &shPx);

    // Some profiles store ViewportResolution in CSS pixels/points (e.g. 375x812) instead of hardware pixels.
    // If we divide by DPR again, we end up with tiny values like 125x271.
    BOOL viewportIsPoints = NO;
    if (hasScreenRes) {
        NSInteger screenMax = MAX(swPx, shPx);
        NSInteger viewportMax = MAX(vwPx, vhPx);
        if (screenMax > 1500 && viewportMax > 0 && viewportMax < 1500) {
            viewportIsPoints = YES;
        }
    }

    // Convert to CSS pixels/points.
    NSInteger wPt = viewportIsPoints ? vwPx : (NSInteger)llround((double)vwPx / (double)dpr);
    NSInteger hPt = viewportIsPoints ? vhPx : (NSInteger)llround((double)vhPx / (double)dpr);

    // Normalize to portrait-style reporting for consistency.
    NSInteger sw = MIN(wPt, hPt);
    NSInteger sh = MAX(wPt, hPt);

    return [NSString stringWithFormat:
            @"(function(){try{\n"
             "if(window.__weaponx_screen_spoof__)return;\n"
             "window.__weaponx_screen_spoof__=true;\n"
             "const dpr=%.6g;const sw=%ld;const sh=%ld;\n"
             "function def(obj,prop,val){try{Object.defineProperty(obj,prop,{get:function(){return val;},configurable:true});}catch(e){}}\n"
             "def(window,'devicePixelRatio',dpr);\n"
             "try{if(window.screen){def(screen,'width',sw);def(screen,'height',sh);def(screen,'availWidth',sw);def(screen,'availHeight',sh);} }catch(e){}\n"
             "def(window,'innerWidth',sw);def(window,'innerHeight',sh);\n"
             "def(window,'outerWidth',sw);def(window,'outerHeight',sh);\n"
             "try{if(window.visualViewport){def(visualViewport,'width',sw);def(visualViewport,'height',sh);def(visualViewport,'scale',1);} }catch(e){}\n"
             "}catch(e){}})();",
            dpr, (long)sw, (long)sh];
}

static NSString *PXJavaScriptJSONStringLiteral(NSString *value) {
    NSString *safeValue = [value isKindOfClass:[NSString class]] ? value : @"";
    NSError *serializationError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:@[safeValue]
                                                   options:0
                                                     error:&serializationError];
    if (!data || serializationError) return @"\"\"";
    NSString *arrayLiteral = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (arrayLiteral.length < 2 || ![arrayLiteral hasPrefix:@"["] || ![arrayLiteral hasSuffix:@"]"]) {
        return @"\"\"";
    }
    NSString *literal = [arrayLiteral substringWithRange:NSMakeRange(1, arrayLiteral.length - 2)];
    unichar lineSeparator = 0x2028;
    unichar paragraphSeparator = 0x2029;
    NSString *lineSeparatorString = [NSString stringWithCharacters:&lineSeparator length:1];
    NSString *paragraphSeparatorString = [NSString stringWithCharacters:&paragraphSeparator length:1];
    literal = [literal stringByReplacingOccurrencesOfString:lineSeparatorString withString:@"\\u2028"];
    literal = [literal stringByReplacingOccurrencesOfString:paragraphSeparatorString withString:@"\\u2029"];
    return literal;
}

static NSString *PXJavaScriptNullableStringLiteral(NSString *value) {
    return value.length ? PXJavaScriptJSONStringLiteral(value) : @"null";
}

static NSString *PXBuildSeededFingerprintProtectionScript(NSString *bundleID) {
    PX_RUNTIME_READ_OPERATION;
    NSDictionary *deviceIds = PXReadCurrentDeviceIdsForFingerprint();
    if (!deviceIds) return nil;

    NSDictionary *canvasSettings = PXCanvasSettingsDictionary();
    if (!PXCanvasWebKitScopeEnabled(canvasSettings)) return nil;
    uint32_t seed = PXEffectiveCanvasSeed(bundleID, deviceIds, canvasSettings);
    CGFloat noiseRate = PXCanvasNoiseIntensityForLevel(PXCanvasNoiseLevel(canvasSettings));

    NSDictionary *webGLInfo = PXWebGLInfoFromDeviceIDs(deviceIds);
    NSString *webGLVendor = PXProfileString(webGLInfo[PXWebGLVendorKey]);
    NSString *webGLRenderer = PXProfileString(webGLInfo[PXWebGLRendererKey]);
    NSString *webGLVersion = PXProfileString(webGLInfo[PXWebGLVersionKey]);
    NSString *unmaskedVendor = PXProfileString(webGLInfo[PXWebGLUnmaskedVendorKey]);
    NSString *unmaskedRenderer = PXProfileString(webGLInfo[PXWebGLUnmaskedRendererKey]);
    NSNumber *maxTextureSize = PXProfilePositiveNumber(webGLInfo[PXWebGLMaxTextureSizeKey]);
    NSNumber *maxRenderbufferSize = PXProfilePositiveNumber(webGLInfo[PXWebGLMaxRenderbufferSizeKey]);

    NSString *webGLVendorLiteral = PXJavaScriptNullableStringLiteral(webGLVendor);
    NSString *webGLRendererLiteral = PXJavaScriptNullableStringLiteral(webGLRenderer);
    NSString *webGLVersionLiteral = PXJavaScriptNullableStringLiteral(webGLVersion);
    NSString *unmaskedVendorLiteral = PXJavaScriptNullableStringLiteral(unmaskedVendor);
    NSString *unmaskedRendererLiteral = PXJavaScriptNullableStringLiteral(unmaskedRenderer);
    NSString *maxTextureSizeLiteral = maxTextureSize ? [maxTextureSize stringValue] : @"null";
    NSString *maxRenderbufferSizeLiteral = maxRenderbufferSize ? [maxRenderbufferSize stringValue] : @"null";
    NSString *script =
        @"(function () {\n"
         "    \"use strict\";\n"
         "    const __wxRoot = typeof globalThis !== \"undefined\" ? globalThis :\n"
         "        (typeof self !== \"undefined\" ? self : (typeof window !== \"undefined\" ? window : this));\n"
         "\n"
         "    function __wxInstallMainFailClosed(g) {\n"
         "        if (!g) return;\n"
         "        const message = \"Fingerprint protection failed closed because complete surface coverage was unavailable\";\n"
         "        function blocked() { throw new TypeError(message); }\n"
         "        function replace(target, name, value) {\n"
         "            if (!target) return false;\n"
         "            try {\n"
         "                Object.defineProperty(target, name, {\n"
         "                    value: value,\n"
         "                    configurable: false,\n"
         "                    writable: false\n"
         "                });\n"
         "                return true;\n"
         "            } catch (_) {\n"
         "                try {\n"
         "                    target[name] = value;\n"
         "                    return target[name] === value;\n"
         "                } catch (_) {\n"
         "                    return false;\n"
         "                }\n"
         "            }\n"
         "        }\n"
         "        function blockContextFactory(proto) {\n"
         "            if (!proto || typeof proto.getContext !== \"function\") return;\n"
         "            const originalGetContext = proto.getContext;\n"
         "            replace(proto, \"getContext\", function (type) {\n"
         "                const key = String(type == null ? \"\" : type).toLowerCase();\n"
         "                if (key === \"2d\" || key === \"webgl\" || key === \"webgl2\" || key === \"experimental-webgl\") {\n"
         "                    throw new TypeError(message);\n"
         "                }\n"
         "                return originalGetContext.apply(this, arguments);\n"
         "            });\n"
         "        }\n"
         "        try {\n"
         "            Object.defineProperty(g, \"__weaponx_fp_spoof_failed__\", {\n"
         "                value: true,\n"
         "                configurable: false,\n"
         "                enumerable: false,\n"
         "                writable: false\n"
         "            });\n"
         "        } catch (_) {}\n"
         "        if (g.HTMLCanvasElement && g.HTMLCanvasElement.prototype) {\n"
         "            blockContextFactory(g.HTMLCanvasElement.prototype);\n"
         "            replace(g.HTMLCanvasElement.prototype, \"toDataURL\", blocked);\n"
         "            replace(g.HTMLCanvasElement.prototype, \"toBlob\", blocked);\n"
         "        }\n"
         "        if (g.CanvasRenderingContext2D && g.CanvasRenderingContext2D.prototype) {\n"
         "            replace(g.CanvasRenderingContext2D.prototype, \"getImageData\", blocked);\n"
         "            replace(g.CanvasRenderingContext2D.prototype, \"measureText\", blocked);\n"
         "        }\n"
         "        if (g.OffscreenCanvas && g.OffscreenCanvas.prototype) {\n"
         "            blockContextFactory(g.OffscreenCanvas.prototype);\n"
         "            replace(g.OffscreenCanvas.prototype, \"convertToBlob\", blocked);\n"
         "            replace(g.OffscreenCanvas.prototype, \"transferToImageBitmap\", blocked);\n"
         "        }\n"
         "        [g.WebGLRenderingContext, g.WebGL2RenderingContext].forEach(function (constructorValue) {\n"
         "            const proto = constructorValue && constructorValue.prototype;\n"
         "            replace(proto, \"getParameter\", blocked);\n"
         "            replace(proto, \"getSupportedExtensions\", blocked);\n"
         "            replace(proto, \"getShaderPrecisionFormat\", blocked);\n"
         "            replace(proto, \"readPixels\", blocked);\n"
         "        });\n"
         "        if (g.AnalyserNode && g.AnalyserNode.prototype) {\n"
         "            replace(g.AnalyserNode.prototype, \"getFloatFrequencyData\", blocked);\n"
         "        }\n"
         "        if (g.AudioBuffer && g.AudioBuffer.prototype) {\n"
         "            replace(g.AudioBuffer.prototype, \"getChannelData\", blocked);\n"
         "        }\n"
         "        if (g.navigator && g.navigator.fonts) {\n"
         "            replace(g.navigator.fonts, \"query\", blocked);\n"
         "        }\n"
         "        [\"Worker\", \"SharedWorker\"].forEach(function (name) {\n"
         "            if (typeof g[name] === \"function\") replace(g, name, blocked);\n"
         "        });\n"
         "        if (g.ServiceWorker && g.ServiceWorker.prototype) {\n"
         "            replace(g.ServiceWorker.prototype, \"postMessage\", blocked);\n"
         "        }\n"
         "        const serviceWorkerContainer = g.navigator && g.navigator.serviceWorker;\n"
         "        if (serviceWorkerContainer) {\n"
         "            const proto = Object.getPrototypeOf(serviceWorkerContainer);\n"
         "            replace(proto, \"register\", function () {\n"
         "                return typeof Promise === \"function\" ? Promise.reject(new TypeError(message)) : undefined;\n"
         "            });\n"
         "            replace(proto, \"addEventListener\", blocked);\n"
         "            replace(proto, \"startMessages\", blocked);\n"
         "            try {\n"
         "                Object.defineProperty(serviceWorkerContainer, \"onmessage\", {\n"
         "                    get: function () { return null; },\n"
         "                    set: blocked,\n"
         "                    configurable: false\n"
         "                });\n"
         "            } catch (_) {}\n"
         "        }\n"
         "    }\n"
         "\n"
         "    try {\n"
         "        function __wxInstallScope(g, baseSeed, webGLVendor, webGLRenderer, webGLVersion, unmaskedVendor, unmaskedRenderer, maxTextureSize, maxRenderbufferSize, initialNoiseRate) {\n"
         "            if (!g || g.__weaponx_fp_spoof__) return;\n"
         "            try {\n"
         "                Object.defineProperty(g, \"__weaponx_fp_spoof__\", {\n"
         "                    value: true,\n"
         "                    configurable: false,\n"
         "                    enumerable: false,\n"
         "                    writable: false\n"
         "                });\n"
         "            } catch (_) {\n"
         "                g.__weaponx_fp_spoof__ = true;\n"
         "            }\n"
         "\n"
         "            baseSeed = (baseSeed >>> 0) || 1;\n"
         "            let __wxNoiseRate = Number(initialNoiseRate);\n"
         "            if (!Number.isFinite(__wxNoiseRate)) __wxNoiseRate = __WX_NOISE_RATE__;\n"
         "            __wxNoiseRate = Math.max(0, Math.min(1, __wxNoiseRate));\n"
         "            let __wxRuntimeEnabled = true;\n"
         "            const __wx2DOriginals = [];\n"
         "            try {\n"
         "                Object.defineProperty(g, \"__weaponx_fp_update__\", {\n"
         "                    value: function (nextSeed, nextNoiseRate, nextEnabled) {\n"
         "                        baseSeed = (Number(nextSeed) >>> 0) || 1;\n"
         "                        const parsedRate = Number(nextNoiseRate);\n"
         "                        __wxNoiseRate = Number.isFinite(parsedRate) ? Math.max(0, Math.min(1, parsedRate)) : __wxNoiseRate;\n"
         "                        __wxRuntimeEnabled = nextEnabled !== false;\n"
         "                    },\n"
         "                    configurable: false, enumerable: false, writable: false\n"
         "                });\n"
         "            } catch (_) {}\n"
         "            function __wxEnabled() { return __wxRuntimeEnabled; }\n"
         "            const __wxAudioChannelCache = typeof WeakMap === \"function\" ? new WeakMap() : null;\n"
         "\n"
         "            function __wxMix32(hash, value) {\n"
         "                hash ^= value >>> 0;\n"
         "                return Math.imul(hash, 16777619) >>> 0;\n"
         "            }\n"
         "\n"
         "            function __wxHashString(value, seed) {\n"
         "                const text = String(value == null ? \"\" : value);\n"
         "                let hash = (seed >>> 0) || 2166136261;\n"
         "                hash = __wxMix32(hash, text.length);\n"
         "                for (let index = 0; index < text.length; index++) {\n"
         "                    const code = text.charCodeAt(index);\n"
         "                    hash = __wxMix32(hash, code & 255);\n"
         "                    hash = __wxMix32(hash, code >>> 8);\n"
         "                }\n"
         "                return hash || 1;\n"
         "            }\n"
         "\n"
         "            function __wxHashBytes(bytes, seed) {\n"
         "                let hash = (seed >>> 0) || 2166136261;\n"
         "                hash = __wxMix32(hash, bytes.length);\n"
         "                for (let index = 0; index < bytes.length; index++) {\n"
         "                    hash = __wxMix32(hash, bytes[index]);\n"
         "                }\n"
         "                return hash || 1;\n"
         "            }\n"
         "\n"
         "            function __wxCreatePRNG(seed) {\n"
         "                let state = (seed >>> 0) || 1;\n"
         "                return function () {\n"
         "                    state ^= state << 13;\n"
         "                    state >>>= 0;\n"
         "                    state ^= state >>> 17;\n"
         "                    state >>>= 0;\n"
         "                    state ^= state << 5;\n"
         "                    state >>>= 0;\n"
         "                    return state / 4294967296;\n"
         "                };\n"
         "            }\n"
         "\n"
         "            function __wxImageSeed(imageData, x, y, width, height) {\n"
         "                let hash = baseSeed;\n"
         "                hash = __wxMix32(hash, x | 0);\n"
         "                hash = __wxMix32(hash, y | 0);\n"
         "                hash = __wxMix32(hash, width | 0);\n"
         "                hash = __wxMix32(hash, height | 0);\n"
         "                return __wxHashBytes(imageData.data, hash);\n"
         "            }\n"
         "\n"
         "            function __wxNoiseImageData(imageData, x, y, width, height) {\n"
         "                if (!imageData || !imageData.data || imageData.data.length === 0) return imageData;\n"
         "                const random = __wxCreatePRNG(__wxImageSeed(imageData, x, y, width, height));\n"
         "                const pixels = imageData.data;\n"
         "                for (let index = 0; index < pixels.length; index += 4) {\n"
         "                    if (random() >= __wxNoiseRate) continue;\n"
         "                    const delta = random() < 0.5 ? -1 : 1;\n"
         "                    pixels[index] = Math.max(0, Math.min(255, pixels[index] + delta));\n"
         "                    pixels[index + 1] = Math.max(0, Math.min(255, pixels[index + 1] + delta));\n"
         "                    pixels[index + 2] = Math.max(0, Math.min(255, pixels[index + 2] + delta));\n"
         "                }\n"
         "                return imageData;\n"
         "            }\n"
         "\n"
         "            function __wxStableUnit(key, salt) {\n"
         "                const random = __wxCreatePRNG(__wxHashString(key, baseSeed ^ (salt >>> 0)));\n"
         "                return random();\n"
         "            }\n"
         "\n"
         "            function __wxStableSort(values, salt) {\n"
         "                return values.slice().sort(function (left, right) {\n"
         "                    const leftText = String(left);\n"
         "                    const rightText = String(right);\n"
         "                    const leftHash = __wxHashString(leftText, baseSeed ^ (salt >>> 0));\n"
         "                    const rightHash = __wxHashString(rightText, baseSeed ^ (salt >>> 0));\n"
         "                    if (leftHash !== rightHash) return leftHash < rightHash ? -1 : 1;\n"
         "                    return leftText < rightText ? -1 : leftText > rightText ? 1 : 0;\n"
         "                });\n"
         "            }\n"
         "\n"
         "            function __wxRecord2DPrototype(proto) {\n"
         "                if (!proto || typeof proto.getImageData !== \"function\") return;\n"
         "                for (let index = 0; index < __wx2DOriginals.length; index++) {\n"
         "                    if (__wx2DOriginals[index].proto === proto) return;\n"
         "                }\n"
         "                const originalGetImageData = proto.getImageData;\n"
         "                __wx2DOriginals.push({ proto: proto, getImageData: originalGetImageData });\n"
         "                proto.getImageData = function () {\n"
         "                    const imageData = originalGetImageData.apply(this, arguments);\n"
         "                    if (!__wxEnabled()) return imageData;\n"
         "                    const x = Number(arguments[0]) || 0;\n"
         "                    const y = Number(arguments[1]) || 0;\n"
         "                    const width = imageData && imageData.width ? imageData.width : (Number(arguments[2]) || 0);\n"
         "                    const height = imageData && imageData.height ? imageData.height : (Number(arguments[3]) || 0);\n"
         "                    return __wxNoiseImageData(imageData, x, y, width, height);\n"
         "                };\n"
         "\n"
         "                if (typeof proto.measureText === \"function\") {\n"
         "                    const originalMeasureText = proto.measureText;\n"
         "                    proto.measureText = function (text) {\n"
         "                        const result = originalMeasureText.apply(this, arguments);\n"
         "                        if (!__wxEnabled()) return result;\n"
         "                        try {\n"
         "                            const key = [\n"
         "                                text,\n"
         "                                this.font,\n"
         "                                this.textAlign,\n"
         "                                this.textBaseline,\n"
         "                                this.direction,\n"
         "                                result.width\n"
         "                            ].join(\"|\");\n"
         "                            const factor = 1 + (__wxStableUnit(key, 0x6d747874) - 0.5) * 0.002;\n"
         "                            Object.defineProperty(result, \"width\", {\n"
         "                                value: result.width * factor,\n"
         "                                configurable: true\n"
         "                            });\n"
         "                        } catch (_) {}\n"
         "                        return result;\n"
         "                    };\n"
         "                }\n"
         "            }\n"
         "\n"
         "            function __wxOriginalGetImageData(context, x, y, width, height) {\n"
         "                for (let index = 0; index < __wx2DOriginals.length; index++) {\n"
         "                    const entry = __wx2DOriginals[index];\n"
         "                    if (entry.proto && entry.proto.isPrototypeOf(context)) {\n"
         "                        return entry.getImageData.call(context, x, y, width, height);\n"
         "                    }\n"
         "                }\n"
         "                throw new TypeError(\"Fingerprint protection could not resolve the native 2D readback path\");\n"
         "            }\n"
         "\n"
         "            function __wxCreateCanvasLike(source) {\n"
         "                const width = Number(source && source.width) || 0;\n"
         "                const height = Number(source && source.height) || 0;\n"
         "                if (g.OffscreenCanvas && source instanceof g.OffscreenCanvas) {\n"
         "                    return new g.OffscreenCanvas(width, height);\n"
         "                }\n"
         "                if (g.document && typeof g.document.createElement === \"function\") {\n"
         "                    const canvas = g.document.createElement(\"canvas\");\n"
         "                    canvas.width = width;\n"
         "                    canvas.height = height;\n"
         "                    return canvas;\n"
         "                }\n"
         "                if (g.OffscreenCanvas) {\n"
         "                    return new g.OffscreenCanvas(width, height);\n"
         "                }\n"
         "                return null;\n"
         "            }\n"
         "\n"
         "            function __wxNoisyCanvasCopy(source) {\n"
         "                const width = Number(source && source.width) || 0;\n"
         "                const height = Number(source && source.height) || 0;\n"
         "                const copy = __wxCreateCanvasLike(source);\n"
         "                if (!copy) {\n"
         "                    throw new TypeError(\"Fingerprint protection cannot create an isolated canvas copy\");\n"
         "                }\n"
         "                if (width === 0 || height === 0) return copy;\n"
         "                const context = copy.getContext(\"2d\", { willReadFrequently: true });\n"
         "                if (!context) {\n"
         "                    throw new TypeError(\"Fingerprint protection cannot create an isolated 2D context\");\n"
         "                }\n"
         "                context.drawImage(source, 0, 0, width, height);\n"
         "                const imageData = __wxOriginalGetImageData(context, 0, 0, width, height);\n"
         "                __wxNoiseImageData(imageData, 0, 0, width, height);\n"
         "                context.putImageData(imageData, 0, 0);\n"
         "                return copy;\n"
         "            }\n"
         "\n"
         "            function __wxPatchHTMLCanvas() {\n"
         "                if (!g.HTMLCanvasElement || !g.HTMLCanvasElement.prototype) return;\n"
         "                const proto = g.HTMLCanvasElement.prototype;\n"
         "                const originalToDataURL = typeof proto.toDataURL === \"function\" ? proto.toDataURL : null;\n"
         "                const originalToBlob = typeof proto.toBlob === \"function\" ? proto.toBlob : null;\n"
         "                if (originalToDataURL) {\n"
         "                    proto.toDataURL = function () {\n"
         "                        if (!__wxEnabled()) return originalToDataURL.apply(this, arguments);\n"
         "                        if ((Number(this.width) || 0) === 0 || (Number(this.height) || 0) === 0) {\n"
         "                            return originalToDataURL.apply(this, arguments);\n"
         "                        }\n"
         "                        const copy = __wxNoisyCanvasCopy(this);\n"
         "                        return originalToDataURL.apply(copy, arguments);\n"
         "                    };\n"
         "                }\n"
         "                if (originalToBlob) {\n"
         "                    proto.toBlob = function () {\n"
         "                        if (!__wxEnabled()) return originalToBlob.apply(this, arguments);\n"
         "                        if ((Number(this.width) || 0) === 0 || (Number(this.height) || 0) === 0) {\n"
         "                            return originalToBlob.apply(this, arguments);\n"
         "                        }\n"
         "                        const copy = __wxNoisyCanvasCopy(this);\n"
         "                        return originalToBlob.apply(copy, arguments);\n"
         "                    };\n"
         "                }\n"
         "            }\n"
         "\n"
         "            function __wxPatchOffscreenCanvas() {\n"
         "                if (!g.OffscreenCanvas || !g.OffscreenCanvas.prototype) return;\n"
         "                const proto = g.OffscreenCanvas.prototype;\n"
         "                const originalConvertToBlob = typeof proto.convertToBlob === \"function\" ? proto.convertToBlob : null;\n"
         "                const originalTransferToImageBitmap = typeof proto.transferToImageBitmap === \"function\" ? proto.transferToImageBitmap : null;\n"
         "                if (originalConvertToBlob) {\n"
         "                    proto.convertToBlob = function () {\n"
         "                        if (!__wxEnabled()) return originalConvertToBlob.apply(this, arguments);\n"
         "                        const copy = __wxNoisyCanvasCopy(this);\n"
         "                        return originalConvertToBlob.apply(copy, arguments);\n"
         "                    };\n"
         "                }\n"
         "                if (originalTransferToImageBitmap) {\n"
         "                    proto.transferToImageBitmap = function () {\n"
         "                        if (!__wxEnabled()) return originalTransferToImageBitmap.apply(this, arguments);\n"
         "                        const protectedCopy = __wxNoisyCanvasCopy(this);\n"
         "                        if (!(protectedCopy instanceof g.OffscreenCanvas)) {\n"
         "                            throw new TypeError(\"Fingerprint protection requires an OffscreenCanvas transfer copy\");\n"
         "                        }\n"
         "                        const protectedBitmap = originalTransferToImageBitmap.call(protectedCopy);\n"
         "                        try {\n"
         "                            const discardedOriginalBitmap = originalTransferToImageBitmap.apply(this, arguments);\n"
         "                            if (discardedOriginalBitmap && typeof discardedOriginalBitmap.close === \"function\") {\n"
         "                                discardedOriginalBitmap.close();\n"
         "                            }\n"
         "                        } catch (error) {\n"
         "                            if (protectedBitmap && typeof protectedBitmap.close === \"function\") protectedBitmap.close();\n"
         "                            throw error;\n"
         "                        }\n"
         "                        return protectedBitmap;\n"
         "                    };\n"
         "                }\n"
         "            }\n"
         "\n"
         "            function __wxPatchWebGLConstructor(constructorValue, contextVersion) {\n"
         "                if (!constructorValue || !constructorValue.prototype) return;\n"
         "                const proto = constructorValue.prototype;\n"
         "                if (typeof proto.getParameter === \"function\") {\n"
         "                    const originalGetParameter = proto.getParameter;\n"
         "                    proto.getParameter = function (parameter) {\n"
         "                        if (!__wxEnabled()) return originalGetParameter.call(this, parameter);\n"
         "                        if (parameter === 37445 && unmaskedVendor != null) return unmaskedVendor;\n"
         "                        if (parameter === 37446 && unmaskedRenderer != null) return unmaskedRenderer;\n"
         "                        if (parameter === 7936 && webGLVendor != null) return webGLVendor;\n"
         "                        if (parameter === 7937 && webGLRenderer != null) return webGLRenderer;\n"
         "                        if (parameter === 7938 && webGLVersion != null) return webGLVersion;\n"
         "                        if (parameter === 3379 && maxTextureSize != null) return maxTextureSize;\n"
         "                        if (parameter === 34024 && maxRenderbufferSize != null) return maxRenderbufferSize;\n"
         "                        return originalGetParameter.call(this, parameter);\n"
         "                    };\n"
         "                }\n"
         "                if (typeof proto.readPixels === \"function\") {\n"
         "                    const originalReadPixels = proto.readPixels;\n"
         "                    proto.readPixels = function () {\n"
         "                        const result = originalReadPixels.apply(this, arguments);\n"
         "                        if (!__wxEnabled()) return result;\n"
         "                        if (arguments.length !== 7) return result;\n"
         "                        const x = Number(arguments[0]) || 0;\n"
         "                        const y = Number(arguments[1]) || 0;\n"
         "                        const width = Number(arguments[2]) || 0;\n"
         "                        const height = Number(arguments[3]) || 0;\n"
         "                        const format = Number(arguments[4]);\n"
         "                        const type = Number(arguments[5]);\n"
         "                        const pixels = arguments[6];\n"
         "                        if (format !== 6408 || type !== 5121) return result;\n"
         "                        const byteCount = width * height * 4;\n"
         "                        if (width <= 0 || height <= 0 || !Number.isSafeInteger(byteCount) ||\n"
         "                            !pixels || pixels.BYTES_PER_ELEMENT !== 1 ||\n"
         "                            typeof pixels.subarray !== \"function\" || pixels.length < byteCount) {\n"
         "                            return result;\n"
         "                        }\n"
         "                        const view = pixels.subarray(0, byteCount);\n"
         "                        __wxNoiseImageData({ data: view }, x, y, width, height);\n"
         "                        return result;\n"
         "                    };\n"
         "                }\n"
         "                if (typeof proto.getSupportedExtensions === \"function\") {\n"
         "                    const originalGetSupportedExtensions = proto.getSupportedExtensions;\n"
         "                    proto.getSupportedExtensions = function () {\n"
         "                        const extensions = originalGetSupportedExtensions.call(this);\n"
         "                        if (!__wxEnabled()) return extensions;\n"
         "                        return Array.isArray(extensions)\n"
         "                            ? __wxStableSort(extensions, (webGLVersion || contextVersion) === \"WebGL 2.0\" ? 0x77673265 : 0x77673165)\n"
         "                            : extensions;\n"
         "                    };\n"
         "                }\n"
         "            }\n"
         "\n"
         "            function __wxPatchAudio() {\n"
         "                if (g.AnalyserNode && g.AnalyserNode.prototype &&\n"
         "                    typeof g.AnalyserNode.prototype.getFloatFrequencyData === \"function\") {\n"
         "                    const originalGetFloatFrequencyData = g.AnalyserNode.prototype.getFloatFrequencyData;\n"
         "                    g.AnalyserNode.prototype.getFloatFrequencyData = function (array) {\n"
         "                        originalGetFloatFrequencyData.call(this, array);\n"
         "                        if (!__wxEnabled() || !array) return;\n"
         "                        for (let index = 0; index < array.length; index++) {\n"
         "                            const value = Number(array[index]);\n"
         "                            if (!Number.isFinite(value)) continue;\n"
         "                            const key = index + \"|\" + value.toFixed(6);\n"
         "                            array[index] = value + (__wxStableUnit(key, 0x61756466) - 0.5) * 0.1;\n"
         "                        }\n"
         "                    };\n"
         "                }\n"
         "\n"
         "                if (__wxAudioChannelCache && g.AudioBuffer && g.AudioBuffer.prototype &&\n"
         "                    typeof g.AudioBuffer.prototype.getChannelData === \"function\") {\n"
         "                    const originalGetChannelData = g.AudioBuffer.prototype.getChannelData;\n"
         "                    g.AudioBuffer.prototype.getChannelData = function (channel) {\n"
         "                        const source = originalGetChannelData.apply(this, arguments);\n"
         "                        if (!__wxEnabled() || !source || typeof Float32Array !== \"function\") return source;\n"
         "                        let channels = __wxAudioChannelCache.get(this);\n"
         "                        if (!channels) {\n"
         "                            channels = [];\n"
         "                            __wxAudioChannelCache.set(this, channels);\n"
         "                        }\n"
         "                        let copy = channels[channel];\n"
         "                        if (!(copy instanceof Float32Array) || copy.length !== source.length) {\n"
         "                            copy = new Float32Array(source.length);\n"
         "                            channels[channel] = copy;\n"
         "                        }\n"
         "                        copy.set(source);\n"
         "                        const bytes = new Uint8Array(source.buffer, source.byteOffset, source.byteLength);\n"
         "                        const random = __wxCreatePRNG(__wxHashBytes(bytes, baseSeed ^ ((Number(channel) || 0) + 0x61756462)));\n"
         "                        for (let index = 0; index < copy.length; index += 100) {\n"
         "                            copy[index] += (random() - 0.5) * 0.0001;\n"
         "                        }\n"
         "                        return copy;\n"
         "                    };\n"
         "                }\n"
         "            }\n"
         "\n"
         "            function __wxPatchFontQuery() {\n"
         "                const fontSet = g.navigator && g.navigator.fonts;\n"
         "                if (!fontSet || typeof fontSet.query !== \"function\") return;\n"
         "                const originalQuery = fontSet.query;\n"
         "                fontSet.query = function () {\n"
         "                    const result = originalQuery.apply(this, arguments);\n"
         "                    if (!__wxEnabled() || !result || typeof result.then !== \"function\") return result;\n"
         "                    return result.then(function (fonts) {\n"
         "                        return Array.isArray(fonts) ? __wxStableSort(fonts, 0x666f6e74) : fonts;\n"
         "                    });\n"
         "                };\n"
         "            }\n"
         "\n"
         "            function __wxWorkerBootstrapSource() {\n"
         "                return \"(\" + __wxInstallScope.toString() + \")((typeof globalThis!==\\\"undefined\\\"?globalThis:self),\" +\n"
         "                    (baseSeed >>> 0) + \",\" + JSON.stringify(webGLVendor) + \",\" +\n"
         "                    JSON.stringify(webGLRenderer) + \",\" + JSON.stringify(webGLVersion) + \",\" +\n"
         "                    JSON.stringify(unmaskedVendor) + \",\" + JSON.stringify(unmaskedRenderer) + \",\" +\n"
         "                    JSON.stringify(maxTextureSize) + \",\" + JSON.stringify(maxRenderbufferSize) + \",\" +\n"
         "                    JSON.stringify(__wxNoiseRate) + \");\\n\";\n"
         "            }\n"
         "\n"
         "            function __wxAbsoluteWorkerURL(url) {\n"
         "                const text = String(url);\n"
         "                if (typeof g.URL === \"function\") {\n"
         "                    const base = g.location && g.location.href ? g.location.href : undefined;\n"
         "                    return new g.URL(text, base).href;\n"
         "                }\n"
         "                return text;\n"
         "            }\n"
         "\n"
         "            function __wxCreateWorkerWrapperURL(url, options) {\n"
         "                if (typeof g.Blob !== \"function\" || !g.URL ||\n"
         "                    typeof g.URL.createObjectURL !== \"function\") {\n"
         "                    throw new TypeError(\"Fingerprint protection cannot bootstrap this worker context\");\n"
         "                }\n"
         "                const absoluteURL = __wxAbsoluteWorkerURL(url);\n"
         "                const isModule = options && options.type === \"module\";\n"
         "                let source = __wxWorkerBootstrapSource();\n"
         "                if (isModule) {\n"
         "                    source += \"import(\" + JSON.stringify(absoluteURL) + \").catch(function(error){setTimeout(function(){throw error;},0);});\\n\";\n"
         "                } else {\n"
         "                    source += \"importScripts(\" + JSON.stringify(absoluteURL) + \");\\n\";\n"
         "                }\n"
         "                return g.URL.createObjectURL(new g.Blob([source], { type: \"text/javascript\" }));\n"
         "            }\n"
         "\n"
         "            function __wxScheduleWorkerURLRevoke(url) {\n"
         "                if (!g.URL || typeof g.URL.revokeObjectURL !== \"function\") return;\n"
         "                const revoke = function () {\n"
         "                    try { g.URL.revokeObjectURL(url); } catch (_) {}\n"
         "                };\n"
         "                if (typeof g.setTimeout === \"function\") g.setTimeout(revoke, 60000);\n"
         "            }\n"
         "\n"
         "            function __wxPatchWorkerConstructor(propertyName) {\n"
         "                const OriginalWorker = g[propertyName];\n"
         "                if (typeof OriginalWorker !== \"function\") return;\n"
         "                function ProtectedWorker(url, options) {\n"
         "                    if (!__wxEnabled()) {\n"
         "                        return Reflect.construct(OriginalWorker, Array.prototype.slice.call(arguments), new.target || ProtectedWorker);\n"
         "                    }\n"
         "                    const wrapperURL = __wxCreateWorkerWrapperURL(url, options);\n"
         "                    try {\n"
         "                        const args = arguments.length > 1 ? [wrapperURL, options] : [wrapperURL];\n"
         "                        const target = new.target || ProtectedWorker;\n"
         "                        const instance = Reflect.construct(OriginalWorker, args, target);\n"
         "                        __wxScheduleWorkerURLRevoke(wrapperURL);\n"
         "                        return instance;\n"
         "                    } catch (error) {\n"
         "                        try { g.URL.revokeObjectURL(wrapperURL); } catch (_) {}\n"
         "                        throw error;\n"
         "                    }\n"
         "                }\n"
         "                try { Object.setPrototypeOf(ProtectedWorker, OriginalWorker); } catch (_) {}\n"
         "                ProtectedWorker.prototype = OriginalWorker.prototype;\n"
         "                Object.defineProperty(g, propertyName, {\n"
         "                    value: ProtectedWorker,\n"
         "                    configurable: true,\n"
         "                    writable: true\n"
         "                });\n"
         "            }\n"
         "\n"
         "            function __wxFailClosedServiceWorkers() {\n"
         "                const blockedMessage = \"ServiceWorker messaging is blocked while fingerprint protection is active\";\n"
         "                if (g.ServiceWorker && g.ServiceWorker.prototype &&\n"
         "                    typeof g.ServiceWorker.prototype.postMessage === \"function\") {\n"
         "                    const originalPostMessage = g.ServiceWorker.prototype.postMessage;\n"
         "                    try {\n"
         "                        g.ServiceWorker.prototype.postMessage = function () {\n"
         "                            if (!__wxEnabled()) return originalPostMessage.apply(this, arguments);\n"
         "                            throw new TypeError(blockedMessage);\n"
         "                        };\n"
         "                    } catch (_) {}\n"
         "                }\n"
         "                const container = g.navigator && g.navigator.serviceWorker;\n"
         "                if (!container) return;\n"
         "                const proto = Object.getPrototypeOf(container);\n"
         "                if (proto && typeof proto.register === \"function\") {\n"
         "                    const originalRegister = proto.register;\n"
         "                    try {\n"
         "                        proto.register = function () {\n"
         "                            if (!__wxEnabled()) return originalRegister.apply(this, arguments);\n"
         "                            const error = new TypeError(\"ServiceWorker registration is blocked while fingerprint protection is active\");\n"
         "                            return typeof Promise === \"function\" ? Promise.reject(error) : undefined;\n"
         "                        };\n"
         "                    } catch (_) {}\n"
         "                }\n"
         "                if (proto && typeof proto.addEventListener === \"function\") {\n"
         "                    const originalAddEventListener = proto.addEventListener;\n"
         "                    try {\n"
         "                        proto.addEventListener = function (type) {\n"
         "                            if (__wxEnabled() && String(type) === \"message\") throw new TypeError(blockedMessage);\n"
         "                            return originalAddEventListener.apply(this, arguments);\n"
         "                        };\n"
         "                    } catch (_) {}\n"
         "                }\n"
         "                if (proto && typeof proto.startMessages === \"function\") {\n"
         "                    const originalStartMessages = proto.startMessages;\n"
         "                    try {\n"
         "                        proto.startMessages = function () {\n"
         "                            if (!__wxEnabled()) return originalStartMessages.apply(this, arguments);\n"
         "                            throw new TypeError(blockedMessage);\n"
         "                        };\n"
         "                    } catch (_) {}\n"
         "                }\n"
         "                try {\n"
         "                    const originalOnMessage = proto ? Object.getOwnPropertyDescriptor(proto, \"onmessage\") : null;\n"
         "                    Object.defineProperty(container, \"onmessage\", {\n"
         "                        get: function () {\n"
         "                            if (!__wxEnabled() && originalOnMessage && originalOnMessage.get) return originalOnMessage.get.call(this);\n"
         "                            return null;\n"
         "                        },\n"
         "                        set: function (value) {\n"
         "                            if (!__wxEnabled() && originalOnMessage && originalOnMessage.set) return originalOnMessage.set.call(this, value);\n"
         "                            throw new TypeError(blockedMessage);\n"
         "                        },\n"
         "                        configurable: false\n"
         "                    });\n"
         "                } catch (_) {}\n"
         "            }\n"
         "\n"
         "            if (g.CanvasRenderingContext2D && g.CanvasRenderingContext2D.prototype) {\n"
         "                __wxRecord2DPrototype(g.CanvasRenderingContext2D.prototype);\n"
         "            }\n"
         "            if (g.OffscreenCanvas) {\n"
         "                try {\n"
         "                    const probe = new g.OffscreenCanvas(1, 1);\n"
         "                    const probeContext = probe.getContext(\"2d\");\n"
         "                    if (probeContext) __wxRecord2DPrototype(Object.getPrototypeOf(probeContext));\n"
         "                } catch (_) {}\n"
         "            }\n"
         "\n"
         "            __wxPatchHTMLCanvas();\n"
         "            __wxPatchOffscreenCanvas();\n"
         "            __wxPatchWebGLConstructor(g.WebGLRenderingContext, \"WebGL 1.0\");\n"
         "            __wxPatchWebGLConstructor(g.WebGL2RenderingContext, \"WebGL 2.0\");\n"
         "            __wxPatchAudio();\n"
         "            __wxPatchFontQuery();\n"
         "            __wxPatchWorkerConstructor(\"Worker\");\n"
         "            __wxPatchWorkerConstructor(\"SharedWorker\");\n"
         "            __wxFailClosedServiceWorkers();\n"
         "        }\n"
         "\n"
         "        __wxInstallScope(__wxRoot, __WX_BASE_SEED__, __WX_WEBGL_VENDOR_JSON__, __WX_WEBGL_RENDERER_JSON__, __WX_WEBGL_VERSION_JSON__, __WX_UNMASKED_VENDOR_JSON__, __WX_UNMASKED_RENDERER_JSON__, __WX_MAX_TEXTURE_SIZE__, __WX_MAX_RENDERBUFFER_SIZE__, __WX_NOISE_RATE__);\n"
         "    } catch (_) {\n"
         "        __wxInstallMainFailClosed(__wxRoot);\n"
         "    }\n"
         "})();\n";
    script = [script stringByReplacingOccurrencesOfString:@"__WX_BASE_SEED__"
                                               withString:[NSString stringWithFormat:@"%u", seed]];
    script = [script stringByReplacingOccurrencesOfString:@"__WX_NOISE_RATE__"
                                               withString:[NSString stringWithFormat:@"%.6f", noiseRate]];
    script = [script stringByReplacingOccurrencesOfString:@"__WX_WEBGL_VENDOR_JSON__"
                                               withString:webGLVendorLiteral];
    script = [script stringByReplacingOccurrencesOfString:@"__WX_WEBGL_RENDERER_JSON__"
                                               withString:webGLRendererLiteral];
    script = [script stringByReplacingOccurrencesOfString:@"__WX_WEBGL_VERSION_JSON__"
                                               withString:webGLVersionLiteral];
    script = [script stringByReplacingOccurrencesOfString:@"__WX_UNMASKED_VENDOR_JSON__"
                                               withString:unmaskedVendorLiteral];
    script = [script stringByReplacingOccurrencesOfString:@"__WX_UNMASKED_RENDERER_JSON__"
                                               withString:unmaskedRendererLiteral];
    script = [script stringByReplacingOccurrencesOfString:@"__WX_MAX_TEXTURE_SIZE__"
                                               withString:maxTextureSizeLiteral];
    script = [script stringByReplacingOccurrencesOfString:@"__WX_MAX_RENDERBUFFER_SIZE__"
                                               withString:maxRenderbufferSizeLiteral];
    return script;
}

static NSString *PXBuildFingerprintRuntimeUpdateScript(NSString *bundleID, NSString **markerOut) {
    PX_RUNTIME_READ_OPERATION;
    NSDictionary *settings = nil, *deviceIds = nil;
    NSString *marker = nil, *script = nil;
    @try {
        if (markerOut) *markerOut = nil;
        if (!bundleID.length) return nil;
        settings = PXCanvasSettingsDictionary();
        deviceIds = PXReadCurrentDeviceIdsForFingerprint() ?: @{};
        BOOL masterEnabled = PXCanvasMasterEnabled(settings) || PXFullSpoofTestModeEnabled();
        BOOL webKitEnabled = masterEnabled && PXCanvasWebKitScopeEnabled(settings);
        NSInteger level = PXCanvasNoiseLevel(settings);
        CGFloat noiseRate = PXCanvasNoiseIntensityForLevel(level);
        uint32_t seed = PXEffectiveCanvasSeed(bundleID, deviceIds, settings);
        uint32_t nonce = PXCanvasSeedNonce(settings);
        BOOL stableSeed = PXCanvasStableSeedEnabled(settings);
        marker = [NSString stringWithFormat:@"__weaponx_fp_runtime_update__:%d:%ld:%u:%u:%d",
                  webKitEnabled ? 1 : 0, (long)level, nonce, seed, stableSeed ? 1 : 0];
        if (!marker) return nil;
        script = [NSString stringWithFormat:
            @"(function(){try{const g=(typeof globalThis!==\"undefined\"?globalThis:(typeof self!==\"undefined\"?self:this));"
             "if(g&&typeof g.__weaponx_fp_update__===\"function\"){g.__weaponx_fp_update__(%u,%.6f,%@);}}catch(_){}})();/*%@*/",
            seed, noiseRate, webKitEnabled ? @"true" : @"false", marker];
        if (!script) return nil;
        if (markerOut) *markerOut = marker;
        return script;
    } @catch (__unused NSException *exception) {
        return nil;
    } @finally { bundleID = nil; settings = nil; deviceIds = nil; marker = nil; script = nil; }
}

static BOOL shouldProtectBundle(NSString *bundleID) {
    BOOL previous = gCanvasDecisionReading;
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    NSString *ownedID = nil;
    NSDictionary *basis = nil, *latest = nil, *next = nil;
    NSMutableDictionary *mutation = nil;
    id original = nil, winner = nil;
    NSValue *boxed = nil;
#endif
    @try {
        if (previous) return NO;
        gCanvasDecisionReading = YES;
        PX_RUNTIME_READ_OPERATION;
        if (![bundleID isKindOfClass:NSString.class] || !bundleID.length) return NO;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        // Captured policy is already fresh per operation; never consult a TTL
        // map, clock, random provider or global decision cache on this branch.
        return isCanvasFingerprintProtectionEnabledForCurrentApp() || PXFullSpoofTestModeEnabled();
#else
        ownedID = [bundleID copy];
        uint64_t epoch = 0;
        basis = PXCanvasCaptureCache(NO, &epoch); original = basis[ownedID];
        double now = PXCanvasCacheNow();
        PXCanvasDecisionRecord record = {0};
        if (PXCanvasReadDecision(original, &record) && PXCanvasDecisionFresh(now, record))
            return PXCanvasCacheEpochMatches(NO, epoch) ? record.enabled : NO;
        BOOL result = isCanvasFingerprintProtectionEnabledForCurrentApp() || PXFullSpoofTestModeEnabled();
        if (!isfinite(now)) return PXCanvasCacheEpochMatches(NO, epoch) ? result : NO;
        memset(&record, 0, sizeof(record)); record.loadedAt = now; record.enabled = result;
        boxed = [NSValue valueWithBytes:&record objCType:@encode(PXCanvasDecisionRecord)];
        if (!boxed) return NO;
        for (;;) {
            mutation = basis ? [basis mutableCopy] : [NSMutableDictionary dictionary];
            if (!mutation) return NO;
            mutation[ownedID] = boxed; next = [mutation copy];
            if (!next) return NO;
            int outcome = PXCanvasPublishCache(NO, basis, next, epoch);
            if (outcome < 0) return NO;
            if (outcome > 0) return result;
            uint64_t latestEpoch = 0;
            latest = PXCanvasCaptureCache(NO, &latestEpoch);
            if (latestEpoch != epoch) return NO;
            winner = latest[ownedID];
            if (winner && winner != original) {
                PXCanvasDecisionRecord winning = {0};
                if (!PXCanvasReadDecision(winner, &winning) || !PXCanvasDecisionFresh(PXCanvasCacheNow(), winning)) return NO;
                return PXCanvasCacheEpochMatches(NO, epoch) ? winning.enabled : NO;
            }
            // An unrelated key won: merge against its root, retaining the same
            // provider result. This is a contention retry, not a provider poll.
            basis = latest; mutation = nil; next = nil;
        }
#endif
    } @catch (__unused NSException *exception) {
        return NO;
    } @finally {
        bundleID = nil;
#if !defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
        ownedID = nil; basis = nil; latest = nil; next = nil; mutation = nil;
        original = nil; winner = nil; boxed = nil;
#endif
        gCanvasDecisionReading = previous;
    }
}

static NSInteger getNoiseSeedForBundle(NSString *bundleID) {
    BOOL previous = gCanvasSeedReading;
    NSString *ownedID = nil;
    NSDictionary *basis = nil, *latest = nil, *next = nil;
    NSMutableDictionary *mutation = nil;
    NSNumber *cached = nil, *boxed = nil, *winner = nil;
    @try {
        if (previous) return 1;
        gCanvasSeedReading = YES;
        if (![bundleID isKindOfClass:NSString.class] || !bundleID.length) return 1;
        ownedID = [bundleID copy];
        // Retry one observed seed reset; repeated reset storms use the existing
        // neutral fallback 1 without publishing a pre-reset candidate.
        for (NSUInteger resetAttempt = 0; resetAttempt < 2; resetAttempt++) {
            uint64_t epoch = 0;
            basis = PXCanvasCaptureCache(YES, &epoch); cached = basis[ownedID];
            if (cached) {
                if (![cached isKindOfClass:NSNumber.class]) return 1;
                NSInteger value = [cached integerValue];
                if (PXCanvasCacheEpochMatches(YES, epoch)) return value;
                continue;
            }
            NSInteger candidate = arc4random_uniform(1000000) + 1;
            boxed = @(candidate);
            if (!boxed) return 1;
            for (;;) {
                mutation = basis ? [basis mutableCopy] : [NSMutableDictionary dictionary];
                if (!mutation) return 1;
                mutation[ownedID] = boxed; next = [mutation copy];
                if (!next) return 1;
                int outcome = PXCanvasPublishCache(YES, basis, next, epoch);
                if (outcome > 0) return candidate;
                if (outcome < 0) break;
                uint64_t latestEpoch = 0;
                latest = PXCanvasCaptureCache(YES, &latestEpoch);
                if (latestEpoch != epoch) break;
                winner = latest[ownedID];
                if (winner) {
                    if (![winner isKindOfClass:NSNumber.class]) return 1;
                    NSInteger value = [winner integerValue];
                    if (PXCanvasCacheEpochMatches(YES, epoch)) return value;
                    break;
                }
                basis = latest; mutation = nil; next = nil;
            }
        }
        return 1;
    } @catch (__unused NSException *exception) {
        return 1;
    } @finally {
        bundleID = nil; ownedID = nil; basis = nil; latest = nil; next = nil; mutation = nil;
        cached = nil; boxed = nil; winner = nil; gCanvasSeedReading = previous;
    }
}

// Add subtle noise to image data based on the same persisted settings used by the JS path.
static void addNoiseToImageData(NSMutableData *imageData, NSString *bundleID) {
    PX_RUNTIME_READ_OPERATION;
    if (!imageData || imageData.length == 0 || !bundleID.length) return;

    NSDictionary *settings = PXCanvasSettingsDictionary();
    CGFloat noiseIntensity = PXCanvasNoiseIntensityForLevel(PXCanvasNoiseLevel(settings));
    if (noiseIntensity <= 0.0) return;

    NSDictionary *deviceIds = PXReadCurrentDeviceIdsForFingerprint();
    uint32_t state = PXEffectiveCanvasSeed(bundleID, deviceIds ?: @{}, settings);
    if (state == 0) state = 1;
    UInt8 *bytes = (UInt8 *)imageData.mutableBytes;
    NSUInteger length = imageData.length;

    // Skip the first 8 bytes (header data) to preserve encoded-image headers.
    NSUInteger startOffset = MIN((NSUInteger)8, length);

    for (NSUInteger i = startOffset; i < length; i++) {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        if ((CGFloat)(state & 0xFFFFu) / 65535.0f < noiseIntensity) {
            state = state * 1664525u + 1013904223u;
            int variation = (int)(state % 3u) - 1;
            int newValue = bytes[i] + variation;
            bytes[i] = (UInt8)MAX(0, MIN(255, newValue));
        }
    }
}

#pragma mark - Shared Document-Start WKUserScript Installation

static BOOL PXUserContentControllerContainsMarker(WKUserContentController *controller, NSString *marker) {
    NSArray *scripts = nil;
    WKUserScript *script = nil;
    NSString *source = nil;
    @try {
        if (!controller || !marker.length) return NO;
        scripts = controller.userScripts;
        for (NSUInteger i = 0; i < scripts.count; i++) {
            script = scripts[i]; source = script.source;
            if ([source containsString:marker]) return YES;
        }
        return NO;
    } @finally { controller = nil; marker = nil; scripts = nil; script = nil; source = nil; }
}

static void PXAddDocumentStartUserScriptIfNeeded(WKUserContentController *controller,
                                                  NSString *source,
                                                  NSString *marker) {
    WKUserScript *script = nil;
    @try {
        if (!controller || !source.length || !marker.length) return;
        if (PXUserContentControllerContainsMarker(controller, marker)) return;
        script = [[WKUserScript alloc] initWithSource:source
                                      injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO];
        [controller addUserScript:script];
    } @finally { controller = nil; source = nil; marker = nil; script = nil; }
}

static char kPXDocumentStartInstallingKey;

static void PXInstallDocumentStartSpoofScripts(WKUserContentController *controller) {
    // The next main-thread getter/construction pass stages synchronously. Never
    // block or enqueue from a background configuration callback.
    if (!controller || ![NSThread isMainThread]) return;
    if (objc_getAssociatedObject(controller, &kPXDocumentStartInstallingKey)) return;
    BOOL entered = NO;
    NSString *bundleID = nil, *screenScript = nil, *fingerprintScript = nil, *runtimeMarker = nil, *runtimeScript = nil;
    NSDictionary *deviceIds = nil;
    @try {
        objc_setAssociatedObject(controller, &kPXDocumentStartInstallingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        entered = YES;
        PX_RUNTIME_READ_OPERATION;
        BOOL hasScreen = PXUserContentControllerContainsMarker(controller,
                                                                @"__weaponx_screen_spoof__");
        BOOL hasFingerprint = PXUserContentControllerContainsMarker(controller,
                                                                     @"__weaponx_fp_spoof__");

        // DeviceSpec owns generation-aware capability deduplication. Always delegate:
        // the legacy marker is compatibility evidence, not an outer installation gate.
        PXInstallDeviceSpecUserScripts(controller);
        PXInstallLocaleTimeZoneUserScript(controller);

        bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (!bundleID.length) return;

        if (!hasScreen && PXDisplayWebScreenSpoofEnabled()) {
            deviceIds = PXReadCurrentDeviceIdsForFingerprint();
            screenScript = deviceIds ? PXBuildWebScreenSpoofScript(deviceIds) : nil;
            PXAddDocumentStartUserScriptIfNeeded(controller,
                                                 screenScript,
                                                 @"__weaponx_screen_spoof__");
        }

        if (!hasFingerprint && shouldProtectBundle(bundleID)) {
            fingerprintScript = PXBuildSeededFingerprintProtectionScript(bundleID);
            PXAddDocumentStartUserScriptIfNeeded(controller,
                                                 fingerprintScript,
                                                 @"__weaponx_fp_spoof__");
            hasFingerprint = PXUserContentControllerContainsMarker(controller, @"__weaponx_fp_spoof__");
        }

        // Once the wrapper has been installed, keep a generation-tagged runtime update
        // script so future navigations receive the latest seed/noise/scope state even
        // though WKUserContentController does not support removing one individual script.
        if (hasFingerprint) {
            runtimeMarker = nil;
            runtimeScript = PXBuildFingerprintRuntimeUpdateScript(bundleID, &runtimeMarker);
            PXAddDocumentStartUserScriptIfNeeded(controller, runtimeScript, runtimeMarker);
        }
    } @finally {
        if (entered) objc_setAssociatedObject(controller, &kPXDocumentStartInstallingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        bundleID = nil; screenScript = nil; fingerprintScript = nil; runtimeMarker = nil; runtimeScript = nil;
        deviceIds = nil; controller = nil;
    }
}

// The scheduler lock protects only a pending bit, never UIKit or providers.
// Running is main-thread-only. A reentrant request gets a fresh queued pass,
// rather than recursively walking with the current operation's captured view.
static os_unfair_lock gCanvasStageScheduleLock = OS_UNFAIR_LOCK_INIT;
static BOOL gCanvasStageQueued, gCanvasStageRunning, gCanvasStageAgain;

static BOOL PXCanvasExchangeStageQueued(BOOL queued) {
    os_unfair_lock_lock(&gCanvasStageScheduleLock);
    BOOL previous = gCanvasStageQueued;
    gCanvasStageQueued = queued;
    os_unfair_lock_unlock(&gCanvasStageScheduleLock);
    return previous;
}

static void PXStageDocumentStartScriptsForExistingWebViews(void);

static void PXQueueCanvasDocumentStartStage(void) {
    // No UI objects or runtime snapshots are captured before execution.
    if (PXCanvasExchangeStageQueued(YES)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        PXCanvasExchangeStageQueued(NO);
        PXStageDocumentStartScriptsForExistingWebViews();
    });
}

static void PXRunCanvasDocumentStartStage(void) {
    if (![NSThread isMainThread] || gCanvasStageRunning) return;
    gCanvasStageRunning = YES;
    UIApplication *application = nil;
    NSArray *windows = nil, *children = nil;
    NSMutableArray *stack = nil;
    NSHashTable *visited = nil;
    UIView *view = nil;
    WKWebViewConfiguration *configuration = nil;
    WKUserContentController *controller = nil;
    @try {
        PX_RUNTIME_READ_OPERATION;
        application = [UIApplication sharedApplication];
        if (!application) return;
        windows = [PXApplicationWindows() copy];
        stack = [NSMutableArray new];
        // Identity, not UIView hash/isEqual:. Strong entries also prevent address
        // reuse if application callbacks detach nodes during this one traversal.
        visited = [NSHashTable hashTableWithOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality];
        if (!stack || !visited) return;
        for (NSUInteger w = 0; w < windows.count; w++) {
            [stack addObject:windows[w]];
            while (stack.count > 0) {
                view = stack.lastObject;
                [stack removeLastObject];
                @try {
                    if (![view isKindOfClass:[UIView class]] || [visited containsObject:view]) continue;
                    [visited addObject:view];
                    @try {
                        if ([view isKindOfClass:[WKWebView class]]) {
                            configuration = [(WKWebView *)view configuration];
                            controller = configuration.userContentController;
                            // Future documents only; never evaluate into a live page.
                            PXInstallDocumentStartSpoofScripts(controller);
                        }
                    } @catch (__unused NSException *exception) {
                        // Optional staging failed for this node. Its children and
                        // other windows can still be staged during this pass.
                    } @finally { controller = nil; configuration = nil; }
                    @try {
                        children = [view.subviews copy];
                        for (NSUInteger i = 0; i < children.count; i++) [stack addObject:children[i]];
                    } @catch (__unused NSException *exception) {
                        // A failed subviews accessor only loses this subtree.
                    } @finally { children = nil; }
                } @finally { view = nil; }
            }
        }
    } @catch (__unused NSException *exception) {
        // Discovery/allocation failure must not escape a notification/GCD callback.
        // Direct construction/getter hooks retain their original exception behavior.
    } @finally {
        controller = nil; configuration = nil; view = nil; children = nil;
        stack = nil; visited = nil; windows = nil; application = nil;
        gCanvasStageRunning = NO;
        if (gCanvasStageAgain) {
            gCanvasStageAgain = NO;
            PXQueueCanvasDocumentStartStage();
        }
    }
}

static void PXStageDocumentStartScriptsForExistingWebViews(void) {
    if ([NSThread isMainThread]) {
        // A nested run loop may consume the pending callback while walking.
        // Defer its replacement until finally; never spin that nested queue.
        if (gCanvasStageRunning) { gCanvasStageAgain = YES; return; }
        PXRunCanvasDocumentStartStage();
        return;
    }
    PXQueueCanvasDocumentStartStage();
}

#pragma mark - WKWebView Configuration Hooks

%hook WKWebViewConfiguration

- (instancetype)init {
    PX_RUNTIME_READ_OPERATION;
    WKWebViewConfiguration *configuration = %orig;
    if (configuration) {
        PXInstallDocumentStartSpoofScripts(configuration.userContentController);
    }
    return configuration;
}

- (WKUserContentController *)userContentController {
    PX_RUNTIME_READ_OPERATION;
    WKUserContentController *controller = %orig;
    PXInstallDocumentStartSpoofScripts(controller);
    return controller;
}

- (void)setUserContentController:(WKUserContentController *)userContentController {
    PX_RUNTIME_READ_OPERATION;
    PXInstallDocumentStartSpoofScripts(userContentController);
    %orig(userContentController);
}

%end

#pragma mark - WKWebView Construction Hook

%hook WKWebView

- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    PX_RUNTIME_READ_OPERATION;
    if (configuration) {
        PXInstallDocumentStartSpoofScripts(configuration.userContentController);
    }
    return %orig(frame, configuration);
}

%end

#pragma mark - WKNativeCanvas Hooks

// Hook WKNativeCanvas data access methods if they exist
%hook WKNativeCanvas

// Method for getting pixel data
- (NSData *)drawingData {
    PX_RUNTIME_READ_OPERATION;
    NSData *originalData = %orig;
    
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    NSDictionary *settings = PXCanvasSettingsDictionary();
    if (!bundleID || !shouldProtectBundle(bundleID) || !PXCanvasNativeScopeEnabled(settings) ||
        PXCanvasNoiseIntensityForLevel(PXCanvasNoiseLevel(settings)) <= 0.0 || !originalData) {
        return originalData;
    }

    // Create a mutable copy to modify
    NSMutableData *modifiedData = [originalData mutableCopy];
    
    // Add noise to the image data
    addNoiseToImageData(modifiedData, bundleID);
    
    return modifiedData;
}

%end

#pragma mark - Notification Handlers

// Refresh settings when profile or settings change
static void refreshSettings(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    PX_RUNTIME_READ_OPERATION;
    NSString *notificationName = nil;
    @try {
        notificationName = (__bridge NSString *)name;
        PXLog(@"[CanvasFingerprint] Received settings notification: %@", notificationName);
        PXInvalidateScopeDecisionCache();
        BOOL rotateSessionSeed = [notificationName isEqualToString:@"com.hydra.tlinkios.resetCanvasNoise"] ||
                                 [notificationName isEqualToString:@"com.hydra.tlinkios.profileChanged"];
        PXInvalidateCanvasCaches(rotateSessionSeed);
        PXStageDocumentStartScriptsForExistingWebViews();
    } @finally { notificationName = nil; }
}

#pragma mark - Constructor

%ctor {
    @autoreleasepool {
        if (!PXBootstrapAllows(PXHookCapabilityWebContent)) return;
        PXFileDebugAIDA64Log("[Canvas.ctor] enter");
        PXLog(@"[CanvasFingerprint] Initializing Canvas Fingerprint Protection hooks");
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        NSString *proc = [NSProcessInfo processInfo].processName;
        PXScopeOptions options = (isCanvasFingerprintProtectionEnabledForCurrentApp() || PXFullSpoofTestModeEnabled() || PXDisplayWebScreenSpoofEnabled() || PXLocaleTimeZoneWebSpoofActive()) ? PXScopeOptionAllowSafariAuthStack : PXScopeOptionNone;
        BOOL allowed = PXProcessIsAllowedForSpoofing(bundleID, proc, options);
        if (allowed && PXIsWebKitHelperProcess(bundleID, proc)) {
            PXFileDebugWebKitTrace(@"Canvas.ctor");
        }
        PXFileDebugAIDA64Log("[Canvas.ctor] scope allowed=%d options=%lu bundle=%s", allowed, (unsigned long)options, bundleID.UTF8String ?: "<nil>");
        if (!allowed) {
            PXLog(@"[CanvasFingerprint] App is not scoped, skipping hook installation");
            return;
        }
        // Register for notifications about profile or settings changes
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            refreshSettings,
            CFSTR("com.hydra.tlinkios.settings.changed"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            refreshSettings,
            CFSTR("com.hydra.tlinkios.profileChanged"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            refreshSettings,
            CFSTR("com.hydra.tlinkios.scopedAppsChanged"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            refreshSettings,
            CFSTR("com.hydra.tlinkios.toggleCanvasFingerprint"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            refreshSettings,
            CFSTR("com.hydra.tlinkios.canvasFingerprintToggleChanged"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            refreshSettings,
            CFSTR("com.hydra.tlinkios.enableCanvasFingerprintProtection"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            refreshSettings,
            CFSTR("com.hydra.tlinkios.disableCanvasFingerprintProtection"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            refreshSettings,
            CFSTR("com.hydra.tlinkios.resetCanvasNoise"),
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
        // Initialize hooks
        PXFileDebugAIDA64Log("[Canvas.ctor] before %%init");
        %init();
        PXFileDebugAIDA64Log("[Canvas.ctor] after %%init exit");
    }
}
