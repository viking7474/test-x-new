#import "PXRuntimeProfileSelection.h"
#import "PXPaths.h"

NSDictionary *PXCopyRuntimeProfileSelectionRecord(NSDictionary *info, NSError **error) {
    NSData *data = nil;
    NSDictionary *frozen = nil;
    NSError *failure = nil;
    @try {
        if (error) *error = nil;
        if (![info isKindOfClass:NSDictionary.class] ||
            ![PXValidatedProfileID(info[@"ProfileId"]) isEqual:info[@"ProfileId"]]) {
            if (error) *error = [NSError errorWithDomain:@"WeaponXProfileError" code:10
                userInfo:@{NSLocalizedDescriptionKey: @"Invalid profile selection record"}];
            return nil;
        }
        data = [NSPropertyListSerialization dataWithPropertyList:info format:NSPropertyListBinaryFormat_v1_0 options:0 error:&failure];
        frozen = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:&failure] : nil;
        if (![frozen isKindOfClass:NSDictionary.class] ||
            ![PXValidatedProfileID(frozen[@"ProfileId"]) isEqual:frozen[@"ProfileId"]]) {
            if (error) *error = failure ?: [NSError errorWithDomain:@"WeaponXProfileError" code:10
                userInfo:@{NSLocalizedDescriptionKey: @"Profile selection is not a valid property list"}];
            return nil;
        }
        return frozen;
    } @catch (__unused NSException *exception) {
        if (error) *error = [NSError errorWithDomain:@"WeaponXProfileError" code:10
            userInfo:@{NSLocalizedDescriptionKey: @"Could not capture profile selection"}];
        return nil;
    } @finally { info=nil;data=nil;frozen=nil;failure=nil; }
}

BOOL PXStageRuntimeProfileSelection(PXRuntimeSourceTransaction *tx, NSDictionary *info,
    NSString *centralPath, NSString *legacyPath, NSError **error) {
    NSDictionary *frozen = nil;
    @try {
        frozen = PXCopyRuntimeProfileSelectionRecord(info, error);
        if (!frozen) return NO;
        return [tx setDictionary:frozen atPath:centralPath error:error] &&
            [tx setDictionary:frozen atPath:legacyPath error:error];
    } @finally { tx=nil;info=nil;centralPath=nil;legacyPath=nil;frozen=nil; }
}

NSDictionary *PXReadRuntimeProfileSelection(PXRuntimeSourceTransaction *tx, NSString *centralPath, NSString *legacyPath, NSError **error) {
    NSMutableDictionary *records = [NSMutableDictionary dictionary];
    for (NSString *path in @[centralPath, legacyPath]) {
        BOOL exists = NO;
        NSDictionary *info = [tx dictionaryAtPath:path exists:&exists error:error];
        if (!info) return nil;
        records[path] = @{ @"exists": @(exists), @"info": info };
    }
    return [records copy];
}

BOOL PXRuntimeProfileSelectionMatches(PXRuntimeSourceTransaction *tx, NSDictionary *expected, NSString *centralPath, NSString *legacyPath, NSError **error) {
    NSDictionary *current = PXReadRuntimeProfileSelection(tx, centralPath, legacyPath, error);
    if (!current) return NO;
    if (![expected isKindOfClass:NSDictionary.class] || ![current isEqual:expected]) {
        if (error) *error = [NSError errorWithDomain:@"WeaponXProfileError" code:20
            userInfo:@{NSLocalizedDescriptionKey: @"Profile selection changed; retry operation"}];
        return NO;
    }
    return YES;
}

BOOL PXStageRuntimeProfileSelectionIfUnchanged(PXRuntimeSourceTransaction *tx, NSDictionary *info, NSDictionary *expected,
    NSString *centralPath, NSString *legacyPath, NSError **error) {
    return PXRuntimeProfileSelectionMatches(tx, expected, centralPath, legacyPath, error) &&
        PXStageRuntimeProfileSelection(tx, info, centralPath, legacyPath, error);
}
