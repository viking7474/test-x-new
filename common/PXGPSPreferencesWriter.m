#import "PXGPSPreferencesWriter.h"
#import "PXRuntimeSourceStore.h"
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <stdint.h>
#include <math.h>

static __thread BOOL gPXGPSWriting;
static atomic_uint_fast64_t gPXGPSWriteVersion;
static atomic_uint_fast64_t gPXGPSReadEpoch;
static const NSUInteger kPXGPSWriterLimit = 64 * 1024 * 1024;

@interface PXGPSWriteReceipt ()
@property (nonatomic, readonly) uint64_t generation;
- (instancetype)initWithSettings:(NSDictionary *)settings generation:(uint64_t)generation;
@end
@implementation PXGPSWriteReceipt
- (instancetype)initWithSettings:(NSDictionary *)settings generation:(uint64_t)generation {
    @try {
        // The acknowledged decoder result is already an immutable graph.
        if ((self = [super init])) { _settings = settings; _generation = generation; }
        return self;
    } @finally { settings = nil; }
}
@end

static NSError *PXGPSWriterError(NSInteger code, NSString *message) {
    @try { return [NSError errorWithDomain:@"com.hydra.tlinkios.gps-write" code:code userInfo:@{NSLocalizedDescriptionKey: message}]; }
    @finally { message = nil; }
}

static NSLock *PXGPSWriterLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static BOOL PXGPSWriterPinValid(id pin) {
    id lat = nil, lon = nil;
    @try {
        if (![pin isKindOfClass:NSDictionary.class]) return NO;
        lat = pin[@"latitude"]; lon = pin[@"longitude"];
        if ((![(id)lat isKindOfClass:NSNumber.class] && ![(id)lat isKindOfClass:NSString.class]) ||
            (![(id)lon isKindOfClass:NSNumber.class] && ![(id)lon isKindOfClass:NSString.class])) return NO;
        double y = [lat doubleValue], x = [lon doubleValue];
        return isfinite(y) && isfinite(x) && y >= -90 && y <= 90 && x >= -180 && x <= 180;
    } @finally { pin = nil; lat = nil; lon = nil; }
}

BOOL PXGPSWriteReceiptIsCurrent(PXGPSWriteReceipt *receipt) {
    @try {
        return receipt && object_getClass(receipt) == PXGPSWriteReceipt.class &&
            receipt.generation == atomic_load_explicit(&gPXGPSWriteVersion, memory_order_acquire);
    } @finally { receipt = nil; }
}

uint64_t PXGPSPreferencesReadEpoch(void) {
    return atomic_load_explicit(&gPXGPSReadEpoch, memory_order_acquire);
}

BOOL PXGPSPreferencesReadEpochIsCurrent(uint64_t epoch) {
    return !(epoch & 1) && epoch == PXGPSPreferencesReadEpoch();
}

PXGPSWriteReceipt *PXWriteGPSPreferences(NSString *path, NSDictionary *updates, NSArray<NSString *> *removeKeys, NSError **error) {
    if (error) *error = nil;
    if (gPXGPSWriting) {
        if (error) *error = PXGPSWriterError(1, @"Reentrant GPS write rejected");
        return nil;
    }
    gPXGPSWriting = YES;
    NSLock *lock = nil;
    BOOL locked = NO;
    BOOL readEpochOpen = NO;
    uint64_t version = 0;
    NSString *ownedPath = nil, *key = nil;
    NSData *requestData = nil, *data = nil;
    NSDictionary *request = nil, *frozen = nil, *old = nil, *candidate = nil, *verified = nil;
    NSDictionary *values = nil;
    NSArray *keys = nil, *removals = nil;
    NSMutableDictionary *merged = nil;
    PXGPSWriteReceipt *receipt = nil;
    @try {
        if (![path isKindOfClass:NSString.class] || ![updates isKindOfClass:NSDictionary.class] || ![removeKeys isKindOfClass:NSArray.class]) {
            if (error) *error = PXGPSWriterError(2, @"Invalid GPS write request"); return nil;
        }
        ownedPath = [path copy];
        if (!ownedPath.isAbsolutePath || ![ownedPath isEqualToString:ownedPath.stringByStandardizingPath]) {
            if (error) *error = PXGPSWriterError(2, @"Invalid GPS preference path"); return nil;
        }
        request = @{@"values": updates, @"remove": removeKeys};
        requestData = [NSPropertyListSerialization dataWithPropertyList:request format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
        if (!requestData || requestData.length > kPXGPSWriterLimit) {
            if (error && !*error) *error = PXGPSWriterError(2, @"GPS write request is too large"); return nil;
        }
        frozen = [NSPropertyListSerialization propertyListWithData:requestData options:NSPropertyListImmutable format:NULL error:error];
        if (![frozen isKindOfClass:NSDictionary.class] || ![frozen[@"values"] isKindOfClass:NSDictionary.class] ||
            ![frozen[@"remove"] isKindOfClass:NSArray.class]) {
            if (error && !*error) *error = PXGPSWriterError(2, @"GPS request freeze failed"); return nil;
        }
        values = frozen[@"values"]; removals = frozen[@"remove"]; keys = [values allKeys];
        if (!keys) { if (error) *error = PXGPSWriterError(2, @"GPS key capture failed"); return nil; }
        for (NSUInteger i = 0; i < keys.count; i++) {
            key = keys[i];
            if ([key isEqualToString:@"PinnedLocation"]) {
                if (!PXGPSWriterPinValid(values[key])) { if (error) *error = PXGPSWriterError(2, @"Invalid GPS pin"); return nil; }
            } else if ([key isEqualToString:@"GPSSpoofingToggleEnabled"]) {
                if (![values[key] isKindOfClass:NSNumber.class] && ![values[key] isKindOfClass:NSString.class]) {
                    if (error) *error = PXGPSWriterError(2, @"Invalid GPS toggle"); return nil;
                }
            } else { if (error) *error = PXGPSWriterError(2, @"Unsupported GPS preference key"); return nil; }
        }
        for (NSUInteger i = 0; i < removals.count; i++) {
            key = removals[i];
            if (![key isKindOfClass:NSString.class] || ![key isEqualToString:@"PinnedLocation"] || values[key]) {
                if (error) *error = PXGPSWriterError(2, @"Invalid GPS removal"); return nil;
            }
        }
        lock = PXGPSWriterLock();
        if (!lock) { if (error) *error = PXGPSWriterError(3, @"GPS writer unavailable"); return nil; }
        [lock lock]; locked = YES;
        atomic_fetch_add_explicit(&gPXGPSReadEpoch, 1, memory_order_acq_rel);
        readEpochOpen = YES;
        // Invalidate older adoption receipts even if this attempt becomes
        // unverified after rename. A failed read-back is never a rollback proof.
        version = atomic_load_explicit(&gPXGPSWriteVersion, memory_order_relaxed) + 1;
        atomic_store_explicit(&gPXGPSWriteVersion, version, memory_order_release);
        old = PXReadRuntimeSourceDictionary(ownedPath, error);
        if (!old) return nil; // Corrupt/unreadable is not an empty replacement.
        merged = [old mutableCopy];
        if (!merged) { if (error) *error = PXGPSWriterError(3, @"GPS patch preparation failed"); return nil; }
        for (NSUInteger i = 0; i < keys.count; i++) { key = keys[i]; merged[key] = values[key]; }
        for (NSUInteger i = 0; i < removals.count; i++) [merged removeObjectForKey:removals[i]];
        data = [NSPropertyListSerialization dataWithPropertyList:merged format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
        if (!data || data.length > kPXGPSWriterLimit) {
            if (error && !*error) *error = PXGPSWriterError(2, @"GPS preferences are too large"); return nil;
        }
        candidate = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:error];
        if (!candidate) return nil;
        if (![candidate isEqualToDictionary:old] && ![data writeToFile:ownedPath options:NSDataWritingAtomic error:error]) return nil;
        verified = PXReadRuntimeSourceDictionary(ownedPath, error);
        if (!verified || ![verified isEqualToDictionary:candidate]) {
            if (error && !*error) *error = PXGPSWriterError(3, @"GPS write could not be verified"); return nil;
        }
        receipt = [[PXGPSWriteReceipt alloc] initWithSettings:verified generation:version];
        if (!receipt) { if (error) *error = PXGPSWriterError(3, @"GPS receipt unavailable"); return nil; }
        return receipt;
    } @catch (__unused NSException *exception) {
        if (error) *error = PXGPSWriterError(4, @"GPS write failed"); return nil;
    } @finally {
        if (readEpochOpen) atomic_fetch_add_explicit(&gPXGPSReadEpoch, 1, memory_order_release);
        if (locked) [lock unlock];
        lock = nil; ownedPath = nil; key = nil; requestData = nil; data = nil;
        request = nil; frozen = nil; old = nil; candidate = nil; verified = nil;
        values = nil; keys = nil; removals = nil; merged = nil; receipt = nil;
        path = nil; updates = nil; removeKeys = nil;
        gPXGPSWriting = NO;
    }
}
