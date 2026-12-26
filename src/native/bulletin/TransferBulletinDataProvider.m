#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <BulletinBoard/BBDataProvider.h>
#include <notify.h>
#include <dlfcn.h>
#include <dirent.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static NSString *const kPhotosSectionID = @"com.apple.mobileslideshow";
static NSString *const kVideosSectionID = @"com.apple.videos";

static NSString *const kBaseDirPath = @"/var/mobile/Library/Transfer";
static NSString *const kNotifyQueueDirPath = @"/var/mobile/Library/Transfer/notify_queue";
static NSString *const kLegacyNotifyPlistPath = @"/var/mobile/Library/Transfer/.notify.plist";
static NSString *const kPhotosBulletinsStorePath = @"/var/mobile/Library/Transfer/.bulletins_photos.plist";
static NSString *const kVideosBulletinsStorePath = @"/var/mobile/Library/Transfer/.bulletins_videos.plist";
static NSString *const kDaemonLogPath = @"/var/mobile/Library/Transfer/daemon.log";
static NSString *const kDeepLinkIpcDirPath = @"/var/mobile/Media/PhotoData/TransferIPC";
static NSString *const kDeepLinkPlistPath = @"/var/mobile/Media/PhotoData/TransferIPC/deeplink.plist";
static NSString *const kFallbackDeepLinkPlistPath = @"/var/mobile/Library/Transfer/deeplink.plist";

static const char *kNotifyUploadComplete = "com.local.transfer.notify";
static const char *kNotifyBBPluginActive = "com.local.transfer.bbplugin";
static const char *kNotifyVideosOpen = "com.local.transfer.videos.open";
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

static void WritePendingDeepLink(NSString *appTarget, NSString *album, NSString *video) {
    NSString *cleanApp = [appTarget isEqualToString:@"videos"] ? @"videos" : @"photos";
    NSString *cleanAlbum = album ? [album stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    NSString *cleanVideo = video ? [video stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    NSDictionary *info = @{
        @"app": cleanApp,
        @"album": cleanAlbum,
        @"video": cleanVideo,
        @"ts": @([[NSDate date] timeIntervalSince1970])
    };
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:kDeepLinkIpcDirPath withIntermediateDirectories:YES attributes:nil error:nil];
    [info writeToFile:kDeepLinkPlistPath atomically:YES];
    [fm createDirectoryAtPath:kBaseDirPath withIntermediateDirectories:YES attributes:nil error:nil];
    [info writeToFile:kFallbackDeepLinkPlistPath atomically:YES];
    if ([cleanApp isEqualToString:@"videos"]) {
        notify_post(kNotifyVideosOpen);
    }
    BBPluginLog([NSString stringWithFormat:@"Wrote pending deep-link app=%@ album='%@' video='%@'",
                 cleanApp, cleanAlbum, cleanVideo]);
}

static NSString *ResolveTargetApp(NSDictionary *rec) {
    NSString *rawTarget = [rec[@"target"] isKindOfClass:[NSString class]] ? [(NSString *)rec[@"target"] lowercaseString] : @"";
    if ([rawTarget isEqualToString:@"videos"] || [rawTarget isEqualToString:@"video"]) {
        return @"videos";
    }
    if ([rawTarget isEqualToString:@"photos"] || [rawTarget isEqualToString:@"photo"]) {
        return @"photos";
    }
    NSString *video = [rec[@"video"] isKindOfClass:[NSString class]] ? rec[@"video"] : @"";
    if (video.length > 0) {
        return @"videos";
    }
    NSString *album = [rec[@"album"] isKindOfClass:[NSString class]] ? rec[@"album"] : @"";
    if (album.length > 0) {
        return @"photos";
    }
    NSString *message = [rec[@"message"] isKindOfClass:[NSString class]] ? rec[@"message"] : @"";
    if ([message rangeOfString:@"视频"].location != NSNotFound || [message rangeOfString:@"影片"].location != NSNotFound) {
        return @"videos";
    }
    return @"photos";
}

static BOOL CanOpenVideosURLScheme(void) {
    NSURL *probe = [NSURL URLWithString:@"videos://"];
    if (!probe) return NO;
    UIApplication *app = [UIApplication sharedApplication];
    return (app && [app canOpenURL:probe]);
}

static NSData *LoadNativeAppIconPNGData(NSString *bundleID) {
    if (!bundleID || bundleID.length == 0) return nil;

    SEL iconSel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    if ([UIImage respondsToSelector:iconSel]) {
        CGFloat scale = [UIScreen mainScreen] ? [UIScreen mainScreen].scale : 2.0;
        if (scale < 1.0) scale = 2.0;
        int formats[3] = { 0, 1, 2 };
        for (int i = 0; i < 3; i++) {
            UIImage *img = ((UIImage *(*)(id, SEL, id, int, CGFloat))[UIImage methodForSelector:iconSel])(
                [UIImage class], iconSel, bundleID, formats[i], scale);
            if (img) {
                NSData *png = UIImagePNGRepresentation(img);
                if (png && png.length > 0) {
                    return png;
                }
            }
        }
    }

    NSArray *fallbackPaths = [bundleID isEqualToString:kVideosSectionID]
        ? @[
            @"/Applications/Videos.app/Icon-Small-40@2x.png",
            @"/Applications/Videos.app/Icon-Small-40.png",
            @"/Applications/Videos.app/icon@2x.png",
            @"/Applications/Videos.app/icon.png"
        ]
        : @[
            @"/Applications/MobileSlideShow.app/Icon-Small-40@2x.png",
            @"/Applications/MobileSlideShow.app/Icon-Small-40.png",
            @"/Applications/MobileSlideShow.app/Photos@2x.png",
            @"/Applications/MobileSlideShow.app/Photos.png"
        ];
    for (NSString *p in fallbackPaths) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            NSData *data = [NSData dataWithContentsOfFile:p];
            if (data && data.length > 0) return data;
        }
    }
    return nil;
}

static id BuildNativeDefaultAction(NSString *targetApp, NSString *album, NSString *video) {
    EnsureBulletinBoardLoaded();
    Class actionClass = objc_getClass("BBAction");
    if (!actionClass) return nil;

    NSString *cleanApp = [targetApp isEqualToString:@"videos"] ? @"videos" : @"photos";
    NSString *cleanAlbum = album ? [album stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    NSString *cleanVideo = video ? [video stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";

    SEL actionUrlBlockSel = NSSelectorFromString(@"actionWithLaunchURL:callblock:");
    SEL actionUrlSel = NSSelectorFromString(@"actionWithLaunchURL:");
    SEL actionBundleBlockSel = NSSelectorFromString(@"actionWithLaunchBundleID:callblock:");
    SEL actionBundleSel = NSSelectorFromString(@"actionWithLaunchBundleID:");
    SEL actionFactorySel = NSSelectorFromString(@"action");

    if ([cleanApp isEqualToString:@"videos"]) {
        NSString *videoCopy = [cleanVideo copy];
        void (^tapBlock)(void) = ^{
            WritePendingDeepLink(@"videos", @"", videoCopy);
        };

        if (CanOpenVideosURLScheme()) {
            NSString *urlStr = (cleanVideo.length > 0)
                ? [NSString stringWithFormat:@"videos://?transferVideo=%@", PercentEncodeQueryValue(cleanVideo)]
                : @"videos://";
            NSURL *launchUrl = [NSURL URLWithString:urlStr];
            if (launchUrl) {
                if ([actionClass respondsToSelector:actionUrlBlockSel]) {
                    return ((id (*)(id, SEL, id, id))[actionClass methodForSelector:actionUrlBlockSel])(
                        actionClass, actionUrlBlockSel, launchUrl, tapBlock);
                }
                if ([actionClass respondsToSelector:actionUrlSel]) {
                    return ((id (*)(id, SEL, id))[actionClass methodForSelector:actionUrlSel])(
                        actionClass, actionUrlSel, launchUrl);
                }
            }
        }

        if ([actionClass respondsToSelector:actionBundleBlockSel]) {
            return ((id (*)(id, SEL, id, id))[actionClass methodForSelector:actionBundleBlockSel])(
                actionClass, actionBundleBlockSel, kVideosSectionID, tapBlock);
        }
        if ([actionClass respondsToSelector:actionBundleSel]) {
            return ((id (*)(id, SEL, id))[actionClass methodForSelector:actionBundleSel])(
                actionClass, actionBundleSel, kVideosSectionID);
        }
    } else {
        NSString *albumTarget = (cleanAlbum.length > 0) ? cleanAlbum : @"__camera_roll__";
        NSString *albumCopy = [albumTarget copy];
        void (^tapBlock)(void) = ^{
            WritePendingDeepLink(@"photos", albumCopy, @"");
        };
        NSString *urlStr = [NSString stringWithFormat:@"photos-redirect://?transferAlbum=%@", PercentEncodeQueryValue(albumTarget)];
        NSURL *launchUrl = [NSURL URLWithString:urlStr] ?: [NSURL URLWithString:@"photos-redirect://"];
        if (launchUrl) {
            if ([actionClass respondsToSelector:actionUrlBlockSel]) {
                return ((id (*)(id, SEL, id, id))[actionClass methodForSelector:actionUrlBlockSel])(
                    actionClass, actionUrlBlockSel, launchUrl, tapBlock);
            }
            if ([actionClass respondsToSelector:actionUrlSel]) {
                return ((id (*)(id, SEL, id))[actionClass methodForSelector:actionUrlSel])(
                    actionClass, actionUrlSel, launchUrl);
            }
        }
        if ([actionClass respondsToSelector:actionBundleBlockSel]) {
            return ((id (*)(id, SEL, id, id))[actionClass methodForSelector:actionBundleBlockSel])(
                actionClass, actionBundleBlockSel, kPhotosSectionID, tapBlock);
        }
    }

    if ([actionClass respondsToSelector:actionFactorySel]) {
        return ((id (*)(id, SEL))[actionClass methodForSelector:actionFactorySel])(actionClass, actionFactorySel);
    }
    return nil;
}

@class TransferPhotosBulletinProvider;
@class TransferVideosBulletinProvider;

@interface TransferAppBulletinProvider : NSObject <BBDataProvider>
@property (nonatomic, copy) NSString *appSectionID;
@property (nonatomic, copy) NSString *appDisplayName;
@property (nonatomic, copy) NSString *targetKind;
@property (nonatomic, copy) NSString *storePath;
@property (nonatomic, strong) NSLock *recordsLock;
@property (nonatomic, strong) NSMutableArray *records;
- (instancetype)initWithSectionID:(NSString *)secID displayName:(NSString *)disp targetKind:(NSString *)target storePath:(NSString *)path;
- (void)publishRecord:(NSDictionary *)rec;
@end

@interface TransferPhotosBulletinProvider : TransferAppBulletinProvider
+ (instancetype)sharedProvider;
@end

@interface TransferVideosBulletinProvider : TransferAppBulletinProvider
+ (instancetype)sharedProvider;
@end

@interface TransferBulletinDispatcher : NSObject
@property (nonatomic, assign) int notifyWatchToken;
@property (nonatomic, assign) int activeStateToken;
+ (instancetype)sharedDispatcher;
- (void)startIfNeeded;
- (void)drainIncomingNotifications;
@end

@implementation TransferBulletinDispatcher

+ (instancetype)sharedDispatcher {
    static TransferBulletinDispatcher *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[TransferBulletinDispatcher alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _notifyWatchToken = NOTIFY_TOKEN_INVALID;
        _activeStateToken = NOTIFY_TOKEN_INVALID;
    }
    return self;
}

- (void)startIfNeeded {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (notify_register_check(kNotifyBBPluginActive, &_activeStateToken) == NOTIFY_STATUS_OK) {
            notify_set_state(_activeStateToken, 1);
            notify_post(kNotifyBBPluginActive);
        }

        __weak TransferBulletinDispatcher *weakSelf = self;
        notify_register_dispatch(kNotifyUploadComplete, &_notifyWatchToken, dispatch_get_main_queue(), ^(int token) {
            (void)token;
            TransferBulletinDispatcher *strongSelf = weakSelf;
            if (strongSelf) {
                [strongSelf drainIncomingNotifications];
            }
        });
        BBPluginLog(@"TransferBulletinDispatcher started (sections=com.apple.mobileslideshow, com.apple.videos)");
    });
}

- (void)dispatchPayload:(NSDictionary *)payload {
    if (!payload || ![payload isKindOfClass:[NSDictionary class]]) return;

    NSString *message = [payload[@"message"] isKindOfClass:[NSString class]] ? payload[@"message"] : @"";
    if (message.length == 0) return;

    NSString *targetApp = ResolveTargetApp(payload);
    BOOL isVideos = [targetApp isEqualToString:@"videos"];
    NSString *defaultTitle = isVideos ? @"视频" : @"照片";
    NSString *title = [payload[@"title"] isKindOfClass:[NSString class]] ? payload[@"title"] : defaultTitle;
    if (title.length == 0 || [title isEqualToString:@"上传完成"] || [title isEqualToString:@"Transfer"]) {
        title = defaultTitle;
    }
    NSString *album = [payload[@"album"] isKindOfClass:[NSString class]] ? payload[@"album"] : @"";
    NSString *video = [payload[@"video"] isKindOfClass:[NSString class]] ? payload[@"video"] : @"";
    double ts = [payload[@"ts"] respondsToSelector:@selector(doubleValue)]
        ? [payload[@"ts"] doubleValue]
        : [[NSDate date] timeIntervalSince1970];
    NSString *uniqueId = [NSString stringWithFormat:@"com.local.transfer.%@.%llu.%u",
                          targetApp,
                          (unsigned long long)(ts * 1000.0),
                          (unsigned)arc4random()];

    NSDictionary *rec = @{
        @"id": uniqueId,
        @"target": targetApp,
        @"title": title,
        @"message": message,
        @"album": album,
        @"video": video,
        @"ts": @(ts)
    };

    if (isVideos) {
        [[TransferVideosBulletinProvider sharedProvider] publishRecord:rec];
    } else {
        [[TransferPhotosBulletinProvider sharedProvider] publishRecord:rec];
    }
}

- (void)drainIncomingNotifications {
    NSMutableArray *files = [NSMutableArray array];
    DIR *dir = opendir([kNotifyQueueDirPath UTF8String]);
    if (dir) {
        struct dirent *ent = NULL;
        while ((ent = readdir(dir)) != NULL) {
            if (ent->d_name[0] == '.') continue;
            NSString *name = [NSString stringWithUTF8String:ent->d_name];
            if (name && [name hasSuffix:@".plist"]) {
                [files addObject:[kNotifyQueueDirPath stringByAppendingPathComponent:name]];
            }
        }
        closedir(dir);
    }
    [files sortUsingSelector:@selector(compare:)];

    for (NSString *path in files) {
        NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:path];
        unlink([path UTF8String]);
        [self dispatchPayload:payload];
    }

    if ([[NSFileManager defaultManager] fileExistsAtPath:kLegacyNotifyPlistPath]) {
        NSDictionary *legacyPayload = [NSDictionary dictionaryWithContentsOfFile:kLegacyNotifyPlistPath];
        unlink([kLegacyNotifyPlistPath UTF8String]);
        [self dispatchPayload:legacyPayload];
    }
}

@end

@implementation TransferAppBulletinProvider

- (instancetype)initWithSectionID:(NSString *)secID displayName:(NSString *)disp targetKind:(NSString *)target storePath:(NSString *)path {
    self = [super init];
    if (self) {
        EnsureBulletinBoardLoaded();
        _appSectionID = [secID copy];
        _appDisplayName = [disp copy];
        _targetKind = [target copy];
        _storePath = [path copy];
        _recordsLock = [[NSLock alloc] init];
        _records = [[NSMutableArray alloc] init];
        [self loadRecords];
        [[TransferBulletinDispatcher sharedDispatcher] startIfNeeded];
    }
    return self;
}

- (void)loadRecords {
    NSArray *saved = [NSArray arrayWithContentsOfFile:self.storePath];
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
    [self.records writeToFile:self.storePath atomically:YES];
}

- (NSString *)sectionIdentifier {
    return self.appSectionID;
}

- (NSString *)sectionDisplayName {
    return self.appDisplayName;
}

- (BBSectionIcon *)sectionIcon {
    EnsureBulletinBoardLoaded();
    Class iconClass = objc_getClass("BBSectionIcon");
    Class variantClass = objc_getClass("BBSectionIconVariant");
    if (!iconClass || !variantClass) return nil;

    NSData *iconData = LoadNativeAppIconPNGData(self.appSectionID);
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
        ((void (*)(id, SEL, id))[info methodForSelector:setSectionIDSel])(info, setSectionIDSel, self.appSectionID);
    }
    if ([info respondsToSelector:setDisplayNameSel]) {
        ((void (*)(id, SEL, id))[info methodForSelector:setDisplayNameSel])(info, setDisplayNameSel, self.appDisplayName);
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
    Class soundClass = objc_getClass("BBSound");
    if (!reqClass || !rec) return nil;

    id req = [[reqClass alloc] init];
    if (!req) return nil;

    NSString *bid = [rec[@"id"] isKindOfClass:[NSString class]] ? rec[@"id"] : @"";
    if (bid.length == 0) {
        bid = [NSString stringWithFormat:@"com.local.transfer.%@.%llu.%u",
               self.targetKind,
               (unsigned long long)([[NSDate date] timeIntervalSince1970] * 1000.0),
               (unsigned)arc4random()];
    }
    NSString *title = [rec[@"title"] isKindOfClass:[NSString class]] ? rec[@"title"] : self.appDisplayName;
    if (title.length == 0) title = self.appDisplayName;
    NSString *message = [rec[@"message"] isKindOfClass:[NSString class]] ? rec[@"message"] : @"";
    NSString *album = [rec[@"album"] isKindOfClass:[NSString class]] ? rec[@"album"] : @"";
    NSString *video = [rec[@"video"] isKindOfClass:[NSString class]] ? rec[@"video"] : @"";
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
    SEL setContextSel = NSSelectorFromString(@"setContext:");

    if ([req respondsToSelector:setTitleSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setTitleSel])(req, setTitleSel, title);
    }
    if ([req respondsToSelector:setMsgSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setMsgSel])(req, setMsgSel, message);
    }
    if ([req respondsToSelector:setSecIDSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setSecIDSel])(req, setSecIDSel, self.appSectionID);
    }
    if ([req respondsToSelector:setSecSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setSecSel])(req, setSecSel, self.appSectionID);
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
    if ([req respondsToSelector:setRidSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setRidSel])(req, setRidSel, bid);
    }
    if ([req respondsToSelector:setPidSel]) {
        ((void (*)(id, SEL, id))[req methodForSelector:setPidSel])(req, setPidSel, bid);
    }
    if ([req respondsToSelector:setContextSel]) {
        NSDictionary *ctx = @{
            @"transferTarget": self.targetKind,
            @"transferAlbum": album,
            @"transferVideo": video
        };
        ((void (*)(id, SEL, id))[req methodForSelector:setContextSel])(req, setContextSel, ctx);
    }
    if ([req respondsToSelector:setActionSel]) {
        id act = BuildNativeDefaultAction(self.targetKind, album, video);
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

- (void)handleBulletinActionResponse:(BBActionResponse *)actionResponse {
    id respObj = (id)actionResponse;
    if (!respObj) return;

    NSString *rid = nil;
    SEL ridSel = NSSelectorFromString(@"bulletinRecordID");
    if ([respObj respondsToSelector:ridSel]) {
        id v = ((id (*)(id, SEL))[respObj methodForSelector:ridSel])(respObj, ridSel);
        if ([v isKindOfClass:[NSString class]]) rid = v;
    }

    NSDictionary *matched = nil;
    [self.recordsLock lock];
    for (NSDictionary *rec in self.records) {
        if (rid && [rec[@"id"] isKindOfClass:[NSString class]] && [rec[@"id"] isEqualToString:rid]) {
            matched = rec;
            break;
        }
    }
    if (!matched && self.records.count > 0) {
        matched = self.records[0];
    }
    [self.recordsLock unlock];

    if (matched) {
        NSString *album = [matched[@"album"] isKindOfClass:[NSString class]] ? matched[@"album"] : @"";
        NSString *video = [matched[@"video"] isKindOfClass:[NSString class]] ? matched[@"video"] : @"";
        if ([self.targetKind isEqualToString:@"videos"]) {
            WritePendingDeepLink(@"videos", @"", video);
        } else {
            WritePendingDeepLink(@"photos", album.length > 0 ? album : @"__camera_roll__", @"");
        }
    }
}

- (void)handleBulletinActionResponse:(BBActionResponse *)actionResponse withCompletion:(void (^)(BOOL))completion {
    [self handleBulletinActionResponse:actionResponse];
    if (completion) completion(YES);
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
    BBPluginLog([NSString stringWithFormat:@"dataProviderDidLoad (section=%@)", self.appSectionID]);
}

- (void)publishRecord:(NSDictionary *)rec {
    if (!rec) return;

    [self.recordsLock lock];
    [self.records insertObject:rec atIndex:0];
    while (self.records.count > kMaxStoredBulletins) {
        [self.records removeLastObject];
    }
    [self saveRecordsLocked];
    [self.recordsLock unlock];

    id req = [self buildBulletinRequestFromRecord:rec];
    if (!req) {
        BBPluginLog([NSString stringWithFormat:@"Failed to construct BBBulletinRequest for section=%@", self.appSectionID]);
        return;
    }

    EnsureBulletinBoardLoaded();
    void *addSym = dlsym(RTLD_DEFAULT, "BBDataProviderAddBulletin");
    if (addSym) {
        ((BBDataProviderAddBulletinFn)addSym)(self, req);
        BBPluginLog([NSString stringWithFormat:@"Published [%@] bulletin via BBDataProviderAddBulletin: %@ - %@",
                     self.appSectionID, rec[@"title"], rec[@"message"]]);
        return;
    }
    void *addDestSym = dlsym(RTLD_DEFAULT, "BBDataProviderAddBulletinForDestinations");
    if (addDestSym) {
        ((BBDataProviderAddBulletinForDestinationsFn)addDestSym)(self, req, 15ULL);
        BBPluginLog([NSString stringWithFormat:@"Published [%@] bulletin via BBDataProviderAddBulletinForDestinations: %@ - %@",
                     self.appSectionID, rec[@"title"], rec[@"message"]]);
        return;
    }
    void *privAddDestSym = dlsym(RTLD_DEFAULT, "_BBDataProviderAddBulletinForDestinations");
    if (privAddDestSym) {
        ((BBDataProviderAddBulletinForDestinationsFn)privAddDestSym)(self, req, 15ULL);
        BBPluginLog([NSString stringWithFormat:@"Published [%@] bulletin via _BBDataProviderAddBulletinForDestinations: %@ - %@",
                     self.appSectionID, rec[@"title"], rec[@"message"]]);
        return;
    }
    BBPluginLog(@"No BBDataProviderAddBulletin symbol found");
}

@end

@implementation TransferPhotosBulletinProvider

+ (instancetype)sharedProvider {
    static TransferPhotosBulletinProvider *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[TransferPhotosBulletinProvider alloc] initWithSectionID:kPhotosSectionID
                                                             displayName:@"照片"
                                                              targetKind:@"photos"
                                                               storePath:kPhotosBulletinsStorePath];
    });
    return inst;
}

- (instancetype)init {
    return [TransferPhotosBulletinProvider sharedProvider];
}

@end

@implementation TransferVideosBulletinProvider

+ (instancetype)sharedProvider {
    static TransferVideosBulletinProvider *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[TransferVideosBulletinProvider alloc] initWithSectionID:kVideosSectionID
                                                             displayName:@"视频"
                                                              targetKind:@"videos"
                                                               storePath:kVideosBulletinsStorePath];
    });
    return inst;
}

- (instancetype)init {
    return [TransferVideosBulletinProvider sharedProvider];
}

@end
