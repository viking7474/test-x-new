#!/usr/bin/env python3
"""Static contracts for the RootHide build lane and randomized-jbroot paths."""

from pathlib import Path
from test_roothide_package_metadata import source_contracts as package_metadata_contracts
from test_runtime_identifier_writers import method


ROOT = Path(__file__).resolve().parents[1]


def read(relative: str) -> str:
    return (ROOT / relative).read_text(encoding="utf-8")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


makefile = read("Makefile")
control = read("control.roothide")
package_metadata_contracts()
compat = read("common/PXJailbreakCompat.h")
postinst = read("DEBIAN/postinst")
keychain = read("scripts/keychain_backup.sh")
workflow = read(".github/workflows/build-ios-arm.yml")
bottom_buttons = read("BottomButtons.m")
view_controller = read("TLinkIOSViewController.m")
daemon = read("WeaponXMountDaemon/WeaponXDaemon.m")
launchd_plist = read("com.hydra.weaponx.guardian.plist")
entitlements = read("ent.plist")
daemon_entitlements = read("daemon_ent.plist")
file_debug = read("TLinkIOSTweak/PXFileDebug.h")
tweak_main = read("TLinkIOSTweak/Tweak.x")
device_model_hooks = read("TLinkIOSTweak/DeviceModelHooks.x")
ios_version_hooks = read("TLinkIOSTweak/IOSVersionHooks.x")
scope = read("TLinkIOSTweak/PXScope.m")
runtime_snapshot = read("common/PXRuntimeSnapshot.m")
runtime_publisher = read("common/PXRuntimePublisher.m")
identity_snapshot = read("common/PXIdentitySnapshot.m")
storage_hooks = read("TLinkIOSTweak/StorageHooks.x")
battery_hooks = read("TLinkIOSTweak/BatteryHooks.x")
boot_time_hooks = read("TLinkIOSTweak/BootTimeHooks.x")
network_hooks = read("TLinkIOSTweak/NetworkConnectionTypeHooks.x")
theme_hooks = read("TLinkIOSTweak/ThemeHooks.x")
user_defaults_hooks = read("TLinkIOSTweak/UserDefaultsHooks.x")
pasteboard_hooks = read("TLinkIOSTweak/PasteboardHooks.x")
identifier_manager = read("common/IdentifierManager.m")
guardian = read("WeaponXGuardian.m")

for token in (
    "THEOS_PACKAGE_SCHEME=roothide",
    "ARCHS=arm64",
    "TARGET=iphone:clang:16.5:15.0",
    "_THEOS_DEB_PACKAGE_CONTROL_PATH=$(CURDIR)/control.roothide",
    "release-package-roothide",
    "env -u _THEOS_TOP_INVOCATION_DONE",
    "-u THEOS_SCHEMA -u _THEOS_CLEANED_SCHEMA_SET",
):
    require(token in makefile, f"Makefile missing RootHide contract: {token}")

require("Architecture: iphoneos-arm64e" in control, "RootHide control architecture is wrong")
require("firmware (>= 15.0)" in control, "RootHide minimum firmware is missing")
roothide_scheme = makefile.split('ifeq ($(THEOS_PACKAGE_SCHEME),roothide)', 1)[1].split('endif', 1)[0]
require('override _THEOS_DEB_PACKAGE_CONTROL_PATH := $(CURDIR)/control.roothide' in roothide_scheme,
        "direct RootHide builds can fall back to rootful control metadata")
roothide_workflow = workflow.split('  build-roothide:', 1)[1]
require('python3 scripts/test_roothide_package_metadata.py --control "$VERIFY_DIR/DEBIAN/control"' in roothide_workflow,
        "RootHide CI does not verify injector dependencies from the actual package")
require("com.apple.private.security.storage.AppBundles" in entitlements and
        "com.apple.private.security.storage.AppDataContainers" in entitlements,
        "RootHide app entitlements are missing documented container access")
require("WeaponXDaemon_CODESIGN_FLAGS = -Sdaemon_ent.plist" in makefile,
        "WeaponXDaemon still uses GUI application entitlements")
require("platform-application" in daemon_entitlements and
        "com.apple.private.security.no-sandbox" in daemon_entitlements and
        "com.apple.private.security.storage.AppBundles" in daemon_entitlements and
        "com.apple.private.security.storage.AppDataContainers" in daemon_entitlements and
        "com.apple.private.security.container-required" not in daemon_entitlements and
        "com.apple.private.security.no-container" not in daemon_entitlements and
        "aps-environment" not in daemon_entitlements and
        "com.apple.security.application-groups" not in daemon_entitlements,
        "WeaponXDaemon entitlements do not match RootHide's documented jailbreak-executable requirements")
require("RootHide: moving Theos-staged tweaks to ElleKit /usr/lib/TweakInject" in makefile and
        "RootHide: preserving Theos-staged WeaponXDaemon" in makefile and
        "RootHide: preserving Theos-staged backup_helper" in makefile and
        "mkdir -p $(THEOS_STAGING_DIR)/usr/lib/TweakInject" in makefile and
        "mv $(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/TLinkIOSTweak.dylib $(THEOS_STAGING_DIR)/usr/lib/TweakInject/" in makefile,
        "RootHide build does not relocate Theos-staged tweaks into ElleKit's canonical injector directory")
require("THEOS_PACKAGE_SCHEME_ROOTHIDE" in compat, "RootHide compile guard is missing")
require("jbroot(path)" in compat, "RootHide path conversion is missing")
require("rootfs(path)" in compat, "RootHide bootstrap argument conversion is missing")
require("PXBootstrapArguments" in compat, "RootHide CLI argument adapter is missing")

for relative in (
    "AppEntitlementsReader.m",
    "AppDataBackupManager.m",
    "AppDataCleaner.m",
    "WeaponXGuardian.m",
    "WeaponXMountDaemon/WeaponXDaemon.m",
):
    require("PXJailbreakCompat.h" in read(relative), f"{relative} does not import RootHide compatibility")

command_runner = read("CommandRunner.m")
require('PXJailbreakRootPath(@"/bin/bash")' in command_runner, "RootHide shell scripts are not routed through jbroot Bash")

require('ROOTFS_PREFIX="/rootfs"' in postinst, "postinst does not route user data to RootHide rootfs")
require('${ROOTFS_PREFIX}/var/mobile/Library' in postinst, "postinst still treats jbroot /var/mobile as user data")
require('launchd_postinst_debug.log' in postinst and
        'WeaponXDaemon" --sync-once' in postinst and
        'launchctl bootstrap system "$PLIST"' in postinst and
        'launchctl kickstart -k "system/$LABEL"' in postinst and
        'launchctl print "system/$LABEL"' in postinst,
        "RootHide postinst does not self-test/bootstrap/verify the privileged filter-sync daemon")
require('arrayWithObjects:@"TLinkIOS"' not in daemon and
        '- (void)startProcess:' not in daemon and
        '_protectedProcesses = [NSMutableArray array];' in daemon,
        "WeaponXDaemon must never respawn the TLinkIOS GUI")
require('--sync-once' in daemon and
        'daemon_runtime_status.plist' in daemon and
        'runOneShotSelfTest' in daemon,
        "WeaponXDaemon is missing the install-time executable self-test contract")
require('PX_TWEAK_LOAD_NOTIFY' in file_debug and
        'notify_set_state(token, (uint64_t)(uint32_t)getpid())' in file_debug and
        'PXFileDebugSignalTweakLoaded();' in tweak_main and
        'tweak_load_probe.plist' in daemon and
        'recordTweakLoadSignal' in daemon and
        'proc_pidpath' in daemon and
        'notify_get_state(self.tweakLoadNotifyToken, &state)' in daemon,
        "RootHide tweak-load diagnostics still depend on sandbox-local /tmp state")
require('PX_BOOTSTRAP_DECISION_NOTIFY' in file_debug and
        'PXFileDebugSignalBootstrapDecision' in tweak_main and
        'tweak_bootstrap_probe.plist' in daemon and
        '@"reasonName"' in daemon and '@"roleName"' in daemon and
        '@"bundleID"' in daemon and
        'notify_get_state(self.bootstrapDecisionNotifyToken, &state)' in daemon,
        "RootHide bootstrap diagnostics do not identify the denied/allowed target process")
require('PX_HOOK_DIAGNOSTIC_NOTIFY' in file_debug and
        'PXFileDebugSignalHookDiagnostic' in file_debug and
        'reachedMask |= (uint16_t)(1u << ((uint8_t)stage - 1u))' in file_debug and
        'notify_get_state(token, &previous)' in file_debug and
        'hook_install_probe.plist' in daemon and
        'recordHookDiagnosticSignal' in daemon and
        'notify_get_state(self.hookDiagnosticNotifyToken, &state)' in daemon and
        'notify_set_state(_hookDiagnosticNotifyToken, 0)' in daemon and
        'notify_set_state(self.hookDiagnosticNotifyToken, 0)' not in
            daemon.split('- (void)recordHookDiagnosticSignal', 1)[1].split('- (void)recordTweakLoadSignal', 1)[0] and
        '@"reachedStages"' in daemon and
        'PXHookDiagnosticStageIdentitySnapshot' in tweak_main and
        'PXHookDiagnosticStageNativeCoordinator' in tweak_main and
        'PXHookDiagnosticStageIdentifiersGroup' in tweak_main and
        'PXHookDiagnosticStageSysctlObserved' in tweak_main and
        'PXHookDiagnosticStageSysctlByNameObserved' in tweak_main and
        'PXHookDiagnosticStageMobileGestaltObserved' in tweak_main and
        'PXHookDiagnosticStageIOKitObserved' in tweak_main and
        'PXHookDiagnosticStageUnameObserved' in tweak_main and
        'PXHookDiagnosticStageSystemVersionObserved' in tweak_main and
        'PXHookDiagnosticStageDeviceModelHooks' in device_model_hooks and
        'PXHookDiagnosticStageIOSVersionHooks' in ios_version_hooks and
        'PXHookDiagnosticStageIOSVersionCFBundleHook' in ios_version_hooks,
        "RootHide hook-install telemetry must be cross-sandbox, cumulative, and cover native/profile surfaces")
require('common/PXPaths.m common/PXRuntimeSnapshot.m' in makefile and
        'PXJailbreakRootPath(@"/Library/WeaponX/Runtime/runtime_snapshot.plist")' in runtime_snapshot and
        'PXRuntimeSnapshotLocalContainerPath' in runtime_snapshot and
        'Library/Caches/com.hydra.tlinkios/runtime_snapshot.plist' in runtime_snapshot and
        '@"mirroredBundles"' in runtime_snapshot and
        '@"matchedBundles"' in runtime_snapshot and
        '/var/mobile/Containers/Data/Application' in runtime_snapshot and
        'MCMMetadataIdentifier' in runtime_snapshot and
        'PXCreateRuntimeSnapshotPublisher' in runtime_snapshot and
        'PXRuntimeWritePropertyList(snapshot, path, owner, group, 0644, error)' in runtime_snapshot and
        'mkstemp(temporary)' in runtime_publisher and
        'rename(temporary, path.fileSystemRepresentation)' in runtime_publisher and
        '@"globalScope"' in runtime_snapshot and '@"securitySettings"' in runtime_snapshot and
        '@"tlinkSettings"' in runtime_snapshot and '@"profileSettings"' in runtime_snapshot and
        '@"deviceIDs"' in runtime_snapshot and '@"profileArtifacts"' in runtime_snapshot and
        '@"storage"' in runtime_snapshot and '@"batteryInfo"' in runtime_snapshot and
        '@"bootTime"' in runtime_snapshot and '@"systemUptime"' in runtime_snapshot,
        "RootHide runtime mirror is missing profile artifacts or is not mirrored atomically into scoped app containers")
# Carrier memo and artifact reads now reuse the same captured operationView.
# Require the capture and all fields inside that exact reader, rather than an
# obsolete variable alias somewhere else in the source file.
network_carrier_reader = method(network_hooks, "static NSDictionary *getCarrierDetailsFromProfile()")
require('PXRuntimeReadSnapshot *operationView = PXCaptureRuntimeSnapshot();' in network_carrier_reader and
        '[operationView profileArtifact:@"carrierDetails"]' in network_carrier_reader and
        '[operationView profileArtifact:@"networkSettings"]' in network_carrier_reader and
        'deviceIDs = operationView.deviceIDs;' in network_carrier_reader and
        'objc_getAssociatedObject(operationView, &carrierResultKey)' in network_carrier_reader,
        "RootHide carrier fields and memo must use the same captured operation view")
require('[runtimeView profileArtifact:@"storage"]' in storage_hooks and
        'runtimeView.tlinkSettings' in storage_hooks and
        '[runtimeView profileArtifact:@"batteryInfo"]' in battery_hooks and
        'runtimeView.deviceIDs' in battery_hooks and
        'PXCaptureRuntimeSnapshot()' in boot_time_hooks and
        '[snapshot profileArtifact:@"bootTime"]' in boot_time_hooks and
        '[snapshot profileArtifact:@"systemUptime"]' in boot_time_hooks and
        '[runtimeView profileArtifact:@"networkSettings"]' in network_hooks and
        '[runtimeView profileArtifact:@"deviceTheme"]' in theme_hooks and
        '[runtimeView profileArtifact:@"userDefaultsUUID"]' in user_defaults_hooks and
        '[runtimeView profileArtifact:@"pasteboardUUID"]' in pasteboard_hooks,
        "RootHide runtime hooks still depend on sandbox-inaccessible profile plist paths")
require('publishRuntimeSnapshotWithReason' in daemon and
        'runtime_snapshot_debug.plist' in daemon and
        'NSDictionary *publishStats = result[@"stats"]' in daemon and
        '@"publishStats"' in daemon and
        'runtimeStateFingerprint' in daemon and
        'runtime-fingerprint-changed' in daemon and
        'PXCurrentProfileInfoPath()' in daemon and
        'notify_post("com.hydra.tlinkios.runtimeSnapshotChanged")' in runtime_snapshot and
        'com.hydra.tlinkios.scopedAppsChanged' in daemon,
        "WeaponXDaemon does not publish/invalidate/diagnose/poll-fallback the RootHide runtime mirror")
require('PXCaptureRuntimeSnapshot().securitySettings' in scope and
        'PXCaptureRuntimeSnapshot().globalScope' in scope and
        'CFSTR("com.hydra.tlinkios.runtimeSnapshotChanged")' in scope,
        "PXScope still depends on sandbox-inaccessible rootfs settings on RootHide")
require('PXRuntimeSnapshotRegisterPreparation' in identity_snapshot and
        'roothide-runtime-mirror' in identity_snapshot and
        'com.hydra.tlinkios.runtimeSnapshotChanged' in identity_snapshot,
        "PXIdentitySnapshot does not consume/invalidate the RootHide runtime mirror")
require('runtimeView.tlinkSettings' in identifier_manager and
        'runtimeSettings[@"EnabledIdentifiers"]' in identifier_manager and
        'runtimeEnabled[lookupType]' in identifier_manager and
        'PXRuntimeSnapshotImpliesIdentifierEnabled(type, runtimeView)' in identifier_manager and
        'PXIdentifierManagerIsManagerProcess' in identifier_manager and
        'if (!PXIdentifierManagerIsManagerProcess())' in identifier_manager and
        'PXCaptureRuntimeSnapshot().globalScope' in identifier_manager and
        'PXCurrentIdentitySnapshot()' in identifier_manager,
        "IdentifierManager does not separate live manager settings from RootHide injected-host snapshot settings")
active_profile_method = identifier_manager[
    identifier_manager.index('- (NSString *)getActiveProfileId'):
    identifier_manager.index('- (NSString *)profileIdentityPath {')
]
require('if (!PXIdentifierManagerIsManagerProcess())' in active_profile_method and
        'return PXCaptureRuntimeSnapshot().profileID;' in active_profile_method and
        'if (!profileID.length) profileID = PXActiveProfileID();' in active_profile_method and
        active_profile_method.index('if (!PXIdentifierManagerIsManagerProcess())') <
        active_profile_method.index('return PXCaptureRuntimeSnapshot().profileID;') <
        active_profile_method.index('if (!profileID.length) profileID = PXActiveProfileID();'),
        "RootHide manager can still regenerate identifiers into the stale runtime-snapshot profile")
current_value_method = identifier_manager[
    identifier_manager.index('- (NSString *)currentValueForIdentifier'):
    identifier_manager.index('#pragma mark - App Management')
]
require('if (!PXIdentifierManagerIsManagerProcess())' in current_value_method and
        current_value_method.index('if (!PXIdentifierManagerIsManagerProcess())') <
        current_value_method.index('PXIdentitySnapshot *runtimeSnapshot = PXCurrentIdentitySnapshot();'),
        "RootHide manager can still read identifier values from a stale runtime snapshot")
full_settings_save = method(identifier_manager, '- (BOOL)saveSettingsWithSourceCommitIdentifier:(NSString **)identifier forIdentifier:(NSString *)type beforeImage:(NSDictionary **)beforeImage error:(NSError **)error')
settings_source_reader = method(identifier_manager, 'static NSDictionary *PXCaptureIdentifierSettingsSources(NSString *canonicalPath, NSString *legacyPath, NSString *scopePath, NSError **error)')
require('PXCanonicalIdentifierToggleKeys' in identifier_manager and
        'PXSanitizedIdentifierSettings(self.settings)' in identifier_manager and
        'PXCaptureIdentifierSettingsSources(prefsFile, legacyPrefsFile, scopedAppsFile,' in identifier_manager and
        'PXReadRuntimeSourceDictionary(selected, error)' in settings_source_reader and
        settings_source_reader.count('if (code != ENOENT)') == 2 and
        'NSDictionary *normalizedFlags = PXSanitizedIdentifierSettings(settingsSnapshot);' in full_settings_save and
        'saveDict[@"EnabledIdentifiers"] = normalizedFlags;' in full_settings_save and
        'if (hasStorage) saveDict[@"StorageSystemEnabled"] = normalizedStorage;' in full_settings_save and
        full_settings_save.count('PXValidateManagerSettingsSources(nil, stagedScope, writeError)') == 2 and
        'updatedSettings[@"canvasNoiseSeedNonce"]' not in identifier_manager and
        'updatedSettings[@"canvasFingerprintingEnabled"]' not in identifier_manager,
        "Identifier settings persistence can still corrupt EnabledIdentifiers or clobber suite-level feature flags")
reset_prepare = method(view_controller, '- (BOOL)prepareResetProfileWithOptions:(NSDictionary *)options preview:(NSDictionary *)preview expectedProfileID:(NSString *)profileID error:(NSError **)error')
reset_flow = method(view_controller, '- (void)createNextProfileAndRandomizeWithWarnings:(NSArray<NSString *> *)warnings')
require('if (![self ensureDashboardFakeOptionsEnableRequiredIdentifiers:options expectedProfileID:profileID error:error]) return NO;' in reset_prepare and
        'regenerateAllEnabledIdentifiersForExpectedActiveProfileID:profileID error:&generationError' in reset_prepare and 'if (!generated)' in reset_prepare and
        reset_prepare.index('ensureDashboardFakeOptionsEnableRequiredIdentifiers:options') <
        reset_prepare.index('regenerateAllEnabledIdentifiersWithError:') < reset_prepare.index('applyFakePreviewToCurrentProfile:preview') and
        'if (![self prepareResetProfileWithOptions:fakeOptions preview:preparedPreview expectedProfileID:createdProfileID error:&preparationError])' in reset_flow,
        "Dashboard Reset Data must stop after required identifier or regeneration failure before applying the preview")
require('primaryStorageEnabled != nil' in storage_hooks and
        'secondaryStorageEnabled != nil' in storage_hooks and
        'runtimeStorage[@"TotalStorage"] != nil && runtimeStorage[@"FreeStorage"] != nil' in storage_hooks and
        '@"TotalStorage": @"128"' in storage_hooks and '@"FreeStorage": @"38.4"' in storage_hooks,
        "RootHide storage still treats a missing sparse toggle/artifact differently from rootful fallback semantics")
require('@"enabledIdentifierMap"' in runtime_snapshot and
        '@"tlinkSettingsKeys"' in runtime_snapshot and
        '@"enabledIdentifierKeys"' in runtime_snapshot and
        '@"missingEnabledArtifacts"' in runtime_snapshot and
        '@"StorageSystem": @"storage"' in runtime_snapshot and
        '@"Battery": @"batteryInfo"' in runtime_snapshot,
        "RootHide runtime snapshot diagnostics do not expose raw/effective identifier settings and artifacts")
require('<key>UserName</key>' not in launchd_plist and
        '<key>GroupName</key>' not in launchd_plist and
        '<key>POSIXSpawnType</key>' not in launchd_plist and
        '<key>ProcessType</key>' not in launchd_plist and
        '<string>/Library/WeaponX/WeaponXDaemon</string>' in launchd_plist,
        "RootHide LaunchDaemon plist is not minimal/bootstrap-safe")
require('HELPER_TOOL_PATH="${PX_SCRIPT_DIR}/backup_helper"' in keychain, "Keychain helper is not package-relative")
require("PX_JBROOT_PREFIX" in keychain, "Keychain dependencies do not support randomized jbroot")
require('"/rootfs/var/containers/Bundle/Application"' in keychain, "Keychain app discovery does not inspect RootHide rootfs")
require('const char *sbreload = "/usr/bin/sbreload"' not in view_controller,
        "Dashboard reset still bypasses RootHide-aware respring resolution")
require("[buttons killEnabledApps];" in view_controller and
        "[buttons performRespring]" in view_controller,
        "Dashboard reset does not route through the shared RootHide-aware process controller")
require("Không thể respring" in view_controller and "Restart SpringBoard thủ công" in view_controller,
        "Dashboard does not surface a RootHide respring failure to the user")
require("PXJailbreakPathCandidates" in bottom_buttons and
        "WIFEXITED(status) && WEXITSTATUS(status) == 0" in bottom_buttons,
        "RootHide respring does not validate resolved CLI execution")
require("static BOOL PXWriteSubstrateFilterPlists(void)" in view_controller and
        "return [syncStatus isEqualToString:@\"in_sync\"];" in view_controller,
        "Filter synchronization does not report whether the installed RootHide filters match")
require("PXWriteSubstrateFilterPlistsInternal(BOOL waitForInstalledFilters)" in view_controller and
        "if (installedAnyBefore && installedAllBefore) return YES;" in view_controller and
        "if (!waitForInstalledFilters)" in view_controller and
        '@"staged_async"' in view_controller and
        "scheduleStartupHookScopeRepair" in view_controller and
        "syncHookScopeToResetAppsWaitingForDaemon:NO" in view_controller and
        "replaceApplicationScopeWithBundleIDs" in view_controller,
        "RootHide dashboard startup can still block first-frame rendering on filter synchronization")
batch_scope_start = identifier_manager.index("- (BOOL)replaceApplicationScopeWithBundleIDs:")
batch_scope_end = identifier_manager.index("- (NSDictionary *)getApplicationInfo:", batch_scope_start)
batch_scope_body = identifier_manager[batch_scope_start:batch_scope_end]
require('id proxy = [proxyClass respondsToSelector:@selector(applicationProxyForIdentifier:)] ? [(id)proxyClass applicationProxyForIdentifier:bundleID] : nil;' in batch_scope_body and
        'id build = [proxy respondsToSelector:@selector(bundleVersion)] ? [proxy bundleVersion] : nil;' in batch_scope_body and
        all(f'respondsToSelector:@selector({selector})' in batch_scope_body
            for selector in ('localizedName', 'shortVersionString', 'bundleVersion')) and
        "LSApplicationProxy *proxy" not in batch_scope_body and
        "performSelector:" not in batch_scope_body and
        "valueForKey:" not in batch_scope_body and
        "PXScopeOptionalKVCString(" not in batch_scope_body,
        "RootHide replacement metadata requires guarded id receivers and its existing no-KVC fallback")
primary_controller_start = view_controller.index("@implementation TLinkIOSViewController")
primary_view_did_load_start = view_controller.index("- (void)viewDidLoad", primary_controller_start)
primary_view_did_load_end = view_controller.index("- (void)viewDidLayoutSubviews", primary_view_did_load_start)
primary_view_did_load = view_controller[primary_view_did_load_start:primary_view_did_load_end]
require("[self setupUI];" in primary_view_did_load and
        "[self loadSettings];" not in primary_view_did_load and
        "[self setupProfileManagement];" not in primary_view_did_load,
        "Dashboard startup still builds hidden legacy app/profile UI before the first frame")
require("#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)" in guardian and
        "void StartWeaponXGuardian(void)" in guardian and
        "RootHide installs WeaponXDaemon as a persistent LaunchDaemon" in guardian,
        "RootHide still starts the redundant GUI guardian during application launch")
require('NSString *canonicalDir = PXJailbreakRootPath(@"/usr/lib/TweakInject")' in view_controller and
        '@"daemon_sync_timeout"' in view_controller and
        'attempt < 60' in view_controller and
        '[NSThread sleepForTimeInterval:0.05]' in view_controller,
        "RootHide filter writer does not verify ElleKit's canonical TweakInject directory")
require('kCheckInterval = 0.5' in daemon and
        '- (NSString *)stagingFingerprint' in daemon and
        'lastStagingFingerprint' in daemon and
        '@"stagingFingerprint"' in daemon and
        '@"syncSequence"' in daemon,
        "WeaponXDaemon is missing change-gated fast fallback synchronization")
require('TLinkIOSTweak=%@%@' in view_controller and
         'KeychainBridge=%@%@' not in view_controller and
        'daemonSync=%@ seq=%@ ts=%@' in view_controller and
        'targetWrite=%@ (%@)' in view_controller,
        "Reset Data error does not surface daemon target-access/per-filter diagnostics")
require(view_controller.index('CFSTR("com.hydra.tlinkios.filterPlistChanged")') <
        view_controller.index('NSString *syncStatus = nil;'),
        "Filter writer still decides failure before notifying the root daemon")
require('return PXJailbreakRootPath(@"/usr/lib/TweakInject");' in daemon and
        '@"target-dir-missing"' in daemon and
        'ElleKit canonical /usr/lib/TweakInject is missing' in daemon,
        "RootHide daemon does not use/fail-closed on ElleKit's canonical TweakInject path")
require("if (![self syncHookScopeToResetAppIDs:apps waitingForDaemon:YES])" in view_controller and
        "Không thể bật hook" in view_controller,
        "Reset Data does not stop safely when the injection filter cannot be installed")
reset_profile_start = view_controller.index("- (void)createNextProfileAndRandomizeWithWarnings:")
reset_profile_end = view_controller.index("- (NSString *)currentProfileRestoreIndexKey", reset_profile_start)
reset_profile_method = view_controller[reset_profile_start:reset_profile_end]
apply_profile_marker = "[self prepareResetProfileWithOptions:"
profile_notification_marker = 'CFSTR("com.hydra.tlinkios.profileChanged")'
require('applyDashboardPreview:preview expectedActiveProfileID:profileID error:&previewError' in reset_prepare and 'if (!applied)' in reset_prepare and
        apply_profile_marker in reset_profile_method and
        profile_notification_marker in reset_profile_method and
        "CFNotificationCenterPostNotification" in reset_profile_method and
        reset_profile_method.index(apply_profile_marker) <
        reset_profile_method.index(profile_notification_marker),
        "Reset Data does not republish RootHide runtime mirrors after clearing app containers")
require("RootHide Bootstrap > App List" not in view_controller and
        "PXRootHideBundlesMissingInjection" not in view_controller,
        "Dopamine2-roothide must not be treated like the separate Bootstrap/AppEnabler product")

for token in (
    "build-roothide:",
    "https://github.com/roothide/theos.git",
    "make clean THEOS_PACKAGE_SCHEME=roothide",
    "make package THEOS_PACKAGE_SCHEME=roothide",
    "tlinkios-roothide-build",
):
    require(token in workflow, f"GitHub Actions missing RootHide lane token: {token}")

require("make release-package-roothide" not in workflow,
        "RootHide CI must not nest a top-level Theos build inside an initialized make")
require(workflow.index("make clean THEOS_PACKAGE_SCHEME=roothide") <
        workflow.index("make package THEOS_PACKAGE_SCHEME=roothide"),
        "RootHide CI must clean before starting the independent package invocation")
require('dpkg-deb -c "$PACKAGE_FILE" | grep -q' not in workflow,
        "RootHide package verification must not use a SIGPIPE-prone grep pipeline")
require('test ! -e "$VERIFY_DIR/Library/MobileSubstrate/DynamicLibraries/TLinkIOSTweak.dylib"' in workflow and
        'test ! -e "$VERIFY_DIR/Library/MobileSubstrate/DynamicLibraries/WeaponXKeychainBridge.dylib"' in workflow,
        "RootHide package verification still permits duplicate/dead legacy injector dylibs")
require('brew update' not in workflow and
        workflow.count('HOMEBREW_NO_INSTALL_UPGRADE: "1"') == 2 and
        workflow.count('brew unlink openssl@1.1 || true') == 2 and
        'find "$LDID_PREFIX"' not in workflow and
        workflow.count('LDID_DIR="$(brew --prefix ldid)/bin"') == 2 and
        workflow.count('DPKG_DIR="$(brew --prefix dpkg)/bin"') == 2 and
        workflow.count('command -v dpkg-deb') == 2,
        "GitHub Actions dependency setup is not protected from Homebrew OpenSSL/link-path regressions")
for token in (
    'dpkg-deb -x "$PACKAGE_FILE" "$VERIFY_DIR"',
    'test -x "$VERIFY_DIR/Applications/TLinkIOS.app/TLinkIOS"',
    'test -x "$VERIFY_DIR/Library/WeaponX/WeaponXDaemon"',
    'test -x "$VERIFY_DIR/Library/WeaponX/backup_helper"',
    'test -f "$VERIFY_DIR/usr/lib/TweakInject/TLinkIOSTweak.dylib"',
    'test -f "$VERIFY_DIR/usr/lib/TweakInject/TLinkIOSTweak.plist"',
    'test ! -e "$VERIFY_DIR/usr/lib/TweakInject/WeaponXKeychainBridge.dylib"',
    'test ! -e "$VERIFY_DIR/usr/lib/TweakInject/WeaponXKeychainBridge.plist"',
    'test ! -e "$VERIFY_DIR/Library/MobileSubstrate/DynamicLibraries/WeaponXKeychainBridge.plist"',
    'scripts/test_keychain_bridge_retirement.py --package-root "$VERIFY_DIR"',
    "@loader_path/.jbroot/usr/lib/libroothide.dylib",
    "DAEMON_ENTITLEMENTS=\"$(ldid -e \"$VERIFY_DIR/Library/WeaponX/WeaponXDaemon\")\"",
    "com.apple.private.security.storage.AppBundles",
    "com.apple.private.security.storage.AppDataContainers",
):
    require(token in workflow, f"RootHide extracted-package verification missing: {token}")

print("RootHide build static contracts: PASS")
