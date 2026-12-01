#!/usr/bin/env python3
"""Exact UserDefaults getter fragments; native Foundation facades are not iOS defaults."""
from pathlib import Path
import argparse, hashlib, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity
ROOT=Path(__file__).resolve().parents[1]
HOOK=ROOT/'TLinkIOSTweak/UserDefaultsHooks.x'
GETTERS=[('id','objectForKey',0),('NSString *','stringForKey',1),('NSDictionary *','dictionaryForKey',2),('NSArray *','arrayForKey',3),('NSData *','dataForKey',4),('id','valueForKey',5),('id','objectForKeyedSubscript',6)]

def source_contracts(source=None):
    s=HOOK.read_text(encoding='utf8') if source is None else source
    hooks=s.split('#pragma mark - NSUserDefaults Hooks',1)[1].split('#pragma mark - Constructor',1)[0]
    assert hooks.count('- (')==7 and '#if 0' not in hooks and 'URLForKey:' not in hooks and 'PXLog(' not in hooks
    for typ,name,route in GETTERS:
        key='defaultName' if route<5 else 'key'
        b=method(s,f'- ({typ}){name}:(NSString *){key}')
        assert 'objc_precise_lifetime' in b and 'PX_RUNTIME_READ_OPERATION;' in b
        assert '@finally { isInsideHook = previous;' in b and 'PXScopeIsReadingSecuritySettings()' in b
        if route<5:
            assert b.index('isInsideHook = YES;')<b.index('original = %orig;')<b.index('PXProjectDefaultsValue')
            assert '@catch' not in b
        else:
            assert b.index('@catch')<b.index('[receiver objectForKey:key]')<b.rindex('return %orig;')
    traversal=method(s,'static id PXProcessDefaultsCollection(id object, NSString *spoofedUUID, NSHashTable *active, NSUInteger depth)')
    assert 'depth >= 128 || [active containsObject:object]' in traversal
    assert 'if (!replacement) return nil;' in traversal and '[active removeObject:object]' in traversal
    assert 'getSpoofedUserDefaultsUUID' not in traversal and 'depth + 1' in traversal
    assert 'for (' not in traversal and 'enumerator=nil;' in traversal and 'while ((key = [enumerator nextObject]))' in traversal
    projector=method(s,'static id PXProjectDefaultsValue(id original, NSString *key, NSUInteger mode)')
    assert projector.count('getSpoofedUserDefaultsUUID()')==1 and 'spoofedUUID = [spoofedUUID copy];' in projector
    assert 'if (!spoofedUUID.length) return original;' in projector
    assert projector.index('!isUUIDKey(key)')<projector.index('shouldSpoofForBundle')
    assert '@catch' in projector and 'return original;' in projector
    helper=(ROOT/'common/PXP1AFilters.m').read_text(encoding='utf8')
    pure=helper.split('#pragma mark - UserDefaults',1)[1].split('#pragma mark - Pasteboard',1)[0]
    assert 'NSRegularExpressionSearch' not in pure and 'stringByAppendingString' not in pure
    assert 'static NSString * const patterns[]' in pure and 'static NSString * const suffixes[]' in pure
    assert 'characterAtIndex:i' in pure and 'str=nil;' in pure
    # Historical authority and cold/bootstrap surface must not drift in this patch.
    protected={'ctor': '86b439763ef22bd77fb4df95d946bf0bc9c6fed0bddbd9bfe3806102894a2925', 'static BOOL shouldSpoofForBundle(NSString *bundleID)': '596623e45c6a19f34ed32e3b8483c1bcb85f8d6019c6ead15ea9b28cea34b3d0', 'static NSString *getSpoofedUserDefaultsUUID(void)': 'f721c571a71fb117e11c6bd46f66159b17ebde6fa77f41606fa93f2666f9ac4f'}
    for sig,digest in protected.items():
        fragment=s[s.index('%ctor {'):] if sig=='ctor' else method(s,sig)
        assert hashlib.sha256(fragment.encode()).hexdigest()==digest, sig
    check_macro_arity((ROOT/'tests/PXUserDefaultsBoundaryTests.m').read_text(encoding='utf8'),'defaults')
    assert 'scripts/test_user_defaults_boundaries.py --native' in (ROOT/'.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_user_defaults_boundaries.py' in (ROOT/'scripts/release_hardening.py').read_text()
    print('PASS: UserDefaults native dispatch/traversal source contracts (device defaults not implied)')

def generate_fragment(folder):
    s=HOOK.read_text(encoding='utf8')
    helpers=s[s.index('// Per-read traversal:'):s.index('#pragma mark - NSUserDefaults Hooks')]
    bodies=[]
    for typ,name,route in GETTERS:
        key='defaultName' if route<5 else 'key'
        signature=f'- ({typ}){name}:(NSString *){key}'
        body=method(s,signature).replace(signature,f'static id PXDefaultsHook{route}(id self, SEL _cmd, NSString *{key})')
        body=body.replace('%orig',f'PXDefaultsOriginal(self, _cmd, {key}, {route})')
        bodies.append(body)
    (folder/'PXUserDefaultsBoundaries.inc').write_text(helpers+'\n'+'\n'.join(bodies),encoding='utf8')

def native_tests():
    assert sys.platform=='darwin' and shutil.which('xcrun'),'--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-defaults-') as tmp:
        folder=Path(tmp);generate_fragment(folder)
        for scheme,defines in [('rootful',[]),('roothide',['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode,flag in [('plain-arc','-fno-objc-arc-exceptions'),('arc-eh','-fobjc-arc-exceptions')]:
                binary=folder/(scheme+'-'+mode)
                subprocess.run(['xcrun','clang','-O0','-fobjc-arc','-fblocks','-fexceptions','-fobjc-exceptions',flag,
                    '-Wall','-Wextra','-Werror=implicit-function-declaration','-I',str(ROOT/'common'),'-I',str(folder),*defines,
                    str(ROOT/'common/PXP1AFilters.m'),str(ROOT/'tests/PXUserDefaultsBoundaryTests.m'),'-framework','Foundation','-o',str(binary)],cwd=ROOT,check=True,timeout=60)
                print('UserDefaults native facade matrix:',scheme,mode,flush=True)
                subprocess.run([str(binary)],cwd=ROOT,check=True,timeout=90)

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('--native',action='store_true');args=p.parse_args();source_contracts()
    if args.native:native_tests()
