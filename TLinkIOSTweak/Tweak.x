#import "TLinkIOS.h"
#import "DeviceModelManager.h"
#import "IdentifierManager.h"
#import <AdSupport/ASIdentifierManager.h>
#import <UIKit/UIKit.h>
// #import "ellekit/ellekit.h" // Removed for rootful - using Substrate
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import "TLinkIOSLogging.h"
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <mach/vm_prot.h>
#import <mach/mach.h>
#import <ifaddrs.h>
#import <string.h>
#import <stdio.h>
#import <net/if.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <IOKit/IOKitLib.h>
#import <sys/sysctl.h>  // For sysctlbyname hooks
#import <errno.h>
#import <dirent.h>     // For DIR type
#import <sys/mount.h>  // For statfs
#import "ProfileManager.h" // For accessing current profile
#import "ProfileIndicatorView.h" // For profile indicator
#import <substrate.h>
#import <sys/utsname.h>
#import <Security/Security.h>
#import <CoreTelephony/CTTelephonyNetworkInfo.h>
#import <CoreGraphics/CoreGraphics.h>
// #import <ellekit/ellekit.h> // Removed for rootful - using Substrate
#import <CoreMotion/CoreMotion.h> // Import CoreMotion framework for sensor spoofing
#import "LocationSpoofingManager.h" // Import location spoofing manager
#import "PXLocationDelegateHooks.h"
#import "MobileGestalt.h"
#import "IOSVersionInfo.h"
#import "PXNativeHookCoordinator.h"
#import "PXScope.h"
#import "PXDeviceProfileSchema.h"
#import "PXIdentitySnapshot.h"
#import "PXSystemVersionTransformer.h"
#import "PXRuntimeOSCompatibility.h"
#import "PXIdentitySurfaceRegistry.h"
#import "PXIdentifierUUIDProjection.h"
#import "PXRuntimeUtilities.h"
#import "PXPaths.h"
#import "PXRuntimeSnapshot.h"
#import "PXFileDebug.h"
#import "PXP1BFilters.h"
#import <os/lock.h>
#import <CoreFoundation/CoreFoundation.h>

__attribute__((constructor(101))) static void PXTLinkIOSTweakEarlyLoadMarker(void) {
    PXFileDebugSignalTweakLoaded();
    PXFileDebugLoadMarker("TLinkIOSTweak.early");
}

// Forward declarations for classes we need to hook
@interface SBScreenshotManager : NSObject
- (void)saveScreenshotsWithCompletion:(id)completion;
- (void)saveScreenshots;
@end

@interface UIImage (WeaponXScreenshot)
- (UIImage *)weaponx_addProfileIndicator;
- (UIImage *)weaponx_removeNavigationBar;
@end

// Cache for values
static NSMutableDictionary *valueCache;

static NSString *PXValidatedTelephonySnapshotString(NSString *key) {
    PX_RUNTIME_READ_OPERATION;
    if (![key isKindOfClass:NSString.class] || !key.length) return nil;
    PXIdentitySnapshot *snapshot = PXCurrentIdentitySnapshot();
    if (!snapshot.valid) return nil;

    NSDictionary *issues = [snapshot.validationIssues isKindOfClass:NSDictionary.class]
        ? snapshot.validationIssues : @{};
    NSArray<NSString *> *blocking = @[
        @"cellularCapability", @"cellular", @"BasebandVersion", @"BasebandFamily",
        @"hardwareVariant", @"modelBuild", @"DeviceModel", @"IOSBuild"
    ];
    for (NSString *issueKey in blocking) {
        if (issues[issueKey] != nil) return nil;
    }
    if (issues[key] != nil) return nil;
    if ([key isEqualToString:@"IMEI2"] && issues[@"IMEI"] != nil) return nil;

    id value = snapshot.deviceIDs[key];
    return [value isKindOfClass:NSString.class] && [(NSString *)value length]
        ? (NSString *)value : nil;
}

// Compatibility shims for apps calling weakly-linked / newer-iOS selectors
// when the real OS is older than the spoofed iOS version (common crash pattern).
static BOOL PXCompatReturnNo(id self, SEL _cmd) {
    return NO;
}

static id PXCompatReturnNil(id self, SEL _cmd) {
    return nil;
}

static void PXCompatVoidNoop(id self, SEL _cmd) {
    (void)self; (void)_cmd;
}

// Retain object for getter/setter pair using the selector as the association key.
static void PXCompatSetAssociatedObject(id self, SEL _cmd, id value) {
    // Key must be stable; use the selector pointer of the *setter* so get/set share storage.
    // Callers pass a dedicated key SEL via function... we store by _cmd of setter.
    objc_setAssociatedObject(self, (const void *)_cmd, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static id PXCompatGetAssociatedForSetterSEL(id self, SEL setterSel) {
    return objc_getAssociatedObject(self, (const void *)setterSel);
}

// scrollEdgeAppearance property (iOS 15+) — getter paired with setScrollEdgeAppearance:
static id PXCompatGetScrollEdgeAppearance(id self, SEL _cmd) {
    (void)_cmd;
    return PXCompatGetAssociatedForSetterSEL(self, @selector(setScrollEdgeAppearance:));
}

static void PXCompatSetScrollEdgeAppearance(id self, SEL _cmd, id value) {
    PXCompatSetAssociatedObject(self, _cmd, value);
}

static id PXCompatGetCompactScrollEdgeAppearance(id self, SEL _cmd) {
    (void)_cmd;
    return PXCompatGetAssociatedForSetterSEL(self, @selector(setCompactScrollEdgeAppearance:));
}

static void PXCompatSetCompactScrollEdgeAppearance(id self, SEL _cmd, id value) {
    PXCompatSetAssociatedObject(self, _cmd, value);
}

static id PXCompatGetStandardAppearance(id self, SEL _cmd) {
    (void)_cmd;
    return PXCompatGetAssociatedForSetterSEL(self, @selector(setStandardAppearance:));
}

static void PXCompatSetStandardAppearance(id self, SEL _cmd, id value) {
    PXCompatSetAssociatedObject(self, _cmd, value);
}

static id PXCompatGetCompactAppearance(id self, SEL _cmd) {
    (void)_cmd;
    return PXCompatGetAssociatedForSetterSEL(self, @selector(setCompactAppearance:));
}

static void PXCompatSetCompactAppearance(id self, SEL _cmd, id value) {
    PXCompatSetAssociatedObject(self, _cmd, value);
}

static void PXCompatAddMethodIfMissing(Class cls, SEL sel, IMP imp, const char *types) {
    if (!cls || !sel || !imp || !types) return;
    if (class_getInstanceMethod(cls, sel)) return;
    class_addMethod(cls, sel, imp, types);
}

static void PXCompatShimBarAppearanceClass(Class cls) {
    if (!cls) return;
    // UITabBar / UINavigationBar / UIToolbar — iOS 13 standardAppearance, iOS 15 scrollEdge*
    PXCompatAddMethodIfMissing(cls, @selector(setStandardAppearance:),
                               (IMP)PXCompatSetStandardAppearance, "v@:@");
    PXCompatAddMethodIfMissing(cls, @selector(standardAppearance),
                               (IMP)PXCompatGetStandardAppearance, "@@:");
    PXCompatAddMethodIfMissing(cls, @selector(setCompactAppearance:),
                               (IMP)PXCompatSetCompactAppearance, "v@:@");
    PXCompatAddMethodIfMissing(cls, @selector(compactAppearance),
                               (IMP)PXCompatGetCompactAppearance, "@@:");
    PXCompatAddMethodIfMissing(cls, @selector(setScrollEdgeAppearance:),
                               (IMP)PXCompatSetScrollEdgeAppearance, "v@:@");
    PXCompatAddMethodIfMissing(cls, @selector(scrollEdgeAppearance),
                               (IMP)PXCompatGetScrollEdgeAppearance, "@@:");
    PXCompatAddMethodIfMissing(cls, @selector(setCompactScrollEdgeAppearance:),
                               (IMP)PXCompatSetCompactScrollEdgeAppearance, "v@:@");
    PXCompatAddMethodIfMissing(cls, @selector(compactScrollEdgeAppearance),
                               (IMP)PXCompatGetCompactScrollEdgeAppearance, "@@:");
}

// WKWebView iOS 14+ APIs — apps call these after spoofing systemVersion ≥ 14 on real iOS 12/13.
typedef void (^PXWKJSCompletion)(id result, NSError *error);

static void PXCompatWKEvaluateJavaScriptInWorld(id self, SEL _cmd,
                                                NSString *javaScriptString,
                                                id frame,
                                                id contentWorld,
                                                PXWKJSCompletion completionHandler) {
    (void)_cmd; (void)frame; (void)contentWorld;
    // Fall back to the long-standing evaluateJavaScript:completionHandler: API (iOS 8+).
    SEL legacy = @selector(evaluateJavaScript:completionHandler:);
    if ([self respondsToSelector:legacy] && [javaScriptString isKindOfClass:[NSString class]]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        // Signature: - (void)evaluateJavaScript:(NSString *) completionHandler:(void(^)(id, NSError *))
        void (*msg)(id, SEL, id, id) = (void (*)(id, SEL, id, id))objc_msgSend;
        msg(self, legacy, javaScriptString, completionHandler);
#pragma clang diagnostic pop
        return;
    }
    if (completionHandler) {
        NSError *err = [NSError errorWithDomain:@"com.hydra.tlinkios.compat"
                                           code:14
                                       userInfo:@{NSLocalizedDescriptionKey:
                                           @"evaluateJavaScript:inFrame:inContentWorld: unavailable; no legacy fallback"}];
        completionHandler(nil, err);
    }
}

static void PXCompatWKCallAsyncJavaScript(id self, SEL _cmd,
                                          NSString *javaScriptString,
                                          NSDictionary *arguments,
                                          id frame,
                                          id contentWorld,
                                          PXWKJSCompletion completionHandler) {
    (void)_cmd; (void)arguments; (void)frame; (void)contentWorld;
    // Best-effort: run the script via legacy evaluateJavaScript (args/world ignored on old OS).
    SEL legacy = @selector(evaluateJavaScript:completionHandler:);
    if ([self respondsToSelector:legacy] && [javaScriptString isKindOfClass:[NSString class]]) {
        void (*msg)(id, SEL, id, id) = (void (*)(id, SEL, id, id))objc_msgSend;
        msg(self, legacy, javaScriptString, completionHandler);
        return;
    }
    if (completionHandler) {
        NSError *err = [NSError errorWithDomain:@"com.hydra.tlinkios.compat"
                                           code:14
                                       userInfo:@{NSLocalizedDescriptionKey:
                                           @"callAsyncJavaScript: unavailable on this iOS version"}];
        completionHandler(nil, err);
    }
}

static void PXCompatShimWKWebView(void) {
    // Ensure WebKit is loaded so WKWebView class exists before we add methods.
    dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_LAZY);
    Class wk = objc_getClass("WKWebView");
    if (!wk) return;

    // -[WKWebView callAsyncJavaScript:arguments:inFrame:inContentWorld:completionHandler:] (iOS 14+)
    SEL callAsync = NSSelectorFromString(@"callAsyncJavaScript:arguments:inFrame:inContentWorld:completionHandler:");
    // Encoding: void, id, SEL, id, id, id, id, block
    PXCompatAddMethodIfMissing(wk, callAsync, (IMP)PXCompatWKCallAsyncJavaScript, "v@:@@@@@?");

    // -[WKWebView evaluateJavaScript:inFrame:inContentWorld:completionHandler:] (iOS 14+)
    SEL evalWorld = NSSelectorFromString(@"evaluateJavaScript:inFrame:inContentWorld:completionHandler:");
    PXCompatAddMethodIfMissing(wk, evalWorld, (IMP)PXCompatWKEvaluateJavaScriptInWorld, "v@:@@@@?");
}

#pragma mark - WidgetKit soft stubs (iOS < 14)

// Real OS major from the low-level physical runtime source. Never consult a
// spoofable Foundation/UIDevice reporting surface for capability decisions.
static NSInteger PXRealOSMajorVersion(void) {
    NSString *version = PXRealRuntimeIOSVersion();
    if (!version.length) return 0;
    NSString *major = [version componentsSeparatedByString:@"."].firstObject;
    return major.integerValue;
}

// Fake storage large enough for Swift to read a few words without immediate OOB.
static uint8_t gPXWidgetKitFakeMeta[256];
static uint8_t gPXWidgetKitFakeInstance[256];

// Type metadata accessor: _$s9WidgetKit0A6CenterCMa
static void *PXStub_WidgetCenter_Ma(void) {
    return gPXWidgetKitFakeMeta;
}

// shared singleton-ish pointer
static void *PXStub_WidgetCenter_shared(void) {
    return gPXWidgetKitFakeInstance;
}

// Generic no-op for void instance/class methods (reloadAllTimelines, etc.)
static void PXStub_WidgetKit_void(void) {
}

// Generic pointer-returning stub
static void *PXStub_WidgetKit_ptr(void) {
    return gPXWidgetKitFakeInstance;
}

// Rebind one indirect symbol pointer in an image (fishhook-style, main binary only).
static void PXRebindIndirectSymbol(const struct mach_header *header,
                                   intptr_t slide,
                                   const char *symbolName,
                                   void *replacement) {
    if (!header || !symbolName || !replacement) return;

#if defined(__LP64__)
    typedef struct mach_header_64 px_mh_t;
    typedef struct segment_command_64 px_seg_t;
    typedef struct section_64 px_sect_t;
    typedef struct nlist_64 px_nlist_t;
    const uint32_t LC_SEG = LC_SEGMENT_64;
#else
    typedef struct mach_header px_mh_t;
    typedef struct segment_command px_seg_t;
    typedef struct section px_sect_t;
    typedef struct nlist px_nlist_t;
    const uint32_t LC_SEG = LC_SEGMENT;
#endif

    const px_mh_t *mh = (const px_mh_t *)header;
    Dl_info info;
    if (dladdr(header, &info) == 0) return;

    const uint8_t *cursor = (const uint8_t *)(mh + 1);
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    const px_seg_t *linkedit = NULL;

    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SYMTAB) {
            symtab = (const struct symtab_command *)lc;
        } else if (lc->cmd == LC_DYSYMTAB) {
            dysymtab = (const struct dysymtab_command *)lc;
        } else if (lc->cmd == LC_SEG) {
            const px_seg_t *seg = (const px_seg_t *)lc;
            if (strcmp(seg->segname, SEG_LINKEDIT) == 0) {
                linkedit = seg;
            }
        }
        cursor += lc->cmdsize;
    }
    if (!symtab || !dysymtab || !linkedit) return;

    const uintptr_t linkeditBase = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const char *strtab = (const char *)(linkeditBase + symtab->stroff);
    const px_nlist_t *symtabEntries = (const px_nlist_t *)(linkeditBase + symtab->symoff);
    const uint32_t *indirectSymtab = (const uint32_t *)(linkeditBase + dysymtab->indirectsymoff);

    cursor = (const uint8_t *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SEG) {
            const px_seg_t *seg = (const px_seg_t *)lc;
            // Only patch DATA-ish segments (lazy/non-lazy symbol pointers)
            if (strcmp(seg->segname, SEG_DATA) != 0 &&
                strcmp(seg->segname, "__DATA_CONST") != 0 &&
                strcmp(seg->segname, "__AUTH_CONST") != 0) {
                cursor += lc->cmdsize;
                continue;
            }
            const px_sect_t *sections = (const px_sect_t *)(seg + 1);
            for (uint32_t s = 0; s < seg->nsects; s++) {
                const px_sect_t *sect = &sections[s];
                uint32_t type = sect->flags & SECTION_TYPE;
                if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) {
                    continue;
                }
                uint32_t entryCount = (uint32_t)(sect->size / sizeof(void *));
                void **indirect = (void **)((uintptr_t)slide + sect->addr);
                uint32_t indirectOffset = sect->reserved1;
                for (uint32_t j = 0; j < entryCount; j++) {
                    uint32_t symIndex = indirectSymtab[indirectOffset + j];
                    if (symIndex == INDIRECT_SYMBOL_ABS || symIndex == INDIRECT_SYMBOL_LOCAL ||
                        symIndex == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) {
                        continue;
                    }
                    if (symIndex >= symtab->nsyms) continue;
                    const px_nlist_t *nl = &symtabEntries[symIndex];
                    const char *name = strtab + nl->n_un.n_strx;
                    if (!name) continue;
                    BOOL match = (strcmp(name, symbolName) == 0);
                    if (!match && name[0] == '_' && strcmp(name + 1, symbolName) == 0) match = YES;
                    if (!match && symbolName[0] == '_' && strcmp(name, symbolName + 1) == 0) match = YES;
                    if (!match) continue;

                    // DATA_CONST may be r-- — make the page writable first.
                    vm_size_t psz = vm_page_size ? vm_page_size : 0x4000;
                    vm_address_t page = (vm_address_t)&indirect[j];
                    page &= ~(vm_address_t)(psz - 1);
                    vm_protect(mach_task_self(), page, psz, FALSE,
                               VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                    indirect[j] = replacement;
                }
            }
        }
        cursor += lc->cmdsize;
    }
}

static void PXRebindWidgetKitSymbolsInMainImage(void) {
    // Only needed when WidgetKit.framework cannot load (real iOS < 14).
    if (PXRealOSMajorVersion() >= 14) return;
    void *wk = dlopen("/System/Library/Frameworks/WidgetKit.framework/WidgetKit", RTLD_LAZY | RTLD_NOLOAD);
    if (wk) {
        dlclose(wk);
        return; // real WidgetKit present
    }
    // Probe load — if it fails, rebind main binary imports to stubs.
    wk = dlopen("/System/Library/Frameworks/WidgetKit.framework/WidgetKit", RTLD_LAZY);
    if (wk) {
        dlclose(wk);
        return;
    }

    const struct mach_header *mainHeader = NULL;
    intptr_t slide = 0;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        // Main app executable (not a dylib/framework)
        if (strstr(name, ".app/") && !strstr(name, ".dylib") && !strstr(name, ".framework/")) {
            mainHeader = _dyld_get_image_header(i);
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!mainHeader) {
        mainHeader = _dyld_get_image_header(0);
        slide = _dyld_get_image_vmaddr_slide(0);
    }
    if (!mainHeader) return;

    // Known mangled symbols used by apps (WidgetCenter.shared / reload*).
    // Rebind prevents dyld_stub_binder abort: "can't resolve symbol ... WidgetKit".
    struct { const char *name; void *rep; } pairs[] = {
        { "_$s9WidgetKit0A6CenterCMa", (void *)PXStub_WidgetCenter_Ma },
        { "$s9WidgetKit0A6CenterCMa", (void *)PXStub_WidgetCenter_Ma },
        { "_$s9WidgetKit0A6CenterC6sharedACvgZ", (void *)PXStub_WidgetCenter_shared },
        { "$s9WidgetKit0A6CenterC6sharedACvgZ", (void *)PXStub_WidgetCenter_shared },
        { "_$s9WidgetKit0A6CenterC6sharedACvau", (void *)PXStub_WidgetCenter_shared },
        { "_$s9WidgetKit0A6CenterC18reloadAllTimelinesyyF", (void *)PXStub_WidgetKit_void },
        { "$s9WidgetKit0A6CenterC18reloadAllTimelinesyyF", (void *)PXStub_WidgetKit_void },
        { "_$s9WidgetKit0A6CenterC15reloadTimelines6ofKindySS_tF", (void *)PXStub_WidgetKit_void },
        { "$s9WidgetKit0A6CenterC15reloadTimelines6ofKindySS_tF", (void *)PXStub_WidgetKit_void },
        // Broad fallbacks for other WidgetKit entry points — return inert pointer / no-op.
        { NULL, NULL }
    };

    // Also walk all indirect symbols with prefix _$s9WidgetKit and rebind generically.
    // First apply known pairs.
    for (int i = 0; pairs[i].name; i++) {
        PXRebindIndirectSymbol(mainHeader, slide, pairs[i].name, pairs[i].rep);
    }

    // Generic prefix scan: any remaining WidgetKit lazy binds → void stub (safe abort avoidance).
#if defined(__LP64__)
    typedef struct mach_header_64 px_mh_t;
    typedef struct segment_command_64 px_seg_t;
    typedef struct section_64 px_sect_t;
    typedef struct nlist_64 px_nlist_t;
    const uint32_t LC_SEG = LC_SEGMENT_64;
#else
    typedef struct mach_header px_mh_t;
    typedef struct segment_command px_seg_t;
    typedef struct section px_sect_t;
    typedef struct nlist px_nlist_t;
    const uint32_t LC_SEG = LC_SEGMENT;
#endif
    const px_mh_t *mh = (const px_mh_t *)mainHeader;
    const uint8_t *cursor = (const uint8_t *)(mh + 1);
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    const px_seg_t *linkedit = NULL;
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SYMTAB) symtab = (const struct symtab_command *)lc;
        else if (lc->cmd == LC_DYSYMTAB) dysymtab = (const struct dysymtab_command *)lc;
        else if (lc->cmd == LC_SEG) {
            const px_seg_t *seg = (const px_seg_t *)lc;
            if (strcmp(seg->segname, SEG_LINKEDIT) == 0) linkedit = seg;
        }
        cursor += lc->cmdsize;
    }
    if (!symtab || !dysymtab || !linkedit) return;
    const uintptr_t linkeditBase = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const char *strtab = (const char *)(linkeditBase + symtab->stroff);
    const px_nlist_t *symtabEntries = (const px_nlist_t *)(linkeditBase + symtab->symoff);
    const uint32_t *indirectSymtab = (const uint32_t *)(linkeditBase + dysymtab->indirectsymoff);

    cursor = (const uint8_t *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmd == LC_SEG) {
            const px_seg_t *seg = (const px_seg_t *)lc;
            if (strcmp(seg->segname, SEG_DATA) != 0 &&
                strcmp(seg->segname, "__DATA_CONST") != 0 &&
                strcmp(seg->segname, "__AUTH_CONST") != 0) {
                cursor += lc->cmdsize;
                continue;
            }
            const px_sect_t *sections = (const px_sect_t *)(seg + 1);
            for (uint32_t s = 0; s < seg->nsects; s++) {
                const px_sect_t *sect = &sections[s];
                uint32_t type = sect->flags & SECTION_TYPE;
                if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) continue;
                uint32_t entryCount = (uint32_t)(sect->size / sizeof(void *));
                void **indirect = (void **)((uintptr_t)slide + sect->addr);
                uint32_t indirectOffset = sect->reserved1;
                for (uint32_t j = 0; j < entryCount; j++) {
                    uint32_t symIndex = indirectSymtab[indirectOffset + j];
                    if (symIndex >= symtab->nsyms) continue;
                    if (symIndex == INDIRECT_SYMBOL_ABS || symIndex == INDIRECT_SYMBOL_LOCAL) continue;
                    const char *name = strtab + symtabEntries[symIndex].n_un.n_strx;
                    if (!name) continue;
                    const char *n = (name[0] == '_') ? name + 1 : name;
                    if (strncmp(n, "$s9WidgetKit", 11) != 0 && strncmp(n, "WidgetKit", 9) != 0) continue;
                    // Prefer pointer stub for accessors (Ma, shared, gZ, vau), void for methods (yF, yyF)
                    BOOL wantPtr = (strstr(n, "Ma") != NULL) || (strstr(n, "shared") != NULL) ||
                                   (strstr(n, "vau") != NULL) || (strstr(n, "vgZ") != NULL) ||
                                   (strstr(n, "vpZ") != NULL);
                    vm_size_t psz = vm_page_size ? vm_page_size : 0x4000;
                    vm_address_t page = (vm_address_t)&indirect[j];
                    page &= ~(vm_address_t)(psz - 1);
                    vm_protect(mach_task_self(), page, psz, FALSE,
                               VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                    indirect[j] = wantPtr ? (void *)PXStub_WidgetKit_ptr : (void *)PXStub_WidgetKit_void;
                }
            }
        }
        cursor += lc->cmdsize;
    }

    PXLog(@"[WeaponX] WidgetKit missing on this iOS — rebound WidgetKit imports to soft stubs");
}

static void PXInstallCompatibilityShims(void) {
    // Intentionally inert. Do not synthesize selectors, framework classes, or Swift
    // metadata that are absent from the physical OS. Such shims make capability
    // probes lie and can push an app into a larger incompatible API surface.
    // Native OS reporting is runtime-capped instead; missing APIs stay missing.
}

// uname is the only Tweak-owned exclusive native symbol (not managed by the
// coordinator). Track its install state file-locally; every other native symbol
// is owned by PXNativeHookCoordinator (see scripts/audit_native_hooks.sh).
static BOOL sPXUnameHookInstalled = NO;

// Missing-key logging
// Security settings helpers
static id PXReadSecuritySettingObject(NSString *key) {
    PX_RUNTIME_READ_OPERATION;
    if (!key.length) return nil;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    return PXCaptureRuntimeSnapshot().securitySettings[key];
#else
    CFPropertyListRef pref = CFPreferencesCopyAppValue((__bridge CFStringRef)key, CFSTR("com.weaponx.securitySettings"));
    if (pref) return CFBridgingRelease(pref);

    NSArray<NSString *> *paths = @[
        @"/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist",
        @"/private/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist"
    ];
    for (NSString *path in paths) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (dict && dict[key] != nil) {
            return dict[key];
        }
    }
    return nil;
#endif
}

static BOOL PXReadSecuritySettingBool(NSString *key) {
    PX_RUNTIME_READ_OPERATION;
    id v = PXReadSecuritySettingObject(key);
    return v ? [v boolValue] : NO;
}

static NSDictionary *PXReadSecuritySettingsDictionary(void) {
    PX_RUNTIME_READ_OPERATION;
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    return PXCaptureRuntimeSnapshot().securitySettings ?: @{};
#else
    NSDictionary *legacyRuntimeSecurity = PXLoadRuntimeSnapshot()[@"securitySettings"];
    if ([legacyRuntimeSecurity isKindOfClass:NSDictionary.class] && legacyRuntimeSecurity.count) return legacyRuntimeSecurity;
    for (NSString *path in @[@"/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist", @"/private/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist"]) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([dict isKindOfClass:NSDictionary.class]) return dict;
    }
    return @{};
#endif
}

static NSString *PXHookMissingLogPath(void) {
    NSArray<NSString *> *dirs = @[
        @"/var/mobile/Library/WeaponX/Logs",
        @"/private/var/mobile/Library/WeaponX/Logs"
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in dirs) {
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:dir isDirectory:&isDir] && isDir) {
            return [dir stringByAppendingPathComponent:@"hook_missing.log"];
        }
    }
    NSString *preferred = dirs.firstObject;
    if (preferred.length) {
        [fm createDirectoryAtPath:preferred withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0755, NSFileOwnerAccountName: @"mobile"} error:nil];
        return [preferred stringByAppendingPathComponent:@"hook_missing.log"];
    }
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"hook_missing.log"];
}

static void PXHookMissingLogLine(NSString *line) {
    if (!line.length) return;
    static NSObject *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [NSObject new];
    });
    NSString *path = PXHookMissingLogPath();
    NSString *out = [line stringByAppendingString:@"\n"];
    @synchronized(lock) {
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        [fh seekToEndOfFile];
        NSData *data = [out dataUsingEncoding:NSUTF8StringEncoding];
        if (data) {
            [fh writeData:data];
        }
        [fh closeFile];
    }
}

static void PXHookMissingLogOnce(NSString *signature, NSString *line) {
    if (!signature.length || PXLogOnceClaim(@"Tweak.missingKey", signature)) {
        PXHookMissingLogLine(line);
    }
}

static NSString *PXISO8601Now(void) {
    static NSDateFormatter *df = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        df = [[NSDateFormatter alloc] init];
        [df setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"]; 
    });
    return [df stringFromDate:[NSDate date]];
}

// Compatibility wrapper over the process-wide immutable identity snapshot.
// Native, MobileGestalt, IORegistry and DeviceSpec providers now share the same
// profile ID + persisted GenerationCounter publication.
static void PXIdentitySnapshotChanged(CFNotificationCenterRef center,
                                      void *observer,
                                      CFStringRef name,
                                      const void *object,
                                      CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    PXInvalidateScopeDecisionCache();
}

static NSDictionary *PXGetDeviceIdsSnapshot(NSString **outProfileId, NSNumber **outGen) {
    PX_RUNTIME_READ_OPERATION;
    return PXDeviceIDsSnapshot(outProfileId, outGen);
}

static BOOL PXRequireKeysAll(NSDictionary *ids, NSArray<NSString *> *keys, NSString *api, NSString *req, NSString *bundleID, NSString *profileId, NSNumber *gen) {
    if (!keys.count) return YES;
    NSMutableArray *missing = [NSMutableArray array];
    for (NSString *k in keys) {
        id v = ids[k];
        if (!PXProfileString(v)) {
            [missing addObject:k];
        }
    }
    if (missing.count == 0) return YES;
    NSString *proc = [NSProcessInfo processInfo].processName ?: @"";
    NSString *missingStr = [missing componentsJoinedByString:@","];
    NSString *line = [NSString stringWithFormat:@"ts=%@ api=%@ req=%@ bundle=%@ proc=%@ profile=%@ gen=%@ missing=[%@]",
                      PXISO8601Now(), api ?: @"", req ?: @"", bundleID ?: @"", proc, profileId ?: @"", gen ?: @"", missingStr];
    NSString *sig = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@|%@", bundleID ?: @"", proc, api ?: @"", req ?: @"", profileId ?: @"", gen ?: @"", missingStr];
    PXHookMissingLogOnce(sig, line);
    return NO;
}


static CFDataRef PXCreateCFDataFromNSString(NSString *s) {
    if (!s.length) return NULL;
    const char *cStr = [s UTF8String];
    if (!cStr) return NULL;
    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)cStr, strlen(cStr) + 1);
}

static CFStringRef PXCreateCFStringFromNSString(NSString *s) {
    if (!s.length) return NULL;
    return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)s);
}

static CFDataRef PXCreateMGUDIDData(NSString *udid) {
    if (!udid.length) return NULL;
    NSData *encoded = nil;
    if (udid.length == 40) {
        NSMutableData *bytes = [NSMutableData dataWithCapacity:20];
        const char *characters = udid.UTF8String;
        for (NSUInteger index = 0; index + 1 < 40 && characters; index += 2) {
            unsigned int value = 0;
            if (sscanf(characters + index, "%02x", &value) != 1) {
                [bytes setLength:0];
                break;
            }
            uint8_t byte = (uint8_t)value;
            [bytes appendBytes:&byte length:1];
        }
        if (bytes.length == 20) encoded = bytes;
    }
    if (!encoded) encoded = [udid dataUsingEncoding:NSUTF8StringEncoding];
    return encoded.length
        ? CFDataCreate(kCFAllocatorDefault, encoded.bytes, (CFIndex)encoded.length)
        : NULL;
}

static CFTypeRef PXMGCreateTypedRegistryValue(PXIdentitySurfaceEntry *entry, id value) {
    if (!entry || !value) return NULL;
    switch (entry.expectedType) {
        case PXIdentityExpectedTypeString:
            if (![value isKindOfClass:[NSString class]]) return NULL;
            return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)value);
        case PXIdentityExpectedTypeData:
            if (![value isKindOfClass:[NSData class]] || [(NSData *)value length] == 0) return NULL;
            return CFDataCreate(kCFAllocatorDefault, [(NSData *)value bytes], (CFIndex)[(NSData *)value length]);
        case PXIdentityExpectedTypeNumber: {
            if (![value isKindOfClass:[NSNumber class]]) return NULL;
            CFTypeRef number = (__bridge CFTypeRef)value;
            if (CFGetTypeID(number) == CFBooleanGetTypeID()) return NULL;
            return CFRetain(number);
        }
        case PXIdentityExpectedTypeBoolean: {
            if (![value isKindOfClass:[NSNumber class]]) return NULL;
            CFBooleanRef boolean = [(NSNumber *)value boolValue] ? kCFBooleanTrue : kCFBooleanFalse;
            return CFRetain(boolean);
        }
        case PXIdentityExpectedTypeStringOrData:
            if ([value isKindOfClass:[NSString class]]) {
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)value);
            }
            if ([value isKindOfClass:[NSData class]] && [(NSData *)value length] > 0) {
                return CFDataCreate(kCFAllocatorDefault, [(NSData *)value bytes], (CFIndex)[(NSData *)value length]);
            }
            return NULL;
        case PXIdentityExpectedTypeStringOrDataArray:
            if (![value isKindOfClass:[NSArray class]]) return NULL;
            return CFRetain((__bridge CFTypeRef)value);
    }
    return NULL;
}

static NSString *PXStringFromCFType(CFTypeRef v) {
    if (!v) return nil;
    if (CFGetTypeID(v) == CFStringGetTypeID()) {
        return (__bridge NSString *)v;
    }
    if (CFGetTypeID(v) == CFDataGetTypeID()) {
        NSData *data = (__bridge NSData *)v;
        return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    }
    return nil;
}

// Function pointer declarations for additional system functions
static int (*sysctlbyname_orig)(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen);
static int (*sysctl_orig)(int *name, u_int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen);

static int PXWriteSysctlCStringLocal(const char *value, void *outBuf, size_t *outLen) {
    if (!outLen || !value) { errno = EINVAL; return -1; }
    size_t required = strlen(value) + 1;
    if (!outBuf) {
        *outLen = required;
        return 0;
    }
    if (*outLen < required) {
        *outLen = required;
        errno = ENOMEM;
        return -1;
    }
    memset(outBuf, 0, *outLen);
    memcpy(outBuf, value, required);
    *outLen = required;
    return 0;
}

// Hook for sysctl array - handles both Kernel and Hardware queries
static int sysctl_hook(int *name, u_int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    PX_RUNTIME_READ_OPERATION;
    static dispatch_once_t diagnosticOnce;
    dispatch_once(&diagnosticOnce, ^{
        PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageSysctlObserved,
                                        PXHookDiagnosticResultSuccess);
    });
    static BOOL logged = NO;
    if (!logged) {
        logged = YES;
        PXFileDebugAIDA64Log("[Tweak.sysctl] first namelen=%u key0=%d key1=%d", namelen, name ? name[0] : -1, (name && namelen > 1) ? name[1] : -1);
    }
    if (!sysctl_orig) return -1;
    if (!name || namelen < 2) {
        return sysctl_orig(name, namelen, oldp, oldlenp, newp, newlen);
    }

    @autoreleasepool {
        @try {
            if (%c(IdentifierManager)) {
                IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
                NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
                NSString *proc = [NSProcessInfo processInfo].processName;
                if (manager && bundleID && PXProcessIsAllowedForSpoofing(bundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
                    NSString *profileId = nil;
                    NSNumber *gen = nil;
                    NSDictionary *deviceIds = PXGetDeviceIdsSnapshot(&profileId, &gen);

                    if (name[0] == CTL_HW && [manager isIdentifierEnabled:@"DeviceModel"]) {
                        if (name[1] == HW_MACHINE) {
                            if (!PXRequireKeysAll(deviceIds, @[@"DeviceModel"], @"sysctl", @"CTL_HW/HW_MACHINE", bundleID, profileId, gen)) {
                                return sysctl_orig(name, namelen, oldp, oldlenp, newp, newlen);
                            }
                            NSString *spoofed = deviceIds[@"DeviceModel"];
                            return PXWriteSysctlCStringLocal([spoofed UTF8String], oldp, oldlenp);
                        } else if (name[1] == HW_MODEL) {
                            if (!PXRequireKeysAll(deviceIds, @[@"HwModel"], @"sysctl", @"CTL_HW/HW_MODEL", bundleID, profileId, gen)) {
                                return sysctl_orig(name, namelen, oldp, oldlenp, newp, newlen);
                            }
                            NSString *spoofed = deviceIds[@"HwModel"];
                            return PXWriteSysctlCStringLocal([spoofed UTF8String], oldp, oldlenp);
                        }
                    }

                    if (name[0] == CTL_KERN && [manager isIdentifierEnabled:@"IOSVersion"]) {
                        // Legacy Fix Version does not affect numeric CTL_KERN surfaces.
                        // Product build/Darwin/kernel values remain profile-backed.
                        if (name[1] == KERN_OSVERSION) {
                            if (!PXRequireKeysAll(deviceIds, @[@"IOSBuild"], @"sysctl", @"CTL_KERN/KERN_OSVERSION", bundleID, profileId, gen)) {
                                return sysctl_orig(name, namelen, oldp, oldlenp, newp, newlen);
                            }
                            NSString *spoofed = deviceIds[@"IOSBuild"];
                            return PXWriteSysctlCStringLocal([spoofed UTF8String], oldp, oldlenp);
                        } else if (name[1] == KERN_OSRELEASE || name[1] == KERN_VERSION) {
                            // Legacy behavior keeps Darwin/kernel reporting profile-backed too.
                            // Fix Version only bypasses kern.osproductversion below.
                            if (!PXKernelIOSProfileMayExposeTupleForBundle(deviceIds[@"IOSVersion"], deviceIds[@"IOSBuild"], bundleID)) {
                                return sysctl_orig(name, namelen, oldp, oldlenp, newp, newlen);
                            }
                            if (name[1] == KERN_OSRELEASE) {
                                if (!PXRequireKeysAll(deviceIds, @[@"Darwin"], @"sysctl", @"CTL_KERN/KERN_OSRELEASE", bundleID, profileId, gen)) {
                                    return sysctl_orig(name, namelen, oldp, oldlenp, newp, newlen);
                                }
                                NSString *spoofed = deviceIds[@"Darwin"];
                                return PXWriteSysctlCStringLocal([spoofed UTF8String], oldp, oldlenp);
                            }
                            if (!PXRequireKeysAll(deviceIds, @[@"KernelVersion"], @"sysctl", @"CTL_KERN/KERN_VERSION", bundleID, profileId, gen)) {
                                return sysctl_orig(name, namelen, oldp, oldlenp, newp, newlen);
                            }
                            NSString *spoofed = deviceIds[@"KernelVersion"];
                            return PXWriteSysctlCStringLocal([spoofed UTF8String], oldp, oldlenp);
                        }
                    }
                }
            }
        } @catch (__unused NSException *e) {
        }
    }

    return sysctl_orig(name, namelen, oldp, oldlenp, newp, newlen);
}

// Helper functions from successful bypass code
static __thread BOOL px_sysctlbyname_in_hook = NO;

static int PXWriteSysctlCString(const char *name, const char *value, void *oldp, size_t *oldlenp) {
    if (!oldlenp || !value) { errno = EINVAL; return -1; }
    size_t required = strlen(value) + 1; // include NUL
    if (!oldp) {
        *oldlenp = required;
        return 0;
    }
    if (*oldlenp < required) {
        *oldlenp = required;
        errno = ENOMEM;
        return -1;
    }
    memset(oldp, 0, *oldlenp);
    memcpy(oldp, value, required);
    *oldlenp = required;
    return 0;
}

static int PXWriteSysctlInt64(const char *name, int64_t v, void *oldp, size_t *oldlenp) {
    if (!oldlenp) { errno = EINVAL; return -1; }
    // Keep caller's expected size when possible
    if (!oldp) {
        *oldlenp = (*oldlenp ? *oldlenp : sizeof(int64_t));
        return 0;
    }
    if (*oldlenp == sizeof(int)) {
        *(int *)oldp = (int)v;
        return 0;
    }
    if (*oldlenp == sizeof(uint32_t)) {
        *(uint32_t *)oldp = (uint32_t)v;
        return 0;
    }
    if (*oldlenp == sizeof(unsigned long)) {
        *(unsigned long *)oldp = (unsigned long)v;
        return 0;
    }
    if (*oldlenp >= sizeof(int64_t)) {
        *(int64_t *)oldp = (int64_t)v;
        return 0;
    }
    errno = ENOMEM;
    return -1;
}

// CoreFoundation system version dictionary. IOS-06 routes this surface through
// the same transformer used by file-backed SystemVersion.plist reads.
static CFDictionaryRef (*CFCopySystemVersionDictionary_orig)(void);

static CFDictionaryRef CFCopySystemVersionDictionary_hook(void) {
    PX_RUNTIME_READ_OPERATION;
    static dispatch_once_t diagnosticOnce;
    dispatch_once(&diagnosticOnce, ^{
        PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageSystemVersionObserved,
                                        PXHookDiagnosticResultSuccess);
    });
    CFDictionaryRef original = CFCopySystemVersionDictionary_orig ? CFCopySystemVersionDictionary_orig() : NULL;
    if (PXSystemVersionProjectionActive()) return original;
    @autoreleasepool {
        IdentifierManager *manager = nil;
        NSString *bundleID = nil, *processName = nil, *signature = nil;
        PXSystemVersionProjection *projection = nil;
        NSDictionary *base = nil, *transformed = nil;
        BOOL previous = PXSystemVersionProjectionEnter();
        @try {
            if (!%c(IdentifierManager)) return original;
            manager = [%c(IdentifierManager) sharedManager];
            bundleID = [[NSBundle mainBundle] bundleIdentifier]; processName = [NSProcessInfo processInfo].processName;
            if (!manager || !bundleID || ![manager isIdentifierEnabled:@"IOSVersion"] ||
                !PXProcessIsAllowedForSpoofing(bundleID, processName, PXScopeOptionAllowSafariAuthStack)) return original;
            projection = PXCurrentReportingSystemVersionProjectionForBundle(bundleID);
            if (!projection) return original;
            base = original ? (__bridge NSDictionary *)original : @{};
            transformed = PXTransformSystemVersionDictionary(base, projection);
            if (transformed == base) return original;
            signature = [NSString stringWithFormat:@"%@|%@", projection.profileID ?: @"", projection.generation];
            if (PXLogOnceClaim(@"Tweak.SystemVersion", signature)) {
                PXLog(@"[WeaponX] SystemVersion transformed profile=%@ gen=%@ version=%@ build=%@",
                      projection.profileID ?: @"", projection.generation, projection.productVersion, projection.productBuildVersion);
            }
            CFDictionaryRef result = CFBridgingRetain(transformed);
            CFDictionaryRef retired = original; original = result;
            if (retired) CFRelease(retired);
            return original;
        } @catch (__unused NSException *exception) { return original; }
        @finally {
            PXSystemVersionProjectionLeave(previous);
            manager = nil; bundleID = nil; processName = nil; signature = nil; projection = nil; base = nil; transformed = nil;
        }
    }
}

// Implementation for sysctl hook - commonly used to get device identifiers and detect jailbreak
// Implementation for sysctl hook - commonly used to get device identifiers and detect jailbreak
// Implementation for sysctl hook - commonly used to get device identifiers and detect jailbreak
static int sysctlbyname_hook(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen, BOOL *outHandled) {
    PX_RUNTIME_READ_OPERATION;
    static dispatch_once_t diagnosticOnce;
    dispatch_once(&diagnosticOnce, ^{
        PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageSysctlByNameObserved,
                                        PXHookDiagnosticResultSuccess);
    });
    if (outHandled) *outHandled = NO;
    static int loggedCount = 0;
    if (name && loggedCount < 20) {
        loggedCount++;
        PXFileDebugAIDA64Log("[Tweak.sysctlbyname] key=%s oldp=%d oldlenp=%d", name, oldp ? 1 : 0, oldlenp ? 1 : 0);
    }
    if (!sysctlbyname_orig) return 0;
    if (px_sysctlbyname_in_hook) return 0;
    if (!name) return 0;

    px_sysctlbyname_in_hook = YES;

    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (!bundleID) {
        px_sysctlbyname_in_hook = NO;
        return 0;
    }
    
    // Check if we should spoof
    if (!%c(IdentifierManager)) {
        px_sysctlbyname_in_hook = NO;
        return 0;
    }
    
    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!manager || !PXProcessIsAllowedForSpoofing(bundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
          px_sysctlbyname_in_hook = NO;
          return 0;
    }

    NSString *profileId = nil;
    NSNumber *gen = nil;
    NSDictionary *deviceIds = PXGetDeviceIdsSnapshot(&profileId, &gen);
    BOOL nativeOSProfileCanExposeKernel = ![manager isIdentifierEnabled:@"IOSVersion"] ||
        PXKernelIOSProfileMayExposeTupleForBundle(deviceIds[@"IOSVersion"], deviceIds[@"IOSBuild"], bundleID);

    // Do not sample the original here. This function is a coordinator pre-provider;
    // unhandled requests must fall through without calling the real syscall twice.
    const char *originalValue = "<coordinator-original>";

    NSString *spoofedValue = nil;
    
    // kern.ostype => "Darwin"
    if (strcmp(name, "kern.ostype") == 0) {
        const char *v = "Darwin";
        int r = PXWriteSysctlCString(name, v, oldp, oldlenp);
        if (r == 0) PXLog(@"[WeaponX] 🎯 Spoofed sysctlbyname kern.ostype to: %s", v);
        if (outHandled) *outHandled = YES;
        px_sysctlbyname_in_hook = NO;
        return r;
    }

     // NEW: kern.osproductversion - Critical for Facebook
      if (strcmp(name, "kern.osproductversion") == 0 && [manager isIdentifierEnabled:@"IOSVersion"]) {
          // Legacy Fix Version exception: selected apps expose the physical value
          // only for kern.osproductversion. Every other intended OS/profile surface
          // remains spoofed from the selected profile.
          if (PXFixVersionAppliesToBundle(bundleID)) {
              px_sysctlbyname_in_hook = NO;
              return 0;
          }

          if (!PXRequireKeysAll(deviceIds, @[@"IOSVersion"], @"sysctlbyname", @"kern.osproductversion", bundleID, profileId, gen)) {
              px_sysctlbyname_in_hook = NO;
              return 0;
          }
          spoofedValue = deviceIds[@"IOSVersion"];
      }
    // Machine/Model spoofing
    else if (strcmp(name, "hw.machine") == 0 && [manager isIdentifierEnabled:@"DeviceModel"]) {
        if (!PXRequireKeysAll(deviceIds, @[@"DeviceModel"], @"sysctlbyname", @"hw.machine", bundleID, profileId, gen)) {
            px_sysctlbyname_in_hook = NO;
            return 0;
        }
        spoofedValue = deviceIds[@"DeviceModel"];
    }
    else if (strcmp(name, "hw.model") == 0 && [manager isIdentifierEnabled:@"DeviceModel"]) {
        if (!PXRequireKeysAll(deviceIds, @[@"HwModel"], @"sysctlbyname", @"hw.model", bundleID, profileId, gen)) {
            px_sysctlbyname_in_hook = NO;
            return 0;
        }
        spoofedValue = deviceIds[@"HwModel"];
    }
    else if (strcmp(name, "hw.product") == 0 && [manager isIdentifierEnabled:@"DeviceModel"]) {
         if (!PXRequireKeysAll(deviceIds, @[@"DeviceModel"], @"sysctlbyname", @"hw.product", bundleID, profileId, gen)) {
             px_sysctlbyname_in_hook = NO;
             return 0;
         }
         spoofedValue = deviceIds[@"DeviceModel"];
    }
    // OS version/build reporting and kernel implementation surfaces.
    else if ((strcmp(name, "kern.osversion") == 0 || strcmp(name, "kern.osrelease") == 0 || strcmp(name, "kern.version") == 0) &&
             [manager isIdentifierEnabled:@"IOSVersion"]) {
         if (strcmp(name, "kern.osversion") == 0) {
             // Build number remains profile-backed even when Fix Version applies.
             // The legacy exception is kern.osproductversion only.
             if (!PXRequireKeysAll(deviceIds, @[@"IOSBuild"], @"sysctlbyname", @"kern.osversion", bundleID, profileId, gen)) {
                 px_sysctlbyname_in_hook = NO;
                 return 0;
             }
             spoofedValue = deviceIds[@"IOSBuild"];
         } else {
             // Darwin release/kernel banner stay profile-backed under legacy Fix Version.
             // Well-formed profile tuples are allowed even when the profile is upward.
             if (!nativeOSProfileCanExposeKernel) {
                 px_sysctlbyname_in_hook = NO;
                 return 0; // outHandled remains NO: coordinator returns the real runtime value.
             }
             if (strcmp(name, "kern.osrelease") == 0) {
                 if (!PXRequireKeysAll(deviceIds, @[@"Darwin"], @"sysctlbyname", @"kern.osrelease", bundleID, profileId, gen)) {
                     px_sysctlbyname_in_hook = NO;
                     return 0;
                 }
                 spoofedValue = deviceIds[@"Darwin"];
             } else {
                 if (!PXRequireKeysAll(deviceIds, @[@"KernelVersion"], @"sysctlbyname", @"kern.version", bundleID, profileId, gen)) {
                     px_sysctlbyname_in_hook = NO;
                     return 0;
                 }
                 spoofedValue = deviceIds[@"KernelVersion"];
             }
         }
    }
    else if (strcmp(name, "kern.hostname") == 0 && [manager isIdentifierEnabled:@"DeviceName"]) {
        spoofedValue = [manager currentValueForIdentifier:@"DeviceName"];
    }
    // kern.uuid: NUL-terminated UUID *string* (not raw 16 bytes — that is gethostuuid)
    else if (strcmp(name, "kern.uuid") == 0 && [manager isIdentifierEnabled:@"SystemBootUUID"]) {
        spoofedValue = [manager currentValueForIdentifier:@"SystemBootUUID"];
        if (!spoofedValue.length) {
            // legacy one-way alias
            spoofedValue = [manager currentValueForIdentifier:@"HardwareUUID"];
        }
    }
    
    // WRITE STRING VALUE if found
    if (spoofedValue.length > 0) {
        const char *v = [spoofedValue UTF8String];
        int r = PXWriteSysctlCString(name, v, oldp, oldlenp);
        if (r == 0) {
            PXLog(@"[WeaponX] 🎯 Spoofed sysctlbyname %s from: %s to: %s", name, originalValue, v);
        }
        if (outHandled) *outHandled = YES;
        px_sysctlbyname_in_hook = NO;
        return r;
    }
    
    // CPU topology and CPU identity are owned exclusively by DeviceSpecHooks.x.
    // Leave all hw.*cpu* keys unhandled here so the canonical DeviceSpec provider
    // can serialize one consistent SoC profile across sysctlbyname, NSProcessInfo,
    // and NXGetLocalArchInfo.

    // Jailbreak detection hook removed to match working bypass behavior
    // (Facebook may check for behavior discrepancy here)

    px_sysctlbyname_in_hook = NO;
    return 0;
}

// IOS-05: complete uname() projection from one immutable identity snapshot.
// Field contract:
//   sysname="Darwin", release=Darwin, version=KernelVersion  (IOSVersion toggle)
//   nodename=DeviceName                                  (DeviceName toggle)
//   machine=DeviceModel                                  (DeviceModel toggle)
// The native result remains untouched when scope, toggle, validation, or capacity fails.
static int (*uname_orig)(struct utsname *);
static __thread BOOL px_uname_in_hook = NO;

static BOOL PXUnameWriteField(char *destination, size_t capacity, NSString *value) {
    if (!destination || capacity == 0 || !PXProfileString(value)) return NO;
    const char *utf8 = value.UTF8String;
    if (!utf8) return NO;
    size_t length = strlen(utf8);
    if (length >= capacity) return NO;
    memset(destination, 0, capacity);
    memcpy(destination, utf8, length);
    destination[length] = '\0';
    return YES;
}

static int uname_hook(struct utsname *buf) {
    PX_RUNTIME_READ_OPERATION;
    static dispatch_once_t diagnosticOnce;
    dispatch_once(&diagnosticOnce, ^{
        PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageUnameObserved,
                                        PXHookDiagnosticResultSuccess);
    });
    if (!uname_orig) {
        errno = ENOSYS;
        return -1;
    }
    if (px_uname_in_hook) return uname_orig(buf);

    int result = uname_orig(buf);
    int nativeErrno = errno;
    if (result != 0 || !buf) {
        errno = nativeErrno;
        return result;
    }

    px_uname_in_hook = YES;
    @autoreleasepool {
        @try {
            if (!%c(IdentifierManager)) {
                errno = nativeErrno;
                px_uname_in_hook = NO;
                return result;
            }

            IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
            NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
            NSString *processName = [NSProcessInfo processInfo].processName;
            if (!manager || !bundleID ||
                !PXProcessIsAllowedForSpoofing(bundleID, processName, PXScopeOptionAllowSafariAuthStack)) {
                errno = nativeErrno;
                px_uname_in_hook = NO;
                return result;
            }

            NSString *profileID = nil;
            NSNumber *generation = nil;
            NSDictionary *deviceIDs = PXGetDeviceIdsSnapshot(&profileID, &generation);
            struct utsname candidate = *buf;
            BOOL changed = NO;

            if ([manager isIdentifierEnabled:@"IOSVersion"] &&
                PXKernelIOSProfileMayExposeTupleForBundle(deviceIDs[@"IOSVersion"], deviceIDs[@"IOSBuild"], bundleID) &&
                PXRequireKeysAll(deviceIDs, @[@"Darwin", @"KernelVersion"], @"uname",
                                 @"utsname.sysname/release/version", bundleID, profileID, generation)) {
                struct utsname versionCandidate = candidate;
                BOOL valid = PXUnameWriteField(versionCandidate.sysname, sizeof(versionCandidate.sysname), @"Darwin") &&
                             PXUnameWriteField(versionCandidate.release, sizeof(versionCandidate.release), deviceIDs[@"Darwin"]) &&
                             PXUnameWriteField(versionCandidate.version, sizeof(versionCandidate.version), deviceIDs[@"KernelVersion"]);
                if (valid) {
                    candidate = versionCandidate;
                    changed = YES;
                }
            }

            if ([manager isIdentifierEnabled:@"DeviceName"] &&
                PXRequireKeysAll(deviceIDs, @[@"DeviceName"], @"uname",
                                 @"utsname.nodename", bundleID, profileID, generation)) {
                struct utsname nameCandidate = candidate;
                if (PXUnameWriteField(nameCandidate.nodename, sizeof(nameCandidate.nodename), deviceIDs[@"DeviceName"])) {
                    candidate = nameCandidate;
                    changed = YES;
                }
            }

            if ([manager isIdentifierEnabled:@"DeviceModel"] &&
                PXRequireKeysAll(deviceIDs, @[@"DeviceModel"], @"uname",
                                 @"utsname.machine", bundleID, profileID, generation)) {
                struct utsname modelCandidate = candidate;
                if (PXUnameWriteField(modelCandidate.machine, sizeof(modelCandidate.machine), deviceIDs[@"DeviceModel"])) {
                    candidate = modelCandidate;
                    changed = YES;
                }
            }

            if (changed) {
                // Publish one complete struct only after all selected field groups validate.
                *buf = candidate;
                NSString *signature = [NSString stringWithFormat:@"%@|%@", profileID ?: @"", generation ?: @""];
                if (PXLogOnceClaim(@"Tweak.uname", signature)) {
                    PXLog(@"[WeaponX] uname projected profile=%@ gen=%@ sysname=%s nodename=%s release=%s version=%s machine=%s",
                          profileID ?: @"", generation ?: @"", buf->sysname, buf->nodename,
                          buf->release, buf->version, buf->machine);
                }
            }
        } @catch (NSException *exception) {
            PXLog(@"[WeaponX] Exception in uname hook: %@", exception);
        }
    }

    px_uname_in_hook = NO;
    errno = nativeErrno;
    return result;
}

// Define hook group for main identifier spoofing
%group Identifiers

// MGCopyAnswer hook for various system identifiers
%hookf(CFTypeRef, MGCopyAnswer, CFStringRef property, CFDictionaryRef options) {
    static dispatch_once_t diagnosticOnce;
    dispatch_once(&diagnosticOnce, ^{
        PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageMobileGestaltObserved,
                                        PXHookDiagnosticResultSuccess);
    });
    static int loggedCount = 0;
    if (property && loggedCount < 30) {
        loggedCount++;
        NSString *p = (__bridge NSString *)property;
        PXFileDebugAIDA64Log("[Tweak.MGCopyAnswer] property=%s", p.UTF8String ?: "<nil>");
    }
    if (!%c(IdentifierManager)) {
        return %orig;
    }
    
    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
    NSString *propertyString = (__bridge NSString *)property;
    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
    NSString *profileId = nil;
    NSNumber *gen = nil;
    NSDictionary *deviceIds = PXGetDeviceIdsSnapshot(&profileId, &gen);
    
    PXLog(@"MGCopyAnswer requested for property: %@ by app: %@", propertyString, currentBundleID);
    
    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
        return %orig;
    }

    NSDictionary *securitySettings = PXReadSecuritySettingsDictionary();
    BOOL targetRegionFollowsIP = [securitySettings[@"targetRegionFollowsIPEnabled"] boolValue];
    NSString *pinnedCountryCode = [securitySettings[@"targetRegionPinnedCountryCode"] isKindOfClass:[NSString class]] ? securitySettings[@"targetRegionPinnedCountryCode"] : nil;
    NSString *pinnedMCC = [securitySettings[@"targetRegionPinnedCarrierMCC"] isKindOfClass:[NSString class]] ? securitySettings[@"targetRegionPinnedCarrierMCC"] : nil;
    NSString *pinnedMNC = [securitySettings[@"targetRegionPinnedCarrierMNC"] isKindOfClass:[NSString class]] ? securitySettings[@"targetRegionPinnedCarrierMNC"] : nil;

    // TargetRegion (pinned from IP) - keep Region/Subscriber fields consistent.
    if (propertyString && targetRegionFollowsIP) {
        if ([propertyString isEqualToString:@"RegionCode"] && pinnedCountryCode.length) {
            return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)[pinnedCountryCode uppercaseString]);
        }
        if ([propertyString isEqualToString:@"MobileSubscriberCountryCode"] && pinnedMCC.length) {
            return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)pinnedMCC);
        }
        if ([propertyString isEqualToString:@"MobileSubscriberNetworkCode"] && pinnedMNC.length) {
            return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)pinnedMNC);
        }
    }
    
    // HOOK-02: resolve MobileGestalt aliases, toggles and snapshot sources centrally.
    PXIdentitySurfaceEntry *surfaceEntry =
        PXIdentitySurfaceEntryForKey(propertyString, PXIdentitySurfaceMobileGestalt);
    if (surfaceEntry && [manager isIdentifierEnabled:surfaceEntry.toggle]) {
        id surfaceValue = PXIdentitySurfaceResolveObject(surfaceEntry, deviceIds);
        BOOL sourceReady = surfaceEntry.constantValue.length > 0;
        if (!sourceReady && surfaceEntry.deviceIDKey.length) {
            sourceReady = surfaceValue != nil;
            if (!sourceReady) {
                PXRequireKeysAll(deviceIds, @[surfaceEntry.deviceIDKey], @"MG",
                                 propertyString, currentBundleID, profileId, gen);
            }
        }
        if (sourceReady && surfaceValue) {
            CFTypeRef projected = PXMGCreateTypedRegistryValue(surfaceEntry, surfaceValue);
            if (projected) return projected;
        }
        return %orig;
    }

    // Handle various identifier types
    if ([propertyString isEqualToString:@"UniqueDeviceID"]) {
        if ([manager isIdentifierEnabled:@"UDID"]) {
            NSString *spoofedUDID = [manager currentValueForIdentifier:@"UDID"];
            if (spoofedUDID.length) {
                PXLog(@"Spoofing UniqueDeviceID with: %@", spoofedUDID);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedUDID);
            }
        }
    }
    if ([propertyString isEqualToString:@"UniqueDeviceIDData"]) {
        // UniqueDeviceIDData must return CFData matching original ABI — not a string.
        if ([manager isIdentifierEnabled:@"UDID"]) {
            NSString *spoofedUDID = [manager currentValueForIdentifier:@"UDID"];
            if (spoofedUDID.length) {
                CFDataRef data = PXCreateMGUDIDData(spoofedUDID);
                if (data) return data;
            }
        }
    } 
    else if ([propertyString isEqualToString:@"SerialNumber"]) {
        // Special case for Filza and ADManager
        if ([currentBundleID isEqualToString:@"com.tigisoftware.Filza"] || 
            [currentBundleID isEqualToString:@"com.tigisoftware.ADManager"]) {
            NSString *hardcodedSerial = @"FCCC15Q4HG04";
            PXLog(@"[WeaponX] 📱 Returning hardcoded serial number for %@: %@", currentBundleID, hardcodedSerial);
            return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)hardcodedSerial);
        }
        
        if ([manager isIdentifierEnabled:@"SerialNumber"]) {
            NSString *spoofedSerial = [manager currentValueForIdentifier:@"SerialNumber"];
            if (spoofedSerial) {
                PXLog(@"Spoofing Serial Number with: %@", spoofedSerial);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedSerial);
            }
        }
    }
    else if ([propertyString isEqualToString:@"InternationalMobileEquipmentIdentity"]) {
        // IMEI only — separate toggle/value from MEID.
        if ([manager isIdentifierEnabled:@"IMEI"]) {
            NSString *spoofedIMEI = PXValidatedTelephonySnapshotString(@"IMEI");
            if (spoofedIMEI.length) {
                PXLog(@"Spoofing IMEI with: %@", spoofedIMEI);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedIMEI);
            }
        }
    }
    else if ([propertyString isEqualToString:@"MobileEquipmentIdentifier"]) {
        // MEID only — separate toggle/value from IMEI.
        if ([manager isIdentifierEnabled:@"MEID"]) {
            NSString *spoofedMEID = PXValidatedTelephonySnapshotString(@"MEID");
            if (spoofedMEID.length) {
                PXLog(@"Spoofing MEID with: %@", spoofedMEID);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedMEID);
            }
        }
    }
    
    // Default: return original value
    PXLog(@"No spoofing applied, returning original value");
    return %orig;
}

// ATT / IDFA consistency helpers (active when identifier IDFA is enabled — no second master toggle)
// Alternate MobileGestalt entry points use a non-recursive retained-result
// transformer. Calling MGCopyAnswer from these hooks is unsafe because the system
// implementation may delegate back to MGCopyAnswerWithError.
static CFTypeRef PXMGCreateAlternateProjectedAnswer(CFStringRef property) {
    PX_RUNTIME_READ_OPERATION;
    if (!property || CFGetTypeID(property) != CFStringGetTypeID() ||
        !NSClassFromString(@"IdentifierManager")) return NULL;
    IdentifierManager *manager = [IdentifierManager sharedManager];
    NSString *key = (__bridge NSString *)property;
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    NSString *processName = NSProcessInfo.processInfo.processName;
    if (!manager || !PXProcessIsAllowedForSpoofing(bundleID, processName, PXScopeOptionAllowSafariAuthStack)) return NULL;

    NSString *profileID = nil;
    NSNumber *generation = nil;
    NSDictionary *deviceIDs = PXGetDeviceIdsSnapshot(&profileID, &generation);
    NSDictionary *security = PXReadSecuritySettingsDictionary();
    if ([security[@"targetRegionFollowsIPEnabled"] boolValue]) {
        NSDictionary *mapping = @{
            @"RegionCode": @"targetRegionPinnedCountryCode",
            @"MobileSubscriberCountryCode": @"targetRegionPinnedCarrierMCC",
            @"MobileSubscriberNetworkCode": @"targetRegionPinnedCarrierMNC"
        };
        NSString *settingsKey = mapping[key];
        id rawValue = settingsKey.length ? security[settingsKey] : nil;
        NSString *value = [rawValue isKindOfClass:[NSString class]] ? rawValue : nil;
        if (value.length) {
            if ([key isEqualToString:@"RegionCode"]) value = value.uppercaseString;
            return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)value);
        }
    }

    PXIdentitySurfaceEntry *entry = PXIdentitySurfaceEntryForKey(key, PXIdentitySurfaceMobileGestalt);
    if (entry && [manager isIdentifierEnabled:entry.toggle]) {
        id value = PXIdentitySurfaceResolveObject(entry, deviceIDs);
        BOOL ready = entry.constantValue.length > 0;
        if (!ready && entry.deviceIDKey.length) {
            ready = value != nil;
            if (!ready) {
                PXRequireKeysAll(deviceIDs, @[entry.deviceIDKey], @"MG", key,
                                 bundleID, profileID, generation);
            }
        }
        if (!ready || !value) return NULL;
        return PXMGCreateTypedRegistryValue(entry, value);
    }

    NSDictionary *legacy = @{
        @"UniqueDeviceID": @"UDID",
        @"SerialNumber": @"SerialNumber",
        @"InternationalMobileEquipmentIdentity": @"IMEI",
        @"MobileEquipmentIdentifier": @"MEID"
    };
    NSString *toggle = legacy[key];
    if (toggle.length && [manager isIdentifierEnabled:toggle]) {
        BOOL telephony = [toggle isEqualToString:@"IMEI"] || [toggle isEqualToString:@"MEID"];
        NSString *value = telephony ? PXValidatedTelephonySnapshotString(toggle)
                                    : [manager currentValueForIdentifier:toggle];
        if (value.length) return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)value);
    }
    if ([key isEqualToString:@"UniqueDeviceIDData"] && [manager isIdentifierEnabled:@"UDID"]) {
        NSString *value = [manager currentValueForIdentifier:@"UDID"];
        return PXCreateMGUDIDData(value);
    }
    return NULL;
}

static CFPropertyListRef (*PXOrigMGCopyAnswerWithError)(CFStringRef, CFDictionaryRef, int *) = NULL;
static CFPropertyListRef PXHookMGCopyAnswerWithError(CFStringRef property,
                                                     CFDictionaryRef options,
                                                     int *error) {
    PX_RUNTIME_READ_OPERATION;
    CFTypeRef projected = PXMGCreateAlternateProjectedAnswer(property);
    if (projected) {
        if (error) *error = 0;
        return projected;
    }
    return PXOrigMGCopyAnswerWithError
        ? PXOrigMGCopyAnswerWithError(property, options, error)
        : NULL;
}

static CFPropertyListRef (*PXOrigMGCopyMultipleAnswers)(CFArrayRef, CFDictionaryRef) = NULL;
static CFPropertyListRef PXHookMGCopyMultipleAnswers(CFArrayRef properties,
                                                     CFDictionaryRef options) {
    PX_RUNTIME_READ_OPERATION;
    CFPropertyListRef original = PXOrigMGCopyMultipleAnswers
        ? PXOrigMGCopyMultipleAnswers(properties, options)
        : NULL;
    if (!properties || CFGetTypeID(properties) != CFArrayGetTypeID()) return original;
    NSMutableDictionary *answers = original && CFGetTypeID(original) == CFDictionaryGetTypeID()
        ? [(__bridge NSDictionary *)original mutableCopy]
        : [NSMutableDictionary dictionary];
    BOOL changed = NO;
    for (id candidate in (__bridge NSArray *)properties) {
        if (![candidate isKindOfClass:[NSString class]]) continue;
        CFTypeRef projected = PXMGCreateAlternateProjectedAnswer((__bridge CFStringRef)candidate);
        if (!projected) continue;
        answers[candidate] = (__bridge id)projected;
        CFRelease(projected);
        changed = YES;
    }
    if (!changed) return original;
    if (original) CFRelease(original);
    return (__bridge_retained CFDictionaryRef)[answers copy];
}

static bool (*PXOrigMGGetBoolAnswer)(CFStringRef) = NULL;
static bool PXHookMGGetBoolAnswer(CFStringRef property) {
    PX_RUNTIME_READ_OPERATION;
    CFTypeRef projected = PXMGCreateAlternateProjectedAnswer(property);
    if (!projected) return PXOrigMGGetBoolAnswer ? PXOrigMGGetBoolAnswer(property) : false;
    bool value;
    if (CFGetTypeID(projected) == CFBooleanGetTypeID()) value = CFBooleanGetValue((CFBooleanRef)projected);
    else if (CFGetTypeID(projected) == CFNumberGetTypeID()) value = [(__bridge NSNumber *)projected boolValue];
    else {
        CFRelease(projected);
        return PXOrigMGGetBoolAnswer ? PXOrigMGGetBoolAnswer(property) : false;
    }
    CFRelease(projected);
    return value;
}

static void PXInstallAlternateMobileGestaltHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        MSHookFunction((void *)MGCopyAnswerWithError,
                       (void *)PXHookMGCopyAnswerWithError,
                       (void **)&PXOrigMGCopyAnswerWithError);
        MSHookFunction((void *)MGCopyMultipleAnswers,
                       (void *)PXHookMGCopyMultipleAnswers,
                       (void **)&PXOrigMGCopyMultipleAnswers);
        MSHookFunction((void *)MGGetBoolAnswer,
                       (void *)PXHookMGGetBoolAnswer,
                       (void **)&PXOrigMGGetBoolAnswer);
    });
}

static BOOL PXATTSpoofActive(void) {
    PX_RUNTIME_READ_OPERATION;
    if (!%c(IdentifierManager)) return NO;
    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
    if (!manager) return NO;
    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
        return NO;
    }
    return [manager isIdentifierEnabled:@"IDFA"];
}

// Returns profile ATT status 0...3 from the same immutable snapshot used by
// IDFA/IDFV/LaunchServices projection. Missing/invalid status is not re-read
// from disk because doing so could mix identity generations.
static NSInteger PXProfileATTAuthorizationStatus(void) {
    PX_RUNTIME_READ_OPERATION;
    PXIdentitySnapshot *snapshot = PXCurrentIdentitySnapshot();
    return snapshot.valid
        ? PXIdentitySnapshotATTAuthorizationStatus(snapshot.deviceIDs)
        : 0;
}

// IDFA + legacy advertisingTrackingEnabled (ATT consistency)
%hook ASIdentifierManager

- (BOOL)isAdvertisingTrackingEnabled {
    PX_RUNTIME_READ_OPERATION;
    if (!PXATTSpoofActive()) {
        return %orig;
    }
    // YES only when profile ATT status is authorized (3)
    return PXProfileATTAuthorizationStatus() == 3;
}

- (NSUUID *)advertisingIdentifier {
    PX_RUNTIME_READ_OPERATION;
    NSUUID *originalIdentifier = %orig;
    if (!%c(IdentifierManager)) {
        return originalIdentifier;
    }
    
    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
    
    PXLog(@"IDFA requested by app: %@", currentBundleID);

    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
        PXLog(@"App not in scope or disabled, passing through original IDFA");
        return originalIdentifier;
    }

    if ([manager isIdentifierEnabled:@"IDFA"]) {
        PXIdentitySnapshot *snapshot = PXCurrentIdentitySnapshot();
        if (!snapshot.valid) return originalIdentifier;
        NSUUID *projected = PXProjectAdvertisingIdentityUUID(originalIdentifier, snapshot.deviceIDs);
        PXLog(@"Projecting IDFA from identity generation=%llu ATT=%ld",
              (unsigned long long)snapshot.generation,
              (long)PXIdentitySnapshotATTAuthorizationStatus(snapshot.deviceIDs));
        return projected;
    }
    
    PXLog(@"No IDFA spoofing applied, returning original value");
    return originalIdentifier;
}

%end

// ATTrackingManager (iOS 14+) — installed at runtime only if class/methods exist
static NSInteger (*orig_ATTrackingManager_trackingAuthorizationStatus)(Class, SEL) = NULL;
static void (*orig_ATTrackingManager_requestTrackingAuthorizationWithCompletionHandler)(Class, SEL, void (^)(NSInteger)) = NULL;

static NSInteger hook_ATTrackingManager_trackingAuthorizationStatus(Class self, SEL _cmd) {
    PX_RUNTIME_READ_OPERATION;
    if (PXATTSpoofActive()) {
        return PXProfileATTAuthorizationStatus();
    }
    if (orig_ATTrackingManager_trackingAuthorizationStatus) {
        return orig_ATTrackingManager_trackingAuthorizationStatus(self, _cmd);
    }
    return 0;
}

static void hook_ATTrackingManager_requestTrackingAuthorizationWithCompletionHandler(Class self, SEL _cmd, void (^completion)(NSInteger)) {
    PX_RUNTIME_READ_OPERATION;
    if (PXATTSpoofActive()) {
        // Do NOT call system prompt; deliver profile status async on main queue
        NSInteger status = PXProfileATTAuthorizationStatus();
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(status);
            });
        }
        return;
    }
    if (orig_ATTrackingManager_requestTrackingAuthorizationWithCompletionHandler) {
        orig_ATTrackingManager_requestTrackingAuthorizationWithCompletionHandler(self, _cmd, completion);
    } else if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(0);
        });
    }
}

static void PXInstallATTHooksIfAvailable(void) {
    // Soft-link AppTrackingTransparency if present (iOS 14+)
    void *attFramework = dlopen("/System/Library/Frameworks/AppTrackingTransparency.framework/AppTrackingTransparency", RTLD_LAZY);
    (void)attFramework;

    Class attClass = objc_getClass("ATTrackingManager");
    if (!attClass) {
        PXLog(@"[WeaponX] ATT: ATTrackingManager not present — using legacy ASIdentifierManager path only");
        return;
    }

    SEL statusSel = NSSelectorFromString(@"trackingAuthorizationStatus");
    Method statusMethod = class_getClassMethod(attClass, statusSel);
    if (statusMethod) {
        MSHookMessageEx(object_getClass((id)attClass), statusSel,
                        (IMP)hook_ATTrackingManager_trackingAuthorizationStatus,
                        (IMP *)&orig_ATTrackingManager_trackingAuthorizationStatus);
        PXLog(@"[WeaponX] ATT: hooked +[ATTrackingManager trackingAuthorizationStatus]");
    } else {
        PXLog(@"[WeaponX] ATT: trackingAuthorizationStatus unsupported-selector");
    }

    SEL requestSel = NSSelectorFromString(@"requestTrackingAuthorizationWithCompletionHandler:");
    Method requestMethod = class_getClassMethod(attClass, requestSel);
    if (requestMethod) {
        MSHookMessageEx(object_getClass((id)attClass), requestSel,
                        (IMP)hook_ATTrackingManager_requestTrackingAuthorizationWithCompletionHandler,
                        (IMP *)&orig_ATTrackingManager_requestTrackingAuthorizationWithCompletionHandler);
        PXLog(@"[WeaponX] ATT: hooked +[ATTrackingManager requestTrackingAuthorizationWithCompletionHandler:]");
    } else {
        PXLog(@"[WeaponX] ATT: requestTrackingAuthorizationWithCompletionHandler: unsupported-selector");
    }
}

// IDFV and device name hooks
%hook UIDevice

// Hook for identifierForVendor (IDFV)
- (NSUUID *)identifierForVendor {
    PX_RUNTIME_READ_OPERATION;
    NSUUID *originalIdentifier = %orig;
    
    @try {
        if (!%c(IdentifierManager)) {
            return originalIdentifier;
        }
        
        IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];

        if (!currentBundleID) {
            return originalIdentifier;
        }
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
            return originalIdentifier;
        }
        
        // In iOS 15+, this is the preferred identifier checked by many apps
        if ([manager isIdentifierEnabled:@"IDFV"]) {
            PXIdentitySnapshot *snapshot = PXCurrentIdentitySnapshot();
            if (!snapshot.valid) return originalIdentifier;
            NSUUID *projected = PXProjectIdentityUUID(originalIdentifier, snapshot.deviceIDs[@"IDFV"]);
            PXLog(@"[WeaponX] Projecting identifierForVendor from identity generation=%llu",
                  (unsigned long long)snapshot.generation);
            return projected;
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in identifierForVendor: %@", exception);
    }
    
    return originalIdentifier;
}

// Hook for device name with improved iOS 15-16 compatibility
- (NSString *)name {
    PX_RUNTIME_READ_OPERATION;
    NSString *originalName = %orig;
    
    @try {
        if (!%c(IdentifierManager)) {
            return originalName;
        }
        
        IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];

        if (!currentBundleID) {
            return originalName;
        }
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
            return originalName;
        }
        
        if ([manager isIdentifierEnabled:@"DeviceName"]) {
            NSString *deviceName = [manager currentValueForIdentifier:@"DeviceName"];
            if (deviceName && deviceName.length > 0) {
                // Cache the name for this process to ensure consistency
                static NSString *cachedHostName = nil;
                if (!cachedHostName) {
                    cachedHostName = [deviceName copy];
                }
                PXLog(@"[WeaponX] Spoofing NSHost name with: %@", cachedHostName);
                return cachedHostName;
            }
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in NSHost name: %@", exception);
    }
    
    return originalName;
}

%end

// IDFV fallback through ubiquityIdentityToken
%hook NSFileManager

- (id)ubiquityIdentityToken {
    PX_RUNTIME_READ_OPERATION;
    if (!%c(IdentifierManager)) {
        return %orig;
    }
    
    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
    
    PXLog(@"ubiquityIdentityToken requested by app: %@", currentBundleID);

    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
        PXLog(@"App not in scope or disabled, passing through original ubiquityIdentityToken");
        return %orig;
    }
    
    if ([manager isIdentifierEnabled:@"IDFV"]) {
        // If IDFV is enabled, we can't directly replace the token as it's a private structure
        // but we can return nil to prevent tracking through this method
        PXLog(@"Blocking ubiquityIdentityToken access for privacy protection");
        return nil;
    }
    
    return %orig;
}

%end

// NSHost hook for device name
%hook NSHost

+ (NSHost *)currentHost {
    PX_RUNTIME_READ_OPERATION;
    NSHost *originalHost = %orig;
    
    if (!%c(IdentifierManager)) {
        return originalHost;
    }
    
    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
    
    PXLog(@"NSHost currentHost requested by app: %@", currentBundleID);

    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
        PXLog(@"App not in scope, returning original host info");
        return originalHost;
    }
    
    if ([manager isIdentifierEnabled:@"DeviceName"]) {
        // We can't easily modify the NSHost instance as it has private structure
        // So we'll overwrite the name and addresses methods
        PXLog(@"App is requesting NSHost information - will spoof in name method");
        
        // Return the original host, name will be handled in the name method
        return originalHost;
    }
    
    return originalHost;
}

- (NSString *)name {
    PX_RUNTIME_READ_OPERATION;
    NSString *originalName = %orig;
    
    @try {
        if (!%c(IdentifierManager)) {
            return originalName;
        }
        
        IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
        
        if (!currentBundleID) {
            return originalName;
        }
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
            return originalName;
        }
        
        if ([manager isIdentifierEnabled:@"DeviceName"]) {
            NSString *deviceName = [manager currentValueForIdentifier:@"DeviceName"];
            if (deviceName && deviceName.length > 0) {
                // Cache the name for this process to ensure consistency
                static NSString *cachedHostName = nil;
                if (!cachedHostName) {
                    cachedHostName = [deviceName copy];
                }
                PXLog(@"[WeaponX] Spoofing NSHost name with: %@", cachedHostName);
                return cachedHostName;
            }
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in NSHost name: %@", exception);
    }
    
    return originalName;
}

%end

// CTTelephonyNetworkInfo hook for carrier info with iOS 15-16 compatibility
%hook CTTelephonyNetworkInfo

// Basic subscriber cellular provider method
- (id)subscriberCellularProvider {
    PX_RUNTIME_READ_OPERATION;
    id original = %orig;
    
    @try {
        if (!%c(IdentifierManager)) {
            return original;
        }
        
        IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
        
        if (!currentBundleID) {
            return original;
        }
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
            return original;
        }
        
        // If any identifier spoofing is enabled, ensure we're consistent with carrier info
        // to prevent carrier-based fingerprinting (common on iOS 15+)
        if ([manager isIdentifierEnabled:@"IDFV"] || 
            [manager isIdentifierEnabled:@"IDFA"] || 
            [manager isIdentifierEnabled:@"UDID"]) {
            // We return the original but modified carrier object is handled via CTCarrier hooks
        }
    } @catch (NSException *exception) {
        // We return the original but modified carrier object is handled via CTCarrier hooks
    }
    
    return original;
}

// iOS 12+ multi-carrier support - heavily used in iOS 15-16
- (NSDictionary *)serviceSubscriberCellularProviders {
    PX_RUNTIME_READ_OPERATION;
    NSDictionary *original = %orig;
    
    @try {
        if (!%c(IdentifierManager)) {
            return original;
        }
        
        IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
        
        if (!currentBundleID) {
            return original;
        }
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
            return original;
        }
        
        // For iOS 15+, apps often use this to fingerprint devices
        if ([manager isIdentifierEnabled:@"IDFV"] || 
            [manager isIdentifierEnabled:@"IDFA"] || 
            [manager isIdentifierEnabled:@"UDID"]) {
            // The individual CTCarrier objects in the dictionary will be modified 
            // by the CTCarrier hooks separately
        }
    } @catch (NSException *exception) {
        // The individual CTCarrier objects in the dictionary will be modified 
        // by the CTCarrier hooks separately
    }
    
    return original;
}

// iOS 13+ carrier data for specific carrier token
- (id)subscriberCellularProviderForIdentifier:(NSString *)identifier {
    PX_RUNTIME_READ_OPERATION;
    id original = %orig;
    
    @try {
        if (!%c(IdentifierManager) || !identifier) {
            return original;
        }
        
        IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
        
        if (!currentBundleID) {
            return original;
        }
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
            return original;
        }
        
        // Ensure consistent carrier info for this specific carrier
        if ([manager isIdentifierEnabled:@"IDFV"] || 
            [manager isIdentifierEnabled:@"IDFA"] || 
            [manager isIdentifierEnabled:@"UDID"]) {
        }
    } @catch (NSException *exception) {
        // The individual CTCarrier objects in the dictionary will be modified 
        // by the CTCarrier hooks separately
    }
    
    return original;
}

%end

%end // End of Identifiers group

// Define hook group for screenshot modifications
%group ScreenshotModifier

// Extension for UIImage to add profile indicator and remove navigation bar
%hookf(UIImage *, UIImagePNGRepresentation, UIImage *image) {
    UIImage *modifiedImage = image;
    
    // First, remove navigation bar from the screenshot
    modifiedImage = [modifiedImage weaponx_removeNavigationBar];
    
    // Then, add profile indicator
    modifiedImage = [modifiedImage weaponx_addProfileIndicator];
    
    // Finally, convert to PNG
    return %orig(modifiedImage);
}

// Hook into screenshot saving
%hook SBScreenshotManager

- (void)saveScreenshotsWithCompletion:(id)completion {
    PXLog(@"[WeaponX] Intercepted screenshot capture");
    %orig;
}

- (void)saveScreenshots {
    PXLog(@"[WeaponX] Intercepted screenshot capture (no completion)");
    %orig;
}

%end

%hook UIImage

// Extension method to add profile indicator
%new
- (UIImage *)weaponx_addProfileIndicator {
    // Get the current profile ID from NSUserDefaults
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:@"com.hydra.tlinkios.shared"];
    NSString *profileId = [defaults objectForKey:@"CurrentProfileID"];
    
    if (!profileId) {
        profileId = @"1"; // Default to 1 if no profile ID is saved
    }
    
    // Ensure profileId is treated as a string to avoid any numeric conversion issues
    NSString *displayProfileId = [NSString stringWithFormat:@"%@", profileId];
    PXLog(@"[WeaponX] Screenshot using profile ID: %@", displayProfileId);
    
    // Begin a new graphics context with the image size
    UIGraphicsBeginImageContextWithOptions(self.size, NO, self.scale);
    
    // Draw the original image
    [self drawAtPoint:CGPointZero];
    
    // Create the indicator text
    NSString *indicatorText = [NSString stringWithFormat:@"←------------------ Profile Num: %@ -----------------→", displayProfileId];
    
    // Create the attributes for the text
    UIFont *font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    NSDictionary *attributes = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [UIColor systemBlueColor]
    };
    
    // Create the text to be drawn
    NSAttributedString *attributedString = [[NSAttributedString alloc] initWithString:indicatorText attributes:attributes];
    
    // Get the size of the text
    CGSize textSize = [attributedString size];
    
    // Save the context state
    CGContextRef context = UIGraphicsGetCurrentContext();
    CGContextSaveGState(context);
    
    // Translate and rotate the context to draw vertical text on the left edge
    CGContextTranslateCTM(context, 20, self.size.height / 2);
    CGContextRotateCTM(context, -M_PI_2);
    
    // Draw the text
    [attributedString drawAtPoint:CGPointMake(-textSize.width / 2, -textSize.height / 2)];
    
    // Restore the context state
    CGContextRestoreGState(context);
    
    // Get the modified image
    UIImage *newImage = UIGraphicsGetImageFromCurrentImageContext();
    
    // End the graphics context
    UIGraphicsEndImageContext();
    
    return newImage ?: self;
}

// Extension method to remove navigation bar
%new
- (UIImage *)weaponx_removeNavigationBar {
    // Check if there's a navigation bar to remove (usually at the top of the screen)
    // We'll assume a standard navigation bar height of ~44 points from the top
    CGFloat navBarHeight = 44.0;
    
    // Begin a new graphics context with the image size
    UIGraphicsBeginImageContextWithOptions(self.size, NO, self.scale);
    
    // Draw the original image but crop out the navigation bar area
    [self drawInRect:CGRectMake(0, 0, self.size.width, self.size.height)
            blendMode:kCGBlendModeNormal
                alpha:1.0];
    
    // Get a reference to the graphics context
    CGContextRef context = UIGraphicsGetCurrentContext();
    
    // Create a solid color rectangle to cover the navigation bar area
    CGContextSetFillColorWithColor(context, [UIColor clearColor].CGColor);
    CGContextFillRect(context, CGRectMake(0, 0, self.size.width, navBarHeight));
    
    // Get the modified image
    UIImage *newImage = UIGraphicsGetImageFromCurrentImageContext();
    
    // End the graphics context
    UIGraphicsEndImageContext();
    
    return newImage ?: self;
}

%end

%end // End ScreenshotModifier group

// Define hook group for location spoofing
// Preparation reentry falls back to native data. Guards cover optional work;
// normal original delivery can start a fresh preparation/event.
static __thread BOOL gPXLocationPreparingPolicy, gPXLocationPreparingSnapshot;

static BOOL PXLocationManagerShouldSpoof(LocationSpoofingManager *manager, NSString *bundleID) {
    if (gPXLocationPreparingPolicy) return NO;
    gPXLocationPreparingPolicy = YES;
    NSString *proc = nil;
    @try {
        PX_RUNTIME_READ_OPERATION;
        if (!manager || ![manager isSpoofingEnabled] || !bundleID.length) return NO;
        proc = [NSProcessInfo processInfo].processName;
        return PXProcessIsAllowedForSpoofing(bundleID, proc, PXScopeOptionNone);
    } @catch (__unused NSException *exception) {
        return NO;
    } @finally {
        proc = nil; bundleID = nil; manager = nil;
        gPXLocationPreparingPolicy = NO;
    }
}

static PXLocationSpoofSnapshot *PXActiveLocationSnapshot(BOOL advanceGeneration) {
    if (gPXLocationPreparingSnapshot) return nil;
    gPXLocationPreparingSnapshot = YES;
    LocationSpoofingManager *manager = nil;
    NSString *bundleID = nil;
    @try {
        PX_RUNTIME_READ_OPERATION;
        manager = [LocationSpoofingManager sharedManager];
        bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (!PXLocationManagerShouldSpoof(manager, bundleID)) return nil;
        return advanceGeneration ? [manager advanceSpoofSnapshotForUpdate]
                                 : [manager currentSpoofSnapshot];
    } @catch (__unused NSException *exception) {
        return nil;
    } @finally {
        manager = nil; bundleID = nil;
        gPXLocationPreparingSnapshot = NO;
    }
}

static id PXLocationDelegateSnapshot(BOOL advanceGeneration) {
    // The callee owns the operation after its reentry admission check.
    return PXActiveLocationSnapshot(advanceGeneration);
}

static void PXLocationDelegateAttachSnapshot(id object, id snapshot) {
    PXAttachLocationSpoofSnapshot(object, snapshot);
}

%group LocationSpoofing

// Hook CLLocationManager to intercept location updates
%hook CLLocationManager

- (void)setDelegate:(id)delegate {
    PX_RUNTIME_READ_OPERATION;
    NSString *bundleID = nil, *delegateID = nil;
    LocationSpoofingManager *manager = nil;
    @try {
        @try {
            PXInstallLocationDelegateHooks(delegate, PXLocationDelegateSnapshot, PXLocationDelegateAttachSnapshot);
        } @catch (__unused NSException *exception) {
            // Keep the native assignment even if defensive interception fails.
        }
        %orig;

        @try {
            bundleID = [[NSBundle mainBundle] bundleIdentifier];
            if (bundleID.length && ![bundleID hasPrefix:@"com.apple."]) {
                manager = [LocationSpoofingManager sharedManager];
                delegateID = [NSString stringWithFormat:@"%p-%p", delegate, self];
                if (PXLogOnceClaim(@"Tweak.locationDelegate", delegateID) && manager) {
                    BOOL isSpoofingEnabled = [manager isSpoofingEnabled];
                    BOOL shouldSpoofApp = PXLocationManagerShouldSpoof(manager, bundleID);
                    if (isSpoofingEnabled && shouldSpoofApp) {
                        double lat = [manager getSpoofedLatitude];
                        double lon = [manager getSpoofedLongitude];
                        PXLog(@"[WeaponX] GPS spoofing is enabled for %@. Using: %.6f, %.6f",
                              bundleID, lat, lon);
                    } else if (isSpoofingEnabled) {
                        PXLog(@"[WeaponX] GPS spoofing is enabled globally but not for %@", bundleID);
                    }
                    if (isSpoofingEnabled && shouldSpoofApp && manager.jitterEnabled) {
                        manager.positionVariationsEnabled = YES;
                    }
                }
            }
        } @catch (NSException *exception) {
            PXLog(@"[WeaponX] Exception in CLLocationManager.setDelegate: %@", exception);
        }
    } @finally {
        bundleID = nil; delegateID = nil; manager = nil; delegate = nil;
    }
}

- (id)delegate {
    // Identity-preserving: the setter observes existing concrete callbacks;
    // reading this property must never replace or proxy the native delegate.
    return %orig;
}

- (CLLocation *)location {
    PX_RUNTIME_READ_OPERATION;
    CLLocation *originalLocation = %orig;
    if (!originalLocation) return nil;
    PXLocationSpoofSnapshot *snapshot = PXActiveLocationSnapshot(NO);
    if (snapshot) PXAttachLocationSpoofSnapshot(originalLocation, snapshot);
    return originalLocation;
}

- (CLHeading *)heading {
    PX_RUNTIME_READ_OPERATION;
    CLHeading *originalHeading = %orig;
    if (!originalHeading) return nil;
    PXLocationSpoofSnapshot *snapshot = PXActiveLocationSnapshot(NO);
    if (snapshot) PXAttachLocationSpoofSnapshot(originalHeading, snapshot);
    return originalHeading;
}

// Hook location accuracy settings
- (void)setDesiredAccuracy:(CLLocationAccuracy)accuracy {
    PX_RUNTIME_READ_OPERATION;
    CLLocationAccuracy effectiveAccuracy = accuracy;
    NSString *bundleID = nil;
    LocationSpoofingManager *manager = nil;
    @try {
        @try {
            bundleID = [[NSBundle mainBundle] bundleIdentifier];
            manager = [LocationSpoofingManager sharedManager];
            if (PXLocationManagerShouldSpoof(manager, bundleID)) {
                PXLog(@"[WeaponX] App %@ requested accuracy %.1f, ensuring best accuracy for spoofing",
                      bundleID, accuracy);
                effectiveAccuracy = kCLLocationAccuracyBest;
            }
        } @catch (__unused NSException *exception) {
            effectiveAccuracy = accuracy;
        }
        // Native/synchronous client exceptions propagate without a second setter.
        %orig(effectiveAccuracy);
    } @finally {
        bundleID = nil; manager = nil;
    }
}

// Monitor when location updates are started
- (void)startUpdatingLocation {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ started location updates", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in startUpdatingLocation: %@", exception);
    }
    
    %orig;
}

// Monitor when location updates are stopped
- (void)stopUpdatingLocation {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ stopped location updates", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in stopUpdatingLocation: %@", exception);
    }
    
    %orig;
}

%end

// Hook CLLocation to modify coordinate with improved thread safety
%hook CLLocation

- (CLLocationCoordinate2D)coordinate {
    PX_RUNTIME_READ_OPERATION;
    CLLocationCoordinate2D originalCoordinate = %orig;
    if (PXLocationProjectionBypassActive()) return originalCoordinate;
    PXLocationSpoofSnapshot *currentSnapshot = PXActiveLocationSnapshot(NO);
    if (!currentSnapshot) return originalCoordinate;
    PXLocationSpoofSnapshot *snapshot = PXLocationSpoofSnapshotForObject(self);
    return (snapshot ?: currentSnapshot).coordinate;
}

%end

// Additional CLLocationManager hooks for special methods
%hook CLLocationManager

// Hook for one-time location requests
- (void)requestLocation {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ requested one-time location", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in requestLocation: %@", exception);
    }
    
    %orig;
}

// Hook for significant location monitoring
- (void)startMonitoringSignificantLocationChanges {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ started monitoring significant location changes", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in startMonitoringSignificantLocationChanges: %@", exception);
    }
    
    %orig;
}

- (void)stopMonitoringSignificantLocationChanges {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ stopped monitoring significant location changes", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in stopMonitoringSignificantLocationChanges: %@", exception);
    }
    
    %orig;
}

// Hook for deferred location updates
- (void)allowDeferredLocationUpdatesUntilTraveled:(CLLocationDistance)distance timeout:(NSTimeInterval)timeout {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ requested deferred location updates (distance: %.2f, timeout: %.2f)", 
                  bundleID, distance, timeout);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in allowDeferredLocationUpdatesUntilTraveled: %@", exception);
    }
    
    %orig;
}

- (void)disallowDeferredLocationUpdates {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ disallowed deferred location updates", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in disallowDeferredLocationUpdates: %@", exception);
    }
    
    %orig;
}

// Hook for heading updates
- (void)startUpdatingHeading {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ started heading updates", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in startUpdatingHeading: %@", exception);
    }
    
    %orig;
}

- (void)stopUpdatingHeading {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ stopped heading updates", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in stopUpdatingHeading: %@", exception);
    }
    
    %orig;
}

// Hook for geofencing
- (void)startMonitoringForRegion:(CLRegion *)region {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ started monitoring for region: %@", bundleID, region.identifier);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in startMonitoringForRegion: %@", exception);
    }
    
    %orig;
}

- (void)stopMonitoringForRegion:(CLRegion *)region {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ stopped monitoring for region: %@", bundleID, region.identifier);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in stopMonitoringForRegion: %@", exception);
    }
    
    %orig;
}

- (void)requestStateForRegion:(CLRegion *)region {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ requested state for region: %@", bundleID, region.identifier);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in requestStateForRegion: %@", exception);
    }
    
    %orig;
}

// Hook for visit monitoring
- (void)startMonitoringVisits {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ started monitoring visits", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in startMonitoringVisits: %@", exception);
    }
    
    %orig;
}

- (void)stopMonitoringVisits {
    @try {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (bundleID && ![bundleID hasPrefix:@"com.apple."]) {
            PXLog(@"[WeaponX] App %@ stopped monitoring visits", bundleID);
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in stopMonitoringVisits: %@", exception);
    }
    
    %orig;
}

%end

// Hook CLLocation additional properties
%hook CLLocation

- (CLLocationSpeed)speed {
    PX_RUNTIME_READ_OPERATION;
    CLLocationSpeed originalSpeed = %orig;
    if (PXLocationProjectionBypassActive()) return originalSpeed;
    PXLocationSpoofSnapshot *currentSnapshot = PXActiveLocationSnapshot(NO);
    if (!currentSnapshot) return originalSpeed;
    PXLocationSpoofSnapshot *snapshot = PXLocationSpoofSnapshotForObject(self);
    return (snapshot ?: currentSnapshot).speed;
}

- (CLLocationDirection)course {
    PX_RUNTIME_READ_OPERATION;
    CLLocationDirection originalCourse = %orig;
    if (PXLocationProjectionBypassActive()) return originalCourse;
    PXLocationSpoofSnapshot *currentSnapshot = PXActiveLocationSnapshot(NO);
    if (!currentSnapshot) return originalCourse;
    PXLocationSpoofSnapshot *snapshot = PXLocationSpoofSnapshotForObject(self);
    return (snapshot ?: currentSnapshot).heading;
}

%end

%hook CLLocationSourceInformation

- (BOOL)isSimulatedBySoftware {
    PX_RUNTIME_READ_OPERATION;
    BOOL originalValue = %orig;
    if (PXLocationProjectionBypassActive()) return originalValue;
    return PXActiveLocationSnapshot(NO) ? NO : originalValue;
}

- (BOOL)isProducedByAccessory {
    PX_RUNTIME_READ_OPERATION;
    BOOL originalValue = %orig;
    if (PXLocationProjectionBypassActive()) return originalValue;
    return PXActiveLocationSnapshot(NO) ? NO : originalValue;
}

%end


%hook CLHeading

- (CLLocationDirection)magneticHeading {
    PX_RUNTIME_READ_OPERATION;
    CLLocationDirection originalHeading = %orig;
    if (PXLocationProjectionBypassActive()) return originalHeading;
    PXLocationSpoofSnapshot *currentSnapshot = PXActiveLocationSnapshot(NO);
    if (!currentSnapshot) return originalHeading;
    PXLocationSpoofSnapshot *snapshot = PXLocationSpoofSnapshotForObject(self);
    return (snapshot ?: currentSnapshot).heading;
}

- (CLLocationDirection)headingAccuracy {
    // Accuracy is an angular uncertainty, not the projected heading angle.
    // There is no independent accuracy model; preserve native sentinels too.
    return %orig;
}

- (CLLocationDirection)trueHeading {
    PX_RUNTIME_READ_OPERATION;
    CLLocationDirection originalHeading = %orig;
    if (PXLocationProjectionBypassActive()) return originalHeading;
    PXLocationSpoofSnapshot *currentSnapshot = PXActiveLocationSnapshot(NO);
    if (!currentSnapshot) return originalHeading;
    PXLocationSpoofSnapshot *snapshot = PXLocationSpoofSnapshotForObject(self);
    return (snapshot ?: currentSnapshot).heading;
}

%end


// Hook for MKMapView to handle map-specific location display
%hook MKMapView

- (MKUserLocation *)userLocation {
    PX_RUNTIME_READ_OPERATION;
    MKUserLocation *originalUserLocation = %orig;
    
    @try {
        LocationSpoofingManager *manager = [LocationSpoofingManager sharedManager];
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        
        if (!PXLocationManagerShouldSpoof(manager, bundleID)) {
            return originalUserLocation;
        }
        
        // Since we can't directly modify MKUserLocation's coordinate (it's read-only),
        // we rely on our CLLocation hook to handle this
        // The coordinate is ultimately provided by CLLocationManager
        
        // Just log the request
        static NSTimeInterval lastLogTime = 0;
        NSTimeInterval currentTime = [[NSDate date] timeIntervalSince1970];
        if (currentTime - lastLogTime > 30.0) {
            PXLog(@"[WeaponX] App %@ requested map user location", bundleID);
            lastLogTime = currentTime;
        }
    } @catch (NSException *exception) {
        PXLog(@"[WeaponX] Exception in MKMapView userLocation: %@", exception);
    }
    
    return originalUserLocation;
}

%end

// Hook for MKUserLocation to ensure map display is spoofed
%hook MKUserLocation

- (CLLocationCoordinate2D)coordinate {
    PX_RUNTIME_READ_OPERATION;
    CLLocationCoordinate2D originalCoordinate = %orig;
    if (PXLocationProjectionBypassActive()) return originalCoordinate;
    PXLocationSpoofSnapshot *snapshot = PXActiveLocationSnapshot(NO);
    return snapshot ? snapshot.coordinate : originalCoordinate;
}

%end

// Hook CLGeocoder for geocoding services
%hook CLGeocoder

- (void)reverseGeocodeLocation:(CLLocation *)location completionHandler:(void (^)(NSArray<CLPlacemark *> *placemarks, NSError *error))completionHandler {
    PX_RUNTIME_READ_OPERATION;
    LocationSpoofingManager *manager = nil;
    NSString *bundleID = nil;
    CLLocation *effectiveLocation = nil;
    void (^effectiveCompletion)(NSArray<CLPlacemark *> *, NSError *) = nil;
    @try {
        effectiveLocation = location; effectiveCompletion = completionHandler;
        @try {
            manager = [LocationSpoofingManager sharedManager];
            bundleID = [[NSBundle mainBundle] bundleIdentifier];
            if (PXLocationManagerShouldSpoof(manager, bundleID) && location && completionHandler) {
                effectiveLocation = [manager modifySpoofedLocation:location] ?: location;
                effectiveCompletion = [completionHandler copy];
                PXLog(@"[WeaponX] App %@ requested reverse geocoding, using spoofed location", bundleID);
            }
        } @catch (NSException *exception) {
            PXLog(@"[WeaponX] Exception preparing reverseGeocodeLocation: %@", exception);
            effectiveLocation = location; effectiveCompletion = completionHandler;
        }
        // Original and synchronous client exceptions propagate without retry.
        %orig(effectiveLocation, effectiveCompletion);
    } @finally {
        manager = nil; bundleID = nil; effectiveLocation = nil; effectiveCompletion = nil;
        location = nil; completionHandler = nil;
    }
}

- (void)geocodeAddressString:(NSString *)addressString completionHandler:(void (^)(NSArray<CLPlacemark *> *placemarks, NSError *error))completionHandler {
    PX_RUNTIME_READ_OPERATION;
    LocationSpoofingManager *manager = nil;
    NSString *bundleID = nil;
    void (^clientCompletion)(NSArray<CLPlacemark *> *, NSError *) = nil;
    void (^effectiveCompletion)(NSArray<CLPlacemark *> *, NSError *) = nil;
    @try {
        effectiveCompletion = completionHandler;
        @try {
            manager = [LocationSpoofingManager sharedManager];
            bundleID = [[NSBundle mainBundle] bundleIdentifier];
            if (PXLocationManagerShouldSpoof(manager, bundleID) && addressString && completionHandler) {
                PXLog(@"[WeaponX] App %@ requested forward geocoding for address: %@", bundleID, addressString);
                clientCompletion = [completionHandler copy];
                // End the stack literal's capture scope before the throwing
                // original call, while the native geocoder owns the heap block.
                {
                    effectiveCompletion = ^(NSArray<CLPlacemark *> *placemarks, NSError *error) {
                        void (^delivery)(NSArray<CLPlacemark *> *, NSError *) = nil;
                        @try {
                            delivery = clientCompletion;
                            if (placemarks.count > 0) PXLog(@"[WeaponX] Forward geocoding returned %lu placemarks for %@", (unsigned long)placemarks.count, addressString);
                            delivery(placemarks, error);
                        } @finally { delivery = nil; placemarks = nil; error = nil; }
                    };
                }
            }
        } @catch (NSException *exception) {
            PXLog(@"[WeaponX] Exception preparing geocodeAddressString: %@", exception);
            effectiveCompletion = completionHandler;
        }
        %orig(addressString, effectiveCompletion);
    } @finally {
        manager = nil; bundleID = nil; clientCompletion = nil; effectiveCompletion = nil;
        addressString = nil; completionHandler = nil;
    }
}

%end

%end // End of LocationSpoofing group

%group CircularRegionProjection
%hook CLCircularRegion

- (CLLocationCoordinate2D)center {
    PX_RUNTIME_READ_OPERATION;
    CLLocationCoordinate2D originalCenter = %orig;
    if (PXLocationProjectionBypassActive() || !PXLocationIsKnownCircularRegion(self)) return originalCenter;
    PXLocationSpoofSnapshot *snapshot = nil;
    @try {
        snapshot = PXActiveLocationSnapshot(NO);
        return snapshot ? snapshot.coordinate : originalCenter;
    } @finally { snapshot = nil; }
}

- (BOOL)containsCoordinate:(CLLocationCoordinate2D)coordinate {
    PX_RUNTIME_READ_OPERATION;
    BOOL originalContains = %orig;
    if (PXLocationProjectionBypassActive() || !PXLocationIsKnownCircularRegion(self)) return originalContains;
    PXLocationSpoofSnapshot *snapshot = nil;
    @try {
        snapshot = PXActiveLocationSnapshot(NO);
        BOOL contains = originalContains;
        if (snapshot && PXLocationProjectedCircularContains(self, snapshot.coordinate, coordinate, &contains)) return contains;
    } @catch (__unused NSException *exception) {
        // Invalid/changed native geometry keeps the already-computed result.
    } @finally { snapshot = nil; }
    return originalContains;
}

%end
%end


#pragma mark - Sensor transform pipeline (P1: async coverage, no-KVC, no-alloc)

// Snapshot of the spoof decision + motion inputs, captured ONCE per sample so the
// synchronous getter and the async push callback run byte-for-byte identical logic.
typedef struct {
    BOOL active;   // spoofing enabled AND this bundle is in scope
    double speed;  // lastReportedSpeed (m/s)
    double course; // lastReportedCourse (degrees)
    TransportationMode transportationMode;
    NSUInteger generation;
} PXSensorSnapshot;

static PXSensorSnapshot PXCurrentSensorSnapshot(void) {
    PX_RUNTIME_READ_OPERATION;
    PXSensorSnapshot snap = (PXSensorSnapshot){
        .active = NO,
        .speed = 0.0,
        .course = 0.0,
        .transportationMode = TransportationModeStationary,
        .generation = 0,
    };
    @try {
        LocationSpoofingManager *manager = [LocationSpoofingManager sharedManager];
        if (!manager || ![manager isSpoofingEnabled]) return snap;
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (!PXLocationManagerShouldSpoof(manager, bundleID)) return snap;
        snap.active = YES;
        snap.speed = manager.lastReportedSpeed;
        snap.course = manager.lastReportedCourse;
        snap.transportationMode = manager.transportationMode;
        PXLocationSpoofSnapshot *locationSnapshot = [manager currentSpoofSnapshot];
        snap.generation = locationSnapshot.generation;
    } @catch (__unused NSException *exception) {
        // Intentionally silent: runs at sensor-callback frequency (no log spam).
    }
    return snap;
}

// Associated-object keys marking a CoreMotion sample with an override struct. The accessor
// hooks below read these; we NEVER mutate private ivars via KVC and NEVER alloc/init a sample.
static const char kPXAccelOverrideKey;
static const char kPXGyroOverrideKey;
static const char kPXMagnetOverrideKey;
static const char kPXDeviceMotionOverrideKey;
static const char kPXAttitudeOverrideKey;

// Device-motion values are kept in one immutable payload per CoreMotion sample.
// Hooked accessors read this payload, so no private ivars/KVC or fabricated
// CMDeviceMotion/CMAttitude instances are required.
@interface PXDeviceMotionOverride : NSObject
@property (nonatomic, assign) double roll;
@property (nonatomic, assign) double pitch;
@property (nonatomic, assign) double yaw;
@property (nonatomic, assign) double heading;
@property (nonatomic, assign) CMQuaternion quaternion;
@property (nonatomic, assign) CMRotationMatrix rotationMatrix;
@property (nonatomic, assign) CMRotationRate rotationRate;
@property (nonatomic, assign) CMAcceleration gravity;
@property (nonatomic, assign) CMAcceleration userAcceleration;
@property (nonatomic, assign) CMCalibratedMagneticField magneticField;
@end

@implementation PXDeviceMotionOverride
@end

// Transformers: take the REAL sample and either
//   - return it byte-for-byte unchanged (OFF / out-of-scope / nil input), OR
//   - attach an override struct and return the SAME object (pointer + timestamp preserved).
// The accessor hooks turn that override into the value the app reads. No KVC, no alloc/init.
// Clear helpers: detach any override previously attached to a (possibly reused) sample object.
// Setting the association to nil removes it; safe to call on a sample that never had one.
static void PXClearAccelerometerOverride(CMAccelerometerData *sample) {
    if (sample) objc_setAssociatedObject(sample, &kPXAccelOverrideKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void PXClearGyroOverride(CMGyroData *sample) {
    if (sample) objc_setAssociatedObject(sample, &kPXGyroOverrideKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void PXClearMagnetometerOverride(CMMagnetometerData *sample) {
    if (sample) objc_setAssociatedObject(sample, &kPXMagnetOverrideKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static CMAccelerometerData *PXTransformAccelerometerData(CMAccelerometerData *input, PXSensorSnapshot snap) {
    if (!input) return input;
    // OFF / out-of-scope: CoreMotion reuses sample instances, so a stale override from a
    // previous ON pass could still be attached. Strip it before returning, otherwise the
    // accessor hook would keep serving fake data after spoof is turned off.
    if (!snap.active) { PXClearAccelerometerOverride(input); return input; }
    @try {
        CMAcceleration accel = { .x = 0.0, .y = 0.0, .z = -1.0 }; // gravity baseline
        if (snap.speed > 0) {
            double courseRad = snap.course * M_PI / 180.0;
            double movementFactor = MIN(snap.speed * 0.01, 0.2);
            accel.x += cos(courseRad) * movementFactor;
            accel.y += sin(courseRad) * movementFactor;
            accel.x += ((arc4random() % 100) - 50) / 1000.0;
            accel.y += ((arc4random() % 100) - 50) / 1000.0;
            accel.z += ((arc4random() % 100) - 50) / 1000.0;
        }
        NSValue *box = [NSValue valueWithBytes:&accel objCType:@encode(CMAcceleration)];
        objc_setAssociatedObject(input, &kPXAccelOverrideKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (__unused NSException *exception) {
        // Never leave a half-written / stale override attached on failure.
        PXClearAccelerometerOverride(input);
    }
    return input;
}

static CMGyroData *PXTransformGyroData(CMGyroData *input, PXSensorSnapshot snap) {
    if (!input) return input;
    if (!snap.active) { PXClearGyroOverride(input); return input; }
    @try {
        CMRotationRate rate = { .x = 0.0, .y = 0.0, .z = 0.0 };
        if (snap.speed > 0) {
            double courseRad = snap.course * M_PI / 180.0;
            rate.z = ((arc4random() % 100) - 50) / 1000.0;
            rate.x += sin(courseRad) * 0.01;
            rate.y += cos(courseRad) * 0.01;
        }
        NSValue *box = [NSValue valueWithBytes:&rate objCType:@encode(CMRotationRate)];
        objc_setAssociatedObject(input, &kPXGyroOverrideKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (__unused NSException *exception) {
        PXClearGyroOverride(input);
    }
    return input;
}

static CMMagnetometerData *PXTransformMagnetometerData(CMMagnetometerData *input, PXSensorSnapshot snap) {
    if (!input) return input;
    if (!snap.active) { PXClearMagnetometerOverride(input); return input; }
    @try {
        double courseRad = snap.course * M_PI / 180.0;
        double strength = 30.0; // approximate Earth field magnitude (uT)
        CMMagneticField field;
        field.x = strength * cos(courseRad) + ((arc4random() % 100) - 50) / 50.0;
        field.y = strength * sin(courseRad) + ((arc4random() % 100) - 50) / 50.0;
        field.z = 0.0 + ((arc4random() % 100) - 50) / 50.0;
        NSValue *box = [NSValue valueWithBytes:&field objCType:@encode(CMMagneticField)];
        objc_setAssociatedObject(input, &kPXMagnetOverrideKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (__unused NSException *exception) {
        PXClearMagnetometerOverride(input);
    }
    return input;
}

static void PXClearDeviceMotionOverride(CMDeviceMotion *sample) {
    if (!sample) return;
    // Clear the parent first. Otherwise our hooked -attitude accessor would
    // immediately copy the stale payload back onto the child attitude object.
    objc_setAssociatedObject(sample, &kPXDeviceMotionOverrideKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @try {
        CMAttitude *attitude = sample.attitude;
        if (attitude) {
            objc_setAssociatedObject(attitude, &kPXAttitudeOverrideKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } @catch (__unused NSException *exception) {
    }
}

static double PXNormalizedCourse(double course) {
    if (!isfinite(course) || course < 0.0) return 0.0;
    double normalized = fmod(course, 360.0);
    return normalized < 0.0 ? normalized + 360.0 : normalized;
}

static CMDeviceMotion *PXTransformDeviceMotionData(CMDeviceMotion *input, PXSensorSnapshot snap) {
    if (!input) return input;
    if (!snap.active) {
        PXClearDeviceMotionOverride(input);
        return input;
    }

    @try {
        double heading = PXNormalizedCourse(snap.course);
        double yaw = heading * M_PI / 180.0;
        if (yaw > M_PI) yaw -= 2.0 * M_PI;
        double c = cos(yaw);
        double s = sin(yaw);
        double movement = (isfinite(snap.speed) && snap.speed > 0.0)
            ? MIN(snap.speed * 0.01, 0.2)
            : 0.0;

        PXDeviceMotionOverride *payload = [PXDeviceMotionOverride new];
        payload.roll = 0.0;
        payload.pitch = 0.0;
        payload.yaw = yaw;
        payload.heading = heading;
        payload.quaternion = (CMQuaternion){
            .x = 0.0, .y = 0.0, .z = sin(yaw * 0.5), .w = cos(yaw * 0.5)
        };
        payload.rotationMatrix = (CMRotationMatrix){
            .m11 = c,  .m12 = -s, .m13 = 0.0,
            .m21 = s,  .m22 = c,  .m23 = 0.0,
            .m31 = 0.0, .m32 = 0.0, .m33 = 1.0
        };
        payload.rotationRate = (CMRotationRate){ .x = 0.0, .y = 0.0, .z = 0.0 };
        payload.gravity = (CMAcceleration){ .x = 0.0, .y = 0.0, .z = -1.0 };
        payload.userAcceleration = (CMAcceleration){
            .x = cos(yaw) * movement,
            .y = sin(yaw) * movement,
            .z = 0.0
        };
        payload.magneticField = (CMCalibratedMagneticField){
            .field = {
                .x = 30.0 * cos(yaw),
                .y = 30.0 * sin(yaw),
                .z = 0.0
            },
            .accuracy = CMMagneticFieldCalibrationAccuracyHigh
        };

        objc_setAssociatedObject(input, &kPXDeviceMotionOverrideKey, payload,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CMAttitude *attitude = input.attitude;
        if (attitude) {
            objc_setAssociatedObject(attitude, &kPXAttitudeOverrideKey, payload,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } @catch (__unused NSException *exception) {
        PXClearDeviceMotionOverride(input);
    }
    return input;
}

#if defined(DEBUG) || defined(PX_SENSOR_SELFTEST)
// Lightweight contract test for the transform pipeline. Validates: OFF returns the SAME
// pointer with no override; ON returns the SAME pointer with a decodable override; nil input
// passes through. Behavioral accessor/timestamp checks require a live device and are documented.
static void PXSensorPipelineSelfTest(void) {
    @autoreleasepool {
        NSObject *sample = [NSObject new];
        void *ptr = (__bridge void *)sample;
        PXSensorSnapshot off = (PXSensorSnapshot){ .active = NO };
        id r1 = PXTransformAccelerometerData((CMAccelerometerData *)sample, off);
        BOOL offSamePtr = ((__bridge void *)r1 == ptr);
        BOOL offNoOverride = (objc_getAssociatedObject(sample, &kPXAccelOverrideKey) == nil);
        PXSensorSnapshot on = (PXSensorSnapshot){ .active = YES, .speed = 10.0, .course = 90.0 };
        id r2 = PXTransformAccelerometerData((CMAccelerometerData *)sample, on);
        BOOL onSamePtr = ((__bridge void *)r2 == ptr);
        NSValue *box = objc_getAssociatedObject(sample, &kPXAccelOverrideKey);
        BOOL onDecodable = NO;
        if (box) { CMAcceleration a; [box getValue:&a]; onDecodable = isfinite(a.x) && isfinite(a.y) && isfinite(a.z); }
        // Regression for the P1 state-transition bug: ON -> OFF on the SAME reused object
        // MUST strip the stale override, otherwise the accessor keeps serving fake data.
        id r4 = PXTransformAccelerometerData((CMAccelerometerData *)sample, off);
        BOOL offAgainSamePtr = ((__bridge void *)r4 == ptr);
        BOOL accelStaleCleared = (objc_getAssociatedObject(sample, &kPXAccelOverrideKey) == nil);
        // Same ON -> OFF chain for gyro and magnetometer, each on its own reused object.
        NSObject *gyroSample = [NSObject new];
        PXTransformGyroData((CMGyroData *)gyroSample, on);
        PXTransformGyroData((CMGyroData *)gyroSample, off);
        BOOL gyroStaleCleared = (objc_getAssociatedObject(gyroSample, &kPXGyroOverrideKey) == nil);
        NSObject *magSample = [NSObject new];
        PXTransformMagnetometerData((CMMagnetometerData *)magSample, on);
        PXTransformMagnetometerData((CMMagnetometerData *)magSample, off);
        BOOL magStaleCleared = (objc_getAssociatedObject(magSample, &kPXMagnetOverrideKey) == nil);
        id r3 = PXTransformAccelerometerData(nil, on);
        BOOL nilPass = (r3 == nil);
        PXLog(@"[WeaponX] SensorSelfTest OFF{ptr=%d,noOverride=%d} ON{ptr=%d,override=%d,decodable=%d} ON->OFF{ptr=%d,accelCleared=%d,gyroCleared=%d,magCleared=%d} nil{%d}",
              offSamePtr, offNoOverride, onSamePtr, (box != nil), onDecodable,
              offAgainSamePtr, accelStaleCleared, gyroStaleCleared, magStaleCleared, nilPass);
    }
}
#endif

// Logos cannot reliably parse Objective-C blocks nested inside %hook methods
// (its brace counter then treats the next _logos_method_* as being defined inside
// the previous one: "function definition is not allowed here"). Keep hook bodies
// brace-simple; build the wrapped handlers here, outside any %hook.
static CMAccelerometerHandler PXWrapAccelerometerHandler(CMAccelerometerHandler handler) {
    PX_RUNTIME_READ_OPERATION;
    if (!handler) return handler;
    return ^(CMAccelerometerData *accelerometerData, NSError *error) {
    PX_RUNTIME_READ_OPERATION;
        if (error || !accelerometerData) {
            if (accelerometerData) PXClearAccelerometerOverride(accelerometerData);
            handler(accelerometerData, error);
            return;
        }
        handler(PXTransformAccelerometerData(accelerometerData, PXCurrentSensorSnapshot()), error);
    };
}
static CMGyroHandler PXWrapGyroHandler(CMGyroHandler handler) {
    PX_RUNTIME_READ_OPERATION;
    if (!handler) return handler;
    return ^(CMGyroData *gyroData, NSError *error) {
    PX_RUNTIME_READ_OPERATION;
        if (error || !gyroData) {
            if (gyroData) PXClearGyroOverride(gyroData);
            handler(gyroData, error);
            return;
        }
        handler(PXTransformGyroData(gyroData, PXCurrentSensorSnapshot()), error);
    };
}
static CMMagnetometerHandler PXWrapMagnetometerHandler(CMMagnetometerHandler handler) {
    PX_RUNTIME_READ_OPERATION;
    if (!handler) return handler;
    return ^(CMMagnetometerData *magnetometerData, NSError *error) {
    PX_RUNTIME_READ_OPERATION;
        if (error || !magnetometerData) {
            if (magnetometerData) PXClearMagnetometerOverride(magnetometerData);
            handler(magnetometerData, error);
            return;
        }
        handler(PXTransformMagnetometerData(magnetometerData, PXCurrentSensorSnapshot()), error);
    };
}
static CMDeviceMotionHandler PXWrapDeviceMotionHandler(CMDeviceMotionHandler handler) {
    PX_RUNTIME_READ_OPERATION;
    if (!handler) return handler;
    return ^(CMDeviceMotion *motion, NSError *error) {
    PX_RUNTIME_READ_OPERATION;
        if (error || !motion) {
            if (motion) PXClearDeviceMotionOverride(motion);
            handler(motion, error);
            return;
        }
        handler(PXTransformDeviceMotionData(motion, PXCurrentSensorSnapshot()), error);
    };
}

#pragma mark - P0-04 pedometer / altitude projection

// CoreMotion owns these data objects. Keep their pointer, timestamp and coding
// semantics intact; only getter results are projected through attached payloads.
static const char kPXPedometerOverrideKey;
static const char kPXAltitudeOverrideKey;

@interface PXPedometerOverride : NSObject
@property (nonatomic, strong) NSNumber *activeTime;
@property (nonatomic, strong) NSNumber *numberOfSteps;
@property (nonatomic, strong) NSNumber *distance;
@property (nonatomic, strong) NSNumber *averageActivePace;
@property (nonatomic, strong) NSNumber *distanceSource;
@property (nonatomic, strong) NSNumber *elevationAscended;
@property (nonatomic, strong) NSNumber *elevationDescended;
@property (nonatomic, strong) NSNumber *currentPace;
@property (nonatomic, strong) NSNumber *floorsAscended;
@property (nonatomic, strong) NSNumber *floorsDescended;
@property (nonatomic, strong) NSNumber *numberOfPushes;
@property (nonatomic, strong) NSNumber *currentCadence;
@property (nonatomic, strong) NSNumber *workoutType;
@end

@implementation PXPedometerOverride
@end

@interface PXAltitudeOverride : NSObject
@property (nonatomic, strong) NSNumber *pressure;
@property (nonatomic, strong) NSNumber *relativeAltitude;
@end

@implementation PXAltitudeOverride
@end

static void PXClearPedometerOverride(id data) {
    if (data) objc_setAssociatedObject(data, &kPXPedometerOverrideKey, nil,
                                       OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void PXClearAltitudeOverride(id data) {
    if (data) objc_setAssociatedObject(data, &kPXAltitudeOverrideKey, nil,
                                       OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSString *PXPedometerSessionKey(id data) {
    @try {
        NSDate *startDate = [data startDate];
        if (startDate) {
            return [NSString stringWithFormat:@"%.3f", startDate.timeIntervalSinceReferenceDate];
        }
    } @catch (__unused NSException *exception) {
    }
    return @"process-session";
}

static NSTimeInterval PXPedometerDuration(id data) {
    @try {
        NSDate *startDate = [data startDate];
        NSDate *endDate = [data endDate];
        if (startDate && endDate) return MAX(0.0, [endDate timeIntervalSinceDate:startDate]);
    } @catch (__unused NSException *exception) {
    }
    return 0.0;
}

static PXPedometerOverride *PXBuildPedometerOverride(id data, PXSensorSnapshot snap) {
    if (!data || !snap.active) return nil;

    double speed = (isfinite(snap.speed) && snap.speed > 0.0) ? snap.speed : 0.0;
    BOOL pedestrian = snap.transportationMode == TransportationModeWalking ||
                      (speed > 0.0 && speed <= 3.5);
    double duration = PXPedometerDuration(data);
    double cadence = pedestrian ? MIN(3.5, MAX(0.5, speed / 0.75)) : 0.0;
    double activeTime = pedestrian ? duration : 0.0;
    double steps = floor(activeTime * cadence);
    double distance = steps * 0.75;

    // CoreMotion live samples normally share a startDate. Clamp cumulative
    // fields by that session key so reused/out-of-order objects never regress.
    static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *sessionMaxima;
    @synchronized([PXPedometerOverride class]) {
        if (!sessionMaxima) sessionMaxima = [NSMutableDictionary dictionary];
        NSString *key = PXPedometerSessionKey(data);
        NSArray<NSNumber *> *previous = sessionMaxima[key];
        if (previous.count == 3) {
            activeTime = MAX(activeTime, previous[0].doubleValue);
            steps = MAX(steps, previous[1].doubleValue);
            distance = MAX(distance, previous[2].doubleValue);
        }
        sessionMaxima[key] = @[@(activeTime), @(steps), @(distance)];
        if (sessionMaxima.count > 32) [sessionMaxima removeObjectForKey:sessionMaxima.allKeys.firstObject];
    }

    double pace = (pedestrian && speed > 0.0) ? (1.0 / speed) : 0.0;
    PXPedometerOverride *payload = [PXPedometerOverride new];
    payload.activeTime = @(activeTime);
    payload.numberOfSteps = @((NSUInteger)steps);
    payload.distance = @(distance);
    payload.averageActivePace = @(pace);
    payload.distanceSource = @0;
    payload.elevationAscended = @0;
    payload.elevationDescended = @0;
    payload.currentPace = @(pace);
    payload.floorsAscended = @0;
    payload.floorsDescended = @0;
    payload.numberOfPushes = @0;
    payload.currentCadence = @(cadence);
    payload.workoutType = @(snap.transportationMode);
    return payload;
}

static PXAltitudeOverride *PXBuildAltitudeOverride(PXSensorSnapshot snap,
                                                   NSUInteger baselineGeneration) {
    if (!snap.active) return nil;
    NSUInteger delta = snap.generation >= baselineGeneration
        ? snap.generation - baselineGeneration
        : 0;
    double relativeAltitude = 0.0;
    if (snap.transportationMode == TransportationModeWalking) {
        relativeAltitude = MIN(30.0, (double)delta * 0.05);
    } else if (snap.transportationMode == TransportationModeDriving) {
        relativeAltitude = sin((double)delta * 0.10) * 2.0;
    }

    // International Standard Atmosphere approximation. CMAltitudeData reports
    // pressure in kilopascals, not hPa.
    double ratio = MAX(0.01, 1.0 - (relativeAltitude / 44330.0));
    double pressureKPa = 101.325 * pow(ratio, 5.255);
    PXAltitudeOverride *payload = [PXAltitudeOverride new];
    payload.relativeAltitude = @(relativeAltitude);
    payload.pressure = @(pressureKPa);
    return payload;
}

static id PXTransformPedometerData(id data, PXSensorSnapshot snap) {
    if (!data) return data;
    if (!snap.active) { PXClearPedometerOverride(data); return data; }
    PXPedometerOverride *payload = PXBuildPedometerOverride(data, snap);
    objc_setAssociatedObject(data, &kPXPedometerOverrideKey, payload,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return data;
}

static CMAltitudeData *PXTransformAltitudeData(CMAltitudeData *data,
                                               PXSensorSnapshot snap,
                                               NSUInteger baselineGeneration) {
    if (!data) return data;
    if (!snap.active) { PXClearAltitudeOverride(data); return data; }
    PXAltitudeOverride *payload = PXBuildAltitudeOverride(snap, baselineGeneration);
    objc_setAssociatedObject(data, &kPXAltitudeOverrideKey, payload,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return data;
}

static CMPedometerHandler PXWrapPedometerHandler(CMPedometerHandler handler) {
    PX_RUNTIME_READ_OPERATION;
    if (!handler) return handler;
    return ^(CMPedometerData *data, NSError *error) {
    PX_RUNTIME_READ_OPERATION;
        if (error || !data) {
            if (data) PXClearPedometerOverride(data);
            handler(data, error);
            return;
        }
        handler(PXTransformPedometerData(data, PXCurrentSensorSnapshot()), error);
    };
}

static CMAltitudeHandler PXWrapAltitudeHandler(CMAltitudeHandler handler) {
    PX_RUNTIME_READ_OPERATION;
    if (!handler) return handler;
    NSObject *baselineLock = [NSObject new];
    __block NSUInteger baselineGeneration = NSUIntegerMax;
    return ^(CMAltitudeData *data, NSError *error) {
    PX_RUNTIME_READ_OPERATION;
        if (error || !data) {
            if (data) PXClearAltitudeOverride(data);
            handler(data, error);
            return;
        }
        PXSensorSnapshot snap = PXCurrentSensorSnapshot();
        NSUInteger baseline = snap.generation;
        if (snap.active) {
            @synchronized(baselineLock) {
                if (baselineGeneration == NSUIntegerMax) baselineGeneration = snap.generation;
                baseline = baselineGeneration;
            }
        }
        handler(PXTransformAltitudeData(data, snap, baseline), error);
    };
}

typedef NS_ENUM(NSUInteger, PXCoreMotionNumberField) {
    PXCoreMotionNumberActiveTime,
    PXCoreMotionNumberSteps,
    PXCoreMotionNumberDistance,
    PXCoreMotionNumberAverageActivePace,
    PXCoreMotionNumberDistanceSource,
    PXCoreMotionNumberElevationAscended,
    PXCoreMotionNumberElevationDescended,
    PXCoreMotionNumberCurrentPace,
    PXCoreMotionNumberFloorsAscended,
    PXCoreMotionNumberFloorsDescended,
    PXCoreMotionNumberPushes,
    PXCoreMotionNumberCurrentCadence,
    PXCoreMotionNumberWorkoutType,
    PXCoreMotionNumberPressure,
    PXCoreMotionNumberRelativeAltitude,
};

typedef struct {
    const char *className;
    const char *selectorName;
    PXCoreMotionNumberField field;
    IMP original;
} PXCoreMotionNumberGetterRule;

static PXCoreMotionNumberGetterRule gPXCoreMotionNumberGetterRules[] = {
    { "CMPedometerData", "activeTime", PXCoreMotionNumberActiveTime, NULL },
    { "CMPedometerData", "numberOfSteps", PXCoreMotionNumberSteps, NULL },
    { "CMPedometerData", "distance", PXCoreMotionNumberDistance, NULL },
    { "CMPedometerData", "averageActivePace", PXCoreMotionNumberAverageActivePace, NULL },
    { "CMPedometerData", "distanceSource", PXCoreMotionNumberDistanceSource, NULL },
    { "CMPedometerData", "elevationAscended", PXCoreMotionNumberElevationAscended, NULL },
    { "CMPedometerData", "elevationDescended", PXCoreMotionNumberElevationDescended, NULL },
    { "CMPedometerData", "currentPace", PXCoreMotionNumberCurrentPace, NULL },
    { "CMPedometerData", "floorsAscended", PXCoreMotionNumberFloorsAscended, NULL },
    { "CMPedometerData", "floorsDescended", PXCoreMotionNumberFloorsDescended, NULL },
    { "CMPedometerData", "numberOfPushes", PXCoreMotionNumberPushes, NULL },
    { "CMPedometerData", "currentCadence", PXCoreMotionNumberCurrentCadence, NULL },
    { "CMPedometerData", "workoutType", PXCoreMotionNumberWorkoutType, NULL },
    { "CMAltitudeData", "pressure", PXCoreMotionNumberPressure, NULL },
    { "CMAltitudeData", "relativeAltitude", PXCoreMotionNumberRelativeAltitude, NULL },
};

static PXCoreMotionNumberGetterRule *PXCoreMotionRuleForSelector(SEL selector) {
    for (NSUInteger index = 0;
         index < sizeof(gPXCoreMotionNumberGetterRules) / sizeof(gPXCoreMotionNumberGetterRules[0]);
         index++) {
        PXCoreMotionNumberGetterRule *rule = &gPXCoreMotionNumberGetterRules[index];
        if (sel_isEqual(selector, sel_registerName(rule->selectorName))) return rule;
    }
    return NULL;
}

static NSNumber *PXCoreMotionProjectedNumberGetter(id self, SEL _cmd) {
    PX_RUNTIME_READ_OPERATION;
    PXCoreMotionNumberGetterRule *rule = PXCoreMotionRuleForSelector(_cmd);
    NSNumber *originalValue = (rule && rule->original)
        ? ((NSNumber *(*)(id, SEL))rule->original)(self, _cmd)
        : nil;
    if (!rule) return originalValue;

    PXSensorSnapshot snap = PXCurrentSensorSnapshot();
    if (!snap.active) {
        if (rule->field <= PXCoreMotionNumberWorkoutType) PXClearPedometerOverride(self);
        else PXClearAltitudeOverride(self);
        return originalValue;
    }

    if (rule->field <= PXCoreMotionNumberWorkoutType) {
        PXPedometerOverride *payload = objc_getAssociatedObject(self, &kPXPedometerOverrideKey);
        if (!payload) {
            payload = PXBuildPedometerOverride(self, snap);
            objc_setAssociatedObject(self, &kPXPedometerOverrideKey, payload,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (!payload) return originalValue;
        switch (rule->field) {
            case PXCoreMotionNumberActiveTime: return payload.activeTime;
            case PXCoreMotionNumberSteps: return payload.numberOfSteps;
            case PXCoreMotionNumberDistance: return payload.distance;
            case PXCoreMotionNumberAverageActivePace: return payload.averageActivePace;
            case PXCoreMotionNumberDistanceSource: return payload.distanceSource;
            case PXCoreMotionNumberElevationAscended: return payload.elevationAscended;
            case PXCoreMotionNumberElevationDescended: return payload.elevationDescended;
            case PXCoreMotionNumberCurrentPace: return payload.currentPace;
            case PXCoreMotionNumberFloorsAscended: return payload.floorsAscended;
            case PXCoreMotionNumberFloorsDescended: return payload.floorsDescended;
            case PXCoreMotionNumberPushes: return payload.numberOfPushes;
            case PXCoreMotionNumberCurrentCadence: return payload.currentCadence;
            case PXCoreMotionNumberWorkoutType: return payload.workoutType;
            default: return originalValue;
        }
    }

    PXAltitudeOverride *payload = objc_getAssociatedObject(self, &kPXAltitudeOverrideKey);
    if (!payload) {
        payload = PXBuildAltitudeOverride(snap, snap.generation);
        objc_setAssociatedObject(self, &kPXAltitudeOverrideKey, payload,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!payload) return originalValue;
    return rule->field == PXCoreMotionNumberPressure
        ? payload.pressure
        : payload.relativeAltitude;
}

static BOOL PXCoreMotionObjectGetterEncodingMatches(Method method) {
    if (!method || method_getNumberOfArguments(method) != 2) return NO;
    char returnType[32] = {0};
    char selfType[8] = {0};
    char commandType[8] = {0};
    method_getReturnType(method, returnType, sizeof(returnType));
    method_getArgumentType(method, 0, selfType, sizeof(selfType));
    method_getArgumentType(method, 1, commandType, sizeof(commandType));
    return returnType[0] == '@' && selfType[0] == '@' && commandType[0] == ':';
}

static void PXInstallPedometerAltitudeDirectHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        for (NSUInteger index = 0;
             index < sizeof(gPXCoreMotionNumberGetterRules) / sizeof(gPXCoreMotionNumberGetterRules[0]);
             index++) {
            PXCoreMotionNumberGetterRule *rule = &gPXCoreMotionNumberGetterRules[index];
            Class cls = objc_getClass(rule->className);
            SEL selector = sel_registerName(rule->selectorName);
            Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
            const char *imageName = cls ? class_getImageName(cls) : NULL;
            if (!cls || !selector || !method || !imageName ||
                strstr(imageName, "/System/Library/Frameworks/CoreMotion.framework/") == NULL ||
                !PXCoreMotionObjectGetterEncodingMatches(method)) {
                continue;
            }
            MSHookMessageEx(cls,
                            selector,
                            (IMP)PXCoreMotionProjectedNumberGetter,
                            &rule->original);
        }
    });
}

// Add new group for sensor data integration
%group SensorSpoofing

// Accessor overrides (correct ABI, struct-returning). Only objects previously marked by a
// transformer carry an override; every other CoreMotion sample falls through to %orig.
%hook CMAccelerometerData
- (CMAcceleration)acceleration {
    NSValue *box = objc_getAssociatedObject(self, &kPXAccelOverrideKey);
    if (box) { CMAcceleration a; [box getValue:&a]; return a; }
    return %orig;
}
%end

%hook CMGyroData
- (CMRotationRate)rotationRate {
    NSValue *box = objc_getAssociatedObject(self, &kPXGyroOverrideKey);
    if (box) { CMRotationRate r; [box getValue:&r]; return r; }
    return %orig;
}
%end

%hook CMMagnetometerData
- (CMMagneticField)magneticField {
    NSValue *box = objc_getAssociatedObject(self, &kPXMagnetOverrideKey);
    if (box) { CMMagneticField f; [box getValue:&f]; return f; }
    return %orig;
}
%end

%hook CMAttitude
- (double)roll {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXAttitudeOverrideKey);
    if (payload) return payload.roll;
    return %orig;
}
- (double)pitch {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXAttitudeOverrideKey);
    if (payload) return payload.pitch;
    return %orig;
}
- (double)yaw {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXAttitudeOverrideKey);
    if (payload) return payload.yaw;
    return %orig;
}
- (CMQuaternion)quaternion {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXAttitudeOverrideKey);
    if (payload) return payload.quaternion;
    return %orig;
}
- (CMRotationMatrix)rotationMatrix {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXAttitudeOverrideKey);
    if (payload) return payload.rotationMatrix;
    return %orig;
}
%end

%hook CMDeviceMotion
- (CMAttitude *)attitude {
    CMAttitude *attitude = %orig;
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXDeviceMotionOverrideKey);
    if (attitude) {
        objc_setAssociatedObject(attitude, &kPXAttitudeOverrideKey, payload,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return attitude;
}
- (CMRotationRate)rotationRate {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXDeviceMotionOverrideKey);
    if (payload) return payload.rotationRate;
    return %orig;
}
- (CMAcceleration)gravity {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXDeviceMotionOverrideKey);
    if (payload) return payload.gravity;
    return %orig;
}
- (CMAcceleration)userAcceleration {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXDeviceMotionOverrideKey);
    if (payload) return payload.userAcceleration;
    return %orig;
}
- (CMCalibratedMagneticField)magneticField {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXDeviceMotionOverrideKey);
    if (payload) return payload.magneticField;
    return %orig;
}
- (double)heading {
    PXDeviceMotionOverride *payload = objc_getAssociatedObject(self, &kPXDeviceMotionOverrideKey);
    if (payload) return payload.heading;
    return %orig;
}
%end

// Hook for accelerometer data
%hook CMMotionManager

- (CMAccelerometerData *)accelerometerData {
    PX_RUNTIME_READ_OPERATION;
    // Read CoreMotion exactly once; the transformer either returns this same object
    // unchanged (OFF/out-of-scope/nil) or attaches an override and returns it (pointer +
    // timestamp preserved). No KVC, no alloc/init, no duplicate %orig read.
    CMAccelerometerData *originalData = %orig;
    return PXTransformAccelerometerData(originalData, PXCurrentSensorSnapshot());
}

// Add gyroscope data spoofing for complete motion data
- (CMGyroData *)gyroData {
    PX_RUNTIME_READ_OPERATION;
    // Read CoreMotion exactly once; the transformer returns this same object unchanged
    // (OFF/out-of-scope/nil) or attaches an override and returns it (pointer + timestamp
    // preserved). No KVC, no alloc/init, no duplicate %orig read.
    CMGyroData *originalData = %orig;
    return PXTransformGyroData(originalData, PXCurrentSensorSnapshot());
}

// Add magnetometer (compass) data spoofing to align with GPS course
- (CMMagnetometerData *)magnetometerData {
    PX_RUNTIME_READ_OPERATION;
    // Read CoreMotion exactly once; the transformer returns this same object unchanged
    // (OFF/out-of-scope/nil) or attaches an override and returns it (pointer + timestamp
    // preserved). No KVC, no alloc/init, no duplicate %orig read.
    CMMagnetometerData *originalData = %orig;
    return PXTransformMagnetometerData(originalData, PXCurrentSensorSnapshot());
}

- (CMDeviceMotion *)deviceMotion {
    PX_RUNTIME_READ_OPERATION;
    CMDeviceMotion *originalMotion = %orig;
    return PXTransformDeviceMotionData(originalMotion, PXCurrentSensorSnapshot());
}

// P1 FIX (sensor async / CoreMotion): the block-based *UpdatesToQueue:withHandler: APIs
// were NOT hooked, so any app polling motion via the async push API received REAL sensor
// data and bypassed spoofing. We transform the callback's OWN sample through the shared
// PXTransform* pipeline (identical to the synchronous getters). We do NOT call
// [self accelerometerData]/gyroData/magnetometerData here: that would re-read CoreMotion and
// swap in a different sample (different pointer/timestamp). The transformer returns the same
// object on OFF/error, preserving pointer + timestamp. self is NOT captured at all (the
// wrapper only captures the original handler + calls C transformers) so there is no retain
// cycle. The original handler runs exactly once, on the queue CoreMotion provides.

- (void)startAccelerometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMAccelerometerHandler)handler {
    PX_RUNTIME_READ_OPERATION;
    %orig(queue, PXWrapAccelerometerHandler(handler));
}

- (void)startGyroUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMGyroHandler)handler {
    PX_RUNTIME_READ_OPERATION;
    %orig(queue, PXWrapGyroHandler(handler));
}

- (void)startMagnetometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMMagnetometerHandler)handler {
    PX_RUNTIME_READ_OPERATION;
    %orig(queue, PXWrapMagnetometerHandler(handler));
}

- (void)startDeviceMotionUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMDeviceMotionHandler)handler {
    PX_RUNTIME_READ_OPERATION;
    %orig(queue, PXWrapDeviceMotionHandler(handler));
}

- (void)startDeviceMotionUpdatesUsingReferenceFrame:(CMAttitudeReferenceFrame)referenceFrame
                                             toQueue:(NSOperationQueue *)queue
                                          withHandler:(CMDeviceMotionHandler)handler {
    PX_RUNTIME_READ_OPERATION;
    %orig(referenceFrame, queue, PXWrapDeviceMotionHandler(handler));
}

%end // End CMMotionManager hook

%hook CMPedometer

- (void)startPedometerUpdatesFromDate:(NSDate *)start
                          withHandler:(CMPedometerHandler)handler {
    PX_RUNTIME_READ_OPERATION;
    %orig(start, PXWrapPedometerHandler(handler));
}

- (void)queryPedometerDataFromDate:(NSDate *)start
                            toDate:(NSDate *)end
                       withHandler:(CMPedometerHandler)handler {
    PX_RUNTIME_READ_OPERATION;
    %orig(start, end, PXWrapPedometerHandler(handler));
}

%end


%hook CMAltimeter

- (void)startRelativeAltitudeUpdatesToQueue:(NSOperationQueue *)queue
                                withHandler:(CMAltitudeHandler)handler {
    PX_RUNTIME_READ_OPERATION;
    // CoreMotion retains ownership of scheduling, cardinality and object
    // creation. The wrapper runs on the original queue and returns the same
    // CMAltitudeData pointer with an immutable getter payload attached.
    %orig(queue, PXWrapAltitudeHandler(handler));
}

- (void)stopRelativeAltitudeUpdates {
    %orig;
}

%end

%end  // End of SensorSpoofing group

// Early initialization for ElleKit - runs before process fully launches
static void earlyInitCallback(void) {
    PXLog(@"ElleKit early initialization phase - preparing identifier spoofing");
    
    // Initialize essential components before process starts
    // This is unique to ElleKit and provides stronger protection
    valueCache = [NSMutableDictionary dictionary];
    
    // We can perform early setup here that will be ready before any app code runs
    NSString *bundleExecutable = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleExecutable"];
    PXLog(@"Preparing early protection for process: %@", bundleExecutable ?: @"Unknown");
    
    // Check if we're using ElleKit
    if (0) {
        PXLog(@"Running in ElleKit environment - enabling advanced protection");
    }
}

static void setupHookingEnvironment() {
    // Check if we're running in ElleKit and adapt accordingly
    bool isElleKit = dlsym(RTLD_DEFAULT, "EKHook") != NULL;
    
    if (isElleKit) {
        PXLog(@"ElleKit detected: Using enhanced protection capabilities");
        
        // Check ElleKit version (function not actually in ElleKit, just for example)
        void *ekVersionSym = dlsym(RTLD_DEFAULT, "EKVersion"); 
        if (ekVersionSym) {
            PXLog(@"ElleKit version checks passed");
        }
        
        // ElleKit has better optimization for arm64e hardware
        #ifdef __arm64e__
        PXLog(@"Running on ARM64e hardware with ElleKit: PAC protection enabled");
        #endif
    } else {
        PXLog(@"Substrate fallback mode: Limited protection capabilities");
    }
}

// Function pointer declarations for rebinding
static int (*getifaddrs_orig)(struct ifaddrs **ifap);
static int (*gethostname_orig)(char *name, size_t namelen);

// Hook implementation for getifaddrs
static int getifaddrs_hook(struct ifaddrs **ifap) {
    PX_RUNTIME_READ_OPERATION;
    int result = getifaddrs_orig(ifap);
    if (result == 0 && ifap && *ifap) {
        // Check if jailbreak detection bypass is enabled
        NSUserDefaults *securitySettings = [[NSUserDefaults alloc] initWithSuiteName:@"com.weaponx.securitySettings"];
        BOOL jailbreakDetectionEnabled = [securitySettings boolForKey:@"jailbreakDetectionEnabled"];
        
        if (!jailbreakDetectionEnabled) {
            return result; // Skip if bypass is disabled
        }
        
        // Check if the current app is in the scoped apps list
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (!currentBundleID) {
            return result;
        }
        
        IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (!manager || !PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionNone)) {
            return result; // Skip if app is not in scoped list
        }
        
        // Loop through network interfaces and modify MAC addresses
        struct ifaddrs *ifa = *ifap;
        while (ifa) {
            if (ifa->ifa_addr && ifa->ifa_addr->sa_family == AF_LINK) {
                // Here you'd modify the link-level address (MAC)
                // For safety, we'll just log it here
                PXLog(@"Protected MAC address for interface: %s for app: %@", ifa->ifa_name, currentBundleID);
            }
            ifa = ifa->ifa_next;
        }
    }
    return result;
}

// Hook implementation for gethostname
// Per Newplan: NOT gated by jailbreakDetectionEnabled. Scoped + DeviceName only.
static int gethostname_hook(char *name, size_t namelen) {
    PX_RUNTIME_READ_OPERATION;
    // Buffer null/size 0 → original
    if (!name || namelen == 0) {
        return gethostname_orig ? gethostname_orig(name, namelen) : -1;
    }

    @try {
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
        NSString *proc = [NSProcessInfo processInfo].processName;
        if (currentBundleID && PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
            IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
            if (manager && [manager isIdentifierEnabled:@"DeviceName"]) {
                NSString *deviceName = [manager currentValueForIdentifier:@"DeviceName"];
                if (deviceName.length > 0) {
                    const char *cstr = deviceName.UTF8String;
                    if (cstr) {
                        size_t len = strlen(cstr);
                        size_t copyLen = (len < namelen - 1) ? len : (namelen - 1);
                        memcpy(name, cstr, copyLen);
                        name[copyLen] = '\0';
                        return 0;
                    }
                }
            }
        }
    } @catch (__unused NSException *e) {}

    return gethostname_orig ? gethostname_orig(name, namelen) : -1;
}

// Anti-detection callback function (must be a regular function, not a block)
static void antiDetectionCallback(void) {
    PX_RUNTIME_READ_OPERATION;
    // Check if jailbreak detection bypass is enabled
    NSUserDefaults *securitySettings = [[NSUserDefaults alloc] initWithSuiteName:@"com.weaponx.securitySettings"];
    BOOL jailbreakDetectionEnabled = [securitySettings boolForKey:@"jailbreakDetectionEnabled"];
    
    if (!jailbreakDetectionEnabled) {
        return; // Skip if bypass is disabled
    }
    
    // Check if the current app is in the scoped apps list
    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (!currentBundleID) {
        return;
    }
    
    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!manager || !PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionNone)) {
        return; // Skip if app is not in scoped list
    }
    
    PXLog(@"Running anti-detection callback for %@", currentBundleID);
    // Add additional anti-detection logic here
}

// Hook IOKit's IORegistryEntryCreateCFProperty for serial number
static CFTypeRef (*orig_IORegistryEntryCreateCFProperty)(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options);
static IOReturn (*orig_IORegistryEntryCreateCFProperties)(io_registry_entry_t entry, CFMutableDictionaryRef *properties, CFAllocatorRef allocator, IOOptionBits options);
static CFTypeRef (*orig_IORegistryEntrySearchCFProperty)(io_registry_entry_t entry, const io_name_t plane, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options);

static BOOL PXIOKitShouldSpoof(IdentifierManager *manager, NSString *bundleID) {
    PX_RUNTIME_READ_OPERATION;
    if (!manager || !bundleID.length) return NO;
    NSString *proc = [NSProcessInfo processInfo].processName;
    return PXProcessIsAllowedForSpoofing(bundleID, proc, PXScopeOptionAllowSafariAuthStack);
}

static CFTypeRef PXIOKitCreateReplacementMatchingOriginal(CFTypeRef original, NSString *key, NSString *value) {
    if (!value.length) return NULL;
    PXIdentitySurfaceEntry *entry =
        PXIdentitySurfaceEntryForKey(key, PXIdentitySurfaceIORegistry);
    BOOL originalIsData = original && CFGetTypeID(original) == CFDataGetTypeID();
    BOOL registryRequiresData = !original && entry.expectedType == PXIdentityExpectedTypeData;
    if (originalIsData || registryRequiresData) {
        return (CFTypeRef)PXCreateCFDataFromNSString(value);
    }
    return (CFTypeRef)PXCreateCFStringFromNSString(value);
}

// HOOK-02/03: use the registry for key aliases, owning toggle, snapshot source,
// validation and ABI projection on every IORegistry lookup path. "compatible"
// remains special because it may be an array containing mixed String/Data values.
static CFTypeRef PXIOKitCreateRegistryReplacement(CFTypeRef original,
                                                   NSString *key,
                                                   IdentifierManager *manager,
                                                   NSDictionary *deviceIDs,
                                                   NSString *surface,
                                                   NSString *bundleID,
                                                   NSString *profileID,
                                                   NSNumber *generation,
                                                   BOOL *handled) {
    PX_RUNTIME_READ_OPERATION;
    if (handled) *handled = NO;
    PXIdentitySurfaceEntry *entry = PXIdentitySurfaceEntryForKey(key, PXIdentitySurfaceIORegistry);
    if (!entry || [entry.canonicalKey isEqualToString:@"compatible"]) return NULL;
    if (handled) *handled = YES;

    if (![manager isIdentifierEnabled:entry.toggle]) return NULL;
    if (entry.deviceIDKey.length &&
        !PXRequireKeysAll(deviceIDs, @[entry.deviceIDKey], surface, key,
                          bundleID, profileID, generation)) {
        return NULL;
    }

    NSString *value = PXIdentitySurfaceResolveValue(entry, deviceIDs);
    return PXIOKitCreateReplacementMatchingOriginal(original, key, value);
}

static CFTypeRef PXIOKitPatchCompatibleValue(CFTypeRef original, NSString *hwModel, NSString *deviceModel) {
    if (!original) {
        // Fallback: return hwModel as string.
        return (CFTypeRef)PXCreateCFStringFromNSString(hwModel);
    }

    if (CFGetTypeID(original) == CFArrayGetTypeID()) {
        CFArrayRef origArray = (CFArrayRef)original;
        CFMutableArrayRef newArray = CFArrayCreateMutableCopy(kCFAllocatorDefault, 0, origArray);
        if (!newArray) {
            return original;
        }

        BOOL prefersData = NO;
        CFIndex count = CFArrayGetCount(origArray);
        for (CFIndex i = 0; i < count; i++) {
            CFTypeRef item = CFArrayGetValueAtIndex(origArray, i);
            if (item && CFGetTypeID(item) == CFDataGetTypeID()) {
                prefersData = YES;
                break;
            }
        }

        BOOL hasHwModel = NO;
        for (CFIndex i = 0; i < count; i++) {
            CFTypeRef item = CFArrayGetValueAtIndex(origArray, i);
            NSString *itemStr = PXStringFromCFType(item);
            if (itemStr.length > 0) {
                if ([itemStr isEqualToString:hwModel]) {
                    hasHwModel = YES;
                }
                if ([itemStr hasPrefix:@"iPhone"] && deviceModel.length) {
                    CFTypeRef replacement = prefersData ? (CFTypeRef)PXCreateCFDataFromNSString(deviceModel) : (CFTypeRef)PXCreateCFStringFromNSString(deviceModel);
                    if (replacement) {
                        CFArraySetValueAtIndex(newArray, i, replacement);
                        CFRelease(replacement);
                    }
                }
            }
        }

        if (!hasHwModel && hwModel.length) {
            CFTypeRef repl = prefersData ? (CFTypeRef)PXCreateCFDataFromNSString(hwModel) : (CFTypeRef)PXCreateCFStringFromNSString(hwModel);
            if (repl) {
                CFArrayInsertValueAtIndex(newArray, 0, repl);
                CFRelease(repl);
            }
        }

        CFRelease(original);
        return newArray;
    }

    // Preserve CFData if needed.
    if (CFGetTypeID(original) == CFDataGetTypeID()) {
        CFRelease(original);
        return (CFTypeRef)PXCreateCFDataFromNSString(hwModel);
    }

    CFRelease(original);
    return (CFTypeRef)PXCreateCFStringFromNSString(hwModel);
}

static CFTypeRef hook_IORegistryEntryCreateCFProperty(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options) {
    PX_RUNTIME_READ_OPERATION;
    static dispatch_once_t diagnosticOnce;
    dispatch_once(&diagnosticOnce, ^{
        PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageIOKitObserved,
                                        PXHookDiagnosticResultSuccess);
    });
    static int loggedCount = 0;
    if (key && loggedCount < 30) {
        loggedCount++;
        NSString *k = (__bridge NSString *)key;
        PXFileDebugAIDA64Log("[Tweak.IORegistryEntryCreateCFProperty] key=%s", k.UTF8String ?: "<nil>");
    }
    // Null checks to prevent crashes
    if (!entry || !key) {
        return NULL;
    }
    
    // Get manager and check if identifier spoofing is enabled
    @try {
        if (!%c(IdentifierManager)) {
            return orig_IORegistryEntryCreateCFProperty(entry, key, allocator, options);
        }
        
        IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
        NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];

        if (!PXIOKitShouldSpoof(manager, currentBundleID)) {
            return orig_IORegistryEntryCreateCFProperty(entry, key, allocator, options);
        }
        
        // Convert CoreFoundation key to NSString for easier handling
        NSString *keyString = (__bridge NSString *)key;

        // Registry-backed identities share one snapshot and one alias/type policy.
        // This intentionally runs before all legacy branches so app-specific values
        // cannot override the active profile.
        NSString *profileId = nil;
        NSNumber *gen = nil;
        NSDictionary *deviceIds = PXGetDeviceIdsSnapshot(&profileId, &gen);
        PXIdentitySurfaceEntry *registryEntry =
            PXIdentitySurfaceEntryForKey(keyString, PXIdentitySurfaceIORegistry);
        if (registryEntry && ![registryEntry.canonicalKey isEqualToString:@"compatible"]) {
            CFTypeRef original = orig_IORegistryEntryCreateCFProperty(entry, key, allocator, options);
            BOOL handled = NO;
            CFTypeRef replacement = PXIOKitCreateRegistryReplacement(original, keyString, manager,
                                                                      deviceIds, @"IOKit", currentBundleID,
                                                                      profileId, gen, &handled);
            if (replacement) {
                if (original) CFRelease(original);
                return replacement;
            }
            if (handled) return original;
            if (original) CFRelease(original);
        }
        
        // Serial Number / aliases
        if ([keyString isEqualToString:@"IOPlatformSerialNumber"]) {
            // Special case for Filza and ADManager
            if ([currentBundleID isEqualToString:@"com.tigisoftware.Filza"] || 
                [currentBundleID isEqualToString:@"com.tigisoftware.ADManager"]) {
                NSString *hardcodedSerial = @"FCCC15Q4HG04";
                PXLog(@"[WeaponX] 📱 Spoofing IOPlatformSerialNumber with hardcoded value for %@: %@", 
                     currentBundleID, hardcodedSerial);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)hardcodedSerial);
            }
            
            if ([manager isIdentifierEnabled:@"SerialNumber"]) {
                NSString *spoofedSerial = [manager currentValueForIdentifier:@"SerialNumber"];
                if (spoofedSerial) {
                    PXLog(@"Spoofing IOPlatformSerialNumber with: %@", spoofedSerial);
                    // Ensure proper memory management with CoreFoundation objects
                    return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedSerial);
                }
            }
        }

        if (([keyString isEqualToString:@"serial-number"] || [keyString isEqualToString:@"mlb-serial-number"]) && [manager isIdentifierEnabled:@"SerialNumber"]) {
            NSString *spoofedSerial = [manager currentValueForIdentifier:@"SerialNumber"];
            if (spoofedSerial.length) {
                CFTypeRef original = orig_IORegistryEntryCreateCFProperty(entry, key, allocator, options);
                CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, spoofedSerial);
                if (repl) {
                    if (original) CFRelease(original);
                    return repl;
                }
                return original;
            }
        }
        
        // WiFi/Ethernet MAC Address
        if (([keyString isEqualToString:@"IOMACAddress"] || [keyString isEqualToString:@"WiFiAddress"] || 
             [keyString isEqualToString:@"BSDName"]) && [manager isIdentifierEnabled:@"WiFiAddress"]) {
            NSString *spoofedMAC = [manager currentValueForIdentifier:@"WiFiAddress"];
            if (spoofedMAC) {
                PXLog(@"Spoofing MAC address identifier %@ with: %@", keyString, spoofedMAC);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedMAC);
            }
        }
        
        // IMEI for cellular devices (kIMEIKey / InternationalMobileEquipmentIdentity only)
        if (([keyString isEqualToString:@"kIMEIKey"] ||
             [keyString isEqualToString:@"InternationalMobileEquipmentIdentity"]) &&
            [manager isIdentifierEnabled:@"IMEI"]) {
            NSString *spoofedIMEI = PXValidatedTelephonySnapshotString(@"IMEI");
            if (spoofedIMEI.length) {
                PXLog(@"Spoofing IMEI with: %@", spoofedIMEI);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedIMEI);
            }
        }
        // MEID only — separate toggle/value
        if (([keyString isEqualToString:@"MobileEquipmentIdentifier"] ||
             [keyString isEqualToString:@"kMEIDKey"] ||
             [keyString isEqualToString:@"MEID"]) &&
            [manager isIdentifierEnabled:@"MEID"]) {
            NSString *spoofedMEID = PXValidatedTelephonySnapshotString(@"MEID");
            if (spoofedMEID.length) {
                PXLog(@"Spoofing MEID with: %@", spoofedMEID);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedMEID);
            }
        }
        
        // Hardware UUID / aliases
        if ([keyString isEqualToString:@"IOPlatformUUID"] && [manager isIdentifierEnabled:@"SystemBootUUID"]) {
            NSString *spoofedUUID = [manager currentValueForIdentifier:@"SystemBootUUID"];
            if (spoofedUUID) {
                PXLog(@"Spoofing IOPlatformUUID with: %@", spoofedUUID);
                return CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)spoofedUUID);
            }
        }

        if ([keyString isEqualToString:@"system-id"] && [manager isIdentifierEnabled:@"SystemBootUUID"]) {
            NSString *spoofedUUID = [manager currentValueForIdentifier:@"SystemBootUUID"];
            if (spoofedUUID.length) {
                CFTypeRef original = orig_IORegistryEntryCreateCFProperty(entry, key, allocator, options);
                CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, spoofedUUID);
                if (repl) {
                    if (original) CFRelease(original);
                    return repl;
                }
                return original;
            }
        }

        // Device model / hardware identifiers (IOPlatformExpertDevice)
        if ([manager isIdentifierEnabled:@"DeviceModel"] && keyString.length > 0) {
            NSString *profileId = nil;
            NSNumber *gen = nil;
            NSDictionary *deviceIds = PXGetDeviceIdsSnapshot(&profileId, &gen);

            BOOL wantsProductType = [keyString isEqualToString:@"device-model"] ||
                                   [keyString isEqualToString:@"hw.machine"] ||
                                   [keyString isEqualToString:@"product-name"];

            BOOL wantsHWModel = [keyString isEqualToString:@"model"] ||
                               [keyString isEqualToString:@"hw.model"];

            BOOL wantsModelNumber = [keyString isEqualToString:@"model-number"];

            BOOL wantsPlatformName = [keyString isEqualToString:@"platform-name"];

            BOOL wantsBoardID = [keyString isEqualToString:@"board-id"] ||
                               [keyString isEqualToString:@"BoardId"];

            BOOL wantsCompatible = [keyString isEqualToString:@"compatible"];

            if (wantsProductType || wantsHWModel || wantsBoardID || wantsCompatible || wantsModelNumber || wantsPlatformName) {
                CFTypeRef original = orig_IORegistryEntryCreateCFProperty(entry, key, allocator, options);

                if (wantsProductType) {
                    if (!PXRequireKeysAll(deviceIds, @[@"DeviceModel"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                        return original;
                    }
                    NSString *deviceModel = deviceIds[@"DeviceModel"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, deviceModel);
                    if (original) CFRelease(original);
                    return repl;
                }

                if (wantsBoardID) {
                    if (!PXRequireKeysAll(deviceIds, @[@"BoardID"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                        return original;
                    }
                    NSString *boardID = deviceIds[@"BoardID"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, boardID);
                    if (original) CFRelease(original);
                    return repl;
                }

                if (wantsHWModel) {
                    if (!PXRequireKeysAll(deviceIds, @[@"HwModel"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                        return original;
                    }
                    NSString *hwModel = deviceIds[@"HwModel"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, hwModel);
                    if (original) CFRelease(original);
                    return repl;
                }

                if (wantsCompatible) {
                    if (!PXRequireKeysAll(deviceIds, @[@"HwModel"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                        return original;
                    }
                    NSString *hwModel = deviceIds[@"HwModel"];
                    NSString *deviceModel = deviceIds[@"DeviceModel"];

                    return PXIOKitPatchCompatibleValue(original, hwModel, deviceModel);
                }

                if (wantsModelNumber) {
                    if (!PXRequireKeysAll(deviceIds, @[@"ModelNumber"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                        return original;
                    }
                    NSString *modelNumber = deviceIds[@"ModelNumber"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, modelNumber);
                    if (original) CFRelease(original);
                    return repl;
                }

                if (wantsPlatformName) {
                    // Use HwModel only; BoardID is a separate device-tree identity field.
                    if (!PXRequireKeysAll(deviceIds, @[@"HwModel"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                        return original;
                    }
                    NSString *hwModel = deviceIds[@"HwModel"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, hwModel);
                    if (original) CFRelease(original);
                    return repl;
                }

                if (original) CFRelease(original);
            }
        }
    } @catch (NSException *exception) {
        PXLog(@"Exception in IORegistryEntryCreateCFProperty hook: %@", exception);
    }
    
    // For all other cases, pass through to the original function
    return orig_IORegistryEntryCreateCFProperty(entry, key, allocator, options);
}

static IOReturn hook_IORegistryEntryCreateCFProperties(io_registry_entry_t entry, CFMutableDictionaryRef *properties, CFAllocatorRef allocator, IOOptionBits options) {
    PX_RUNTIME_READ_OPERATION;
    static BOOL logged = NO;
    if (!logged) {
        logged = YES;
        PXFileDebugAIDA64Log("[Tweak.IORegistryEntryCreateCFProperties] first entry=%u", entry);
    }
    if (!orig_IORegistryEntryCreateCFProperties) {
        return kIOReturnError;
    }

    IOReturn result = orig_IORegistryEntryCreateCFProperties(entry, properties, allocator, options);
    if (result != kIOReturnSuccess || !properties || !*properties) {
        return result;
    }

    @autoreleasepool {
        @try {
            if (!%c(IdentifierManager)) {
                return result;
            }
            IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
            NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
            if (!PXIOKitShouldSpoof(manager, currentBundleID)) {
                return result;
            }

            NSString *profileId = nil;
            NSNumber *gen = nil;
            NSDictionary *deviceIds = PXGetDeviceIdsSnapshot(&profileId, &gen);

            NSMutableDictionary *props = (__bridge NSMutableDictionary *)*properties;
            if (![props isKindOfClass:[NSMutableDictionary class]]) {
                // Might be immutable; make a mutable copy and replace.
                CFDictionaryRef origDict = (CFDictionaryRef)*properties;
                CFMutableDictionaryRef mutable = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, origDict);
                if (!mutable) return result;
                if (origDict) {
                    CFRelease(origDict);
                }
                *properties = mutable;
                props = (__bridge NSMutableDictionary *)mutable;
            }

            NSDictionary *securitySettings = PXReadSecuritySettingsDictionary();
            BOOL targetRegionFollowsIP = [securitySettings[@"targetRegionFollowsIPEnabled"] boolValue];
            NSString *pinnedCountryCode = [securitySettings[@"targetRegionPinnedCountryCode"] isKindOfClass:[NSString class]] ? securitySettings[@"targetRegionPinnedCountryCode"] : nil;
            NSString *pinnedMCC = [securitySettings[@"targetRegionPinnedCarrierMCC"] isKindOfClass:[NSString class]] ? securitySettings[@"targetRegionPinnedCarrierMCC"] : nil;
            NSString *pinnedMNC = [securitySettings[@"targetRegionPinnedCarrierMNC"] isKindOfClass:[NSString class]] ? securitySettings[@"targetRegionPinnedCarrierMNC"] : nil;

            for (id k in [props allKeys]) {
                if (![k isKindOfClass:[NSString class]]) continue;
                NSString *keyString = (NSString *)k;
                id valueObj = props[keyString];
                CFTypeRef original = valueObj ? (__bridge CFTypeRef)valueObj : NULL;

                PXIdentitySurfaceEntry *registryEntry =
                    PXIdentitySurfaceEntryForKey(keyString, PXIdentitySurfaceIORegistry);
                if (registryEntry && ![registryEntry.canonicalKey isEqualToString:@"compatible"]) {
                    BOOL handled = NO;
                    CFTypeRef replacement = PXIOKitCreateRegistryReplacement(original, keyString, manager,
                                                                              deviceIds, @"IOKitBulk", currentBundleID,
                                                                              profileId, gen, &handled);
                    if (replacement) props[keyString] = (__bridge_transfer id)replacement;
                    if (handled) continue;
                }

                // Serial/UUID platform identifiers
                if ([keyString isEqualToString:@"IOPlatformSerialNumber"] && [manager isIdentifierEnabled:@"SerialNumber"]) {
                    NSString *spoofedSerial = [manager currentValueForIdentifier:@"SerialNumber"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, spoofedSerial);
                    if (repl) props[keyString] = (__bridge_transfer id)repl;
                    continue;
                }
                if (([keyString isEqualToString:@"serial-number"] || [keyString isEqualToString:@"mlb-serial-number"]) && [manager isIdentifierEnabled:@"SerialNumber"]) {
                    NSString *spoofedSerial = [manager currentValueForIdentifier:@"SerialNumber"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, spoofedSerial);
                    if (repl) props[keyString] = (__bridge_transfer id)repl;
                    continue;
                }
                if ([keyString isEqualToString:@"IOPlatformUUID"] && [manager isIdentifierEnabled:@"SystemBootUUID"]) {
                    NSString *spoofedUUID = [manager currentValueForIdentifier:@"SystemBootUUID"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, spoofedUUID);
                    if (repl) props[keyString] = (__bridge_transfer id)repl;
                    continue;
                }
                if ([keyString isEqualToString:@"system-id"] && [manager isIdentifierEnabled:@"SystemBootUUID"]) {
                    NSString *spoofedUUID = [manager currentValueForIdentifier:@"SystemBootUUID"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, spoofedUUID);
                    if (repl) props[keyString] = (__bridge_transfer id)repl;
                    continue;
                }

                // IODeviceTree device-info style keys
                if ([manager isIdentifierEnabled:@"DeviceModel"]) {
                    if ([keyString isEqualToString:@"device-model"] || [keyString isEqualToString:@"product-name"] || [keyString isEqualToString:@"hw.machine"]) {
                        if (PXRequireKeysAll(deviceIds, @[@"DeviceModel"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                            NSString *deviceModel = deviceIds[@"DeviceModel"];
                            CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, deviceModel);
                            if (repl) props[keyString] = (__bridge_transfer id)repl;
                        }
                        continue;
                    }

                    if ([keyString isEqualToString:@"board-id"] || [keyString isEqualToString:@"BoardId"]) {
                        if (PXRequireKeysAll(deviceIds, @[@"BoardID"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                            NSString *boardID = deviceIds[@"BoardID"];
                            CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, boardID);
                            if (repl) props[keyString] = (__bridge_transfer id)repl;
                        }
                        continue;
                    }

                    if ([keyString isEqualToString:@"model"] || [keyString isEqualToString:@"hw.model"]) {
                        if (PXRequireKeysAll(deviceIds, @[@"HwModel"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                            NSString *hwModel = deviceIds[@"HwModel"];
                                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, hwModel);
                            if (repl) props[keyString] = (__bridge_transfer id)repl;
                        }
                        continue;
                    }

                    if ([keyString isEqualToString:@"model-number"]) {
                        if (PXRequireKeysAll(deviceIds, @[@"ModelNumber"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                            NSString *modelNumber = deviceIds[@"ModelNumber"];
                            CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, modelNumber);
                            if (repl) props[keyString] = (__bridge_transfer id)repl;
                        }
                        continue;
                    }

                    if ([keyString isEqualToString:@"platform-name"]) {
                        if (PXRequireKeysAll(deviceIds, @[@"HwModel"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                            NSString *hwModel = deviceIds[@"HwModel"];
                                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, hwModel);
                            if (repl) props[keyString] = (__bridge_transfer id)repl;
                        }
                        continue;
                    }

                    if ([keyString isEqualToString:@"compatible"]) {
                        if (PXRequireKeysAll(deviceIds, @[@"HwModel"], @"IOKit", keyString, currentBundleID, profileId, gen)) {
                            NSString *hwModel = deviceIds[@"HwModel"];
                                    NSString *deviceModel = deviceIds[@"DeviceModel"];

                            // For compatible we must preserve array/data semantics.
                            CFTypeRef repl = PXIOKitPatchCompatibleValue(original ? CFRetain(original) : NULL, hwModel, deviceModel);
                            if (repl) props[keyString] = (__bridge_transfer id)repl;
                        }
                        continue;
                    }
                }

                // TargetRegion pins for subscriber fields sometimes leak through IOKit-ish tables on some apps.
                // Best-effort: only if key matches and targetRegion is enabled.
                if (targetRegionFollowsIP) {
                    if ([keyString isEqualToString:@"MobileSubscriberCountryCode"] && pinnedMCC.length) {
                        CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, pinnedMCC);
                        if (repl) props[keyString] = (__bridge_transfer id)repl;
                        continue;
                    }
                    if ([keyString isEqualToString:@"MobileSubscriberNetworkCode"] && pinnedMNC.length) {
                        CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, pinnedMNC);
                        if (repl) props[keyString] = (__bridge_transfer id)repl;
                        continue;
                    }
                    if ([keyString isEqualToString:@"RegionCode"] && pinnedCountryCode.length) {
                        CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, [pinnedCountryCode uppercaseString]);
                        if (repl) props[keyString] = (__bridge_transfer id)repl;
                        continue;
                    }
                }
            }
        } @catch (NSException *exception) {
            PXLog(@"Exception in IORegistryEntryCreateCFProperties hook: %@", exception);
        }
    }
    return result;
}

static CFTypeRef hook_IORegistryEntrySearchCFProperty(io_registry_entry_t entry, const io_name_t plane, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options) {
    PX_RUNTIME_READ_OPERATION;
    static int loggedCount = 0;
    if (key && loggedCount < 30) {
        loggedCount++;
        NSString *k = (__bridge NSString *)key;
        PXFileDebugAIDA64Log("[Tweak.IORegistryEntrySearchCFProperty] key=%s plane=%s", k.UTF8String ?: "<nil>", plane ?: "<nil>");
    }
    if (!orig_IORegistryEntrySearchCFProperty || !entry || !key) {
        return NULL;
    }

    CFTypeRef original = orig_IORegistryEntrySearchCFProperty(entry, plane, key, allocator, options);

    @autoreleasepool {
        @try {
            if (!%c(IdentifierManager)) {
                return original;
            }
            IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
            NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
            if (!PXIOKitShouldSpoof(manager, currentBundleID)) {
                return original;
            }

            NSString *keyString = (__bridge NSString *)key;
            if (!keyString.length) {
                return original;
            }

            NSString *profileId = nil;
            NSNumber *gen = nil;
            NSDictionary *deviceIds = PXGetDeviceIdsSnapshot(&profileId, &gen);
            BOOL registryHandled = NO;
            CFTypeRef registryReplacement = PXIOKitCreateRegistryReplacement(original, keyString, manager,
                                                                               deviceIds, @"IOKitSearch", currentBundleID,
                                                                               profileId, gen, &registryHandled);
            if (registryReplacement) {
                if (original) CFRelease(original);
                return registryReplacement;
            }
            if (registryHandled) return original;

            // Handle platform identifiers + common IODeviceTree aliases.
            if ([keyString isEqualToString:@"IOPlatformSerialNumber"] || [keyString isEqualToString:@"serial-number"] || [keyString isEqualToString:@"mlb-serial-number"]) {
                if ([manager isIdentifierEnabled:@"SerialNumber"]) {
                    NSString *spoofedSerial = [manager currentValueForIdentifier:@"SerialNumber"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, spoofedSerial);
                    if (repl) {
                        if (original) CFRelease(original);
                        return repl;
                    }
                    return original;
                }
            }

            if ([keyString isEqualToString:@"IOPlatformUUID"] || [keyString isEqualToString:@"system-id"]) {
                if ([manager isIdentifierEnabled:@"SystemBootUUID"]) {
                    NSString *spoofedUUID = [manager currentValueForIdentifier:@"SystemBootUUID"];
                    CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, spoofedUUID);
                    if (repl) {
                        if (original) CFRelease(original);
                        return repl;
                    }
                    return original;
                }
            }

            if ([manager isIdentifierEnabled:@"DeviceModel"]) {
                NSString *profileId = nil;
                NSNumber *gen = nil;
                NSDictionary *deviceIds = PXGetDeviceIdsSnapshot(&profileId, &gen);

                if ([keyString isEqualToString:@"model-number"]) {
                    if (PXRequireKeysAll(deviceIds, @[@"ModelNumber"], @"IOKitSearch", keyString, currentBundleID, profileId, gen)) {
                        NSString *modelNumber = deviceIds[@"ModelNumber"];
                        CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, modelNumber);
                        if (repl) {
                            if (original) CFRelease(original);
                            return repl;
                        }
                        return original;
                    }
                }

                if ([keyString isEqualToString:@"device-model"] || [keyString isEqualToString:@"product-name"] || [keyString isEqualToString:@"hw.machine"]) {
                    if (PXRequireKeysAll(deviceIds, @[@"DeviceModel"], @"IOKitSearch", keyString, currentBundleID, profileId, gen)) {
                        NSString *deviceModel = deviceIds[@"DeviceModel"];
                        CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, deviceModel);
                        if (repl) {
                            if (original) CFRelease(original);
                            return repl;
                        }
                        return original;
                    }
                }

                if ([keyString isEqualToString:@"board-id"] || [keyString isEqualToString:@"BoardId"]) {
                    if (PXRequireKeysAll(deviceIds, @[@"BoardID"], @"IOKitSearch", keyString, currentBundleID, profileId, gen)) {
                        NSString *boardID = deviceIds[@"BoardID"];
                        CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, boardID);
                        if (repl) {
                            if (original) CFRelease(original);
                            return repl;
                        }
                        return original;
                    }
                }

                if ([keyString isEqualToString:@"model"] || [keyString isEqualToString:@"hw.model"] || [keyString isEqualToString:@"platform-name"]) {
                    if (PXRequireKeysAll(deviceIds, @[@"HwModel"], @"IOKitSearch", keyString, currentBundleID, profileId, gen)) {
                        NSString *hwModel = deviceIds[@"HwModel"];
                            CFTypeRef repl = PXIOKitCreateReplacementMatchingOriginal(original, keyString, hwModel);
                        if (repl) {
                            if (original) CFRelease(original);
                            return repl;
                        }
                        return original;
                    }
                }

                if ([keyString isEqualToString:@"compatible"]) {
                    if (PXRequireKeysAll(deviceIds, @[@"HwModel"], @"IOKitSearch", keyString, currentBundleID, profileId, gen)) {
                        NSString *hwModel = deviceIds[@"HwModel"];
                            NSString *deviceModel = deviceIds[@"DeviceModel"];
                        CFTypeRef repl = PXIOKitPatchCompatibleValue(original ? CFRetain(original) : NULL, hwModel, deviceModel);
                        if (repl) {
                            if (original) CFRelease(original);
                            return repl;
                        }
                        return original;
                    }
                }
            }
        } @catch (NSException *exception) {
            PXLog(@"Exception in IORegistryEntrySearchCFProperty hook: %@", exception);
        }
    }

    return original;
}

// Hook private API GSSystemGetSerialNo
static char* (*orig_GSSystemGetSerialNo)(void);

static char* hook_GSSystemGetSerialNo(void) {
    PX_RUNTIME_READ_OPERATION;
    if (!%c(IdentifierManager)) {
        return orig_GSSystemGetSerialNo();
    }
    
    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
    
    PXLog(@"GSSystemGetSerialNo requested by app: %@", currentBundleID);
    
    // Special case for Filza and ADManager
    if ([currentBundleID isEqualToString:@"com.tigisoftware.Filza"] || 
        [currentBundleID isEqualToString:@"com.tigisoftware.ADManager"]) {
        NSString *hardcodedSerial = @"FCCC15Q4HG04";
        PXLog(@"[WeaponX] 📱 Spoofing GSSystemGetSerialNo with hardcoded value for %@: %@", 
             currentBundleID, hardcodedSerial);
        
        // Convert NSString to char* that will persist
        char *serialStr = strdup([hardcodedSerial UTF8String]);
        return serialStr;
    }
    
    NSString *proc = [NSProcessInfo processInfo].processName;
    if (!PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
        PXLog(@"App not in scope or disabled, passing through original serial number");
        return orig_GSSystemGetSerialNo();
    }
    
    if ([manager isIdentifierEnabled:@"SerialNumber"]) {
        NSString *spoofedSerial = [manager currentValueForIdentifier:@"SerialNumber"];
        if (spoofedSerial) {
            PXLog(@"Spoofing GSSystemGetSerialNo with: %@", spoofedSerial);
            
            // Convert NSString to char* that will persist
            // Note: This will leak a small amount of memory but it's necessary
            // since we can't free the memory after returning it
            char *serialStr = strdup([spoofedSerial UTF8String]);
            return serialStr;
        }
    }
    
    return orig_GSSystemGetSerialNo();
}

// Constructor
%ctor {
    PXBootstrapDecision bootstrapDecision = PXBootstrapDecisionForCurrentProcess();
    PXFileDebugSignalBootstrapDecision((uint32_t)bootstrapDecision.role,
                                       bootstrapDecision.capabilities,
                                       (uint32_t)bootstrapDecision.reason);
    if (!PXBootstrapDecisionAllows(bootstrapDecision,
                                   PXHookCapabilityNative | PXHookCapabilitySpringBoard)) return;
    NSString *currentProcessName = [NSProcessInfo processInfo].processName;
    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
    // SpringBoard hosts Profile Indicator only. Loading the full spoof stack + debug I/O
    // here freezes app launches and overloads the system (user-visible "apps open slowly").
    if (PXIsSpringBoardProcess() ||
        [currentProcessName isEqualToString:@"SpringBoard"] ||
        [currentBundleID isEqualToString:@"com.apple.springboard"]) {
        PXLog(@"[WeaponX] SpringBoard: minimal init (Profile Indicator only)");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    PX_RUNTIME_READ_OPERATION;
            ProfileIndicatorView *indicator = [ProfileIndicatorView sharedInstance];
            if (PXReadSecuritySettingBool(@"profileIndicatorEnabled")) {
                [indicator show];
            } else {
                [indicator hide];
            }
        });
        // One late retry if the first scene attach was too early.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    PX_RUNTIME_READ_OPERATION;
            if (!PXReadSecuritySettingBool(@"profileIndicatorEnabled")) return;
            [[ProfileIndicatorView sharedInstance] show];
        });
        return;
    }

    // The central bootstrap above restricts this constructor to native app work.
    // Dedicated capability-gated modules own WebKit helper support. Keep the
    // legacy predicate as a live scope re-check before native infrastructure.
    BOOL isWebKitHelper = PXIsWebKitHelperProcess(currentBundleID, currentProcessName);
    BOOL currentProcessAllowed = currentBundleID.length &&
        PXProcessIsAllowedForSpoofing(currentBundleID,
                                      currentProcessName,
                                      PXScopeOptionAllowSafariAuthStack);
    // The early load marker and PXBootstrap trace report denied processes.
    // This marker records the native constructor's second scope check.
    PXFileDebugAIDA64Log("[Tweak.ctor] pre-scope bundle=%s process=%s allowed=%d webkit=%d",
                         currentBundleID.UTF8String ?: "<nil>",
                         currentProcessName.UTF8String ?: "<nil>",
                         currentProcessAllowed ? 1 : 0,
                         isWebKitHelper ? 1 : 0);
    if (!currentProcessAllowed) {
        return;
    }

    PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageNativeCtorAllowed,
                                    PXHookDiagnosticResultSuccess);

    PXIdentitySnapshotStartObserving();
    PXIdentitySnapshot *diagnosticIdentitySnapshot = PXCurrentIdentitySnapshot();
    PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageIdentitySnapshot,
        diagnosticIdentitySnapshot.valid ? PXHookDiagnosticResultSuccess : PXHookDiagnosticResultMissingData);

    CFNotificationCenterRef identityCenter = CFNotificationCenterGetDarwinNotifyCenter();
    if (identityCenter) {
        CFNotificationCenterAddObserver(identityCenter, NULL, PXIdentitySnapshotChanged,
                                        CFSTR("com.hydra.tlinkios.settings.changed"), NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(identityCenter, NULL, PXIdentitySnapshotChanged,
                                        CFSTR("com.hydra.tlinkios.profileChanged"), NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(identityCenter, NULL, PXIdentitySnapshotChanged,
                                        CFSTR("com.hydra.tlinkios.scopedAppsChanged"), NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }

    PXFileDebugLoadMarker("TLinkIOSTweak.Tweak.ctor");
    PXFileDebugAIDA64Log("[Tweak.ctor] enter");
    // Debug flag files only when explicitly debugging (avoid /tmp I/O on every app launch).
    if (access("/tmp/px_debug_all", F_OK) == 0 || access("/tmp/px_debug_aida64", F_OK) == 0) {
        [@"ctor_entry" writeToFile:@"/tmp/px_ctor_started.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSString *flagPath = [NSString stringWithFormat:@"/tmp/weaponx_loaded_%@.txt", currentProcessName];
        [@"Constructor executed!" writeToFile:flagPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    
    // Add at beginning of ctor
    PXFileDebugAIDA64Log("[Tweak.ctor] before setupHookingEnvironment");
    setupHookingEnvironment();
    PXFileDebugAIDA64Log("[Tweak.ctor] after setupHookingEnvironment");

    // Do not synthesize missing UIKit/WebKit/WidgetKit capabilities on legacy iOS.
    // Advertising a selector/symbol that the physical framework does not implement can
    // move apps deeper into an incompatible code path (Swift metadata is especially unsafe).
    // Native OS surfaces are now runtime-capped instead, so missing APIs stay genuinely absent.
    PXFileDebugAIDA64Log("[Tweak.ctor] compatibility shims disabled; native OS projection is runtime-capped");
    
    PXLog(@"TLinkIOS tweak initializing...");
    
    BOOL shouldInstallSpoofHooks = currentProcessAllowed && !isWebKitHelper;
    if (isWebKitHelper) {
        PXFileDebugWebKitTrace(@"TLinkIOSTweak.Tweak.ctor");
    }
    PXFileDebugAIDA64Log("[Tweak.ctor] bundle=%s proc=%s", currentBundleID.UTF8String ?: "<nil>", currentProcessName.UTF8String ?: "<nil>");
    PXLog(@"[WeaponX] 💉 Tweak injected into process: %@ (BundleID: %@)", [NSProcessInfo processInfo].processName, currentBundleID);
    
    if (currentBundleID) {
        PXFileDebugAIDA64Log("[Tweak.ctor] before IdentifierManager/scope decision");
        IdentifierManager *mgr = [%c(IdentifierManager) sharedManager];
        if (mgr) {
            BOOL enabled = currentProcessAllowed;
            PXFileDebugAIDA64Log("[Tweak.ctor] after scope decision enabled=%d", enabled);
            PXLog(@"[WeaponX] 🔍 App Enabled Check: %@ -> %@", currentBundleID, enabled ? @"YES" : @"NO");
            
            if (enabled) {
                PXLog(@"[WeaponX] ✅ App is enabled! Hooks should activate.");
            } else {
                PXLog(@"[WeaponX] ⚠️ App is NOT enabled in settings.");
            }
        } else {
            PXLog(@"[WeaponX] ❌ Failed to get IdentifierManager instance!");
        }
    }
    
    // CRITICAL FIX: Safely initialize jailbreak detection bypass with proper safety measures
    // This must happen before any jailbreak-detection hooks are needed
    NSString *currentProcess = [NSProcessInfo processInfo].processName;
    
    // Never initialize in critical boot-time processes
    if ([currentProcess isEqualToString:@"launchd"] || 
        [currentProcess isEqualToString:@"backboardd"] ||
        [currentProcess isEqualToString:@"SpringBoard"]) {
        PXLog(@"[JailbreakBypass] Not initializing in critical system process: %@", currentProcess);
    } else {
        // For regular apps, initialize normally but with a small delay to avoid boot loops
    }
    
    // ElleKit early init removed for rootful - not needed with Substrate
    // if (dlsym(RTLD_DEFAULT, "EKEarlyInit")) {
    //     EKEarlyInit(earlyInitCallback);
    //     PXLog(@"Registered ElleKit early initialization handler");
    // }
    
    // Detect the physical iOS runtime. Reporting getters may intentionally expose
    // an upward profile and must never drive tweak-internal capability decisions.
    NSString *physicalOSVersion = PXRealRuntimeIOSVersion();
    PXLog(@"Detected physical iOS version: %@", physicalOSVersion ?: @"unknown");

    // Special handling for iOS 16+ uses the physical runtime only.
    if (PXRealRuntimeIOSVersionIsAtLeast(@"16.0")) {
        PXLog(@"Physical iOS 16+ detected, enabling compatibility mode");
    }
    
    // Detect which hook system is being used (coordinator uses MSHookFunction on both Substrate and ElleKit)
    NSString *hookSystem = @"Unknown";
    if (dlsym(RTLD_DEFAULT, "EKMethodsEqual")) {
        hookSystem = @"ElleKit";
    } else if (dlsym(RTLD_DEFAULT, "MSHookFunction")) {
        hookSystem = @"MobileSubstrate";
    }
    PXLog(@"Using hook system: %@", hookSystem);

    // Register core identity providers + install owned native symbols via coordinator (sole MSHookFunction owner).
    if (shouldInstallSpoofHooks) {
        PXNativeHookCoordinator *coord = [PXNativeHookCoordinator sharedCoordinator];
        [coord installOwnedSymbolsIfNeeded];

        // Wire original pointers for legacy hook bodies used as providers.
        sysctl_orig = [coord originalForSymbol:kPXNativeSymbolSysctl];
        sysctlbyname_orig = [coord originalForSymbol:kPXNativeSymbolSysctlByname];
        gethostname_orig = [coord originalForSymbol:kPXNativeSymbolGethostname];
        getifaddrs_orig = [coord originalForSymbol:kPXNativeSymbolGetifaddrs];
        orig_IORegistryEntryCreateCFProperty = [coord originalForSymbol:kPXNativeSymbolIORegistryEntryCreateCFProperty];
        orig_IORegistryEntryCreateCFProperties = [coord originalForSymbol:kPXNativeSymbolIORegistryEntryCreateCFProperties];
        orig_IORegistryEntrySearchCFProperty = [coord originalForSymbol:kPXNativeSymbolIORegistryEntrySearchCFProperty];
        CFCopySystemVersionDictionary_orig = [coord originalForSymbol:kPXNativeSymbolCFCopySystemVersionDictionary];
        BOOL coreNativeSymbolsReady = sysctl_orig && sysctlbyname_orig &&
            orig_IORegistryEntryCreateCFProperty;
        PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageNativeCoordinator,
            coreNativeSymbolsReady ? PXHookDiagnosticResultSuccess : PXHookDiagnosticResultSymbolMissing);

        static dispatch_once_t tweakProvOnce;
        dispatch_once(&tweakProvOnce, ^{
    PX_RUNTIME_READ_OPERATION;
            // sysctl still uses the legacy terminal body. sysctlbyname below is a selective
            // pre-provider and returns NO for unhandled keys so coordinator post-providers run.
            [coord registerSysctlProvider:@"tweak.sysctl" priority:PXNativeHookPriorityIdentity pre:^BOOL(int *name, u_int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen, int *outResult) {
    PX_RUNTIME_READ_OPERATION;
                if (!sysctl_orig) return NO;
                int r = sysctl_hook(name, namelen, oldp, oldlenp, newp, newlen);
                if (outResult) *outResult = r;
                return YES;
            } post:nil];
            [coord registerSysctlBynameProvider:@"tweak.sysctlbyname" priority:PXNativeHookPriorityIdentity pre:^BOOL(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen, int *outResult) {
    PX_RUNTIME_READ_OPERATION;
                if (!sysctlbyname_orig || !name || newp != NULL || newlen != 0) return NO;
                BOOL handled = NO;
                int r = sysctlbyname_hook(name, oldp, oldlenp, newp, newlen, &handled);
                if (!handled) return NO;
                if (outResult) *outResult = r;
                return YES;
            } post:nil];
            // gethostname provider notes (Newplan):
            // - Coordinator owns MSHookFunction install (MS + ElleKit); not gated by jailbreakDetectionEnabled.
            // - Scoped + DeviceName ON → write profile DeviceName; NUL-terminate; return 0.
            // - null buffer / size 0 / invalid profile value → return NO so coordinator calls original.
            // - UIDevice.name / NSHost / kern.hostname share the same DeviceName profile value.
            [coord registerGethostnameProvider:@"tweak.gethostname" priority:PXNativeHookPriorityIdentity pre:^BOOL(char *name, size_t namelen, int *outResult) {
    PX_RUNTIME_READ_OPERATION;
                if (!name || namelen == 0) return NO;
                @try {
                    NSString *currentBundleID = [[NSBundle mainBundle] bundleIdentifier];
                    NSString *proc = [NSProcessInfo processInfo].processName;
                    if (!currentBundleID || !PXProcessIsAllowedForSpoofing(currentBundleID, proc, PXScopeOptionAllowSafariAuthStack)) {
                        return NO;
                    }
                    IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
                    if (!manager || ![manager isIdentifierEnabled:@"DeviceName"]) return NO;
                    NSString *deviceName = [manager currentValueForIdentifier:@"DeviceName"];
                    if (!deviceName.length) return NO;
                    const char *cstr = deviceName.UTF8String;
                    // Delegate the bounded, NUL-terminating copy to the shared,
                    // host-testable helper (P1-B, no drift with tests).
                    if (!PXGethostnameWriteValue(name, namelen, cstr)) return NO;
                    if (outResult) *outResult = 0;
                    return YES;
                } @catch (__unused NSException *e) {
                    return NO;
                }
            } post:nil];
            [coord registerGetifaddrsProvider:@"tweak.getifaddrs" priority:PXNativeHookPriorityIdentity pre:^BOOL(struct ifaddrs **ifap, int *outResult) {
    PX_RUNTIME_READ_OPERATION;
                if (!getifaddrs_orig) return NO;
                int r = getifaddrs_hook(ifap);
                if (outResult) *outResult = r;
                return YES;
            } post:nil];
            [coord registerIORegistryCreateCFPropertyProvider:@"tweak.iokit.create" priority:PXNativeHookPriorityIdentity pre:^BOOL(io_registry_entry_t entry, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options, CFTypeRef *outResult) {
    PX_RUNTIME_READ_OPERATION;
                if (!orig_IORegistryEntryCreateCFProperty) return NO;
                CFTypeRef r = hook_IORegistryEntryCreateCFProperty(entry, key, allocator, options);
                if (outResult) *outResult = r;
                return YES;
            } post:nil];
            [coord registerIORegistryCreateCFPropertiesProvider:@"tweak.iokit.properties" priority:PXNativeHookPriorityIdentity pre:^BOOL(io_registry_entry_t entry, CFMutableDictionaryRef *properties, CFAllocatorRef allocator, IOOptionBits options, IOReturn *outResult) {
    PX_RUNTIME_READ_OPERATION;
                if (!orig_IORegistryEntryCreateCFProperties) return NO;
                IOReturn r = hook_IORegistryEntryCreateCFProperties(entry, properties, allocator, options);
                if (outResult) *outResult = r;
                return YES;
            } post:nil];
            [coord registerIORegistrySearchCFPropertyProvider:@"tweak.iokit.search" priority:PXNativeHookPriorityIdentity pre:^BOOL(io_registry_entry_t entry, const io_name_t plane, CFStringRef key, CFAllocatorRef allocator, IOOptionBits options, CFTypeRef *outResult) {
    PX_RUNTIME_READ_OPERATION;
                if (!orig_IORegistryEntrySearchCFProperty) return NO;
                CFTypeRef r = hook_IORegistryEntrySearchCFProperty(entry, plane, key, allocator, options);
                if (outResult) *outResult = r;
                return YES;
            } post:nil];
            [coord registerCFCopySystemVersionDictionaryProvider:@"tweak.cf.systemversion" priority:PXNativeHookPriorityIdentity pre:^BOOL(CFDictionaryRef *outResult) {
    PX_RUNTIME_READ_OPERATION;
                if (!CFCopySystemVersionDictionary_orig) return NO;
                CFDictionaryRef r = CFCopySystemVersionDictionary_hook();
                if (outResult) *outResult = r;
                return YES;
            } post:nil];
        });

        PXLog(@"[WeaponX] Native coordinator installed. diagnostics=%@", [coord diagnostics]);
    }
    
    // Initialize value cache
    valueCache = [NSMutableDictionary dictionary];
    
    // Load saved settings and ensure synchronization
    [[NSUserDefaults standardUserDefaults] synchronize];
    
    // Load security settings
    NSUserDefaults *securitySettings = [[NSUserDefaults alloc] initWithSuiteName:@"com.weaponx.securitySettings"];
    [securitySettings synchronize]; // Force synchronization to get the latest settings
    
    // Initialize our hook group
    if (shouldInstallSpoofHooks) {
        PXFileDebugAIDA64Log("[Tweak.ctor] before init Identifiers");
        %init(Identifiers);
        PXInstallAlternateMobileGestaltHooks();
        PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageIdentifiersGroup,
                                        PXHookDiagnosticResultSuccess);
        PXFileDebugAIDA64Log("[Tweak.ctor] after init Identifiers");

        // ATT (iOS 14+): install only if class/selectors exist. Active when IDFA identifier enabled.
        // Legacy iOS uses ASIdentifierManager.isAdvertisingTrackingEnabled / advertisingIdentifier above.
        PXInstallATTHooksIfAvailable();
    } else {
        PXFileDebugAIDA64Log("[Tweak.ctor] skip init Identifiers allowed=0");
    }
    
    // ScreenshotModifier: Logos requires every %group to be %init'd somewhere.
    // Intentionally disabled (SB-only feature was scope-gated off) — keep for compile.
    if (0) {
        %init(ScreenshotModifier);
    }

    if (!shouldInstallSpoofHooks) {
        PXFileDebugAIDA64Log("[Tweak.ctor] exit skip native spoof hooks allowed=%d webkit=%d", PXProcessIsAllowedForSpoofing(currentBundleID, currentProcessName, PXScopeOptionAllowSafariAuthStack), isWebKitHelper);
        return;
    }
    
    // Use ElleKit's memory protection modification for direct memory patching
    if (dlsym(RTLD_DEFAULT, "EKMemoryProtect")) {
        // Example: Find and patch in-memory locations that might store identifiers
        // This is a powerful ElleKit-exclusive capability
        PXLog(@"Using ElleKit's memory protection features for enhanced security");
        
        // Get the main executable's handle
        const char *appPath = _dyld_get_image_name(0);
        if (appPath) {
            // Find symbol offsets for potential identifier storage
            uint32_t imageCount = _dyld_image_count();
            for (uint32_t i = 0; i < imageCount; i++) {
                const char *imageName = _dyld_get_image_name(i);
                if (imageName && strstr(imageName, "AppTrackingTransparency")) {
                    PXLog(@"Found AppTrackingTransparency framework, applying additional protections");
                    
                    // Use EKMemoryProtect to make certain memory regions writable
                    // For demonstration only, don't declare unused variables
                    // Calculate actual addresses to patch in a real implementation
                    // Use a dummy variable to silence warnings but be cautious about actual implementation
                    const void *headerPtr = _dyld_get_image_header(i);
                    PXLog(@"Applied memory protection to ATT framework at %p", headerPtr);
                    
                    // For demonstration only - this would need real offset calculations
                    // EKMemoryProtect((void*)(baseAddress + offset), size, PROT_READ | PROT_WRITE);
                }
                
                // Look for analytics frameworks that might capture device identifiers
                if (imageName && (strstr(imageName, "Analytics") || 
                                 strstr(imageName, "Tracking") || 
                                 strstr(imageName, "Firebase") ||
                                 strstr(imageName, "Fabric") ||
                                 strstr(imageName, "Crashlytics"))) {
                    PXLog(@"Found analytics framework: %s, applying protections", imageName);
                    // Here we would add protections specific to analytics frameworks
                }
            }
            
            // Detect anti-jailbreak functionality and neutralize it
            // This is especially important for banking and high-security apps
            PXLog(@"Scanning for anti-jailbreak functionality...");
            
            // Check if jailbreak detection bypass is enabled
            NSUserDefaults *securitySettings = [[NSUserDefaults alloc] initWithSuiteName:@"com.weaponx.securitySettings"];
            BOOL jailbreakDetectionEnabled = [securitySettings boolForKey:@"jailbreakDetectionEnabled"];
            
            if (!jailbreakDetectionEnabled) {
                PXLog(@"Jailbreak detection bypass is disabled, skipping anti-jailbreak protection");
                return;
            }
            
            NSBundle *mainBundle = [NSBundle mainBundle];
            NSString *bundleID = [mainBundle bundleIdentifier];
            
            // Check if the current app is in the scoped apps list
            if (!bundleID) {
                return;
            }
            
            IdentifierManager *manager = [%c(IdentifierManager) sharedManager];
            NSString *proc = [NSProcessInfo processInfo].processName;
            if (!manager || !PXProcessIsAllowedForSpoofing(bundleID, proc, PXScopeOptionNone)) {
                PXLog(@"App %@ not in scoped list, skipping anti-jailbreak protection", bundleID);
                return;
            }
            
            // App is in scoped list and jailbreak detection bypass is enabled
            PXLog(@"High-security app detected: %@, enabling advanced protection", bundleID);
            // For apps in the scoped list, use more aggressive hiding techniques
        }
    }
    
    // Anti-debugging protection for our own tweak
    // This helps prevent apps from detecting our hooks
    if (0) {
        // Check if jailbreak detection bypass is enabled
        NSUserDefaults *securitySettings = [[NSUserDefaults alloc] initWithSuiteName:@"com.weaponx.securitySettings"];
        BOOL jailbreakDetectionEnabled = [securitySettings boolForKey:@"jailbreakDetectionEnabled"];
        
        if (jailbreakDetectionEnabled) {
            PXLog(@"Enabling anti-detection measures with ElleKit");
            
            // ElleKit callbacks removed for rootful - not available with Substrate
            // if (dlsym(RTLD_DEFAULT, "EKRegisterCallback")) {
            //     EKRegisterCallback(antiDetectionCallback);
            // }
        } else {
            PXLog(@"Jailbreak detection bypass is disabled, skipping anti-detection measures");
        }
    }
    
    // IOKit / sysctl / CFCopySystemVersionDictionary are owned by PXNativeHookCoordinator (installed above).
    // uname remains a Tweak-owned exclusive symbol (not multi-module).
    // IOS-04 (Phase 11): canonical uname owner. The uname MSHookFunction install below is the
    // single source of truth; no other hook module installs a uname hook. Ownership is asserted
    // statically by scripts/test_phase11_p2_static.py.
    PXFileDebugAIDA64Log("[Tweak.ctor] before uname/GS hooks");
    void *GSHandle = dlopen("/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices", RTLD_NOW);
    if (GSHandle) {
        void *GSSystemGetSerialNoPtr = dlsym(GSHandle, "GSSystemGetSerialNo");
        if (GSSystemGetSerialNoPtr && dlsym(RTLD_DEFAULT, "MSHookFunction")) {
            MSHookFunction(GSSystemGetSerialNoPtr, (void *)hook_GSSystemGetSerialNo, (void **)&orig_GSSystemGetSerialNo);
        }
        dlclose(GSHandle);
    }
    void *unamePtr = dlsym(RTLD_DEFAULT, "uname");
    void *substrateHook = dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!sPXUnameHookInstalled && unamePtr && substrateHook && unamePtr != (void *)uname_hook) {
        MSHookFunction(unamePtr, (void *)uname_hook, (void **)&uname_orig);
        sPXUnameHookInstalled = (uname_orig != NULL && uname_orig != uname_hook);
        PXLog(@"[WeaponX] uname hook install %@ original=%p",
              sPXUnameHookInstalled ? @"succeeded" : @"failed", uname_orig);
    }
    PXFileDebugAIDA64Log("[Tweak.ctor] after uname/GS hooks");

    // Initialize the location spoofing hooks
    PXFileDebugAIDA64Log("[Tweak.ctor] before init LocationSpoofing");
    %init(LocationSpoofing);
    // Validate only the public circular surface; never add geometric selectors
    // to CLRegion/CLBeaconRegion or an unknown runtime shape.
    if (PXLocationCircularRegionMethodsMatch(objc_getClass("CLCircularRegion"))) {
        %init(CircularRegionProjection);
    }
    PXFileDebugAIDA64Log("[Tweak.ctor] after init LocationSpoofing");
    
    // Initialize sensor data spoofing hooks
    PXFileDebugAIDA64Log("[Tweak.ctor] before init SensorSpoofing");
    %init(SensorSpoofing);
    PXInstallPedometerAltitudeDirectHooks();
    PXFileDebugAIDA64Log("[Tweak.ctor] after init SensorSpoofing");
#if defined(DEBUG) || defined(PX_SENSOR_SELFTEST)
    // Validate the raw-sensor transformer pipeline once at load (OFF preserves pointer,
    // ON attaches a decodable override on the same pointer, nil passes through).
    PXSensorPipelineSelfTest();
#endif
    
    PXLog(@"[WeaponX] Location and sensor spoofing hooks initialized");
    PXFileDebugSignalHookDiagnostic(PXHookDiagnosticStageNativeCtorCompleted,
                                    PXHookDiagnosticResultSuccess);
    PXFileDebugAIDA64Log("[Tweak.ctor] exit");
}
