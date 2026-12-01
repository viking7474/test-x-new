#import "PXP1AFilters.h"
#import <string.h>

#pragma mark - DeviceModel

NSString *PXDeviceModelUIDeviceFamily(NSString *spoofedModel, NSString *original) {
    if (!spoofedModel.length) {
        return original;
    }

    if ([spoofedModel hasPrefix:@"iPhone"]) {
        return @"iPhone";
    }
    if ([spoofedModel hasPrefix:@"iPad"]) {
        return @"iPad";
    }
    if ([spoofedModel hasPrefix:@"iPod"]) {
        return @"iPod touch";
    }

    // Unknown prefix → keep original UIDevice value
    return original;
}

#pragma mark - UserDefaults

BOOL PXUserDefaultsLooksLikeUUIDString(NSString *str) {
    @try {
    if (![str isKindOfClass:[NSString class]]) return NO;
    NSUInteger length = str.length;
    if (length != 32 && length != 36) return NO;
    for (NSUInteger i = 0; i < length; i++) {
        unichar c = [str characterAtIndex:i];
        if (length == 36 && (i == 8 || i == 13 || i == 18 || i == 23)) {
            if (c != '-') return NO;
        } else if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) return NO;
    }
    return YES;
    } @finally { str=nil; }
}

BOOL PXUserDefaultsIsUUIDKey(NSString *key) {
    NSString *lowercaseKey = nil;
    @try {
        if (![key isKindOfClass:[NSString class]]) return NO;
        lowercaseKey = [key lowercaseString];
        static NSString * const patterns[] = {
            @"uuid", @"udid", @"deviceuuid", @"device_uuid", @"device-uuid", @"uniqueid", @"unique-id", @"unique_id",
            @"vendorid", @"vendor-id", @"vendor_id", @"idfa", @"idfv", @"adid", @"advertisingid", @"advertising_id", @"installationid", @"installation_id"
        };
        for (NSUInteger i = 0; i < sizeof(patterns)/sizeof(patterns[0]); i++)
            if ([lowercaseKey isEqualToString:patterns[i]]) return YES;
        static NSString * const suffixes[] = {
            @".uuid", @"-uuid", @"_uuid", @".udid", @"-udid", @"_udid",
            @".idfv", @"-idfv", @"_idfv", @".idfa", @"-idfa", @"_idfa"
        };
        for (NSUInteger i = 0; i < sizeof(suffixes)/sizeof(suffixes[0]); i++)
            if ([lowercaseKey hasSuffix:suffixes[i]]) return YES;
        return NO;
    } @finally { key=nil;lowercaseKey=nil; }
}

#pragma mark - Pasteboard

NSString *PXPasteboardDeterministicName(NSString *originalName, NSString *uuidString) {
    NSString *shortUUID = nil;
    NSArray *parts = nil, *components = nil;
    NSMutableArray *newComponents = nil;
    @try {
    if (!originalName.length || !uuidString.length) {
        return originalName;
    }

    parts = [uuidString componentsSeparatedByString:@"-"];shortUUID = parts.firstObject;
    if (!shortUUID.length) {
        return originalName;
    }

    components = [originalName componentsSeparatedByString:@"."];
    if (components.count > 0) {
        newComponents = [NSMutableArray arrayWithArray:components];
        newComponents[newComponents.count - 1] = shortUUID;
        return [newComponents componentsJoinedByString:@"."];
    }

    return [NSString stringWithFormat:@"%@.%@", originalName, shortUUID];
    } @finally { originalName=nil;uuidString=nil;shortUUID=nil;parts=nil;components=nil;newComponents=nil; }
}

BOOL PXPasteboardTypeEncodingCompatible(const char *existing, const char *expected) {
    if (!existing || !expected) return NO;
    if (strcmp(existing, expected) == 0) return YES;
    // Fall back to requiring first character (return type) match.
    return existing[0] == expected[0];
}
