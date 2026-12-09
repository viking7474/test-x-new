#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import "PXGPSPreferencesWriter.h"
#import "PXRuntimeSourceStore.h"
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

static atomic_uint gChecks, gFailures, gReads;
static NSString *gRoot, *gPath;
static NSUInteger gFault;
static NSException *gExpected;
static __weak NSDictionary *gDecoded;
static __thread void (*gAction)(void);
#define CHECK(v, label) do { atomic_fetch_add(&gChecks, 1); if (!(v)) { atomic_fetch_add(&gFailures, 1); fprintf(stderr, "FAIL: %s\n", label); } } while (0)
static NSDictionary *PXFixtureGPSRead(NSString *path, NSError **error) {
    NSDictionary *value = nil;
    @try {
        unsigned int read = atomic_fetch_add(&gReads, 1) + 1;
        value = PXReadRuntimeSourceDictionary(path, error); gDecoded = value;
        if (gAction) { void (*action)(void) = gAction; gAction = NULL; action(); }
        if (gFault == 1 || (gFault == 2 && read == 2)) @throw gExpected;
        return value;
    } @finally { path = nil; value = nil; }
}
// Include the exact production module. Only the read dependency is namespaced;
// the wrapper calls the real decoder before injecting its selected checkpoint.
#define PXReadRuntimeSourceDictionary PXFixtureGPSRead
#include "../common/PXGPSPreferencesWriter.m"
#undef PXReadRuntimeSourceDictionary

static void Write(id value) {
    @try {
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        CHECK(data && [data writeToFile:gPath atomically:YES], "fixture source write succeeds");
    } @finally { value = nil; }
}
static void Reset(void) {
    CHECK(!gPXGPSWriting, "writer TLS gate is reusable");
    gFault = 0; gReads = 0; gDecoded = nil; gAction = NULL;
    gExpected = [NSException exceptionWithName:@"GPSWriterFixture" reason:nil userInfo:nil];
    Write(@{@"unrelated": @"preserve"});
}
static NSDictionary *Pin(double latitude) { return @{@"latitude": @(latitude), @"longitude": @20}; }
static void BasicTests(void) {
    Reset(); NSError *error = nil;
    PXGPSWriteReceipt *first = PXWriteGPSPreferences(gPath, @{@"PinnedLocation": Pin(10), @"GPSSpoofingToggleEnabled": @YES}, @[], &error);
    CHECK(first && !error && [first.settings[@"unrelated"] isEqual:@"preserve"] && PXGPSWriteReceiptIsCurrent(first), "acknowledged whole pin/toggle patch preserves unrelated keys");
    PXGPSWriteReceipt *second = PXWriteGPSPreferences(gPath, @{@"GPSSpoofingToggleEnabled": @NO}, @[], &error);
    CHECK(second && !PXGPSWriteReceiptIsCurrent(first) && PXGPSWriteReceiptIsCurrent(second) && second.settings[@"PinnedLocation"], "later toggle patch keeps pin and supersedes old adoption receipt");
    PXGPSWriteReceipt *noop = PXWriteGPSPreferences(gPath, @{@"GPSSpoofingToggleEnabled": @NO}, @[], &error);
    CHECK(noop && !PXGPSWriteReceiptIsCurrent(second), "acknowledged no-op is still an adoption barrier");
    PXGPSWriteReceipt *removed = PXWriteGPSPreferences(gPath, @{}, @[@"PinnedLocation"], &error);
    CHECK(removed && !removed.settings[@"PinnedLocation"] && ![removed.settings[@"GPSSpoofingToggleEnabled"] boolValue], "pin removal preserves toggle and unrelated values");
    NSData *before = [NSData dataWithContentsOfFile:gPath];
    for (NSDictionary *bad in @[@{@"unknown": @1}, @{@"PinnedLocation": @[]}, @{@"PinnedLocation": Pin(91)}, @{@"GPSSpoofingToggleEnabled": @[]}]) {
        error = nil; CHECK(!PXWriteGPSPreferences(gPath, bad, @[], &error) && error, "invalid patch is rejected before source I/O");
    }
    CHECK([[NSData dataWithContentsOfFile:gPath] isEqual:before], "invalid patches cannot alter source bytes");
    error = nil; CHECK(!PXWriteGPSPreferences(gPath, @{}, @[@"GPSSpoofingToggleEnabled"], &error) && error, "unsupported removal is rejected");
    CHECK(!PXGPSWriteReceiptIsCurrent((id)[NSObject new]), "unrelated object cannot act as a receipt");
    first = nil; second = nil; noop = nil; removed = nil;
}
static NSMutableDictionary *gMutableUpdates;
static void MutateInputs(void) { gMutableUpdates[@"PinnedLocation"] = Pin(80); }
static void NestedWrite(void) {
    NSError *error = nil;
    CHECK(!PXWriteGPSPreferences(gPath, @{@"GPSSpoofingToggleEnabled": @NO}, @[], &error) && error,
        "reentrant write fails without deadlock or poisoning the admitted owner");
}
static void FailureAndFreezeTests(void) {
    Reset(); gMutableUpdates = [@{@"PinnedLocation": Pin(10)} mutableCopy]; gAction = MutateInputs;
    PXGPSWriteReceipt *receipt = PXWriteGPSPreferences(gPath, gMutableUpdates, @[], NULL);
    CHECK(receipt && [receipt.settings[@"PinnedLocation"][@"latitude"] doubleValue] == 10, "caller mutation during source read cannot change frozen command values");
    gMutableUpdates = nil;
    Reset(); gAction = NestedWrite;
    CHECK(PXWriteGPSPreferences(gPath, @{@"PinnedLocation": Pin(10)}, @[], NULL) != nil, "outer writer completes after rejected nested write");
    Reset(); Write(@[@1]); NSData *bad = [NSData dataWithContentsOfFile:gPath]; NSError *error = nil;
    CHECK(!PXWriteGPSPreferences(gPath, @{@"PinnedLocation": Pin(10)}, @[], &error) && error && [[NSData dataWithContentsOfFile:gPath] isEqual:bad], "malformed existing root is not replaced with an empty dictionary");
    Reset(); NSString *missing = [gRoot stringByAppendingPathComponent:@"missing/gps.plist"];
    CHECK(!PXWriteGPSPreferences(missing, @{@"GPSSpoofingToggleEnabled": @YES}, @[], &error) && error, "atomic write failure cannot return an acknowledgement");
    Reset(); receipt = PXWriteGPSPreferences(gPath, @{@"PinnedLocation": Pin(10)}, @[], NULL);
    gReads = 0; gFault = 2;
    CHECK(!PXWriteGPSPreferences(gPath, @{@"PinnedLocation": Pin(30)}, @[], &error) && error && !PXGPSWriteReceiptIsCurrent(receipt),
        "failed read-back invalidates old adoption receipts without claiming rollback");
    gFault = 0;
    CHECK([[PXReadRuntimeSourceDictionary(gPath, NULL)[@"PinnedLocation"] objectForKey:@"latitude"] doubleValue] == 30,
        "unverified operation may already have changed disk and is never reported as rolled back");
    receipt = nil;
    for (NSUInteger fault = 1; fault <= 2; fault++) {
        Reset(); __weak id weakPath, weakUpdates, weakRemovals;
        @autoreleasepool {
            NSMutableString *path = [gPath mutableCopy]; NSMutableDictionary *updates = [@{@"PinnedLocation": Pin(10)} mutableCopy];
            NSMutableArray *removals = [NSMutableArray new]; weakPath = path; weakUpdates = updates; weakRemovals = removals; gFault = fault;
            CHECK(!PXWriteGPSPreferences(path, updates, removals, NULL), "injected read/verify exception reports an unverified operation");
            path = nil; updates = nil; removals = nil;
        }
        CHECK(!weakPath && !weakUpdates && !weakRemovals && !gDecoded && !gPXGPSWriting,
            "exception cleanup releases named caller/decoded roots and unlocks the writer under both ARC modes");
        gFault = 0; CHECK(PXWriteGPSPreferences(gPath, @{@"GPSSpoofingToggleEnabled": @YES}, @[], NULL) != nil, "writer is usable immediately after exceptional failure");
    }
}
static void ConcurrencyTests(void) {
    Reset(); atomic_uint failures; atomic_init(&failures, 0); atomic_uint *failed = &failures;
    dispatch_apply(32, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t index) {
        @autoreleasepool {
            NSDictionary *updates = index % 2 ? @{@"PinnedLocation": Pin((double)index)} : @{@"GPSSpoofingToggleEnabled": @YES};
            if (!PXWriteGPSPreferences(gPath, updates, @[], NULL)) atomic_fetch_add(failed, 1);
        }
    });
    NSDictionary *value = PXReadRuntimeSourceDictionary(gPath, NULL);
    CHECK(!atomic_load(&failures) && value[@"PinnedLocation"] && [value[@"GPSSpoofingToggleEnabled"] boolValue] && [value[@"unrelated"] isEqual:@"preserve"],
        "same-process concurrent pin and toggle patches preserve both fields and unrelated source values");
}
static uint64_t gBeforeReadEpoch;
static void CheckReadEpochBusy(void) {
    uint64_t current = PXGPSPreferencesReadEpoch();
    CHECK((current & 1) && !PXGPSPreferencesReadEpochIsCurrent(current) && !PXGPSPreferencesReadEpochIsCurrent(gBeforeReadEpoch),
        "in-flight writer exposes an odd epoch and invalidates previous read checkpoints without a reader lock");
}
static void ReadEpochTests(void) {
    Reset(); gBeforeReadEpoch = PXGPSPreferencesReadEpoch();
    CHECK(PXGPSPreferencesReadEpochIsCurrent(gBeforeReadEpoch), "idle read epoch is even and current");
    CHECK(!PXWriteGPSPreferences(gPath, @{@"unsupported": @1}, @[], NULL) && PXGPSPreferencesReadEpochIsCurrent(gBeforeReadEpoch),
        "invalid request before writer admission does not invalidate a disk reader");
    gAction = CheckReadEpochBusy;
    CHECK(PXWriteGPSPreferences(gPath, @{@"PinnedLocation": Pin(10)}, @[], NULL) != nil,
        "read checkpoint probing does not interfere with an acknowledged writer");
    CHECK(!PXGPSPreferencesReadEpochIsCurrent(gBeforeReadEpoch) && PXGPSPreferencesReadEpochIsCurrent(PXGPSPreferencesReadEpoch()),
        "completed writer invalidates the old checkpoint and leaves a reusable even epoch");
    for (NSUInteger fault = 1; fault <= 2; fault++) {
        Reset(); gBeforeReadEpoch = PXGPSPreferencesReadEpoch(); gFault = fault; gAction = CheckReadEpochBusy;
        CHECK(!PXWriteGPSPreferences(gPath, @{@"PinnedLocation": Pin(30)}, @[], NULL), "failed writer remains unacknowledged");
        CHECK(!PXGPSPreferencesReadEpochIsCurrent(gBeforeReadEpoch) && PXGPSPreferencesReadEpochIsCurrent(PXGPSPreferencesReadEpoch()),
            "read and verification failures also close the read epoch and invalidate in-flight readers");
    }
    gFault = 0;
}
int main(void) {
    @autoreleasepool {
        gRoot = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [[NSFileManager defaultManager] createDirectoryAtPath:gRoot withIntermediateDirectories:YES attributes:nil error:NULL];
        gPath = [gRoot stringByAppendingPathComponent:@"gps.plist"];
        ReadEpochTests(); BasicTests(); FailureAndFreezeTests(); ConcurrencyTests();
        [[NSFileManager defaultManager] removeItemAtPath:gRoot error:NULL]; gPath = nil; gRoot = nil; gExpected = nil;
        printf("GPS writer: %u/%u checks passed\n", atomic_load(&gChecks) - atomic_load(&gFailures), atomic_load(&gChecks));
    }
    return atomic_load(&gFailures) ? 1 : 0;
}
