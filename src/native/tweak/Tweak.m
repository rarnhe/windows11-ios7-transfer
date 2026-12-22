#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#include <substrate.h>
#include <notify.h>
#include <dlfcn.h>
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
static const char *kNotifyToggle = "com.local.jsc.toggle";
static const char *kNotifyStart = "com.local.jsc.start";
static const char *kNotifyStop = "com.local.jsc.stop";
static const char *kNotifyStateSync = "com.local.jsc.state";
static const char *kNotifyTweakActive = "com.local.jsc.tweak";
static const char *kNotifyUploadComplete = "com.local.jsc.notify";
static NSString *const kLocalhostUrl = @"http://127.0.0.1:8787/";
static NSString *const kAppBundlePath = @"/Applications/Transfer.app";
static NSString *const kBaseDirPath = @"/var/mobile/JSCTools";
static NSString *const kStateFilePath = @"/var/mobile/JSCTools/.state";
static NSString *const kNotifyPlistPath = @"/var/mobile/JSCTools/.notify.plist";
static NSString *const kDaemonLogPath = @"/var/mobile/JSCTools/daemon.log";
static NSString *const kDaemonPidPath = @"/var/mobile/JSCTools/daemon.pid";
static NSString *const kDaemonBinPath = @"/usr/local/bin/jsc_daemon";
static NSString *const kFallbackDaemonBinPath = @"/Applications/Transfer.app/daemon/jsc_daemon";

static int gToggleToken = NOTIFY_TOKEN_INVALID;
static int gStateSyncToken = NOTIFY_TOKEN_INVALID;
static int gTweakActiveToken = NOTIFY_TOKEN_INVALID;
static int gToggleWatchToken = NOTIFY_TOKEN_INVALID;
static int gStateWatchToken = NOTIFY_TOKEN_INVALID;
static int gUploadNotifyWatchToken = NOTIFY_TOKEN_INVALID;
static BOOL gDidInitializeFromDisk = NO;
static uint64_t gToggleGeneration = 0;
static CFAbsoluteTime gLastToggleAt = 0;
static id gBBServer = nil;
static id gSettingsGateway = nil;

static UIImage *(*orig_SBApplicationIcon_generateIconImage)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocation)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocationContext)(id, SEL, int, id) = NULL;
static id (*orig_SBApplicationIcon_badgeNumberOrString)(id, SEL) = NULL;
static void (*orig_SBIconController_iconTapped)(id, SEL, id) = NULL;
static void (*orig_SBIconController_launchIcon)(id, SEL, id) = NULL;
static void (*orig_SBUIController_activateApplicationAnimated)(id, SEL, id) = NULL;
static id (*orig_BBServer_init)(id, SEL) = NULL;
static id (*orig_BBServer_initWithQueue)(id, SEL, id) = NULL;
static void (*orig_BBServer_publishBulletin)(id, SEL, id, unsigned long long, BOOL) = NULL;

static void TweakAppendLog(NSString *msg) {
    if (!msg) return;
    FILE *fp = fopen([kDaemonLogPath UTF8String], "a");
    if (!fp) return;
    time_t now = time(NULL);
    struct tm tmBuf;
    localtime_r(&now, &tmBuf);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmBuf);
    fprintf(fp, "%s [Tweak] %s\n", ts, [msg UTF8String] ?: "");
    fclose(fp);
}

static id hook_BBServer_init(id self, SEL _cmd) {
    id res = orig_BBServer_init ? orig_BBServer_init(self, _cmd) : self;
    if (res) {
        gBBServer = res;
    }
    return res;
}

static id hook_BBServer_initWithQueue(id self, SEL _cmd, id queue) {
    id res = orig_BBServer_initWithQueue ? orig_BBServer_initWithQueue(self, _cmd, queue) : self;
    if (res) {
        gBBServer = res;
    }
    return res;
}

static void hook_BBServer_publishBulletin(id self, SEL _cmd, id bulletin, unsigned long long destinations, BOOL alwaysToLockScreen) {
    if (!gBBServer && self) {
        gBBServer = self;
    }
    if (orig_BBServer_publishBulletin) {
        orig_BBServer_publishBulletin(self, _cmd, bulletin, destinations, alwaysToLockScreen);
    }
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

static void EnsureTransferNotificationSectionEnabled(void) {
    static BOOL sChecked = NO;
    if (sChecked) return;

    dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY);
    Class gwClass = objc_getClass("BBSettingsGateway");
    if (!gwClass) return;

    if (!gSettingsGateway) {
        gSettingsGateway = [[gwClass alloc] init];
    }
    if (!gSettingsGateway) return;

    SEL getSel = NSSelectorFromString(@"getSectionInfoWithCompletion:");
    if (![gSettingsGateway respondsToSelector:getSel]) return;

    sChecked = YES;
    void (^completion)(NSArray *) = ^(NSArray *sections) {
        BOOL found = NO;
        SEL secIdSel = NSSelectorFromString(@"sectionID");
        if ([sections isKindOfClass:[NSArray class]]) {
            for (id sec in sections) {
                if ([sec respondsToSelector:secIdSel]) {
                    id sid = ((id (*)(id, SEL))[sec methodForSelector:secIdSel])(sec, secIdSel);
                    if ([sid isKindOfClass:[NSString class]] && [(NSString *)sid isEqualToString:kTransferBundleID]) {
                        found = YES;
                        break;
                    }
                }
            }
        }
        if (found) {
            return;
        }

        Class infoClass = objc_getClass("BBSectionInfo");
        if (!infoClass) return;
        id info = nil;
        SEL defaultInfoSel = NSSelectorFromString(@"defaultSectionInfoForType:");
        if ([infoClass respondsToSelector:defaultInfoSel]) {
            info = ((id (*)(id, SEL, NSInteger))[infoClass methodForSelector:defaultInfoSel])(infoClass, defaultInfoSel, 0);
        }
        if (!info) {
            info = [[infoClass alloc] init];
        }
        if (!info) return;

        SEL setSectionIDSel = NSSelectorFromString(@"setSectionID:");
        SEL setDisplayNameSel = NSSelectorFromString(@"setDisplayName:");
        SEL setShowsNCSel = NSSelectorFromString(@"setShowsInNotificationCenter:");
        SEL setShowsLSSel = NSSelectorFromString(@"setShowsInLockScreen:");
        SEL setShowsPreviewSel = NSSelectorFromString(@"setShowsMessagePreview:");
        SEL setAlertTypeSel = NSSelectorFromString(@"setAlertType:");
        SEL setPushSettingsSel = NSSelectorFromString(@"setPushSettings:");
        SEL setNcLimitSel = NSSelectorFromString(@"setNotificationCenterLimit:");
        SEL setAllowsSel = NSSelectorFromString(@"setAllowsNotifications:");
        SEL setSuppressSel = NSSelectorFromString(@"setSuppressFromSettings:");

        if ([info respondsToSelector:setSectionIDSel]) {
            ((void (*)(id, SEL, id))[info methodForSelector:setSectionIDSel])(info, setSectionIDSel, kTransferBundleID);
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
        if ([info respondsToSelector:setSuppressSel]) {
            ((void (*)(id, SEL, BOOL))[info methodForSelector:setSuppressSel])(info, setSuppressSel, NO);
        }

        SEL saveSel = NSSelectorFromString(@"setSectionInfo:forSectionID:");
        if (gSettingsGateway && [gSettingsGateway respondsToSelector:saveSel]) {
            ((void (*)(id, SEL, id, id))[gSettingsGateway methodForSelector:saveSel])(gSettingsGateway, saveSel, info, kTransferBundleID);
            TweakAppendLog(@"Registered Transfer notification section in BBSettingsGateway");
        }
    };

    ((void (*)(id, SEL, id))[gSettingsGateway methodForSelector:getSel])(gSettingsGateway, getSel, completion);
}

static void PresentSystemUploadNotification(NSString *title, NSString *message) {
    NSString *safeTitle = (title && title.length > 0) ? title : @"上传完成";
    NSString *safeMsg = (message && message.length > 0) ? message : @"";
    if (safeMsg.length == 0) return;

    EnsureTransferNotificationSectionEnabled();

    // Primary path: native iOS 7 UILocalNotification via SBApplication (persists in Notification Center)
    Class appCtrlClass = objc_getClass("SBApplicationController");
    if (appCtrlClass) {
        id appCtrl = nil;
        SEL sharedSel = NSSelectorFromString(@"sharedInstance");
        if ([appCtrlClass respondsToSelector:sharedSel]) {
            appCtrl = ((id (*)(id, SEL))[appCtrlClass methodForSelector:sharedSel])(appCtrlClass, sharedSel);
        }
        id transferApp = nil;
        if (appCtrl) {
            SEL byDisplaySel = NSSelectorFromString(@"applicationWithDisplayIdentifier:");
            SEL byBundleSel = NSSelectorFromString(@"applicationWithBundleIdentifier:");
            if ([appCtrl respondsToSelector:byDisplaySel]) {
                transferApp = ((id (*)(id, SEL, id))[appCtrl methodForSelector:byDisplaySel])(appCtrl, byDisplaySel, kTransferBundleID);
            }
            if (!transferApp && [appCtrl respondsToSelector:byBundleSel]) {
                transferApp = ((id (*)(id, SEL, id))[appCtrl methodForSelector:byBundleSel])(appCtrl, byBundleSel, kTransferBundleID);
            }
        }

        if (transferApp) {
            UILocalNotification *notif = [[UILocalNotification alloc] init];
            NSString *bodyText = (safeTitle.length > 0 && ![safeMsg hasPrefix:safeTitle])
                ? [NSString stringWithFormat:@"%@：%@", safeTitle, safeMsg]
                : safeMsg;
            notif.alertBody = bodyText;
            notif.alertAction = @"查看";
            notif.hasAction = YES;
            notif.soundName = UILocalNotificationDefaultSoundName;
            notif.timeZone = [NSTimeZone defaultTimeZone];
            notif.userInfo = @{
                @"source": @"com.local.transfer.upload",
                @"title": safeTitle,
                @"message": safeMsg
            };

            SEL presentNowSel = NSSelectorFromString(@"presentLocalNotificationNow:");
            SEL schedOneSel = NSSelectorFromString(@"scheduleLocalNotification:");
            SEL schedManySel = NSSelectorFromString(@"scheduleLocalNotifications:");
            SEL existingSel = NSSelectorFromString(@"scheduledLocalNotifications");
            SEL fireSel = NSSelectorFromString(@"_fireNotification:");

            if ([transferApp respondsToSelector:presentNowSel]) {
                ((void (*)(id, SEL, id))[transferApp methodForSelector:presentNowSel])(transferApp, presentNowSel, notif);
                TweakAppendLog(@"Delivered native UILocalNotification via presentLocalNotificationNow:");
                return;
            }
            if ([transferApp respondsToSelector:schedOneSel]) {
                notif.fireDate = [NSDate dateWithTimeIntervalSinceNow:0.25];
                ((void (*)(id, SEL, id))[transferApp methodForSelector:schedOneSel])(transferApp, schedOneSel, notif);
                TweakAppendLog(@"Delivered native UILocalNotification via scheduleLocalNotification:");
                return;
            }
            if ([transferApp respondsToSelector:schedManySel]) {
                notif.fireDate = [NSDate dateWithTimeIntervalSinceNow:0.25];
                NSMutableArray *merged = [NSMutableArray array];
                NSDate *now = [NSDate date];
                if ([transferApp respondsToSelector:existingSel]) {
                    id existingObj = ((id (*)(id, SEL))[transferApp methodForSelector:existingSel])(transferApp, existingSel);
                    if ([existingObj isKindOfClass:[NSArray class]]) {
                        for (id entry in (NSArray *)existingObj) {
                            if ([entry isKindOfClass:[UILocalNotification class]]) {
                                UILocalNotification *oldNotif = (UILocalNotification *)entry;
                                if (oldNotif.fireDate && [oldNotif.fireDate compare:now] == NSOrderedDescending) {
                                    [merged addObject:oldNotif];
                                }
                            }
                        }
                    }
                }
                [merged addObject:notif];
                ((void (*)(id, SEL, id))[transferApp methodForSelector:schedManySel])(transferApp, schedManySel, merged);
                TweakAppendLog(@"Delivered native UILocalNotification via scheduleLocalNotifications:");
                return;
            }
            if ([transferApp respondsToSelector:fireSel]) {
                ((void (*)(id, SEL, id))[transferApp methodForSelector:fireSel])(transferApp, fireSel, notif);
                TweakAppendLog(@"Delivered native UILocalNotification via _fireNotification:");
                return;
            }
        }
    }

    dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY);
    Class reqClass = objc_getClass("BBBulletinRequest");
    Class bannerClass = objc_getClass("SBBulletinBannerController");
    Class actionClass = objc_getClass("BBAction");
    Class soundClass = objc_getClass("BBSound");

    if (reqClass) {
        id req = [[reqClass alloc] init];
        if (req) {
            SEL setTitleSel = NSSelectorFromString(@"setTitle:");
            SEL setMsgSel = NSSelectorFromString(@"setMessage:");
            SEL setSecSel = NSSelectorFromString(@"setSectionID:");
            SEL setDateSel = NSSelectorFromString(@"setDate:");
            SEL setPubDateSel = NSSelectorFromString(@"setPublicationDate:");
            SEL setLastIntSel = NSSelectorFromString(@"setLastInterruptDate:");
            SEL setUnreadSel = NSSelectorFromString(@"setShowsUnreadIndicator:");
            SEL setClearSel = NSSelectorFromString(@"setClearable:");
            SEL setBidSel = NSSelectorFromString(@"setBulletinID:");
            SEL setRidSel = NSSelectorFromString(@"setRecordID:");
            SEL setPidSel = NSSelectorFromString(@"setPublisherBulletinID:");
            SEL setActionSel = NSSelectorFromString(@"setDefaultAction:");
            SEL setSoundSel = NSSelectorFromString(@"setSound:");

            NSDate *now = [NSDate date];
            NSString *uniqueId = [NSString stringWithFormat:@"com.local.transfer.%llu.%u",
                                  (unsigned long long)([now timeIntervalSince1970] * 1000.0),
                                  (unsigned)arc4random()];

            if ([req respondsToSelector:setTitleSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setTitleSel])(req, setTitleSel, safeTitle);
            }
            if ([req respondsToSelector:setMsgSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setMsgSel])(req, setMsgSel, safeMsg);
            }
            if ([req respondsToSelector:setSecSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setSecSel])(req, setSecSel, kTransferBundleID);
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
            if ([req respondsToSelector:setUnreadSel]) {
                ((void (*)(id, SEL, BOOL))[req methodForSelector:setUnreadSel])(req, setUnreadSel, YES);
            }
            if ([req respondsToSelector:setClearSel]) {
                ((void (*)(id, SEL, BOOL))[req methodForSelector:setClearSel])(req, setClearSel, YES);
            }
            if ([req respondsToSelector:setBidSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setBidSel])(req, setBidSel, uniqueId);
            }
            if ([req respondsToSelector:setRidSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setRidSel])(req, setRidSel, uniqueId);
            }
            if ([req respondsToSelector:setPidSel]) {
                ((void (*)(id, SEL, id))[req methodForSelector:setPidSel])(req, setPidSel, uniqueId);
            }
            if (actionClass && [req respondsToSelector:setActionSel]) {
                id act = nil;
                SEL actionUrlSel = NSSelectorFromString(@"actionWithLaunchURL:");
                SEL actionFactorySel = NSSelectorFromString(@"action");
                if ([actionClass respondsToSelector:actionUrlSel]) {
                    act = ((id (*)(id, SEL, id))[actionClass methodForSelector:actionUrlSel])(
                        actionClass, actionUrlSel, [NSURL URLWithString:kLocalhostUrl]);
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

            // Secondary path: BBServer publishBulletin:destinations:alwaysToLockScreen:
            SEL pubSel = NSSelectorFromString(@"publishBulletin:destinations:alwaysToLockScreen:");
            if (gBBServer && [gBBServer respondsToSelector:pubSel]) {
                ((void (*)(id, SEL, id, unsigned long long, BOOL))[gBBServer methodForSelector:pubSel])(
                    gBBServer, pubSel, req, 15ULL, YES);
                TweakAppendLog(@"Delivered bulletin via BBServer");
                return;
            }

            // Tertiary fallback: SBBulletinBannerController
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
                        TweakAppendLog(@"Delivered banner fallback via SBBulletinBannerController (forFeed:)");
                        return;
                    }
                    if ([ctrl respondsToSelector:addSel5]) {
                        ((void (*)(id, SEL, id, id, unsigned long long, BOOL, id))[ctrl methodForSelector:addSel5])(ctrl, addSel5, nil, req, 2ULL, YES, nil);
                        AudioServicesPlaySystemSound(1007);
                        TweakAppendLog(@"Delivered banner fallback via SBBulletinBannerController (playLightsAndSirens:)");
                        return;
                    }
                }
            }
        }
    }

    TweakAppendLog(@"Falling back to CFUserNotificationDisplayNotice");
    ShowFallbackBannerNotice(safeTitle, safeMsg);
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
        NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:kNotifyPlistPath];
        unlink([kNotifyPlistPath UTF8String]);
        if (!payload || ![payload isKindOfClass:[NSDictionary class]]) return;
        NSString *title = payload[@"title"];
        NSString *message = payload[@"message"];
        if (message && [message isKindOfClass:[NSString class]] && message.length > 0) {
            NSString *safeTitle = (title && [title isKindOfClass:[NSString class]]) ? title : @"上传完成";
            PresentSystemUploadNotification(safeTitle, message);
        }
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

    dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY);
    Class bbServerClass = objc_getClass("BBServer");
    if (bbServerClass) {
        SEL initSel = NSSelectorFromString(@"init");
        if (class_getInstanceMethod(bbServerClass, initSel)) {
            MSHookMessageEx(
                bbServerClass,
                initSel,
                (IMP)hook_BBServer_init,
                (IMP *)&orig_BBServer_init
            );
        }
        SEL initQueueSel = NSSelectorFromString(@"initWithQueue:");
        if (class_getInstanceMethod(bbServerClass, initQueueSel)) {
            MSHookMessageEx(
                bbServerClass,
                initQueueSel,
                (IMP)hook_BBServer_initWithQueue,
                (IMP *)&orig_BBServer_initWithQueue
            );
        }
        SEL pubSel = NSSelectorFromString(@"publishBulletin:destinations:alwaysToLockScreen:");
        if (class_getInstanceMethod(bbServerClass, pubSel)) {
            MSHookMessageEx(
                bbServerClass,
                pubSel,
                (IMP)hook_BBServer_publishBulletin,
                (IMP *)&orig_BBServer_publishBulletin
            );
        }
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        EnsureTransferNotificationSectionEnabled();
    });
}
