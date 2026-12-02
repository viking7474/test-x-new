#!/usr/bin/env python3
"""Canvas typed settings/master/runtime packet with real decoder, schema and FNV."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / 'TLinkIOSTweak/CanvasFingerprintHooks.x'
MASTER = 'static BOOL PXCanvasMasterEnabled(NSDictionary *settings)'
WRAPPER = 'static BOOL isCanvasFingerprintProtectionEnabledForCurrentApp(void)'
BUILD = 'static NSString *PXBuildFingerprintRuntimeUpdateScript(NSString *bundleID, NSString **markerOut)'
BOOL = 'static BOOL PXCanvasSettingBool(NSDictionary *settings, NSString *key, BOOL defaultValue)'
LEVEL = 'static NSInteger PXCanvasNoiseLevel(NSDictionary *settings)'
NONCE = 'static uint32_t PXCanvasSeedNonce(NSDictionary *settings)'
READER = 'static NSDictionary *PXCanvasSettingsDictionary(void)'

def region(s):
    return s[s.index('static __thread BOOL gCanvasReadingSettings'):s.index('#pragma mark - Helper Functions')]

def source_contracts(source=None):
    s = HOOK.read_text(encoding='utf8') if source is None else source
    p = region(s); r = method(s, READER)
    assert 'static __thread BOOL gCanvasConvertingSetting;' in p
    assert 'if (previous) return @{};' in r and 'gCanvasReadingSettings = previous;' in r
    assert r.index('gCanvasReadingSettings = YES;') < r.index('PX_RUNTIME_READ_OPERATION;')
    assert 'view.valid ? view.securitySettings : nil' in r
    root = r.split('#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)', 2)[2].split('#else', 1)[0]
    assert 'PXCaptureRuntimeSnapshot()' in root and 'PXCanvasReadSettingsAtPath' not in root
    assert 'if (i && [path isEqualToString:primary]) continue;' in r
    assert 'if (!absent) return settings ?: @{};' in r
    reader = method(s, 'static NSDictionary *PXCanvasReadSettingsAtPath(NSString *path, BOOL *absent)')
    assert 'if (absent) *absent = NO;' in reader and 'if (errno != ENOENT) return nil;' in reader
    assert reader.index('if (errno != ENOENT) return nil;') < reader.index('if (absent) *absent = YES;')
    assert 'PXReadRuntimeSourceDictionary(path, NULL)' in reader and 'path = nil;' in reader
    assert 'dictionaryWithContentsOfFile:' not in p
    for sig in (BOOL, LEVEL, NONCE, MASTER):
        b = method(s, sig)
        assert 'gCanvasConvertingSetting = YES;' in b and 'gCanvasConvertingSetting = previous;' in b
        assert '@catch' in b and '@finally' in b and 'settings = nil;' in b
        assert 'isKindOfClass:NSNumber.class' in b
        if sig != NONCE: assert 'isKindOfClass:NSString.class' in b
        expected = {BOOL: 'defaultValue', LEVEL: '1', NONCE: '0', MASTER: 'NO'}[sig]
        assert 'if (previous) return ' + expected + ';' in b
    assert 'MAX(0, MIN(3, level))' in method(s, LEVEL)
    assert '(uint32_t)[raw unsignedIntValue] : 0' in method(s, NONCE)
    master = method(s, MASTER)
    assert 'if (!enabled) enabled = settings[@"CanvasFingerprint"];' in master
    wrapper = method(s, WRAPPER)
    assert wrapper.count('PXCanvasSettingsDictionary()') == 1 and 'PXCanvasMasterEnabled(settings)' in wrapper
    build = method(s, BUILD)
    assert build.count('PXCanvasSettingsDictionary()') == 1 and 'PXCanvasMasterEnabled(settings)' in build
    assert 'isCanvasFingerprintProtectionEnabledForCurrentApp()' not in build
    assert 'if (markerOut) *markerOut = nil;' in build and 'bundleID = nil; settings = nil; deviceIds = nil;' in build
    assert 'if (!marker) return nil;' in build and 'if (!script) return nil;' in build
    assert build.index('script = [NSString stringWithFormat:') < build.index('if (markerOut) *markerOut = marker;')
    assert 'scripts/test_canvas_settings_boundaries.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_canvas_settings_boundaries.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    check_macro_arity((ROOT / 'tests/PXCanvasSettingsBoundaryTests.m').read_text(encoding='utf8'), 'canvas-settings')
    print('PASS: Canvas settings typed/master/read authority/runtime packet contracts (native/device not implied)')

def generate_fragments(folder):
    s = HOOK.read_text(encoding='utf8')
    prep = region(s) + '\n\n' + '\n\n'.join(method(s, sig) for sig in (MASTER, WRAPPER))
    assert prep.count('lstat(') == 1 and prep.count('PXReadRuntimeSourceDictionary(') == 1
    prep = prep.replace('lstat(', 'PXFixtureLstat(').replace('PXReadRuntimeSourceDictionary(', 'PXFixtureDecode(')
    (folder / 'PXCanvasSettings.inc').write_text(prep, encoding='utf8')
    seeds = 'static NSInteger getNoiseSeedForBundle(NSString *bundleID);\n'
    seeds += '\n\n'.join(method(s, sig) for sig in (
        'static uint32_t PXStableSeedForBundle(NSString *bundleID, NSDictionary *deviceIds, uint32_t nonce)',
        'static uint32_t PXEffectiveCanvasSeed(NSString *bundleID, NSDictionary *deviceIds, NSDictionary *settings)', BUILD))
    seeds = seeds.replace('[NSString stringWithFormat:', '[PXCanvasFixtureString stringWithFormat:')
    (folder / 'PXCanvasRuntimePacket.inc').write_text(seeds, encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-canvas-settings-') as temp:
        folder = Path(temp); generate_fragments(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('Canvas settings native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                    '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(ROOT / 'common'), '-I', str(folder),
                    *defines, str(ROOT / 'common/PXRuntimeSourceStore.m'), str(ROOT / 'common/PXRuntimePublisher.m'),
                    str(ROOT / 'common/PXDeviceProfileSchema.m'), str(ROOT / 'tests/PXCanvasSettingsBoundaryTests.m'),
                    '-framework', 'Foundation', '-framework', 'CoreFoundation', '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
