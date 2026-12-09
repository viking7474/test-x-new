#!/usr/bin/env python3
"""GPS pin cache/read admission: exact manager methods with real plist decoder."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / 'common/LocationSpoofingManager.m'
DIRECT = '- (NSDictionary *)directReadPinnedLocationFromFile'
ENABLED = '- (BOOL)isSpoofingEnabled'
RESOLVE = '- (CLLocationCoordinate2D)resolvedSpoofCoordinate'
MODIFY = '- (CLLocation *)modifySpoofedLocation:(CLLocation *)originalLocation'
METHODS = ['- (instancetype)init', ENABLED,
    '- (void)enableSpoofingWithLatitude:(double)latitude longitude:(double)longitude', '- (void)disableSpoofing',
    '- (void)saveSpoofingLocation:(NSDictionary *)location', '- (NSDictionary *)loadSpoofingLocation',
    MODIFY, '- (PXLocationSpoofSnapshot *)buildSpoofSnapshotAdvancingGeneration:(BOOL)advance',
    '- (PXLocationSpoofSnapshot *)currentSpoofSnapshot', '- (PXLocationSpoofSnapshot *)advanceSpoofSnapshotForUpdate',
    RESOLVE, '- (double)getSpoofedLatitude', '- (double)getSpoofedLongitude', DIRECT,
    '- (void)saveSpoofingToggleState:(BOOL)enabled', '- (BOOL)loadSpoofingToggleState',
    '- (void)enableSpoofingToggle', '- (void)disableSpoofingToggle', '- (BOOL)isSpoofingToggleEnabled', '- (void)loadInitialGPSState',
    '- (BOOL)commitGPSUpdates:(NSDictionary *)updates removing:(NSArray *)keys kind:(PXGPSCommandKind)kind error:(NSError **)error',
    '- (void)publishGPSLocationChange:(NSDictionary *)info',
    '- (BOOL)enableSpoofingWithLatitude:(double)latitude longitude:(double)longitude error:(NSError **)error',
    '- (BOOL)disableSpoofingWithError:(NSError **)error',
    '- (BOOL)setSpoofingToggleEnabled:(BOOL)enabled error:(NSError **)error',
    '- (BOOL)saveSpoofingLocation:(NSDictionary *)location error:(NSError **)error',
    '- (BOOL)saveSpoofingToggleState:(BOOL)enabled error:(NSError **)error',
    '- (PXLocationSensorState)currentSensorState', '- (BOOL)positionVariationsEnabled',
    '- (void)setPositionVariationsEnabled:(BOOL)enabled',
    '- (BOOL)reloadSpoofingStateWithError:(NSError **)error']

def helpers(s):
    return s[s.index('// GPS remains a separate live preference file'):s.index('// Constants')]

def monitor_blocks(body):
    # Every block has identical signature, so progressively consume each match.
    while '@synchronized(self) {' in body:
        block = method(body, '@synchronized(self)')
        yield block
        body = body[body.index(block) + len(block):]

RELOAD = '- (BOOL)reloadSpoofingStateWithError:(NSError **)error'

def reload_contracts(source=None):
    s = MANAGER.read_text(encoding='utf8') if source is None else source
    b = method(s, RELOAD)
    assert b.index('if (gPXGPSReadingPreferences || gPXGPSCommandPreparing)') < b.index('gPXGPSReadingPreferences = YES;') < b.index('PXGPSPreferencesReadEpoch();')
    assert b.index('if (!PXGPSPreferencesReadEpochIsCurrent(sourceEpoch))') < b.index('PXGPSCacheNow();') < b.index('[self spoofingPlistPath]')
    assert b.count('PXReadRuntimeSourceDictionary(path, &failure)') == 1
    assert 'if (!settings)' in b and 'failure ?: PXGPSReloadError' in b
    assert '(rawPin && !pin)' in b and '[toggle isKindOfClass:NSNumber.class]' in b and '[toggle isKindOfClass:NSString.class]' in b
    assert 'stateEpoch != _gpsStateEpoch || pinEpoch != _pinnedLocationCacheEpoch' in b
    assert b.count('PXGPSPreferencesReadEpochIsCurrent(sourceEpoch)') == 2
    assert 'if (!superseded)' in b and 'if (superseded)' in b
    assert 'if (changed) { retiredSnapshot = _locationSpoofSnapshot; _locationSpoofSnapshot = nil; }' in b
    for assignment in ('_spoofingToggleState = enabled; _spoofingEnabled = enabled && valid;',
        '_gpsCoordinateKnown = valid; _latitude = valid ? latitude : 0; _longitude = valid ? longitude : 0;',
        '_cachedPinnedLocation = pin; _lastPinnedLocationReadTime = now;', '_gpsStateEpoch++; _pinnedLocationCacheEpoch++;'):
        assert assignment in b
    for locked in monitor_blocks(b):
        assert 'PXReadRuntimeSourceDictionary' not in locked and 'PXGPSCacheNow' not in locked and 'PXGPSReloadError' not in locked
    for forbidden in ('PXWriteGPSPreferences', 'postNotificationName:', 'publishGPSLocationChange:', 'dispatch_', 'NSTimer', 'while ('):
        assert forbidden not in b
    assert 'rawPin = nil; toggle = nil; failure = nil; gPXGPSReadingPreferences = NO;' in b
    assert 'retiredPin = nil; retiredSnapshot = nil;' in b and '@catch' in b and '@finally' in b

def source_contracts(source=None):
    s = MANAGER.read_text(encoding='utf8') if source is None else source
    h = helpers(s); direct = method(s, DIRECT)
    assert 'CLOCK_MONOTONIC_RAW' in h and 'errno = savedErrno;' in h
    assert 'PXReadRuntimeSourceDictionary(path, NULL)' in h and 'path = nil; settings = nil;' in h
    assert 'NSNumber.class' in h and 'NSString.class' in h and 'isfinite(latitude) && isfinite(longitude)' in h
    assert 'gPXGPSConvertingPin = YES;' in h and 'gPXGPSConvertingPin = NO;' in h
    for sig, fallback in ((DIRECT, 'nil'), ('- (NSDictionary *)loadSpoofingLocation', '@{}'), ('- (BOOL)loadSpoofingToggleState', 'NO')):
        b = method(s, sig)
        assert 'if (gPXGPSReadingPreferences) return ' + fallback + ';' in b
        assert b.index('gPXGPSReadingPreferences = YES;') < b.index('[self spoofingPlistPath]')
        assert '@finally' in b and 'gPXGPSReadingPreferences = NO;' in b
        assert 'dictionaryWithContentsOfFile:' not in b
    assert 'now >= loadedAt && now - loadedAt < 15.0' in direct
    assert direct.index('epoch = _pinnedLocationCacheEpoch; captured = YES;') < direct.index('now = PXGPSCacheNow();')
    assert 'epoch != _pinnedLocationCacheEpoch || basis != _cachedPinnedLocation' in direct
    assert 'epoch == _pinnedLocationCacheEpoch && basis == _cachedPinnedLocation' in direct
    assert 'return epoch == _pinnedLocationCacheEpoch && basis == _cachedPinnedLocation ? basis : nil;' in direct
    assert '_pinnedLocationCacheEpoch++;' in direct and 'basis = nil; settings = nil; pin = nil; retired = nil; path = nil;' in direct
    for sig in (DIRECT, ENABLED, RESOLVE, MODIFY):
        b = method(s, sig)
        for locked in monitor_blocks(b):
            assert 'PXGPSReadSettingsAtPath' not in locked and '[self directReadPinnedLocationFromFile]' not in locked
            assert 'originalLocation.' not in locked and 'initWithCoordinate:' not in locked
        assert '@finally' in b
    for sig in (ENABLED, RESOLVE):
        b = method(s, sig)
        assert 'epoch == _gpsStateEpoch' in b and '_gpsStateEpoch++;' in b
        assert '_gpsCoordinateKnown' in b and 'pin = nil;' in b
    for sig in ('- (double)getSpoofedLatitude', '- (double)getSpoofedLongitude'):
        assert '[self resolvedSpoofCoordinate]' in method(s, sig) and '== 0.0' not in method(s, sig)
    command = method(s, METHODS[20])
    assert command.index('PXWriteGPSPreferences(path, updates, keys, error)') < command.index('@synchronized(self)')
    assert 'PXGPSWriteReceiptIsCurrent(receipt)' in command
    assert '_gpsStateEpoch++; _pinnedLocationCacheEpoch++;' in command
    assert 'retiredPin = nil; retiredSnapshot = nil;' in command and 'double now = PXGPSCacheNow();' in command
    assert 'originalLocation = nil; snapshot = nil; spoofedLocation = nil; timestamp = nil;' in method(s, MODIFY)
    assert '@synchronized(self) { return _spoofingToggleState; }' in method(s, '- (BOOL)isSpoofingToggleEnabled')
    initial = method(s, '- (void)loadInitialGPSState')
    assert initial.count('PXGPSReadSettingsAtPath(path)') == 1 and 'stateEpoch != _gpsStateEpoch || pinEpoch != _pinnedLocationCacheEpoch' in initial
    assert '[self loadInitialGPSState];' in method(s, '- (instancetype)init')
    assert '[self loadSpoofingToggleState]' not in method(s, '- (instancetype)init')
    assert 'scripts/test_gps_manager_read_state.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_gps_manager_read_state.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    check_macro_arity((ROOT / 'tests/PXGPSManagerReadStateTests.m').read_text(encoding='utf8'), 'gps-manager')
    reload_contracts(s)
    print('PASS: GPS typed pin/positive-cache/state-adoption source contracts (native/device not implied)')

def generate_fragments(folder):
    s = MANAGER.read_text(encoding='utf8')
    head = helpers(s)
    assert head.count('clock_gettime(') == 1 and head.count('PXReadRuntimeSourceDictionary(') == 1
    head = head.replace('clock_gettime(', 'PXFixtureClock(').replace('PXReadRuntimeSourceDictionary(', 'PXFixtureReadDictionary(')
    (folder / 'PXGPSHelpers.inc').write_text(head, encoding='utf8')
    start = s.index('@interface PXLocationSpoofSnapshot ()'); end = s.index('@interface LocationSpoofingManager ()')
    (folder / 'PXGPSValue.inc').write_text(s[start:end], encoding='utf8')
    start = end; end = s.index('@implementation LocationSpoofingManager')
    (folder / 'PXGPSPrivate.inc').write_text(s[start:end], encoding='utf8')
    bodies = [method(s, sig) for sig in METHODS]
    # Only deterministic RNG dependency naming, not a rewritten algorithm.
    joined = '\n\n'.join(bodies)
    assert joined.count('arc4random_uniform(') == 2
    assert joined.count('PXReadRuntimeSourceDictionary(') == 1
    joined = joined.replace('PXReadRuntimeSourceDictionary(', 'PXFixtureReadDictionary(')
    assert joined.count('PXGPSPreferencesReadEpoch()') == 1
    joined = joined.replace('PXGPSPreferencesReadEpoch()', 'PXFixtureReadEpoch()')
    (folder / 'PXGPSBodies.inc').write_text(joined.replace('arc4random_uniform(', 'PXFixtureRandom('), encoding='utf8')
    (folder / 'PXGPSDeclarations.inc').write_text('\n'.join(b.split(' {', 1)[0] + ';' for b in bodies), encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-gps-manager-') as temp:
        folder = Path(temp); generate_fragments(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('GPS manager native matrix:', scheme, mode, flush=True)
                sources = ['common/PXRuntimeSourceStore.m', 'common/PXRuntimePublisher.m', 'common/PXLocationProjection.m', 'common/PXGPSPreferencesWriter.m', 'tests/PXGPSManagerReadStateTests.m']
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                    '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(ROOT / 'common'), '-I', str(folder),
                    *defines, *[str(ROOT / p) for p in sources], '-framework', 'Foundation', '-framework', 'CoreFoundation',
                    '-framework', 'CoreLocation', '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
