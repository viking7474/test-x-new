#!/usr/bin/env python3
"""Presence-authoritative identifier settings, with exact reader and real decoder."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / 'common/IdentifierManager.m'
READER = 'static NSDictionary *PXCaptureIdentifierSettingsSources(NSString *canonicalPath, NSString *legacyPath, NSString *scopePath, NSError **error)'
ERROR = 'static NSError *PXIdentifierSettingsReadError(NSString *message)'
VALIDATOR = 'static BOOL PXValidateManagerSettingsSources(NSDictionary *settings, NSDictionary *scope, NSError **error)'

def source_contracts(source=None):
    s = MANAGER.read_text(encoding='utf8') if source is None else source
    b = method(s, READER); load = method(s, '- (void)loadSettings')
    assert 'static __thread BOOL reading;' in b
    assert b.index('if (reading)') < b.index('reading = YES;') < b.index('[canonicalPath copy]')
    assert 'return nil;' in b[b.index('if (reading)'):b.index('reading = YES;')]
    for token in ('[canonicalPath copy]', '[legacyPath copy]', '[scopePath copy]', 'canonical.isAbsolutePath', 'legacy.isAbsolutePath', 'scope.isAbsolutePath'):
        assert token in b
    assert b.count('if (code != ENOENT)') == 2 and b.count('lstat(') == 4
    assert 'selected = canonical;' in b and b.count('stringByStandardizingPath') == 3
    assert b.index('lstat(canonical.fileSystemRepresentation, &before)') < b.index('legacyFallback = YES; selected = legacy;') < b.index('PXReadRuntimeSourceDictionary(selected, error)')
    assert b.count('PXReadRuntimeSourceDictionary(') == 2
    assert 'if (!settings) return nil;' in b and 'PXValidateManagerSettingsSources(settings, scopedApps, error)' in b
    assert 'before.st_dev != after.st_dev' in b and 'before.st_ino != after.st_ino' in b and 'before.st_size != after.st_size' in b
    assert 'selectedAbsent ? (observed == 0 || observedError != ENOENT)' in b
    assert 'legacyFallback && (lstat(canonical.fileSystemRepresentation, &after) == 0 || errno != ENOENT)' in b
    assert b.index('PXValidateManagerSettingsSources(settings, scopedApps, error)') < b.index('int observed = lstat(') < b.index('if (legacyFallback &&') < b.index('return @{')
    assert 'canonicalPath = nil; legacyPath = nil; scopePath = nil;' in b
    assert 'selected = nil; settings = nil; scopedApps = nil;' in b
    assert 'reading = NO; errno = savedErrno;' in b and '@catch' in b and '@finally' in b
    for forbidden in ('fileExistsAtPath:', 'dictionaryWithContentsOfFile:', 'writeToFile:', 'dispatch_', 'NSUserDefaults', 'PXPerform', 'PXLog('):
        assert forbidden not in b
    assert 'fileExistsAtPath:' not in load and 'dictionaryWithContentsOfFile:' not in load
    assert load.count('PXCaptureIdentifierSettingsSources(') == 2
    assert load.index('PXPerformStandaloneRuntimeSourceWrite') < load.index('PXCaptureIdentifierSettingsSources(')
    assert '#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)\n    if (!PXIdentifierManagerIsManagerProcess()) return;' in load
    assert load.index('if (!managerSources) { self.error = sourceError; return; }') < load.index('self.settings = newSettings;')
    assert 'PXCaptureRuntimeSnapshot' not in load
    check_macro_arity((ROOT / 'tests/PXIdentifierSettingsAuthorityTests.m').read_text(encoding='utf8'), 'identifier-settings')
    assert 'scripts/test_identifier_settings_authority.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_identifier_settings_authority.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    print('PASS: Identifier settings presence/error/reentry authority (native/device not implied)')

def generate_fragments(folder):
    s = MANAGER.read_text(encoding='utf8')
    bodies = [method(s, sig) for sig in (ERROR, VALIDATOR, READER)]
    assert bodies[2].count('lstat(') == 4 and bodies[2].count('PXReadRuntimeSourceDictionary(') == 2
    bodies[2] = bodies[2].replace('lstat(', 'PXFixtureSettingsProbe(').replace('PXReadRuntimeSourceDictionary(', 'PXFixtureSettingsRead(')
    (folder / 'PXIdentifierSettingsReader.inc').write_text('\n\n'.join(bodies), encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-identifier-settings-') as temp:
        folder = Path(temp); generate_fragments(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('Identifier settings native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                    '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(ROOT / 'common'), '-I', str(folder),
                    *defines, str(ROOT / 'common/PXRuntimeSourceStore.m'), str(ROOT / 'common/PXRuntimePublisher.m'),
                    str(ROOT / 'tests/PXIdentifierSettingsAuthorityTests.m'), '-framework', 'Foundation', '-framework', 'CoreFoundation', '-o', str(binary)],
                    cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
