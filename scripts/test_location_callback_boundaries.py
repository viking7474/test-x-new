#!/usr/bin/env python3
"""Active GPS preparation/cardinality plus real-runtime delegate callback boundaries."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / 'TLinkIOSTweak/Tweak.x'
ADAPTER = ROOT / 'TLinkIOSTweak/PXLocationDelegateHooks.m'
POLICY = 'static BOOL PXLocationManagerShouldSpoof(LocationSpoofingManager *manager, NSString *bundleID)'
ACTIVE = 'static PXLocationSpoofSnapshot *PXActiveLocationSnapshot(BOOL advanceGeneration)'
PROVIDER = 'static id PXLocationDelegateSnapshot(BOOL advanceGeneration)'
ATTACH = 'static void PXLocationDelegateAttachSnapshot(id object, id snapshot)'
SETTER = '- (void)setDelegate:(id)delegate'
ACCURACY = '- (void)setDesiredAccuracy:(CLLocationAccuracy)accuracy'
PROJECT = 'static void PXLocationProjectCallback(PXLocationDelegateHook *hook, id receiver, id manager, id first, id second)'
FORWARD = 'static void PXLocationForwardCallback(PXLocationDelegateHook *hook, id receiver, SEL selector,\n                                      id manager, id first, id second)'

def source_contracts(tweak=None, adapter=None):
    s = HOOK.read_text(encoding='utf8') if tweak is None else tweak
    a = ADAPTER.read_text(encoding='utf8') if adapter is None else adapter
    assert 'static __thread BOOL gPXLocationPreparingPolicy, gPXLocationPreparingSnapshot;' in s
    for sig, guard, fallback in ((POLICY, 'gPXLocationPreparingPolicy', 'NO'), (ACTIVE, 'gPXLocationPreparingSnapshot', 'nil')):
        b = method(s, sig)
        assert 'if (' + guard + ') return ' + fallback + ';' in b
        assert b.index(guard + ' = YES;') < b.index('@try') < b.index('PX_RUNTIME_READ_OPERATION')
        assert '@catch' in b and '@finally' in b and guard + ' = NO;' in b
        assert 'manager = nil;' in b and 'bundleID = nil;' in b
    assert 'proc = nil; bundleID = nil; manager = nil;' in method(s, POLICY)
    assert 'advanceGeneration ? [manager advanceSpoofSnapshotForUpdate]' in method(s, ACTIVE)
    assert 'PX_RUNTIME_READ_OPERATION' not in method(s, PROVIDER)
    accuracy = method(s, ACCURACY)
    assert accuracy.count('%orig') == 1 and '%orig(effectiveAccuracy);' in accuracy
    assert accuracy.index('@catch') < accuracy.index('%orig(effectiveAccuracy);') < accuracy.index('@finally')
    assert accuracy.count('effectiveAccuracy = accuracy;') == 2
    assert 'effectiveAccuracy = kCLLocationAccuracyBest;' in accuracy and 'bundleID = nil; manager = nil;' in accuracy
    setter = method(s, SETTER)
    assert setter.count('%orig;') == 1 and setter.index('PXInstallLocationDelegateHooks(') < setter.index('%orig;')
    assert 'bundleID = nil; delegateID = nil; manager = nil; delegate = nil;' in setter
    project = method(a, PROJECT); forward = method(a, FORWARD)
    assert 'static __thread BOOL gPXLocationProjectingCallback;' in a
    assert project.index('if (gPXLocationProjectingCallback) return;') < project.index('gPXLocationProjectingCallback = YES;') < project.index('delegate] != receiver')
    assert 'if (![first isKindOfClass:[NSArray class]]) return;' in project
    assert 'NSUInteger count = locations.count;' in project and 'for (NSUInteger i = 0; i < count; i++)' in project
    assert 'location = [locations objectAtIndex:i];' in project and '} @finally { location = nil; }' in project
    assert 'for (id location' not in project and 'copy]' not in project
    assert 'location = nil; snapshot = nil; locations = nil;' in project
    cleanup = 'hook = nil; receiver = nil; manager = nil; first = nil; second = nil;'
    assert cleanup in project and cleanup in forward and 'gPXLocationProjectingCallback = NO;' in project
    assert forward.index('gPXLocationCallbackFrame = frame.previous;') < forward.index(cleanup)
    assert '} @finally { receiver = nil; manager = nil; first = nil; second = nil; }' in a
    assert '} @finally { receiver = nil; manager = nil; first = nil; }' in a
    assert 'dispatch_async' not in a and 'NSMutableArray' not in a and 'objc_setAssociatedObject' not in a
    assert 'scripts/test_location_callback_boundaries.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_location_callback_boundaries.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    for name in ('PXLocationHookBoundaryTests.m', 'PXLocationCallbackBoundaryTests.m'):
        check_macro_arity((ROOT / 'tests' / name).read_text(encoding='utf8'), name)
    print('PASS: Active GPS preparation/cardinality/delegate lifetime contracts (native/device not implied)')

def generate_fragments(folder):
    s = HOOK.read_text(encoding='utf8')
    helpers = s[s.index('// Preparation reentry falls back to native data.'):s.index(POLICY + ' {')]
    helpers += '\n\n'.join(method(s, sig) for sig in (POLICY, ACTIVE, PROVIDER, ATTACH))
    assert helpers.count('[NSProcessInfo processInfo].processName') == 1
    helpers = helpers.replace('[NSProcessInfo processInfo].processName', 'PXFixtureProcessName()')
    assert helpers.count('[[NSBundle mainBundle] bundleIdentifier]') == 1
    helpers = helpers.replace('[[NSBundle mainBundle] bundleIdentifier]', 'PXFixtureBundleID()')
    (folder / 'PXLocationPreparation.inc').write_text(helpers, encoding='utf8')
    bodies = [method(s, sig) for sig in (SETTER, ACCURACY)]
    (folder / 'PXLocationHookDeclarations.inc').write_text('\n'.join(b.split(' {', 1)[0] + ';' for b in bodies), encoding='utf8')
    assert bodies[0].count('%orig;') == 1 and bodies[1].count('%orig(effectiveAccuracy);') == 1
    bodies[0] = bodies[0].replace('%orig;', 'PXNativeSetDelegate(self, delegate);')
    bodies[1] = bodies[1].replace('%orig(effectiveAccuracy);', 'PXNativeSetAccuracy(self, effectiveAccuracy);')
    adapted = '\n\n'.join(bodies)
    assert adapted.count('[[NSBundle mainBundle] bundleIdentifier]') == 2
    adapted = adapted.replace('[[NSBundle mainBundle] bundleIdentifier]', 'PXFixtureBundleID()')
    (folder / 'PXLocationHookBodies.inc').write_text(adapted, encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-location-boundaries-') as temp:
        folder = Path(temp); generate_fragments(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                for label, fixture in [('hooks', 'PXLocationHookBoundaryTests.m'), ('callbacks', 'PXLocationCallbackBoundaryTests.m')]:
                    binary = folder / (label + '-' + scheme + '-' + mode)
                    sources = [str(ADAPTER)] if label == 'callbacks' else []
                    print('Location boundaries native matrix:', label, scheme, mode, flush=True)
                    subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                        '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(folder), '-I', str(ROOT / 'TLinkIOSTweak'),
                        *defines, *sources, str(ROOT / 'tests' / fixture), '-framework', 'Foundation', '-framework', 'CoreLocation',
                        '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
