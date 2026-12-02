#!/usr/bin/env python3
"""Exact LTZ preparation/hooks with Foundation/CF and controlled scope, file/libc edges."""
from pathlib import Path
import argparse, re, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
HOOK = ROOT / 'TLinkIOSTweak/LocaleTimeZoneHooks.x'
OBJC = [
    ('+ (NSLocale *)currentLocale', 'NSLocale *PXHookCurrentLocale(void)', 'PXNativeLocale()'),
    ('+ (NSLocale *)autoupdatingCurrentLocale', 'NSLocale *PXHookAutoupdatingLocale(void)', 'PXNativeLocale()'),
    ('+ (NSArray<NSString *> *)preferredLanguages', 'NSArray *PXHookLanguages(void)', 'PXNativeArray()'),
    ('- (NSArray<NSString *> *)preferredLocalizations', 'NSArray *PXHookLocalizations(void)', 'PXNativeArray()'),
    ('+ (NSTimeZone *)localTimeZone', 'NSTimeZone *PXHookLocalZone(void)', 'PXNativeZone()'),
    ('+ (NSTimeZone *)systemTimeZone', 'NSTimeZone *PXHookSystemZone(void)', 'PXNativeZone()'),
    ('+ (NSTimeZone *)defaultTimeZone', 'NSTimeZone *PXHookDefaultZone(void)', 'PXNativeZone()'),
]
CF = [
    ('%hookf(CFLocaleRef, CFLocaleCopyCurrent)', 'CFLocaleRef PXHookCFLocale(void)', 'PXNativeCFLocale()'),
    ('%hookf(CFArrayRef, CFLocaleCopyPreferredLanguages)', 'CFArrayRef PXHookCFLanguages(void)', 'PXNativeCFLanguages()'),
    ('%hookf(CFTimeZoneRef, CFTimeZoneCopySystem)', 'CFTimeZoneRef PXHookCFSystemZone(void)', 'PXNativeCFZone()'),
    ('%hookf(CFTimeZoneRef, CFTimeZoneCopyDefault)', 'CFTimeZoneRef PXHookCFDefaultZone(void)', 'PXNativeCFZone()'),
]
C = [
    ('%hookf(struct tm *, localtime, const time_t *timer)', 'struct tm *PXHookLocaltime(const time_t *timer)', 'PXNativeLocaltime(timer)'),
    ('%hookf(struct tm *, localtime_r, const time_t *timer, struct tm *resultBuffer)', 'struct tm *PXHookLocaltimeR(const time_t *timer, struct tm *resultBuffer)', 'PXNativeLocaltimeR(timer, resultBuffer)'),
    ('%hookf(char *, setlocale, int category, const char *locale)', 'char *PXHookSetlocale(int category, const char *locale)', 'PXNativeSetlocale(category, locale)'),
]

def regions(s):
    return s[s.index('static NSString *const kSecuritySettingsPath_LTZ'):s.index('%group PXLocaleTimeZoneRuntime')]

def source_contracts(source=None):
    s = HOOK.read_text(encoding='utf8') if source is None else source
    prep = regions(s)
    assert 'static __thread BOOL gLTZProjecting = NO;' in prep
    assert '@finally { bundleID = nil; processName = nil; }' in method(s, 'static BOOL LTZShouldApply(void)')
    assert prep.count('dictionaryWithContentsOfFile:') == 1
    assert 'PXReadSecuritySetting' not in prep and 'PXCaptureRuntimeSnapshot' not in prep
    assert 'kSecuritySettingsPath_LTZ = @"/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist"' in prep
    for name in ('LTZTargetRegionEnabled', 'LTZTimeSpoofingMode'):
        b = method(s, 'static ' + ('BOOL' if name.endswith('Enabled') else 'NSInteger') + ' ' + name + '(NSDictionary *settings)')
        assert 'isKindOfClass:NSNumber.class' in b and 'isKindOfClass:NSString.class' in b
        assert '@finally { settings = nil; value = nil; }' in b
    languages = method(s, 'static NSArray<NSString *> *LTZPinnedPreferredLanguages(NSDictionary *settings)')
    assert 'language = value[i];' in languages
    assert '![language isKindOfClass:NSString.class] || ![language length]' in languages
    assert 'return value;' in languages and 'language = nil;' in languages
    for signature in ('static id LTZProject(LTZProjectionKind kind, NSArray *original)',
                      'static CFTypeRef LTZCopyCFProjection(LTZProjectionKind kind)'):
        b = method(s, signature)
        assert b.count('LTZSecuritySettings()') == 1
        assert b.index('gLTZProjecting = YES;') < b.index('LTZShouldApply()') < b.index('LTZSecuritySettings()')
        assert 'if (previous) return' in b and '@catch' in b and 'gLTZProjecting = previous;' in b
    cf = method(s, 'static CFTypeRef LTZCopyCFProjection(LTZProjectionKind kind)')
    assert '(__bridge_retained CFArrayRef)ownedLanguages' in cf
    assert 'if (result) CFRelease(result);' in cf and 'ownedLanguages = nil;' in cf
    for signature, _, _ in OBJC + CF:
        b = method(s, signature)
        assert b.count('%orig') == 1
        if signature.startswith('%hookf'):
            assert b.index('if (projected) return') < b.index('return %orig;')
        else:
            assert b.index('%orig') < b.index('LTZProject(') and '?: original;' in b
    for signature, _, _ in C[:2]:
        b = method(s, signature)
        assert b.count('LTZProject(') == 1 and 'LTZApplyProcessTimeZoneName(name)' in b
        assert '@finally { name = nil; gLTZInsideCLibTimeHook = NO; }' in b
        assert b.index('// Fail open' if 'localtime,' in signature else '// Preserve') < b.rindex('return %orig;')
    c = method(s, C[2][0])
    assert c.index('PXSetlocaleShouldUseCanonicalInput(category, locale)') < c.index('LTZProject(')
    assert 'if (!projected)' in c and 'projected = %orig(category, locale);' in c
    assert '@finally { gLTZInsideCLibTimeHook = NO; }' in c
    apply = method(s, 'static void LTZApplyProcessTimeZoneName(NSString *name)')
    assert 'LTZSecuritySettings' not in apply and 'LTZShouldApply' not in apply
    assert '@finally { os_unfair_lock_unlock(&gLTZProcessTimeZoneLock);' in apply
    assert 'objc_precise_lifetime' in apply and 'heldName = nil; name = nil;' in apply
    assert apply.index('gLTZInsideCLibTimeHook = YES;') < apply.index('os_unfair_lock_lock(')
    assert 'gLTZInsideCLibTimeHook = previous;' in apply
    wrapper = method(s, 'static void LTZApplyProcessTimeZone(void)')
    assert wrapper.index('LTZCaptureOriginalTimeZone();') < wrapper.index('LTZProject(')
    capture = method(s, 'static void LTZCaptureOriginalTimeZone(void)')
    assert capture.index('gLTZInsideCLibTimeHook = YES;') < capture.index('dispatch_once(')
    assert '@finally { gLTZInsideCLibTimeHook = previous; }' in capture
    assert 'scripts/test_locale_timezone_boundaries.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_locale_timezone_boundaries.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    check_macro_arity((ROOT / 'tests/PXLocaleTimeZoneBoundaryTests.m').read_text(encoding='utf8'), 'locale-timezone-boundaries')
    print('PASS: LTZ typed single-read and native fallback source contracts (native/device behavior not implied)')

def generate_fragments(folder):
    s = HOOK.read_text(encoding='utf8'); prep = regions(s)
    # Namespace dependency substitution only; preserve all preparation bodies.
    substitutions = {
        'NSBundle.mainBundle.bundleIdentifier': 'PXFixtureBundleID()',
        'NSProcessInfo.processInfo.processName': 'PXFixtureProcessName()',
        '[NSDictionary dictionaryWithContentsOfFile:kSecuritySettingsPath_LTZ]': 'PXFixtureReadSettings(kSecuritySettingsPath_LTZ)',
        'CFLocaleCreate(': 'PXFixtureCFLocaleCreate(',
        'CFTimeZoneCreateWithName(': 'PXFixtureCFZoneCreate(',
        'getenv(': 'PXFixtureGetenv(', 'setenv(': 'PXFixtureSetenv(',
        'unsetenv(': 'PXFixtureUnsetenv(', 'tzset()': 'PXFixtureTzset()',
    }
    # Replace unsetenv first, so setenv is never matched inside its name.
    for old in sorted(substitutions, key=len, reverse=True):
        assert old in prep, old
        prep = re.sub(r'(?<![A-Za-z0-9_])' + re.escape(old), lambda _: substitutions[old], prep)
    (folder / 'PXLTZPreparation.inc').write_text(prep, encoding='utf8')
    hooks = []
    for signature, declaration, native in OBJC + CF + C:
        b = method(s, signature).replace(signature, 'static ' + declaration, 1)
        if signature == C[2][0]:
            b = b.replace('%orig;', native + ';').replace('%orig(', 'PXNativeSetlocale(')
        else:
            b = b.replace('%orig', native)
        assert '%' not in b, signature
        hooks.append(b)
    hooks.append(method(s, 'BOOL PXLocaleTimeZoneWebSpoofActive(void)'))
    (folder / 'PXLTZHooks.inc').write_text('\n\n'.join(hooks), encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-ltz-boundaries-') as temp:
        folder = Path(temp); generate_fragments(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('Locale/timezone native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                                '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(ROOT / 'common'),
                                '-I', str(folder), *defines, str(ROOT / 'common/PXLocaleRuntimeProjection.m'),
                                str(ROOT / 'tests/PXLocaleTimeZoneBoundaryTests.m'), '-framework', 'Foundation',
                                '-framework', 'CoreFoundation', '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
