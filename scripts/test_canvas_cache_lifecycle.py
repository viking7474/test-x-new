#!/usr/bin/env python3
"""Canvas immutable-cache epochs/TTL/session races; real Foundation and mutex/GCD."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / 'TLinkIOSTweak/CanvasFingerprintHooks.x'
DECISION = 'static BOOL shouldProtectBundle(NSString *bundleID)'
SEED = 'static NSInteger getNoiseSeedForBundle(NSString *bundleID)'
REFRESH = 'static void refreshSettings(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo)'

def region(s):
    return s[s.index('// Immutable roots; nil is the empty initial/reset state.'):s.index('#pragma mark - Canvas Settings')]

def source_contracts(source=None):
    s = HOOK.read_text(encoding='utf8') if source is None else source
    p = region(s); d = method(s, DECISION); seed = method(s, SEED)
    assert 'static NSDictionary *cachedBundleDecisions = nil;' in p and 'static NSDictionary *noiseSeedCache = nil;' in p
    assert 'gCanvasDecisionEpoch, gCanvasSeedEpoch' in p and 'static __thread BOOL gCanvasDecisionReading, gCanvasSeedReading;' in p
    assert 'PXEnsureCanvasCache' not in s and 'NSDate' not in d and '@"_timestamp"' not in d
    assert 'CLOCK_MONOTONIC_RAW' in p and 'errno = savedErrno;' in p and 'now >= record.loadedAt' in p
    assert 'now - record.loadedAt < kCacheValidityDuration' in p and 'kCacheValidityDuration = 300.0' in p
    for locked in p.split('os_unfair_lock_lock(&gCanvasCacheLock);')[1:]:
        body = locked.split('os_unfair_lock_unlock(&gCanvasCacheLock);', 1)[0]
        assert '[' not in body and 'dispatch_' not in body and 'arc4random' not in body and 'clock_gettime' not in body
        assert '@finally' in body
    pub = method(s, 'static int PXCanvasPublishCache(BOOL seeds, NSDictionary *basis, NSDictionary *next, uint64_t epoch)')
    assert pub.index('if (epoch !=') < pub.index('if ((seeds ? noiseSeedCache : cachedBundleDecisions) != basis)')
    clear = method(s, 'static void PXInvalidateCanvasCaches(BOOL rotateSessionSeed)')
    assert 'oldDecisions = cachedBundleDecisions; cachedBundleDecisions = nil;' in clear
    assert 'gCanvasDecisionEpoch++;' in clear and 'if (rotateSessionSeed)' in clear and 'gCanvasSeedEpoch++;' in clear
    assert 'oldDecisions = nil; oldSeeds = nil;' in clear and 'removeAllObjects' not in clear
    assert clear.index('os_unfair_lock_unlock(') < clear.index('@finally { oldDecisions = nil; oldSeeds = nil; }')
    for b, guard, fallback in ((d, 'gCanvasDecisionReading', 'NO'), (seed, 'gCanvasSeedReading', '1')):
        assert 'if (previous) return ' + fallback + ';' in b and guard + ' = previous;' in b
        assert 'ownedID = [bundleID copy];' in b and '@catch' in b and '@finally' in b
        assert 'PXCanvasPublishCache(' in b and 'basis = latest;' in b
    root = d.split('#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)', 1)[1].split('#else', 1)[0]
    assert 'isCanvasFingerprintProtectionEnabledForCurrentApp() || PXFullSpoofTestModeEnabled()' in root
    assert 'PXCanvasCaptureCache' not in root and 'PXCanvasCacheNow' not in root
    assert 'if (outcome < 0) return NO;' in d and 'winner && winner != original' in d
    assert 'PXCanvasCacheEpochMatches(NO, epoch) ? record.enabled : NO' in d
    assert 'resetAttempt < 2' in seed and 'arc4random_uniform(1000000) + 1' in seed
    assert 'if (outcome < 0) break;' in seed
    assert 'if (latestEpoch != epoch) break;' in seed and seed.count('PXCanvasCacheEpochMatches(YES, epoch)') == 2
    refresh = method(s, REFRESH)
    assert refresh.index('PXInvalidateCanvasCaches(rotateSessionSeed)') < refresh.index('PXStageDocumentStartScriptsForExistingWebViews()')
    assert '@finally { notificationName = nil; }' in refresh
    assert 'scripts/test_canvas_cache_lifecycle.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_canvas_cache_lifecycle.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    check_macro_arity((ROOT / 'tests/PXCanvasCacheLifecycleTests.m').read_text(encoding='utf8'), 'canvas-cache')
    print('PASS: Canvas cache epoch/TTL/session lifecycle source contracts (native/device not implied)')

def generate_fragment(folder):
    s = HOOK.read_text(encoding='utf8')
    body = region(s) + '\n\n' + '\n\n'.join(method(s, sig) for sig in (DECISION, SEED, REFRESH))
    assert body.count('clock_gettime(') == 1 and body.count('arc4random_uniform(') == 1
    body = body.replace('clock_gettime(', 'PXFixtureClock(').replace('arc4random_uniform(', 'PXFixtureRandom(')
    assert body.count('[NSValue valueWithBytes:') == 1
    body = body.replace('[NSValue valueWithBytes:', '[PXFixtureValue valueWithBytes:')
    (folder / 'PXCanvasCaches.inc').write_text(body, encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-canvas-cache-') as temp:
        folder = Path(temp); generate_fragment(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('Canvas cache native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                    '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(folder), *defines,
                    str(ROOT / 'tests/PXCanvasCacheLifecycleTests.m'), '-framework', 'Foundation',
                    '-framework', 'CoreFoundation', '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
