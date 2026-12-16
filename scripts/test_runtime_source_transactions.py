#!/usr/bin/env python3
"""4C.1 partial enrollment contracts; --native runs production source transactions."""
from pathlib import Path
import argparse
import json
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
read = lambda p: (ROOT / p).read_text(encoding='utf-8')


def method(source, signature):
    return source.split(signature + ' {', 1)[1].split('\n- (', 1)[0]


def manager_role_fragment():
    """Keep production preprocessor directives, including any guard BEFORE the helper."""
    source = read('common/IdentifierManager.m')
    sanitizer = source.index('static NSDictionary *PXSanitizedIdentifierSettings')
    start = source.index('\n}', sanitizer) + 2
    end = source.index('\nstatic BOOL PXRuntimeSnapshotImpliesIdentifierEnabled', start)
    return source[start:end]


def source_contracts():
    core = read('common/PXRuntimeSourceStore.m')
    paths = read('common/PXRuntimeSources.m')
    runtime = read('common/PXRuntimeSnapshot.m')
    manager = read('common/IdentifierManager.m')
    fixture = read('tests/PXRuntimeSourceStoreTests.m')
    role = manager_role_fragment()
    assert role.lstrip().startswith('static BOOL PXIdentifierManagerIsManagerProcess(void)'), 'manager role helper must compile on rootful too'
    assert role.index('static BOOL PXIdentifierManagerIsManagerProcess') < role.index('#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)')
    publisher_header = read('common/PXRuntimePublisher.h')
    for name in ('Loader', 'Writer', 'Distributor', 'Notifier'):
        assert f'(^ _Nonnull PXRuntimePublication{name})' in publisher_header
    assert 'NSDictionary * _Nonnull (^ _Nonnull PXRuntimePublicationDistributor)' in publisher_header
    manifest = json.loads(read('docs/audit-implementation/runtime-source-writers.json'))
    assert manifest['schemaVersion'] == 1 and manifest['rollout'] == '4C.2H5S-partial'
    assert len(manifest['sources']) == 19 and len({x['field'] for x in manifest['sources']}) == 19
    for source in manifest['sources']:
        for writer in source['writers']:
            assert writer in manifest['writers'], f'unknown writer: {writer}'
    for writer in manifest['writers'].values():
        for file in writer['files']:
            assert (ROOT / file).is_file(), f'manifest refers to missing source: {file}'
    assert manifest['writers']['profile-lifecycle']['status'] == 'partial'
    assert manifest['writers']['preferences-daemon']['status'] == 'external'
    assert manifest['writers']['identifier-settings-scope']['status'] == 'enrolled'
    for token in ('NSRecursiveLock', 'LOCK_SH', 'LOCK_EX', 'LOCK_NB', 'CLOCK_MONOTONIC',
                  'O_CLOEXEC | O_NOFOLLOW', 'st.st_nlink != 1', 'geteuid() != _owner',
                  'pending.plist', 'commit.plist', 'transactionID', 'commitID',
                  'Source transaction pending recovery', 'NSPropertyListImmutable'):
        assert token in core, f'source gate/journal contract missing: {token}'
    assert 'if (![self checkPaths:entries error:error]) return NO;' in core
    restore = method(core, '- (BOOL)restoreEntries:(NSArray<NSDictionary *> *)entries error:(NSError **)error')
    assert restore.index('checkPaths:entries') < restore.index('for (NSDictionary *entry')
    assert 'unlink(path.fileSystemRepresentation)' in restore and 'unsignedShortValue' in restore
    commit = method(core, '- (BOOL)commitTransaction:(PXRuntimeSourceTransaction *)transaction error:(NSError **)error')
    assert commit.index('self.journalPath, _owner') < commit.index('transaction.staged[path], path') < commit.index('commit, self.commitPath')
    assert '@finally' in commit and '[self recover:NULL]' in commit
    assert commit.index('BOOL markerCommitted = NO;') < commit.index('@try')
    assert commit.index('PXRuntimeWritePropertyList(commit, self.commitPath') < commit.index('markerCommitted = YES;') < commit.index('self.testCheckpoint(@"commit-written")')
    assert commit.count('if (!markerCommitted) @throw;') == 2
    assert commit.index('@catch (NSException *exception)') < commit.index('@finally') < commit.index('@catch (NSException *recoveryException)')
    assert 'self.testCheckpoint(@"journal-cleanup")' in commit and 'self.testCheckpoint(@"transaction-recovery")' in commit

    capture = method(core, '- (NSDictionary *)capture:(NSDictionary *(^)(NSError **))loader error:(NSError **)error')
    assert 'LOCK_SH' in capture and 'journalRecord' in capture and 'commit[@"commitID"]' in capture
    assert 'recover:' not in capture and 'writeToFile' not in capture and 'removeItem' not in capture
    assert capture.index('NSPropertyListImmutable') < capture.index('flock(_lockFD, LOCK_UN)')
    decoder = core.split('NSDictionary *PXReadRuntimeSourceDictionary(', 1)[1].split('@interface', 1)[0]
    assert 'PXReadRuntimeSourceDictionary' in read('common/PXRuntimeSourceStore.h')
    assert 'PXSourceReadPlist(path, &absent, NULL, NULL, &failure)' in decoder
    assert 'if (absent) return @{};' in decoder and 'isKindOfClass:NSDictionary.class' in decoder
    assert 'if (error) *error = failure ?: PXSourceError(@"Malformed source dictionary during capture"); return nil;' in decoder
    assert 'return value;' in decoder and 'Invalid source dictionary path' in decoder
    assert 'flock(' not in decoder and 'recover:' not in decoder and 'writeToFile:' not in decoder
    for case in ('capture decoder distinguishes valid dictionary from missing empty source',
                 'capture decoder rejects malformed source instead of silently treating it as missing',
                 'capture decoder rejects valid plist with non dictionary root',
                 'capture decoder failures preserve original commit marker and restored tuple'):
        assert case in fixture, case
    assert 'TestCaptureDictionaryDecoder(root);' in fixture
    assert 'transaction.staged' in core and '_activeTransaction.failure' in core
    regular = method(core, '- (BOOL)performWrite:(BOOL (^)(PXRuntimeSourceTransaction *, NSError **))body error:(NSError **)error')
    standalone = method(core, '- (BOOL)performStandaloneWrite:(BOOL (^)(PXRuntimeSourceTransaction *, NSError **))body error:(NSError **)error')
    assert 'allowNested:YES' in regular and 'allowNested:NO' in standalone
    internal = method(core, '- (BOOL)performWrite:(BOOL (^)(PXRuntimeSourceTransaction *, NSError **))body allowNested:(BOOL)allowNested error:(NSError **)error')
    assert internal.index('if (!allowNested)') < internal.index('BOOL success = body(_activeTransaction')
    assert internal.index('if (error) *error = nil;') < internal.index('geteuid() != _owner')
    for case in ('acknowledged marker survives post-commit and finally exceptions without rollback or error',
                 'failed post-commit housekeeping retains only a matching committed journal',
                 'subsequent owner cleans committed journal and writes after acknowledgement exception',
                 'candidate and earlier committed marker never acknowledge a throwing body',
                 'pre-marker recovery exception still fails closed and keeps uncommitted journal',
                 'failed marker rename never acknowledges completed source writes',
                 'marker failure recovery restores old tuple and releases source ownership'):
        assert case in fixture, case
    assert 'TestCommitAcknowledgement(root)' in fixture
    probe = fixture.split('NSThread *ownerThread = NSThread.currentThread;', 1)[1].split('NSTask *child =', 1)[0]
    assert 'dispatch_async(dispatch_get_global_queue' in probe and 'dispatch_sync(' not in probe
    assert 'offOwner = NSThread.currentThread != ownerThread' in probe
    assert 'dispatch_semaphore_signal(checked)' in probe and 'dispatch_semaphore_wait(checked, dispatch_time(' in probe
    assert 'return completed && offOwner && rejected && [tx requireBaseCommitIdentifier:current error:error]' in probe
    assert 'BOOL requireRejected = ![tx requireBaseCommitIdentifier:current error:&requireError]' in probe
    assert 'BOOL baseRejected = [tx baseCommitIdentifierWithError:&baseError] == nil' in probe
    assert 'BOOL candidateRejected = [tx prospectiveCommitIdentifierWithError:&candidateError] == nil' in probe
    assert 'source commit probe completes on a distinct thread' in fixture

    consumer_ack = read('tests/PXRuntimeDeviceGroupWriterTests.m')
    for case in ('verified toggle acknowledges both committed writes without spurious compensation after housekeeping exceptions',
                 'acknowledged compensation publishes restored tuple while retaining original forward failure'):
        assert case in consumer_ack, case
    assert 'TestTogglePostCommitAcknowledgement();' in consumer_ack
    assert 'security receipt and all mirrors survive acknowledged marker housekeeping exception' in read('tests/PXRuntimeSecurityWriterTests.m')
    assert 'TestPostCommitSecurityAcknowledgement();' in read('tests/PXRuntimeSecurityWriterTests.m')

    assert '_activeTransaction.failure = PXSourceError(@"Standalone source write' in internal

    assert 'self.thread != NSThread.currentThread' in core and '!self.active' in core
    assert '[PXValidatedProfileID(parts[0]) isEqualToString:parts[0]]' in paths and 'stringByResolvingSymlinksInPath' in paths
    assert 'owner:501 group:501' in paths and 'RuntimeSource' in paths
    assert 'PXProfileIndicatorPositionPath()' in paths
    path_impl = read('common/PXPaths.m')
    assert 'NSString *PXProfileIndicatorPositionPath(void)' in path_impl and '@"indicator_position.plist"' in path_impl
    ancillary = manifest['ancillaryArtifacts']
    assert len(ancillary) == 2 and ancillary[0]['writer'] == 'indicator-position' and ancillary[0]['status'] == 'enrolled'
    assert ancillary[1]['writer'] == 'profile-display-metadata' and ancillary[1]['status'] == 'partial'
    for name in ('@"Info.plist"', '@"identifiers.plist"', '@"scoped-apps.plist"'):
        assert name in paths
    assert 'parts.count == 3 && [parts[1] isEqual:@"appdata"] && [parts[2] isEqual:@"Info.plist"]' in paths
    assert 'PXCaptureRuntimeSources(' in runtime and '@"sourceContractCoverage"] = @"settings-scope-manager-artifacts-identifier-telephony-partial"' in runtime
    assert '[self saveSettingsWithError:NULL]' in method(manager, '- (void)saveSettings')
    assert '[self saveSettingsWithSourceCommitIdentifier:NULL forIdentifier:nil beforeImage:NULL error:error]' in method(manager, '- (BOOL)saveSettingsWithError:(NSError **)error')
    save = method(manager, '- (BOOL)saveSettingsWithSourceCommitIdentifier:(NSString **)identifier forIdentifier:(NSString *)type beforeImage:(NSDictionary **)beforeImage error:(NSError **)error')
    scope = method(manager, '- (BOOL)persistScopedApps:(NSDictionary *)apps adopt:(BOOL)adopt error:(NSError **)error')
    assert '[self persistScopedApps:self.scopedApps adopt:NO error:NULL]' in method(manager, '- (void)saveScopedApps')
    for body in (save, scope):
        assert 'PXPerformStandaloneRuntimeSourceWrite' in body and 'atPath:scopedAppsFile' in body
        assert 'PXPerformRuntimeSourceWrite(' not in body
        assert 'writeToFile:scopedAppsFile' not in body
        assert body.index('}, &sourceError)') < body.index('PXPostSettingsChangedNotification()')
        assert body.index('if (!success)') < body.index('removeAllObjects]')
    assert 'id liveSettings = self.settings;' in save and 'id liveScope = self.scopedApps;' in save
    assert save.count('self.settings') == 1 and save.count('self.scopedApps') == 1
    assert 'NSDictionary *settingsSnapshot = [liveSettings copy];' in save
    assert 'NSDictionary *normalizedFlags = PXSanitizedIdentifierSettings(settingsSnapshot);' in save
    assert 'saveDict[@"EnabledIdentifiers"] = normalizedFlags;' in save
    assert 'BOOL hasStorage = settingsSnapshot[@"StorageSystem"] != nil;' in save
    assert 'id normalizedStorage = normalizedFlags[@"StorageSystem"];' in save
    assert 'if (hasStorage && !normalizedStorage)' in save
    assert 'if (hasStorage) saveDict[@"StorageSystemEnabled"] = normalizedStorage;' in save
    assert ' boolValue]' not in save and 'PXDetachRuntimeGeneration(' not in save
    assert save.count('setDictionary:scopedAppsDict atPath:scopedAppsFile') == 1
    assert save.count('dictionaryAtPath:scopedAppsFile error:writeError]') == 2
    scope_validation = 'if (!stagedScope || !PXValidateManagerSettingsSources(nil, stagedScope, writeError)) return NO;'
    assert save.count(scope_validation) == 2
    assert save.index('PXCaptureToggleBeforeImage(') < save.index('setDictionary:scopedAppsDict') < save.index(scope_validation) < save.index('PXSanitizedIdentifierSettings(settingsSnapshot)')
    assert save.index('setDictionary:saveDict') < save.rindex(scope_validation) < save.index('prospectiveCommitIdentifierWithError:')
    assert save.index('if (!success)') < save.index('if (identifier) *identifier = candidate;') < save.index('PXPostSettingsChangedNotification()')
    assert save.index('if (!success)') < save.index('if (beforeImage) *beforeImage = capturedImage;')
    save_fixture = read('tests/PXRuntimeDeviceGroupWriterTests.m')
    assert 'TestFullSettingsSavePayload();' in save_fixture
    for case in ('full save rejects unloadable scope before scalar conversion without source receipt cache or publication effects',
                 'full save publishes outputs only after a readable prepared payload commits',
                 'full save uses one normalized storage value and frozen staged scope while preserving before images unrelated features and newer dirty memory',
                 'full settings save round trips through the production loader',
                 'normalizer exception or nested invalid scope aborts the full staged group without acknowledging partial work',
                 'unsupported storage scalar still fails full save instead of inventing an alias value',
                 'nil settings retains empty flag map and absent storage intent preserves existing alias',
                 'malformed settings root fails without publishing an empty replacement',
                 'nil scope keeps full save failure policy without materializing empty membership'):
        assert case in save_fixture, case
    assert scope.index('}, &sourceError)') < scope.index('setAttributes:fileAttributes')
    replacement = method(manager, '- (BOOL)replaceApplicationScopeWithBundleIDs:(NSArray<NSString *> *)bundleIDs')
    assert 'return [self persistScopedApps:replacement adopt:YES error:NULL];' in replacement
    assert 'self.scopedApps = replacement' not in replacement and 'return self.error == nil' not in replacement
    assert 'isEqualToDictionary:replacement]) return YES' not in replacement
    assert 'NSString *bundleID = [value copy];' in replacement
    assert '![bundleIDs isKindOfClass:NSArray.class]' in replacement and '![existing isKindOfClass:NSDictionary.class]' in replacement
    assert 'NSDictionary *liveScope = self.scopedApps;' in replacement
    assert 'normalized.count && liveScope && ![liveScope isKindOfClass:NSDictionary.class]' in replacement
    assert replacement.index('appInfo[@"enabled"] = @YES; appInfo[@"bundleID"] = bundleID; appInfo[@"originalBundleID"] = bundleID;') < replacement.index('PXDetachRuntimeGeneration(')
    assert replacement.index('PXDetachRuntimeGeneration(@{ @"ScopedApps": retained }, &failure)') < replacement.index('PXPerformStandaloneRuntimeSourceWrite(') < replacement.index('NSClassFromString(@"LSApplicationProxy")')
    assert 'PXValidateManagerSettingsSources(nil, frozen, &failure)' in replacement
    assert 'NSDictionary *basis = frozen[@"ScopedApps"];' in replacement
    assert '[basis[bundleID] mutableCopy]' in replacement
    admission = replacement.split('BOOL admitted = PXPerformStandaloneRuntimeSourceWrite(', 1)[1].split('}, &failure);', 1)[0]
    assert 'return [tx dictionaryAtPath:scopePath error:readError] != nil;' in admission
    assert 'PXValidateManagerSettingsSources' not in admission, 'replacement must retain its decodable canonical schema repair policy'
    assert 'setDictionary:' not in admission
    assert replacement.index('if (!admitted)') < replacement.index('@try') < replacement.index('NSClassFromString(@"LSApplicationProxy")')
    assert 'code:4006' in replacement
    assert replacement.count('NSClassFromString(@"LSApplicationProxy")') == 1
    assert 'if (!resolvedProxyClass) { proxyClass = NSClassFromString(@"LSApplicationProxy"); resolvedProxyClass = YES; }' in replacement
    for selector in ('applicationProxyForIdentifier:', 'localizedName', 'shortVersionString', 'bundleVersion'):
        assert f'respondsToSelector:@selector({selector})' in replacement
    for value in ('name', 'version', 'build'):
        assert f'[{value} isKindOfClass:NSString.class] ? [{value} copy]' in replacement
    for forbidden in ('valueForKey:', 'PXScopeOptionalKVCString(', 'PXPrepareScopeAdditionRecord(', 'proxy.bundleVersion', 'self.scopedApps[bundleID]'):
        assert forbidden not in replacement
    assert '@catch (NSException *exception)' in replacement and 'code:6048' in replacement
    assert replacement.index('@catch (NSException *exception)') < replacement.index('return [self persistScopedApps:replacement adopt:YES error:NULL];')
    assert 'BOOL memoryChanged = adopt && ![self.scopedApps isEqual:candidate];' in scope
    ui_scope = method(read('TLinkIOSViewController.m'), '- (BOOL)syncHookScopeToResetAppIDs:(NSArray<NSString *> *)bundleIDs waitingForDaemon:(BOOL)waitForDaemon')
    assert ui_scope.index('if (![self.manager replaceApplicationScopeWithBundleIDs:expandedBundles]) return NO;') < ui_scope.index('PXWriteSubstrateFilterPlists()')
    replacement_fixture = read('tests/PXRuntimeDeviceGroupWriterTests.m')
    assert 'TestReplacementPreparationAdmission();' in replacement_fixture
    for case in ('replacement optional class factory getters and metadata types preserve fallback values without KVC',
                 'retained replacement records need no private class or factory lookup',
                 'replacement nested admission poisons ignored outer staging before metadata lookup or live effects',
                 'late factory or getter exceptions fail replacement before source staging memory adoption and notification',
                 'replacement metadata callbacks run outside source gate with one lazy class lookup for all new IDs',
                 'replacement freezes retained nested metadata before callbacks even when a later requested live record is removed',
                 'replacement still repairs fields replaced by intent and ignores dropped malformed local members',
                 'invalid retained metadata rejects before private lookup without altering canonical source or live map',
                 'replacement admission keeps full replacement repair of a decodable malformed canonical schema',
                 'undecodable canonical replacement fails before private metadata while preserving source error code',
                 'non dictionary local replacement map rejects selected IDs before lookup',
                 'empty replacement retains clear policy and safely adopts after a malformed old local root'):
        assert case in replacement_fixture, case
    assert scope.index('PXDetachRuntimeGeneration(') < scope.index('PXPerformStandaloneRuntimeSourceWrite(')
    assert 'PXValidateManagerSettingsSources(nil, scopedAppsDict, &sourceError)' in scope
    assert 'if ([existing isEqual:scopedAppsDict]) return YES;' in scope
    assert scope.index('dictionaryAtPath:scopedAppsFile') < scope.index('if ([existing isEqual:scopedAppsDict])')
    source_body = scope.split('BOOL success = PXPerformStandaloneRuntimeSourceWrite(', 1)[1]
    assert source_body.index('if (adopt) {') < source_body.index('dictionaryAtPath:scopedAppsFile')
    assert scope.index('}, &sourceError)') < scope.index('if (!success)') < scope.index('if (adopt) self.scopedApps = candidate;') < scope.index('PXPostSettingsChangedNotification()')
    assert 'if (wrote || memoryChanged)' in scope and 'if (wrote) PXPostSettingsChangedNotification();' in scope
    assert 'if (wrote) {' in scope and 'candidate[bundleID] = [records[bundleID] mutableCopy];' in scope
    assert scope.rstrip().endswith('return YES;\n}')
    for case in ('failed scope replacement preserves prior memory source absence caches and notification',
                 'retry after failed scope replacement performs a real acknowledged source write',
                 'canonical scope no-op preserves marker caches and notification count',
                 'canonical scope no-op skips permission repair',
                 'scope replacement no-op rejects nested acknowledgement and poisons outer staging',
                 'matching memory cannot bypass replacement of a drifted canonical scope',
                 'matching canonical scope adopts fresh memory and clears stale caches without a write',
                 'scope replacement deep detaches metadata and adopts mutable records after source commit',
                 'scope replacement keeps source acknowledgement through post-marker housekeeping failure',
                 'scope success uses local acknowledgement despite shared error changed by publication',
                 'scope adopts before notification and never overwrites a publication successor',
                 'scope replacement freezes caller keys while preserving filtering deduplication and case',
                 'matching memory cannot acknowledge a malformed canonical scope',
                 'invalid scope requests or existing records fail before lookup or source writes',
                 'nil scope replacement retains explicit empty-scope policy'):
        assert case in read('tests/PXRuntimeDeviceGroupWriterTests.m'), case
    assert 'TestScopeReplacementAcknowledgement();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    refresh = method(manager, '- (BOOL)refreshScopedAppsMetadataWithError:(NSError **)error')
    assert '[self refreshScopedAppsMetadataWithError:NULL]' in method(manager, '- (void)refreshScopedAppsInfoIfNeeded')
    assert 'saveSettings' not in refresh and 'saveScopedApps' not in refresh and 'PXTLinkIOSSettingsPath' not in refresh
    assert refresh.count('PXPerformStandaloneRuntimeSourceWrite(') == 2
    assert refresh.index('}, &failure)') < refresh.index('NSClassFromString(@"LSApplicationProxy")') < refresh.rindex('success = PXPerformStandaloneRuntimeSourceWrite(')
    for selector in ('applicationProxyForIdentifier:', 'shortVersionString', 'bundleVersion'):
        assert f'respondsToSelector:@selector({selector})' in refresh
    assert 'for (NSString *bundleID in basis)' in refresh and 'for (NSString *bundleID in self.scopedApps)' not in refresh
    assert '[version copy] ?: @""' in refresh and '[build copy] ?: @""' in refresh
    assert 'if (!updates.count) return YES;' in refresh and 'if (!wrote) return YES;' in refresh
    assert 'if (!record) continue;' in refresh
    assert 'if (!alreadyMatches && !PXScopeVersionFieldsMatch(record, basis[bundleID])) continue;' in refresh
    assert 'NSMutableDictionary *changedScope = [scope mutableCopy]; changedScope[@"ScopedApps"] = merged;' in refresh
    assert 'setDictionary:changedScope atPath:scopePath' in refresh
    assert 'PXDetachRuntimeGeneration(@{ @"ScopedApps": self.scopedApps ?: @{} }, &failure)' in refresh
    assert 'memoryNeedsUpdate || !PXScopeVersionFieldsMatch(basis[bundleID], desired)' in refresh
    assert '!PXScopeVersionFieldsMatch(live, memoryBasis[bundleID])' in refresh
    assert refresh.rindex('if (!success)') < refresh.index('BOOL memoryChanged') < refresh.index('self.scopedApps[bundleID] = changed;') < refresh.index('PXPostSettingsChangedNotification()')
    assert 'if (wrote || memoryChanged)' in refresh and 'if (wrote) PXPostSettingsChangedNotification();' in refresh
    version_match = manager.split('static BOOL PXScopeVersionFieldsMatch(', 1)[1].split('static NSDictionary *PXSanitizedIdentifierSettings', 1)[0]
    assert 'isEqualToString:' not in version_match and '@"version"' in version_match and '@"build"' in version_match
    assert 'leftVersion == rightVersion || [leftVersion isEqual:rightVersion]' in version_match
    assert 'leftBuild == rightBuild || [leftBuild isEqual:rightBuild]' in version_match
    for case in ('metadata refresh writes only version build in one scope file and preserves flags unknown fields and unresolved apps',
                 'unchanged refresh wrapper performs one read admission without writes cache invalidation or notification',
                 'normalized nil proxy metadata does not trigger repeated writes',
                 'missing private class factory getters or malformed optional metadata leave records untouched',
                 'metadata source failure preserves memory bytes marker caches and notification before retry',
                 'metadata refresh retry persists and adopts after a failed write',
                 'private metadata callbacks run outside the source gate',
                 'metadata refresh never resurrects removed apps or overwrites newer version fields',
                 'metadata refresh merges current source while preserving newer enablement and names',
                 'metadata adoption preserves newer local version edits after provider callbacks',
                 'matching canonical metadata refreshes stale memory without source writes or notification',
                 'nested metadata refresh rejects before private lookup and poisons ignored outer staging',
                 'malformed metadata source fails before callbacks without replacing live scope',
                 'non string stored version is safely replaced by valid installed metadata'):
        assert case in read('tests/PXRuntimeDeviceGroupWriterTests.m'), case
    assert 'TestScopeMetadataRefresh();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    app_toggle_signature = '- (BOOL)setApplicationEnabledAndPersist:(BOOL)enabled forBundleID:(NSString *)bundleID error:(NSError **)error'
    app_toggle = method(manager, app_toggle_signature)
    assert app_toggle_signature + ';' in read('common/IdentifierManager.h')
    assert '[self setApplicationEnabledAndPersist:enabled forBundleID:bundleID error:NULL]' in method(manager, '- (void)setApplication:(NSString *)bundleID enabled:(BOOL)enabled')
    assert 'saveSettings' not in app_toggle and 'PXTLinkIOSSettingsPath' not in app_toggle and 'LSApplicationProxy' not in app_toggle
    assert app_toggle.count('PXPerformStandaloneRuntimeSourceWrite(') == 1
    assert 'self.scopedApps' not in app_toggle.split('if (!success)', 1)[0]
    assert app_toggle.index('bundleID = [bundleID copy];') < app_toggle.index('PXPerformStandaloneRuntimeSourceWrite(')
    assert 'PXValidateManagerSettingsSources(nil, scope, writeError)' in app_toggle
    assert 'if (!record)' in app_toggle and 'code:6043' in app_toggle and 'code:6042' in app_toggle
    assert '[state isKindOfClass:NSNumber.class]' in app_toggle and '[state isKindOfClass:NSString.class]' in app_toggle
    assert 'committedRecord = record;' in app_toggle and '[state boolValue] == enabled' in app_toggle
    assert 'changedRecord[@"enabled"] = @(enabled)' in app_toggle and 'changedApps[bundleID] = changedRecord' in app_toggle
    assert 'setDictionary:changedScope atPath:scopePath' in app_toggle
    assert app_toggle.index('}, &failure)') < app_toggle.index('if (!success)') < app_toggle.index('self.scopedApps[bundleID] = adopted;') < app_toggle.index('PXPostSettingsChangedNotification()')
    assert 'if (wrote || memoryChanged)' in app_toggle and 'if (wrote) PXPostSettingsChangedNotification();' in app_toggle
    assert 'adopted[@"enabled"] = committedRecord[@"enabled"]' in app_toggle and 'return self.error' not in app_toggle
    getter = method(manager, '- (NSDictionary *)getApplicationInfo:(NSString *)bundleID')
    assert 'if (![appInfo isKindOfClass:NSDictionary.class]) return nil;' in getter
    assert 'return PXScopeInfoRecordIsSafe(frozen) ? [frozen mutableCopy] : nil;' in getter
    assert 'if (bundleID && ![bundleID isKindOfClass:NSString.class]) return nil;' in getter
    assert getter.count('self.scopedApps') == 1 and 'NSDictionary *scopedApps = self.scopedApps;' in getter
    assert 'if (![scopedApps isKindOfClass:NSDictionary.class]) return bundleID ? nil : [NSMutableDictionary dictionary];' in getter
    single_info, bulk_info = getter.split('NSMutableDictionary *candidates =', 1)
    assert 'PXDetachRuntimeGeneration(appInfo, NULL)' in single_info and 'originalBundleID' not in single_info
    assert getter.count('PXDetachRuntimeGeneration(') == 2
    assert 'if (![key isKindOfClass:NSString.class] || ![record isKindOfClass:NSDictionary.class]) continue;' in bulk_info
    assert 'if (![NSPropertyListSerialization propertyList:record isValidForFormat:NSPropertyListBinaryFormat_v1_0]) continue;' in bulk_info
    assert bulk_info.index('candidates[key] = record;') < bulk_info.index('PXDetachRuntimeGeneration(candidates, NULL)') < bulk_info.index('for (NSString *key in detached)')
    assert bulk_info.index('if (!PXScopeInfoRecordIsSafe(appInfo)) continue;') < bulk_info.index('NSMutableDictionary *displayInfo = [appInfo mutableCopy];')
    assert 'if (originalBundleID) displayInfo[@"bundleID"] = originalBundleID;' in bulk_info and 'displayApps[key] = displayInfo;' in bulk_info
    info_helper = manager.split('static BOOL PXScopeInfoRecordIsSafe(NSDictionary *record) {', 1)[1].split('static BOOL PXValidateManagerSettingsSources', 1)[0]
    assert 'if (![record isKindOfClass:NSDictionary.class]) return NO;' in info_helper
    for field in ('enabled', 'installed', 'name', 'version', 'build', 'bundleID', 'originalBundleID', 'extensionPattern'):
        assert f'@"{field}"' in info_helper
    assert 'static NSString * const flags[]' in info_helper and 'static NSString * const strings[]' in info_helper
    assert 'value && ![value isKindOfClass:NSNumber.class] && ![value isKindOfClass:NSString.class]' in info_helper
    assert 'value && ![value isKindOfClass:NSString.class]' in info_helper
    for forbidden in (' boolValue]', 'lowercaseString', 'self.error =', 'self.scopedApps =', 'removeAllObjects', 'dictionaryWithContentsOfFile:',
                      'writeToFile:', 'PXRuntimeReadBool(', 'PXReadRuntimeSourceDictionary', 'PXCaptureRuntimeSources',
                      'loadScopedApps', 'loadSettings', 'NSUserDefaults', 'PXCaptureRuntimeSnapshot', 'PX_IDENTIFIER_RUNTIME_READ_OPERATION', 'PXPerformRuntimeSourceWrite',
                      'PXPerformStandaloneRuntimeSourceWrite', 'PXPostSettingsChangedNotification', 'NSClassFromString', 'dispatch_async', 'dispatch_sync'):
        assert forbidden not in getter and forbidden not in info_helper
    info_fixture = read('tests/PXRuntimeDeviceGroupWriterTests.m')
    assert 'TestScopeInfoExportOwnership();' in info_fixture
    assert 'static BOOL PXScopeInfoRecordIsSafe(NSDictionary *record)' in read('scripts/test_runtime_device_group_writers.py')
    for case in ('info exports preserve mutable map records raw flags unknown fields exact keys and single versus bulk display projection',
                 'single and bulk exports detach nested strings containers and data from later manager mutation',
                 'caller edits to exported maps records and replaced nested values never mutate manager or other exports',
                 'single info lookup rejects missing or non string IDs without treating them as bulk requests',
                 'malformed info records are skipped independently while valid disabled installed rows remain visible',
                 'unsafe known metadata scalar and string fields cannot escape through info export',
                 'non plist record and non string map key do not poison unrelated valid info rows',
                 'malformed info root returns absent single record and mutable empty bulk map',
                 'missing info root retains empty bulk policy',
                 'info export keeps local manager authority without introducing injected snapshot or disk reads',
                 'info export preserves source marker caches error notifications and provider counters'):
        assert case in info_fixture, case
    ui_toggle = method(read('TLinkIOSViewController.m'), '- (void)appSwitchChanged:(UISwitch *)sender')
    assert 'BOOL saved = [self.manager setApplicationEnabledAndPersist:sender.isOn forBundleID:bundleID error:&failure]' in ui_toggle
    assert ui_toggle.index('setApplicationEnabledAndPersist:') < ui_toggle.index('getApplicationInfo:bundleID') < ui_toggle.index('[sender setOn:currentEnabled animated:YES]')
    assert 'if (!saved && failure) [self showError:failure];' in ui_toggle and '!sender.isOn' not in ui_toggle
    assert 'PXAppScopeToggleUI.inc' in read('scripts/test_runtime_device_group_writers.py')
    for case in ('per-app toggle writes only target enabled while preserving other apps root metadata settings and dirty memory fields',
                 'matching canonical per-app toggle is a verified no-op without cache or topic effects',
                 'per-app canonical no-op repairs stale memory and cache without source write',
                 'failed per-app toggle preserves memory records source marker caches and notification',
                 'legacy void app toggle delegates to acknowledged scope-only persistence and retries safely',
                 'nested per-app no-op rejects acknowledgement and poisons ignored outer staging',
                 'per-app toggle never recreates an absent source from stale manager memory',
                 'missing app and invalid toggle ID fail without new membership or source mutation',
                 'missing enabled key is explicitly persisted for a false request',
                 'per-app toggle freezes mutable caller ID before source callbacks',
                 'per-app success uses local receipt and does not erase newer publication error',
                 'malformed canonical scope is never replaced by a per-app toggle',
                 'single-app info rejects malformed live records for safe UI restoration',
                 'app switch restores manager state and reports the local persistence failure',
                 'app switch successful retry reflects committed manager state',
                 'app switch reflects publication successor instead of reversing an obsolete intent',
                 'unknown app switch does not issue source work'):
        assert case in read('tests/PXRuntimeDeviceGroupWriterTests.m'), case
    assert 'TestPerApplicationScopeToggle();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    assert 'TestAppScopeToggleUI();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    removal_signature = '- (BOOL)removeApplicationFromScopeAndPersist:(NSString *)bundleID error:(NSError **)error'
    removal = method(manager, removal_signature)
    assert removal_signature + ';' in read('common/IdentifierManager.h')
    assert '[self removeApplicationFromScopeAndPersist:bundleID error:NULL]' in method(manager, '- (void)removeApplicationFromScope:(NSString *)bundleID')
    assert 'saveSettings' not in removal and 'PXTLinkIOSSettingsPath' not in removal and 'LSApplicationProxy' not in removal
    assert removal.count('PXPerformStandaloneRuntimeSourceWrite(') == 1
    assert removal.index('bundleID = [bundleID copy]') < removal.index('PXPerformStandaloneRuntimeSourceWrite(')
    assert 'self.scopedApps' not in removal.split('if (!success)', 1)[0]
    assert 'PXValidateManagerSettingsSources(nil, scope, writeError)' in removal and 'code:6044' in removal
    assert 'if (!apps[bundleID]) return YES;' in removal
    assert '[changedApps removeObjectForKey:bundleID]' in removal and 'setDictionary:changedScope atPath:scopePath' in removal
    assert removal.index('}, &failure)') < removal.index('if (!success)') < removal.index('[self.scopedApps removeObjectForKey:bundleID]') < removal.index('PXPostSettingsChangedNotification()')
    assert 'if (wrote || memoryChanged)' in removal and 'if (wrote) PXPostSettingsChangedNotification();' in removal
    assert 'return self.error' not in removal
    removal_ui_signature = '- (BOOL)persistScopedApplicationRemoval:(NSString *)bundleID manager:(IdentifierManager *)manager'
    ui_source = read('TLinkIOSViewController.m')
    removal_ui = method(ui_source, removal_ui_signature)
    assert '[manager removeApplicationFromScopeAndPersist:bundleID error:&failure]' in removal_ui
    assert 'if (failure) [self showError:failure];' in removal_ui and 'return NO;' in removal_ui
    assert 'lastError' not in removal_ui and 'self.manager' not in removal_ui
    assert 'if (![self persistScopedApplicationRemoval:bundleID manager:[IdentifierManager sharedManager]]) return;' in ui_source
    assert 'if (![self persistScopedApplicationRemoval:bundleID manager:self.manager]) return;' in ui_source
    assert ui_source.count('[self persistScopedApplicationRemoval:bundleID manager:') == 2
    assert 'removeApplicationFromScope:bundleID' not in ui_source
    assert 'PXAppScopeRemovalUI.inc' in read('scripts/test_runtime_device_group_writers.py')
    for case in ('per-app removal preserves settings other records root metadata and dirty memory in one scope write',
                 'canonical absence is a verified removal no-op without cache or topic effects',
                 'verified absence removes stale local membership without rewriting source',
                 'missing memory cannot hide a remaining canonical app',
                 'failed removal preserves live membership source marker caches and notification',
                 'legacy void removal retries through acknowledged canonical deletion',
                 'removal including absent no-op rejects nested acknowledgement and poisons outer staging',
                 'removal never materializes an absent canonical scope file',
                 'invalid removal IDs fail before memory or source mutation',
                 'scope removal retains exact case-sensitive key policy',
                 'malformed scope is preserved instead of deleting live memory',
                 'removal freezes caller ID through source callbacks',
                 'removal adopts acknowledged deletion despite post-marker housekeeping failure',
                 'removal receipt preserves publication successor membership and shared error',
                 'removal UI helper returns failure with local error and preserved membership',
                 'removal UI helper retries using supplied manager and local receipt'):
        assert case in read('tests/PXRuntimeDeviceGroupWriterTests.m'), case
    assert 'TestPerApplicationScopeRemoval();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    assert 'TestAppScopeRemovalUI();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    addition_signature = '- (BOOL)addApplicationToScopeAndPersist:(NSString *)bundleID error:(NSError **)error'
    single_addition = method(manager, addition_signature)
    assert addition_signature + ';' in read('common/IdentifierManager.h')
    assert '[self addApplicationsToScopeAndPersist:@[bundleID] error:error]' in single_addition
    assert 'isKindOfClass:NSString.class' in single_addition and 'code:3001' in single_addition
    assert '[self addApplicationToScopeAndPersist:bundleID error:NULL]' in method(manager, '- (void)addApplicationToScope:(NSString *)bundleID')
    batch_signature = '- (BOOL)addApplicationsToScopeAndPersist:(NSArray<NSString *> *)bundleIDs error:(NSError **)error'
    addition = method(manager, batch_signature)
    assert batch_signature + ';' in read('common/IdentifierManager.h')
    assert 'saveSettings' not in addition and 'PXTLinkIOSSettingsPath' not in addition
    assert addition.count('PXPerformStandaloneRuntimeSourceWrite(') == 2
    assert addition.count('PXValidateManagerSettingsSources(nil, scope,') == 2
    assert 'code:3001' in addition and 'code:3003' in addition and 'code:6045' in addition and 'code:6046' in addition
    assert 'NSString *bundleID = [value copy];' in addition and 'NSArray<NSString *> *requested = normalized.array;' in addition
    assert addition.index('normalized.array') < addition.index('PXPerformStandaloneRuntimeSourceWrite(')
    assert addition.index('}, &failure)') < addition.index('NSClassFromString(@"LSApplicationProxy")') < addition.index('createDirectoryAtPath:prefsPath') < addition.rindex('success = PXPerformStandaloneRuntimeSourceWrite(')
    assert 'if (!requested.count) return YES;' in addition
    assert addition.index('}, &failure)') < addition.index('if (!requested.count) return YES;')
    assert 'candidates[bundleID] = PXPrepareScopeAdditionRecord(bundleID, proxyClass)' in addition
    assert addition.index('@catch (NSException *exception)') < addition.index('createDirectoryAtPath:prefsPath')
    record_builder = manager.split('static NSDictionary *PXPrepareScopeAdditionRecord(', 1)[1].split('static NSDictionary *PXSanitizedIdentifierSettings', 1)[0]
    for selector in ('applicationProxyForIdentifier:', 'localizedName', 'shortVersionString', 'bundleVersion'):
        assert f'respondsToSelector:@selector({selector})' in record_builder
    assert 'PXScopeOptionalKVCString(proxy, @"bundleVersion") ?: PXScopeOptionalKVCString(proxy, @"CFBundleVersion")' in record_builder
    assert 'valueForKey:' not in record_builder and '@"Helper/Extension"' in record_builder and '@"Unknown"' in record_builder
    assert 'if (![apps[bundleID] isEqual:prepared[bundleID]])' in addition
    assert 'changedApps[bundleID] = prepared[bundleID]' in addition and addition.count('setDictionary:changedScope atPath:scopePath') == 1
    assert 'if (!wrote) return YES;' in addition
    assert addition.index('if (!wrote) return YES;') < addition.index('setDictionary:changedScope atPath:scopePath')
    assert 'self.scopedApps' not in addition[:addition.rindex('if (!success)')]
    assert addition.rindex('if (!success)') < addition.index('self.scopedApps[bundleID] = [prepared[bundleID] mutableCopy]') < addition.index('PXPostSettingsChangedNotification()')
    assert addition.count('PXPostSettingsChangedNotification()') == 1
    assert 'if (wrote || memoryChanged)' in addition and 'if (wrote) PXPostSettingsChangedNotification();' in addition
    assert 'return self.error' not in addition
    optional_kvc = manager.split('static NSString *PXScopeOptionalKVCString(', 1)[1].split('static NSDictionary *PXSanitizedIdentifierSettings', 1)[0]
    assert 'respondsToSelector:@selector(valueForKey:)' in optional_kvc and '@try' in optional_kvc and '@catch (NSException *exception)' in optional_kvc
    assert '[value isKindOfClass:NSString.class] ? [value copy] : nil' in optional_kvc
    addition_ui_signature = '- (BOOL)persistScopedApplicationAddition:(NSString *)bundleID manager:(IdentifierManager *)manager'
    addition_ui = method(ui_source, addition_ui_signature)
    assert '[manager addApplicationToScopeAndPersist:bundleID error:&failure]' in addition_ui
    assert 'if (failure) [self showError:failure];' in addition_ui and 'return NO;' in addition_ui
    assert 'lastError' not in addition_ui and 'self.manager' not in addition_ui
    assert ui_source.count('[self persistScopedApplicationAddition:bundleID manager:self.manager]') == 2
    main_ui = ui_source.split('@implementation TLinkIOSViewController', 1)[1]
    add_button = method(main_ui, '- (void)addAppButtonTapped:(UIButton *)sender')
    add_picker = method(main_ui, '- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath')
    ui_gate = 'if (![self persistScopedApplicationAddition:bundleID manager:self.manager]) return;'
    assert ui_gate in add_button and ui_gate in add_picker
    assert add_button.index(ui_gate) < add_button.index('self.bundleIDTextField.text = @""') < add_button.index('[self loadSettings]')
    assert add_picker.index(ui_gate) < add_picker.index('[self loadSettings]') < add_picker.index('dismissViewControllerAnimated:')
    assert 'PXAppScopeAdditionUI.inc' in read('scripts/test_runtime_device_group_writers.py')
    for case in ('add metadata lookup executes outside source gate',
                 'add rebuilds the legacy target record while preserving newer other members root metadata settings and dirty memory',
                 'matching canonical add is a no-write no-topic no-cache-change observation',
                 'canonical add no-op adopts missing local membership without a source rewrite',
                 'failed add preserves memory source bytes or absence marker caches and notifications',
                 'void add retries through acknowledged scope-only upsert',
                 'add to absent source does not resurrect other stale memory apps',
                 'add guards optional classes selectors KVC exceptions and malformed or nil metadata with compatible fallbacks',
                 'invalid or self add fails before lookup source or memory changes',
                 'nested add rejects before metadata callbacks and poisons ignored outer staging',
                 'malformed add source fails before metadata and preserves live scope',
                 'add freezes caller ID before private metadata callbacks',
                 'add local receipt preserves newer publication removal and shared error',
                 'addition UI helper reports local failure without adopting uncommitted metadata',
                 'addition UI helper retries without stale shared-error inference'):
        assert case in read('tests/PXRuntimeDeviceGroupWriterTests.m'), case
    assert 'TestPerApplicationScopeAddition();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    assert 'TestAppScopeAdditionUI();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    extension_ui = method(ui_source, '- (BOOL)persistScopedApplicationExtensions:(NSString *)bundleID manager:(IdentifierManager *)manager')
    assert 'NSString *requested = [bundleID copy]' in extension_ui and 'PXExpandedResetBundleIDs(@[requested])' in extension_ui
    assert 'if (!expanded.count)' in extension_ui
    assert '[manager addApplicationsToScopeAndPersist:expanded error:&failure]' in extension_ui
    assert extension_ui.index('addApplicationsToScopeAndPersist:') < extension_ui.index('if (!PXWriteSubstrateFilterPlists())')
    assert 'code:6047' in extension_ui and 'Scope was saved' in extension_ui
    assert 'if (failure) [self showError:failure];\n        return NO;' in extension_ui
    assert 'return NO;' in extension_ui.split('if (!PXWriteSubstrateFilterPlists()) {', 1)[1]
    assert extension_ui.rstrip().endswith('return YES;\n}')
    assert 'saveScopedApps' not in extension_ui and 'setApplication:' not in extension_ui and 'lastError' not in extension_ui
    for signature, instance in [('- (void)addApplicationWithExtensionsToScope:(NSString *)bundleID', '[IdentifierManager sharedManager]'),
                                 ('- (void)extensionButtonTapped:(UIButton *)sender', 'self.manager')]:
        action = method(main_ui, signature)
        guard = f'if (![self persistScopedApplicationExtensions:bundleID manager:{instance}]) return;'
        assert guard in action and action.index(guard) < action.index('alertControllerWithTitle:@"Success"')
        assert 'saveScopedApps' not in action and 'setApplication:' not in action and 'addApplicationToScope:' not in action
        assert 'PXWriteSubstrateFilterPlists()' not in action
    assert 'PXAppScopeExtensionsUI.inc' in read('scripts/test_runtime_device_group_writers.py')
    for case in ('batch freezes deduplicated case-sensitive IDs and commits all members once preserving current unrelated source',
                 'matching additive batch is a canonical no-write no-cache no-topic observation',
                 'empty additive batch validates standalone admission without metadata or writes',
                 'batch source fault preserves full old tuple or absence and all live memory without partial additions',
                 'batch retries all members after failed source commit',
                 'later metadata exception returns local failure before any batch source or memory publication',
                 'invalid batch member or self ID rejects the complete packet before admission and lookup',
                 'empty batch cannot acknowledge nested uncommitted staging and poisons outer transaction',
                 'batch acknowledgement preserves publication successor and never reapplies later members',
                 'extension source failure suppresses filter sync and success receipt without partial scope',
                 'extension filter failure reports committed scope as partial and never rolls back source',
                 'extension filter retry reruns sync after source no-op without duplicate writes or topics',
                 'empty extension expansion cannot report success or invoke source and filter writers',
                 'extension workflow freezes root identity before expansion and metadata callbacks'):
        assert case in read('tests/PXRuntimeDeviceGroupWriterTests.m'), case
    assert 'TestAtomicScopeAdditionBatch();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    assert 'TestExtensionScopeWorkflowUI();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')
    fixture_settings = read('tests/PXRuntimeDeviceGroupWriterTests.m')
    for case in ('standalone settings and scope saves commit once before one compatibility notification',
                 'nested settings helpers reject before permissions caches or notification and poison ignored outer staging',
                 'standalone settings source faults preserve bytes commit identity caches and notification count',
                 'settings helpers preserve corrupt source without cache or notification effects',
                 'settings corruption teardown restores shared files and commit identity'):
        assert case in fixture_settings, case
    assert 'TestStandaloneSettingsSaves(manager, Identity(@"a"))' in fixture_settings
    toggle = method(manager, '- (BOOL)setIdentifierEnabledAndPersist:(BOOL)enabled forType:(NSString *)type')
    apply_wrapper = method(manager, '- (BOOL)applyIdentifierEnabled:(BOOL)enabled forType:(NSString *)type error:(NSError **)error')
    apply = method(manager, '- (BOOL)applyIdentifierEnabled:(BOOL)enabled forType:(NSString *)type operation:(id)operation primaryCommitted:(BOOL *)primaryCommitted sourceCommitIdentifier:(NSString **)sourceCommitIdentifier beforeImage:(NSDictionary **)beforeImage error:(NSError **)error')
    assert 'BOOL writeSuccess = [self applyIdentifierEnabled:enabled forType:type operation:operation primaryCommitted:&primaryCommitted sourceCommitIdentifier:&sourceIdentifier beforeImage:&beforeImage error:&writeError]' in toggle
    assert 'if (writeSuccess && primarySuccess && secondarySuccess) return YES;' in toggle
    verification_sig = '- (NSDictionary *)captureIdentifierVerification:(NSString *)type enabled:(BOOL)enabled secondaryKey:(NSString *)secondaryKey error:(NSError **)error'
    verification = method(manager, verification_sig)
    assert manager.index(verification_sig + ' {') > manager.index('@implementation IdentifierManager')
    assert 'NSDictionary *verification = writeSuccess' in toggle
    assert '[self captureIdentifierVerification:type enabled:enabled secondaryKey:secondaryKey error:&verificationError]' in toggle
    assert 'dictionaryWithContentsOfFile:' not in toggle and 'PXReadSecuritySetting(' not in toggle
    assert verification.count('PXCaptureRuntimeSources(') == 1
    assert verification.index('PXCaptureRuntimeSources(') < verification.index('PXReadRuntimeSourceDictionary(PXTLinkIOSSettingsPath()')
    assert 'PXReadRuntimeSourceDictionary(PXSecuritySettingsPath(), readError)' in verification
    assert 'PXReadSecuritySetting' not in verification and 'NSUserDefaults' not in verification
    assert 'if (secondaryKey)' in verification and 'BOOL secondaryMatches = YES' in verification
    assert 'isKindOfClass:NSNumber.class' in verification and 'isKindOfClass:NSString.class' in verification
    assert 'if (flags && ![flags isKindOfClass:NSDictionary.class])' in verification
    for case in ('independent legacy reads can falsely accept a mixed primary and secondary pair',
                 'paired verification holds capture through both reads and cannot mix source versions',
                 'next verification observes the complete newer pair',
                 'matching verification accepts newer unrelated metadata without requiring the old receipt',
                 'verification never substitutes defaults for a missing canonical secondary key',
                 'primary-only verification does not read security source',
                 'missing secondary cannot verify a requested false value',
                 'missing primary cannot verify a requested false value',
                 'malformed verification container fails with a typed error',
                 'known forward failure skips final verification capture and preserves original error',
                 'failed coherent capture never acknowledges a write and still uses owned compensation'):
        assert case in read('tests/PXRuntimeDeviceGroupWriterTests.m'), case
    assert 'TestCoherentToggleVerification();' in read('tests/PXRuntimeDeviceGroupWriterTests.m')

    assert toggle.index('type = [type copy]') < toggle.index('[self applyIdentifierEnabled:')
    assert toggle.index('NSError *failure = writeError ?: verificationError ?:') < toggle.index('self.settings[type] = previousValue')
    assert toggle.index('[self rollbackIdentifier:') < toggle.index('self.error = failure')
    assert '[self applyIdentifierEnabled:enabled forType:type error:NULL]' in method(manager, '- (void)setIdentifierEnabled:(BOOL)enabled forType:(NSString *)type')
    assert '[self saveSettingsWithSourceCommitIdentifier:&primaryIdentifier forIdentifier:type beforeImage:&capturedImage error:&saveError]' in apply
    assert apply.index('return NO;', apply.index('if (!saved)')) < apply.index('PXWriteSecurityBool')
    assert apply_wrapper.index('type = [type copy]') < apply_wrapper.index('beginIdentifierToggleForType:')
    assert apply.index('validateIdentifierToggle:') < apply.index('self.settings[type] = @(enabled)')
    assert apply.index('[persistedState boolValue] != enabled') < apply.index('PXWriteSecurityBool')
    assert 'if (error) *error = self.error;' in apply and 'return NO;' in apply[apply.index('self.error = secondaryError'):]
    assert save.index('PXPostSettingsChangedNotification()') < save.index('return YES;')
    assert save.count('if (error) *error = self.error;') == 2
    for case in ('matching old primary value never acknowledges a failed forward write',
                 'primary forward failure restores memory without a compensating commit or notification',
                 'verified secondary toggles retain successful enable and disable behavior',
                 'matching old secondary value cannot hide forward failure and rollback retains original error',
                 'toggle success uses local receipt despite stale shared manager error',
                 'failed primary receipt stops secondary writes even when old enabled flag matches',
                 'nested toggle matching old primary rejects acknowledgement and poisons ignored outer staging',
                 'toggle receipt retains readback guard before secondary publication after notification reentry',
                 'toggle freezes mutable caller key before legacy provider callbacks without changing generation policy',
                 'legacy void setter skips existing generation and verified storage retains atomic alias',
                 'invalid toggle keys fail before settings source or notification work'):
        assert case in fixture_settings, case
    assert 'TestIdentifierToggleAcknowledgement();' in fixture_settings
    assert 'BOOL primaryCommitted = NO;' in toggle
    assert 'if (primaryCommitted) {\n            [self rollbackIdentifier:' in toggle
    assert '[self saveSettings]' not in toggle
    assert apply.index('if (primaryCommitted) *primaryCommitted = NO;') < apply.index('validateIdentifierToggle:')
    assert apply.index('if (primaryCommitted) *primaryCommitted = YES;') > apply.index('if (!saved)')
    assert apply.index('if (primaryCommitted) *primaryCommitted = YES;') < apply.index('[persistedState boolValue] != enabled')
    assert 'operation:operation primaryCommitted:NULL sourceCommitIdentifier:NULL beforeImage:NULL error:error' in apply_wrapper

    begin = method(manager, '- (id)beginIdentifierToggleForType:(NSString *)type')
    validate = method(manager, '- (BOOL)validateIdentifierToggle:(id)operation forType:(NSString *)type error:(NSError **)error')
    finish = method(manager, '- (void)finishIdentifierToggle:(id)operation forType:(NSString *)type')
    for body in (begin, validate, finish):
        assert '@synchronized (self)' in body
        for forbidden in ('PXPerform', 'PXPost', 'PXWriteSecurity', 'saveSettings', 'generateIDFA', 'dispatch_'):
            assert forbidden not in body
    assert 'self.identifierToggleOperations[type] = operation' in begin and '[NSObject new]' in begin
    assert 'self.identifierToggleOperations[type] == operation' in validate
    assert 'if (self.identifierToggleOperations[type] == operation)' in finish
    assert 'removeObjectForKey:type' in finish and 'code:6035' in validate
    cleanup = '@finally { [self finishIdentifierToggle:operation forType:type]; }'
    assert cleanup in toggle and cleanup in apply_wrapper
    assert toggle.index('validateIdentifierToggle:') < toggle.index('NSDictionary *verification')
    rollback = method(manager, '- (void)rollbackIdentifier:(NSString *)type previous:(BOOL)previous beforeImage:(NSDictionary *)beforeImage secondaryKey:(NSString *)secondaryKey notificationName:(CFStringRef)notificationName operation:(id)operation sourceCommitIdentifier:(NSString *)identifier')
    assert 'PXPublishSecurityValueForSourceCommit(secondaryKey,' in rollback
    assert 'if (secondaryKey && notificationName && [self validateIdentifierToggle:' in rollback
    assert 'if ([self validateIdentifierToggle:operation forType:type error:NULL]) self.error = failure;' in toggle
    assert apply.count('validateIdentifierToggle:operation') >= 8
    assert 'if (![self validateIdentifierToggle:operation forType:type error:error]) return NO;\n    NSError *saveError = nil;' in apply
    assert apply.index('validateIdentifierToggle:', apply.index('saveSettingsWithError:')) < apply.index('[persistedState boolValue] != enabled')
    assert apply.index('validateIdentifierToggle:', apply.index('BOOL secondaryCommitted =')) < apply.index('CFNotificationCenterPostNotification')
    assert 'return [self validateIdentifierToggle:operation forType:type error:error];' in apply
    for case in ('newer same identifier notification call survives older forward path rollback caches and shared error',
                 'matching ABA values never restore superseded toggle ownership or permit stale secondary publication',
                 'different identifier reentry preserves both successful operations',
                 'provider reentry supersedes older toggle before its settings commit',
                 'secondary return reentry suppresses older failure rollback or obsolete success notification',
                 'successor during rollback keeps newer sources caches error and skips remaining stale effects',
                 'secondary notification successor prevents older verification rollback',
                 'throwing provider releases toggle token without changing legacy exception policy',
                 'throwing void setter observer releases toggle token and preserves later operations',
                 'stale toggle cleanup cannot revoke newer owner token',
                 'toggle token registry removes completed keys',
                 'bare toggle token never retains its manager owner'):
        assert case in fixture_settings, case
    assert 'TestIdentifierToggleReentry();' in fixture_settings
    for case in ('failed primary uses one source attempt without compensation security cache or notification effects',
                 'failed primary preserves exact missing sources instead of creating rollback settings or scope',
                 'uncommitted primary failure never overwrites a later manager or direct writer commit',
                 'primary acknowledgement survives a later secondary failure independently of whole apply result',
                 'primary acknowledgement resets before rejected owner admission'):
        assert case in fixture_settings, case
    assert 'TestToggleFailedPrimaryOwnership();' in fixture_settings
    assert 'if (!identifier || ![tx requireBaseCommitIdentifier:identifier error:error]) return NO;' in rollback
    assert rollback.index('requireBaseCommitIdentifier:') < rollback.index('setDictionary:updated atPath:')
    assert 'PXGlobalScopePath' not in rollback and '[self saveSettings]' not in rollback
    assert 'PXRestoreToggleBeforeImage(updatedFlags, type, beforeImage[@"primary"], error)' in rollback
    assert 'PXRestoreToggleBeforeImage(updatedSecurity, secondaryKey, beforeImage[@"secondary"], error)' in rollback
    assert 'PXRestoreToggleBeforeImage(updated, @"StorageSystemEnabled", beforeImage[@"storage"], error)' in rollback
    assert rollback.index('}, &failure)') < rollback.index('removeAllObjects]') < rollback.index('PXPostSettingsChangedNotification()')
    assert rollback.index('PXPostSettingsChangedNotification()') < rollback.index('PXPublishSecurityValueForSourceCommit')
    assert 'self.settings[type] = observed ?: @(previous)' in rollback
    assert 'PXWriteSecurityBoolWithRollbackAuthority(secondaryKey, enabled, primaryIdentifier' in apply
    assert 'if (secondaryCommitted && sourceCommitIdentifier) *sourceCommitIdentifier = secondaryIdentifier' in apply
    assert save.index('prospectiveCommitIdentifierWithError:') < save.index('}, &sourceError)')
    assert save.index('if (identifier) *identifier = candidate') < save.index('PXPostSettingsChangedNotification()')
    assert 'candidateCommitIdentifier = NSUUID.UUID.UUIDString' in core
    assert 'NSString *identifier = [transaction prospectiveCommitIdentifierWithError:error]' in core
    assert 'baseCommitIdentifier:baseCommit[@"commitID"] ?: @""' in core
    assert core.index('[self recover:error]', core.index('allowNested:(BOOL)')) < core.index('NSDictionary *baseCommit =')


    for case in ('conditional rollback preserves foreign primary ABA and malformed-field successors without stale effects',
                 'secondary rollback authority preserves foreign successor after legacy forward notification',
                 'conditional rollback physical fault restores complete forward tuple marker caches and notifications',
                 'rollback notification successor suppresses obsolete security mirror and topic',
                 'conditional rollback keeps storage alias atomic and never rewrites scope'):
        assert case in fixture_settings, case
    assert 'TestConditionalToggleRollback();' in fixture_settings
    assert 'beforeImage:&beforeImage error:&writeError' in toggle
    assert 'PXCaptureToggleBeforeImage(transaction, existing, type, writeError)' in save
    assert save.index('PXCaptureToggleBeforeImage(') < save.index('setDictionary:saveDict')
    assert save.index('if (beforeImage) *beforeImage = capturedImage;') < save.index('PXPostSettingsChangedNotification()')
    assert 'updatedImage[@"secondaryWritten"] = @YES' in apply
    assert 'beforeImage[@"secondary"][@"present"]' in rollback and 'beforeImage[@"secondaryWritten"]' in rollback
    assert '[beforeImage[@"secondary"][@"present"] boolValue] || [beforeImage[@"secondaryWritten"] boolValue]' in rollback
    assert '![beforeImage[@"secondaryFilePresent"] boolValue] && !updatedSecurity.count' in rollback
    assert 'removeDictionaryAtPath:PXSecuritySettingsPath()' in rollback
    assert 'if (observedMissing) [self.settings removeObjectForKey:type]' in rollback
    assert 'updatedFlags[type] = @(previous)' not in rollback and 'updatedSecurity[secondaryKey] = @(previous)' not in rollback
    capture_image = method(manager, 'static NSDictionary *PXCaptureToggleBeforeImage(PXRuntimeSourceTransaction *tx, NSDictionary *settings, NSString *type, NSError **error)').split('\nstatic BOOL PXRestoreToggleBeforeImage', 1)[0]
    restore_image = method(manager, 'static BOOL PXRestoreToggleBeforeImage(NSMutableDictionary *target, NSString *key, NSDictionary *field, NSError **error)').split('\nstatic NSDictionary *PXSanitizedIdentifierSettings', 1)[0]
    assert 'flags[type] ?: NSNull.null' in capture_image and 'exists:&filePresent' in capture_image
    assert 'image[name] = @{ @"present": @(present), @"value": present ? value : @NO }' in capture_image
    assert 'isKindOfClass:NSNumber.class' in capture_image and 'isKindOfClass:NSString.class' in capture_image
    assert 'else [target removeObjectForKey:key]' in restore_image and 'target[key] = field[@"value"]' in restore_image
    for case in ('compensation restores source scalar types and absence independently of stale memory or divergent secondary',
                 'successful secondary followed by failed readback restores source file presence and removes introduced key and mirror',
                 'storage compensation restores independent alias value type and presence without forcing equality',
                 'malformed canonical before-image rejects before primary staging or publication',
                 'before-image captures source after providers at primary admission',
                 'missing before-image fails closed without using stale memory fallback for source writes'):
        assert case in fixture_settings, case
    assert 'TestToggleAuthoritativeBeforeImages();' in fixture_settings

    for case in ('staged source receipt is exactly the committed marker including legacy admission',
                 'no-op candidate never becomes a committed source receipt',
                 'ignored stale source precondition poisons staged writes despite matching ABA values',
                 'cross-process source commit invalidates stale precondition without writes',
                 'source commit helpers reject wrong thread without poisoning owner',
                 'failed candidate preserves old marker and exact source tuple'):
        assert case in fixture, case
    security = read('common/PXSecuritySettingsStore.m')
    conditional = method(security, 'BOOL PXWriteSecurityBoolWithRollbackAuthority(NSString *key, BOOL value, NSString *expectedIdentifier,\n                                       NSString **rollbackIdentifier, NSError **error)')
    assert conditional.index('baseCommitIdentifierWithError:') < conditional.index('setDictionary:settings')
    assert 'BOOL ownsChain = [base isEqual:expectedIdentifier]' in conditional
    assert 'return !ownsChain || candidate != nil' in conditional
    assert conditional.index('if (rollbackIdentifier) *rollbackIdentifier = candidate') < conditional.index('PXMirrorSecurityUpdates')
    assert 'PXPublishSecurityValueForSourceCommit(key, @(value), YES, identifier)' in method(security, 'BOOL PXPublishSecurityBoolForSourceCommit(NSString *key, BOOL value, NSString *identifier)')
    publisher = method(security, 'BOOL PXPublishSecurityValueForSourceCommit(NSString *key, id value, BOOL updateMirrors, NSString *identifier)')
    assert publisher.index('PXPerformStandaloneRuntimeSourceWrite(current, NULL)') < publisher.index('PXMirrorSecurityUpdates')
    assert publisher.index('PXMirrorSecurityUpdates') < publisher.rindex('PXPerformStandaloneRuntimeSourceWrite(current, NULL)')
    assert 'if (updateMirrors)' in publisher and '[defaults removeObjectForKey:key]' in publisher
    raw_fixture = read('tests/PXRuntimeSecurityWriterTests.m')
    for case in ('absence without forward mirror preserves legacy fallback and source tuple',
                 'committed absence removes all compatibility mirrors without source writes',
                 'raw scalar publication preserves string representation',
                 'removal publisher rechecks marker after mirror reentry'):
        assert case in raw_fixture, case
    assert 'TestRawSecurityPublication();' in raw_fixture

    assert '[transaction dictionaryAtPath:prefsFile error:writeError]' in save
    assert 'setDictionary:saveDict atPath:prefsFile' in save and 'writeToFile:prefsFile' not in save
    load = method(manager, '- (void)loadSettings')
    assert load.index('PXPerformStandaloneRuntimeSourceWrite') < load.index('PXCaptureIdentifierSettingsSources(')
    assert 'PXPerformRuntimeSourceWrite(' not in load
    assert 'if (PXIdentifierManagerIsManagerProcess() && !PXPerformStandaloneRuntimeSourceWrite(' in load
    injected_load_guard = '#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)\n    if (!PXIdentifierManagerIsManagerProcess()) return;'
    assert injected_load_guard in load and load.index(injected_load_guard) < load.index('PXPerformStandaloneRuntimeSourceWrite(')
    assert 'managerSources[@"settings"]' in load and 'managerSources[@"scope"]' in load
    assert 'PXCaptureRuntimeSources' in load
    packet = load.split('managerSources = PXCaptureRuntimeSources(', 1)[1].split('}, &sourceError)', 1)[0]
    assert 'dictionaryWithContentsOfFile:' not in packet
    assert 'return PXCaptureIdentifierSettingsSources(prefsFile, legacyPrefsFile, scopedAppsFile, error);' in packet
    reader = method(manager, 'static NSDictionary *PXCaptureIdentifierSettingsSources(NSString *canonicalPath, NSString *legacyPath, NSString *scopePath, NSError **error)')
    assert 'PXReadRuntimeSourceDictionary(selected, error)' in reader and 'PXReadRuntimeSourceDictionary(scope, error)' in reader
    assert 'PXValidateManagerSettingsSources(settings, scopedApps, error)' in reader
    assert 'code != ENOENT' in reader and 'legacyFallback && (lstat(canonical.fileSystemRepresentation, &after)' in reader
    assert 'fileExistsAtPath:' not in load and 'dictionaryWithContentsOfFile:' not in load
    assert 'if (!managerSources) { self.error = sourceError; return; }' in load
    validation = 'if (!managerSources) { self.error = sourceError; return; }'
    assert validation in load
    assert load.index(validation) < load.index('self.settings = newSettings;') < load.index('self.scopedApps = newScope;')
    assert load.count('self.settings =') == 1 and load.count('self.scopedApps =') == 1
    assert 'for (NSString *bundleID in apps) newScope[bundleID] = [apps[bundleID] mutableCopy];' in load
    assert load.index(validation) < load.index('BOOL scopeChanged = ![self.scopedApps isEqual:newScope];') < load.index('self.settings = newSettings;')
    assert load.index('self.scopedApps = newScope;') < load.index('if (scopeChanged) { [self.spoofCache removeAllObjects]; [_appEnabledCache removeAllObjects]; }')
    assert load.count('removeAllObjects') == 2
    assert 'PXPostSettingsChangedNotification' not in load and 'setDictionary:' not in load and 'writeToFile:' not in load
    validator = manager.split('static BOOL PXValidateManagerSettingsSources(', 1)[1].split('static NSDictionary *PXSanitizedIdentifierSettings', 1)[0]
    for field in ('SettingsInitialized', 'EnabledIdentifiers', 'ScopedApps', 'enabled'):
        assert f'@"{field}"' in validator
    assert 'code:6039' in validator and 'isKindOfClass:NSNumber.class' in validator and 'isKindOfClass:NSString.class' in validator
    assert '![app isKindOfClass:NSDictionary.class]' in validator and '![apps isKindOfClass:NSDictionary.class]' in validator
    assert 'writeToFile' not in validator and 'NSUserDefaults' not in validator
    for case in ('valid manager load preserves scalar compatibility aliases and source bytes without notification',
                 'loaded scope records are independently mutable without modifying source data',
                 'malformed load packet preserves both live dictionaries and source bytes',
                 'null initialization scalar is rejected before boolValue',
                 'malformed manager plist is never converted to an empty successful load',
                 'manager legacy fallback loads without canonical repair or marker writes',
                 'missing optional load fields preserve legacy defaults policy',
                 'absent manager sources retain defaults without materializing files',
                 'RootHide injected load still exits before source access'):
        assert case in fixture_settings, case
    assert 'TestManagerSettingsLoading();' in fixture_settings
    assert 'TestFullSettingsLoadCacheAdmission();' in fixture_settings
    for case in ('full settings load invalidates both stale decisions only after changed scope adoption',
                 'matching full load preserves decision caches marker notifications and legacy shared error policy',
                 'settings only reload leaves scope decision caches intact',
                 'full loader revokes warmed positive decisions without waiting for cache expiry',
                 'full loader decision cache recovery works in both scope directions',
                 'full loader conservatively invalidates on scope metadata changes without a source write',
                 'failed full load validation preserves exact memory and both decision caches',
                 'failed full capture never invalidates prior decisions or adopts partial state',
                 'full loader standalone recovery poisons ignored parent staging before source capture or cache effects',
                 'RootHide injected full load keeps early source and cache no op',
                 'rootful legacy full load invalidates adopted scope caches without source owner recovery or capture',
                 'full load missing sources clears stale scope decisions without materializing defaults'):
        assert case in fixture_settings, case
    group_recipe = read('scripts/test_runtime_device_group_writers.py')
    assert "SIGNATURES += ['- (void)loadSettings'," in group_recipe
    assert 'static BOOL PXValidateManagerSettingsSources(NSDictionary *settings, NSDictionary *scope, NSError **error)' in group_recipe
    reload_signature = '- (BOOL)reloadScopedAppsWithError:(NSError **)error'
    reload_scope = method(manager, reload_signature).split('\n#pragma mark', 1)[0]
    assert '[self reloadScopedAppsWithError:NULL]' in method(manager, '- (void)loadScopedApps')
    assert "'- (void)loadScopedApps'," in group_recipe and repr(reload_signature) in group_recipe
    assert reload_scope.index('if (error) *error = nil;') < reload_scope.index('BOOL managerProcess')
    injected_guard = '#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)\n    if (!managerProcess) return YES;'
    assert injected_guard in reload_scope
    assert reload_scope.index(injected_guard) < reload_scope.index('PXPerformStandaloneRuntimeSourceWrite(') < reload_scope.index('PXCaptureRuntimeSources(')
    assert 'if (managerProcess && !PXPerformStandaloneRuntimeSourceWrite(' in reload_scope
    assert 'PXPerformRuntimeSourceWrite(' not in reload_scope
    owner_reload, legacy_reload = reload_scope.split('    } else {', 1)
    assert 'if (managerProcess) {' in owner_reload
    assert 'NSDictionary *record = PXReadRuntimeSourceDictionary(scopePath, readError);' in owner_reload
    assert 'if (!record || !PXValidateManagerSettingsSources(nil, record, readError)) return nil;' in owner_reload
    assert 'if (!captured) { self.error = failure; if (error) *error = failure; return NO; }' in owner_reload
    assert 'scope = captured[@"scope"];' in owner_reload
    assert 'scope = PXReadRuntimeSourceDictionary(scopePath, &failure);' in legacy_reload
    assert 'if (!scope || !PXValidateManagerSettingsSources(nil, scope, &failure)) {' in legacy_reload
    assert 'self.error = failure; if (error) *error = failure; return NO;' in legacy_reload
    for forbidden in ('PXPerformStandaloneRuntimeSourceWrite', 'PXCaptureRuntimeSources'):
        assert forbidden not in legacy_reload, 'legacy rootful injected reader must not acquire owner recovery/capture'
    for forbidden in ('dictionaryWithContentsOfFile:', 'fileExistsAtPath:', 'allKeys', 'saveSettings',
                      'saveScopedApps', 'setDictionary:', 'writeToFile:', 'PXPostSettingsChangedNotification'):
        assert forbidden not in reload_scope
    adopt = 'self.scopedApps = candidate;'
    copies = 'for (NSString *bundleID in records) candidate[bundleID] = [records[bundleID] mutableCopy];'
    assert reload_scope.index('PXValidateManagerSettingsSources(nil, scope, &failure)') < reload_scope.index('NSDictionary *records') < reload_scope.index(copies)
    assert reload_scope.index(copies) < reload_scope.index('BOOL changed = ![self.scopedApps isEqual:candidate];') < reload_scope.index(adopt)
    assert reload_scope.count('self.scopedApps =') == 1
    assert reload_scope.index(adopt) < reload_scope.index('if (changed) { [self.spoofCache removeAllObjects]; [_appEnabledCache removeAllObjects]; }')
    assert reload_scope.count('removeAllObjects') == 2
    for case in ('changed scope reload adopts typed mutable records and invalidates both decision caches without source writes or topics',
                 'matching scope reload wrapper preserves caches marker and notification count',
                 'reloaded app records are independently mutable without changing source values',
                 'malformed scope structures preserve exact live map records caches and source tuple',
                 'malformed or non-dictionary plist never becomes a successful empty reload',
                 'scope reload malformed teardown preserves original marker and tuple',
                 'failed scope capture retains memory and caches',
                 'nested manager reload rejects before decoding and poisons ignored outer staging',
                 'manager scope decoder runs under source capture and rejects interleaved writer',
                 'missing scope retains legacy empty policy without materializing source file',
                 'matching missing scope reload does not repeatedly invalidate caches or notify',
                 'RootHide injected scope reload still exits before decoder recovery capture or cache work',
                 'rootful legacy reader uses bounded decode without source owner recovery or capture',
                 'rootful legacy malformed file preserves memory and caches without escalating to owner APIs'):
        assert case in fixture_settings, case
    assert 'TestExplicitScopeReload();' in fixture_settings
    enabled_reader = method(manager, '- (BOOL)isApplicationEnabled:(NSString *)bundleID')
    invalid_id = 'if (![bundleID isKindOfClass:NSString.class] || !bundleID.length) return NO;'
    assert enabled_reader.index(invalid_id) < enabled_reader.index('PX_IDENTIFIER_RUNTIME_READ_OPERATION;')
    assert enabled_reader.index('#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)') < enabled_reader.index('PXCaptureRuntimeSnapshot()') < enabled_reader.index('id cachedValue = _appEnabledCache[bundleID];')
    assert 'static NSMutableDictionary *_appEnabledCache' not in manager
    assert 'static ' not in enabled_reader and 'dispatch_once' not in enabled_reader
    state = manager.split('// Per-instance app-enabled reader state.', 1)[1].split('- (BOOL)refreshCanonicalCellularIdentityForCurrentProfile;', 1)[0]
    for declaration in ('@property (nonatomic, strong) NSMutableDictionary *appEnabledCache;',
                        '@property (nonatomic) NSTimeInterval appEnabledLastReloadTime;',
                        '@property (nonatomic, copy) NSString *appEnabledLastLoggedBundleID;',
                        '@property (nonatomic) NSTimeInterval appEnabledLastLogTime;'):
        assert declaration in state
    assert '_appEnabledCache = [NSMutableDictionary dictionary];' in method(manager, '- (instancetype)init')
    assert enabled_reader.count('_appEnabledCache =') == 0
    assert 'PXScopeDecisionAgeIsFresh(now - timestamp)' in enabled_reader
    assert 'if (PXScopeReloadIsDue(now, _appEnabledLastReloadTime))' in enabled_reader
    assert 'isfinite(age) && age >= 0.0 && age < 30.0' in method(manager, 'static BOOL PXScopeDecisionAgeIsFresh(NSTimeInterval age)')
    assert 'isfinite(now) && (!isfinite(previous) || now < previous || now - previous > 60.0)' in method(manager, 'static BOOL PXScopeReloadIsDue(NSTimeInterval now, NSTimeInterval previous)')
    assert enabled_reader.index('[self loadScopedApps];') < enabled_reader.index('_appEnabledLastReloadTime = now;')
    assert '[_appEnabledLastLoggedBundleID isEqualToString:bundleID]' in enabled_reader and 'now - _appEnabledLastLogTime > 30.0' in enabled_reader
    assert '_appEnabledLastLoggedBundleID = [bundleID copy];' in enabled_reader and '_appEnabledLastLogTime = now;' in enabled_reader
    for token in ('[bundleID isEqualToString:@"com.hydra.tlinkios"]', '[key lowercaseString]', '[bundleID lowercaseString]'):
        assert token in enabled_reader
    for artifact in ('PXAppEnabledState.inc', 'PXIdentifierManagerInit.inc'):
        assert artifact in group_recipe and artifact in fixture_settings
    assert "'- (BOOL)isApplicationEnabled:(NSString *)bundleID'," in group_recipe
    assert "'common/PXRuntimeSnapshotReader.m'," in group_recipe, 'enabled reader/snapshot fixture must link real bool helper and snapshot'
    assert 'TestApplicationEnabledCacheOwnership();' in fixture_settings
    for case in ('exact manager constructor owns separate initialized reader state',
                 'enabled cache lifetime follows its manager without static retention',
                 'same bundle ID keeps independent cached decisions for different manager scope views',
                 'invalid enabled-reader IDs fail before cache logging reload or snapshot work',
                 'fresh enabled cache retains existing thirty second policy',
                 'expired enabled cache rechecks its own scope without borrowing sibling values',
                 'enabled reader retains case insensitive fallback and string scalar policy',
                 'each manager gets its own first miss reload instead of sharing another instance throttle',
                 'different negative keys retain the sixty second reload throttle within each manager',
                 'failed manager reload still consumes only its own existing reload interval',
                 'one manager reload failure cannot suppress another manager first reload',
                 'scope writer invalidates its owner cache without reinterpreting another manager local view',
                 'explicit sibling reload adopts canonical change and invalidates its own stale decision',
                 'RootHide injected enabled reader keeps snapshot authority before owner cache throttle and file paths',
                 'RootHide invalid IDs do not capture snapshots or mutate instance state'):
        assert case in fixture_settings, case
    spoof = method(manager, '- (BOOL)shouldSpoofForBundle:(NSString *)bundleID')
    extension = method(manager, '- (BOOL)isExtensionEnabled:(NSString *)bundleID')
    matcher = method(manager, '- (BOOL)isBundleIDMatch:(NSString *)targetBundleID withPattern:(NSString *)patternBundleID')
    for body in (spoof, extension):
        assert body.index(invalid_id) < body.index('PX_IDENTIFIER_RUNTIME_READ_OPERATION;')
        assert 'PXCaptureRuntimeSnapshot()' in body
    assert spoof.index('PXCaptureRuntimeSnapshot()') < spoof.index('id cachedValue = self.spoofCache[bundleID];')
    assert 'stringByAppendingString:' not in spoof and '@"_timestamp"' not in spoof
    assert 'NSDictionary *cached = [cachedValue isKindOfClass:NSDictionary.class] ? cachedValue : nil;' in spoof
    assert '[cachedDecision isKindOfClass:NSNumber.class] || [cachedDecision isKindOfClass:NSString.class]' in spoof
    assert '[cachedAt isKindOfClass:NSDate.class]' in spoof and 'PXScopeDecisionAgeIsFresh([[NSDate date] timeIntervalSinceDate:cachedAt])' in spoof
    assert 'return PXRuntimeReadBool(cachedDecision);' in spoof
    assert 'self.spoofCache[bundleID] = @{ @"enabled": @(isInScope), @"timestamp": [NSDate date] };' in spoof
    assert spoof.count('self.spoofCache[bundleID] =') == 1
    assert 'NSDictionary *scopedApps = self.scopedApps;' in spoof
    assert 'if (![scopedApps isKindOfClass:NSDictionary.class]) scopedApps = @{};' in spoof
    assert 'BOOL isInScope = entry != nil;' in spoof and 'isInScope = PXScopeRecordEnabled(entry);' in spoof
    assert 'if (!isInScope)' in spoof and '[self isExtensionEnabled:bundleID]' in spoof
    helper = manager.split('static BOOL PXScopeRecordEnabled(id record) {', 1)[1].split('static BOOL PXValidateManagerSettingsSources', 1)[0]
    assert 'return [record isKindOfClass:NSDictionary.class] && PXRuntimeReadBool(record[@"enabled"]);' in helper
    assert 'static BOOL PXScopeRecordEnabled(id record)' in group_recipe
    assert enabled_reader.count('PXScopeRecordEnabled(') == 3 and ' boolValue]' not in enabled_reader
    assert enabled_reader.count('scopedApps = self.scopedApps;') == 2
    assert enabled_reader.count('if (![scopedApps isKindOfClass:NSDictionary.class]) scopedApps = @{};') == 2
    assert '[key isKindOfClass:NSString.class] && [[key lowercaseString]' in enabled_reader
    assert 'NSDictionary *cachedResult = [cachedValue isKindOfClass:NSDictionary.class] ? cachedValue : nil;' in enabled_reader
    assert '[cachedTime isKindOfClass:NSNumber.class] || [cachedTime isKindOfClass:NSString.class]' in enabled_reader
    assert '[cachedDecision isKindOfClass:NSNumber.class] || [cachedDecision isKindOfClass:NSString.class]' in enabled_reader
    assert 'if (![scopedApps isKindOfClass:NSDictionary.class]) return NO;' in extension
    assert '[bundleID hasPrefix:@"com.apple."]' in extension and '[bundleID isEqualToString:@"com.hydra.tlinkios"]' in extension
    assert 'return PXRuntimeReadBool(appInfo[@"enabled"]);' in extension
    assert 'if (![targetBundleID isKindOfClass:NSString.class] || ![patternBundleID isKindOfClass:NSString.class]) return NO;' in matcher
    assert r'stringByReplacingOccurrencesOfString:@"." withString:@"\\."' in matcher
    assert r'stringByReplacingOccurrencesOfString:@"\\.*" withString:@".*"' in matcher
    assert 'NSRegularExpressionCaseInsensitive' in matcher and 'stringWithFormat:@"^%@$", regexPattern' in matcher
    for body in (spoof, extension, matcher):
        for forbidden in ('PXReadRuntimeSourceDictionary', 'PXPerformRuntimeSourceWrite', 'PXPerformStandaloneRuntimeSourceWrite',
                          'dictionaryWithContentsOfFile:', 'saveScopedApps', 'saveSettings', 'dispatch_async', 'dispatch_sync'):
            assert forbidden not in body
    for signature in ('- (BOOL)shouldSpoofForBundle:(NSString *)bundleID', '- (BOOL)isExtensionEnabled:(NSString *)bundleID',
                      '- (BOOL)isBundleIDMatch:(NSString *)targetBundleID withPattern:(NSString *)patternBundleID'):
        assert repr(signature) in group_recipe
    assert 'TestScopeDecisionReaderPackets();' in fixture_settings
    for case in ('spoof decisions and dates never collide with another accepted caller ID',
                 'spoof cache owns one typed packet per ID without derived timestamp keys',
                 'spoof packet retains fresh thirty second cached decision',
                 'expired spoof packet recomputes current local scope',
                 'malformed or legacy spoof packets miss safely and are replaced by current decisions',
                 'malformed enabled packets never reach unsupported scalar selectors',
                 'malformed direct scope record or flag fails closed in both manager readers',
                 'case fallback skips malformed keys while exact spoof lookup keeps its existing policy',
                 'non dictionary local scope cannot reach unsafe subscripting or enumeration',
                 'extension matching preserves existing case insensitive and permissive wildcard conversion',
                 'present malformed direct member cannot fall through to an enabled extension pattern',
                 'direct spoof policy and extension self system exclusions remain distinct',
                 'regex helper keeps empty exact dot case and invalid regex behavior',
                 'scope helper invalid IDs reject before cache snapshot or string operations',
                 'scope reader packet and shape checks add no file source writes or notifications',
                 'existing source writer clears new spoof packets before subsequent decisions',
                 'RootHide spoof and extension readers keep snapshot authority over stale local packets and scope',
                 'malformed injected scope fails closed without reviving local spoof cache',
                 'RootHide scope helper guards and snapshot paths never enter owner source I O'):
        assert case in fixture_settings, case
    for token in ('nested writer shares staged dictionaries', 'ignored nested failure', 'rollback restores exact prior bytes',
                  'rollback preserves original source permissions', 'validate all journal paths before any recovery writes',
                  'commit marker decides complete new tuple', 'rollback restores absence',
                  'concurrent capture never mixes', 'no lost increments', 'source capture times out',
                  'committed journal does not block revocation', 'transaction rejects cross-thread use',
                  'staged removal reads as absence', 'unapproved removal poisons outer transaction',
                  'removal recovery preserves committed absence', 'malformed source deletion fails before mutation'):
        assert token in fixture, f'native scenario missing: {token}'
    make = read('Makefile').split('WeaponXDaemon_FILES =', 1)[1].splitlines()[0]
    for file in ('common/PXRuntimeSourceStore.m', 'common/PXRuntimeSources.m'):
        assert file in make and file in read('scripts/test_runtime_snapshot_publisher.py'), f'missing transitive link dependency: {file}'
    assert 'test_runtime_source_transactions.py --native' in read('.github/workflows/build-ios-arm.yml')
    print('PASS: Runtime source transaction contracts (partial enrollment; native runtime not implied)')


def native_tests():
    assert sys.platform == 'darwin' and shutil.which('xcrun'), '--native requires macOS/xcrun; cannot silently skip'
    with tempfile.TemporaryDirectory(prefix='px-source-transactions-') as folder:
        # Compile the exact production role/macro region with its surrounding
        # preprocessor guards preserved. This catches rootful-only declarations
        # before the full UIKit application build. Header annotations are strict.
        check = Path(folder) / 'manager-role.m'
        check.write_text('#import "PXRuntimeSnapshot.h"\n#import "PXRuntimeSourceStore.h"\n#import "PXRuntimeArtifactWriter.h"\n#import "PXRuntimeIdentifierWriter.h"\n#import "PXRuntimeArtifactPreparation.h"\n#import "PXRuntimeScalarPreparation.h"\n'
                         + '#import "PXRuntimeGeneration.h"\n#import "PXRuntimeProfileSelection.h"\n'
                         + manager_role_fragment()
                         + '\nBOOL PXCheckManagerRole(void) { return PXIdentifierManagerIsManagerProcess(); }\n', encoding='utf-8')
        for defines in ([], ['-DTHEOS_PACKAGE_SCHEME_ROOTHIDE=1']):
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-fblocks', '-fsyntax-only',
                            '-Werror=implicit-function-declaration', '-Werror=nullability-completeness',
                            '-I', str(ROOT / 'common'), *defines, str(check)], check=True, cwd=ROOT, timeout=30)
        binary = Path(folder) / 'source-transactions'
        sources = ['common/PXRuntimeSourceStore.m', 'common/PXRuntimeSources.m', 'common/PXRuntimePublisher.m',
                   'common/PXRuntimeSnapshot.m', 'common/PXRuntimeSnapshotReader.m', 'common/PXRuntimeReadScope.m',
                   'common/PXPaths.m', 'common/PXRuntimeIdentifierWriter.m', 'tests/PXRuntimeSourceStoreTests.m']
        subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-fblocks', '-fexceptions', '-fobjc-exceptions',
                        '-DPX_SOURCE_TRANSACTION_TESTING=1', '-Wall', '-Wextra', '-Werror=implicit-function-declaration',
                        '-I', str(ROOT / 'common'), *[str(ROOT / source) for source in sources],
                        '-framework', 'Foundation', '-framework', 'CoreFoundation', '-o', str(binary)],
                       check=True, cwd=ROOT, timeout=60)
        for _ in range(3):
            subprocess.run([str(binary)], check=True, cwd=ROOT, timeout=60)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--native', action='store_true')
    args = parser.parse_args()
    source_contracts()
    if args.native:
        native_tests()
