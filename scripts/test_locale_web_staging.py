#!/usr/bin/env python3
"""Document-start LTZ/Canvas owner boundaries; native WebKit objects are facades."""
from pathlib import Path
import argparse, shutil, subprocess, sys, tempfile
from test_runtime_identifier_writers import method
from test_profile_creation_flow import check_macro_arity

ROOT = Path(__file__).resolve().parents[1]
LTZ = ROOT / 'TLinkIOSTweak/LocaleTimeZoneHooks.x'
CANVAS = ROOT / 'TLinkIOSTweak/CanvasFingerprintHooks.x'
INSTALL = 'void PXInstallLocaleTimeZoneUserScript(WKUserContentController *controller)'
OWNER = 'static void PXInstallDocumentStartSpoofScripts(WKUserContentController *controller)'
MARKER = 'static BOOL PXUserContentControllerContainsMarker(WKUserContentController *controller, NSString *marker)'
ADD = 'static void PXAddDocumentStartUserScriptIfNeeded(WKUserContentController *controller,\n                                                  NSString *source,\n                                                  NSString *marker)'

def source_contracts(locale=None, canvas=None):
    s = LTZ.read_text(encoding='utf8') if locale is None else locale
    c = CANVAS.read_text(encoding='utf8') if canvas is None else canvas
    b = method(s, INSTALL); owner = method(c, OWNER)
    for body, key in ((b, 'kPXLocaleTimeZoneInstallingKey'), (owner, 'kPXDocumentStartInstallingKey')):
        assert 'if (!controller || ![NSThread isMainThread]) return;' in body
        assert body.index('![NSThread isMainThread]') < body.index('objc_getAssociatedObject(')
        assert 'if (objc_getAssociatedObject(controller, &' + key + ')) return;' in body
        assert 'if (entered) objc_setAssociatedObject(controller, &' + key + ', nil,' in body
        assert '@finally' in body and 'controller = nil;' in body
        assert 'dispatch_' not in body and 'removeAllUserScripts' not in body and 'evaluateJavaScript' not in body
    assert owner.index('![NSThread isMainThread]') < owner.index('PX_RUNTIME_READ_OPERATION') < owner.index('PXInstallDeviceSpecUserScripts(controller)')
    assert owner.index('PXInstallDeviceSpecUserScripts(controller)') < owner.index('PXInstallLocaleTimeZoneUserScript(controller)')
    assert owner.index('PXInstallLocaleTimeZoneUserScript(controller)') < owner.index('PXDisplayWebScreenSpoofEnabled()')
    assert b.index('scripts = controller.userScripts;') < b.index('rawMemo = objc_getAssociatedObject')
    assert b.count('controller.userScripts') == 1
    assert 'baseIndex < configIndex' in b and '[lastConfig isEqualToString:config]' in b
    assert 'if (!scoped && baseIndex == NSNotFound && configIndex == NSNotFound)' in b
    assert 'timeZoneName = scoped ? [LTZProject(LTZProjectionTimeZoneName, nil) copy] : nil;' in b
    assert 'BOOL needsBase = scoped && baseIndex == NSNotFound;' in b
    assert 'if (!json) return;' in b and 'if (!baseScript) return;' in b and 'if (!configScript) return;' in b
    assert 'timeZoneName ? LTZJavaScriptJSONValue(timeZoneName) : @"[null]"' in b
    assert b.index('configScript = [[WKUserScript alloc]') < b.index('[controller addUserScript:baseScript]')
    assert b.index('[controller addUserScript:baseScript]') < b.index('[controller addUserScript:configScript]')
    assert b.rindex('[controller addUserScript:configScript]') < b.rindex('kPXLocaleTimeZoneControllerStateKey, preparedMemo')
    assert 'for (NSUInteger i' in b and '@catch' in b and 'rawMemo = nil; memoState = nil; memoConfig = nil;' in b
    json = method(s, 'static NSString *LTZJavaScriptJSONValue(NSString *timeZoneName)')
    assert 'if (!data) return nil;' in json and 'packet = nil;' in json and 'timeZoneName = nil;' in json
    assert 'for (NSUInteger i' in method(c, MARKER) and 'scripts = nil; script = nil; source = nil;' in method(c, MARKER)
    assert '@finally' in method(c, ADD)
    assert 'scripts/test_locale_web_staging.py --native' in (ROOT / '.github/workflows/build-ios-arm.yml').read_text()
    assert 'scripts/test_locale_web_staging.py' in (ROOT / 'scripts/release_hardening.py').read_text()
    assert 'scripts/test_locale_web_scripts.js' in (ROOT / 'scripts/release_hardening.py').read_text()
    check_macro_arity((ROOT / 'tests/PXLocaleWebStagingTests.m').read_text(encoding='utf8'), 'locale-web-staging')
    print('PASS: LTZ/Canvas document-start staging source contracts (native WebKit/device behavior not implied)')

def generate_fragments(folder):
    s = LTZ.read_text(encoding='utf8'); c = CANVAS.read_text(encoding='utf8')
    ltz = 'static char kPXLocaleTimeZoneControllerStateKey, kPXLocaleTimeZoneInstallingKey;\n'
    ltz += '\n\n'.join(method(s, signature) for signature in (
        'static NSString *LTZJavaScriptJSONValue(NSString *timeZoneName)',
        'static NSString *LTZJavaScriptBaseSource(void)', INSTALL))
    assert ltz.count('[NSJSONSerialization dataWithJSONObject:packet options:0 error:NULL]') == 1
    ltz = ltz.replace('[NSJSONSerialization dataWithJSONObject:packet options:0 error:NULL]', 'PXFixtureJSON(packet)')
    (folder / 'PXLTZWeb.inc').write_text(ltz, encoding='utf8')
    owner = 'static char kPXDocumentStartInstallingKey;\n'
    owner += '\n\n'.join(method(c, signature) for signature in (MARKER, ADD, OWNER))
    assert owner.count('[[NSBundle mainBundle] bundleIdentifier]') == 1
    owner = owner.replace('[[NSBundle mainBundle] bundleIdentifier]', 'PXFixtureBundleID()')
    (folder / 'PXDocumentStartOwner.inc').write_text(owner, encoding='utf8')

def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-ltz-web-') as temp:
        folder = Path(temp); generate_fragments(folder)
        for scheme, defines in [('rootful', []), ('roothide', ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1'])]:
            for mode, flag in [('plain-arc', '-fno-objc-arc-exceptions'), ('arc-eh', '-fobjc-arc-exceptions')]:
                binary = folder / (scheme + '-' + mode)
                print('Locale Web staging native matrix:', scheme, mode, flush=True)
                subprocess.run(['xcrun', 'clang', '-O0', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions', flag,
                                '-Wall', '-Wextra', '-Werror=implicit-function-declaration', '-I', str(folder), *defines,
                                str(ROOT / 'tests/PXLocaleWebStagingTests.m'), '-framework', 'Foundation',
                                '-framework', 'CoreFoundation', '-o', str(binary)], cwd=ROOT, check=True, timeout=60)
                subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=60)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(); parser.add_argument('--native', action='store_true'); args = parser.parse_args()
    source_contracts()
    if args.native: native_tests()
