#!/usr/bin/env python3
"""One admitted raw sensor tuple; provider failures/reentry decline projection."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / 'TLinkIOSTweak/Tweak.x'
MANAGER = ROOT / 'common/LocationSpoofingManager.m'
PREPARE = 'static PXSensorSnapshot PXCurrentSensorSnapshot(void)'
STATE = '- (PXLocationSensorState)currentSensorState'

def source_contracts(tweak=None, manager=None):
    s = HOOK.read_text(encoding='utf8') if tweak is None else tweak
    m = MANAGER.read_text(encoding='utf8') if manager is None else manager
    b = method(s, PREPARE); state = method(m, STATE)
    assert 'typedef PXLocationSensorState PXSensorSnapshot;' in s
    assert 'static __thread BOOL gPXSensorPreparing;' in s
    assert b.index('if (gPXSensorPreparing)') < b.index('gPXSensorPreparing = YES;') < b.index('@try') < b.index('PX_RUNTIME_READ_OPERATION;')
    assert b.count('return (PXSensorSnapshot){0};') == 4
    assert b.count('[manager currentSensorState]') == 1
    assert b.index('PXLocationManagerShouldSpoof(manager, bundleID)') < b.index('[manager currentSensorState]')
    for old in ('lastReportedSpeed', 'lastReportedCourse', 'transportationMode', 'currentSpoofSnapshot', 'snap.active = YES'):
        assert old not in b
    assert '@catch' in b and '@finally { bundleID = nil; manager = nil; gPXSensorPreparing = NO; }' in b
    assert state.count('[self currentSpoofSnapshot]') == 1
    assert 'if (!snapshot) return (PXLocationSensorState){0};' in state
    for key, value in (('speed', 'sourceSpeed'), ('course', 'sourceHeading'), ('transportationMode', 'sourceTransportationMode'), ('generation', 'generation')):
        assert '.' + key + ' = snapshot.' + value in state
    assert '@finally { snapshot = nil; }' in state
    for forbidden in ('_lastReported', 'arc4random', 'dispatch_', 'PXRead', 'PXWrite'):
        assert forbidden not in state
    assert '@synthesize positionVariationsEnabled = _positionVariationsEnabled;' in m
    assert '@synchronized(self) { return _positionVariationsEnabled; }' in method(m, '- (BOOL)positionVariationsEnabled')
    assert '@synchronized(self) { _positionVariationsEnabled = enabled; }' in method(m, '- (void)setPositionVariationsEnabled:(BOOL)enabled')
    legacy = method(m, '- (CLLocation *)createRealisticSpoofedLocation:(CLLocationCoordinate2D)baseCoordinate')
    assert '@synchronized(self) {\n        _lastReportedSpeed = speed;\n        _lastReportedCourse = course;\n    }' in legacy
    header = (ROOT / 'common/LocationSpoofingManager.h').read_text(encoding='utf8')
    assert '} PXLocationSensorState;' in header and STATE + ';' in header
    assert 'scripts/test_sensor_state_tuple.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_sensor_state_tuple.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    check_macro_arity((ROOT / 'tests/PXSensorStateTupleTests.m').read_text(encoding='utf8'), 'sensor-tuple')
    print('PASS: Coherent raw sensor tuple and preparation boundaries (native/device not implied)')

def generate_fragments(folder):
    s = HOOK.read_text(encoding='utf8')
    start = s.index('// Shared layout keeps direct and push consumers')
    end = s.index(PREPARE + ' {', start)
    body = method(s, PREPARE)
    assert body.count('[[NSBundle mainBundle] bundleIdentifier]') == 1
    body = body.replace('[[NSBundle mainBundle] bundleIdentifier]', 'PXFixtureBundleID()')
    (folder / 'PXSensorPreparation.inc').write_text(s[start:end] + body, encoding='utf8')
    m = MANAGER.read_text(encoding='utf8')
    start = m.index('@interface PXLocationSpoofSnapshot ()'); end = m.index('@interface LocationSpoofingManager ()')
    (folder / 'PXSensorValue.inc').write_text(m[start:end], encoding='utf8')
    (folder / 'PXSensorManagerState.inc').write_text(method(m, STATE), encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-sensor-tuple-') as temp:
        folder = Path(temp); generate_fragments(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('Sensor tuple native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                    '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(ROOT / 'common'), '-I', str(folder),
                    *defines, str(ROOT / 'tests/PXSensorStateTupleTests.m'), '-framework', 'Foundation',
                    '-framework', 'CoreLocation', '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
