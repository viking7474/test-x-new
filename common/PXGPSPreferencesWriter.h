#import <Foundation/Foundation.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

/// An acknowledged read-back checkpoint for the separate live GPS plist.
/// This is neither a runtime-source transaction nor cross-process ownership.
@interface PXGPSWriteReceipt : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@property (nonatomic, readonly, copy) NSDictionary *settings;
@end

/// Cold command API. Only PinnedLocation/toggle patches are accepted; unknown
/// existing keys survive. Reentrant writes fail before acquiring the writer gate.
/// Nil means unverified: the file may have changed if failure followed rename.
FOUNDATION_EXPORT PXGPSWriteReceipt * _Nullable PXWriteGPSPreferences(
    NSString *path, NSDictionary *updates, NSArray<NSString *> *removeKeys,
    NSError * _Nullable * _Nullable error);

/// Atomic scalar checkpoint; never acquires the writer gate. A later admitted
/// attempt supersedes the receipt even if that attempt fails verification.
/// A later attempt after this check cannot be revoked by the returned YES.
FOUNDATION_EXPORT BOOL PXGPSWriteReceiptIsCurrent(PXGPSWriteReceipt * _Nullable receipt);

/// Read-overlap checkpoint for an explicit reload of the current disk map.
/// Odd means a cooperating writer is in flight; equality to an even epoch
/// excludes observed same-process writes, including failed attempts. This is
/// not a write acknowledgement, file identity, or cross-process lock.
FOUNDATION_EXPORT uint64_t PXGPSPreferencesReadEpoch(void);
FOUNDATION_EXPORT BOOL PXGPSPreferencesReadEpochIsCurrent(uint64_t epoch);

NS_ASSUME_NONNULL_END
