#!/usr/bin/env python3
"""Real source/lifecycle engine + exact compatibility selection methods."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity
ROOT=Path(__file__).resolve().parents[1]
METHODS=[
    '- (BOOL)persistProfileSelectionInfo:(NSDictionary *)info error:(NSError **)error',
    '- (BOOL)updateCurrentProfileInfoWithProfile:(Profile *)profile error:(NSError **)error',
    '- (BOOL)saveCentralProfileInfo:(NSDictionary *)infoDict',
    '- (void)updateCurrentProfileInfoWithProfile:(Profile *)profile',
]

def source_contracts(manager=None, pair=None):
    manager=(ROOT/'common/ProfileManager.m').read_text(encoding='utf8') if manager is None else manager
    pair=(ROOT/'common/PXRuntimeProfileSelection.m').read_text(encoding='utf8') if pair is None else pair
    for signature in METHODS[:2]:
        body=method(manager,signature)
        assert 'PXPerformStandaloneRuntimeSourceWrite(' in body and 'PXPerformRuntimeSourceWrite(' not in body
        assert 'PXCopyRuntimeProfileSelectionRecord(info, error)' in body
        assert 'objc_precise_lifetime' in body and 'PXRequireNoPendingProfileDeletion(error)' in body
    explicit=method(manager,METHODS[0])
    assert explicit.index('PXCopyRuntimeProfileSelectionRecord')<explicit.index('PXProfileIdentityPath')
    metadata=method(manager,METHODS[1])
    assert metadata.index('if (!committed) return NO;')<metadata.index('mirrorCurrentProfileID:')
    stage=method(pair,'BOOL PXStageRuntimeProfileSelection(PXRuntimeSourceTransaction *tx, NSDictionary *info,\n    NSString *centralPath, NSString *legacyPath, NSError **error)')
    assert stage.index('PXCopyRuntimeProfileSelectionRecord(info, error)')<stage.index('setDictionary:frozen atPath:centralPath')
    assert 'setDictionary:frozen atPath:legacyPath' in stage and 'if (!frozen) return NO;' in stage
    assert '@finally' in stage and 'frozen=nil;' in stage
    freeze=method(pair,'NSDictionary *PXCopyRuntimeProfileSelectionRecord(NSDictionary *info, NSError **error)')
    assert 'NSPropertyListImmutable' in freeze and 'dataWithPropertyList:info' in freeze
    assert 'PXValidatedProfileID(frozen[@"ProfileId"])' in freeze and '@catch' in freeze and 'data=nil;frozen=nil;' in freeze
    check_macro_arity((ROOT/'tests/PXProfileSelectionBoundaryTests.m').read_text(encoding='utf8'),'selection-boundaries')
    assert 'scripts/test_profile_selection_boundaries.py --native' in (ROOT/'.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_profile_selection_boundaries.py' in (ROOT/'scripts/release_hardening.py').read_text()
    print('PASS: Selection standalone ACK/frozen-pair source contracts (native/device execution not implied)')

def generate_fragment(folder):
    source=(ROOT/'common/ProfileManager.m').read_text(encoding='utf8')
    bodies=[method(source,sig) for sig in METHODS]
    (folder/'PXSelectionMethods.inc').write_text('\n\n'.join(bodies),encoding='utf8')
    (folder/'PXSelectionDeclarations.inc').write_text('\n'.join(sig+';' for sig in METHODS),encoding='utf8')
    paths=(ROOT/'common/PXPaths.m').read_text(encoding='utf8')
    (folder/'PXSelectionValidator.inc').write_text(method(paths,'NSString *PXValidatedProfileID(id value)'),encoding='utf8')

def native_tests():
    assert sys.platform=='darwin' and shutil.which('xcrun'),'--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-selection-') as temp:
        folder=Path(temp);generate_fragment(folder)
        sources=['common/PXRuntimeProfileSelection.m','common/PXRuntimeSourceStore.m','common/PXRuntimePublisher.m',
                 'common/PXProfileLifecycleLease.m','common/PXProfileDeletionJournal.m','tests/PXProfileSelectionBoundaryTests.m']
        for scheme,defines in [('rootful',[]),('roothide',['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode,flag in [('plain-arc','-fno-objc-arc-exceptions'),('arc-eh','-fobjc-arc-exceptions')]:
                binary=folder/(scheme+'-'+mode)
                subprocess.run(['xcrun','clang','-O0','-fobjc-arc','-fblocks','-fexceptions','-fobjc-exceptions',flag,
                    '-DPX_SOURCE_TRANSACTION_TESTING=1','-Wall','-Wextra','-Werror=implicit-function-declaration',
                    '-I',str(ROOT/'common'),'-I',str(folder),*defines,*[str(ROOT/p) for p in sources],
                    '-framework','Foundation','-framework','CoreFoundation','-o',str(binary)],cwd=ROOT,check=True,timeout=60)
                print('Selection boundary native matrix:',scheme,mode,flush=True)
                subprocess.run([str(binary)],cwd=ROOT,check=True,timeout=90)

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--native',action='store_true');args=parser.parse_args();source_contracts()
    if args.native:native_tests()
