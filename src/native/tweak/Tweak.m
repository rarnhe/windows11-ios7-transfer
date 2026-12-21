#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#include <substrate.h>
#include <notify.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/time.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

static NSString *const kTransferBundleID = @"com.local.transfer";
static const char *kNotifyToggle = "com.local.jsc.toggle";
static const char *kNotifyStateSync = "com.local.jsc.state";
static const char *kNotifyTweakActive = "com.local.jsc.tweak";
static NSString *const kLocalhostUrl = @"http://127.0.0.1:8787/";
static NSString *const kAppBundlePath = @"/Applications/Transfer.app";
static NSString *const kStateFilePath = @"/var/mobile/JSCTools/.state";

static int gToggleToken = NOTIFY_TOKEN_INVALID;
static int gStateSyncToken = NOTIFY_TOKEN_INVALID;
static int gTweakActiveToken = NOTIFY_TOKEN_INVALID;
static int gToggleWatchToken = NOTIFY_TOKEN_INVALID;
static int gStateWatchToken = NOTIFY_TOKEN_INVALID;
static BOOL gDidInitializeFromDisk = NO;
static uint64_t gToggleGeneration = 0;

static UIImage *(*orig_SBApplicationIcon_generateIconImage)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocation)(id, SEL, int) = NULL;
static void (*orig_SBApplicationIcon_launchFromLocationContext)(id, SEL, int, id) = NULL;
static id (*orig_SBApplicationIcon_badgeNumberOrString)(id, SEL) = NULL;

@interface NSObject (TransferSpringBoardPrivate)
+ (instancetype)sharedInstance;
- (id)model;
- (id)expectedIconForDisplayIdentifier:(NSString *)identifier;
- (id)applicationIconForDisplayIdentifier:(NSString *)identifier;
- (NSString *)applicationBundleID;
- (NSString *)leafIdentifier;
- (void)reloadIconImage;
- (void)reloadIconImagePurgingImageCache:(BOOL)purge;
- (void)applicationOpenURL:(NSURL *)url publicURLsOnly:(BOOL)publicOnly;
@end

static BOOL ReadDiskStateOnce(void) {
    NSError *err = nil;
    NSString *raw = [NSString stringWithContentsOfFile:kStateFilePath encoding:NSUTF8StringEncoding error:&err];
    if (!raw || err) return NO;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [trimmed isEqualToString:@"1"];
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
        if (ReadDiskStateOnce()) {
            if (gToggleToken != NOTIFY_TOKEN_INVALID) {
                notify_set_state(gToggleToken, 1);
            }
            return YES;
        }
    }

    if (hasToggle || hasSync) return NO;
    return NO;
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
        tv.tv_usec = 150000;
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

static void WaitForLocalPortAndOpenSafari(uint64_t expectedGeneration) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        for (int attempt = 0; attempt < 25; attempt++) {
            if (gToggleGeneration != expectedGeneration || !ReadToggleState()) {
                return;
            }
            if (ProbeLocalPort8787()) {
                break;
            }
            usleep(100000);
        }

        if (gToggleGeneration != expectedGeneration || !ReadToggleState()) {
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (gToggleGeneration != expectedGeneration || !ReadToggleState()) {
                return;
            }
            NSURL *url = [NSURL URLWithString:kLocalhostUrl];
            UIApplication *app = [UIApplication sharedApplication];
            if ([app respondsToSelector:@selector(applicationOpenURL:publicURLsOnly:)]) {
                [app applicationOpenURL:url publicURLsOnly:NO];
            } else {
                [app openURL:url];
            }
        });
    });
}

static void HandleTransferToggle(id icon) {
    gDidInitializeFromDisk = YES;
    gToggleGeneration++;
    uint64_t currentState = ReadToggleState() ? 1 : 0;
    uint64_t nextState = (currentState == 0) ? 1 : 0;

    if (gToggleToken != NOTIFY_TOKEN_INVALID) {
        notify_set_state(gToggleToken, nextState);
    }
    notify_post(kNotifyToggle);

    AudioServicesPlaySystemSound(nextState != 0 ? 1104 : 1105);
    ReloadIconObject(icon);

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

    Class iconClass = objc_getClass("SBApplicationIcon");
    if (!iconClass) return;

    MSHookMessageEx(
        iconClass,
        @selector(generateIconImage:),
        (IMP)hook_SBApplicationIcon_generateIconImage,
        (IMP *)&orig_SBApplicationIcon_generateIconImage
    );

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
