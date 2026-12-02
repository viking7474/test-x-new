#!/usr/bin/env python3
"""Shared security readers with real disk decoder/snapshot and controlled defaults."""
from pathlib import Path
import argparse,shutil,subprocess,sys,tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity
ROOT=Path(__file__).resolve().parents[1]
SIGNATURES=['id PXReadSecuritySetting(NSString *key)',
            'BOOL PXReadSecurityBool(NSString *key, BOOL defaultValue)',
            'NSInteger PXReadSecurityInteger(NSString *key, NSInteger defaultValue)']

def source_contracts(source=None):
    s=(ROOT/'common/PXSecuritySettingsStore.m').read_text(encoding='utf8') if source is None else source
    raw=method(s,SIGNATURES[0])
    assert 'previous || ![key isKindOfClass:NSString.class] || !key.length' in raw
    assert raw.index('ownedKey = [key copy];')<raw.index('PXCaptureRuntimeSnapshot()')<raw.index('PXSecuritySettingsPath()')
    assert 'disk = PXReadRuntimeSourceDictionary(path, NULL);' in raw
    assert raw.index('if (!disk) return nil;')<raw.index('initWithSuiteName:')
    assert 'value = disk[ownedKey];' in raw and 'if (value != nil) return value;' in raw
    assert 'value = runtime.securitySettings[ownedKey];' in raw and 'objectForKey:ownedKey' in raw
    assert raw.index('gPXReadingSecuritySetting = YES;')<raw.index('[key copy]')
    assert '@catch' in raw and 'gPXReadingSecuritySetting = previous;errno = savedErrno;' in raw
    assert 'defaults=nil;runtime=nil;value=nil;' in raw
    for signature in SIGNATURES[1:]:
        b=method(s,signature)
        assert 'if (previous) return defaultValue;' in b and 'gPXConvertingSecurityScalar = YES;' in b
        assert '@catch' in b and 'return defaultValue;' in b and 'gPXConvertingSecurityScalar = previous;errno = savedErrno;' in b
        assert 'key=nil;value=nil;' in b
    for forbidden in ('PXPerform', 'dispatch_', 'synchronize', 'setObject:', 'NSLog(', 'PXLog('):assert forbidden not in raw
    check_macro_arity((ROOT/'tests/PXSecurityReaderBoundaryTests.m').read_text(encoding='utf8'),'security-readers')
    assert 'scripts/test_security_reader_boundaries.py --native' in (ROOT/'.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_security_reader_boundaries.py' in (ROOT/'scripts/release_hardening.py').read_text()
    print('PASS: Security reader canonical-error/key/reentry source contracts (native/device execution not implied)')

def generate_fragment(folder):
    s=(ROOT/'common/PXSecuritySettingsStore.m').read_text(encoding='utf8')
    guards=s[s.index('// Guards cover optional'):s.index('id PXReadSecuritySetting(')]
    bodies='\n\n'.join(method(s,sig) for sig in SIGNATURES)
    bodies=bodies.replace('NSBundle.mainBundle.bundleIdentifier','PXFixtureBundleID()')
    (folder/'PXSecurityReaders.inc').write_text(guards+bodies,encoding='utf8')

def native_tests():
    assert sys.platform=='darwin' and shutil.which('xcrun'),'--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-security-readers-') as tmp:
        folder=Path(tmp);generate_fragment(folder)
        sources=['common/PXRuntimeSourceStore.m','common/PXRuntimePublisher.m','common/PXRuntimeSnapshotReader.m','tests/PXSecurityReaderBoundaryTests.m']
        for scheme,defines in [('rootful',[]),('roothide',['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode,flag in [('plain-arc','-fno-objc-arc-exceptions'),('arc-eh','-fobjc-arc-exceptions')]:
                binary=folder/(scheme+'-'+mode)
                subprocess.run(['xcrun','clang','-O0','-fobjc-arc','-fblocks','-fexceptions','-fobjc-exceptions',flag,
                    '-Wall','-Wextra','-Werror=implicit-function-declaration','-I',str(ROOT/'common'),'-I',str(folder),*defines,
                    *[str(ROOT/p) for p in sources],'-framework','Foundation','-framework','CoreFoundation','-o',str(binary)],cwd=ROOT,check=True,timeout=60)
                print('Security reader native matrix:',scheme,mode,flush=True)
                subprocess.run([str(binary)],cwd=ROOT,check=True,timeout=90)

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--native',action='store_true');args=parser.parse_args();source_contracts()
    if args.native:native_tests()
