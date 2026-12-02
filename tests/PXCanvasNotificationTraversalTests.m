#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <os/lock.h>
#include <stdio.h>
#include <stdatomic.h>

// Real Foundation/identity table/mutex/GCD. These classes are controlled UI
// facades, not UIKit/WebKit; the installer is tested separately by R2F.
static NSUInteger gChecks, gFailures, gWindowsCalls, gInstalls, gMaxDepth, gDepth;
static atomic_uint gOffMain;
static NSUInteger gPublished = 1, gScopeCaptures;
static __thread NSUInteger gScopeDepth, gCaptured;
static BOOL gAppThrows, gWindowsThrows;
static NSMutableArray *gOrder;
#define CHECK(value, label) do { gChecks++; if (!(value)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
static void TouchUI(void) { if (![NSThread isMainThread]) atomic_fetch_add(&gOffMain, 1); }
static void Fault(void) { [NSException raise:@"fixture" format:@"UI boundary"]; }
typedef struct { NSUInteger previous; } PXFixtureScope;
static void ScopeBegin(PXFixtureScope *s) {
    s->previous = gScopeDepth++;
    if (!s->previous) { gCaptured = gPublished; gScopeCaptures++; }
}
static void ScopeEnd(PXFixtureScope *s) { gScopeDepth = s->previous; }
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
#define PX_RUNTIME_READ_OPERATION PXFixtureScope pxScope __attribute__((cleanup(ScopeEnd))) = {0}; ScopeBegin(&pxScope)
#else
#define PX_RUNTIME_READ_OPERATION ((void)0)
#endif
static NSUInteger PolicyGeneration(void) {
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    return gScopeDepth ? gCaptured : gPublished;
#else
    return gPublished;
#endif
}

@class UIView, WKUserContentController;
static void (*gSubviewAction)(UIView *);
static void (*gInstallAction)(WKUserContentController *);
static void (*gConfigurationAction)(void);
@interface UIView : NSObject
@property (nonatomic, copy) NSArray *nodes;
@property (nonatomic, readonly) NSArray *subviews;
@property (nonatomic) BOOL subviewsThrows;
@end
@implementation UIView
- (NSArray *)subviews {
    TouchUI();
    if (gSubviewAction) { void (*action)(UIView *) = gSubviewAction; gSubviewAction = NULL; action(self); }
    if (_subviewsThrows) Fault();
    return _nodes ?: @[];
}
// Identity tracking must never send these arbitrary UIView overrides.
- (NSUInteger)hash { Fault(); return 0; }
- (BOOL)isEqual:(id)object { @try { Fault(); return NO; } @finally { object = nil; } }
@end
@interface UIWindow : UIView @end
@implementation UIWindow @end
@interface WKUserContentController : NSObject
@property (nonatomic) NSUInteger tag, installs, generation;
@property (nonatomic) BOOL installThrows;
@end
@implementation WKUserContentController @end
@interface WKWebViewConfiguration : NSObject
@property (nonatomic, strong) WKUserContentController *content;
@property (nonatomic, readonly) WKUserContentController *userContentController;
@property (nonatomic) BOOL controllerThrows;
@end
@implementation WKWebViewConfiguration
- (WKUserContentController *)userContentController {
    TouchUI(); if (_controllerThrows) Fault(); return _content;
}
@end
@interface WKWebView : UIView
@property (nonatomic, strong) WKWebViewConfiguration *config;
@property (nonatomic, readonly) WKWebViewConfiguration *configuration;
@property (nonatomic) BOOL configurationThrows;
@end
@implementation WKWebView
- (WKWebViewConfiguration *)configuration {
    TouchUI();
    if (gConfigurationAction) { void (*action)(void) = gConfigurationAction; gConfigurationAction = NULL; action(); }
    if (_configurationThrows) Fault();
    return _config;
}
@end
@interface UIApplication : NSObject
+ (instancetype)sharedApplication;
@end
static UIApplication *gApp;
static NSArray *gWindows;
@implementation UIApplication
+ (instancetype)sharedApplication { TouchUI(); if (gAppThrows) Fault(); return gApp; }
@end
static NSArray *PXApplicationWindows(void) {
    TouchUI(); gWindowsCalls++; if (gWindowsThrows) Fault(); return gWindows;
}
static void PXInstallDocumentStartSpoofScripts(WKUserContentController *controller) {
    @try {
        TouchUI(); if (!controller) return;
        gDepth++; if (gDepth > gMaxDepth) gMaxDepth = gDepth;
        @try {
            if (controller.installThrows) Fault();
            controller.installs++; controller.generation = PolicyGeneration(); gInstalls++;
            [gOrder addObject:@(controller.tag)];
            if (gInstallAction) { void (*action)(WKUserContentController *) = gInstallAction; gInstallAction = NULL; action(controller); }
        } @finally { gDepth--; }
    } @finally { controller = nil; }
}
#include "PXCanvasTraversal.inc"

static WKWebView *Web(NSUInteger tag) {
    WKWebView *web = [WKWebView new];
    web.config = [WKWebViewConfiguration new];
    web.config.content = [WKUserContentController new];
    web.config.content.tag = tag;
    return web;
}
static UIWindow *Window(NSArray *nodes) {
    @try { UIWindow *w = [UIWindow new]; w.nodes = nodes; return w; }
    @finally { nodes = nil; }
}
static void Drain(void) {
    // A barrier signals after all callbacks already queued ahead of it. The
    // scenarios only request one finite follow-up; deadline avoids a CI hang.
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!done && [deadline timeIntervalSinceNow] > 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    }
    CHECK(done, "main-queue fixture reaches its barrier without a retry spin");
}
static void Reset(void) {
    CHECK(!gCanvasStageQueued && !gCanvasStageRunning && !gCanvasStageAgain && !gScopeDepth, "scheduler and runtime scope are idle between scenarios");
    gWindows = nil; gApp = [UIApplication new]; gOrder = [NSMutableArray new];
    gAppThrows = gWindowsThrows = NO;
    gSubviewAction = NULL; gInstallAction = NULL; gConfigurationAction = NULL;
    gWindowsCalls = gInstalls = gOffMain = gMaxDepth = gDepth = gScopeCaptures = 0;
    gPublished = 1;
}
static void BasicAndIdentityTests(void) {
    Reset();
    WKWebView *a = Web(1), *b = Web(2), *c = Web(3);
    UIView *branch = [UIView new]; branch.nodes = @[b];
    UIWindow *first = Window(@[a, branch]), *second = Window(@[c]);
    gWindows = @[first, second];
    PXStageDocumentStartScriptsForExistingWebViews();
    CHECK(([gOrder isEqualToArray:@[@2, @1, @3]]), "ordinary traversal keeps window order and last-child-first DFS");
    CHECK(gInstalls == 3 && gWindowsCalls == 1 && !gCanvasStageQueued, "ordinary main-thread request stages synchronously once");
    CHECK(!gOffMain && !gCanvasStageRunning && !gScopeDepth, "UI and operation lifetime stay on the main execution frame");
    [gOrder removeAllObjects]; gInstalls = 0;
    // Deliberately malformed facade graph: shared child + self/back edge.
    branch.nodes = @[first, b, b]; gWindows = @[first, first, second];
    PXStageDocumentStartScriptsForExistingWebViews();
    CHECK(gInstalls == 3 && a.config.content.installs == 2 && b.config.content.installs == 2, "identity visited set bounds cyclic and repeated nodes without hash or equality callbacks");
    branch.nodes = nil; // Break the fixture's deliberately introduced retain cycle.
    gWindows = nil; first = nil; second = nil; branch = nil; a = nil; b = nil; c = nil;
}
static void ExceptionTests(void) {
    for (NSUInteger fault = 0; fault < 5; fault++) {
        Reset();
        WKWebView *bad = Web(1), *child = Web(2), *good = Web(3);
        bad.nodes = @[child]; gWindows = @[Window(@[good, bad])];
        if (fault == 0) bad.configurationThrows = YES;
        if (fault == 1) bad.config.controllerThrows = YES;
        if (fault == 2) bad.config.content.installThrows = YES;
        if (fault == 3) bad.subviewsThrows = YES;
        if (fault == 4) bad.config = nil;
        BOOL escaped = NO;
        @try { PXStageDocumentStartScriptsForExistingWebViews(); } @catch (NSException *e) { escaped = YES; (void)e; }
        CHECK(!escaped && good.config.content.installs == 1, "optional node fault cannot escape or block sibling staging");
        CHECK(child.config.content.installs == (fault == 3 ? 0u : 1u), "installer fault still traverses children; failed subviews loses only its subtree");
        CHECK(!gCanvasStageRunning && !gScopeDepth, "node failure restores main walker and lexical-operation guards");
        gWindows = nil; bad = nil; child = nil; good = nil;
    }
    for (NSUInteger fault = 0; fault < 3; fault++) {
        Reset(); gWindows = @[Window(@[Web(9)])];
        if (fault == 0) gApp = nil;
        if (fault == 1) gAppThrows = YES;
        if (fault == 2) gWindowsThrows = YES;
        PXStageDocumentStartScriptsForExistingWebViews();
        CHECK(!gInstalls && !gCanvasStageRunning && !gScopeDepth, "missing app or discovery exception restores state without notification escape");
        gAppThrows = gWindowsThrows = NO; gApp = [UIApplication new];
        PXStageDocumentStartScriptsForExistingWebViews();
        CHECK(gInstalls == 1, "next ordinary notification can retry discovery after failure");
    }
}
static void Reenter(WKUserContentController *controller) {
    @try {
        gPublished = 2;
        for (NSUInteger i = 0; i < 100; i++) PXStageDocumentStartScriptsForExistingWebViews();
        CHECK(gCanvasStageAgain && gMaxDepth == 1 && gWindowsCalls == 1, "reentrant burst requests one follow-up without recursively entering discovery");
    } @finally { controller = nil; }
}
static void PumpWhileWalking(WKUserContentController *controller) {
    @try {
        Drain();
        CHECK(gCanvasStageRunning && gCanvasStageAgain && !gCanvasStageQueued && gMaxDepth == 1,
            "nested run loop consumes pending job without requeue spin or recursive traversal");
        gPublished = 9;
    } @finally { controller = nil; }
}
static void ReentryAndQueueTests(void) {
    Reset(); WKWebView *web = Web(1); gWindows = @[Window(@[web])];
    gInstallAction = Reenter;
    PXStageDocumentStartScriptsForExistingWebViews();
    CHECK(web.config.content.installs == 1 && gCanvasStageQueued, "first synchronous pass returns before the reentrant pass");
    Drain();
    CHECK(web.config.content.installs == 2 && web.config.content.generation == 2 && gMaxDepth == 1, "queued reentry takes a fresh runtime operation and latest generation");
    CHECK(!gCanvasStageQueued && !gCanvasStageRunning && !gScopeDepth, "queued completion clears pending running and scope state");
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    CHECK(gScopeCaptures == 2, "RootHide facade captures independently on each main execution");
#endif
    Reset(); __weak UIWindow *oldWindow;
    @autoreleasepool {
        UIWindow *old = Window(@[Web(4)]); oldWindow = old; gWindows = @[old];
        dispatch_group_t group = dispatch_group_create();
        for (NSUInteger i = 0; i < 200; i++) dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            @autoreleasepool { PXStageDocumentStartScriptsForExistingWebViews(); }
        });
        CHECK(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, "background burst producers finish without waiting on the main queue");
        CHECK(!gWindowsCalls && !gOffMain && gCanvasStageQueued, "background requests do no UIKit work and share one pending job");
        gWindows = nil; old = nil;
    }
    CHECK(!oldWindow, "queued job does not capture a window graph before execution");
    web = Web(8); gWindows = @[Window(@[web])]; gPublished = 7;
    Drain();
    CHECK(gWindowsCalls == 1 && web.config.content.installs == 1 && web.config.content.generation == 7, "background burst discovers current windows and settings once at execution time");
    CHECK(!gCanvasStageQueued && !gOffMain && !gScopeDepth, "background burst leaves no UI thread violation or pending scope");
    // Main admission stays synchronous even when a background request is pending.
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ PXStageDocumentStartScriptsForExistingWebViews(); });
    CHECK(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, "pending main-admission fixture producer completes");
    NSUInteger before = gInstalls; PXStageDocumentStartScriptsForExistingWebViews();
    CHECK(gInstalls == before + 1 && gCanvasStageQueued, "pending background work does not defer an ordinary main request");
    Drain();
    CHECK(gInstalls == before + 2, "already pending callback still runs after inline main staging");
    Reset(); web = Web(10); gWindows = @[Window(@[web])];
    group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ PXStageDocumentStartScriptsForExistingWebViews(); });
    CHECK(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, "nested run-loop fixture has a pending background job");
    gInstallAction = PumpWhileWalking;
    PXStageDocumentStartScriptsForExistingWebViews();
    CHECK(gCanvasStageQueued && !gCanvasStageAgain && web.config.content.installs == 1, "active walker queues its single replacement only after cleanup");
    Drain();
    CHECK(web.config.content.installs == 2 && web.config.content.generation == 9 && gMaxDepth == 1,
        "replacement after nested loop uses latest generation without recursion");
    gWindows = nil; web = nil;
}
static void DropDiscoveryRoots(void) { gWindows = nil; gApp = nil; }
static void DropSubviewRoots(UIView *view) { @try { DropDiscoveryRoots(); } @finally { view = nil; } }
static void QueuedExceptionTests(void) {
    for (NSUInteger fault = 0; fault < 2; fault++) {
        Reset(); WKWebView *web = Web(1); gWindows = @[Window(@[web])];
        gAppThrows = fault == 0; gWindowsThrows = fault == 1;
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            PXRunCanvasDocumentStartStage(); // Defensive direct-call thread guard.
            PXStageDocumentStartScriptsForExistingWebViews();
        });
        CHECK(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, "queued discovery fault producer finishes");
        Drain();
        CHECK(!gCanvasStageQueued && !gCanvasStageRunning && !gCanvasStageAgain && !gScopeDepth && !gOffMain && !gInstalls,
            "queued discovery exception cannot escape or leave a poisoned scheduling bit");
        gAppThrows = gWindowsThrows = NO;
        PXStageDocumentStartScriptsForExistingWebViews();
        CHECK(web.config.content.installs == 1, "later main request retries after an asynchronous discovery failure");
        gWindows = nil; web = nil;
    }
}
static void LifetimeTests(void) {
    for (NSUInteger fault = 0; fault < 4; fault++) {
        Reset();
        __weak UIWindow *weakWindow; __weak WKWebView *weakWeb;
        __weak WKWebViewConfiguration *weakConfig; __weak WKUserContentController *weakController;
        __weak UIApplication *weakApp;
        @autoreleasepool {
            WKWebView *web = Web(1); UIWindow *window = Window(@[web]);
            weakWindow = window; weakWeb = web; weakConfig = web.config;
            weakController = web.config.content; weakApp = gApp;
            if (fault == 0) web.configurationThrows = YES;
            if (fault == 1) web.config.controllerThrows = YES;
            if (fault == 2) web.config.content.installThrows = YES;
            if (fault == 3) web.subviewsThrows = YES;
            gWindows = @[window]; web = nil; window = nil;
            if (fault == 3) gSubviewAction = DropSubviewRoots;
            else gConfigurationAction = DropDiscoveryRoots;
            PXStageDocumentStartScriptsForExistingWebViews();
            gWindows = nil; gApp = nil;
        }
        CHECK(!weakWindow && !weakWeb && !weakConfig && !weakController && !weakApp, "exceptional traversal releases its named graph roots after pool drain under both ARC modes");
        CHECK(!gCanvasStageRunning && !gCanvasStageQueued && !gScopeDepth, "lifetime fault leaves scheduler and scope reusable");
    }
}
int main(void) {
    @autoreleasepool {
        CHECK([NSThread isMainThread], "fixture starts on main thread");
        BasicAndIdentityTests(); ExceptionTests(); ReentryAndQueueTests(); QueuedExceptionTests(); LifetimeTests();
        Reset(); gWindows = nil; gApp = nil; gOrder = nil;
        printf("Canvas notification traversal: %lu/%lu checks passed\n", (unsigned long)(gChecks - gFailures), (unsigned long)gChecks);
    }
    return gFailures ? 1 : 0;
}
