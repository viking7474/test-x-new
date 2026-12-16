#!/usr/bin/env python3
"""Scope decision cache ages and reload throttle under wall-clock rollback."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
MANAGER = ROOT / 'common/IdentifierManager.m'
AGE = 'static BOOL PXScopeDecisionAgeIsFresh(NSTimeInterval age)'
RELOAD = 'static BOOL PXScopeReloadIsDue(NSTimeInterval now, NSTimeInterval previous)'
RECORD = 'static BOOL PXScopeRecordEnabled(id record)'
ENABLED = '- (BOOL)isApplicationEnabled:(NSString *)bundleID'
SPOOF = '- (BOOL)shouldSpoofForBundle:(NSString *)bundleID'

def source_contracts(source=None):
    s = MANAGER.read_text(encoding='utf8') if source is None else source
    age = method(s, AGE); reload = method(s, RELOAD)
    enabled = method(s, ENABLED); spoof = method(s, SPOOF)
    assert 'return isfinite(age) && age >= 0.0 && age < 30.0;' in age
    assert 'return isfinite(now) && (!isfinite(previous) || now < previous || now - previous > 60.0);' in reload
    assert 'PXScopeDecisionAgeIsFresh(now - timestamp)' in enabled
    assert 'PXScopeReloadIsDue(now, _appEnabledLastReloadTime)' in enabled
    assert 'PXScopeDecisionAgeIsFresh([[NSDate date] timeIntervalSinceDate:cachedAt])' in spoof
    assert enabled.index('[self loadScopedApps];') < enabled.index('_appEnabledLastReloadTime = now;')
    for body, cache in ((enabled, 'id cachedValue = _appEnabledCache[bundleID];'), (spoof, 'id cachedValue = self.spoofCache[bundleID];')):
        assert body.index('PXCaptureRuntimeSnapshot()') < body.index(cache) < body.index('PXScopeDecisionAgeIsFresh(')
        assert body.count('[NSDate date]') == 2
    for forbidden in ('dispatch_', 'NSDate', 'PXRead', 'PXPerform', 'PXLog(', '@synchronized', 'while ('):
        assert forbidden not in age + reload
    assert 'scripts/test_scope_cache_clock.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_scope_cache_clock.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    check_macro_arity((ROOT / 'tests/PXScopeCacheClockTests.m').read_text(encoding='utf8'), 'scope-clock')
    print('PASS: Scope decision finite/nonnegative TTL and rollback reload contracts (native/device not implied)')

def generate_fragments(folder):
    s = MANAGER.read_text(encoding='utf8')
    (folder / 'PXScopeClockHelpers.inc').write_text('\n\n'.join(method(s, sig) for sig in (AGE, RELOAD, RECORD)), encoding='utf8')
    bodies = [method(s, sig) for sig in (ENABLED, SPOOF)]
    assert sum(b.count('[NSDate date]') for b in bodies) == 4
    (folder / 'PXScopeClockMethods.inc').write_text('\n\n'.join(bodies).replace('[NSDate date]', '[PXScopeFixtureClock date]'), encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-scope-clock-') as temp:
        folder = Path(temp); generate_fragments(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('Scope clock native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                    '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(ROOT / 'common'), '-I', str(folder),
                    *defines, str(ROOT / 'common/PXRuntimeSnapshotReader.m'), str(ROOT / 'tests/PXScopeCacheClockTests.m'),
                    '-framework', 'Foundation', '-framework', 'CoreFoundation', '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
