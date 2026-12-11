#import <Foundation/Foundation.h>
#import "PXRuntimeSourceStore.h"
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

static unsigned gChecks, gFailures, gReads, gProbes;
static NSString *gRoot, *gCanonical, *gLegacy, *gScope;
static BOOL gDenied, gThrowRead, gThrowProbe;
static NSException *gExpected;
static __weak NSDictionary *gDecoded;
static void (*gAction)(NSString *);
#define CHECK(v, label) do { gChecks++; if (!(v)) { gFailures++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
static int PXFixtureSettingsProbe(const char *path, struct stat *record) {
    gProbes++;
    if (gThrowProbe) @throw gExpected;
    if (gDenied && !strcmp(path, gCanonical.fileSystemRepresentation)) { errno = EACCES; return -1; }
    return lstat(path, record);
}
static NSDictionary *PXFixtureSettingsRead(NSString *path, NSError **error) {
    NSDictionary *value = nil;
    @try {
        gReads++; value = PXReadRuntimeSourceDictionary(path, error); gDecoded = value;
        if (gAction) { void (*action)(NSString *) = gAction; gAction = NULL; action(path); }
        if (gThrowRead) @throw gExpected;
        return value;
    } @finally { path = nil; value = nil; }
}
#include "PXIdentifierSettingsReader.inc"
static NSDictionary *Read(NSError **error) { return PXCaptureIdentifierSettingsSources(gCanonical, gLegacy, gScope, error); }
static void Write(NSString *path, id value) {
    NSData *data = nil;
    @try {
        data = [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        CHECK(data && [data writeToFile:path atomically:YES], "fixture writes a real property list");
    } @finally { path = nil; value = nil; data = nil; }
}
static NSDictionary *Settings(BOOL enabled) { return @{@"SettingsInitialized": @YES, @"EnabledIdentifiers": @{@"IDFA": @(enabled)}}; }
static void Reset(void) {
    for (NSString *path in @[gCanonical, gLegacy, gScope]) [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    gDenied = gThrowRead = gThrowProbe = NO; gReads = gProbes = 0; gAction = NULL; gDecoded = nil;
    Write(gLegacy, Settings(YES)); Write(gScope, @{@"ScopedApps": @{@"fixture.app": @{@"enabled": @YES}}});
}
static BOOL Flag(NSDictionary *packet) { @try { return [packet[@"settings"][@"EnabledIdentifiers"][@"IDFA"] boolValue]; } @finally { packet = nil; } }
static void AuthorityTests(void) {
    Reset(); Write(gCanonical, Settings(NO)); NSError *error = nil; errno = E2BIG;
    NSDictionary *packet = Read(&error);
    CHECK(packet && !Flag(packet) && !error && gReads == 2 && errno == E2BIG, "canonical false is authoritative and caller errno survives");
    CHECK([packet[@"scope"][@"ScopedApps"][@"fixture.app"][@"enabled"] boolValue], "settings and scope share one typed result packet");
    Reset(); CHECK(Flag(Read(NULL)) && gReads == 2, "confirmed canonical ENOENT preserves legacy settings fallback");
    Reset(); Write(gCanonical, @{});
    CHECK([Read(NULL)[@"settings"] count] == 0, "present empty canonical map does not revive enabled legacy flags");
    Reset(); gDenied = YES; error = nil;
    CHECK(!Read(&error) && error.code == EACCES && [error.domain isEqual:NSPOSIXErrorDomain] && !gReads,
        "canonical permission error rejects before any legacy or scope read");
    Reset(); Write(gCanonical, @[@1]); error = nil;
    CHECK(!Read(&error) && error && gReads == 1, "malformed canonical root is not missing and cannot choose legacy defaults");
    Reset(); Write(gCanonical, Settings(NO)); Write(gScope, @{@"ScopedApps": @[]}); error = nil;
    CHECK(!Read(&error) && error.code == 6039 && gReads == 2, "malformed scope rejects the whole packet before manager adoption");
    Reset(); Write(gCanonical, Settings(NO)); Write(gScope, @[@1]); error = nil;
    CHECK(!Read(&error) && error && gReads == 2, "scope decode failure cannot return a partial settings packet");
    Reset(); Write(gCanonical, @{@"SettingsInitialized": @[]}); error = nil;
    CHECK(!Read(&error) && error.code == 6039, "malformed initialized scalar is rejected before bool dispatch");
    Reset(); [[NSFileManager defaultManager] removeItemAtPath:gLegacy error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:gScope error:NULL];
    packet = Read(NULL);
    CHECK(packet && ![packet[@"settings"] count] && ![packet[@"scope"] count] &&
        ![[NSFileManager defaultManager] fileExistsAtPath:gCanonical] && ![[NSFileManager defaultManager] fileExistsAtPath:gLegacy],
        "missing sources remain accepted empty maps without creating or repairing files");
    Reset(); CHECK(symlink(gLegacy.fileSystemRepresentation, gCanonical.fileSystemRepresentation) == 0, "symlink fixture created");
    CHECK(!Read(NULL) && gReads == 1, "canonical symlink is rejected by the real bounded decoder without fallback");
    Reset(); CHECK(mkfifo(gCanonical.fileSystemRepresentation, 0600) == 0, "FIFO fixture created");
    CHECK(!Read(NULL) && gReads == 1, "canonical special leaf is rejected without a blocking read or legacy fallback");
    Reset(); CHECK(!PXCaptureIdentifierSettingsSources(@"relative", gLegacy, gScope, &error) && !gReads && !gProbes,
        "invalid path fails before filesystem providers");
    packet = nil; error = nil;
}
static void Appear(NSString *path) { (void)path; Write(gCanonical, Settings(NO)); }
static void RemoveSelected(NSString *path) { @try { [[NSFileManager defaultManager] removeItemAtPath:path error:NULL]; } @finally { path = nil; } }
static void ReplaceSelected(NSString *path) { @try { Write(path, Settings(NO)); } @finally { path = nil; } }
static void Reenter(NSString *path) {
    @try {
        NSError *error = nil;
        CHECK(!Read(&error) && error.code == 6060 && gReads == 1, "provider reentry declines before a second source read");
    } @finally { path = nil; }
}
static NSMutableString *gCallerCanonical, *gCallerLegacy, *gCallerScope;
static void MutatePaths(NSString *path) {
    @try { [gCallerCanonical appendString:@"/newer"]; [gCallerLegacy appendString:@"/newer"]; [gCallerScope appendString:@"/newer"]; }
    @finally { path = nil; }
}
static void RaceAndLifetimeTests(void) {
    Reset(); gAction = Appear; NSError *error = nil;
    CHECK(!Read(&error) && error.code == 6060, "canonical appearance during legacy delivery rejects the older fallback");
    for (unsigned mode = 0; mode < 4; mode++) {
        Reset(); if (mode < 2) Write(gCanonical, Settings(YES));
        gAction = (mode % 2) ? ReplaceSelected : RemoveSelected;
        error = nil; CHECK(!Read(&error) && error.code == 6060, "observed selected-file disappearance or replacement rejects the packet");
    }
    Reset(); gAction = Reenter;
    CHECK(Flag(Read(NULL)) && gReads == 2, "outer legacy reader finishes normally after rejected nested preparation");
    Reset(); gCallerCanonical = [gCanonical mutableCopy]; gCallerLegacy = [gLegacy mutableCopy]; gCallerScope = [gScope mutableCopy];
    gAction = MutatePaths;
    CHECK(Flag(PXCaptureIdentifierSettingsSources(gCallerCanonical, gCallerLegacy, gCallerScope, NULL)),
        "all three caller paths are detached before source callbacks can mutate them");
    gCallerCanonical = gCallerLegacy = gCallerScope = nil;
    for (unsigned fault = 0; fault < 2; fault++) {
        Reset(); __weak id weakCanonical, weakLegacy, weakScope; gDecoded = nil;
        gThrowProbe = fault == 0; gThrowRead = fault == 1;
        @autoreleasepool {
            NSMutableString *canonical = [gCanonical mutableCopy], *legacy = [gLegacy mutableCopy], *scope = [gScope mutableCopy];
            weakCanonical = canonical; weakLegacy = legacy; weakScope = scope;
            NSError *failure = nil;
            CHECK(!PXCaptureIdentifierSettingsSources(canonical, legacy, scope, &failure) && failure.code == 6060,
                "probe and decoded-read exceptions are contained with a failure outcome");
            canonical = nil; legacy = nil; scope = nil; failure = nil;
        }
        CHECK(!weakCanonical && !weakLegacy && !weakScope && !gDecoded, "selected path and decoded roots release after the fault pool drains");
        gThrowProbe = gThrowRead = NO;
        CHECK(Flag(Read(NULL)), "reader guard is immediately reusable after exceptional exit");
    }
    error = nil;
}
int main(void) {
    @autoreleasepool {
        gExpected = [NSException exceptionWithName:@"IdentifierSettings" reason:nil userInfo:nil];
        gRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [[NSFileManager defaultManager] createDirectoryAtPath:gRoot withIntermediateDirectories:YES attributes:nil error:NULL];
        gCanonical = [gRoot stringByAppendingPathComponent:@"settings.plist"];
        gLegacy = [gRoot stringByAppendingPathComponent:@"legacy.plist"]; gScope = [gRoot stringByAppendingPathComponent:@"scope.plist"];
        AuthorityTests(); RaceAndLifetimeTests();
        [[NSFileManager defaultManager] removeItemAtPath:gRoot error:NULL];
        gCanonical = gLegacy = gScope = gRoot = nil; gExpected = nil;
        printf("Identifier settings authority: %u/%u checks passed\n", gChecks - gFailures, gChecks);
    }
    return gFailures ? 1 : 0;
}
