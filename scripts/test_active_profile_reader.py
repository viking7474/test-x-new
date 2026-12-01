#!/usr/bin/env python3
"""Presence-authoritative live selection; exact production paths and reader fragments."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity
ROOT=Path(__file__).resolve().parents[1]
SIGNATURES=[
    'NSString *PXPreferencesPath(void)','NSString *PXWeaponXBasePath(void)','NSString *PXProfilesPath(void)',
    'NSString *PXCurrentProfileInfoPath(void)','NSString *PXLegacyActiveProfileInfoPath(void)',
    'NSString *PXValidatedProfileID(id value)',
    'static NSDictionary *PXReadProfileSelectionRecord(NSString *path, BOOL *absent)',
    'NSString *PXActiveProfileID(void)','NSString *PXProfileRootPath(NSString *profileID)',
    'NSString *PXProfileIdentityPath(NSString *profileID)','NSString *PXProfileDeviceIDsPath(NSString *profileID)',
    'NSString *PXActiveProfileRootPath(void)','NSString *PXActiveProfileIdentityPath(void)','NSString *PXActiveProfileDeviceIDsPath(void)',
]

def source_contracts(source=None):
    s=(ROOT/'common/PXPaths.m').read_text(encoding='utf8') if source is None else source
    read=method(s,SIGNATURES[6]);active=method(s,SIGNATURES[7]);validate=method(s,SIGNATURES[5])
    assert 'O_NOFOLLOW | O_NONBLOCK' in read and 'if (absent && errno == ENOENT) *absent = YES;' in read
    assert 'S_ISREG(before.st_mode)' in read and 'before.st_size > 32 * 1024 * 1024' in read
    assert 'errno == EINTR' in read and 'if (count <= 0) return nil;' in read and 'offset +=' in read
    assert 'before.st_ino != leaf.st_ino' in read and 'before.st_size != after.st_size' in read
    assert 'NSPropertyListImmutable' in read and '[record isKindOfClass:NSDictionary.class]' in read
    assert 'if (fd >= 0) close(fd);' in read and 'data=nil;record=nil;' in read
    assert active.index('if (!absent) return PXValidatedProfileID(currentInfo[@"ProfileId"]);')<active.index('legacyPath = PXLegacyActiveProfileInfoPath();')
    assert 'if (previous) return nil;' in active and 'gPXReadingActiveSelection = previous;errno = savedErrno;' in active
    assert 'lstat(canonicalPath.fileSystemRepresentation, &observed) == 0 || errno != ENOENT' in active
    assert 'legacyInfo[@"currentProfileId"]' in active and '@catch' in active
    assert '[profileID characterAtIndex:i] == 0' in validate and '@finally { value=nil;profileID=nil; }' in validate
    assert 'copy];' in validate and 'whitespaceAndNewlineCharacterSet' in validate
    for forbidden in ('dispatch_', 'PXPerform', 'PXCaptureRuntimeSnapshot', 'writeToFile:', 'NSLog(', 'PXLog('):
        assert forbidden not in read+active
    check_macro_arity((ROOT/'tests/PXActiveProfileReaderTests.m').read_text(encoding='utf8'),'active-profile')
    assert 'scripts/test_active_profile_reader.py --native' in (ROOT/'.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_active_profile_reader.py' in (ROOT/'scripts/release_hardening.py').read_text()
    print('PASS: Active-profile presence/descriptor/ID source contracts (native/device execution not implied)')

def generate_fragment(folder):
    s=(ROOT/'common/PXPaths.m').read_text(encoding='utf8')
    bodies=[method(s,sig) for sig in SIGNATURES]
    (folder/'PXActiveProfilePaths.inc').write_text('static __thread BOOL gPXReadingActiveSelection;\n'+'\n\n'.join(bodies),encoding='utf8')

def native_tests():
    assert sys.platform=='darwin' and shutil.which('xcrun'),'--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-active-profile-') as temp:
        folder=Path(temp);generate_fragment(folder)
        for scheme,defines in [('rootful',[]),('roothide',['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode,flag in [('plain-arc','-fno-objc-arc-exceptions'),('arc-eh','-fobjc-arc-exceptions')]:
                binary=folder/(scheme+'-'+mode)
                subprocess.run(['xcrun','clang','-O0','-fobjc-arc','-fblocks','-fexceptions','-fobjc-exceptions',flag,
                    '-Wall','-Wextra','-Werror=implicit-function-declaration','-I',str(ROOT/'common'),'-I',str(folder),*defines,
                    str(ROOT/'tests/PXActiveProfileReaderTests.m'),'-framework','Foundation','-o',str(binary)],cwd=ROOT,check=True,timeout=60)
                print('Active-profile native matrix:',scheme,mode,flush=True)
                subprocess.run([str(binary)],cwd=ROOT,check=True,timeout=90)

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--native',action='store_true');args=parser.parse_args();source_contracts()
    if args.native:native_tests()
