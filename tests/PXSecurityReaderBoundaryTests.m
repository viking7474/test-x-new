#import <Foundation/Foundation.h>
#import "PXSecuritySettingsStore.h"
#import "PXRuntimeSourceStore.h"
#import "PXRuntimeSnapshot.h"
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdio.h>

static NSUInteger checks,failures,diskReads,defaultsCreated,defaultsReads,captures,pathReads;
static NSString *root,*securityPath,*bundleID;
static NSMutableDictionary *legacyValues;
static PXRuntimeReadSnapshot *runtimeView;
static BOOL failDisk,throwDisk,throwDefaults,throwRole;
static void (^duringDisk)(void),(^duringDefaults)(void),(^duringCapture)(void),(^duringRole)(void);
#define CHECK(value,message) do { checks++;if (!(value)) { failures++;fprintf(stderr,"FAIL: %s\n",message); } } while (0)
static void Raise(void) { [NSException raise:@"fixture" format:@"security reader boundary"]; }
NSString *PXSecuritySettingsPath(void) { pathReads++;return securityPath; }
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static NSString *PXFixtureBundleID(void) {
    void (^callback)(void)=duringRole;duringRole=nil;if (callback) callback();if (throwRole) Raise();return bundleID;
}
#endif
PXRuntimeReadSnapshot *PXCaptureRuntimeSnapshot(void) {
    PXRuntimeReadSnapshot *view=runtimeView;captures++;
    void (^callback)(void)=duringCapture;duringCapture=nil;
    @try { if (callback) callback();return view; } @finally { view=nil;callback=nil; }
}
static NSDictionary *PXFixtureDiskRead(NSString *path,NSError **error) {
    void (^callback)(void)=duringDisk;duringDisk=nil;diskReads++;
    @try {
        if (callback) callback();if (throwDisk) Raise();
        if (failDisk) { if (error) *error=[NSError errorWithDomain:NSPOSIXErrorDomain code:EACCES userInfo:nil];return nil; }
        return PXReadRuntimeSourceDictionary(path,error);
    } @finally { path=nil;callback=nil; }
}
@interface PXSecurityReaderDefaults : NSObject
- (instancetype)initWithSuiteName:(NSString *)suite;
- (id)objectForKey:(NSString *)key;
@end
@implementation PXSecurityReaderDefaults
- (instancetype)initWithSuiteName:(NSString *)suite {
    if ((self=[super init])) { defaultsCreated++;CHECK([suite isEqual:@"com.weaponx.securitySettings"],"reader preserves the one historical fallback suite"); }return self;
}
- (id)objectForKey:(NSString *)key {
    void (^callback)(void)=duringDefaults;duringDefaults=nil;defaultsReads++;
    @try { if (callback) callback();if (throwDefaults) Raise();return legacyValues[key]; }
    @finally { key=nil;callback=nil; }
}
@end
#define NSUserDefaults PXSecurityReaderDefaults
#define PXReadRuntimeSourceDictionary PXFixtureDiskRead
#include "PXSecurityReaders.inc"
#undef NSUserDefaults
#undef PXReadRuntimeSourceDictionary

static BOOL Save(id payload) {
    NSData *data=[NSPropertyListSerialization dataWithPropertyList:payload format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    return data && [data writeToFile:securityPath atomically:YES];
}
static void RemoveSource(void) { [NSFileManager.defaultManager removeItemAtPath:securityPath error:NULL]; }
static id PreviousLiveFallback(NSString *key) {
    NSDictionary *disk=[NSDictionary dictionaryWithContentsOfFile:securityPath];
    id value=disk[key];return value!=nil?value:legacyValues[key];
}
static void Reset(void) {
    failDisk=throwDisk=throwDefaults=throwRole=NO;
    duringDisk=nil;duringDefaults=nil;duringCapture=nil;duringRole=nil;
    diskReads=defaultsCreated=defaultsReads=captures=pathReads=0;
    bundleID=@"com.hydra.tlinkios";runtimeView=nil;legacyValues=[NSMutableDictionary dictionary];
    gPXReadingSecuritySetting=NO;gPXConvertingSecurityScalar=NO;
}
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
static PXRuntimeReadSnapshot *View(NSDictionary *settings) {
    return [[PXRuntimeReadSnapshot alloc] initWithPropertyList:@{ @"schemaVersion":@1,@"securitySettings":settings } readerGeneration:1];
}
#endif
static void TestCanonicalAndFallback(void) {
    Reset();RemoveSource();legacyValues[@"enabled"]=@YES;
    CHECK(PXReadSecurityBool(@"enabled",NO) && diskReads==1 && defaultsReads==1,"absent source retains legacy suite fallback");
    CHECK(Save(@{}),"valid empty security dictionary seeded");Reset();legacyValues[@"enabled"]=@YES;
    CHECK(PXReadSecurityBool(@"enabled",NO) && defaultsReads==1,"valid dictionary missing key retains legacy fallback");
    CHECK(Save(@{ @"enabled":@NO,@"integer":@"17",@"list":@[@"value"] }),"canonical security fields seeded");Reset();legacyValues[@"enabled"]=@YES;
    CHECK(!PXReadSecurityBool(@"enabled",YES) && defaultsCreated==0,"explicit canonical false wins over stale legacy true");
    CHECK(PXReadSecurityInteger(@"integer",0)==17 && [PXReadSecuritySetting(@"list") isEqual:@[@"value"]],"canonical numbers strings and collection fields retain their policies");
    CHECK(Save(@{ @"enabled":@[],@"integer":@{} }),"typed-invalid canonical fields seeded");Reset();legacyValues[@"enabled"]=@YES;legacyValues[@"integer"]=@99;
    CHECK(!PXReadSecurityBool(@"enabled",NO) && PXReadSecurityBool(@"enabled",YES) && PXReadSecurityInteger(@"integer",23)==23 && defaultsReads==0,"present invalid scalar uses caller default without consulting a legacy value");
    for (id payload in @[@[@"wrong-root"],@"wrong-root"]) {
        CHECK(Save(payload),"wrong-root security source seeded");Reset();legacyValues[@"enabled"]=@YES;
        CHECK(!PXReadSecuritySetting(@"enabled") && !PXReadSecurityBool(@"enabled",NO) && defaultsReads==0,"malformed canonical root cannot revive legacy enablement");
    }
    CHECK([[@"not a property list" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:securityPath atomically:YES],"corrupt security source seeded");Reset();legacyValues[@"enabled"]=@YES;
    CHECK([PreviousLiveFallback(@"enabled") boolValue] && !PXReadSecurityBool(@"enabled",NO) && defaultsReads==0,"old live fallback revives stale enablement while the corrected reader rejects corrupt source");
    CHECK(!PXReadSecuritySetting(@"enabled") && defaultsCreated==0,"corrupt bytes reject before defaults construction");
    CHECK([NSData.data writeToFile:securityPath atomically:YES],"empty security bytes seeded");Reset();legacyValues[@"enabled"]=@YES;
    CHECK(!PXReadSecurityBool(@"enabled",NO) && defaultsReads==0,"empty source is an error while an empty dictionary is compatible");
    CHECK(Save(@{}),"security source restored");Reset();legacyValues[@"enabled"]=@YES;failDisk=YES;
    CHECK(!PXReadSecurityBool(@"enabled",NO) && defaultsReads==0,"permission or read error does not mean missing preference");
    Reset();throwDisk=YES;errno=ERANGE;
    CHECK(!PXReadSecuritySetting(@"enabled") && !gPXReadingSecuritySetting && defaultsReads==0 && errno==ERANGE,"optional disk exception restores guard and errno without fallback");
    Reset();throwDefaults=YES;errno=EDOM;
    CHECK(!PXReadSecurityBool(@"enabled",NO) && !gPXReadingSecuritySetting && !gPXConvertingSecurityScalar && errno==EDOM,"defaults exception is contained with both guards restored");
    Reset();RemoveSource();
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:securityPath withIntermediateDirectories:NO attributes:nil error:NULL],"security directory leaf fixture created");
    CHECK(!PXReadSecuritySetting(@"enabled") && defaultsCreated==0,"nonregular source does not fall through to defaults");RemoveSource();
    NSString *target=[root stringByAppendingPathComponent:@"target.plist"];
    CHECK([@{} writeToFile:target atomically:YES] && symlink(target.fileSystemRepresentation,securityPath.fileSystemRepresentation)==0,"security symlink fixture created");
    CHECK(!PXReadSecuritySetting(@"enabled") && defaultsCreated==0,"symlink source follows existing decoder rejection contract");RemoveSource();
    int fd=open(securityPath.fileSystemRepresentation,O_CREAT|O_WRONLY,0600);
    CHECK(fd>=0 && ftruncate(fd,64*1024*1024+1)==0,"oversized sparse security source seeded");if(fd>=0)close(fd);
    CHECK(!PXReadSecuritySetting(@"enabled") && defaultsCreated==0,"source decoder bound rejects oversized input without legacy fallback");
}
static void TestFrozenKeyAndReentry(void) {
    Reset();RemoveSource();CHECK(Save(@{ @"first":@"one",@"second":@"two" }),"frozen key source seeded");
    NSMutableString *key=[@"first" mutableCopy];duringDisk=^{ [key setString:@"second"]; };
    CHECK([PXReadSecuritySetting(key) isEqual:@"one"] && [key isEqual:@"second"],"reader freezes caller key before disk dependency callbacks");
    Reset();RemoveSource();legacyValues[@"first"]=@"one";legacyValues[@"second"]=@"two";[key setString:@"first"];
    duringDefaults=^{ [key setString:@"second"]; };
    CHECK([PXReadSecuritySetting(key) isEqual:@"one"],"frozen key also spans compatibility defaults callbacks");
    Reset();CHECK(Save(@{ @"enabled":@YES }),"reentry source seeded");
    duringDisk=^{ NSUInteger count=diskReads;CHECK(!PXReadSecuritySetting(@"enabled") && count==diskReads,"raw reader reentry is bounded without nested I/O"); };
    CHECK(PXReadSecurityBool(@"enabled",NO) && diskReads==1 && !gPXReadingSecuritySetting && !gPXConvertingSecurityScalar,"outer scalar read survives raw backend reentry");
    Reset();for (id invalid in @[@42,@[],@"",NSNull.null]) CHECK(!PXReadSecuritySetting(invalid) && diskReads==0 && defaultsReads==0,"invalid keys never reach a source provider");
    gPXReadingSecuritySetting=YES;CHECK(!PXReadSecuritySetting(@"enabled") && gPXReadingSecuritySetting,"nested raw read preserves a true outer guard");gPXReadingSecuritySetting=NO;
    gPXConvertingSecurityScalar=YES;CHECK(PXReadSecurityBool(@"enabled",YES) && PXReadSecurityInteger(@"enabled",-7)==-7 && diskReads==0 && gPXConvertingSecurityScalar,"nested scalar read preserves its outer conversion guard and defaults");gPXConvertingSecurityScalar=NO;
}
@interface PXFaultingSecurityScalar : NSObject
@property BOOL throws;
@property (copy) void (^callback)(void);
- (BOOL)boolValue;
- (NSInteger)integerValue;
@end
@implementation PXFaultingSecurityScalar
- (BOOL)isKindOfClass:(Class)cls { return cls==NSNumber.class || [super isKindOfClass:cls]; }
- (BOOL)boolValue { if(self.callback)self.callback();if(self.throws)Raise();return YES; }
- (NSInteger)integerValue { if(self.callback)self.callback();if(self.throws)Raise();return 41; }
@end
static void TestScalarFaults(void) {
    Reset();RemoveSource();PXFaultingSecurityScalar *scalar=[PXFaultingSecurityScalar new];scalar.throws=YES;legacyValues[@"scalar"]=scalar;
    CHECK(!PXReadSecurityBool(@"scalar",NO) && PXReadSecurityBool(@"scalar",YES) && PXReadSecurityInteger(@"scalar",-3)==-3 && !gPXConvertingSecurityScalar,"optional scalar conversion faults return each caller default and restore TLS");
    scalar.throws=NO;scalar.callback=^{ NSUInteger reads=diskReads;CHECK(!PXReadSecurityBool(@"scalar",NO) && PXReadSecurityInteger(@"scalar",-8)==-8 && reads==diskReads,"recursive scalar conversion cannot recurse into another backend read"); };
    CHECK(PXReadSecurityBool(@"scalar",NO) && PXReadSecurityInteger(@"scalar",0)==41,"outer conversions retain legacy scalar results after nested bypass");scalar.callback=nil;
    for (id value in @[@0,@1,@(-2),@"YES",@"0",@"42",@"invalid"]) {
        legacyValues[@"scalar"]=value;
        CHECK(PXReadSecurityBool(@"scalar",NO)==[value boolValue] && PXReadSecurityInteger(@"scalar",19)==[value integerValue],"normal NSNumber and NSString conversions are unchanged");
    }
    __weak id weakScalar=nil;
    @autoreleasepool {
        PXFaultingSecurityScalar *owned=[PXFaultingSecurityScalar new];weakScalar=owned;owned.throws=YES;legacyValues[@"scalar"]=owned;
        CHECK(PXReadSecurityInteger(@"scalar",-17)==-17,"failed conversion lifetime control uses caller default");
        [legacyValues removeAllObjects];owned=nil;
    }
    CHECK(!weakScalar,"selected failed conversion value releases after backend and pool release");
}
static void TestCapturedBranch(void) {
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    Reset();bundleID=@"fixture.target";runtimeView=View(@{ @"enabled":@NO,@"integer":@17 });legacyValues[@"enabled"]=@YES;failDisk=YES;
    CHECK(!PXReadSecurityBool(@"enabled",YES) && PXReadSecurityInteger(@"integer",0)==17 && captures==2 && diskReads==0 && pathReads==0 && defaultsCreated==0,"RootHide injected readers use captured values with no live fallback or path work");
    runtimeView=nil;
    CHECK(!PXReadSecuritySetting(@"enabled") && diskReads==0 && defaultsReads==0,"pending captured view cannot fall through to live enablement");
    runtimeView=View(@{});CHECK(PXReadSecurityBool(@"missing",YES) && defaultsCreated==0,"captured missing key keeps caller default without legacy lookup");
    runtimeView=View(@{ @"first":@"captured-one",@"second":@"captured-two" });NSMutableString *key=[@"first" mutableCopy];
    duringCapture=^{ [key setString:@"second"]; };
    CHECK([PXReadSecuritySetting(key) isEqual:@"captured-one"],"key snapshot also spans captured-provider callbacks");
    duringRole=^{ NSUInteger prior=captures;CHECK(!PXReadSecuritySetting(@"first") && captures==prior,"role dependency reentry cannot recursively acquire a view"); };
    CHECK([PXReadSecuritySetting(@"first") isEqual:@"captured-one"],"outer captured read survives role reentry");
    throwRole=YES;CHECK(!PXReadSecuritySetting(@"first") && !gPXReadingSecuritySetting,"role exception is contained without live fallback");throwRole=NO;
    __weak PXRuntimeReadSnapshot *weakView=nil;id value=nil;
    @autoreleasepool {
        runtimeView=View(@{ @"payload":[NSMutableData dataWithLength:31] });weakView=runtimeView;value=PXReadSecuritySetting(@"payload");runtimeView=nil;
    }
    CHECK(!weakView && [value length]==31,"captured field survives return without retaining the whole view");value=nil;
#endif
}
int main(void) {
    @autoreleasepool {
        root=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        CHECK([NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:NULL],"disposable security reader root created");securityPath=[root stringByAppendingPathComponent:@"security.plist"];
        TestCanonicalAndFallback();TestFrozenKeyAndReentry();TestScalarFaults();TestCapturedBranch();Reset();
        CHECK([NSFileManager.defaultManager removeItemAtPath:root error:NULL],"disposable security reader root removed");root=nil;securityPath=nil;
        fprintf(stdout,"Security reader boundaries: %lu/%lu checks passed\n",(unsigned long)(checks-failures),(unsigned long)checks);
    }
    return failures?1:0;
}
