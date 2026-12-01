#import "PXRuntimeSourceStore.h"
NS_ASSUME_NONNULL_BEGIN
/// Detach one property-list record before target checks or either pair write.
/// Keeps unknown property-list fields; malformed records fail without staging.
FOUNDATION_EXPORT NSDictionary * _Nullable PXCopyRuntimeProfileSelectionRecord(NSDictionary *info,
    NSError * _Nullable * _Nullable error);
/// Stage a canonical/legacy selection pair. No defaults, callbacks or notifications.
FOUNDATION_EXPORT BOOL PXStageRuntimeProfileSelection(PXRuntimeSourceTransaction *transaction,
    NSDictionary *info, NSString *centralPath, NSString *legacyPath, NSError * _Nullable * _Nullable error);
FOUNDATION_EXPORT NSDictionary * _Nullable PXReadRuntimeProfileSelection(PXRuntimeSourceTransaction *transaction,
    NSString *centralPath, NSString *legacyPath, NSError * _Nullable * _Nullable error);
FOUNDATION_EXPORT BOOL PXRuntimeProfileSelectionMatches(PXRuntimeSourceTransaction *transaction, NSDictionary *expected,
    NSString *centralPath, NSString *legacyPath, NSError * _Nullable * _Nullable error);
FOUNDATION_EXPORT BOOL PXStageRuntimeProfileSelectionIfUnchanged(PXRuntimeSourceTransaction *transaction,
    NSDictionary *info, NSDictionary *expected, NSString *centralPath, NSString *legacyPath, NSError * _Nullable * _Nullable error);
NS_ASSUME_NONNULL_END
