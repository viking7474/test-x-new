#!/usr/bin/env python3
"""Exact Canvas notification walker/scheduler; UIKit/installer/scope are facades."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / 'TLinkIOSTweak/CanvasFingerprintHooks.x'
EXCHANGE = 'static BOOL PXCanvasExchangeStageQueued(BOOL queued)'
RUN = 'static void PXRunCanvasDocumentStartStage(void)'
STAGE = 'static void PXStageDocumentStartScriptsForExistingWebViews(void)'
QUEUE = 'static void PXQueueCanvasDocumentStartStage(void)'
START = '// The scheduler lock protects only a pending bit, never UIKit or providers.'

def region(s):
    return s[s.index(START):s.index('#pragma mark - WKWebView Configuration Hooks')]

def source_contracts(source=None):
    s = HOOK.read_text(encoding='utf8') if source is None else source
    r, run, stage, exchange = region(s), method(s, RUN), method(s, STAGE), method(s, EXCHANGE)
    queue = method(s, QUEUE)
    assert 'static BOOL gCanvasStageQueued, gCanvasStageRunning, gCanvasStageAgain;' in r
    assert 'OS_UNFAIR_LOCK_INIT' in r
    locked = exchange.split('os_unfair_lock_lock(', 1)[1].split('os_unfair_lock_unlock(', 1)[0]
    assert '[' not in locked and 'dispatch_' not in locked and 'PX_RUNTIME_READ_OPERATION' not in locked
    assert 'BOOL previous = gCanvasStageQueued;' in locked and 'gCanvasStageQueued = queued;' in locked
    assert 'if (![NSThread isMainThread] || gCanvasStageRunning) return;' in run
    assert run.index('gCanvasStageRunning = YES;') < run.index('@try') < run.index('PX_RUNTIME_READ_OPERATION') < run.index('[UIApplication sharedApplication]')
    assert 'windows = [PXApplicationWindows() copy];' in run
    assert 'NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality' in run
    assert 'if (!stack || !visited) return;' in run
    assert run.index('[visited containsObject:view]') < run.index('[visited addObject:view]') < run.index('configuration = [(WKWebView *)view configuration]')
    assert 'for (NSUInteger w = 0;' in run and 'for (NSUInteger i = 0;' in run and 'for (UIWindow' not in run
    assert 'children = [view.subviews copy];' in run
    assert run.index('PXInstallDocumentStartSpoofScripts(controller);') < run.index('} @catch') < run.index('children = [view.subviews copy];')
    assert run.count('@catch') == 3 and run.count('@finally') == 4
    assert '} @finally { controller = nil; configuration = nil; }' in run
    assert '} @finally { children = nil; }' in run and '} @finally { view = nil; }' in run
    assert run.index('stack = nil; visited = nil; windows = nil; application = nil;') < run.index('gCanvasStageRunning = NO;')
    assert 'if ([NSThread isMainThread])' in stage
    assert 'if (gCanvasStageRunning) { gCanvasStageAgain = YES; return; }' in stage
    assert stage.index('PXRunCanvasDocumentStartStage();') < stage.index('PXQueueCanvasDocumentStartStage();')
    assert run.index('gCanvasStageRunning = NO;') < run.index('if (gCanvasStageAgain)') < run.index('PXQueueCanvasDocumentStartStage();')
    assert 'gCanvasStageAgain = NO;' in run and 'dispatch_' not in stage
    assert 'if (PXCanvasExchangeStageQueued(YES)) return;' in queue
    assert 'dispatch_async(dispatch_get_main_queue(), ^{' in queue
    callback = queue.split('dispatch_async(dispatch_get_main_queue(), ^{', 1)[1]
    assert callback.index('PXCanvasExchangeStageQueued(NO);') < callback.index('PXStageDocumentStartScriptsForExistingWebViews();')
    assert 'PX_RUNTIME_READ_OPERATION' not in stage and 'PXApplicationWindows' not in stage
    for forbidden in ('dispatch_sync', 'evaluateJavaScript', 'removeAllUserScripts', 'dispatch_after', 'NSTimer', 'PXLog('):
        assert forbidden not in r
    assert 'scripts/test_canvas_notification_traversal.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_canvas_notification_traversal.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    check_macro_arity((ROOT / 'tests/PXCanvasNotificationTraversalTests.m').read_text(encoding='utf8'), 'canvas-traversal')
    print('PASS: Canvas notification traversal/scheduling source contracts (native UIKit/device behavior not implied)')

def generate_fragment(folder):
    # No dependency substitutions or rewritten bodies. Actual scheduler + walker.
    (folder / 'PXCanvasTraversal.inc').write_text(region(HOOK.read_text(encoding='utf8')), encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-canvas-traversal-') as temp:
        folder = Path(temp); generate_fragment(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('Canvas notification traversal native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                    '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(folder), *defines,
                    str(ROOT / 'tests/PXCanvasNotificationTraversalTests.m'), '-framework', 'Foundation',
                    '-framework', 'CoreFoundation', '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
