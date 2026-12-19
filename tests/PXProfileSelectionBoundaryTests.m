#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import "PXPaths.h"
#import "PXRuntimeSourceStore.h"
#import "PXRuntimeProfileSelection.h"
#import "PXProfileLifecycleLease.h"
#import "PXProfileDeletionJournal.h"
#include <unistd.h>
#include <stdio.h>

static NSUInteger checks, failures, mirrors;
static NSString *root;
static PXRuntimeSourceStore *store;
static void (^duringLegacyCheck)(void), (^duringDirectoryCheck)(void);
static BOOL denyLegacy;
#define CHECK(value, message) do { checks++;if (!(value)) { failures++;fprintf(stderr,"FAIL: %s\n",message); } } while (0)
static NSString *Path(NSString *base, NSString *leaf) { return [base stringByAppendingPathComponent:leaf]; }
NSString *PXProfilesPath(void) { return Path(root,@"profiles"); }
NSString *PXCurrentProfileInfoPath(void) { return Path(root,@"canonical.plist"); }
NSString *PXLegacyActiveProfileInfoPath(void) { return Path(root,@"legacy.plist"); }
NSString *PXProfileDeletionJournalPath(void) { return Path(root,@"deletion.plist"); }
NSString *PXProfileIdentityPath(NSString *profileID) { return Path(Path(PXProfilesPath(),profileID),@"identity"); }
#include "PXSelectionValidator.inc"
BOOL PXPerformRuntimeSourceWrite(BOOL (^body)(PXRuntimeSourceTransaction *,NSError **),NSError **error) {
    return [store performWrite:body error:error];
}
BOOL PXPerformStandaloneRuntimeSourceWrite(BOOL (^body)(PXRuntimeSourceTransaction *,NSError **),NSError **error) {
    return [store performStandaloneWrite:body error:error];
}
@interface Profile : NSObject
@property (nonatomic,strong) NSString *profileId;
@property (nonatomic,strong) NSString *name;
@property (nonatomic,strong) NSString *shortDescription;
@end
@implementation Profile
@end
@interface PXSelectionFiles : NSFileManager
@end
@implementation PXSelectionFiles
- (BOOL)fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)directory {
    void (^callback)(void)=duringDirectoryCheck;duringDirectoryCheck=nil;
    if (callback) callback();return [super fileExistsAtPath:path isDirectory:directory];
}
@end
@interface PXSelectionManager : NSObject
@property (nonatomic,strong) NSString *profilesDirectory;
@property (nonatomic,strong) NSFileManager *fileManager;
- (void)mirrorCurrentProfileID:(NSString *)profileID;
#include "PXSelectionDeclarations.inc"
@end
static NSDictionary *Load(NSString *path) { return [NSDictionary dictionaryWithContentsOfFile:path] ?: @{}; }
@implementation PXSelectionManager
- (void)mirrorCurrentProfileID:(NSString *)profileID {
    mirrors++;
    CHECK([Load(PXCurrentProfileInfoPath())[@"ProfileId"] isEqual:profileID] &&
          [Load(PXLegacyActiveProfileInfoPath())[@"ProfileId"] isEqual:profileID],"mirror sees acknowledged canonical and legacy selection");
    CHECK([store capture:^NSDictionary *(NSError **error) { (void)error;return @{}; } error:NULL]!=nil,"mirror runs outside the source gate");
}
#include "PXSelectionMethods.inc"
@end
static NSDictionary *Snapshot(void) {
    return [store capture:^NSDictionary *(NSError **error) {
        (void)error;NSMutableDictionary *result=[NSMutableDictionary dictionary];
        for (NSString *path in @[PXCurrentProfileInfoPath(),PXLegacyActiveProfileInfoPath(),Path(root,@"other.plist"),Path(Path(root,@"control"),@"commit.plist")]) {
            BOOL exists=[NSFileManager.defaultManager fileExistsAtPath:path];
            result[path]=@{ @"exists":@(exists),@"bytes":[NSData dataWithContentsOfFile:path] ?: NSData.data };
        }
        return result;
    } error:NULL];
}
static Profile *MakeProfile(NSString *profileID) {
    Profile *profile=[Profile new];profile.profileId=profileID;profile.name=@"name";profile.shortDescription=@"description";return profile;
}
static void Setup(void) {
    store=nil;duringLegacyCheck=nil;duringDirectoryCheck=nil;denyLegacy=NO;mirrors=0;
    root=Path(NSTemporaryDirectory(),NSUUID.UUID.UUIDString);
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:PXProfileIdentityPath(@"a") withIntermediateDirectories:YES attributes:nil error:NULL],"selection fixture namespace created");
    NSError *error=nil;
    store=[[PXRuntimeSourceStore alloc] initWithDirectory:Path(root,@"control") owner:geteuid() group:getegid() allowsPath:^BOOL(NSString *path) {
        if (![path hasPrefix:[root stringByAppendingString:@"/"]] || [path hasPrefix:Path(root,@"control/")]) return NO;
        if ([path isEqual:PXLegacyActiveProfileInfoPath()]) {
            void (^callback)(void)=duringLegacyCheck;duringLegacyCheck=nil;if (callback) callback();
            if (denyLegacy) return NO;
        }
        return [path hasSuffix:@".plist"];
    } error:&error];
    CHECK(store && !error,"selection fixture uses the real source store");
}
static PXSelectionManager *Manager(void) {
    PXSelectionManager *manager=[PXSelectionManager new];manager.profilesDirectory=PXProfilesPath();manager.fileManager=[PXSelectionFiles new];return manager;
}
static void Teardown(void) {
    duringLegacyCheck=nil;duringDirectoryCheck=nil;store=nil;
    CHECK([NSFileManager.defaultManager removeItemAtPath:root error:NULL],"selection fixture disposable namespace removed");root=nil;
}
static void TestFrozenPair(void) {
    Setup();
    NSMutableString *label=[@"before" mutableCopy];NSMutableArray *nested=[NSMutableArray arrayWithObject:@"before"];
    NSMutableDictionary *input=[@{ @"ProfileId":@"a",@"ProfileName":label,@"extra":nested } mutableCopy];
    // Foundation class clusters cannot be probed for mutability with isKindOfClass:.
    // Keep an independent value oracle and change only caller-owned objects.
    NSDictionary *expected=@{ @"ProfileId":@"a",@"ProfileName":@"before",@"extra":@[@"before"] };
    NSError *captureError=nil;
    NSDictionary *captured=PXCopyRuntimeProfileSelectionRecord(input,&captureError);
    CHECK(captured && !captureError && [captured isEqual:expected],"direct selection capture preserves all input fields");
    duringLegacyCheck=^{ [label setString:@"after"];nested[0]=@"after";input[@"ProfileId"]=@"b"; };
    NSError *error=nil;
    BOOL ok=[store performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx,NSError **failure) {
        return PXStageRuntimeProfileSelection(tx,input,PXCurrentProfileInfoPath(),PXLegacyActiveProfileInfoPath(),failure);
    } error:&error];
    NSDictionary *canonical=Load(PXCurrentProfileInfoPath()),*legacy=Load(PXLegacyActiveProfileInfoPath());
    CHECK(ok && !error && [input[@"ProfileId"] isEqual:@"b"] &&
          [label isEqual:@"after"] && [nested[0] isEqual:@"after"] && [canonical isEqual:legacy],"caller mutation between staging calls cannot split the selection pair");
    CHECK([canonical[@"ProfileId"] isEqual:@"a"] && [canonical[@"ProfileName"] isEqual:@"before"] && [canonical[@"extra"][0] isEqual:@"before"],"frozen pair retains the complete admitted graph including unknown fields");
    CHECK([captured isEqual:expected],"direct selection capture is unchanged after caller mutates the dictionary, array and string");
    NSDictionary *before=Snapshot();CHECK(before!=nil,"selection byte and presence baseline captured");denyLegacy=YES;
    ok=[store performStandaloneWrite:^BOOL(PXRuntimeSourceTransaction *tx,NSError **failure) {
        return PXStageRuntimeProfileSelection(tx,@{ @"ProfileId":@"a",@"ProfileName":@"failure" },PXCurrentProfileInfoPath(),PXLegacyActiveProfileInfoPath(),failure);
    } error:&error];denyLegacy=NO;
    CHECK(!ok && error && [before isEqual:Snapshot()],"second selection staging failure preserves both prior files and marker");
    for (id bad in @[@{},@{ @"ProfileId":@"../escape" },@{ @"ProfileId":@" a " },@{ @"ProfileId":@"a",@"bad":NSNull.null }]) {
        error=nil;CHECK(!PXCopyRuntimeProfileSelectionRecord(bad,&error) && error && [before isEqual:Snapshot()],"malformed selection cannot stage or change source bytes");
    }
    __weak id weakInput=nil,weakPayload=nil;
    @autoreleasepool {
        NSObject *payload=[NSObject new];NSDictionary *bad=@{ @"ProfileId":@"a",@"payload":payload };
        weakInput=bad;weakPayload=payload;NSError *failure=nil;
        CHECK(!PXCopyRuntimeProfileSelectionRecord(bad,&failure) && failure,"non property-list selection fails before staging");
        bad=nil;payload=nil;
    }
    CHECK(!weakInput && !weakPayload,"failed selection capture releases selected input roots after pool drain");
    Teardown();
}
static void TestCompatibilityAdmission(void) {
    Setup();PXSelectionManager *manager=Manager();Profile *profile=MakeProfile(@"a");NSError *error=nil;
    NSDictionary *initial=@{ @"ProfileId":@"a",@"SelectionRevision":@"caller" };
    CHECK([manager persistProfileSelectionInfo:initial error:&error] && !error,"standalone compatibility selection acknowledges a committed pair");
    CHECK(![Load(PXCurrentProfileInfoPath())[@"SelectionRevision"] isEqual:@"caller"] && mirrors==0,"explicit compatibility writer keeps revision generation and no-mirror policy");
    CHECK([manager updateCurrentProfileInfoWithProfile:profile error:&error] && !error && mirrors==1,"standalone metadata update mirrors only after source acknowledgement");
    for (NSUInteger route=0;route<2;route++) for (NSUInteger swallow=0;swallow<2;swallow++) {
        NSDictionary *before=Snapshot();NSUInteger priorMirrors=mirrors;__block BOOL inner=YES;__block NSError *innerError=nil;
        error=nil;
        BOOL outer=[store performWrite:^BOOL(PXRuntimeSourceTransaction *tx,NSError **failure) {
            if (![tx setDictionary:@{ @"outer":@YES } atPath:Path(root,@"other.plist") error:failure]) return NO;
            inner=route ? [manager updateCurrentProfileInfoWithProfile:profile error:&innerError] : [manager persistProfileSelectionInfo:@{ @"ProfileId":@"a" } error:&innerError];
            return swallow ? YES : inner;
        } error:&error];
        CHECK(!outer && !inner && error && innerError && [innerError.domain isEqual:@"com.hydra.tlinkios.runtime-source"],"nested selection adapters reject uncommitted acknowledgement and poison swallowed failure");
        CHECK(mirrors==priorMirrors && [before isEqual:Snapshot()],"nested selection rejection preserves bytes presence marker and defaults effects");
    }
    NSDictionary *before=Snapshot();NSUInteger priorMirrors=mirrors;
    __block BOOL backgroundAccepted=YES;__block NSError *backgroundError=nil;dispatch_semaphore_t done=dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{ backgroundAccepted=[manager updateCurrentProfileInfoWithProfile:profile error:&backgroundError];dispatch_semaphore_signal(done); });
    long waited=dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC));
    CHECK(waited==0 && !backgroundAccepted && backgroundError.code==23 && mirrors==priorMirrors && [before isEqual:Snapshot()],"selection APIs reject a foreign thread without source or mirror effects");
    __attribute__((objc_precise_lifetime)) PXProfileLifecycleLease *lease=[PXProfileLifecycleLease acquireInDirectory:PXProfilesPath() error:&error];
    CHECK(lease && ![manager updateCurrentProfileInfoWithProfile:profile error:&error] && error.code==12 && [before isEqual:Snapshot()],"selection compatibility APIs preserve lifecycle busy admission");[lease invalidate];lease=nil;
    NSMutableDictionary *request=[@{ @"ProfileId":@"a",@"nested":[NSMutableArray arrayWithObject:@"before"] } mutableCopy];
    duringDirectoryCheck=^{ request[@"ProfileId"]=@"missing";[request[@"nested"] addObject:@"after"]; };
    CHECK([manager persistProfileSelectionInfo:request error:&error] && [Load(PXCurrentProfileInfoPath())[@"ProfileId"] isEqual:@"a"] && [Load(PXCurrentProfileInfoPath())[@"nested"] count]==1,"explicit selection freezes caller target and graph before directory callbacks");
    NSMutableString *name=[@"metadata-before" mutableCopy];profile.name=name;
    duringLegacyCheck=^{ duringLegacyCheck=^{ [name setString:@"metadata-after"]; }; };
    CHECK([manager updateCurrentProfileInfoWithProfile:profile error:&error] && [Load(PXCurrentProfileInfoPath()) isEqual:Load(PXLegacyActiveProfileInfoPath())],"metadata pair stays coherent when caller fields change during source validation");
    CHECK([name isEqual:@"metadata-after"] && [Load(PXCurrentProfileInfoPath())[@"ProfileName"] isEqual:@"metadata-before"],"metadata freezes mutable fields before source callbacks");
    CHECK([manager saveCentralProfileInfo:@{ @"ProfileId":@"a" }],"legacy BOOL wrapper keeps committed selection semantics");
    [manager updateCurrentProfileInfoWithProfile:profile];
    CHECK([Load(PXCurrentProfileInfoPath())[@"ProfileName"] isEqual:name],"legacy void metadata wrapper delegates to the acknowledged writer");
    Teardown();
    Setup();manager=Manager();profile=MakeProfile(@"a");before=Snapshot();priorMirrors=mirrors;
    error=nil;BOOL outer=[store performWrite:^BOOL(PXRuntimeSourceTransaction *tx,NSError **failure) {
        (void)tx;(void)failure;return [manager updateCurrentProfileInfoWithProfile:profile error:NULL];
    } error:&error];
    CHECK(!outer && error && mirrors==priorMirrors && [before isEqual:Snapshot()],"nested rejected metadata preserves originally absent selection files");
    Teardown();
}
int main(void) {
    @autoreleasepool { TestFrozenPair();TestCompatibilityAdmission();fprintf(stdout,"Selection boundaries: %lu/%lu checks passed\n",(unsigned long)(checks-failures),(unsigned long)checks); }
    return failures?1:0;
}
