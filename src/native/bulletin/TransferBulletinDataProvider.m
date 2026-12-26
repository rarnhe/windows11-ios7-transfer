#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <BulletinBoard/BBDataProvider.h>
#include <notify.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static NSString *const kTransferSectionID = @"com.local.transfer.bulletin";
static NSString *const kBaseDirPath = @"/var/mobile/Library/Transfer";
static NSString *const kNotifyPlistPath = @"/var/mobile/Library/Transfer/.notify.plist";
static NSString *const kBulletinsStorePath = @"/var/mobile/Library/Transfer/.bulletins.plist";
static NSString *const kDaemonLogPath = @"/var/mobile/Library/Transfer/daemon.log";
static const char *kNotifyUploadComplete = "com.local.transfer.notify";
static const char *kNotifyBBPluginActive = "com.local.transfer.bbplugin";
static NSString *const kLocalhostUrl = @"http://127.0.0.1:8787/";
static const NSUInteger kMaxStoredBulletins = 20;
static const off_t kMaxLogBytes = 2 * 1024 * 1024;

typedef void (*BBDataProviderAddBulletinFn)(id dataProvider, id bulletinRequest);
typedef void (*BBDataProviderAddBulletinForDestinationsFn)(id dataProvider, id bulletinRequest, unsigned long long destinations);

static void BBPluginLog(NSString *msg) {
    if (!msg) return;
    const char *cpath = [kDaemonLogPath UTF8String];
    if (!cpath) return;
    struct stat st;
    if (stat(cpath, &st) == 0 && st.st_size > kMaxLogBytes) {
        NSString *backup = [kDaemonLogPath stringByAppendingString:@".1"];
        rename(cpath, [backup UTF8String]);
    }
    FILE *fp = fopen(cpath, "a");
    if (!fp) return;
    time_t now = time(NULL);
    struct tm tmBuf;
    localtime_r(&now, &tmBuf);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmBuf);
    fprintf(fp, "%s [BBPlugin] %s\n", ts, [msg UTF8String] ?: "");
    fclose(fp);
}

static void EnsureBulletinBoardLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY);
    });
}

static NSString *PercentEncodeQueryValue(NSString *val) {
    if (!val || val.length == 0) return @"";
    NSData *utf8 = [val dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8 || utf8.length == 0) return @"";
    const unsigned char *bytes = (const unsigned char *)utf8.bytes;
    NSMutableString *out = [NSMutableString stringWithCapacity:utf8.length * 3];
    static const char hex[] = "0123456789ABCDEF";
    for (NSUInteger i = 0; i < utf8.length; i++) {
        unsigned char c = bytes[i];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
            c == '-' || c == '_' || c == '.' || c == '~') {
            [out appendFormat:@"%c", c];
        } else {
            [out appendFormat:@"%%%c%c", hex[(c >> 4) & 0x0f], hex[c & 0x0f]];
        }
    }
    return out;
}

static NSURL *BuildNotificationLaunchURL(NSString *album, NSString *message) {
    NSString *cleanAlbum = album ? [album stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (cleanAlbum.length > 0) {
        NSString *urlStr = [NSString stringWithFormat:@"photos-redirect://?transferAlbum=%@", PercentEncodeQueryValue(cleanAlbum)];
        NSURL *u = [NSURL URLWithString:urlStr];
        if (u) return u;
    }
    if (message && ([message rangeOfString:@"照片"].location != NSNotFound ||
                    [message rangeOfString:@"相簿"].location != NSNotFound)) {
        NSURL *u = [NSURL URLWithString:@"photos-redirect://"];
        if (u) return u;
    }
    return [NSURL URLWithString:kLocalhostUrl];
}

@interface TransferBulletinDataProvider : NSObject <BBDataProvider>
@property (nonatomic, strong) NSLock *recordsLock;
@property (nonatomic, strong) NSMutableArray *records;
@property (nonatomic, assign) int notifyWatchToken;
@property (nonatomic, assign) int activeStateToken;
@end

@implementation TransferBulletinDataProvider

- (instancetype)init {
    self = [super init];
    if (self) {
        EnsureBulletinBoardLoaded();
        _recordsLock = [[NSLock alloc] init];
        _records = [[NSMutableArray alloc] init];
        _notifyWatchToken = NOTIFY_TOKEN_INVALID;
        _activeStateToken = NOTIFY_TOKEN_INVALID;

        [self loadRecords];

        if (notify_register_check(kNotifyBBPluginActive, &_activeStateToken) == NOTIFY_STATUS_OK) {
            notify_set_state(_activeStateToken, 1);
            notify_post(kNotifyBBPluginActive);
        }

        __weak TransferBulletinDataProvider *weakSelf = self;
        notify_register_dispatch(kNotifyUploadComplete, &_notifyWatchToken, dispatch_get_main_queue(), ^(int token) {
            (void)token;
            TransferBulletinDataProvider *strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf handleIncomingUploadNotification];
            }
        });

        BBPluginLog(@"initialized");
    }
    return self;
}

- (void)dealloc {
    if (_notifyWatchToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(_notifyWatchToken);
        _notifyWatchToken = NOTIFY_TOKEN_INVALID;
    }
    if (_activeStateToken != NOTIFY_TOKEN_INVALID) {
        notify_set_state(_activeStateToken, 0);
        notify_cancel(_activeStateToken);
        _activeStateToken = NOTIFY_TOKEN_INVALID;
    }
}

- (void)loadRecords {
    NSArray *saved = [NSArray arrayWithContentsOfFile:kBulletinsStorePath];
    [self.recordsLock lock];
    [self.records removeAllObjects];
    if (saved && [saved isKindOfClass:[NSArray class]]) {
        for (id item in saved) {
            if ([item isKindOfClass:[NSDictionary class]]) {
                [self.records addObject:item];
            }
        }
    }
    [self.recordsLock unlock];
}

- (void)saveRecordsLocked {
    [[NSFileManager defaultManager] createDirectoryAtPath:kBaseDirPath
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [self.records writeToFile:kBulletinsStorePath atomically:YES];
}

- (NSString *)sectionIdentifier {
    return kTransferSectionID;
}

- (NSString *)sectionDisplayName {
    return @"Transfer";
}

- (BBSectionIcon *)sectionIcon {
    EnsureBulletinBoardLoaded();
    Class iconClass = objc_getClass("BBSectionIcon");
    Class variantClass = objc_getClass("BBSectionIconVariant");
    if (!iconClass || !variantClass) return nil;

    NSArray *paths = @[
        @"/Applications/Transfer.app/Icon-Small-40@2x.png",
        @"/Applications/Transfer.app/Icon-Small-40.png",
        @"/Applications/Transfer.app/Icon-76.png"
    ];
    NSData *iconData = nil;
    for (NSString *p in paths) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            iconData = [NSData dataWithContentsOfFile:p];
            if (iconData && iconData.length > 0) break;
        }
    }
    if (!iconData || iconData.length == 0) return nil;

    id icon = [[iconClass alloc] init];
    if (!icon) return nil;

    SEL varSel = NSSelectorFromString(@"variantWithFormat:imageData:");
    SEL addVarSel = NSSelectorFromString(@"addVariant:");
    if ([variantClass respondsToSelector:varSel] && [icon respondsToSelector:addVarSel]) {
        BOOL addedAny = NO;
        for (NSInteger fmt = 0; fmt <= 1; fmt++) {
            id variant = ((id (*)(id, SEL, NSInteger, id))[variantClass methodForSelector:varSel])(
                variantClass, varSel, fmt, iconData);
            if (variant) {
                ((void (*)(id, SEL, id))[icon methodForSelector:addVarSel])(icon, addVarSel, variant);
                addedAny = YES;
            }
        }
        if (addedAny) {
            return (BBSectionIcon *)icon;
        }
    }
    return nil;
}

- (NSArray *)sortDescriptors {
    return @[[NSSortDescriptor sortDescriptorWithKey:@"date" ascending:NO]];
}

- (BBSectionInfo *)defaultSectionInfo {
    EnsureBulletinBoardLoaded();
    Class infoClass = objc_getClass("BBSectionInfo");
    if (!infoClass) return nil;

    id info = nil;
    SEL defaultInfoSel = NSSelectorFromString(@"defaultSectionInfoForType:");
    if ([infoClass respondsToSelector:defaultInfoSel]) {
        info = ((id (*)(id, SEL, NSInteger))[infoClass methodForSelector:defaultInfoSel])(infoClass, defaultInfoSel, 0);
    }
    if (!info) {
        info = [[infoClass alloc] init];
    }
    if (!info) return nil;

    SEL setSectionIDSel = NSSelectorFromString(@"setSectionID:");
    SEL setDisplayNameSel = NSSelectorFromString(@"setDisplayName:");
    SEL setShowsNCSel = NSSelectorFromString(@"setShowsInNotificationCenter:");
    SEL setShowsLSSel = NSSelectorFromString(@"setShowsInLockScreen:");
    SEL setShowsPreviewSel = NSSelectorFromString(@"setShowsMessagePreview:");
    SEL setAlertTypeSel = NSSelectorFromString(@"setAlertType:");
    SEL setPushSettingsSel = NSSelectorFromString(@"setPushSettings:");
    SEL setNcLimitSel = NSSelectorFromString(@"setNotificationCenterLimit:");
    SEL setAllowsSel = NSSelectorFromString(@"setAllowsNotifications:");
    SEL setEnabledSel = NSSelectorFromString(@"setEnabled:");
    SEL setSuppressSel = NSSelectorFromString(@"setSuppressFromSettings:");
    SEL setIconSel = NSSelectorFromString(@"setIcon:");

    if ([info respondsToSelector:setSectionIDSel]) {
        ((void (*)(id, SEL, id))[info methodForSelector:setSectionIDSel])(info, setSectionIDSel, kTransferSectionID);
    }
    if ([info respondsToSelector:setDisplayNameSel]) {
        ((void (*)(id, SEL, id))[info methodForSelector:setDisplayNameSel])(info, setDisplayNameSel, @"Transfer");
    }
    if ([info respondsToSelector:setShowsNCSel]) {
        ((void (*)(id, SEL, BOOL))[info methodForSelector:setShowsNCSel])(info, setShowsNCSel, YES);
    }
    if ([info respondsToSelector:setShowsLSSel]) {
        ((void (*)(id, SEL, BOOL))[info methodForSelector:setShowsLSSel])(info, setShowsLSSel, YES);
    }
    if ([info respondsToSelector:setShowsPreviewSel]) {
        ((void (*)(id, SEL, BOOL))[info methodForSelector:setShowsPreviewSel])(info, setShowsPreviewSel, YES);
    }
    if ([info respondsToSelector:setAlertTypeSel]) {
        ((void (*)(id, SEL, NSUInteger))[info methodForSelector:setAlertTypeSel])(info, setAlertTypeSel, 1);
    }
    if ([info respondsToSelector:setPushSettingsSel]) {
        ((void (*)(id, SEL, NSUInteger))[info methodForSelector:setPushSettingsSel])(info, setPushSettingsSel, 7);
    }
    if ([info respondsToSelector:setNcLimitSel]) {
        ((void (*)(id, SEL, NSUInteger))[info methodForSelector:setNcLimitSel])(info, setNcLimitSel, 10);
    }
    if ([info respondsToSelector:setAllowsSel]) {
        ((void (*)(id, SEL, BOOL))[info methodForSelector:setAllowsSel])(info, setAllowsSel, YES);
    }
    if ([info respondsToSelector:setEnabledSel]) {
        ((void (*)(id, SEL, BOOL))[info methodForSelector:setEnabledSel])(info, setEnabledSel, YES);
    }
    if ([info respondsToSelector:setSuppressSel]) {
        ((void (*)(id, SEL, BOOL))[info methodForSelector:setSuppressSel])(info, setSuppressSel, NO);
    }
    BBSectionIcon *icon = [self sectionIcon];
    if (icon && [info respondsToSelector:setIconSel]) {
        ((void (*)(id, SEL, id))[info methodForSelector:setIconSel])(info, setIconSel, icon);
    }

    return (BBSectionInfo *)info;
}

- (BBSectionParameters *)sectionParameters {
    EnsureBulletinBoardLoaded();
    Class paramsClass = objc_getClass("BBSectionParameters");
    if (!paramsClass) return nil;

    id params = [[paramsClass alloc] init];
    if (!params) return nil;

    SEL setLinesSel = NSSelectorFromString(@"setMessageNumberOfLines:");
    SEL setOrderSel = NSSelectorFromString(@"setOrderSectionUsingRecencyDate:");
    SEL setSubSel = NSSelectorFromString(@"setShowsSubtitle:");
    if ([params respondsToSelector:setLinesSel]) {
        ((void (*)(id, SEL, NSUInteger))[params methodForSelector:setLinesSel])(params, setLinesSel, 4);
    }
    if ([params respondsToSelector:setOrderSel]) {
        ((void (*)(id, SEL, BOOL))[params methodForSelector:setOrderSel])(params, setOrderSel, YES);
    }
    if ([params respondsToSelector:setSubSel]) {
        ((void (*)(id, SEL, BOOL))[params methodForSelector:setSubSel])(params, setSubSel, YES);
    }
    return (BBSectionParameters *)params;
}

- (id)buildBulletinRequestFromRecord:(NSDictionary *)rec {
    EnsureBulletinBoardLoaded();
    Class reqClass = objc_getClass("BBBulletinRequest");
    Class actionClass = objc_getClass("BBAction");
    Class soundClass = objc_getClass("BBSound");
    if (!reqClass || !rec) return nil;

    id req = [[reqClass alloc] init];
    if (!req) return nil;

    NSString *bid = [rec[@"id"] isKindOfClass:[NSString class]] ? rec[@"id"] : @"";
    if (bid.length == 0) {
        bid = [NSString stringWithFormat:@"com.local.transfer.%llu.%u",
               (unsigned long long)([[NSDate date] timeIntervalSince1970] * 1000.0),
               (unsigned)arc4random()];
    }
    NSString *title = [rec[@"title"] isKindOfClass:[NSString class]] ? rec[@"title"] : @"上传完成";
    NSString *message = [rec[@"message"] isKindOfClass:[NSString class]] ? rec[@"message"] : @"";
    double ts = [rec[@"ts"] respondsToSelector:@selector(doubleValue)] ? [rec[@"ts"] doubleValue] : [[NSDate date] timeIntervalSince1970];
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:ts];

    SEL setTitleSel = NSSelectorFromString(@"setTitle:");
    SEL setMsgSel = NSSelectorFromString(@"setMessage:");
    SEL setSecIDSel = NSSelectorFromString(@"setSectionID:");
    SEL setSecSel = NSSelectorFromString(@"setSection:");
    SEL setDateSel = NSSelectorFromString(@"setDate:");
    SEL setPubDateSel = NSSelectorFromString(@"setPublicationDate:");
    SEL setLastIntSel = NSSelectorFromString(@"setLastInterruptDate:");
    SEL setRecencySel = NSSelectorFromString(@"setRecencyDate:");
    SEL setUnreadSel = NSSelectorFromString(@"setShowsUnreadIndicator:");
    SEL setClearSel = NSSelectorFromString(@"setClearable:");
    SEL setRidSel = NSSelectorFromString(@"setRecordID:");
    SEL setPidSel = NSSelectorFromString(@"setPublisherBulletinID:");
    SEL setActionSel = NSSelectorFromString(@"setDefaultAction:");
    SEL setSoundSel = NSSelectorFromString(@"setSound:");

    if ([req respondsToSelector:setTitleSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setTitleSel])(req, setTitleSel, title);
    }
    if ([req respondsToSelector:setMsgSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setMsgSel])(req, setMsgSel, message);
    }
    if ([req respondsToSelector:setSecIDSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setSecIDSel])(req, setSecIDSel, kTransferSectionID);
    }
    if ([req respondsToSelector:setSecSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setSecSel])(req, setSecSel, kTransferSectionID);
    }
    if ([req respondsToSelector:setDateSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setDateSel])(req, setDateSel, date);
    }
    if ([req respondsToSelector:setPubDateSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setPubDateSel])(req, setPubDateSel, date);
    }
    if ([req respondsToSelector:setLastIntSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setLastIntSel])(req, setLastIntSel, date);
    }
    if ([req respondsToSelector:setRecencySel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setRecencySel])(req, setRecencySel, date);
    }
    if ([req respondsToSelector:setUnreadSel]) {
        ((void (*)(id, SEL, BOOL))[req methodForSelector:setUnreadSel])(req, setUnreadSel, YES);
    }
    if ([req respondsToSelector:setClearSel]) {
        ((void (*)(id, SEL, BOOL))[req methodForSelector:setClearSel])(req, setClearSel, YES);
    }
    // Intentionally do NOT call setBulletinID: so BBServer assigns its canonical bulletinID
    if ([req respondsToSelector:setRidSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setRidSel])(req, setRidSel, bid);
    }
    if ([req respondsToSelector:setPidSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setPidSel])(req, setPidSel, bid);
    }
    if (actionClass && [req respondsToSelector:setActionSel]) {
        id act = nil;
        SEL actionUrlSel = NSSelectorFromString(@"actionWithLaunchURL:");
        SEL actionFactorySel = NSSelectorFromString(@"action");
        if ([actionClass respondsToSelector:actionUrlSel]) {
            NSString *album = [rec[@"album"] isKindOfClass:[NSString class]] ? rec[@"album"] : @"";
            NSURL *launchUrl = BuildNotificationLaunchURL(album, message);
            act = ((id (*)(id, SEL, id))[actionClass methodForSelector:actionUrlSel])(
                actionClass, actionUrlSel, launchUrl);
        }
        if (!act && [actionClass respondsToSelector:actionFactorySel]) {
            act = ((id (*)(id, SEL))[actionClass methodForSelector:actionFactorySel])(actionClass, actionFactorySel);
        }
        if (act) {
            ((void (*)(id, SEL, id))[req methodForSelector:setActionSel])(req, setActionSel, act);
        }
    }
    if (soundClass && [req respondsToSelector:setSoundSel]) {
        SEL soundSel = NSSelectorFromString(@"alertSoundWithSystemSoundID:");
        if ([soundClass respondsToSelector:soundSel]) {
            id snd = ((id (*)(id, SEL, unsigned int))[soundClass methodForSelector:soundSel])(soundClass, soundSel, 1007);
            if (snd) {
                ((void (*)(id, SEL, id))[req methodForSelector:setSoundSel])(req, setSoundSel, snd);
            }
        }
    }

    return req;
}

- (NSSet *)bulletinsFilteredBy:(NSUInteger)by count:(NSUInteger)count lastCleared:(NSDate *)lastCleared {
    (void)by;
    NSDate *clearedDate = [lastCleared isKindOfClass:[NSDate class]] ? lastCleared : nil;

    [self.recordsLock lock];
    NSArray *snapshot = [self.records copy];
    [self.recordsLock unlock];

    NSMutableSet *out = [NSMutableSet set];
    NSUInteger limit = (count > 0) ? count : kMaxStoredBulletins;
    for (NSDictionary *rec in snapshot) {
        if (out.count >= limit) break;
        double ts = [rec[@"ts"] respondsToSelector:@selector(doubleValue)] ? [rec[@"ts"] doubleValue] : 0.0;
        if (clearedDate && ts <= [clearedDate timeIntervalSince1970]) {
            continue;
        }
        id req = [self buildBulletinRequestFromRecord:rec];
        if (req) {
            [out addObject:req];
        }
    }
    return out;
}

- (NSSet *)bulletinsFilteredBy:(NSUInteger)by enabledSectionIDs:(NSSet *)sectionIDs count:(NSUInteger)count lastCleared:(NSDate *)lastCleared {
    (void)sectionIDs;
    return [self bulletinsFilteredBy:by count:count lastCleared:lastCleared];
}

- (NSSet *)bulletinsWithRequestParameters:(BBBulletinRequestParameters *)params lastCleared:(id)lastCleared {
    NSUInteger maxCount = 0;
    SEL maxSel = NSSelectorFromString(@"maximumCount");
    id paramsObj = (id)params;
    if (paramsObj && [paramsObj respondsToSelector:maxSel]) {
        maxCount = ((NSUInteger (*)(id, SEL))[paramsObj methodForSelector:maxSel])(paramsObj, maxSel);
    }
    NSDate *clearedDate = [lastCleared isKindOfClass:[NSDate class]] ? (NSDate *)lastCleared : nil;
    return [self bulletinsFilteredBy:0 count:maxCount lastCleared:clearedDate];
}

- (id)clearedInfoForBulletins:(NSSet *)bulletins lastClearedInfo:(id)lastClearedInfo {
    (void)lastClearedInfo;
    NSMutableSet *clearedIds = [NSMutableSet set];
    SEL ridSel = NSSelectorFromString(@"recordID");
    SEL bidSel = NSSelectorFromString(@"bulletinID");
    SEL pidSel = NSSelectorFromString(@"publisherBulletinID");

    if ([bulletins isKindOfClass:[NSSet class]]) {
        for (id b in bulletins) {
            if ([b respondsToSelector:ridSel]) {
                id v = ((id (*)(id, SEL))[b methodForSelector:ridSel])(b, ridSel);
                if ([v isKindOfClass:[NSString class]]) [clearedIds addObject:v];
            }
            if ([b respondsToSelector:bidSel]) {
                id v = ((id (*)(id, SEL))[b methodForSelector:bidSel])(b, bidSel);
                if ([v isKindOfClass:[NSString class]]) [clearedIds addObject:v];
            }
            if ([b respondsToSelector:pidSel]) {
                id v = ((id (*)(id, SEL))[b methodForSelector:pidSel])(b, pidSel);
                if ([v isKindOfClass:[NSString class]]) [clearedIds addObject:v];
            }
        }
    }

    if (clearedIds.count > 0) {
        [self.recordsLock lock];
        NSMutableArray *kept = [NSMutableArray array];
        for (NSDictionary *rec in self.records) {
            NSString *rid = [rec[@"id"] isKindOfClass:[NSString class]] ? rec[@"id"] : @"";
            if (rid.length == 0 || ![clearedIds containsObject:rid]) {
                [kept addObject:rec];
            }
        }
        [self.records setArray:kept];
        [self saveRecordsLocked];
        [self.recordsLock unlock];
    }

    return [NSDate date];
}

- (id)clearedInfoForClearingAllBulletinsWithLastClearedInfo:(id)lastClearedInfo {
    (void)lastClearedInfo;
    [self.recordsLock lock];
    [self.records removeAllObjects];
    [self saveRecordsLocked];
    [self.recordsLock unlock];
    return [NSDate date];
}

- (void)dataProviderDidLoad {
    BBPluginLog(@"dataProviderDidLoad (section=com.local.transfer.bulletin)");
}

- (void)handleIncomingUploadNotification {
    NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:kNotifyPlistPath];
    if (!payload || ![payload isKindOfClass:[NSDictionary class]]) {
        return;
    }
    unlink([kNotifyPlistPath UTF8String]);

    NSString *title = [payload[@"title"] isKindOfClass:[NSString class]] ? payload[@"title"] : @"上传完成";
    if (title.length == 0) title = @"上传完成";
    NSString *message = [payload[@"message"] isKindOfClass:[NSString class]] ? payload[@"message"] : @"";
    if (message.length == 0) return;
    NSString *album = [payload[@"album"] isKindOfClass:[NSString class]] ? payload[@"album"] : @"";

    double ts = [payload[@"ts"] respondsToSelector:@selector(doubleValue)]
        ? [payload[@"ts"] doubleValue]
        : [[NSDate date] timeIntervalSince1970];
    NSString *uniqueId = [NSString stringWithFormat:@"com.local.transfer.%llu.%u",
                          (unsigned long long)(ts * 1000.0),
                          (unsigned)arc4random()];
    NSDictionary *rec = @{
        @"id": uniqueId,
        @"title": title,
        @"message": message,
        @"album": album,
        @"ts": @(ts)
    };

    [self.recordsLock lock];
    [self.records insertObject:rec atIndex:0];
    while (self.records.count > kMaxStoredBulletins) {
        [self.records removeLastObject];
    }
    [self saveRecordsLocked];
    [self.recordsLock unlock];

    id req = [self buildBulletinRequestFromRecord:rec];
    if (!req) {
        BBPluginLog(@"Failed to construct BBBulletinRequest");
        return;
    }

    EnsureBulletinBoardLoaded();
    void *addSym = dlsym(RTLD_DEFAULT, "BBDataProviderAddBulletin");
    if (addSym) {
        ((BBDataProviderAddBulletinFn)addSym)(self, req);
        BBPluginLog([NSString stringWithFormat:@"Published bulletin via BBDataProviderAddBulletin: %@ - %@", title, message]);
        return;
    }
    void *addDestSym = dlsym(RTLD_DEFAULT, "BBDataProviderAddBulletinForDestinations");
    if (addDestSym) {
        ((BBDataProviderAddBulletinForDestinationsFn)addDestSym)(self, req, 15ULL);
        BBPluginLog([NSString stringWithFormat:@"Published bulletin via BBDataProviderAddBulletinForDestinations: %@ - %@", title, message]);
        return;
    }
    void *privAddDestSym = dlsym(RTLD_DEFAULT, "_BBDataProviderAddBulletinForDestinations");
    if (privAddDestSym) {
        ((BBDataProviderAddBulletinForDestinationsFn)privAddDestSym)(self, req, 15ULL);
        BBPluginLog([NSString stringWithFormat:@"Published bulletin via _BBDataProviderAddBulletinForDestinations: %@ - %@", title, message]);
        return;
    }
    BBPluginLog(@"BBDataProviderAddBulletin symbols unavailable");
}

@end
