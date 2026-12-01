#import <Foundation/Foundation.h>
#import "PXPaths.h"
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>

static NSUInteger checks,failures,canonicalOpens,legacyOpens,reads,opens,closes;
static NSString *libraryRoot;
static BOOL denyCanonical,denyLegacy,failRead,emptyRead,interruptRead,shortRead,failStat,throwOpen;
static void (^duringOpen)(void), (^duringRead)(void);
#define CHECK(value, message) do { checks++;if (!(value)) { failures++;fprintf(stderr,"FAIL: %s\n",message); } } while (0)
NSString *PXMobileLibraryPath(void) { return libraryRoot; }
static BOOL IsPath(const char *path,NSString *target) { return path && strcmp(path,target.fileSystemRepresentation)==0; }
static int PXFixtureOpen(const char *path,int flags) {
    BOOL canonical=IsPath(path,PXCurrentProfileInfoPath()),legacy=IsPath(path,PXLegacyActiveProfileInfoPath());
    if (canonical) canonicalOpens++;if (legacy) legacyOpens++;
    void (^callback)(void)=duringOpen;duringOpen=nil;if (callback) callback();
    if (throwOpen) [NSException raise:@"fixture" format:@"open boundary"];
    if ((canonical && denyCanonical) || (legacy && denyLegacy)) { errno=EACCES;return -1; }
    int fd=open(path,flags);if (fd>=0) opens++;return fd;
}
static ssize_t PXFixtureRead(int fd,void *buffer,size_t count) {
    reads++;void (^callback)(void)=duringRead;duringRead=nil;if (callback) callback();
    if (interruptRead) { interruptRead=NO;errno=EINTR;return -1; }
    if (failRead) { errno=EIO;return -1; }
    if (emptyRead) return 0;
    return read(fd,buffer,shortRead?MIN((size_t)7,count):count);
}
static int PXFixtureFstat(int fd,struct stat *state) { if (failStat) { errno=EIO;return -1; }return fstat(fd,state); }
static int PXFixtureClose(int fd) { closes++;return close(fd); }
#define open PXFixtureOpen
#define read PXFixtureRead
#define fstat PXFixtureFstat
#define close PXFixtureClose
#include "PXActiveProfilePaths.inc"
#undef open
#undef read
#undef fstat
#undef close

static void ResetFaults(void) {
    denyCanonical=denyLegacy=failRead=emptyRead=interruptRead=shortRead=failStat=throwOpen=NO;
    duringOpen=nil;duringRead=nil;canonicalOpens=legacyOpens=reads=opens=closes=0;
}
static void Remove(NSString *path) { [NSFileManager.defaultManager removeItemAtPath:path error:NULL]; }
static BOOL Save(id value,NSString *path) {
    NSData *data=[NSPropertyListSerialization dataWithPropertyList:value format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    return data && [data writeToFile:path atomically:YES];
}
static void Seed(void) {
    ResetFaults();Remove(PXCurrentProfileInfoPath());Remove(PXLegacyActiveProfileInfoPath());
    CHECK(Save(@{ @"ProfileId":@"new" },PXCurrentProfileInfoPath()),"canonical selection fixture seeded");
    CHECK(Save(@{ @"ProfileId":@"old" },PXLegacyActiveProfileInfoPath()),"legacy selection fixture seeded");
}
static void AssertDenied(const char *reason) {
    errno=EDOM;CHECK(PXActiveProfileID()==nil && legacyOpens==0 && errno==EDOM,reason);
    CHECK(opens==closes,"denied selection closes every opened descriptor");
}
static NSString *BaselineFallback(void) {
    // The previous reader's precedence, for a differential regression case.
    NSDictionary *current=[NSDictionary dictionaryWithContentsOfFile:PXCurrentProfileInfoPath()];
    NSString *profileID=PXValidatedProfileID(current[@"ProfileId"]);
    if (profileID.length) return profileID;
    NSDictionary *legacy=[NSDictionary dictionaryWithContentsOfFile:PXLegacyActiveProfileInfoPath()];
    profileID=PXValidatedProfileID(legacy[@"ProfileId"]);
    if (!profileID.length) profileID=PXValidatedProfileID(legacy[@"currentProfileId"]);
    return profileID;
}
static void TestPrecedence(void) {
    Seed();CHECK([PXActiveProfileID() isEqual:@"new"] && legacyOpens==0,"valid canonical ID wins without reading legacy");
    Remove(PXCurrentProfileInfoPath());ResetFaults();
    CHECK([PXActiveProfileID() isEqual:@"old"] && legacyOpens==1,"only absent canonical permits legacy ProfileId");
    CHECK(Save(@{ @"currentProfileId":@"legacy-alias" },PXLegacyActiveProfileInfoPath()),"legacy alias fixture seeded");ResetFaults();
    CHECK([PXActiveProfileID() isEqual:@"legacy-alias"],"missing canonical retains legacy lowercase alias support");
    Remove(PXLegacyActiveProfileInfoPath());ResetFaults();CHECK(PXActiveProfileID()==nil,"no selection stays absent without defaults guessing");
    Seed();CHECK(Save(@{ @"ProfileId":@"Unknown" },PXCurrentProfileInfoPath()),"differential regression canonical fixture seeded");ResetFaults();
    CHECK([BaselineFallback() isEqual:@"old"] && PXActiveProfileID()==nil && legacyOpens==0,"old precedence revives a legacy profile while the corrected reader denies present invalid canonical");
    for (id value in @[@{},@{ @"ProfileId":@"Unknown" },@{ @"ProfileId":@42 },@{ @"ProfileId":@"../escape" },@[@"wrong-root"]]) {
        Seed();CHECK(Save(value,PXCurrentProfileInfoPath()),"malformed canonical plist fixture seeded");ResetFaults();
        AssertDenied("present invalid canonical cannot resurrect the legacy profile");
    }
    Seed();CHECK([[@"broken plist" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:PXCurrentProfileInfoPath() atomically:YES],"corrupt canonical bytes seeded");ResetFaults();
    AssertDenied("undecodable canonical cannot resurrect the legacy profile");
    Seed();CHECK([NSData.data writeToFile:PXCurrentProfileInfoPath() atomically:YES],"empty canonical bytes seeded");ResetFaults();
    AssertDenied("present empty canonical cannot resurrect the legacy profile");
    Seed();denyCanonical=YES;AssertDenied("canonical access error is not absence");
    Seed();Remove(PXCurrentProfileInfoPath());denyLegacy=YES;
    CHECK(PXActiveProfileID()==nil && opens==closes,"unreadable legacy source returns nil without leaking descriptors");
    Seed();Remove(PXCurrentProfileInfoPath());
    CHECK(Save(@[@"wrong-root"],PXLegacyActiveProfileInfoPath()) && PXActiveProfileID()==nil,"wrong legacy root stays unavailable");
}
static void TestLeavesAndBounds(void) {
    Seed();Remove(PXCurrentProfileInfoPath());
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:PXCurrentProfileInfoPath() withIntermediateDirectories:NO attributes:nil error:NULL],"directory leaf fixture created");
    AssertDenied("canonical directory is not a missing selection");
    Seed();Remove(PXCurrentProfileInfoPath());
    CHECK(symlink(PXLegacyActiveProfileInfoPath().fileSystemRepresentation,PXCurrentProfileInfoPath().fileSystemRepresentation)==0,"canonical leaf symlink fixture created");
    AssertDenied("canonical leaf symlink cannot redirect selection reads");
    Seed();Remove(PXCurrentProfileInfoPath());
    CHECK(mkfifo(PXCurrentProfileInfoPath().fileSystemRepresentation,0600)==0,"nonregular FIFO fixture created");
    AssertDenied("nonregular canonical read rejects without waiting for a FIFO writer");
    Seed();int fd=open(PXCurrentProfileInfoPath().fileSystemRepresentation,O_WRONLY|O_TRUNC);
    CHECK(fd>=0 && ftruncate(fd,32*1024*1024+1)==0,"oversized sparse canonical fixture created");if (fd>=0) close(fd);
    ResetFaults();AssertDenied("oversized canonical record cannot select legacy");CHECK(reads==0,"size rejection precedes payload allocation and read");
}
static void TestIOAndReentry(void) {
    Seed();shortRead=YES;interruptRead=YES;errno=ERANGE;
    CHECK([PXActiveProfileID() isEqual:@"new"] && reads>2 && opens==closes && errno==ERANGE,"short reads and EINTR preserve the complete canonical record and caller errno");
    Seed();failRead=YES;AssertDenied("canonical read error does not enable legacy fallback");
    Seed();emptyRead=YES;AssertDenied("premature EOF does not enable legacy fallback");
    Seed();failStat=YES;AssertDenied("descriptor validation error does not enable legacy fallback");
    Seed();throwOpen=YES;AssertDenied("optional reader exception preserves TLS errno and no-fallback policy");
    throwOpen=NO;CHECK([PXActiveProfileID() isEqual:@"new"],"reader recovers after an exceptional boundary");
    Seed();duringOpen=^{ NSUInteger count=canonicalOpens;CHECK(PXActiveProfileID()==nil && canonicalOpens==count,"same-thread reader reentry returns nil without recursive I/O"); };
    CHECK([PXActiveProfileID() isEqual:@"new"],"outer read survives a recursive dependency");
    Seed();duringRead=^{ CHECK(Save(@{ @"ProfileId":@"replacement" },PXCurrentProfileInfoPath()),"canonical inode replacement injected"); };
    AssertDenied("canonical replacement during descriptor read cannot select a stale record or legacy");
    ResetFaults();CHECK([PXActiveProfileID() isEqual:@"replacement"],"fresh operation can adopt the replacement canonical record");
    Seed();Remove(PXCurrentProfileInfoPath());duringRead=^{ CHECK(Save(@{ @"ProfileId":@"arrived" },PXCurrentProfileInfoPath()),"canonical appearance during legacy read injected"); };
    CHECK(PXActiveProfileID()==nil && opens==closes,"legacy candidate is discarded when canonical appears during the read");
    ResetFaults();CHECK([PXActiveProfileID() isEqual:@"arrived"],"next operation reads newly present canonical");
}
static void TestIDsAndPathPropagation(void) {
    for (id raw in @[@"0",@"profile_0",@"A01",@"a b",@"hồ sơ",@"  trimmed\n"]) CHECK(PXValidatedProfileID(raw)!=nil,"legacy legal profile ID language remains supported");
    for (id raw in @[@"",@"..",@".",@"unknown",@"a/b",@"a\\b",@42,@[]]) CHECK(PXValidatedProfileID(raw)==nil,"unsafe or malformed profile ID remains rejected");
    NSString *longID=[@"x" stringByPaddingToLength:129 withString:@"x" startingAtIndex:0];CHECK(PXValidatedProfileID(longID)==nil,"profile ID length boundary stays 128");
    unichar chars[]={'a',0,'b'};NSString *nulID=[NSString stringWithCharacters:chars length:3];
    CHECK(!PXValidatedProfileID(nulID) && !PXProfileRootPath(nulID) && !PXProfileIdentityPath(nulID) && !PXProfileDeviceIDsPath(nulID),"embedded NUL is rejected before a C filesystem boundary");
    NSMutableString *input=[@"mutable" mutableCopy];NSString *frozen=PXValidatedProfileID(input);[input setString:@"changed"];
    CHECK([frozen isEqual:@"mutable"],"validated profile ID is detached from a mutable caller string");
    Seed();CHECK(Save(@{ @"ProfileId":nulID },PXCurrentProfileInfoPath()),"NUL ID source fixture seeded");ResetFaults();AssertDenied("invalid canonical NUL ID cannot fall back to legacy");
    Seed();CHECK(Save(@{ @"ProfileId":@"Unknown" },PXCurrentProfileInfoPath()),"invalid canonical propagation fixture seeded");ResetFaults();
    CHECK(!PXActiveProfileRootPath() && !PXActiveProfileIdentityPath() && !PXActiveProfileDeviceIDsPath() && legacyOpens==0,"active path helpers propagate unavailable canonical without targeting old profile");
    Seed();NSData *before=[NSData dataWithContentsOfFile:PXCurrentProfileInfoPath()];
    CHECK([PXActiveProfileDeviceIDsPath() hasSuffix:@"/new/identity/device_ids.plist"] && [before isEqual:[NSData dataWithContentsOfFile:PXCurrentProfileInfoPath()]],"valid active path builders retain spelling and never rewrite selection bytes");
    CHECK(opens==closes,"normal path builders release every selection descriptor");
}
int main(void) {
    @autoreleasepool {
        libraryRoot=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        CHECK([NSFileManager.defaultManager createDirectoryAtPath:PXProfilesPath() withIntermediateDirectories:YES attributes:nil error:NULL],"disposable profiles root created");
        TestPrecedence();TestLeavesAndBounds();TestIOAndReentry();TestIDsAndPathPropagation();ResetFaults();
        CHECK([NSFileManager.defaultManager removeItemAtPath:libraryRoot error:NULL],"disposable selection fixtures removed");libraryRoot=nil;
        fprintf(stdout,"Active-profile reader: %lu/%lu checks passed\n",(unsigned long)(checks-failures),(unsigned long)checks);
    }
    return failures?1:0;
}
