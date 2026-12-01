#import "PXPaths.h"
#import <CoreFoundation/CoreFoundation.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

static NSString *PXFirstExistingPath(NSArray<NSString *> *paths, NSString *fallback) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in paths) {
        if (path.length && [fm fileExistsAtPath:path]) {
            return path;
        }
    }
    return fallback;
}

NSString *PXMobileLibraryPath(void) {
    static NSString *path = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        path = PXFirstExistingPath(@[
            @"/var/mobile/Library",
            @"/private/var/mobile/Library",
            @"/var/jb/var/mobile/Library",
            @"/private/var/jb/var/mobile/Library"
        ], @"/var/mobile/Library");
    });
    return path;
}

NSString *PXPreferencesPath(void) {
    return [PXMobileLibraryPath() stringByAppendingPathComponent:@"Preferences"];
}

NSString *PXWeaponXBasePath(void) {
    return [PXMobileLibraryPath() stringByAppendingPathComponent:@"WeaponX"];
}

NSString *PXProfilesPath(void) {
    return [PXWeaponXBasePath() stringByAppendingPathComponent:@"Profiles"];
}

NSString *PXCurrentProfileInfoPath(void) {
    return [PXProfilesPath() stringByAppendingPathComponent:@"current_profile_info.plist"];
}

NSString *PXLegacyActiveProfileInfoPath(void) {
    return [PXWeaponXBasePath() stringByAppendingPathComponent:@"active_profile_info.plist"];
}

NSString *PXProfileDeletionJournalPath(void) {
    return [PXProfilesPath() stringByAppendingPathComponent:@".profile-delete-journal.plist"];
}

NSString *PXValidatedProfileID(id value) {
    NSString *profileID = nil;
    @try {
        if (![value isKindOfClass:[NSString class]]) return nil;
        profileID = [[(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] copy];
        if (!profileID.length || profileID.length > 128) return nil;
        // NSString can contain NUL; filesystemRepresentation is NUL-terminated.
        // Never let two different IDs resolve to the same truncated C pathname.
        for (NSUInteger i = 0; i < profileID.length; i++)
            if ([profileID characterAtIndex:i] == 0) return nil;
        if ([profileID caseInsensitiveCompare:@"Unknown"] == NSOrderedSame ||
            [profileID isEqualToString:@"."] ||
            [profileID isEqualToString:@".."] ||
            [profileID rangeOfString:@"/"].location != NSNotFound ||
            [profileID rangeOfString:@"\\"].location != NSNotFound ||
            ![[profileID lastPathComponent] isEqualToString:profileID]) {
            return nil;
        }
        return profileID;
    } @finally { value=nil;profileID=nil; }
}

// Read only a bounded regular leaf through one descriptor. ENOENT alone permits
// legacy fallback; corrupt/unreadable/replaced/symlink sources do not mean absent.
static NSDictionary *PXReadProfileSelectionRecord(NSString *path, BOOL *absent) {
    int fd = -1;
    NSMutableData *data = nil;
    NSDictionary *record = nil;
    @try {
        if (absent) *absent = NO;
        fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (fd < 0) {
            if (absent && errno == ENOENT) *absent = YES;
            return nil;
        }
        struct stat before, after, leaf;
        if (fstat(fd, &before) != 0 || !S_ISREG(before.st_mode) || before.st_size < 0 || before.st_size > 32 * 1024 * 1024) return nil;
        data = [NSMutableData dataWithLength:(NSUInteger)before.st_size];
        NSUInteger offset = 0;
        while (offset < data.length) {
            ssize_t count = read(fd, (uint8_t *)data.mutableBytes + offset, data.length - offset);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) return nil;
            offset += (NSUInteger)count;
        }
        if (fstat(fd, &after) != 0 || lstat(path.fileSystemRepresentation, &leaf) != 0 || !S_ISREG(leaf.st_mode) ||
            before.st_dev != after.st_dev || before.st_ino != after.st_ino || before.st_size != after.st_size ||
            before.st_dev != leaf.st_dev || before.st_ino != leaf.st_ino || before.st_size != leaf.st_size) return nil;
        record = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
        return [record isKindOfClass:NSDictionary.class] ? record : nil;
    } @catch (__unused NSException *exception) {
        return nil;
    } @finally { if (fd >= 0) close(fd);path=nil;data=nil;record=nil; }
}

static __thread BOOL gPXReadingActiveSelection;
NSString *PXActiveProfileID(void) {
    NSString *canonicalPath = nil, *legacyPath = nil, *profileID = nil;
    NSDictionary *currentInfo = nil, *legacyInfo = nil;
    BOOL previous = gPXReadingActiveSelection;
    int savedErrno = errno;
    @try {
        if (previous) return nil;
        gPXReadingActiveSelection = YES;
        BOOL absent = NO;
        canonicalPath = PXCurrentProfileInfoPath();
        currentInfo = PXReadProfileSelectionRecord(canonicalPath, &absent);
        // Presence is authoritative even when decoding/ID validation fails.
        if (!absent) return PXValidatedProfileID(currentInfo[@"ProfileId"]);
        legacyPath = PXLegacyActiveProfileInfoPath();
        legacyInfo = PXReadProfileSelectionRecord(legacyPath, NULL);
        profileID = PXValidatedProfileID(legacyInfo[@"ProfileId"]);
        if (!profileID.length) profileID = PXValidatedProfileID(legacyInfo[@"currentProfileId"]);
        // Do not return a legacy result if canonical appeared during the read.
        struct stat observed;
        if (lstat(canonicalPath.fileSystemRepresentation, &observed) == 0 || errno != ENOENT) return nil;
        return profileID;
    } @catch (__unused NSException *exception) {
        return nil;
    } @finally {
        canonicalPath=nil;legacyPath=nil;profileID=nil;currentInfo=nil;legacyInfo=nil;
        gPXReadingActiveSelection = previous;errno = savedErrno;
    }
}

NSString *PXProfileRootPath(NSString *profileID) {
    NSString *validated = PXValidatedProfileID(profileID);
    return validated.length ? [PXProfilesPath() stringByAppendingPathComponent:validated] : nil;
}

NSString *PXProfileIdentityPath(NSString *profileID) {
    NSString *root = PXProfileRootPath(profileID);
    return root.length ? [root stringByAppendingPathComponent:@"identity"] : nil;
}

NSString *PXProfileDeviceIDsPath(NSString *profileID) {
    NSString *identity = PXProfileIdentityPath(profileID);
    return identity.length ? [identity stringByAppendingPathComponent:@"device_ids.plist"] : nil;
}

NSString *PXActiveProfileRootPath(void) {
    return PXProfileRootPath(PXActiveProfileID());
}

NSString *PXActiveProfileIdentityPath(void) {
    return PXProfileIdentityPath(PXActiveProfileID());
}

NSString *PXActiveProfileDeviceIDsPath(void) {
    return PXProfileDeviceIDsPath(PXActiveProfileID());
}

NSString *PXTLinkIOSSettingsPath(void) {
    return [PXPreferencesPath() stringByAppendingPathComponent:@"com.hydra.tlinkios.settings.plist"];
}

NSString *PXGlobalScopePath(void) {
    return [PXPreferencesPath() stringByAppendingPathComponent:@"com.hydra.tlinkios.global_scope.plist"];
}

NSString *PXSecuritySettingsPath(void) {
    return [PXPreferencesPath() stringByAppendingPathComponent:@"com.weaponx.securitySettings.plist"];
}

NSString *PXProfileIndicatorPositionPath(void) {
    return [PXWeaponXBasePath() stringByAppendingPathComponent:@"indicator_position.plist"];
}

void PXPostSettingsChangedNotification(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.hydra.tlinkios.settings.changed"),
                                         NULL,
                                         NULL,
                                         true);
}
