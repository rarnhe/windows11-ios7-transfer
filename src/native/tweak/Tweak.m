#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#include <substrate.h>
#include <notify.h>
#include <dlfcn.h>
#include <dirent.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <spawn.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <time.h>

extern char **environ;

static NSString *const kTransferBundleID = @"com.local.transfer";
static NSString *const kPhotosSectionID = @"com.apple.mobileslideshow";
static NSString *const kVideosSectionID = @"com.apple.videos";
static const char *kNotifyToggle = "com.local.transfer.toggle";
static const char *kNotifyStart = "com.local.transfer.start";
static const char *kNotifyStop = "com.local.transfer.stop";
static const char *kNotifyStateSync = "com.local.transfer.state";
static const char *kNotifyTweakActive = "com.local.transfer.tweak";
static const char *kNotifyUploadComplete = "com.local.transfer.notify";
static const char *kNotifyVideosOpen = "com.local.transfer.videos.open";
static NSString *const kLocalhostUrl = @"http://127.0.0.1:8787/";
static NSString *const kAppBundlePath = @"/Applications/Transfer.app";
static NSString *const kBaseDirPath = @"/var/mobile/Library/Transfer";
static NSString *const kStateFilePath = @"/var/mobile/Library/Transfer/.state";
static NSString *const kNotifyQueueDirPath = @"/var/mobile/Library/Transfer/notify_queue";
static NSString *const kNotifyPlistPath = @"/var/mobile/Library/Transfer/.notify.plist";
static NSString *const kDeepLinkIpcDirPath = @"/var/mobile/Media/PhotoData/TransferIPC";
static NSString *const kDeepLinkPlistPath = @"/var/mobile/Media/PhotoData/TransferIPC/deeplink.plist";
static NSString *const kFallbackDeepLinkPlistPath = @"/var/mobile/Library/Transfer/deeplink.plist";
static NSString *const kDaemonLogPath = @"/var/mobile/Library/Transfer/daemon.log";
static NSString *const kDaemonPidPath = @"/var/mobile/Library/Transfer/daemon.pid";
static NSString *const kDaemonBinPath = @"/usr/local/bin/transferd";
static NSString *const kFallbackDaemonBinPath = @"/Applications/Transfer.app/daemon/transferd";
static const off_t kMaxLogBytes = 2 * 1024 * 1024;

static int gToggleToken = NOTIFY_TOKEN_INVALID;
static int gStateSyncToken = NOTIFY_TOKEN_INVALID;
static int gTweakActiveToken = NOTIFY_TOKEN_INVALID;
static int gToggleWatchToken = NOTIFY_TOKEN_INVALID;
static int gStateWatchToken = NOTIFY_TOKEN_INVALID;
static int gUploadNotifyWatchToken = NOTIFY_TOKEN_INVALID;
static BOOL gDidInitializeFromDisk = NO;
static uint64_t gToggleGeneration = 0;
static CFAbsoluteTime gLastToggleAt = 0;

static UIImage *(*orig_SBApplicationIcon_generateIconImage)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocation)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocationContext)(id, SEL, int, id) = NULL;
static id (*orig_SBApplicationIcon_badgeNumberOrString)(id, SEL) = NULL;
static void (*orig_SBIconController_iconTapped)(id, SEL, id) = NULL;
static void (*orig_SBIconController_launchIcon)(id, SEL, id) = NULL;
static void (*orig_SBUIController_activateApplicationAnimated)(id, SEL, id) = NULL;

static id gBBServer = nil;
static id gBBLocalStore = nil;
static id gPhotosDataProvider = nil;
static id gVideosDataProvider = nil;
static BOOL gDidRegisterPhotosProvider = NO;
static BOOL gDidRegisterVideosProvider = NO;
static id (*orig_BBServer_init)(id, SEL) = NULL;
static void (*orig_BBServer_loadAllPlugins)(id, SEL) = NULL;
static void (*orig_BBLocalStore_loadAll)(id, SEL) = NULL;
static id (*orig_BBLocalStore_initWithDelegateQueue)(id, SEL, id, id) = NULL;

static void TweakAppendLog(NSString *msg) {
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
    fprintf(fp, "%s [Tweak] %s\n", ts, [msg UTF8String] ?: "");
    fclose(fp);
}

static BOOL IsBulletinPluginActive(void) {
    int tok = NOTIFY_TOKEN_INVALID;
    if (notify_register_check("com.local.transfer.bbplugin", &tok) != NOTIFY_STATUS_OK) {
        return NO;
    }
    uint64_t active = 0;
    uint32_t st = notify_get_state(tok, &active);
    notify_cancel(tok);
    return (st == NOTIFY_STATUS_OK && active != 0);
}

static NSString *TweakPercentEncodeQueryValue(NSString *val) {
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

static void TweakWritePendingDeepLink(NSString *appTarget, NSString *album, NSString *video) {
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
}

static NSString *TweakResolveNotificationTarget(NSString *target, NSString *album, NSString *video, NSString *message) {
    NSString *t = target ? [target lowercaseString] : @"";
    if ([t isEqualToString:@"videos"] || [t isEqualToString:@"video"]) return @"videos";
    if ([t isEqualToString:@"photos"] || [t isEqualToString:@"photo"]) return @"photos";
    if (video && video.length > 0) return @"videos";
    if (album && album.length > 0) return @"photos";
    if (message && ([message rangeOfString:@"视频"].location != NSNotFound || [message rangeOfString:@"影片"].location != NSNotFound)) {
        return @"videos";
    }
    return @"photos";
}

static id TweakBuildNotificationDefaultAction(NSString *targetApp, NSString *album, NSString *video) {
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
            TweakWritePendingDeepLink(@"videos", @"", videoCopy);
        };
        NSURL *probe = [NSURL URLWithString:@"videos://"];
        if (probe && [[UIApplication sharedApplication] canOpenURL:probe]) {
            NSString *urlStr = (cleanVideo.length > 0)
                ? [NSString stringWithFormat:@"videos://?transferVideo=%@", TweakPercentEncodeQueryValue(cleanVideo)]
                : @"videos://";
            NSURL *u = [NSURL URLWithString:urlStr];
            if (u) {
                if ([actionClass respondsToSelector:actionUrlBlockSel]) {
                    return ((id (*)(id, SEL, id, id))[actionClass methodForSelector:actionUrlBlockSel])(actionClass, actionUrlBlockSel, u, tapBlock);
                }
                if ([actionClass respondsToSelector:actionUrlSel]) {
                    return ((id (*)(id, SEL, id))[actionClass methodForSelector:actionUrlSel])(actionClass, actionUrlSel, u);
                }
            }
        }
        if ([actionClass respondsToSelector:actionBundleBlockSel]) {
            return ((id (*)(id, SEL, id, id))[actionClass methodForSelector:actionBundleBlockSel])(actionClass, actionBundleBlockSel, kVideosSectionID, tapBlock);
        }
        if ([actionClass respondsToSelector:actionBundleSel]) {
            return ((id (*)(id, SEL, id))[actionClass methodForSelector:actionBundleSel])(actionClass, actionBundleSel, kVideosSectionID);
        }
    } else {
        NSString *albumTarget = (cleanAlbum.length > 0) ? cleanAlbum : @"__camera_roll__";
        NSString *albumCopy = [albumTarget copy];
        void (^tapBlock)(void) = ^{
            TweakWritePendingDeepLink(@"photos", albumCopy, @"");
        };
        NSString *urlStr = [NSString stringWithFormat:@"photos-redirect://?transferAlbum=%@", TweakPercentEncodeQueryValue(albumTarget)];
        NSURL *u = [NSURL URLWithString:urlStr] ?: [NSURL URLWithString:@"photos-redirect://"];
        if (u) {
            if ([actionClass respondsToSelector:actionUrlBlockSel]) {
                return ((id (*)(id, SEL, id, id))[actionClass methodForSelector:actionUrlBlockSel])(actionClass, actionUrlBlockSel, u, tapBlock);
            }
            if ([actionClass respondsToSelector:actionUrlSel]) {
                return ((id (*)(id, SEL, id))[actionClass methodForSelector:actionUrlSel])(actionClass, actionUrlSel, u);
            }
        }
        if ([actionClass respondsToSelector:actionBundleBlockSel]) {
            return ((id (*)(id, SEL, id, id))[actionClass methodForSelector:actionBundleBlockSel])(actionClass, actionBundleBlockSel, kPhotosSectionID, tapBlock);
        }
    }

    if ([actionClass respondsToSelector:actionFactorySel]) {
        return ((id (*)(id, SEL))[actionClass methodForSelector:actionFactorySel])(actionClass, actionFactorySel);
    }
    return nil;
}

@interface NSObject (TransferSpringBoardPrivate)
+ (instancetype)sharedInstance;
- (id)model;
- (BOOL)isEditing;
- (BOOL)isShowingHomescreen;
- (id)icon;
- (void)setHighlighted:(BOOL)highlighted;
- (id)expectedIconForDisplayIdentifier:(NSString *)identifier;
- (id)applicationIconForDisplayIdentifier:(NSString *)identifier;
- (NSString *)applicationBundleID;
- (NSString *)leafIdentifier;
- (NSString *)bundleIdentifier;
- (NSString *)displayIdentifier;
- (void)reloadIconImage;
- (void)reloadIconImagePurgingImageCache:(BOOL)purge;
- (void)applicationOpenURL:(NSURL *)url publicURLsOnly:(BOOL)publicOnly;
- (void)applicationOpenURL:(NSURL *)url;
@end

static BOOL ReadDiskState(void) {
    NSError *err = nil;
    NSString *raw = [NSString stringWithContentsOfFile:kStateFilePath encoding:NSUTF8StringEncoding error:&err];
    if (!raw || err) return NO;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [trimmed isEqualToString:@"1"];
}

static void WriteDiskState(uint64_t state) {
    [[NSFileManager defaultManager] createDirectoryAtPath:kBaseDirPath
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSString *val = (state != 0) ? @"1" : @"0";
    [val writeToFile:kStateFilePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static BOOL ReadToggleState(void) {
    uint64_t toggleState = 0;
    uint64_t syncState = 0;
    BOOL hasToggle = NO;
    BOOL hasSync = NO;

    if (gToggleToken != NOTIFY_TOKEN_INVALID && notify_get_state(gToggleToken, &toggleState) == NOTIFY_STATUS_OK) {
        hasToggle = YES;
        if (toggleState != 0) return YES;
    }
    if (gStateSyncToken != NOTIFY_TOKEN_INVALID && notify_get_state(gStateSyncToken, &syncState) == NOTIFY_STATUS_OK) {
        hasSync = YES;
        if (syncState != 0) return YES;
    }

    if (!gDidInitializeFromDisk) {
        gDidInitializeFromDisk = YES;
        if (ReadDiskState()) {
            if (gToggleToken != NOTIFY_TOKEN_INVALID) {
                notify_set_state(gToggleToken, 1);
            }
            return YES;
        }
    }

    if (hasToggle || hasSync) return NO;
    return ReadDiskState();
}

static BOOL IsTransferIcon(id icon) {
    if (!icon) return NO;
    if ([icon respondsToSelector:@selector(applicationBundleID)]) {
        NSString *bid = [icon applicationBundleID];
        if (bid && [bid isEqualToString:kTransferBundleID]) return YES;
    }
    if ([icon respondsToSelector:@selector(leafIdentifier)]) {
        NSString *leaf = [icon leafIdentifier];
        if (leaf && [leaf isEqualToString:kTransferBundleID]) return YES;
    }
    return NO;
}

static BOOL IsTransferApplication(id app) {
    if (!app) return NO;
    if ([app respondsToSelector:@selector(bundleIdentifier)]) {
        NSString *bid = [app bundleIdentifier];
        if (bid && [bid isEqualToString:kTransferBundleID]) return YES;
    }
    if ([app respondsToSelector:@selector(displayIdentifier)]) {
        NSString *did = [app displayIdentifier];
        if (did && [did isEqualToString:kTransferBundleID]) return YES;
    }
    return NO;
}

static UIImage *LoadMaskedIconImage(BOOL isOn, UIImage *origImg) {
    NSArray *candidates = isOn
        ? @[@"icon-on@2x.png", @"icon-on.png", @"Icon-On-76@2x.png", @"Icon-On-76.png"]
        : @[@"icon-off@2x.png", @"icon-off.png", @"Icon-76@2x.png", @"Icon-76.png"];

    UIImage *customImg = nil;
    for (NSString *name in candidates) {
        NSString *fullPath = [kAppBundlePath stringByAppendingPathComponent:name];
        customImg = [UIImage imageWithContentsOfFile:fullPath];
        if (customImg) break;
    }

    if (!customImg) return origImg;
    if (!origImg || origImg.size.width <= 0 || origImg.size.height <= 0) return customImg;

    UIGraphicsBeginImageContextWithOptions(origImg.size, NO, origImg.scale);
    CGRect rect = CGRectMake(0, 0, origImg.size.width, origImg.size.height);
    [customImg drawInRect:rect];
    [origImg drawInRect:rect blendMode:kCGBlendModeDestinationIn alpha:1.0];
    UIImage *masked = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return masked ?: customImg;
}

static void ReloadIconObject(id icon) {
    if (!icon) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([icon respondsToSelector:@selector(reloadIconImagePurgingImageCache:)]) {
            [icon reloadIconImagePurgingImageCache:YES];
        } else if ([icon respondsToSelector:@selector(reloadIconImage)]) {
            [icon reloadIconImage];
        }
    });
}

static void ReloadTransferIconFromModel(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class icClass = objc_getClass("SBIconController");
        if (!icClass || ![icClass respondsToSelector:@selector(sharedInstance)]) return;
        id controller = [icClass sharedInstance];
        if (!controller || ![controller respondsToSelector:@selector(model)]) return;
        id model = [controller model];
        if (!model) return;

        id icon = nil;
        if ([model respondsToSelector:@selector(expectedIconForDisplayIdentifier:)]) {
            icon = [model expectedIconForDisplayIdentifier:kTransferBundleID];
        }
        if (!icon && [model respondsToSelector:@selector(applicationIconForDisplayIdentifier:)]) {
            icon = [model applicationIconForDisplayIdentifier:kTransferBundleID];
        }
        if (icon) {
            ReloadIconObject(icon);
        }
    });
}

static BOOL ProbeLocalPort8787(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(8787);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    BOOL ok = NO;
    if (rc == 0) {
        ok = YES;
    } else if (rc < 0 && errno == EINPROGRESS) {
        fd_set wfds;
        FD_ZERO(&wfds);
        FD_SET(fd, &wfds);
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 120000;
        int sel = select(fd + 1, NULL, &wfds, NULL, &tv);
        if (sel > 0) {
            int soErr = 0;
            socklen_t len = sizeof(soErr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0) {
                ok = YES;
            }
        }
    }

    close(fd);
    return ok;
}

static BOOL IsDaemonProcessAlive(void) {
    NSError *err = nil;
    NSString *raw = [NSString stringWithContentsOfFile:kDaemonPidPath encoding:NSUTF8StringEncoding error:&err];
    if (!raw || err) return NO;
    int pid = [raw intValue];
    if (pid <= 1) return NO;
    return (kill((pid_t)pid, 0) == 0 || errno == EPERM);
}

static void EnsureDaemonRunning(void) {
    if (ProbeLocalPort8787() || IsDaemonProcessAlive()) {
        return;
    }

    const char *candidates[2] = {
        [kDaemonBinPath UTF8String],
        [kFallbackDaemonBinPath UTF8String]
    };

    for (int i = 0; i < 2; i++) {
        const char *binPath = candidates[i];
        if (!binPath || access(binPath, X_OK) != 0) continue;
        pid_t pid = 0;
        char *argv[] = { (char *)binPath, NULL };
        if (posix_spawn(&pid, binPath, NULL, NULL, argv, environ) == 0) {
            return;
        }
    }
}

static void OpenLocalhostViaWorkspaceFallback(NSURL *url) {
    dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
    SEL openSel = NSSelectorFromString(@"openURL:");

    if (workspaceClass && [workspaceClass respondsToSelector:defaultSel]) {
        IMP defaultImp = [workspaceClass methodForSelector:defaultSel];
        id (*getDefault)(id, SEL) = (id (*)(id, SEL))defaultImp;
        id workspace = getDefault(workspaceClass, defaultSel);
        if (workspace && [workspace respondsToSelector:openSel]) {
            IMP openImp = [workspace methodForSelector:openSel];
            BOOL (*openFn)(id, SEL, NSURL *) = (BOOL (*)(id, SEL, NSURL *))openImp;
            if (openFn(workspace, openSel, url)) {
                return;
            }
        }
    }

    [[UIApplication sharedApplication] openURL:url];
}

static void OpenLocalhostInSafari(void) {
    NSURL *url = [NSURL URLWithString:kLocalhostUrl];
    UIApplication *app = [UIApplication sharedApplication];
    if ([app respondsToSelector:@selector(applicationOpenURL:publicURLsOnly:)]) {
        [app applicationOpenURL:url publicURLsOnly:NO];
    } else if ([app respondsToSelector:@selector(applicationOpenURL:)]) {
        [app applicationOpenURL:url];
    } else {
        OpenLocalhostViaWorkspaceFallback(url);
    }
}

static void WaitForLocalPortAndOpenSafari(uint64_t expectedGeneration) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        EnsureDaemonRunning();

        BOOL ready = NO;
        for (int attempt = 0; attempt < 160; attempt++) {
            if (gToggleGeneration != expectedGeneration || !ReadToggleState()) {
                return;
            }
            if (ProbeLocalPort8787()) {
                ready = YES;
                break;
            }
            if (attempt == 10 || attempt == 30 || attempt == 70) {
                notify_post(kNotifyStart);
                EnsureDaemonRunning();
            }
            usleep(50000);
        }

        if (!ready || gToggleGeneration != expectedGeneration || !ReadToggleState()) {
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (gToggleGeneration != expectedGeneration || !ReadToggleState()) {
                return;
            }
            OpenLocalhostInSafari();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (gToggleGeneration != expectedGeneration || !ReadToggleState()) {
                    return;
                }
                UIApplication *app = [UIApplication sharedApplication];
                if ([app respondsToSelector:@selector(isShowingHomescreen)] && [app isShowingHomescreen]) {
                    OpenLocalhostViaWorkspaceFallback([NSURL URLWithString:kLocalhostUrl]);
                }
            });
        });
    });
}

static void HandleTransferToggle(id icon) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastToggleAt < 0.25) {
        return;
    }
    gLastToggleAt = now;

    gDidInitializeFromDisk = YES;
    gToggleGeneration++;
    uint64_t currentState = ReadToggleState() ? 1 : 0;
    uint64_t nextState = (currentState == 0) ? 1 : 0;

    WriteDiskState(nextState);
    if (gToggleToken != NOTIFY_TOKEN_INVALID) {
        notify_set_state(gToggleToken, nextState);
    }
    notify_post(nextState != 0 ? kNotifyStart : kNotifyStop);
    notify_post(kNotifyToggle);

    AudioServicesPlaySystemSound(nextState != 0 ? 1104 : 1105);
    if (icon) {
        ReloadIconObject(icon);
    } else {
        ReloadTransferIconFromModel();
    }

    if (nextState == 1) {
        WaitForLocalPortAndOpenSafari(gToggleGeneration);
    }
}

static UIImage *hook_SBApplicationIcon_generateIconImage(id self, SEL _cmd, int type) {
    UIImage *orig = orig_SBApplicationIcon_generateIconImage
        ? orig_SBApplicationIcon_generateIconImage(self, _cmd, type)
        : nil;
    if (!IsTransferIcon(self)) {
        return orig;
    }
    return LoadMaskedIconImage(ReadToggleState(), orig);
}

static void hook_SBApplicationIcon_launchFromLocation(id self, SEL _cmd, int location) {
    if (IsTransferIcon(self)) {
        HandleTransferToggle(self);
        return;
    }
    if (orig_SBApplicationIcon_launchFromLocation) {
        orig_SBApplicationIcon_launchFromLocation(self, _cmd, location);
    }
}

static void hook_SBApplicationIcon_launchFromLocationContext(id self, SEL _cmd, int location, id context) {
    if (IsTransferIcon(self)) {
        HandleTransferToggle(self);
        return;
    }
    if (orig_SBApplicationIcon_launchFromLocationContext) {
        orig_SBApplicationIcon_launchFromLocationContext(self, _cmd, location, context);
    }
}

static id hook_SBApplicationIcon_badgeNumberOrString(id self, SEL _cmd) {
    if (IsTransferIcon(self)) {
        return nil;
    }
    return orig_SBApplicationIcon_badgeNumberOrString
        ? orig_SBApplicationIcon_badgeNumberOrString(self, _cmd)
        : nil;
}

static void hook_SBIconController_iconTapped(id self, SEL _cmd, id iconView) {
    BOOL editing = [self respondsToSelector:@selector(isEditing)] && [self isEditing];
    if (!editing && iconView && [iconView respondsToSelector:@selector(icon)]) {
        id icon = [iconView icon];
        if (IsTransferIcon(icon)) {
            if ([iconView respondsToSelector:@selector(setHighlighted:)]) {
                [iconView setHighlighted:NO];
            }
            HandleTransferToggle(icon);
            return;
        }
    }
    if (orig_SBIconController_iconTapped) {
        orig_SBIconController_iconTapped(self, _cmd, iconView);
    }
}

static void hook_SBIconController_launchIcon(id self, SEL _cmd, id icon) {
    if (IsTransferIcon(icon)) {
        HandleTransferToggle(icon);
        return;
    }
    if (orig_SBIconController_launchIcon) {
        orig_SBIconController_launchIcon(self, _cmd, icon);
    }
}

static BOOL IsNotificationCenterVisible(void) {
    Class ncClass = objc_getClass("SBNotificationCenterController");
    if (!ncClass) return NO;
    id ctrl = nil;
    SEL sharedIfExistsSel = NSSelectorFromString(@"sharedInstanceIfExists");
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    if ([ncClass respondsToSelector:sharedIfExistsSel]) {
        ctrl = ((id (*)(id, SEL))[ncClass methodForSelector:sharedIfExistsSel])(ncClass, sharedIfExistsSel);
    }
    if (!ctrl && [ncClass respondsToSelector:sharedSel]) {
        ctrl = ((id (*)(id, SEL))[ncClass methodForSelector:sharedSel])(ncClass, sharedSel);
    }
    SEL visibleSel = NSSelectorFromString(@"isVisible");
    if (ctrl && [ctrl respondsToSelector:visibleSel]) {
        return ((BOOL (*)(id, SEL))[ctrl methodForSelector:visibleSel])(ctrl, visibleSel);
    }
    return NO;
}

static void DismissNotificationCenterIfVisible(void) {
    if (!IsNotificationCenterVisible()) return;
    Class ncClass = objc_getClass("SBNotificationCenterController");
    if (!ncClass) return;
    id ctrl = nil;
    SEL sharedIfExistsSel = NSSelectorFromString(@"sharedInstanceIfExists");
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    if ([ncClass respondsToSelector:sharedIfExistsSel]) {
        ctrl = ((id (*)(id, SEL))[ncClass methodForSelector:sharedIfExistsSel])(ncClass, sharedIfExistsSel);
    }
    if (!ctrl && [ncClass respondsToSelector:sharedSel]) {
        ctrl = ((id (*)(id, SEL))[ncClass methodForSelector:sharedSel])(ncClass, sharedSel);
    }
    SEL dismissSel = NSSelectorFromString(@"dismissAnimated:");
    if (ctrl && [ctrl respondsToSelector:dismissSel]) {
        ((void (*)(id, SEL, BOOL))[ctrl methodForSelector:dismissSel])(ctrl, dismissSel, YES);
    }
}

static void hook_SBUIController_activateApplicationAnimated(id self, SEL _cmd, id app) {
    if (IsTransferApplication(app)) {
        if (ReadToggleState()) {
            DismissNotificationCenterIfVisible();
            OpenLocalhostInSafari();
            return;
        }
        HandleTransferToggle(nil);
        return;
    }
    if (orig_SBUIController_activateApplicationAnimated) {
        orig_SBUIController_activateApplicationAnimated(self, _cmd, app);
    }
}

typedef SInt32 (*TweakCFUserNotificationDisplayNoticeFn)(
    CFTimeInterval timeout,
    CFOptionFlags flags,
    CFURLRef iconURL,
    CFURLRef soundURL,
    CFURLRef localizationURL,
    CFStringRef alertHeader,
    CFStringRef alertMessage,
    CFStringRef defaultButtonTitle
);

static void ShowFallbackBannerNotice(NSString *title, NSString *message) {
    NSString *header = (title && title.length > 0) ? [title copy] : @"上传完成";
    NSString *body = (message && message.length > 0) ? [message copy] : @"";
    if (body.length == 0) return;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        void *sym = dlsym(RTLD_DEFAULT, "CFUserNotificationDisplayNotice");
        if (!sym) return;
        TweakCFUserNotificationDisplayNoticeFn displayNotice = (TweakCFUserNotificationDisplayNoticeFn)sym;
        displayNotice(15.0,
                      0,
                      NULL,
                      NULL,
                      NULL,
                      (__bridge CFStringRef)header,
                      (__bridge CFStringRef)body,
                      (__bridge CFStringRef)@"知道了");
    });
}

static void RegisterSingleBulletinProvider(id provider, NSString *label) {
    if (!provider) return;

    if (gBBLocalStore) {
        SEL addMigSel = NSSelectorFromString(@"addDataProvider:performMigration:");
        SEL addSel = NSSelectorFromString(@"addDataProvider:");
        if ([gBBLocalStore respondsToSelector:addMigSel]) {
            ((void (*)(id, SEL, id, BOOL))[gBBLocalStore methodForSelector:addMigSel])(
                gBBLocalStore, addMigSel, provider, NO);
            TweakAppendLog([NSString stringWithFormat:@"Registered %@ via BBLocalDataProviderStore (performMigration:NO)", label]);
            return;
        }
        if ([gBBLocalStore respondsToSelector:addSel]) {
            ((void (*)(id, SEL, id))[gBBLocalStore methodForSelector:addSel])(
                gBBLocalStore, addSel, provider);
            TweakAppendLog([NSString stringWithFormat:@"Registered %@ via BBLocalDataProviderStore (addDataProvider:)", label]);
            return;
        }
    }

    if (gBBServer) {
        SEL addSrvSel = NSSelectorFromString(@"_addDataProvider:sortSectionsNow:");
        if ([gBBServer respondsToSelector:addSrvSel]) {
            __unsafe_unretained dispatch_queue_t *queuePtr = (__unsafe_unretained dispatch_queue_t *)dlsym(RTLD_DEFAULT, "__BBServerQueue");
            dispatch_queue_t bbQueue = (queuePtr && *queuePtr) ? *queuePtr : nil;
            void (^regBlock)(void) = ^{
                ((void (*)(id, SEL, id, BOOL))[gBBServer methodForSelector:addSrvSel])(
                    gBBServer, addSrvSel, provider, YES);
                TweakAppendLog([NSString stringWithFormat:@"Registered %@ via BBServer (_addDataProvider:sortSectionsNow:YES)", label]);
            };
            if (bbQueue) {
                dispatch_async(bbQueue, regBlock);
            } else {
                regBlock();
            }
            return;
        }
    }
}

static void EnsureSectionEnabledInBBServer(NSString *sectionID, NSString *displayName) {
    if (!gBBServer || !sectionID || sectionID.length == 0) return;

    __unsafe_unretained dispatch_queue_t *queuePtr = (__unsafe_unretained dispatch_queue_t *)dlsym(RTLD_DEFAULT, "__BBServerQueue");
    dispatch_queue_t bbQueue = (queuePtr && *queuePtr) ? *queuePtr : nil;
    NSString *secCopy = [sectionID copy];
    NSString *nameCopy = [displayName copy];

    void (^ensureBlock)(void) = ^{
        SEL getInfoPrivSel = NSSelectorFromString(@"_sectionInfoForSectionID:");
        SEL getInfoSel = NSSelectorFromString(@"sectionInfoForSectionID:");
        SEL setInfoSel = NSSelectorFromString(@"setSectionInfo:forSectionID:");

        id info = nil;
        if ([gBBServer respondsToSelector:getInfoPrivSel]) {
            info = ((id (*)(id, SEL, id))[gBBServer methodForSelector:getInfoPrivSel])(gBBServer, getInfoPrivSel, secCopy);
        } else if ([gBBServer respondsToSelector:getInfoSel]) {
            info = ((id (*)(id, SEL, id))[gBBServer methodForSelector:getInfoSel])(gBBServer, getInfoSel, secCopy);
        }

        BOOL createdNew = NO;
        if (!info) {
            Class infoClass = objc_getClass("BBSectionInfo");
            if (!infoClass) return;
            SEL defaultInfoSel = NSSelectorFromString(@"defaultSectionInfoForType:");
            if ([infoClass respondsToSelector:defaultInfoSel]) {
                info = ((id (*)(id, SEL, NSInteger))[infoClass methodForSelector:defaultInfoSel])(infoClass, defaultInfoSel, 0);
            }
            if (!info) info = [[infoClass alloc] init];
            createdNew = YES;
        } else if ([info respondsToSelector:@selector(copy)]) {
            info = [info copy];
        }
        if (!info) return;

        BOOL needsUpdate = createdNew;
        SEL showsNCSel = NSSelectorFromString(@"showsInNotificationCenter");
        SEL alertTypeSel = NSSelectorFromString(@"alertType");
        SEL allowsSel = NSSelectorFromString(@"allowsNotifications");
        SEL enabledSel = NSSelectorFromString(@"enabled");

        if ([info respondsToSelector:showsNCSel] && !((BOOL (*)(id, SEL))[info methodForSelector:showsNCSel])(info, showsNCSel)) {
            needsUpdate = YES;
        }
        if ([info respondsToSelector:alertTypeSel] && ((NSUInteger (*)(id, SEL))[info methodForSelector:alertTypeSel])(info, alertTypeSel) == 0) {
            needsUpdate = YES;
        }
        if ([info respondsToSelector:allowsSel] && !((BOOL (*)(id, SEL))[info methodForSelector:allowsSel])(info, allowsSel)) {
            needsUpdate = YES;
        }
        if ([info respondsToSelector:enabledSel] && !((BOOL (*)(id, SEL))[info methodForSelector:enabledSel])(info, enabledSel)) {
            needsUpdate = YES;
        }

        if (!needsUpdate) return;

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

        if (createdNew && [info respondsToSelector:setSectionIDSel]) {
            ((void (*)(id, SEL, id))[info methodForSelector:setSectionIDSel])(info, setSectionIDSel, secCopy);
        }
        if (createdNew && nameCopy.length > 0 && [info respondsToSelector:setDisplayNameSel]) {
            ((void (*)(id, SEL, id))[info methodForSelector:setDisplayNameSel])(info, setDisplayNameSel, nameCopy);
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

        if ([gBBServer respondsToSelector:setInfoSel]) {
            ((void (*)(id, SEL, id, id))[gBBServer methodForSelector:setInfoSel])(gBBServer, setInfoSel, info, secCopy);
            TweakAppendLog([NSString stringWithFormat:@"Enabled BBSectionInfo for %@ (banner + Notification Center)", secCopy]);
        }
    };

    if (bbQueue) {
        dispatch_async(bbQueue, ensureBlock);
    } else {
        ensureBlock();
    }
}

static void EnsureBulletinDataProviderRegistered(void) {
    if (!gBBLocalStore && !gBBServer) {
        return;
    }

    NSString *bundlePath = @"/System/Library/BulletinBoardPlugins/TransferBulletin.bundle";
    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
    if (!bundle) {
        TweakAppendLog(@"TransferBulletin.bundle not found on disk");
        return;
    }
    NSError *loadErr = nil;
    if (![bundle isLoaded] && ![bundle loadAndReturnError:&loadErr]) {
        TweakAppendLog([NSString stringWithFormat:@"Failed to load TransferBulletin.bundle: %@",
                        loadErr.localizedDescription ?: @"unknown"]);
        return;
    }

    if (!gDidRegisterPhotosProvider) {
        gDidRegisterPhotosProvider = YES;
        Class photosClass = objc_getClass("TransferPhotosBulletinProvider");
        if (photosClass) {
            SEL sharedSel = NSSelectorFromString(@"sharedProvider");
            if ([photosClass respondsToSelector:sharedSel]) {
                gPhotosDataProvider = ((id (*)(id, SEL))[photosClass methodForSelector:sharedSel])(photosClass, sharedSel);
            } else {
                gPhotosDataProvider = [[photosClass alloc] init];
            }
            if (gPhotosDataProvider && !IsBulletinPluginActive()) {
                RegisterSingleBulletinProvider(gPhotosDataProvider, @"TransferPhotosBulletinProvider (com.apple.mobileslideshow)");
            } else if (gPhotosDataProvider) {
                RegisterSingleBulletinProvider(gPhotosDataProvider, @"TransferPhotosBulletinProvider (com.apple.mobileslideshow)");
            }
        }
    }

    if (!gDidRegisterVideosProvider) {
        gDidRegisterVideosProvider = YES;
        Class videosClass = objc_getClass("TransferVideosBulletinProvider");
        if (videosClass) {
            SEL sharedSel = NSSelectorFromString(@"sharedProvider");
            if ([videosClass respondsToSelector:sharedSel]) {
                gVideosDataProvider = ((id (*)(id, SEL))[videosClass methodForSelector:sharedSel])(videosClass, sharedSel);
            } else {
                gVideosDataProvider = [[videosClass alloc] init];
            }
            if (gVideosDataProvider) {
                RegisterSingleBulletinProvider(gVideosDataProvider, @"TransferVideosBulletinProvider (com.apple.videos)");
            }
        }
    }

    EnsureSectionEnabledInBBServer(kPhotosSectionID, @"照片");
    EnsureSectionEnabledInBBServer(kVideosSectionID, @"视频");
}

static id hook_BBServer_init(id self, SEL _cmd) {
    id res = orig_BBServer_init ? orig_BBServer_init(self, _cmd) : self;
    if (res) {
        gBBServer = res;
    }
    return res;
}

static void hook_BBServer_loadAllPlugins(id self, SEL _cmd) {
    gBBServer = self;
    if (orig_BBServer_loadAllPlugins) {
        orig_BBServer_loadAllPlugins(self, _cmd);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        EnsureBulletinDataProviderRegistered();
    });
}

static id hook_BBLocalStore_initWithDelegateQueue(id self, SEL _cmd, id delegate, id queue) {
    id res = orig_BBLocalStore_initWithDelegateQueue
        ? orig_BBLocalStore_initWithDelegateQueue(self, _cmd, delegate, queue)
        : self;
    if (res) {
        gBBLocalStore = res;
    }
    return res;
}

static void hook_BBLocalStore_loadAll(id self, SEL _cmd) {
    gBBLocalStore = self;
    if (orig_BBLocalStore_loadAll) {
        orig_BBLocalStore_loadAll(self, _cmd);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        EnsureBulletinDataProviderRegistered();
    });
}

static void PresentSystemUploadNotification(NSString *target, NSString *title, NSString *message, NSString *album, NSString *video) {
    NSString *safeMsg = (message && message.length > 0) ? message : @"";
    if (safeMsg.length == 0) return;

    NSString *resolvedTarget = TweakResolveNotificationTarget(target, album, video, safeMsg);
    BOOL isVideos = [resolvedTarget isEqualToString:@"videos"];
    NSString *targetSectionID = isVideos ? kVideosSectionID : kPhotosSectionID;
    NSString *defaultTitle = isVideos ? @"视频" : @"照片";
    NSString *safeTitle = (title && title.length > 0 && ![title isEqualToString:@"上传完成"] && ![title isEqualToString:@"Transfer"])
        ? title
        : defaultTitle;

    EnsureSectionEnabledInBBServer(targetSectionID, defaultTitle);

    dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY);
    Class reqClass = objc_getClass("BBBulletinRequest");
    Class bannerClass = objc_getClass("SBBulletinBannerController");
    Class soundClass = objc_getClass("BBSound");

    if (reqClass) {
        id req = [[reqClass alloc] init];
        if (req) {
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

            NSDate *now = [NSDate date];
            NSString *uniqueId = [NSString stringWithFormat:@"com.local.transfer.%@.%llu.%u",
                                  resolvedTarget,
                                  (unsigned long long)([now timeIntervalSince1970] * 1000.0),
                                  (unsigned)arc4random()];

            if ([req respondsToSelector:setTitleSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setTitleSel])(req, setTitleSel, safeTitle);
            }
            if ([req respondsToSelector:setMsgSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setMsgSel])(req, setMsgSel, safeMsg);
            }
            if ([req respondsToSelector:setSecIDSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setSecIDSel])(req, setSecIDSel, targetSectionID);
            }
            if ([req respondsToSelector:setSecSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setSecSel])(req, setSecSel, targetSectionID);
            }
            if ([req respondsToSelector:setDateSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setDateSel])(req, setDateSel, now);
            }
            if ([req respondsToSelector:setPubDateSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setPubDateSel])(req, setPubDateSel, now);
            }
            if ([req respondsToSelector:setLastIntSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setLastIntSel])(req, setLastIntSel, now);
            }
            if ([req respondsToSelector:setRecencySel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setRecencySel])(req, setRecencySel, now);
            }
            if ([req respondsToSelector:setUnreadSel]) {
                ((void (*)(id, SEL, BOOL))[req methodForSelector:setUnreadSel])(req, setUnreadSel, YES);
            }
            if ([req respondsToSelector:setClearSel]) {
                ((void (*)(id, SEL, BOOL))[req methodForSelector:setClearSel])(req, setClearSel, YES);
            }
            if ([req respondsToSelector:setRidSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setRidSel])(req, setRidSel, uniqueId);
            }
            if ([req respondsToSelector:setPidSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setPidSel])(req, setPidSel, uniqueId);
            }
            if ([req respondsToSelector:setActionSel]) {
                id act = TweakBuildNotificationDefaultAction(resolvedTarget, album, video);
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

            if (gBBServer) {
                SEL pubLS = NSSelectorFromString(@"publishBulletin:destinations:alwaysToLockScreen:");
                SEL pubPlain = NSSelectorFromString(@"publishBulletin:destinations:");
                __unsafe_unretained dispatch_queue_t *queuePtr = (__unsafe_unretained dispatch_queue_t *)dlsym(RTLD_DEFAULT, "__BBServerQueue");
                dispatch_queue_t bbQueue = (queuePtr && *queuePtr) ? *queuePtr : nil;
                if ([gBBServer respondsToSelector:pubLS]) {
                    void (^pubBlock)(void) = ^{
                        ((void (*)(id, SEL, id, unsigned long long, BOOL))[gBBServer methodForSelector:pubLS])(
                            gBBServer, pubLS, req, 15ULL, NO);
                    };
                    if (bbQueue) {
                        dispatch_async(bbQueue, pubBlock);
                    } else {
                        pubBlock();
                    }
                    TweakAppendLog([NSString stringWithFormat:@"Published [%@] fallback bulletin via BBServer (alwaysToLockScreen:)", targetSectionID]);
                    return;
                }
                if ([gBBServer respondsToSelector:pubPlain]) {
                    void (^pubBlock)(void) = ^{
                        ((void (*)(id, SEL, id, unsigned long long))[gBBServer methodForSelector:pubPlain])(
                            gBBServer, pubPlain, req, 15ULL);
                    };
                    if (bbQueue) {
                        dispatch_async(bbQueue, pubBlock);
                    } else {
                        pubBlock();
                    }
                    TweakAppendLog([NSString stringWithFormat:@"Published [%@] fallback bulletin via BBServer (publishBulletin:destinations:)", targetSectionID]);
                    return;
                }
            }

            if (bannerClass) {
                id ctrl = nil;
                SEL sharedIfExistsSel = NSSelectorFromString(@"sharedInstanceIfExists");
                SEL sharedSel = NSSelectorFromString(@"sharedInstance");
                if ([bannerClass respondsToSelector:sharedIfExistsSel]) {
                    ctrl = ((id (*)(id, SEL))[bannerClass methodForSelector:sharedIfExistsSel])(bannerClass, sharedIfExistsSel);
                }
                if (!ctrl && [bannerClass respondsToSelector:sharedSel]) {
                    ctrl = ((id (*)(id, SEL))[bannerClass methodForSelector:sharedSel])(bannerClass, sharedSel);
                }

                if (ctrl) {
                    SEL addSel3 = NSSelectorFromString(@"observer:addBulletin:forFeed:");
                    SEL addSel5 = NSSelectorFromString(@"observer:addBulletin:forFeed:playLightsAndSirens:withReply:");
                    if ([ctrl respondsToSelector:addSel3]) {
                        ((void (*)(id, SEL, id, id, unsigned long long))[ctrl methodForSelector:addSel3])(ctrl, addSel3, nil, req, 2ULL);
                        AudioServicesPlaySystemSound(1007);
                        TweakAppendLog([NSString stringWithFormat:@"Delivered [%@] banner fallback via SBBulletinBannerController (forFeed:)", targetSectionID]);
                        return;
                    }
                    if ([ctrl respondsToSelector:addSel5]) {
                        ((void (*)(id, SEL, id, id, unsigned long long, BOOL, id))[ctrl methodForSelector:addSel5])(ctrl, addSel5, nil, req, 2ULL, YES, nil);
                        AudioServicesPlaySystemSound(1007);
                        TweakAppendLog([NSString stringWithFormat:@"Delivered [%@] banner fallback via SBBulletinBannerController (playLightsAndSirens:)", targetSectionID]);
                        return;
                    }
                }
            }
        }
    }

    TweakAppendLog(@"Falling back to CFUserNotificationDisplayNotice");
    ShowFallbackBannerNotice(safeTitle, safeMsg);
}

static void DrainFallbackNotificationPayloads(void) {
    void (^handleOne)(NSDictionary *) = ^(NSDictionary *payload) {
        if (!payload || ![payload isKindOfClass:[NSDictionary class]]) return;
        NSString *target = [payload[@"target"] isKindOfClass:[NSString class]] ? payload[@"target"] : @"";
        NSString *title = [payload[@"title"] isKindOfClass:[NSString class]] ? payload[@"title"] : @"";
        NSString *message = [payload[@"message"] isKindOfClass:[NSString class]] ? payload[@"message"] : @"";
        NSString *album = [payload[@"album"] isKindOfClass:[NSString class]] ? payload[@"album"] : @"";
        NSString *video = [payload[@"video"] isKindOfClass:[NSString class]] ? payload[@"video"] : @"";
        if (message.length > 0) {
            PresentSystemUploadNotification(target, title, message, album, video);
        }
    };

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
        handleOne(payload);
    }

    if ([[NSFileManager defaultManager] fileExistsAtPath:kNotifyPlistPath]) {
        NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:kNotifyPlistPath];
        unlink([kNotifyPlistPath UTF8String]);
        handleOne(payload);
    }
}

__attribute__((constructor))
static void TransferToggleInit(void) {
    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier];
    if (!bundleId || ![bundleId isEqualToString:@"com.apple.springboard"]) {
        return;
    }

    if (notify_register_check(kNotifyTweakActive, &gTweakActiveToken) == NOTIFY_STATUS_OK) {
        notify_set_state(gTweakActiveToken, 1);
    }
    notify_register_check(kNotifyToggle, &gToggleToken);
    notify_register_check(kNotifyStateSync, &gStateSyncToken);

    notify_register_dispatch(kNotifyStateSync, &gStateWatchToken, dispatch_get_main_queue(), ^(int token) {
        uint64_t syncVal = 0;
        if (notify_get_state(token, &syncVal) == NOTIFY_STATUS_OK && gToggleToken != NOTIFY_TOKEN_INVALID) {
            gDidInitializeFromDisk = YES;
            notify_set_state(gToggleToken, syncVal != 0 ? 1 : 0);
        }
        ReloadTransferIconFromModel();
    });

    notify_register_dispatch(kNotifyToggle, &gToggleWatchToken, dispatch_get_main_queue(), ^(int token) {
        (void)token;
        ReloadTransferIconFromModel();
    });

    notify_register_dispatch(kNotifyUploadComplete, &gUploadNotifyWatchToken, dispatch_get_main_queue(), ^(int token) {
        (void)token;
        // Let TransferBulletin.bundle exclusively consume notify_queue when active
        if (IsBulletinPluginActive()) {
            return;
        }
        DrainFallbackNotificationPayloads();
    });

    dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY);
    Class bbServerClass = objc_getClass("BBServer");
    if (bbServerClass) {
        if (class_getInstanceMethod(bbServerClass, @selector(init))) {
            MSHookMessageEx(
                bbServerClass,
                @selector(init),
                (IMP)hook_BBServer_init,
                (IMP *)&orig_BBServer_init
            );
        }
        SEL loadAllPluginsSel = NSSelectorFromString(@"_loadAllDataProviderPluginBundles");
        if (class_getInstanceMethod(bbServerClass, loadAllPluginsSel)) {
            MSHookMessageEx(
                bbServerClass,
                loadAllPluginsSel,
                (IMP)hook_BBServer_loadAllPlugins,
                (IMP *)&orig_BBServer_loadAllPlugins
            );
        }
    }

    Class bbLocalStoreClass = objc_getClass("BBLocalDataProviderStore");
    if (bbLocalStoreClass) {
        SEL initDelQSel = NSSelectorFromString(@"initWithDelegate:queue:");
        if (class_getInstanceMethod(bbLocalStoreClass, initDelQSel)) {
            MSHookMessageEx(
                bbLocalStoreClass,
                initDelQSel,
                (IMP)hook_BBLocalStore_initWithDelegateQueue,
                (IMP *)&orig_BBLocalStore_initWithDelegateQueue
            );
        }
        SEL loadAllSel = NSSelectorFromString(@"loadAllDataProviders");
        if (class_getInstanceMethod(bbLocalStoreClass, loadAllSel)) {
            MSHookMessageEx(
                bbLocalStoreClass,
                loadAllSel,
                (IMP)hook_BBLocalStore_loadAll,
                (IMP *)&orig_BBLocalStore_loadAll
            );
        }
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        EnsureBulletinDataProviderRegistered();
    });

    Class iconClass = objc_getClass("SBApplicationIcon");
    if (iconClass) {
        if (class_getInstanceMethod(iconClass, @selector(generateIconImage:))) {
            MSHookMessageEx(
                iconClass,
                @selector(generateIconImage:),
                (IMP)hook_SBApplicationIcon_generateIconImage,
                (IMP *)&orig_SBApplicationIcon_generateIconImage
            );
        }
        if (class_getInstanceMethod(iconClass, @selector(launchFromLocation:))) {
            MSHookMessageEx(
                iconClass,
                @selector(launchFromLocation:),
                (IMP)hook_SBApplicationIcon_launchFromLocation,
                (IMP *)&orig_SBApplicationIcon_launchFromLocation
            );
        }
        if (class_getInstanceMethod(iconClass, @selector(launchFromLocation:context:))) {
            MSHookMessageEx(
                iconClass,
                @selector(launchFromLocation:context:),
                (IMP)hook_SBApplicationIcon_launchFromLocationContext,
                (IMP *)&orig_SBApplicationIcon_launchFromLocationContext
            );
        }
        if (class_getInstanceMethod(iconClass, @selector(badgeNumberOrString))) {
            MSHookMessageEx(
                iconClass,
                @selector(badgeNumberOrString),
                (IMP)hook_SBApplicationIcon_badgeNumberOrString,
                (IMP *)&orig_SBApplicationIcon_badgeNumberOrString
            );
        }
    }

    Class iconControllerClass = objc_getClass("SBIconController");
    if (iconControllerClass) {
        if (class_getInstanceMethod(iconControllerClass, @selector(iconTapped:))) {
            MSHookMessageEx(
                iconControllerClass,
                @selector(iconTapped:),
                (IMP)hook_SBIconController_iconTapped,
                (IMP *)&orig_SBIconController_iconTapped
            );
        }
        if (class_getInstanceMethod(iconControllerClass, @selector(_launchIcon:))) {
            MSHookMessageEx(
                iconControllerClass,
                @selector(_launchIcon:),
                (IMP)hook_SBIconController_launchIcon,
                (IMP *)&orig_SBIconController_launchIcon
            );
        }
    }

    Class uiControllerClass = objc_getClass("SBUIController");
    if (uiControllerClass) {
        if (class_getInstanceMethod(uiControllerClass, @selector(activateApplicationAnimated:))) {
            MSHookMessageEx(
                uiControllerClass,
                @selector(activateApplicationAnimated:),
                (IMP)hook_SBUIController_activateApplicationAnimated,
                (IMP *)&orig_SBUIController_activateApplicationAnimated
            );
        }
    }
}
