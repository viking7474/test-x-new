#!/usr/bin/env python3
"""GPS write acknowledgement, serialized patches, receipt adoption and UI feedback."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
WRITER = ROOT / 'common/PXGPSPreferencesWriter.m'
MANAGER = ROOT / 'common/LocationSpoofingManager.m'
WRITE = 'PXGPSWriteReceipt *PXWriteGPSPreferences(NSString *path, NSDictionary *updates, NSArray<NSString *> *removeKeys, NSError **error)'
CURRENT = 'BOOL PXGPSWriteReceiptIsCurrent(PXGPSWriteReceipt *receipt)'
COMMAND = '- (BOOL)commitGPSUpdates:(NSDictionary *)updates removing:(NSArray *)keys kind:(PXGPSCommandKind)kind error:(NSError **)error'

def source_contracts(writer=None, manager=None, ui=None):
    w = WRITER.read_text(encoding='utf8') if writer is None else writer
    m = MANAGER.read_text(encoding='utf8') if manager is None else manager
    u = (ROOT / 'SecurityTabViewController.m').read_text(encoding='utf8') if ui is None else ui
    b = method(w, WRITE); c = method(m, COMMAND); current = method(w, CURRENT)
    assert b.index('if (gPXGPSWriting)') < b.index('gPXGPSWriting = YES;') < b.index('requestData = [NSPropertyListSerialization') < b.index('[lock lock]')
    assert b.index('[lock lock]') < b.index('atomic_store_explicit(&gPXGPSWriteVersion, version, memory_order_release)') < b.index('old = PXReadRuntimeSourceDictionary')
    assert 'if (!old) return nil;' in b and 'NSPropertyListImmutable' in b and 'kPXGPSWriterLimit' in b
    assert 'frozen = [NSPropertyListSerialization propertyListWithData:requestData options:NSPropertyListImmutable' in b
    assert 'candidate = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable' in b
    assert 'Unsupported GPS preference key' in b and 'Invalid GPS removal' in b and 'PXGPSWriterPinValid(values[key])' in b
    assert 'merged = [old mutableCopy];' in b and 'merged[key] = values[key];' in b
    assert 'NSDataWritingAtomic' in b
    assert b.index('verified = PXReadRuntimeSourceDictionary') < b.index('!verified || ![verified isEqualToDictionary:candidate]') < b.index('initWithSettings:verified generation:version')
    assert b.index('if (locked) [lock unlock];') < b.index('request = nil; frozen = nil; old = nil;') < b.index('gPXGPSWriting = NO;')
    assert 'path = nil; updates = nil; removeKeys = nil;' in b and '@catch' in b
    assert 'atomic_load_explicit(&gPXGPSWriteVersion, memory_order_acquire)' in current
    assert b.index('atomic_fetch_add_explicit(&gPXGPSReadEpoch, 1, memory_order_acq_rel)') < b.index('old = PXReadRuntimeSourceDictionary')
    assert b.index('if (readEpochOpen) atomic_fetch_add_explicit(&gPXGPSReadEpoch, 1, memory_order_release)') < b.index('if (locked) [lock unlock];')
    assert 'readEpochOpen = YES;' in b
    read_current = method(w, 'BOOL PXGPSPreferencesReadEpochIsCurrent(uint64_t epoch)')
    assert '!(epoch & 1) && epoch == PXGPSPreferencesReadEpoch()' in read_current
    assert 'atomic_load_explicit(&gPXGPSReadEpoch, memory_order_acquire)' in method(w, 'uint64_t PXGPSPreferencesReadEpoch(void)')
    assert 'object_getClass(receipt) == PXGPSWriteReceipt.class' in current and '[lock lock]' not in current and 'PXGPSWriterLock()' not in current
    assert c.index('PXWriteGPSPreferences(path, updates, keys, error)') < c.index('@synchronized(self)') < c.index('PXGPSWriteReceiptIsCurrent(receipt)') < c.index('_gpsStateEpoch++;')
    assert 'gPXGPSCommandPreparing = NO;' in c and 'retiredPin = nil; retiredSnapshot = nil;' in c
    on = c.split('} else if (kind == PXGPSToggleOn) {', 1)[1].split('} else {', 1)[0]
    assert '_gpsCoordinateKnown = valid;' in on and '_latitude = valid ? latitude : 0; _longitude = valid ? longitude : 0;' in on
    assert 'if (!valid) _locationSpoofSnapshot = nil;' in on
    assert 'writeToFile:' not in m and 'dictionaryWithContentsOfFile:' not in method(m, '- (void)saveSpoofingLocation:(NSDictionary *)location')
    assert 'Observer failure is not rollback' not in w and 'postNotificationName:' not in w and 'dispatch_async' not in w
    publish = method(m, '- (void)publishGPSLocationChange:(NSDictionary *)info')
    assert '@catch' in publish and '@finally { info = nil; }' in publish
    enable = method(m, '- (BOOL)enableSpoofingWithLatitude:(double)latitude longitude:(double)longitude error:(NSError **)error')
    assert enable.index('if (![self commitGPSUpdates:') < enable.index('[self publishGPSLocationChange:info]')
    apply = method(u, '- (NSDictionary *)applyTargetRegionResponse:(NSDictionary *)json')
    assert apply.index('persistPinnedTargetRegionFromResponse:') < apply.index('savePinnedLocation:') < apply.index('PXWriteGPSPreferences(') < apply.index('[self publishTargetRegionChanged]')
    assert 'writeToFile:' not in apply and '@"gpsCommitted": @(gpsReceipt != nil)' in apply
    assert '@"gpsRequiresAppReopen": @(gpsReceipt != nil)' in apply and 'Reopen target apps to apply GPS.' in apply
    assert '@"Region saved; GPS update failed. Try syncing again."' in apply and 'gpsReceipt = nil; json = nil;' in apply
    assert 'PXPreferencesPath()' in method(u, 'static NSString *PXTargetRegionGPSPath(void)')
    for path in ('tests/PXGPSPreferencesWriterTests.m', 'tests/PXGPSManagerReadStateTests.m', 'tests/PXTargetRegionLifecycleTests.m'):
        check_macro_arity((ROOT / path).read_text(encoding='utf8'), path)
    assert 'scripts/test_gps_preferences_writer.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_gps_preferences_writer.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    print('PASS: GPS acknowledged writer/receipt/adoption/partial-feedback contracts (native/device not implied)')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-gps-writer-') as temp:
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = Path(temp) / (scheme + '-' + mode)
                print('GPS writer native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                    '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(ROOT / 'common'), *defines,
                    str(ROOT / 'common/PXRuntimeSourceStore.m'), str(ROOT / 'common/PXRuntimePublisher.m'),
                    str(ROOT / 'tests/PXGPSPreferencesWriterTests.m'), '-framework', 'Foundation', '-framework', 'CoreFoundation',
                    '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
