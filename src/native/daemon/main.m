#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import <AssetsLibrary/AssetsLibrary.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreData/CoreData.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#include <notify.h>
#include <dlfcn.h>
#include <dirent.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <net/if.h>
#include <netdb.h>
#include <math.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <spawn.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

extern char **environ;

__attribute__((used, section("__TEXT,__info_plist")))
static const char kEmbeddedInfoPlist[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
    "<plist version=\"1.0\">\n"
    "<dict>\n"
    "  <key>CFBundleIdentifier</key>\n"
    "  <string>com.local.transferd</string>\n"
    "  <key>CFBundleName</key>\n"
    "  <string>transferd</string>\n"
    "  <key>CFBundleVersion</key>\n"
    "  <string>1.0.0</string>\n"
    "</dict>\n"
    "</plist>\n";

#pragma mark - Paths & Logging

static NSString *BaseDir(void) {
    const char *env = getenv("TRANSFER_DATA_DIR");
    if (!env || env[0] == '\0') {
        env = getenv("JSC_TOOLS_DIR");
    }
    if (env && env[0] != '\0') {
        return [NSString stringWithUTF8String:env];
    }
    return @"/var/mobile/Library/Transfer";
}

static NSString *InboxDir(void) {
    return [BaseDir() stringByAppendingPathComponent:@"inbox"];
}

static NSString *VideoQueueDir(void) {
    return [BaseDir() stringByAppendingPathComponent:@"video_queue"];
}

static NSString *ThumbCacheDir(void) {
    return [BaseDir() stringByAppendingPathComponent:@"cache"];
}

static NSString *StatePath(void) {
    return [BaseDir() stringByAppendingPathComponent:@".state"];
}

static NSString *NotifyPlistPath(void) {
    return [BaseDir() stringByAppendingPathComponent:@".notify.plist"];
}

static NSString *NotifyQueueDir(void) {
    return [BaseDir() stringByAppendingPathComponent:@"notify_queue"];
}

typedef SInt32 (*JscCFUserNotificationDisplayNoticeFn)(
    CFTimeInterval timeout,
    CFOptionFlags flags,
    CFURLRef iconURL,
    CFURLRef soundURL,
    CFURLRef localizationURL,
    CFStringRef alertHeader,
    CFStringRef alertMessage,
    CFStringRef defaultButtonTitle
);

static void ShowFallbackSystemNotice(NSString *title, NSString *message) {
    NSString *header = (title && title.length > 0) ? [title copy] : @"上传完成";
    NSString *body = (message && message.length > 0) ? [message copy] : @"";
    if (body.length == 0) return;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        void *sym = dlsym(RTLD_DEFAULT, "CFUserNotificationDisplayNotice");
        if (!sym) return;
        JscCFUserNotificationDisplayNoticeFn displayNotice = (JscCFUserNotificationDisplayNoticeFn)sym;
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

static NSString *PidPath(void) {
    return [BaseDir() stringByAppendingPathComponent:@"daemon.pid"];
}

static void WriteDaemonPid(void) {
    NSString *pidStr = [NSString stringWithFormat:@"%d\n", (int)getpid()];
    [pidStr writeToFile:PidPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static NSString *MainScriptPath(void) {
    NSString *primary = [BaseDir() stringByAppendingPathComponent:@"main.js"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:primary]) {
        return primary;
    }
    NSString *fallback = @"/Applications/Transfer.app/daemon/main.js";
    if ([[NSFileManager defaultManager] fileExistsAtPath:fallback]) {
        return fallback;
    }
    return primary;
}

static NSString *LogPath(void) {
    return [BaseDir() stringByAppendingPathComponent:@"daemon.log"];
}

static void EnsureBaseDir(void) {
    [[NSFileManager defaultManager] createDirectoryAtPath:BaseDir()
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
}

static void CleanupOldFilesInDir(NSString *dirPath, NSTimeInterval maxAgeSec) {
    if (!dirPath || dirPath.length == 0) return;
    DIR *dir = opendir([dirPath UTF8String]);
    if (!dir) return;
    time_t now = time(NULL);
    struct dirent *ent = NULL;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        NSString *name = [NSString stringWithUTF8String:ent->d_name];
        if (!name) continue;
        NSString *fullPath = [dirPath stringByAppendingPathComponent:name];
        struct stat st;
        if (lstat([fullPath UTF8String], &st) != 0) continue;
        if (!S_ISREG(st.st_mode)) continue;
        if (maxAgeSec <= 0 || difftime(now, st.st_mtime) >= maxAgeSec) {
            unlink([fullPath UTF8String]);
        }
    }
    closedir(dir);
}

static void EnsureMediaDirs(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:InboxDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:VideoQueueDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:ThumbCacheDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:NotifyQueueDir() withIntermediateDirectories:YES attributes:nil error:nil];
    CleanupOldFilesInDir(InboxDir(), 1800.0);
    CleanupOldFilesInDir(VideoQueueDir(), 1800.0);
}

static void CleanupStartupMediaDirs(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:InboxDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:VideoQueueDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:ThumbCacheDir() withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:NotifyQueueDir() withIntermediateDirectories:YES attributes:nil error:nil];
    // On fresh daemon launch, no active upload or queued import references inbox/ files.
    CleanupOldFilesInDir(InboxDir(), 0.0);
    CleanupOldFilesInDir(VideoQueueDir(), 1800.0);
    CleanupOldFilesInDir(NotifyQueueDir(), 300.0);
    CleanupOldFilesInDir(ThumbCacheDir(), 7.0 * 86400.0);
}

static uint64_t Fnv1a64Hash(const void *data, size_t len, uint64_t seed) {
    const uint8_t *p = (const uint8_t *)data;
    uint64_t h = seed;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static NSString *EnsureThumbnailForFile(NSString *sourcePath, int maxPixelSize) {
    if (!sourcePath || sourcePath.length == 0) return nil;
    const char *srcC = [sourcePath UTF8String];
    if (!srcC) return nil;

    struct stat st;
    if (stat(srcC, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
        return nil;
    }

    int clampedSize = maxPixelSize;
    if (clampedSize <= 0) clampedSize = 320;
    if (clampedSize < 64) clampedSize = 64;
    if (clampedSize > 1024) clampedSize = 1024;

    NSString *cacheDir = ThumbCacheDir();
    [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    NSString *keyInput = [NSString stringWithFormat:@"%@|%lld|%ld|%d",
                          sourcePath, (long long)st.st_size, (long)st.st_mtime, clampedSize];
    NSData *keyData = [keyInput dataUsingEncoding:NSUTF8StringEncoding];
    uint64_t h1 = Fnv1a64Hash(keyData.bytes, keyData.length, 14695981039346656037ULL);
    uint64_t h2 = Fnv1a64Hash(keyData.bytes, keyData.length, 1099511628211ULL ^ (uint64_t)st.st_size);
    NSString *cacheName = [NSString stringWithFormat:@"%016llx%016llx_%d.jpg",
                           (unsigned long long)h1, (unsigned long long)h2, clampedSize];
    NSString *cachePath = [cacheDir stringByAppendingPathComponent:cacheName];
    const char *cacheC = [cachePath UTF8String];

    struct stat cst;
    if (cacheC && stat(cacheC, &cst) == 0 && S_ISREG(cst.st_mode) && cst.st_size > 0) {
        return cachePath;
    }

    @autoreleasepool {
        NSURL *srcUrl = [NSURL fileURLWithPath:sourcePath];
        if (!srcUrl) return nil;
        CGImageSourceRef imgSrc = CGImageSourceCreateWithURL((__bridge CFURLRef)srcUrl, NULL);
        if (!imgSrc) return nil;

        NSDictionary *thumbOpts = @{
            (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(clampedSize),
            (NSString *)kCGImageSourceShouldCacheImmediately: @YES
        };
        CGImageRef thumbImg = CGImageSourceCreateThumbnailAtIndex(imgSrc, 0, (__bridge CFDictionaryRef)thumbOpts);
        CFRelease(imgSrc);
        if (!thumbImg) return nil;

        NSString *tmpPath = [cachePath stringByAppendingFormat:@".%u.tmp", (unsigned)arc4random()];
        NSURL *tmpUrl = [NSURL fileURLWithPath:tmpPath];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)tmpUrl, CFSTR("public.jpeg"), 1, NULL);
        if (!dest) {
            CGImageRelease(thumbImg);
            return nil;
        }
        NSDictionary *destOpts = @{
            (NSString *)kCGImageDestinationLossyCompressionQuality: @0.78
        };
        CGImageDestinationAddImage(dest, thumbImg, (__bridge CFDictionaryRef)destOpts);
        BOOL finalized = CGImageDestinationFinalize(dest);
        CFRelease(dest);
        CGImageRelease(thumbImg);

        const char *tmpC = [tmpPath UTF8String];
        if (!finalized || !tmpC || !cacheC) {
            if (tmpC) unlink(tmpC);
            return nil;
        }
        if (rename(tmpC, cacheC) != 0) {
            unlink(tmpC);
            if (stat(cacheC, &cst) == 0 && S_ISREG(cst.st_mode) && cst.st_size > 0) {
                return cachePath;
            }
            return nil;
        }
        return cachePath;
    }
}

static NSDateFormatter *gLogDateFormatter = nil;

static void AppendLog(NSString *msg) {
    if (!msg) return;
    EnsureBaseDir();

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gLogDateFormatter = [[NSDateFormatter alloc] init];
        [gLogDateFormatter setLocale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
        [gLogDateFormatter setDateFormat:@"yyyy-MM-dd HH:mm:ss.SSS"];
    });

    NSString *ts = [gLogDateFormatter stringFromDate:[NSDate date]];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", ts, msg];
    const char *logPath = [LogPath() UTF8String];
    if (!logPath) return;

    struct stat st;
    if (stat(logPath, &st) == 0 && st.st_size > (2 * 1024 * 1024)) {
        NSString *backup = [LogPath() stringByAppendingString:@".1"];
        rename(logPath, [backup UTF8String]);
    }

    int fd = open(logPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        size_t remaining = data.length;
        while (remaining > 0) {
            ssize_t written = write(fd, bytes, remaining);
            if (written <= 0) break;
            bytes += written;
            remaining -= (size_t)written;
        }
        close(fd);
    }
}

#pragma mark - Persisted State

static uint64_t ReadPersistedState(void) {
    NSError *err = nil;
    NSString *raw = [NSString stringWithContentsOfFile:StatePath()
                                              encoding:NSUTF8StringEncoding
                                                 error:&err];
    if (!raw) return 0;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [trimmed isEqualToString:@"1"] ? 1 : 0;
}

static void WritePersistedState(uint64_t state) {
    EnsureBaseDir();
    NSString *value = (state != 0) ? @"1" : @"0";
    NSError *err = nil;
    if (![value writeToFile:StatePath() atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        AppendLog([NSString stringWithFormat:@"Failed to persist .state: %@", err.localizedDescription ?: @"unknown"]);
    }
}

#pragma mark - IOKit Power Assertion (Dynamic dlopen)

typedef uint32_t JscIOPMAssertionID;
typedef uint32_t JscIOPMAssertionLevel;
typedef int32_t JscIOReturn;
static const JscIOPMAssertionLevel kJscIOPMAssertionLevelOn = 255;

typedef JscIOReturn (*IOPMAssertionCreateWithNameFn)(CFStringRef, JscIOPMAssertionLevel, CFStringRef, JscIOPMAssertionID *);
typedef JscIOReturn (*IOPMAssertionReleaseFn)(JscIOPMAssertionID);

static JscIOPMAssertionID gAssertionID = 0;
static IOPMAssertionCreateWithNameFn gCreateAssertionFn = NULL;
static IOPMAssertionReleaseFn gReleaseAssertionFn = NULL;
static BOOL gIOKitLoaded = NO;

static void LoadIOKitIfNeeded(void) {
    if (gIOKitLoaded) return;
    gIOKitLoaded = YES;
    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!handle) {
        handle = dlopen("/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit", RTLD_LAZY);
    }
    if (handle) {
        gCreateAssertionFn = (IOPMAssertionCreateWithNameFn)dlsym(handle, "IOPMAssertionCreateWithName");
        gReleaseAssertionFn = (IOPMAssertionReleaseFn)dlsym(handle, "IOPMAssertionRelease");
    }
}

static void AcquirePowerAssertion(void) {
    if (gAssertionID != 0) return;
    LoadIOKitIfNeeded();
    if (!gCreateAssertionFn) {
        AppendLog(@"IOKit IOPMAssertionCreateWithName unavailable; continuing without assertion");
        return;
    }
    JscIOPMAssertionID newID = 0;
    JscIOReturn kr = gCreateAssertionFn(CFSTR("NoIdleSleepAssertion"),
                                        kJscIOPMAssertionLevelOn,
                                        CFSTR("com.local.transferd.keepalive"),
                                        &newID);
    if (kr == 0 && newID != 0) {
        gAssertionID = newID;
        AppendLog([NSString stringWithFormat:@"Acquired IOKit NoIdleSleepAssertion (%u)", (unsigned)gAssertionID]);
    } else {
        AppendLog([NSString stringWithFormat:@"IOPMAssertionCreateWithName failed (err=%d)", (int)kr]);
    }
}

static void ReleasePowerAssertion(void) {
    if (gAssertionID == 0) return;
    LoadIOKitIfNeeded();
    if (gReleaseAssertionFn) {
        gReleaseAssertionFn(gAssertionID);
        AppendLog([NSString stringWithFormat:@"Released IOKit NoIdleSleepAssertion (%u)", (unsigned)gAssertionID]);
    }
    gAssertionID = 0;
}

#pragma mark - Network & Browser Helpers

static NSString *GetLanIPAddress(void) {
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0 || !interfaces) {
        return @"127.0.0.1";
    }

    NSString *en0Addr = nil;
    NSString *enAnyAddr = nil;
    NSString *otherAddr = nil;

    for (struct ifaddrs *ifa = interfaces; ifa != NULL; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;

        char buf[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        if (!inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) continue;

        NSString *addr = [NSString stringWithUTF8String:buf];
        NSString *name = ifa->ifa_name ? [NSString stringWithUTF8String:ifa->ifa_name] : @"";
        if ([name isEqualToString:@"en0"]) {
            en0Addr = addr;
            break;
        } else if ([name hasPrefix:@"en"] && !enAnyAddr) {
            enAnyAddr = addr;
        } else if (!otherAddr) {
            otherAddr = addr;
        }
    }

    freeifaddrs(interfaces);
    return en0Addr ?: (enAnyAddr ?: (otherAddr ?: @"127.0.0.1"));
}

static BOOL OpenURLInSafari(NSString *urlString) {
    if (!urlString || urlString.length == 0) return NO;
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !url.scheme) return NO;

    NSString *scheme = [url.scheme lowercaseString];
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) {
        return NO;
    }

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
                return YES;
            }
        }
    }

    const char *uiopenPath = "/usr/bin/uiopen";
    if (access(uiopenPath, X_OK) == 0) {
        pid_t pid = 0;
        const char *urlCStr = [urlString UTF8String];
        char *argv[] = {(char *)uiopenPath, (char *)urlCStr, NULL};
        if (posix_spawn(&pid, uiopenPath, NULL, NULL, argv, environ) == 0) {
            return YES;
        }
    }

    return NO;
}

static int gStateSyncToken = NOTIFY_TOKEN_INVALID;

static void PostStateSync(uint64_t state) {
    if (gStateSyncToken == NOTIFY_TOKEN_INVALID) {
        notify_register_check("com.local.transfer.state", &gStateSyncToken);
    }
    if (gStateSyncToken != NOTIFY_TOKEN_INVALID) {
        notify_set_state(gStateSyncToken, state != 0 ? 1 : 0);
    }
    notify_post("com.local.transfer.state");
}

static BOOL IsSpringBoardTweakActive(void) {
    int tok = NOTIFY_TOKEN_INVALID;
    if (notify_register_check("com.local.transfer.tweak", &tok) != NOTIFY_STATUS_OK) {
        return NO;
    }
    uint64_t active = 0;
    uint32_t st = notify_get_state(tok, &active);
    notify_cancel(tok);
    return (st == NOTIFY_STATUS_OK && active != 0);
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

static NSString *const kPhotosIpcDirPath = @"/var/mobile/Media/PhotoData/TransferIPC";
static NSString *const kPhotosReqPlistPath = @"/var/mobile/Media/PhotoData/TransferIPC/req.plist";
static NSString *const kPhotosRespPlistPath = @"/var/mobile/Media/PhotoData/TransferIPC/resp.plist";

static BOOL IsPhotosHelperActive(void) {
    int tok = NOTIFY_TOKEN_INVALID;
    if (notify_register_check("com.local.transfer.photos.active", &tok) != NOTIFY_STATUS_OK) {
        return NO;
    }
    uint64_t active = 0;
    uint32_t st = notify_get_state(tok, &active);
    notify_cancel(tok);
    return (st == NOTIFY_STATUS_OK && active != 0);
}

static dispatch_semaphore_t PhotosHelperIpcLock(void) {
    static dispatch_semaphore_t lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = dispatch_semaphore_create(1);
    });
    return lock;
}

static NSDictionary *InvokePhotosHelperSync(NSDictionary *reqPayload, NSTimeInterval timeoutSec) {
    if (!reqPayload) return nil;
    dispatch_semaphore_t lock = PhotosHelperIpcLock();
    dispatch_semaphore_wait(lock, DISPATCH_TIME_FOREVER);

    [[NSFileManager defaultManager] createDirectoryAtPath:kPhotosIpcDirPath
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    unlink([kPhotosRespPlistPath UTF8String]);

    NSString *reqId = [NSString stringWithFormat:@"%llu-%u",
                       (unsigned long long)([[NSDate date] timeIntervalSince1970] * 1000.0),
                       (unsigned)arc4random()];
    NSMutableDictionary *mutableReq = [reqPayload mutableCopy];
    mutableReq[@"id"] = reqId;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_queue_t waitQ = dispatch_queue_create("com.local.transfer.photos.wait", DISPATCH_QUEUE_SERIAL);
    int respToken = NOTIFY_TOKEN_INVALID;
    notify_register_dispatch("com.local.transfer.photos.resp", &respToken, waitQ, ^(int token) {
        (void)token;
        dispatch_semaphore_signal(sem);
    });

    if (![mutableReq writeToFile:kPhotosReqPlistPath atomically:YES]) {
        if (respToken != NOTIFY_TOKEN_INVALID) notify_cancel(respToken);
        dispatch_semaphore_signal(lock);
        return @{@"ok": @NO, @"error": @"Failed to write PhotoData/TransferIPC/req.plist"};
    }
    notify_post("com.local.transfer.photos.req");

    NSDictionary *matchedResp = nil;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + (timeoutSec > 0 ? timeoutSec : 15.0);
    while (CFAbsoluteTimeGetCurrent() < deadline) {
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC));
        NSDictionary *candidate = [NSDictionary dictionaryWithContentsOfFile:kPhotosRespPlistPath];
        if (candidate && [candidate isKindOfClass:[NSDictionary class]]) {
            NSString *candId = [candidate[@"id"] isKindOfClass:[NSString class]] ? candidate[@"id"] : @"";
            if ([candId isEqualToString:reqId]) {
                matchedResp = candidate;
                break;
            }
        }
    }

    if (respToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(respToken);
    }
    unlink([kPhotosRespPlistPath UTF8String]);
    dispatch_semaphore_signal(lock);

    if (!matchedResp) {
        return @{@"ok": @NO, @"error": @"Timed out waiting for assetsd Photos helper response"};
    }
    return matchedResp;
}

static NSString *DaemonUuidStringFromObject(id val) {
    if (!val) return @"";
    if ([val isKindOfClass:[NSString class]]) {
        return [(NSString *)val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if ([val isKindOfClass:[NSData class]]) {
        NSData *data = (NSData *)val;
        if (data.length == 16) {
            const unsigned char *b = (const unsigned char *)data.bytes;
            return [NSString stringWithFormat:
                @"%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
                b[0], b[1], b[2], b[3],
                b[4], b[5],
                b[6], b[7],
                b[8], b[9],
                b[10], b[11], b[12], b[13], b[14], b[15]];
        }
    }
    if ([val isKindOfClass:[NSUUID class]]) {
        return [(NSUUID *)val UUIDString] ?: @"";
    }
    return @"";
}

static id DaemonUuidValueForAttribute(NSAttributeDescription *attr, NSString *uuidStr) {
    if (!attr || !uuidStr || uuidStr.length == 0) return nil;
    if (attr.attributeType == NSBinaryDataAttributeType) {
        NSUUID *u = [[NSUUID alloc] initWithUUIDString:uuidStr];
        if (!u) return nil;
        unsigned char bytes[16];
        [u getUUIDBytes:bytes];
        return [NSData dataWithBytes:bytes length:16];
    }
    return uuidStr;
}


static NSString *NormalizeLocalhostUrl(NSString *rawUrl) {
    int port = 8787;
    if (rawUrl && rawUrl.length > 0) {
        NSURL *parsed = [NSURL URLWithString:rawUrl];
        if (parsed && parsed.port && [parsed.port intValue] > 0) {
            port = [parsed.port intValue];
        }
    }
    return [NSString stringWithFormat:@"http://127.0.0.1:%d/", port];
}

#pragma mark - iOS 7 Photos & Videos Library Import

static NSString *SafeVideoExtension(NSString *fileName) {
    NSString *ext = [[fileName pathExtension] lowercaseString];
    if ([ext isEqualToString:@"mp4"] || [ext isEqualToString:@"mov"] || [ext isEqualToString:@"m4v"] || [ext isEqualToString:@"3gp"]) {
        return ext;
    }
    return @"mp4";
}

static NSString *MimeTypeForVideoExtension(NSString *ext) {
    NSString *lower = [ext lowercaseString];
    if ([lower isEqualToString:@"mov"]) return @"video/quicktime";
    if ([lower isEqualToString:@"m4v"]) return @"video/x-m4v";
    if ([lower isEqualToString:@"3gp"]) return @"video/3gpp";
    return @"video/mp4";
}

static BOOL IsSafeVideoToken(NSString *token) {
    if (!token || token.length == 0 || token.length > 96) return NO;
    for (NSUInteger i = 0; i < token.length; i++) {
        unichar c = [token characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
        if (!ok) return NO;
    }
    if ([token rangeOfString:@".."].location != NSNotFound) return NO;
    return YES;
}

@interface MediaImportWorker : NSObject
@property (nonatomic, strong) ALAssetsLibrary *library;
@property (nonatomic, strong) NSMutableDictionary *albumUrlCache;
+ (instancetype)sharedWorker;
- (void)performAsync:(void (^)(ALAssetsLibrary *lib, NSMutableDictionary *albumCache))block;
@end

@implementation MediaImportWorker

+ (instancetype)sharedWorker {
    static MediaImportWorker *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[MediaImportWorker alloc] init];
    });
    return instance;
}

- (void)performAsync:(void (^)(ALAssetsLibrary *lib, NSMutableDictionary *albumCache))block {
    if (!block) return;
    void (^work)(void) = ^{
        if (!self.library) {
            self.library = [[ALAssetsLibrary alloc] init];
        }
        if (!self.albumUrlCache) {
            self.albumUrlCache = [[NSMutableDictionary alloc] init];
        }
        block(self.library, self.albumUrlCache);
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

@end

static dispatch_semaphore_t MediaSerialLock(void) {
    static dispatch_semaphore_t lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = dispatch_semaphore_create(1);
    });
    return lock;
}

static ALAssetsGroup *FindEditableAlbumByNameSync(MediaImportWorker *worker, NSString *albumName, NSError **outError) {
    __block ALAssetsGroup *found = nil;
    __block NSError *enumErr = nil;
    __block BOOL signaled = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    void (^signalOnce)(void) = ^{
        if (!signaled) {
            signaled = YES;
            dispatch_semaphore_signal(sem);
        }
    };

    [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
        NSURL *cachedUrl = albumCache[albumName];
        void (^doEnumerate)(void) = ^{
            [lib enumerateGroupsWithTypes:ALAssetsGroupAlbum usingBlock:^(ALAssetsGroup *group, BOOL *stop) {
                if (!group) {
                    signalOnce();
                    return;
                }
                NSString *name = [group valueForProperty:ALAssetsGroupPropertyName];
                if (name && [name isEqualToString:albumName] && group.editable) {
                    found = group;
                    NSURL *gUrl = [group valueForProperty:ALAssetsGroupPropertyURL];
                    if (gUrl) albumCache[albumName] = gUrl;
                    *stop = YES;
                    signalOnce();
                }
            } failureBlock:^(NSError *error) {
                enumErr = error;
                signalOnce();
            }];
        };

        if (cachedUrl) {
            [lib groupForURL:cachedUrl resultBlock:^(ALAssetsGroup *group) {
                if (group && group.editable) {
                    NSString *name = [group valueForProperty:ALAssetsGroupPropertyName];
                    if (name && [name isEqualToString:albumName]) {
                        found = group;
                        signalOnce();
                        return;
                    }
                }
                [albumCache removeObjectForKey:albumName];
                doEnumerate();
            } failureBlock:^(NSError *error) {
                (void)error;
                [albumCache removeObjectForKey:albumName];
                doEnumerate();
            }];
        } else {
            doEnumerate();
        }
    }];

    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.local.transferd.media" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"Timed out enumerating Photos albums"}];
        }
        return nil;
    }
    if (outError && enumErr) *outError = enumErr;
    return found;
}

static ALAssetsGroup *EnsureEditableAlbumSync(MediaImportWorker *worker, NSString *albumName, NSError **outError) {
    if (!albumName || albumName.length == 0) return nil;
    NSError *findErr = nil;
    ALAssetsGroup *existing = FindEditableAlbumByNameSync(worker, albumName, &findErr);
    if (existing) return existing;
    if (findErr && findErr.code == ALAssetsLibraryAccessUserDeniedError) {
        if (outError) *outError = findErr;
        return nil;
    }

    __block ALAssetsGroup *created = nil;
    __block NSError *createErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
        [lib addAssetsGroupAlbumWithName:albumName resultBlock:^(ALAssetsGroup *group) {
            if (group) {
                created = group;
                NSURL *gUrl = [group valueForProperty:ALAssetsGroupPropertyURL];
                if (gUrl) albumCache[albumName] = gUrl;
            }
            dispatch_semaphore_signal(sem);
        } failureBlock:^(NSError *error) {
            createErr = error;
            dispatch_semaphore_signal(sem);
        }];
    }];

    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.local.transferd.media" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"Timed out creating Photos album"}];
        }
        return nil;
    }
    if (created) return created;
    if (!createErr) {
        // Group may already exist (iOS returns nil group with nil error on name conflict)
        return FindEditableAlbumByNameSync(worker, albumName, outError);
    }
    if (outError) *outError = createErr;
    return nil;
}

static NSDictionary *CreatePhotoAlbumSync(NSString *albumName) {
    if (!albumName || albumName.length == 0) {
        return @{@"ok": @NO, @"error": @"Empty album name"};
    }
    dispatch_semaphore_t lock = MediaSerialLock();
    dispatch_semaphore_wait(lock, DISPATCH_TIME_FOREVER);

    MediaImportWorker *worker = [MediaImportWorker sharedWorker];
    NSError *err = nil;
    ALAssetsGroup *group = EnsureEditableAlbumSync(worker, albumName, &err);

    dispatch_semaphore_signal(lock);

    if (group) {
        AppendLog([NSString stringWithFormat:@"Photos album ready: %@", albumName]);
        return @{@"ok": @YES, @"album": albumName};
    }
    NSString *msg = err ? [NSString stringWithFormat:@"Photos album '%@' failed (%@:%ld): %@", albumName, err.domain, (long)err.code, err.localizedDescription ?: @""]
                        : [NSString stringWithFormat:@"Photos album '%@' could not be created", albumName];
    AppendLog(msg);
    return @{@"ok": @NO, @"album": albumName, @"error": msg};
}

static NSString *ParseQueryParam(NSString *query, NSString *key);

static BOOL MoveSavedAssetToSyncedAlbumSync(NSURL *savedAssetUrl, NSString *albumName) {
    if (!savedAssetUrl || !albumName || albumName.length == 0) {
        return NO;
    }

    BOOL helperReady = IsPhotosHelperActive();
    if (!helperReady) {
        usleep(200000);
        helperReady = IsPhotosHelperActive();
    }
    if (helperReady) {
        NSDictionary *resp = InvokePhotosHelperSync(@{
            @"op": @"move",
            @"assetUrl": savedAssetUrl.absoluteString ?: @"",
            @"albumName": albumName
        }, 15.0);
        if (resp && [resp[@"ok"] boolValue]) {
            AppendLog([NSString stringWithFormat:@"Moved asset %@ to independent synced album '%@' via assetsd helper (savedAssetType=%@, camRollExcluded=%@)",
                       savedAssetUrl.absoluteString ?: @"", albumName, resp[@"savedAssetType"] ?: @"?", resp[@"camRollExcluded"] ?: @"?"]);
            return YES;
        }
        AppendLog([NSString stringWithFormat:@"assetsd helper failed moving asset %@ to synced album '%@': %@",
                   savedAssetUrl.absoluteString ?: @"", albumName, resp[@"error"] ?: @"unknown error"]);
        return NO;
    }

    AppendLog(@"assetsd Photos helper not active; attempting local PLPhotoLibrary fallback");
    dlopen("/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/PhotoLibraryServices", RTLD_LAZY);
    Class plClass = NSClassFromString(@"PLPhotoLibrary");
    Class albumClass = NSClassFromString(@"PLManagedAlbum");
    Class genericAlbumClass = NSClassFromString(@"PLGenericAlbum");
    Class albumListClass = NSClassFromString(@"PLManagedAlbumList");
    if (!plClass) {
        AppendLog(@"MoveSavedAssetToSyncedAlbumSync: PLPhotoLibrary class unavailable");
        return NO;
    }

    SEL sharedSel = NSSelectorFromString(@"sharedPhotoLibrary");
    if (![plClass respondsToSelector:sharedSel]) {
        AppendLog(@"MoveSavedAssetToSyncedAlbumSync: sharedPhotoLibrary selector missing");
        return NO;
    }
    id pl = ((id (*)(id, SEL))[plClass methodForSelector:sharedSel])(plClass, sharedSel);
    SEL txSel = NSSelectorFromString(@"performTransactionAndWait:");
    SEL mocSel = NSSelectorFromString(@"managedObjectContext");
    if (!pl || ![pl respondsToSelector:txSel] || ![pl respondsToSelector:mocSel]) {
        AppendLog(@"MoveSavedAssetToSyncedAlbumSync: PLPhotoLibrary transaction/moc unavailable");
        return NO;
    }

    NSString *uuidStr = ParseQueryParam(savedAssetUrl.query ?: @"", @"id");
    SEL photoFromUrlSel = NSSelectorFromString(@"photoFromAssetURL:");
    SEL insertKindSel = NSSelectorFromString(@"insertNewAlbumWithKind:title:intoLibrary:");
    SEL insertSyncedSel = NSSelectorFromString(@"insertNewSyncedAlbumWithTitle:intoLibrary:");
    SEL setSavedTypeSel = NSSelectorFromString(@"setSavedAssetType:");
    SEL addAssetSel = NSSelectorFromString(@"addAsset:");
    SEL updateCountSel = NSSelectorFromString(@"updateCachedCount");
    SEL allAlbumsSel = NSSelectorFromString(@"allAlbumsInPhotoLibrary:");
    SEL albumListSel = NSSelectorFromString(@"albumListInPhotoLibrary:");

    __block BOOL moved = NO;
    __block NSString *lastReason = @"asset not found";

    for (int attempt = 0; attempt < 4; attempt++) {
        __block BOOL attemptOk = NO;
        __block NSString *attemptReason = @"asset not found";

        void (^txBlock)(void) = ^{
            NSManagedObjectContext *moc = ((id (*)(id, SEL))[pl methodForSelector:mocSel])(pl, mocSel);
            if (!moc || ![moc isKindOfClass:[NSManagedObjectContext class]]) {
                attemptReason = @"managedObjectContext is nil";
                return;
            }

            NSManagedObject *asset = nil;
            if ([pl respondsToSelector:photoFromUrlSel]) {
                id foundObj = ((id (*)(id, SEL, id))[pl methodForSelector:photoFromUrlSel])(pl, photoFromUrlSel, savedAssetUrl);
                if ([foundObj isKindOfClass:[NSManagedObject class]]) {
                    asset = (NSManagedObject *)foundObj;
                }
            }

            if (!asset && uuidStr.length > 0) {
                NSArray *assetEntityCandidates = @[@"Asset", @"GenericAsset", @"ManagedAsset"];
                for (NSString *entName in assetEntityCandidates) {
                    NSEntityDescription *ent = [NSEntityDescription entityForName:entName inManagedObjectContext:moc];
                    NSAttributeDescription *uuidAttr = ent ? ent.attributesByName[@"uuid"] : nil;
                    if (!ent || !uuidAttr) continue;
                    id queryVal = DaemonUuidValueForAttribute(uuidAttr, uuidStr);
                    if (!queryVal) continue;
                    NSFetchRequest *req = [[NSFetchRequest alloc] init];
                    req.entity = ent;
                    req.fetchLimit = 1;
                    if (uuidAttr.attributeType == NSStringAttributeType) {
                        req.predicate = [NSPredicate predicateWithFormat:@"uuid ==[c] %@", queryVal];
                    } else {
                        req.predicate = [NSPredicate predicateWithFormat:@"uuid == %@", queryVal];
                    }
                    NSError *fetchErr = nil;
                    NSArray *res = [moc executeFetchRequest:req error:&fetchErr];
                    if (!fetchErr && res.count > 0 && [res[0] isKindOfClass:[NSManagedObject class]]) {
                        asset = (NSManagedObject *)res[0];
                        break;
                    }
                }
            }

            if (!asset) {
                attemptReason = [NSString stringWithFormat:@"asset not indexed yet (uuid=%@)", uuidStr ?: @"-"];
                return;
            }

            NSManagedObject *syncedAlbum = nil;
            NSEntityDescription *albumEnt = nil;
            for (NSString *entName in @[@"Album", @"GenericAlbum"]) {
                NSEntityDescription *ent = [NSEntityDescription entityForName:entName inManagedObjectContext:moc];
                if (ent && ent.attributesByName[@"kind"] && ent.attributesByName[@"title"]) {
                    albumEnt = ent;
                    break;
                }
            }

            if (albumEnt) {
                NSFetchRequest *albumReq = [[NSFetchRequest alloc] init];
                albumReq.entity = albumEnt;
                albumReq.fetchLimit = 1;
                albumReq.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND title == %@", 1550, albumName];
                NSError *albumFetchErr = nil;
                NSArray *albums = [moc executeFetchRequest:albumReq error:&albumFetchErr];
                if (!albumFetchErr && albums.count > 0 && [albums[0] isKindOfClass:[NSManagedObject class]]) {
                    syncedAlbum = (NSManagedObject *)albums[0];
                }
            }

            if (!syncedAlbum) {
                if (genericAlbumClass && [genericAlbumClass respondsToSelector:insertKindSel]) {
                    id created = ((id (*)(id, SEL, int, id, id))[genericAlbumClass methodForSelector:insertKindSel])(
                        genericAlbumClass, insertKindSel, 1550, albumName, pl);
                    if ([created isKindOfClass:[NSManagedObject class]]) {
                        syncedAlbum = (NSManagedObject *)created;
                    }
                }
                if (!syncedAlbum && albumClass && [albumClass respondsToSelector:insertKindSel]) {
                    id created = ((id (*)(id, SEL, int, id, id))[albumClass methodForSelector:insertKindSel])(
                        albumClass, insertKindSel, 1550, albumName, pl);
                    if ([created isKindOfClass:[NSManagedObject class]]) {
                        syncedAlbum = (NSManagedObject *)created;
                    }
                }
                if (!syncedAlbum && albumClass && [albumClass respondsToSelector:insertSyncedSel]) {
                    id created = ((id (*)(id, SEL, id, id))[albumClass methodForSelector:insertSyncedSel])(
                        albumClass, insertSyncedSel, albumName, pl);
                    if ([created isKindOfClass:[NSManagedObject class]]) {
                        syncedAlbum = (NSManagedObject *)created;
                    }
                }
                if (!syncedAlbum && albumEnt) {
                    NSManagedObject *created = [NSEntityDescription insertNewObjectForEntityForName:albumEnt.name inManagedObjectContext:moc];
                    if (created) {
                        NSDictionary *attrs = albumEnt.attributesByName;
                        if (attrs[@"kind"]) [created setValue:@(1550) forKey:@"kind"];
                        if (attrs[@"title"]) [created setValue:albumName forKey:@"title"];
                        if (attrs[@"uuid"]) {
                            id uVal = DaemonUuidValueForAttribute(attrs[@"uuid"], [[NSUUID UUID] UUIDString]);
                            if (uVal) [created setValue:uVal forKey:@"uuid"];
                        }
                        syncedAlbum = created;
                    }
                }
            }

            if (!syncedAlbum) {
                attemptReason = @"could not find or create synced album (kind=1550)";
                return;
            }

            // Ensure album is attached to BOTH root PLManagedAlbumList lists
            if (albumListClass) {
                NSMutableSet *visitedLists = [NSMutableSet set];
                SEL sels[2] = { albumListSel, allAlbumsSel };
                for (int si = 0; si < 2; si++) {
                    if (![albumListClass respondsToSelector:sels[si]]) continue;
                    id listObj = ((id (*)(id, SEL, id))[albumListClass methodForSelector:sels[si]])(albumListClass, sels[si], pl);
                    if (![listObj isKindOfClass:[NSManagedObject class]]) continue;
                    NSManagedObject *listMo = (NSManagedObject *)listObj;
                    if ([visitedLists containsObject:listMo.objectID]) continue;
                    [visitedLists addObject:listMo.objectID];
                    if (listMo.entity.relationshipsByName[@"albums"]) {
                        NSMutableOrderedSet *listAlbums = [listMo mutableOrderedSetValueForKey:@"albums"];
                        if (listAlbums && ![listAlbums containsObject:syncedAlbum]) {
                            [listAlbums addObject:syncedAlbum];
                        }
                    }
                }
            }

            // Reclassify asset out of Camera Roll (3/256 -> synced asset, default 0 on iOS 7)
            short fallbackSyncedType = 0;
            Class maClass = NSClassFromString(@"PLManagedAsset");
            if (maClass) {
                for (NSString *sn in @[@"savedAssetTypeForSyncedAssets", @"savedAssetTypeForPhotoLibrary", @"savedAssetTypeForITunesSyncedAssets"]) {
                    SEL s = NSSelectorFromString(sn);
                    if ([maClass respondsToSelector:s]) {
                        short v = ((short (*)(id, SEL))[maClass methodForSelector:s])(maClass, s);
                        if (v != 3 && v != 256) {
                            fallbackSyncedType = v;
                            break;
                        }
                    }
                }
            }
            if ([asset respondsToSelector:setSavedTypeSel]) {
                ((void (*)(id, SEL, short))[asset methodForSelector:setSavedTypeSel])(asset, setSavedTypeSel, fallbackSyncedType);
            } else if (asset.entity.attributesByName[@"savedAssetType"]) {
                [asset setValue:@(fallbackSyncedType) forKey:@"savedAssetType"];
            } else {
                attemptReason = @"savedAssetType attribute/setter missing on asset";
                return;
            }

            // Remove asset from savedPhotosAlbum / cameraRollAlbum (kind=1000/1613) in local fallback as well
            SEL savedPhotosSel = NSSelectorFromString(@"savedPhotosAlbum");
            SEL cameraRollSel = NSSelectorFromString(@"cameraRollAlbum");
            SEL removeAssetSel = NSSelectorFromString(@"removeAsset:");
            id camRoll = [pl respondsToSelector:savedPhotosSel]
                ? ((id (*)(id, SEL))[pl methodForSelector:savedPhotosSel])(pl, savedPhotosSel)
                : nil;
            if (!camRoll && [pl respondsToSelector:cameraRollSel]) {
                camRoll = ((id (*)(id, SEL))[pl methodForSelector:cameraRollSel])(pl, cameraRollSel);
            }
            if (camRoll) {
                if ([camRoll respondsToSelector:removeAssetSel]) {
                    ((void (*)(id, SEL, id))[camRoll methodForSelector:removeAssetSel])(camRoll, removeAssetSel, asset);
                } else if ([camRoll isKindOfClass:[NSManagedObject class]] && ((NSManagedObject *)camRoll).entity.relationshipsByName[@"assets"]) {
                    NSManagedObject *crMo = (NSManagedObject *)camRoll;
                    id crRel = [crMo valueForKey:@"assets"];
                    if ([crRel isKindOfClass:[NSOrderedSet class]]) {
                        NSMutableOrderedSet *m = [crMo mutableOrderedSetValueForKey:@"assets"];
                        if (m && [m containsObject:asset]) [m removeObject:asset];
                    } else if ([crRel isKindOfClass:[NSSet class]]) {
                        NSMutableSet *m = [crMo mutableSetValueForKey:@"assets"];
                        if (m) [m removeObject:asset];
                    }
                }
                if ([camRoll respondsToSelector:updateCountSel]) {
                    ((void (*)(id, SEL))[camRoll methodForSelector:updateCountSel])(camRoll, updateCountSel);
                }
            }
            if (albumEnt) {
                NSFetchRequest *crReq = [[NSFetchRequest alloc] init];
                crReq.entity = albumEnt;
                crReq.predicate = [NSPredicate predicateWithFormat:@"kind == %d OR kind == %d", 1000, 1613];
                NSError *crErr = nil;
                NSArray *crAlbums = [moc executeFetchRequest:crReq error:&crErr];
                if (!crErr && crAlbums) {
                    for (id crObj in crAlbums) {
                        if (![crObj isKindOfClass:[NSManagedObject class]]) continue;
                        NSManagedObject *crMo = (NSManagedObject *)crObj;
                        if ([crMo respondsToSelector:removeAssetSel]) {
                            ((void (*)(id, SEL, id))[crMo methodForSelector:removeAssetSel])(crMo, removeAssetSel, asset);
                        } else if (crMo.entity.relationshipsByName[@"assets"]) {
                            id crRel = [crMo valueForKey:@"assets"];
                            if ([crRel isKindOfClass:[NSOrderedSet class]]) {
                                NSMutableOrderedSet *m = [crMo mutableOrderedSetValueForKey:@"assets"];
                                if (m && [m containsObject:asset]) [m removeObject:asset];
                            } else if ([crRel isKindOfClass:[NSSet class]]) {
                                NSMutableSet *m = [crMo mutableSetValueForKey:@"assets"];
                                if (m) [m removeObject:asset];
                            }
                        }
                        if ([crMo respondsToSelector:updateCountSel]) {
                            ((void (*)(id, SEL))[crMo methodForSelector:updateCountSel])(crMo, updateCountSel);
                        }
                    }
                }
            }

            if ([syncedAlbum respondsToSelector:addAssetSel]) {
                ((void (*)(id, SEL, id))[syncedAlbum methodForSelector:addAssetSel])(syncedAlbum, addAssetSel, asset);
            } else if (syncedAlbum.entity.relationshipsByName[@"assets"]) {
                NSMutableOrderedSet *assetsSet = [syncedAlbum mutableOrderedSetValueForKey:@"assets"];
                if (assetsSet && ![assetsSet containsObject:asset]) {
                    [assetsSet addObject:asset];
                }
            } else {
                attemptReason = @"addAsset:/assets relationship missing on synced album";
                return;
            }

            if ([syncedAlbum respondsToSelector:updateCountSel]) {
                ((void (*)(id, SEL))[syncedAlbum methodForSelector:updateCountSel])(syncedAlbum, updateCountSel);
            }

            NSError *saveErr = nil;
            if ([moc save:&saveErr] && !saveErr) {
                attemptOk = YES;
            } else {
                attemptReason = saveErr ? [NSString stringWithFormat:@"CoreData save error (%@:%ld): %@", saveErr.domain, (long)saveErr.code, saveErr.localizedDescription ?: @""]
                                        : @"CoreData save returned NO";
            }
        };

        ((void (*)(id, SEL, id))[pl methodForSelector:txSel])(pl, txSel, txBlock);
        if (attemptOk) {
            moved = YES;
            break;
        }
        lastReason = attemptReason;
        if (attempt + 1 < 4) {
            usleep(150000);
        }
    }

    if (moved) {
        AppendLog([NSString stringWithFormat:@"Moved asset %@ to independent synced album '%@' via local fallback (kind=1550)",
                   savedAssetUrl.absoluteString ?: @"", albumName]);
    } else {
        AppendLog([NSString stringWithFormat:@"Warning: failed to move asset %@ to synced album '%@': %@; falling back to regular album",
                   savedAssetUrl.absoluteString ?: @"", albumName, lastReason]);
    }
    return moved;
}

static NSArray *ListSyncedPhotoFoldersSync(void) {
    if (IsPhotosHelperActive()) {
        NSDictionary *resp = InvokePhotosHelperSync(@{@"op": @"list"}, 10.0);
        if (resp && [resp[@"ok"] boolValue] && [resp[@"albums"] isKindOfClass:[NSArray class]]) {
            return (NSArray *)resp[@"albums"];
        }
        AppendLog([NSString stringWithFormat:@"assetsd helper list synced albums failed: %@", resp[@"error"] ?: @"unknown error"]);
        return @[];
    }

    dispatch_semaphore_t lock = MediaSerialLock();
    dispatch_semaphore_wait(lock, DISPATCH_TIME_FOREVER);

    dlopen("/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/PhotoLibraryServices", RTLD_LAZY);
    Class plClass = NSClassFromString(@"PLPhotoLibrary");
    SEL sharedSel = NSSelectorFromString(@"sharedPhotoLibrary");
    SEL txSel = NSSelectorFromString(@"performTransactionAndWait:");
    SEL mocSel = NSSelectorFromString(@"managedObjectContext");

    NSMutableArray *result = [[NSMutableArray alloc] init];
    if (!plClass || ![plClass respondsToSelector:sharedSel]) {
        dispatch_semaphore_signal(lock);
        return result;
    }

    id pl = ((id (*)(id, SEL))[plClass methodForSelector:sharedSel])(plClass, sharedSel);
    if (!pl || ![pl respondsToSelector:txSel] || ![pl respondsToSelector:mocSel]) {
        dispatch_semaphore_signal(lock);
        return result;
    }

    void (^txBlock)(void) = ^{
        NSManagedObjectContext *moc = ((id (*)(id, SEL))[pl methodForSelector:mocSel])(pl, mocSel);
        if (!moc || ![moc isKindOfClass:[NSManagedObjectContext class]]) {
            return;
        }

        NSEntityDescription *albumEnt = nil;
        for (NSString *entName in @[@"Album", @"GenericAlbum"]) {
            NSEntityDescription *ent = [NSEntityDescription entityForName:entName inManagedObjectContext:moc];
            if (ent && ent.attributesByName[@"kind"] && ent.attributesByName[@"title"]) {
                albumEnt = ent;
                break;
            }
        }
        if (!albumEnt) return;

        NSFetchRequest *req = [[NSFetchRequest alloc] init];
        req.entity = albumEnt;
        req.predicate = [NSPredicate predicateWithFormat:@"kind == %d", 1550];
        NSError *fetchErr = nil;
        NSArray *albums = [moc executeFetchRequest:req error:&fetchErr];
        if (fetchErr || !albums) return;

        NSDictionary *attrs = albumEnt.attributesByName;
        NSDictionary *rels = albumEnt.relationshipsByName;
        for (id obj in albums) {
            if (![obj isKindOfClass:[NSManagedObject class]]) continue;
            NSManagedObject *alb = (NSManagedObject *)obj;
            id titleVal = [alb valueForKey:@"title"];
            NSString *title = [titleVal isKindOfClass:[NSString class]] ? (NSString *)titleVal : @"";
            title = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (title.length == 0) continue;

            NSString *albId = attrs[@"uuid"] ? DaemonUuidStringFromObject([alb valueForKey:@"uuid"]) : @"";
            if (albId.length == 0) {
                NSURL *uri = [[alb objectID] URIRepresentation];
                albId = uri ? (uri.absoluteString ?: @"") : @"";
            }

            long long count = 0;
            if (rels[@"assets"]) {
                id assetsRel = [alb valueForKey:@"assets"];
                if ([assetsRel respondsToSelector:@selector(count)]) {
                    count = (long long)[assetsRel count];
                }
            } else if (attrs[@"cachedCount"]) {
                id cc = [alb valueForKey:@"cachedCount"];
                if ([cc respondsToSelector:@selector(longLongValue)]) {
                    count = [cc longLongValue];
                }
            }

            [result addObject:@{
                @"id": albId,
                @"name": title,
                @"count": @(count)
            }];
        }
    };

    ((void (*)(id, SEL, id))[pl methodForSelector:txSel])(pl, txSel, txBlock);
    dispatch_semaphore_signal(lock);

    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSString *na = a[@"name"] ?: @"";
        NSString *nb = b[@"name"] ?: @"";
        return [na localizedStandardCompare:nb];
    }];
    return result;
}

static NSDictionary *DeleteSyncedPhotoFolderSync(NSString *albumId, NSString *albumName) {
    NSString *cleanId = albumId ? [albumId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    NSString *cleanName = albumName ? [albumName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (cleanId.length == 0 && cleanName.length == 0) {
        return @{@"ok": @NO, @"error": @"Missing album id or name"};
    }

    if (IsPhotosHelperActive()) {
        NSDictionary *resp = InvokePhotosHelperSync(@{
            @"op": @"delete",
            @"albumId": cleanId,
            @"albumName": cleanName
        }, 15.0);
        if (resp) {
            return resp;
        }
        return @{@"ok": @NO, @"error": @"Empty response from assetsd Photos helper"};
    }

    dispatch_semaphore_t lock = MediaSerialLock();
    dispatch_semaphore_wait(lock, DISPATCH_TIME_FOREVER);

    dlopen("/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/PhotoLibraryServices", RTLD_LAZY);
    Class plClass = NSClassFromString(@"PLPhotoLibrary");
    Class albumListClass = NSClassFromString(@"PLManagedAlbumList");
    SEL sharedSel = NSSelectorFromString(@"sharedPhotoLibrary");
    SEL txSel = NSSelectorFromString(@"performTransactionAndWait:");
    SEL mocSel = NSSelectorFromString(@"managedObjectContext");
    SEL deleteImagesSel = NSSelectorFromString(@"deleteImages:");
    SEL allAlbumsSel = NSSelectorFromString(@"allAlbumsInPhotoLibrary:");
    SEL albumListSel = NSSelectorFromString(@"albumListInPhotoLibrary:");
    SEL mainFileUrlSel = NSSelectorFromString(@"mainFileURL");
    SEL pathForOrigSel = NSSelectorFromString(@"pathForOriginalFile");

    if (!plClass || ![plClass respondsToSelector:sharedSel]) {
        dispatch_semaphore_signal(lock);
        return @{@"ok": @NO, @"error": @"PLPhotoLibrary unavailable"};
    }
    id pl = ((id (*)(id, SEL))[plClass methodForSelector:sharedSel])(plClass, sharedSel);
    if (!pl || ![pl respondsToSelector:txSel] || ![pl respondsToSelector:mocSel]) {
        dispatch_semaphore_signal(lock);
        return @{@"ok": @NO, @"error": @"PLPhotoLibrary transaction/moc unavailable"};
    }

    __block BOOL ok = NO;
    __block NSString *errMsg = @"";
    __block NSString *deletedName = cleanName;
    __block long long deletedAssets = 0;
    __block NSMutableSet *filesToUnlink = [[NSMutableSet alloc] init];

    void (^txBlock)(void) = ^{
        NSManagedObjectContext *moc = ((id (*)(id, SEL))[pl methodForSelector:mocSel])(pl, mocSel);
        if (!moc || ![moc isKindOfClass:[NSManagedObjectContext class]]) {
            errMsg = @"managedObjectContext is nil";
            return;
        }

        NSEntityDescription *albumEnt = nil;
        for (NSString *entName in @[@"Album", @"GenericAlbum"]) {
            NSEntityDescription *ent = [NSEntityDescription entityForName:entName inManagedObjectContext:moc];
            if (ent && ent.attributesByName[@"kind"] && ent.attributesByName[@"title"]) {
                albumEnt = ent;
                break;
            }
        }
        if (!albumEnt) {
            errMsg = @"Album CoreData entity unavailable";
            return;
        }

        NSManagedObject *targetAlbum = nil;
        NSAttributeDescription *uuidAttr = albumEnt.attributesByName[@"uuid"];
        if (cleanId.length > 0 && uuidAttr) {
            id queryVal = DaemonUuidValueForAttribute(uuidAttr, cleanId);
            if (queryVal) {
                NSFetchRequest *req = [[NSFetchRequest alloc] init];
                req.entity = albumEnt;
                req.fetchLimit = 1;
                if (uuidAttr.attributeType == NSStringAttributeType) {
                    req.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND uuid ==[c] %@", 1550, queryVal];
                } else {
                    req.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND uuid == %@", 1550, queryVal];
                }
                NSError *fetchErr = nil;
                NSArray *found = [moc executeFetchRequest:req error:&fetchErr];
                if (!fetchErr && found.count > 0 && [found[0] isKindOfClass:[NSManagedObject class]]) {
                    targetAlbum = (NSManagedObject *)found[0];
                }
            }
        }
        if (!targetAlbum && cleanName.length > 0) {
            NSFetchRequest *req = [[NSFetchRequest alloc] init];
            req.entity = albumEnt;
            req.fetchLimit = 1;
            req.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND title == %@", 1550, cleanName];
            NSError *fetchErr = nil;
            NSArray *found = [moc executeFetchRequest:req error:&fetchErr];
            if (!fetchErr && found.count > 0 && [found[0] isKindOfClass:[NSManagedObject class]]) {
                targetAlbum = (NSManagedObject *)found[0];
            }
        }
        if (!targetAlbum) {
            errMsg = @"Synced photo folder not found";
            return;
        }

        id tVal = [targetAlbum valueForKey:@"title"];
        if ([tVal isKindOfClass:[NSString class]] && ((NSString *)tVal).length > 0) {
            deletedName = (NSString *)tVal;
        }

        NSMutableArray *assetsCopy = [NSMutableArray array];
        if (targetAlbum.entity.relationshipsByName[@"assets"]) {
            id assetsRel = [targetAlbum valueForKey:@"assets"];
            if ([assetsRel isKindOfClass:[NSOrderedSet class]]) {
                [assetsCopy addObjectsFromArray:[(NSOrderedSet *)assetsRel array]];
            } else if ([assetsRel isKindOfClass:[NSSet class]]) {
                [assetsCopy addObjectsFromArray:[(NSSet *)assetsRel allObjects]];
            } else if ([assetsRel isKindOfClass:[NSArray class]]) {
                [assetsCopy addObjectsFromArray:(NSArray *)assetsRel];
            }
        }

        NSMutableArray *syncedAssetsToDelete = [NSMutableArray array];
        for (id obj in assetsCopy) {
            if (![obj isKindOfClass:[NSManagedObject class]]) continue;
            NSManagedObject *asset = (NSManagedObject *)obj;
            NSDictionary *aAttrs = asset.entity.attributesByName;
            // Safety guard: NEVER delete Camera Roll assets (savedAssetType 3 or 256)
            if (!aAttrs[@"savedAssetType"]) continue;
            id savedTypeVal = [asset valueForKey:@"savedAssetType"];
            if (![savedTypeVal respondsToSelector:@selector(intValue)]) continue;
            int st = [savedTypeVal intValue];
            if (st == 3 || st == 256) {
                continue;
            }
            [syncedAssetsToDelete addObject:asset];

            NSString *filePath = nil;
            if ([asset respondsToSelector:mainFileUrlSel]) {
                id urlObj = ((id (*)(id, SEL))[asset methodForSelector:mainFileUrlSel])(asset, mainFileUrlSel);
                if ([urlObj isKindOfClass:[NSURL class]]) {
                    filePath = [(NSURL *)urlObj path];
                }
            }
            if ((!filePath || filePath.length == 0) && [asset respondsToSelector:pathForOrigSel]) {
                id pathObj = ((id (*)(id, SEL))[asset methodForSelector:pathForOrigSel])(asset, pathForOrigSel);
                if ([pathObj isKindOfClass:[NSString class]]) {
                    filePath = (NSString *)pathObj;
                }
            }
            if ((!filePath || filePath.length == 0) && aAttrs[@"directory"] && aAttrs[@"filename"]) {
                id dObj = [asset valueForKey:@"directory"];
                id fObj = [asset valueForKey:@"filename"];
                if ([dObj isKindOfClass:[NSString class]] && [fObj isKindOfClass:[NSString class]] &&
                    ((NSString *)dObj).length > 0 && ((NSString *)fObj).length > 0) {
                    NSString *joined = [(NSString *)dObj stringByAppendingPathComponent:(NSString *)fObj];
                    filePath = [joined hasPrefix:@"/"] ? joined : [@"/var/mobile/Media" stringByAppendingPathComponent:joined];
                }
            }
            if (filePath && ([filePath hasPrefix:@"/var/mobile/Media/DCIM/"] ||
                             [filePath hasPrefix:@"/var/mobile/Media/PhotoData/Sync/"])) {
                [filesToUnlink addObject:filePath];
            }
        }

        deletedAssets = (long long)syncedAssetsToDelete.count;
        if (syncedAssetsToDelete.count > 0) {
            if ([pl respondsToSelector:deleteImagesSel]) {
                ((void (*)(id, SEL, id))[pl methodForSelector:deleteImagesSel])(pl, deleteImagesSel, syncedAssetsToDelete);
            } else {
                for (NSManagedObject *asset in syncedAssetsToDelete) {
                    [moc deleteObject:asset];
                }
            }
        }

        if (albumListClass) {
            id listObj = nil;
            if ([albumListClass respondsToSelector:allAlbumsSel]) {
                listObj = ((id (*)(id, SEL, id))[albumListClass methodForSelector:allAlbumsSel])(albumListClass, allAlbumsSel, pl);
            }
            if (!listObj && [albumListClass respondsToSelector:albumListSel]) {
                listObj = ((id (*)(id, SEL, id))[albumListClass methodForSelector:albumListSel])(albumListClass, albumListSel, pl);
            }
            if ([listObj isKindOfClass:[NSManagedObject class]]) {
                NSManagedObject *listMo = (NSManagedObject *)listObj;
                if (listMo.entity.relationshipsByName[@"albums"]) {
                    NSMutableOrderedSet *listAlbums = [listMo mutableOrderedSetValueForKey:@"albums"];
                    if (listAlbums && [listAlbums containsObject:targetAlbum]) {
                        [listAlbums removeObject:targetAlbum];
                    }
                }
            }
        }

        [moc deleteObject:targetAlbum];

        NSError *saveErr = nil;
        if ([moc save:&saveErr] && !saveErr) {
            ok = YES;
        } else {
            errMsg = saveErr ? [NSString stringWithFormat:@"CoreData save error (%@:%ld): %@", saveErr.domain, (long)saveErr.code, saveErr.localizedDescription ?: @""]
                             : @"CoreData save returned NO";
        }
    };

    ((void (*)(id, SEL, id))[pl methodForSelector:txSel])(pl, txSel, txBlock);

    long long unlinkedFiles = 0;
    if (ok) {
        for (NSString *p in filesToUnlink) {
            const char *cpath = [p UTF8String];
            if (cpath && access(cpath, F_OK) == 0) {
                if (unlink(cpath) == 0) {
                    unlinkedFiles++;
                }
            }
        }
    }

    dispatch_semaphore_signal(lock);

    if (ok) {
        AppendLog([NSString stringWithFormat:@"Deleted synced photo folder '%@' (assets=%lld, files=%lld)",
                   deletedName, deletedAssets, unlinkedFiles]);
        return @{
            @"ok": @YES,
            @"name": deletedName ?: @"",
            @"deletedAssets": @(deletedAssets),
            @"deletedFiles": @(unlinkedFiles)
        };
    }

    AppendLog([NSString stringWithFormat:@"Failed to delete synced photo folder '%@' (id='%@'): %@",
               cleanName, cleanId, errMsg]);
    return @{@"ok": @NO, @"error": errMsg.length > 0 ? errMsg : @"Failed to delete synced photo folder"};
}

static NSDictionary *SaveMediaToPhotosAppSync(NSString *filePath, NSString *albumName, BOOL isVideo) {
    if (!filePath || filePath.length == 0) {
        return @{@"ok": @NO, @"error": @"Missing staged file path"};
    }
    NSData *imageData = nil;
    NSURL *fileURL = [NSURL fileURLWithPath:filePath];
    if (!isVideo) {
        NSError *readErr = nil;
        imageData = [NSData dataWithContentsOfFile:filePath options:NSDataReadingMappedIfSafe error:&readErr];
        if (!imageData || imageData.length == 0) {
            NSString *msg = [NSString stringWithFormat:@"Failed to read staged image %@: %@", filePath, readErr.localizedDescription ?: @"empty"];
            AppendLog(msg);
            return @{@"ok": @NO, @"error": msg};
        }
    }

    dispatch_semaphore_t lock = MediaSerialLock();
    dispatch_semaphore_wait(lock, DISPATCH_TIME_FOREVER);

    MediaImportWorker *worker = [MediaImportWorker sharedWorker];

    if (isVideo) {
        __block BOOL compatible = NO;
        dispatch_semaphore_t compatSem = dispatch_semaphore_create(0);
        [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
            (void)albumCache;
            compatible = [lib videoAtPathIsCompatibleWithSavedPhotosAlbum:fileURL];
            dispatch_semaphore_signal(compatSem);
        }];
        dispatch_semaphore_wait(compatSem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
        AppendLog([NSString stringWithFormat:@"Photos video compatibility check for '%@': %@",
                   [filePath lastPathComponent], compatible ? @"YES" : @"NO (still attempting import)"]);
    }

    NSURL *savedAssetUrl = nil;
    NSError *writeErr = nil;
    const int maxAttempts = 6;
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
        __block NSURL *assetUrl = nil;
        __block NSError *err = nil;
        dispatch_semaphore_t writeSem = dispatch_semaphore_create(0);

        [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
            (void)albumCache;
            if (isVideo) {
                [lib writeVideoAtPathToSavedPhotosAlbum:fileURL completionBlock:^(NSURL *url, NSError *error) {
                    assetUrl = url;
                    err = error;
                    dispatch_semaphore_signal(writeSem);
                }];
            } else {
                [lib writeImageDataToSavedPhotosAlbum:imageData metadata:nil completionBlock:^(NSURL *url, NSError *error) {
                    assetUrl = url;
                    err = error;
                    dispatch_semaphore_signal(writeSem);
                }];
            }
        }];

        long timedOut = dispatch_semaphore_wait(writeSem, dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC));
        if (timedOut != 0) {
            writeErr = [NSError errorWithDomain:@"com.local.transferd.media" code:-3 userInfo:@{NSLocalizedDescriptionKey: @"Timed out writing to Photos library"}];
            break;
        }
        if (assetUrl && !err) {
            savedAssetUrl = assetUrl;
            writeErr = nil;
            break;
        }
        writeErr = err;
        if (err && err.code == ALAssetsLibraryWriteBusyError && attempt + 1 < maxAttempts) {
            AppendLog([NSString stringWithFormat:@"Photos library busy (-3301), retrying %d/%d...", attempt + 1, maxAttempts]);
            usleep(250000);
            continue;
        }
        break;
    }

    if (!savedAssetUrl) {
        dispatch_semaphore_signal(lock);
        NSString *msg = writeErr
            ? [NSString stringWithFormat:@"Photos import failed (%@:%ld): %@", writeErr.domain, (long)writeErr.code, writeErr.localizedDescription ?: @""]
            : @"Photos import failed (no asset URL returned)";
        AppendLog(msg);
        return @{@"ok": @NO, @"error": msg};
    }

    NSString *cleanAlbum = albumName ? [albumName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (cleanAlbum.length > 0) {
        BOOL movedToSynced = MoveSavedAssetToSyncedAlbumSync(savedAssetUrl, cleanAlbum);
        if (!movedToSynced) {
            NSError *albumErr = nil;
            ALAssetsGroup *targetGroup = EnsureEditableAlbumSync(worker, cleanAlbum, &albumErr);
            if (targetGroup) {
                ALAsset *loadedAsset = nil;
                for (int tryIdx = 0; tryIdx < 4; tryIdx++) {
                    __block ALAsset *a = nil;
                    __block NSError *aErr = nil;
                    dispatch_semaphore_t assetSem = dispatch_semaphore_create(0);
                    [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
                        (void)albumCache;
                        [lib assetForURL:savedAssetUrl resultBlock:^(ALAsset *asset) {
                            a = asset;
                            dispatch_semaphore_signal(assetSem);
                        } failureBlock:^(NSError *error) {
                            aErr = error;
                            dispatch_semaphore_signal(assetSem);
                        }];
                    }];
                    dispatch_semaphore_wait(assetSem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
                    if (a) {
                        loadedAsset = a;
                        break;
                    }
                    if (aErr) {
                        albumErr = aErr;
                    }
                    usleep(150000);
                }

                if (loadedAsset) {
                    __block BOOL added = NO;
                    dispatch_semaphore_t addSem = dispatch_semaphore_create(0);
                    [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
                        (void)lib;
                        (void)albumCache;
                        added = [targetGroup addAsset:loadedAsset];
                        dispatch_semaphore_signal(addSem);
                    }];
                    dispatch_semaphore_wait(addSem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
                    AppendLog([NSString stringWithFormat:@"Added asset %@ to Photos album '%@' (ok=%@)", savedAssetUrl.absoluteString, cleanAlbum, added ? @"YES" : @"NO"]);
                } else {
                    AppendLog([NSString stringWithFormat:@"Warning: asset %@ saved to Camera Roll but could not load ALAsset for album '%@': %@", savedAssetUrl.absoluteString, cleanAlbum, albumErr.localizedDescription ?: @"nil"]);
                }
            } else {
                AppendLog([NSString stringWithFormat:@"Warning: asset saved to Camera Roll, album '%@' unavailable: %@", cleanAlbum, albumErr.localizedDescription ?: @"unknown"]);
            }
        }
    }

    // Small gap guarantees strictly monotonic Photos.sqlite timestamps / ordering
    usleep(15000);
    dispatch_semaphore_signal(lock);

    AppendLog([NSString stringWithFormat:@"Saved %@ to Photos app (album='%@', url=%@)", [filePath lastPathComponent], cleanAlbum, savedAssetUrl.absoluteString]);
    return @{
        @"ok": @YES,
        @"target": @"photos",
        @"album": cleanAlbum,
        @"assetUrl": savedAssetUrl.absoluteString ?: @""
    };
}

static id gPersistentDownloadQueue = nil;

static id SharedMediaDownloadQueue(Class queueClass, SEL kindsSel, SEL initKindsSel) {
    if (gPersistentDownloadQueue) {
        return gPersistentDownloadQueue;
    }
    if (!queueClass || ![queueClass respondsToSelector:kindsSel] || ![queueClass instancesRespondToSelector:initKindsSel]) {
        return nil;
    }
    IMP kindsImp = [queueClass methodForSelector:kindsSel];
    id (*kindsFn)(id, SEL) = (id (*)(id, SEL))kindsImp;
    id mediaKinds = kindsFn(queueClass, kindsSel);
    if (!mediaKinds) return nil;

    IMP initKindsImp = [queueClass instanceMethodForSelector:initKindsSel];
    id (*initKindsFn)(id, SEL, id) = (id (*)(id, SEL, id))initKindsImp;
    gPersistentDownloadQueue = initKindsFn([queueClass alloc], initKindsSel, mediaKinds);
    return gPersistentDownloadQueue;
}

static NSDictionary *SaveVideoToVideosApp(NSString *filePath, NSString *fileName, NSString *albumName, int boundPort) {
    if (!filePath || filePath.length == 0 || boundPort <= 0) {
        return SaveMediaToPhotosAppSync(filePath, albumName, YES);
    }

    EnsureMediaDirs();
    CleanupOldFilesInDir(VideoQueueDir(), 1800.0);

    NSString *ext = SafeVideoExtension(fileName ?: filePath);
    NSString *token = [NSString stringWithFormat:@"%08x%08x.%@", (unsigned)arc4random(), (unsigned)time(NULL), ext];
    NSString *queuedPath = [VideoQueueDir() stringByAppendingPathComponent:token];

    if (rename([filePath UTF8String], [queuedPath UTF8String]) != 0) {
        NSError *moveErr = nil;
        if (![[NSFileManager defaultManager] moveItemAtPath:filePath toPath:queuedPath error:&moveErr]) {
            AppendLog([NSString stringWithFormat:@"Failed to move video into queue: %@", moveErr.localizedDescription ?: @(strerror(errno))]);
            return SaveMediaToPhotosAppSync(filePath, albumName, YES);
        }
    }

    struct stat qst;
    long long fileSize = (stat([queuedPath UTF8String], &qst) == 0) ? (long long)qst.st_size : 0;
    AVURLAsset *avAsset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:queuedPath] options:nil];
    double durSec = avAsset ? CMTimeGetSeconds(avAsset.duration) : 0.0;
    long long durationMs = (isfinite(durSec) && durSec > 0.0) ? (long long)(durSec * 1000.0) : 0;
    BOOL playable = avAsset ? avAsset.playable : NO;
    AppendLog([NSString stringWithFormat:@"Preparing Videos.app import: file='%@' token=%@ size=%lld durationMs=%lld playable=%@",
               fileName, token, fileSize, durationMs, playable ? @"YES" : @"NO"]);

    void *ssHandle = dlopen("/System/Library/PrivateFrameworks/StoreServices.framework/StoreServices", RTLD_LAZY);
    NSString *movieKind = @"feature-movie";
    if (ssHandle) {
        void *sym = dlsym(ssHandle, "SSDownloadKindMovie");
        if (sym) {
            NSString *const *ptr = (NSString *const *)sym;
            if (ptr && *ptr && [*ptr isKindOfClass:[NSString class]] && (*ptr).length > 0) {
                movieKind = *ptr;
            }
        }
    }
    Class metaClass = NSClassFromString(@"SSDownloadMetadata");
    Class dlClass = NSClassFromString(@"SSDownload");
    Class queueClass = NSClassFromString(@"SSDownloadQueue");

    SEL initDictSel = NSSelectorFromString(@"initWithDictionary:");
    SEL initMetaSel = NSSelectorFromString(@"initWithDownloadMetadata:");
    SEL kindsSel = NSSelectorFromString(@"mediaDownloadKinds");
    SEL initKindsSel = NSSelectorFromString(@"initWithDownloadKinds:");
    SEL addDlSel = NSSelectorFromString(@"addDownload:");
    SEL setKindSel = NSSelectorFromString(@"setKind:");

    BOOL canEnqueue = metaClass && dlClass && queueClass &&
                      [metaClass instancesRespondToSelector:initDictSel] &&
                      [dlClass instancesRespondToSelector:initMetaSel] &&
                      [queueClass respondsToSelector:kindsSel] &&
                      [queueClass instancesRespondToSelector:initKindsSel] &&
                      [queueClass instancesRespondToSelector:addDlSel];

    if (canEnqueue) {
        id mediaKindsObj = ((id (*)(id, SEL))[queueClass methodForSelector:kindsSel])(queueClass, kindsSel);
        AppendLog([NSString stringWithFormat:@"Videos.app import using movieKind='%@' (mediaDownloadKinds=%@)",
                   movieKind, mediaKindsObj ?: @"nil"]);

        NSString *displayTitle = [[fileName ?: @"Video" lastPathComponent] stringByDeletingPathExtension];
        if (!displayTitle || displayTitle.length == 0) displayTitle = @"Video";
        NSDate *now = [NSDate date];
        NSDateComponents *comps = [[NSCalendar currentCalendar] components:NSCalendarUnitYear fromDate:now];
        int currentYear = comps ? (int)comps.year : 2026;
        int itemId = (int)((arc4random() % 100000000) + 1);
        NSString *localUrl = [NSString stringWithFormat:@"http://127.0.0.1:%d/__video_import/%@", boundPort, token];

        NSDictionary *payload = @{
            @"purchaseDate": now,
            @"is-purchased-redownload": @YES,
            @"URL": localUrl,
            @"kind": movieKind,
            @"artworkURL": @"",
            @"artwork-urls": @{
                @"default": @{
                    @"url": @""
                },
                @"image-type": @"download-queue-item"
            },
            @"metadata": @{
                @"copyright": @"",
                @"description": @"",
                @"longDescription": @"",
                @"drmVersionNumber": @0,
                @"duration": @(durationMs),
                @"explicit": @0,
                @"fileExtension": ext,
                @"genre": @"Movies",
                @"itemId": @(itemId),
                @"itemName": displayTitle,
                @"kind": movieKind,
                @"releaseDate": now,
                @"sort-name": displayTitle,
                @"year": @(currentYear)
            }
        };

        IMP initDictImp = [metaClass instanceMethodForSelector:initDictSel];
        id (*initDictFn)(id, SEL, id) = (id (*)(id, SEL, id))initDictImp;
        id metad = initDictFn([metaClass alloc], initDictSel, payload);
        if (metad && [metad respondsToSelector:setKindSel]) {
            ((void (*)(id, SEL, id))[metad methodForSelector:setKindSel])(metad, setKindSel, movieKind);
        }

        IMP initMetaImp = [dlClass instanceMethodForSelector:initMetaSel];
        id (*initMetaFn)(id, SEL, id) = (id (*)(id, SEL, id))initMetaImp;
        id downl = metad ? initMetaFn([dlClass alloc], initMetaSel, metad) : nil;

        id dlQueue = SharedMediaDownloadQueue(queueClass, kindsSel, initKindsSel);

        if (dlQueue && downl) {
            IMP addDlImp = [dlQueue methodForSelector:addDlSel];
            BOOL (*addDlFn)(id, SEL, id) = (BOOL (*)(id, SEL, id))addDlImp;
            BOOL ok = addDlFn(dlQueue, addDlSel, downl);
            if (ok) {
                AppendLog([NSString stringWithFormat:@"Enqueued movie (%@) '%@' into Videos.app (%@)", movieKind, fileName, localUrl]);
                return @{@"ok": @YES, @"target": @"videos", @"token": token};
            }
            AppendLog([NSString stringWithFormat:@"SSDownloadQueue addDownload: returned NO for '%@' (kind=%@); falling back to Photos app", fileName, movieKind]);
        } else {
            AppendLog(@"StoreServices download objects could not be created; falling back to Photos app");
        }
    } else {
        AppendLog(@"StoreServices classes unavailable; falling back to Photos app for video");
    }

    NSDictionary *fallbackRes = SaveMediaToPhotosAppSync(queuedPath, albumName, YES);
    unlink([queuedPath UTF8String]);
    return fallbackRes;
}

#pragma mark - Fast File Move & Strict FIFO Media Import Queue

static BOOL WriteAllFD(int fd, const uint8_t *bytes, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t w = write(fd, bytes + written, len - written);
        if (w > 0) {
            written += (size_t)w;
            continue;
        }
        if (w < 0 && errno == EINTR) {
            continue;
        }
        return NO;
    }
    return YES;
}

static BOOL MoveOrAppendFile(NSString *srcPath, NSString *destPath, BOOL append) {
    if (!srcPath || srcPath.length == 0 || !destPath || destPath.length == 0) {
        return NO;
    }
    const char *srcC = [srcPath UTF8String];
    const char *dstC = [destPath UTF8String];
    if (!srcC || !dstC) return NO;

    if (!append) {
        if (rename(srcC, dstC) == 0) {
            return YES;
        }
        if (errno != EXDEV) {
            unlink(dstC);
            if (rename(srcC, dstC) == 0) {
                return YES;
            }
            if (errno != EXDEV) {
                AppendLog([NSString stringWithFormat:@"MoveOrAppendFile rename failed (%s -> %s): %s", srcC, dstC, strerror(errno)]);
                return NO;
            }
        }
    }

    int inFD = open(srcC, O_RDONLY);
    if (inFD < 0) return NO;

    int outFlags = O_WRONLY | O_CREAT | (append ? O_APPEND : O_TRUNC);
    int outFD = open(dstC, outFlags, 0644);
    if (outFD < 0) {
        close(inFD);
        return NO;
    }

    const size_t bufCap = 65536;
    uint8_t *buf = (uint8_t *)malloc(bufCap);
    BOOL ok = (buf != NULL);
    while (ok) {
        ssize_t r = read(inFD, buf, bufCap);
        if (r > 0) {
            if (!WriteAllFD(outFD, buf, (size_t)r)) {
                ok = NO;
                break;
            }
        } else if (r == 0) {
            break;
        } else if (errno == EINTR) {
            continue;
        } else {
            ok = NO;
            break;
        }
    }
    if (buf) free(buf);
    close(outFD);
    close(inFD);
    if (ok) {
        unlink(srcC);
    }
    return ok;
}

static dispatch_queue_t MediaImportSerialQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        q = dispatch_queue_create("com.local.transfer.media.import.fifo", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static NSLock *MediaImportStateLock(void) {
    static NSLock *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [[NSLock alloc] init];
    });
    return lock;
}

static long long gMediaPendingCount = 0;
static long long gMediaDoneCount = 0;
static long long gMediaFailedCount = 0;
static long long gMediaBatchTotal = 0;
static long long gMediaBatchDone = 0;
static long long gMediaBatchFailed = 0;
static NSString *gMediaLastError = nil;

static NSDictionary *MediaImportStatusSnapshot(void) {
    NSLock *lock = MediaImportStateLock();
    [lock lock];
    NSDictionary *snap = @{
        @"ok": @YES,
        @"pending": @(gMediaPendingCount),
        @"done": @(gMediaDoneCount),
        @"failed": @(gMediaFailedCount),
        @"batchTotal": @(gMediaBatchTotal),
        @"batchDone": @(gMediaBatchDone),
        @"batchFailed": @(gMediaBatchFailed),
        @"lastError": gMediaLastError ?: @""
    };
    [lock unlock];
    return snap;
}

static NSDictionary *EnqueueMediaImportAsync(NSString *stagedPath, NSString *fileName, NSString *albumName, NSString *routeKind, int boundPort) {
    if (!stagedPath || stagedPath.length == 0) {
        return @{@"ok": @NO, @"error": @"Missing staged file path"};
    }
    NSString *cleanRoute = (routeKind && routeKind.length > 0) ? routeKind : @"photos-image";
    NSString *cleanAlbum = albumName ? [albumName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    NSString *cleanName = (fileName && fileName.length > 0) ? fileName : [stagedPath lastPathComponent];
    NSString *effectiveTarget = [cleanRoute isEqualToString:@"videos"] ? @"videos" : @"photos";

    NSLock *lock = MediaImportStateLock();
    [lock lock];
    if (gMediaPendingCount <= 0) {
        gMediaBatchTotal = 0;
        gMediaBatchDone = 0;
        gMediaBatchFailed = 0;
        gMediaLastError = nil;
    }
    gMediaPendingCount++;
    gMediaBatchTotal++;
    [lock unlock];

    NSString *pathCopy = [stagedPath copy];
    NSString *nameCopy = [cleanName copy];
    NSString *albumCopy = [cleanAlbum copy];
    NSString *routeCopy = [cleanRoute copy];

    dispatch_async(MediaImportSerialQueue(), ^{
        @autoreleasepool {
            NSDictionary *res = nil;
            if ([routeCopy isEqualToString:@"videos"]) {
                res = SaveVideoToVideosApp(pathCopy, nameCopy, albumCopy, boundPort);
            } else if ([routeCopy isEqualToString:@"photos-video"]) {
                res = SaveMediaToPhotosAppSync(pathCopy, albumCopy, YES);
            } else {
                res = SaveMediaToPhotosAppSync(pathCopy, albumCopy, NO);
            }
            const char *cpath = [pathCopy UTF8String];
            if (cpath) unlink(cpath);

            BOOL ok = res && [res[@"ok"] boolValue];
            NSString *errText = (!ok && res && [res[@"error"] isKindOfClass:[NSString class]]) ? (NSString *)res[@"error"] : nil;

            NSLock *stLock = MediaImportStateLock();
            [stLock lock];
            if (gMediaPendingCount > 0) gMediaPendingCount--;
            if (ok) {
                gMediaDoneCount++;
                gMediaBatchDone++;
            } else {
                gMediaFailedCount++;
                gMediaBatchFailed++;
                gMediaLastError = errText ?: @"Media import failed";
            }
            [stLock unlock];
        }
    });

    return @{
        @"ok": @YES,
        @"queued": @YES,
        @"target": effectiveTarget,
        @"album": cleanAlbum
    };
}

#pragma mark - URL Helpers & Local Album Enumeration / Push

static NSString *PercentEncodeQueryValue(NSString *raw) {
    if (!raw || raw.length == 0) return @"";
    NSData *utf8 = [raw dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8 || utf8.length == 0) return @"";
    const uint8_t *bytes = (const uint8_t *)utf8.bytes;
    NSMutableString *out = [NSMutableString stringWithCapacity:utf8.length * 2];
    static const char hex[] = "0123456789ABCDEF";
    for (NSUInteger i = 0; i < utf8.length; i++) {
        uint8_t c = bytes[i];
        BOOL unreserved = (c >= 'A' && c <= 'Z') ||
                          (c >= 'a' && c <= 'z') ||
                          (c >= '0' && c <= '9') ||
                          c == '-' || c == '_' || c == '.' || c == '~';
        if (unreserved) {
            [out appendFormat:@"%c", (char)c];
        } else {
            [out appendFormat:@"%%%c%c", hex[(c >> 4) & 0x0f], hex[c & 0x0f]];
        }
    }
    return out;
}

static NSString *ParseQueryParam(NSString *query, NSString *key) {
    if (!query || query.length == 0 || !key || key.length == 0) return @"";
    NSArray *pairs = [query componentsSeparatedByString:@"&"];
    for (NSString *pair in pairs) {
        if (pair.length == 0) continue;
        NSRange eq = [pair rangeOfString:@"="];
        NSString *k = (eq.location == NSNotFound) ? pair : [pair substringToIndex:eq.location];
        NSString *v = (eq.location == NSNotFound) ? @"" : [pair substringFromIndex:eq.location + 1];
        NSString *decodedKey = [[k stringByReplacingOccurrencesOfString:@"+" withString:@" "] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: k;
        if ([decodedKey isEqualToString:key]) {
            return [[v stringByReplacingOccurrencesOfString:@"+" withString:@" "] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: v;
        }
    }
    return @"";
}

static BOOL IsSpringBoardTweakActive(void);

static BOOL TriggerSystemUploadNotification(NSString *target, NSString *title, NSString *message, NSString *album, NSString *video) {
    NSString *cleanTarget = target ? [[target stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString] : @"";
    NSString *safeAlbum = album ? [album stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    NSString *safeVideo = video ? [video stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";

    if ([cleanTarget isEqualToString:@"videos"] || [cleanTarget isEqualToString:@"video"]) {
        cleanTarget = @"videos";
    } else if ([cleanTarget isEqualToString:@"photos"] || [cleanTarget isEqualToString:@"photo"]) {
        cleanTarget = @"photos";
    } else if (safeVideo.length > 0 && safeAlbum.length == 0) {
        cleanTarget = @"videos";
    } else {
        cleanTarget = @"photos";
    }

    NSString *defaultTitle = [cleanTarget isEqualToString:@"videos"] ? @"视频" : @"照片";
    NSString *safeTitle = (title && title.length > 0) ? title : defaultTitle;
    NSString *safeMsg = (message && message.length > 0) ? message : @"";
    if (safeMsg.length == 0) return NO;

    AppendLog([NSString stringWithFormat:@"Upload complete notification: target=%@ title=%@ msg=%@ (album='%@' video='%@')",
               cleanTarget, safeTitle, safeMsg, safeAlbum, safeVideo]);
    if (IsBulletinPluginActive() || IsSpringBoardTweakActive()) {
        EnsureBaseDir();
        NSString *queueDir = NotifyQueueDir();
        [[NSFileManager defaultManager] createDirectoryAtPath:queueDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        NSTimeInterval nowSec = [[NSDate date] timeIntervalSince1970];
        static volatile int64_t sNotifySeq = 0;
        long long seq = (long long)__sync_add_and_fetch(&sNotifySeq, 1);
        NSDictionary *payload = @{
            @"target": cleanTarget,
            @"title": safeTitle,
            @"message": safeMsg,
            @"album": safeAlbum,
            @"video": safeVideo,
            @"ts": @(nowSec)
        };
        NSString *fileName = [NSString stringWithFormat:@"notify_%013lld_%04lld.plist",
                              (long long)(nowSec * 1000.0), seq];
        NSString *queuedPath = [queueDir stringByAppendingPathComponent:fileName];
        if ([payload writeToFile:queuedPath atomically:YES] ||
            [payload writeToFile:NotifyPlistPath() atomically:YES]) {
            notify_post("com.local.transfer.notify");
            return YES;
        }
        AppendLog(@"Failed to enqueue notification plist; falling back to CFUserNotificationDisplayNotice");
    }
    ShowFallbackSystemNotice(safeTitle, safeMsg);
    return YES;
}

static NSArray *ListLocalPhotosAlbumsSync(NSError **outError) {
    MediaImportWorker *worker = [MediaImportWorker sharedWorker];
    __block NSMutableArray *cameraRolls = [[NSMutableArray alloc] init];
    __block NSMutableArray *customAlbums = [[NSMutableArray alloc] init];
    __block NSError *enumErr = nil;
    __block BOOL signaled = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    void (^signalOnce)(void) = ^{
        if (!signaled) {
            signaled = YES;
            dispatch_semaphore_signal(sem);
        }
    };

    [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
        (void)albumCache;
        [lib enumerateGroupsWithTypes:ALAssetsGroupAll usingBlock:^(ALAssetsGroup *group, BOOL *stop) {
            (void)stop;
            if (!group) {
                signalOnce();
                return;
            }
            NSInteger count = [group numberOfAssets];
            if (count <= 0) return;
            NSString *name = [group valueForProperty:ALAssetsGroupPropertyName];
            NSURL *gUrl = [group valueForProperty:ALAssetsGroupPropertyURL];
            NSNumber *gTypeNum = [group valueForProperty:ALAssetsGroupPropertyType];
            if (!name || name.length == 0 || !gUrl) return;
            BOOL isCameraRoll = (gTypeNum && [gTypeNum unsignedIntegerValue] == ALAssetsGroupSavedPhotos);
            NSDictionary *entry = @{
                @"id": gUrl.absoluteString,
                @"name": name,
                @"count": @((long long)count),
                @"isCameraRoll": @(isCameraRoll)
            };
            if (isCameraRoll) {
                [cameraRolls addObject:entry];
            } else {
                [customAlbums addObject:entry];
            }
        } failureBlock:^(NSError *error) {
            enumErr = error;
            signalOnce();
        }];
    }];

    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) != 0) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"com.local.transferd.media" code:-10 userInfo:@{NSLocalizedDescriptionKey: @"Timed out listing Photos albums"}];
        }
        return nil;
    }
    if (enumErr) {
        if (outError) *outError = enumErr;
        return nil;
    }
    [cameraRolls addObjectsFromArray:customAlbums];
    return cameraRolls;
}

static BOOL SendAllBytes(int sock, const uint8_t *bytes, size_t len, BOOL (^isCancelled)(void)) {
    size_t sent = 0;
    while (sent < len) {
        if (isCancelled && isCancelled()) return NO;
        ssize_t n = send(sock, bytes + sent, len - sent, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        sent += (size_t)n;
    }
    return YES;
}

static int ConnectTcpHostPort(NSString *host, int port) {
    if (!host || host.length == 0 || port <= 0 || port > 65535) return -1;
    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%d", port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    if (getaddrinfo([host UTF8String], portStr, &hints, &res) != 0 || !res) {
        return -1;
    }

    int sock = -1;
    for (struct addrinfo *p = res; p != NULL; p = p->ai_next) {
        sock = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (sock < 0) continue;

        int one = 1;
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        int bufSize = 262144;
        setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &bufSize, sizeof(bufSize));
        setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &bufSize, sizeof(bufSize));
        struct timeval sndTv;
        sndTv.tv_sec = 30;
        sndTv.tv_usec = 0;
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &sndTv, sizeof(sndTv));
        struct timeval rcvTv;
        rcvTv.tv_sec = 60;
        rcvTv.tv_usec = 0;
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &rcvTv, sizeof(rcvTv));

        if (connect(sock, p->ai_addr, p->ai_addrlen) == 0) {
            break;
        }
        close(sock);
        sock = -1;
    }

    freeaddrinfo(res);
    return sock;
}

@interface AlbumPushManager : NSObject
@property (nonatomic, strong) dispatch_queue_t pushQueue;
@property (nonatomic, strong) NSLock *stateLock;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, copy) NSString *albumName;
@property (nonatomic, assign) NSInteger total;
@property (nonatomic, assign) NSInteger done;
@property (nonatomic, assign) NSInteger failed;
@property (nonatomic, assign) NSInteger currentIndex;
@property (nonatomic, copy) NSString *currentName;
@property (nonatomic, assign) long long currentBytesSent;
@property (nonatomic, assign) long long currentBytesTotal;
@property (nonatomic, copy) NSString *lastError;
+ (instancetype)sharedManager;
- (BOOL)startPushAlbumUrl:(NSString *)albumUrlStr
                albumName:(NSString *)albumName
             targetOrigin:(NSString *)targetOrigin
               baseFolder:(NSString *)baseFolder
                    error:(NSString **)outError;
- (void)cancelPush;
- (NSDictionary *)statusSnapshot;
@end

@implementation AlbumPushManager

+ (instancetype)sharedManager {
    static AlbumPushManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[AlbumPushManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _pushQueue = dispatch_queue_create("com.local.transfer.push", DISPATCH_QUEUE_SERIAL);
        _stateLock = [[NSLock alloc] init];
        _albumName = @"";
        _currentName = @"";
        _lastError = @"";
    }
    return self;
}

- (void)cancelPush {
    [self.stateLock lock];
    self.cancelled = YES;
    [self.stateLock unlock];
}

- (BOOL)isCancelledFlag {
    [self.stateLock lock];
    BOOL c = self.cancelled;
    [self.stateLock unlock];
    return c;
}

- (NSDictionary *)statusSnapshot {
    [self.stateLock lock];
    NSDictionary *snap = @{
        @"ok": @YES,
        @"running": @(self.running),
        @"finished": @(self.finished),
        @"cancelled": @(self.cancelled),
        @"albumName": self.albumName ?: @"",
        @"total": @((long long)self.total),
        @"done": @((long long)self.done),
        @"failed": @((long long)self.failed),
        @"currentIndex": @((long long)self.currentIndex),
        @"currentName": self.currentName ?: @"",
        @"currentBytesSent": @(self.currentBytesSent),
        @"currentBytesTotal": @(self.currentBytesTotal),
        @"lastError": self.lastError ?: @""
    };
    [self.stateLock unlock];
    return snap;
}

- (BOOL)startPushAlbumUrl:(NSString *)albumUrlStr
                albumName:(NSString *)albumName
             targetOrigin:(NSString *)targetOrigin
               baseFolder:(NSString *)baseFolder
                    error:(NSString **)outError {
    if (!albumUrlStr || albumUrlStr.length == 0) {
        if (outError) *outError = @"Missing albumUrl";
        return NO;
    }
    NSURL *albumUrl = [NSURL URLWithString:albumUrlStr];
    if (!albumUrl) {
        if (outError) *outError = @"Invalid albumUrl";
        return NO;
    }
    NSString *trimmedTarget = targetOrigin ? [targetOrigin stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (![trimmedTarget hasPrefix:@"http://"]) {
        if (outError) *outError = @"target must start with http://";
        return NO;
    }
    NSURL *targetUrl = [NSURL URLWithString:trimmedTarget];
    NSString *targetHost = targetUrl ? targetUrl.host : nil;
    int targetPort = (targetUrl && targetUrl.port && [targetUrl.port intValue] > 0) ? [targetUrl.port intValue] : 80;
    if (!targetHost || targetHost.length == 0) {
        if (outError) *outError = @"Invalid target host";
        return NO;
    }

    NSString *safeAlbumName = (albumName && albumName.length > 0) ? albumName : @"iPadAlbum";
    NSString *cleanBase = baseFolder ? [baseFolder stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    NSString *destFolder = (cleanBase.length > 0) ? [cleanBase stringByAppendingPathComponent:safeAlbumName] : safeAlbumName;

    [self.stateLock lock];
    if (self.running) {
        [self.stateLock unlock];
        if (outError) *outError = @"An album upload is already running";
        return NO;
    }
    self.running = YES;
    self.finished = NO;
    self.cancelled = NO;
    self.albumName = safeAlbumName;
    self.total = 0;
    self.done = 0;
    self.failed = 0;
    self.currentIndex = 0;
    self.currentName = @"";
    self.currentBytesSent = 0;
    self.currentBytesTotal = 0;
    self.lastError = @"";
    [self.stateLock unlock];

    AppendLog([NSString stringWithFormat:@"Starting album push '%@' -> %@:%d (folder='%@')",
               safeAlbumName, targetHost, targetPort, destFolder]);

    dispatch_async(self.pushQueue, ^{
        [self executePushAlbumUrl:albumUrl
                        albumName:safeAlbumName
                       destFolder:destFolder
                       targetHost:targetHost
                       targetPort:targetPort];
    });
    return YES;
}

- (void)executePushAlbumUrl:(NSURL *)albumUrl
                  albumName:(NSString *)albumName
                 destFolder:(NSString *)destFolder
                 targetHost:(NSString *)targetHost
                 targetPort:(int)targetPort {
    MediaImportWorker *worker = [MediaImportWorker sharedWorker];
    __block NSMutableArray *assets = [[NSMutableArray alloc] init];
    __block NSError *enumErr = nil;
    __block BOOL groupSignaled = NO;
    dispatch_semaphore_t groupSem = dispatch_semaphore_create(0);
    void (^signalGroupOnce)(void) = ^{
        if (!groupSignaled) {
            groupSignaled = YES;
            dispatch_semaphore_signal(groupSem);
        }
    };

    [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
        (void)albumCache;
        [lib groupForURL:albumUrl resultBlock:^(ALAssetsGroup *group) {
            if (!group) {
                signalGroupOnce();
                return;
            }
            __block NSInteger seq = 0;
            [group enumerateAssetsUsingBlock:^(ALAsset *result, NSUInteger index, BOOL *stop) {
                (void)index;
                (void)stop;
                if (!result) {
                    signalGroupOnce();
                    return;
                }
                seq++;
                NSURL *aUrl = [result valueForProperty:ALAssetPropertyAssetURL];
                ALAssetRepresentation *rep = [result defaultRepresentation];
                if (!aUrl || !rep) return;
                NSString *fname = [rep filename];
                if (!fname || fname.length == 0) {
                    NSString *type = [result valueForProperty:ALAssetPropertyType];
                    NSString *ext = [type isEqualToString:ALAssetTypeVideo] ? @"MOV" : @"JPG";
                    fname = [NSString stringWithFormat:@"IMG_%04ld.%@", (long)seq, ext];
                }
                long long sz = [rep size];
                if (sz <= 0) return;
                [assets addObject:@{
                    @"assetUrl": aUrl,
                    @"fileName": fname,
                    @"size": @(sz)
                }];
            }];
        } failureBlock:^(NSError *error) {
            enumErr = error;
            signalGroupOnce();
        }];
    }];

    long groupWait = dispatch_semaphore_wait(groupSem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if (groupWait != 0 || enumErr) {
        NSString *errText = enumErr ? (enumErr.localizedDescription ?: @"Album access failed") : @"Timed out reading album";
        [self.stateLock lock];
        self.running = NO;
        self.finished = YES;
        self.lastError = errText;
        [self.stateLock unlock];
        AppendLog([NSString stringWithFormat:@"Album push '%@' failed enumerating: %@", albumName, errText]);
        return;
    }

    NSInteger totalCount = (NSInteger)assets.count;
    [self.stateLock lock];
    self.total = totalCount;
    [self.stateLock unlock];

    NSString *encFolder = PercentEncodeQueryValue(destFolder);
    NSString *hostHeader = (targetPort == 80) ? targetHost : [NSString stringWithFormat:@"%@:%d", targetHost, targetPort];
    const NSUInteger chunkCap = 262144;
    uint8_t *buf = (uint8_t *)malloc(chunkCap);
    if (!buf) {
        [self.stateLock lock];
        self.running = NO;
        self.finished = YES;
        self.lastError = @"Out of memory";
        [self.stateLock unlock];
        return;
    }

    __weak AlbumPushManager *weakSelf = self;
    BOOL (^checkCancel)(void) = ^BOOL{
        AlbumPushManager *s = weakSelf;
        return !s || [s isCancelledFlag];
    };

    for (NSInteger i = 0; i < totalCount; i++) {
        if ([self isCancelledFlag]) break;

        NSDictionary *item = assets[i];
        NSURL *aUrl = item[@"assetUrl"];
        NSString *fileName = item[@"fileName"];
        long long totalSize = [item[@"size"] longLongValue];

        [self.stateLock lock];
        self.currentIndex = i + 1;
        self.currentName = fileName;
        self.currentBytesSent = 0;
        self.currentBytesTotal = totalSize;
        [self.stateLock unlock];

        __block ALAssetRepresentation *loadedRep = nil;
        dispatch_semaphore_t assetSem = dispatch_semaphore_create(0);
        [worker performAsync:^(ALAssetsLibrary *lib, NSMutableDictionary *albumCache) {
            (void)albumCache;
            [lib assetForURL:aUrl resultBlock:^(ALAsset *asset) {
                loadedRep = asset ? [asset defaultRepresentation] : nil;
                dispatch_semaphore_signal(assetSem);
            } failureBlock:^(NSError *error) {
                (void)error;
                dispatch_semaphore_signal(assetSem);
            }];
        }];
        dispatch_semaphore_wait(assetSem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC));

        if (!loadedRep) {
            [self.stateLock lock];
            self.failed++;
            self.lastError = [NSString stringWithFormat:@"Cannot read asset %@", fileName];
            [self.stateLock unlock];
            continue;
        }

        long long exactSize = [loadedRep size];
        if (exactSize > 0) totalSize = exactSize;

        int sock = ConnectTcpHostPort(targetHost, targetPort);
        if (sock < 0) {
            [self.stateLock lock];
            self.failed++;
            self.lastError = [NSString stringWithFormat:@"Connect failed to %@", hostHeader];
            [self.stateLock unlock];
            AppendLog([NSString stringWithFormat:@"Album push connect failed for %@ -> %@", fileName, hostHeader]);
            continue;
        }

        NSString *encName = PercentEncodeQueryValue(fileName);
        NSString *reqHdr = [NSString stringWithFormat:
            @"POST /api/upload?name=%@&folder=%@&append=0&final=1 HTTP/1.1\r\n"
            @"Host: %@\r\n"
            @"Content-Type: application/octet-stream\r\n"
            @"Content-Length: %lld\r\n"
            @"Connection: close\r\n\r\n",
            encName, encFolder, hostHeader, totalSize];
        NSData *hdrData = [reqHdr dataUsingEncoding:NSUTF8StringEncoding];
        BOOL sendOk = SendAllBytes(sock, (const uint8_t *)hdrData.bytes, hdrData.length, checkCancel);

        long long offset = 0;
        while (sendOk && offset < totalSize) {
            if ([self isCancelledFlag]) {
                sendOk = NO;
                break;
            }
            long long rem = totalSize - offset;
            NSUInteger toRead = (rem > (long long)chunkCap) ? chunkCap : (NSUInteger)rem;
            NSError *readErr = nil;
            NSUInteger got = [loadedRep getBytes:buf fromOffset:offset length:toRead error:&readErr];
            if (got == 0) {
                AppendLog([NSString stringWithFormat:@"ALAssetRepresentation getBytes returned 0 for %@ at %lld: %@",
                           fileName, offset, readErr.localizedDescription ?: @"eof"]);
                sendOk = NO;
                break;
            }
            if (!SendAllBytes(sock, buf, got, checkCancel)) {
                sendOk = NO;
                break;
            }
            offset += (long long)got;
            [self.stateLock lock];
            self.currentBytesSent = offset;
            [self.stateLock unlock];
        }

        BOOL itemOk = NO;
        if (sendOk) {
            char respBuf[512];
            memset(respBuf, 0, sizeof(respBuf));
            ssize_t r = recv(sock, respBuf, sizeof(respBuf) - 1, 0);
            if (r > 0) {
                NSString *respStr = [[NSString alloc] initWithBytes:respBuf length:(NSUInteger)r encoding:NSISOLatin1StringEncoding] ?: @"";
                if ([respStr hasPrefix:@"HTTP/1.1 2"] || [respStr hasPrefix:@"HTTP/1.0 2"]) {
                    itemOk = YES;
                } else {
                    NSRange nl = [respStr rangeOfString:@"\r\n"];
                    NSString *firstLine = (nl.location != NSNotFound) ? [respStr substringToIndex:nl.location] : respStr;
                    [self.stateLock lock];
                    self.lastError = firstLine;
                    [self.stateLock unlock];
                }
            } else {
                [self.stateLock lock];
                self.lastError = @"No HTTP response";
                [self.stateLock unlock];
            }
        } else if (![self isCancelledFlag]) {
            [self.stateLock lock];
            self.lastError = [NSString stringWithFormat:@"Upload failed: %@", fileName];
            [self.stateLock unlock];
        }

        close(sock);

        if ([self isCancelledFlag]) break;
        [self.stateLock lock];
        if (itemOk) {
            self.done++;
        } else {
            self.failed++;
        }
        [self.stateLock unlock];
    }

    free(buf);

    [self.stateLock lock];
    self.running = NO;
    self.finished = YES;
    NSInteger finalDone = self.done;
    NSInteger finalFailed = self.failed;
    BOOL wasCancelled = self.cancelled;
    [self.stateLock unlock];

    AppendLog([NSString stringWithFormat:@"Album push '%@' finished (done=%ld, failed=%ld, total=%ld, cancelled=%@)",
               albumName, (long)finalDone, (long)finalFailed, (long)totalCount, wasCancelled ? @"YES" : @"NO"]);

    if (!wasCancelled && totalCount > 0) {
        NSString *nTitle = @"照片";
        NSString *nBody = (finalFailed > 0)
            ? [NSString stringWithFormat:@"「%@」：成功 %ld 个，失败 %ld 个（共 %ld 个）", albumName, (long)finalDone, (long)finalFailed, (long)totalCount]
            : [NSString stringWithFormat:@"%@相簿已上传", albumName];
        TriggerSystemUploadNotification(@"photos", nTitle, nBody, albumName, @"");
    }
}

@end

#pragma mark - HTTP Connection & Server

@class TransferDaemon;

@interface HTTPConnection : NSObject
@property (nonatomic, weak) TransferDaemon *daemon;
@property (nonatomic, assign) int clientFD;
@property (nonatomic, copy) NSString *remoteAddress;
@property (nonatomic, strong) dispatch_source_t readSource;
@property (nonatomic, strong) dispatch_source_t writeSource;
@property (nonatomic, strong) dispatch_source_t idleTimer;
@property (nonatomic, assign) int activeSources;
@property (nonatomic, strong) NSMutableData *rxBuffer;
@property (nonatomic, assign) BOOL headersParsed;
@property (nonatomic, assign) NSUInteger headerEndOffset;
@property (nonatomic, assign) NSUInteger consumedBytes;
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *rawUrl;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *query;
@property (nonatomic, strong) NSDictionary *headers;
@property (nonatomic, assign) long long contentLength;
@property (nonatomic, assign) BOOL isStreamingUpload;
@property (nonatomic, assign) int uploadFD;
@property (nonatomic, copy) NSString *uploadTempPath;
@property (nonatomic, assign) long long uploadReceived;
@property (nonatomic, assign) BOOL requestHandled;
@property (nonatomic, assign) BOOL keepAlive;
@property (nonatomic, assign) NSUInteger requestCount;

@property (nonatomic, strong) NSData *txHeaderData;
@property (nonatomic, assign) NSUInteger txHeaderOffset;
@property (nonatomic, strong) NSData *txBodyData;
@property (nonatomic, assign) NSUInteger txBodyOffset;
@property (nonatomic, assign) int fileFD;
@property (nonatomic, assign) off_t fileRemaining;
@property (nonatomic, strong) NSMutableData *fileChunkData;
@property (nonatomic, assign) size_t fileChunkOffset;
@property (nonatomic, assign) size_t fileChunkLen;
@property (nonatomic, assign) BOOL closed;
- (void)cancelIdleTimer;
- (void)resetForNextRequest;
- (void)closeConnection;
@end

@interface TransferDaemon : NSObject
@property (nonatomic, assign) dispatch_queue_t queue;
@property (nonatomic, assign) int notifyToken;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL isUserToggle;
@property (nonatomic, strong) JSContext *context;
@property (nonatomic, strong) NSMutableDictionary *timers;
@property (nonatomic, assign) uint64_t nextTimerId;

@property (nonatomic, assign) int listenFD;
@property (nonatomic, assign) int boundPort;
@property (nonatomic, strong) dispatch_source_t listenSource;
@property (nonatomic, strong) JSValue *httpHandler;
@property (nonatomic, strong) NSMutableSet *activeConnections;

- (instancetype)initWithQueue:(dispatch_queue_t)queue;
- (void)startWithUserToggle:(BOOL)isUserToggle;
- (void)stop;
- (void)stopHttpServer;
- (void)armReadForConnection:(HTTPConnection *)conn withIdleTimeout:(BOOL)withTimeout;
- (void)recycleKeepAliveConnection:(HTTPConnection *)conn;
- (BOOL)processBufferedRequest:(HTTPConnection *)conn;
@end

@implementation HTTPConnection

- (instancetype)init {
    self = [super init];
    if (self) {
        _clientFD = -1;
        _fileFD = -1;
        _uploadFD = -1;
        _rxBuffer = [[NSMutableData alloc] init];
    }
    return self;
}

- (void)dealloc {
    if (_uploadFD >= 0) {
        close(_uploadFD);
        _uploadFD = -1;
    }
    if (_uploadTempPath && _uploadTempPath.length > 0) {
        unlink([_uploadTempPath UTF8String]);
        _uploadTempPath = nil;
    }
    if (_fileFD >= 0) {
        close(_fileFD);
        _fileFD = -1;
    }
    if (_clientFD >= 0) {
        close(_clientFD);
        _clientFD = -1;
    }
}

- (void)cancelIdleTimer {
    if (self.idleTimer) {
        dispatch_source_cancel(self.idleTimer);
        self.idleTimer = nil;
    }
}

- (void)resetForNextRequest {
    if (self.uploadFD >= 0) {
        close(self.uploadFD);
        self.uploadFD = -1;
    }
    if (self.uploadTempPath && self.uploadTempPath.length > 0) {
        unlink([self.uploadTempPath UTF8String]);
        self.uploadTempPath = nil;
    }
    if (self.fileFD >= 0) {
        close(self.fileFD);
        self.fileFD = -1;
    }
    if (self.consumedBytes > 0) {
        if (self.consumedBytes >= self.rxBuffer.length) {
            [self.rxBuffer setLength:0];
        } else {
            [self.rxBuffer replaceBytesInRange:NSMakeRange(0, self.consumedBytes) withBytes:NULL length:0];
        }
    }
    self.consumedBytes = 0;
    self.headersParsed = NO;
    self.headerEndOffset = 0;
    self.method = nil;
    self.rawUrl = nil;
    self.path = nil;
    self.query = nil;
    self.headers = nil;
    self.contentLength = 0;
    self.isStreamingUpload = NO;
    self.uploadReceived = 0;
    self.requestHandled = NO;
    self.keepAlive = NO;

    self.txHeaderData = nil;
    self.txHeaderOffset = 0;
    self.txBodyData = nil;
    self.txBodyOffset = 0;
    self.fileRemaining = 0;
    self.fileChunkOffset = 0;
    self.fileChunkLen = 0;
}

- (void)closeConnection {
    if (self.closed) return;
    self.closed = YES;

    [self cancelIdleTimer];

    if (self.uploadFD >= 0) {
        close(self.uploadFD);
        self.uploadFD = -1;
    }
    if (self.uploadTempPath && self.uploadTempPath.length > 0) {
        unlink([self.uploadTempPath UTF8String]);
        self.uploadTempPath = nil;
    }
    if (self.fileFD >= 0) {
        close(self.fileFD);
        self.fileFD = -1;
    }
    if (self.readSource) {
        dispatch_source_cancel(self.readSource);
        self.readSource = nil;
    }
    if (self.writeSource) {
        dispatch_source_cancel(self.writeSource);
        self.writeSource = nil;
    }
    if (self.activeSources <= 0 && self.clientFD >= 0) {
        close(self.clientFD);
        self.clientFD = -1;
    }
    [self.daemon.activeConnections removeObject:self];
}

@end

static NSString *ReasonPhraseForStatus(int status) {
    switch (status) {
        case 200: return @"OK";
        case 201: return @"Created";
        case 204: return @"No Content";
        case 206: return @"Partial Content";
        case 301: return @"Moved Permanently";
        case 302: return @"Found";
        case 303: return @"See Other";
        case 304: return @"Not Modified";
        case 400: return @"Bad Request";
        case 401: return @"Unauthorized";
        case 403: return @"Forbidden";
        case 404: return @"Not Found";
        case 405: return @"Method Not Allowed";
        case 413: return @"Payload Too Large";
        case 416: return @"Range Not Satisfiable";
        case 429: return @"Too Many Requests";
        case 500: return @"Internal Server Error";
        default: return (status >= 400) ? @"Error" : @"OK";
    }
}

static BOOL ParseByteRange(NSString *rangeHeader, off_t totalSize, off_t *outStart, off_t *outEnd, BOOL *outUnsatisfiable) {
    *outUnsatisfiable = NO;
    if (!rangeHeader || rangeHeader.length == 0) return NO;
    NSString *trimmed = [rangeHeader stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([[trimmed lowercaseString] hasPrefix:@"bytes="] == NO) return NO;

    NSString *spec = [[trimmed substringFromIndex:6] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([spec rangeOfString:@","].location != NSNotFound) return NO;

    NSRange dash = [spec rangeOfString:@"-"];
    if (dash.location == NSNotFound) return NO;

    if (totalSize <= 0) {
        *outUnsatisfiable = YES;
        return YES;
    }

    NSString *left = [[spec substringToIndex:dash.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSString *right = [[spec substringFromIndex:dash.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];

    if (left.length == 0 && right.length == 0) return NO;

    if (left.length == 0) {
        char *endPtr = NULL;
        long long suffix = strtoll([right UTF8String], &endPtr, 10);
        if (!endPtr || *endPtr != '\0' || suffix <= 0) {
            *outUnsatisfiable = YES;
            return YES;
        }
        off_t start = (suffix >= totalSize) ? 0 : (totalSize - (off_t)suffix);
        *outStart = start;
        *outEnd = totalSize - 1;
        return YES;
    }

    char *startEndPtr = NULL;
    long long startVal = strtoll([left UTF8String], &startEndPtr, 10);
    if (!startEndPtr || *startEndPtr != '\0' || startVal < 0) {
        *outUnsatisfiable = YES;
        return YES;
    }
    if ((off_t)startVal >= totalSize) {
        *outUnsatisfiable = YES;
        return YES;
    }

    off_t endVal = totalSize - 1;
    if (right.length > 0) {
        char *endPtr = NULL;
        long long parsedEnd = strtoll([right UTF8String], &endPtr, 10);
        if (!endPtr || *endPtr != '\0' || parsedEnd < startVal) {
            *outUnsatisfiable = YES;
            return YES;
        }
        if ((off_t)parsedEnd < endVal) {
            endVal = (off_t)parsedEnd;
        }
    }

    *outStart = (off_t)startVal;
    *outEnd = endVal;
    return YES;
}

@implementation TransferDaemon

- (instancetype)initWithQueue:(dispatch_queue_t)queue {
    self = [super init];
    if (self) {
        _queue = queue;
        _timers = [[NSMutableDictionary alloc] init];
        _nextTimerId = 1;
        _listenFD = -1;
        _activeConnections = [[NSMutableSet alloc] init];
    }
    return self;
}

- (void)cancelAllTimers {
    for (NSDictionary *entry in [self.timers allValues]) {
        dispatch_source_t src = entry[@"source"];
        if (src) {
            dispatch_source_cancel(src);
        }
    }
    [self.timers removeAllObjects];
}

- (void)stopHttpServer {
    if (self.listenSource) {
        dispatch_source_cancel(self.listenSource);
        self.listenSource = nil;
    } else if (self.listenFD >= 0) {
        close(self.listenFD);
        self.listenFD = -1;
    }

    NSArray *conns = [self.activeConnections allObjects];
    for (HTTPConnection *conn in conns) {
        [conn closeConnection];
    }
    [self.activeConnections removeAllObjects];
    self.httpHandler = nil;
    self.boundPort = 0;
}

- (void)armReadForConnection:(HTTPConnection *)conn withIdleTimeout:(BOOL)withTimeout {
    if (!conn || conn.closed || conn.clientFD < 0) return;

    [conn cancelIdleTimer];

    int fd = conn.clientFD;
    dispatch_source_t rsrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.queue);
    if (!rsrc) {
        [conn closeConnection];
        return;
    }

    conn.readSource = rsrc;
    conn.activeSources++;

    __weak TransferDaemon *weakSelf = self;
    __weak HTTPConnection *weakConn = conn;
    dispatch_source_set_cancel_handler(rsrc, ^{
        HTTPConnection *c = weakConn;
        if (!c) return;
        c.activeSources--;
        if (c.activeSources <= 0 && c.clientFD >= 0) {
            close(c.clientFD);
            c.clientFD = -1;
        }
    });
    dispatch_source_set_event_handler(rsrc, ^{
        HTTPConnection *c = weakConn;
        if (c) [weakSelf handleReadableConnection:c];
    });
    dispatch_resume(rsrc);

    if (withTimeout) {
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
        if (timer) {
            conn.idleTimer = timer;
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                                      DISPATCH_TIME_FOREVER,
                                      (uint64_t)(250 * NSEC_PER_MSEC));
            dispatch_source_set_event_handler(timer, ^{
                HTTPConnection *c = weakConn;
                if (c && !c.closed) {
                    [c closeConnection];
                }
            });
            dispatch_resume(timer);
        }
    }
}

- (void)recycleKeepAliveConnection:(HTTPConnection *)conn {
    if (!conn || conn.closed || conn.clientFD < 0 || !self.running) {
        [conn closeConnection];
        return;
    }

    [conn resetForNextRequest];

    // Arm the new readSource BEFORE cancelling writeSource so activeSources never drops to 0.
    [self armReadForConnection:conn withIdleTimeout:YES];
    if (conn.writeSource) {
        dispatch_source_cancel(conn.writeSource);
        conn.writeSource = nil;
    }

    if (conn.rxBuffer.length > 0 && !conn.closed) {
        __weak TransferDaemon *weakSelf = self;
        __weak HTTPConnection *weakConn = conn;
        dispatch_async(self.queue, ^{
            HTTPConnection *c = weakConn;
            if (c && !c.closed && !c.requestHandled) {
                [weakSelf processBufferedRequest:c];
            }
        });
    }
}

- (void)beginWriteForConnection:(HTTPConnection *)conn {
    if (conn.closed || conn.clientFD < 0) {
        [conn closeConnection];
        return;
    }

    [conn cancelIdleTimer];

    int fd = conn.clientFD;
    dispatch_source_t wsrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)fd, 0, self.queue);
    if (!wsrc) {
        [conn closeConnection];
        return;
    }

    conn.writeSource = wsrc;
    conn.activeSources++;
    if (conn.readSource) {
        dispatch_source_cancel(conn.readSource);
        conn.readSource = nil;
    }

    __weak TransferDaemon *weakSelf = self;
    __weak HTTPConnection *weakConn = conn;
    dispatch_source_set_cancel_handler(wsrc, ^{
        HTTPConnection *c = weakConn;
        if (!c) return;
        c.activeSources--;
        if (c.activeSources <= 0 && c.clientFD >= 0) {
            close(c.clientFD);
            c.clientFD = -1;
        }
    });

    dispatch_source_set_event_handler(wsrc, ^{
        HTTPConnection *c = weakConn;
        if (!c || c.closed || c.clientFD < 0) return;

        for (int spin = 0; spin < 16; spin++) {
            if (c.txHeaderOffset < c.txHeaderData.length) {
                const uint8_t *bytes = (const uint8_t *)c.txHeaderData.bytes + c.txHeaderOffset;
                size_t rem = c.txHeaderData.length - c.txHeaderOffset;
                ssize_t n = write(c.clientFD, bytes, rem);
                if (n > 0) {
                    c.txHeaderOffset += (NSUInteger)n;
                    continue;
                }
                if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
                [c closeConnection];
                return;
            }

            if (c.txBodyData && c.txBodyOffset < c.txBodyData.length) {
                const uint8_t *bytes = (const uint8_t *)c.txBodyData.bytes + c.txBodyOffset;
                size_t rem = c.txBodyData.length - c.txBodyOffset;
                ssize_t n = write(c.clientFD, bytes, rem);
                if (n > 0) {
                    c.txBodyOffset += (NSUInteger)n;
                    continue;
                }
                if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
                [c closeConnection];
                return;
            }

            if (c.fileFD >= 0) {
                if (c.fileChunkOffset >= c.fileChunkLen && c.fileRemaining > 0) {
                    if (!c.fileChunkData) {
                        c.fileChunkData = [NSMutableData dataWithLength:65536];
                    }
                    size_t toRead = (c.fileRemaining > 65536) ? 65536 : (size_t)c.fileRemaining;
                    ssize_t r = read(c.fileFD, c.fileChunkData.mutableBytes, toRead);
                    if (r <= 0) {
                        [c closeConnection];
                        return;
                    }
                    c.fileChunkOffset = 0;
                    c.fileChunkLen = (size_t)r;
                    c.fileRemaining -= r;
                }
                if (c.fileChunkOffset < c.fileChunkLen) {
                    const uint8_t *bytes = (const uint8_t *)c.fileChunkData.bytes + c.fileChunkOffset;
                    size_t rem = c.fileChunkLen - c.fileChunkOffset;
                    ssize_t n = write(c.clientFD, bytes, rem);
                    if (n > 0) {
                        c.fileChunkOffset += (size_t)n;
                        continue;
                    }
                    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
                    [c closeConnection];
                    return;
                }
            }

            TransferDaemon *strongSelf = weakSelf;
            if (strongSelf && strongSelf.running && c.keepAlive && c.requestCount < 100 && !c.closed) {
                [strongSelf recycleKeepAliveConnection:c];
            } else {
                [c closeConnection];
            }
            return;
        }
    });

    dispatch_resume(wsrc);
}

- (NSString *)connectionHeaderBlockForConnection:(HTTPConnection *)conn {
    if (conn.keepAlive && self.running && conn.requestCount < 100) {
        return @"Connection: keep-alive\r\nKeep-Alive: timeout=15, max=100\r\n";
    }
    conn.keepAlive = NO;
    return @"Connection: close\r\n";
}

- (void)sendSimpleResponse:(HTTPConnection *)conn status:(int)status body:(NSString *)text extraHeaders:(NSDictionary *)extra {
    if (status == 400 || status == 413 || status >= 500) {
        conn.keepAlive = NO;
    }
    NSData *bodyData = text ? [text dataUsingEncoding:NSUTF8StringEncoding] : [NSData data];
    NSMutableString *hdr = [NSMutableString stringWithFormat:
        @"HTTP/1.1 %d %@\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %lu\r\n%@",
        status, ReasonPhraseForStatus(status), (unsigned long)bodyData.length, [self connectionHeaderBlockForConnection:conn]];
    for (NSString *k in extra) {
        [hdr appendFormat:@"%@: %@\r\n", k, extra[k]];
    }
    [hdr appendString:@"\r\n"];
    conn.txHeaderData = [hdr dataUsingEncoding:NSUTF8StringEncoding];
    conn.txHeaderOffset = 0;
    conn.txBodyData = [conn.method isEqualToString:@"HEAD"] ? nil : bodyData;
    conn.txBodyOffset = 0;
    [self beginWriteForConnection:conn];
}

- (void)sendJsonResponse:(HTTPConnection *)conn status:(int)status object:(id)obj cors:(BOOL)cors {
    if (status == 400 || status == 413 || status >= 500) {
        conn.keepAlive = NO;
    }
    NSData *bodyData = nil;
    if (obj) {
        bodyData = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    }
    if (!bodyData) {
        bodyData = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    }
    NSMutableString *hdr = [NSMutableString stringWithFormat:
        @"HTTP/1.1 %d %@\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nContent-Length: %lu\r\n%@",
        status, ReasonPhraseForStatus(status), (unsigned long)bodyData.length, [self connectionHeaderBlockForConnection:conn]];
    if (cors) {
        [hdr appendString:@"Access-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type\r\n"];
    }
    [hdr appendString:@"\r\n"];
    conn.txHeaderData = [hdr dataUsingEncoding:NSUTF8StringEncoding];
    conn.txHeaderOffset = 0;
    conn.txBodyData = [conn.method isEqualToString:@"HEAD"] ? nil : bodyData;
    conn.txBodyOffset = 0;
    [self beginWriteForConnection:conn];
}

- (void)dispatchHTTPRequest:(HTTPConnection *)conn {
    if (conn.closed) return;
    if (!self.running || !self.httpHandler || self.httpHandler.isUndefined || self.httpHandler.isNull) {
        [self sendSimpleResponse:conn status:503 body:@"Service Unavailable" extraHeaders:nil];
        return;
    }

    if ([conn.path isEqualToString:@"/api/owner"]) {
        [self sendSimpleResponse:conn status:204 body:@"" extraHeaders:nil];
        return;
    }

    if ([conn.path isEqualToString:@"/api/import-status"]) {
        [self sendJsonResponse:conn status:200 object:MediaImportStatusSnapshot() cors:NO];
        return;
    }

    if ([conn.path isEqualToString:@"/api/local-albums"] ||
        [conn.path isEqualToString:@"/api/push-album"] ||
        [conn.path isEqualToString:@"/api/push-status"] ||
        [conn.path isEqualToString:@"/api/push-cancel"]) {
        if (conn.remoteAddress && ![conn.remoteAddress isEqualToString:@"127.0.0.1"]) {
            [self sendJsonResponse:conn status:403 object:@{@"ok": @NO, @"error": @"Loopback only"} cors:NO];
            return;
        }
        if ([conn.method isEqualToString:@"OPTIONS"]) {
            [self sendSimpleResponse:conn
                              status:204
                                body:@""
                        extraHeaders:@{
                            @"Access-Control-Allow-Origin": @"*",
                            @"Access-Control-Allow-Methods": @"GET, POST, OPTIONS",
                            @"Access-Control-Allow-Headers": @"Content-Type",
                            @"Cache-Control": @"no-store"
                        }];
            return;
        }
        if ([conn.path isEqualToString:@"/api/local-albums"]) {
            if (![conn.method isEqualToString:@"GET"]) {
                [self sendJsonResponse:conn status:405 object:@{@"ok": @NO, @"error": @"Method Not Allowed"} cors:YES];
                return;
            }
            NSError *albumErr = nil;
            NSArray *albums = ListLocalPhotosAlbumsSync(&albumErr);
            if (!albums) {
                [self sendJsonResponse:conn
                                status:500
                                object:@{@"ok": @NO, @"error": albumErr.localizedDescription ?: @"Failed to list albums"}
                                  cors:YES];
                return;
            }
            [self sendJsonResponse:conn status:200 object:@{@"ok": @YES, @"albums": albums} cors:YES];
            return;
        }
        if ([conn.path isEqualToString:@"/api/push-album"]) {
            if (![conn.method isEqualToString:@"POST"]) {
                [self sendJsonResponse:conn status:405 object:@{@"ok": @NO, @"error": @"Method Not Allowed"} cors:YES];
                return;
            }
            NSString *albumUrl = ParseQueryParam(conn.query, @"albumUrl");
            NSString *albumName = ParseQueryParam(conn.query, @"albumName");
            NSString *target = ParseQueryParam(conn.query, @"target");
            NSString *baseFolder = ParseQueryParam(conn.query, @"baseFolder");
            if (albumUrl.length == 0 && conn.contentLength > 0) {
                NSUInteger bStart = conn.headerEndOffset + 4;
                if (conn.rxBuffer.length >= bStart + (NSUInteger)conn.contentLength) {
                    NSData *bData = [conn.rxBuffer subdataWithRange:NSMakeRange(bStart, (NSUInteger)conn.contentLength)];
                    NSString *bText = [[NSString alloc] initWithData:bData encoding:NSUTF8StringEncoding] ?: @"";
                    if (bText.length > 0) {
                        if (albumUrl.length == 0) albumUrl = ParseQueryParam(bText, @"albumUrl");
                        if (albumName.length == 0) albumName = ParseQueryParam(bText, @"albumName");
                        if (target.length == 0) target = ParseQueryParam(bText, @"target");
                        if (baseFolder.length == 0) baseFolder = ParseQueryParam(bText, @"baseFolder");
                    }
                }
            }
            NSString *errMsg = nil;
            BOOL started = [[AlbumPushManager sharedManager] startPushAlbumUrl:albumUrl
                                                                     albumName:albumName
                                                                  targetOrigin:target
                                                                    baseFolder:baseFolder
                                                                         error:&errMsg];
            if (!started) {
                int code = (errMsg && [errMsg rangeOfString:@"already running"].location != NSNotFound) ? 409 : 400;
                [self sendJsonResponse:conn status:code object:@{@"ok": @NO, @"error": errMsg ?: @"Invalid request"} cors:YES];
                return;
            }
            [self sendJsonResponse:conn status:200 object:@{@"ok": @YES, @"started": @YES} cors:YES];
            return;
        }
        if ([conn.path isEqualToString:@"/api/push-status"]) {
            if (![conn.method isEqualToString:@"GET"]) {
                [self sendJsonResponse:conn status:405 object:@{@"ok": @NO, @"error": @"Method Not Allowed"} cors:YES];
                return;
            }
            [self sendJsonResponse:conn status:200 object:[[AlbumPushManager sharedManager] statusSnapshot] cors:YES];
            return;
        }
        if ([conn.path isEqualToString:@"/api/push-cancel"]) {
            if (![conn.method isEqualToString:@"POST"]) {
                [self sendJsonResponse:conn status:405 object:@{@"ok": @NO, @"error": @"Method Not Allowed"} cors:YES];
                return;
            }
            [[AlbumPushManager sharedManager] cancelPush];
            [self sendJsonResponse:conn status:200 object:@{@"ok": @YES} cors:YES];
            return;
        }
    }

    if ([conn.path hasPrefix:@"/__video_import/"]) {
        if (!([conn.method isEqualToString:@"GET"] || [conn.method isEqualToString:@"HEAD"])) {
            [self sendSimpleResponse:conn status:405 body:@"Method Not Allowed" extraHeaders:nil];
            return;
        }
        if (conn.remoteAddress && ![conn.remoteAddress isEqualToString:@"127.0.0.1"]) {
            [self sendSimpleResponse:conn status:403 body:@"Forbidden" extraHeaders:nil];
            return;
        }
        NSString *token = [conn.path substringFromIndex:[@"/__video_import/" length]];
        if (!IsSafeVideoToken(token)) {
            [self sendSimpleResponse:conn status:400 body:@"Invalid token" extraHeaders:nil];
            return;
        }
        NSString *queuedPath = [VideoQueueDir() stringByAppendingPathComponent:token];
        struct stat vst;
        int vfd = open([queuedPath UTF8String], O_RDONLY);
        if (vfd < 0 || fstat(vfd, &vst) != 0 || !S_ISREG(vst.st_mode)) {
            if (vfd >= 0) close(vfd);
            AppendLog([NSString stringWithFormat:@"video_import %@ %@ range=%@ -> 404 (not found)",
                       conn.method, token, conn.headers[@"range"] ?: @"-"]);
            [self sendSimpleResponse:conn status:404 body:@"Video Not Found" extraHeaders:nil];
            return;
        }

        off_t vTotal = vst.st_size;
        off_t vStart = 0;
        off_t vEnd = (vTotal > 0) ? (vTotal - 1) : -1;
        BOOL vUnsat = NO;
        BOOL vHasRange = ParseByteRange(conn.headers[@"range"], vTotal, &vStart, &vEnd, &vUnsat);
        if (vHasRange && vUnsat) {
            close(vfd);
            AppendLog([NSString stringWithFormat:@"video_import %@ %@ range=%@ -> 416 (0/%lld bytes)",
                       conn.method, token, conn.headers[@"range"] ?: @"-", (long long)vTotal]);
            [self sendSimpleResponse:conn
                              status:416
                                body:@"Range Not Satisfiable"
                        extraHeaders:@{@"Content-Range": [NSString stringWithFormat:@"bytes */%lld", (long long)vTotal]}];
            return;
        }
        int vStatus = vHasRange ? 206 : 200;
        off_t vLen = (vTotal > 0) ? (vEnd - vStart + 1) : 0;
        if (vStart > 0 && lseek(vfd, vStart, SEEK_SET) < 0) {
            close(vfd);
            [self sendSimpleResponse:conn status:500 body:@"Seek failed" extraHeaders:nil];
            return;
        }

        NSString *vMime = MimeTypeForVideoExtension([token pathExtension]);
        NSString *vEtag = [NSString stringWithFormat:@"\"%@-%lld-%ld\"", token, (long long)vTotal, (long)vst.st_mtime];
        struct tm gm;
        gmtime_r(&vst.st_mtime, &gm);
        char lmBuf[64];
        strftime(lmBuf, sizeof(lmBuf), "%a, %d %b %Y %H:%M:%S GMT", &gm);

        NSMutableString *vhdr = [NSMutableString stringWithFormat:
            @"HTTP/1.1 %d %@\r\nContent-Type: %@\r\nAccept-Ranges: bytes\r\nETag: %@\r\nLast-Modified: %s\r\nContent-Length: %lld\r\n%@",
            vStatus, ReasonPhraseForStatus(vStatus), vMime, vEtag, lmBuf, (long long)vLen, [self connectionHeaderBlockForConnection:conn]];
        if (vHasRange) {
            [vhdr appendFormat:@"Content-Range: bytes %lld-%lld/%lld\r\n",
             (long long)vStart, (long long)vEnd, (long long)vTotal];
        }
        [vhdr appendString:@"\r\n"];
        AppendLog([NSString stringWithFormat:@"video_import %@ %@ range=%@ -> %d (%lld/%lld bytes)",
                   conn.method, token, conn.headers[@"range"] ?: @"-", vStatus, (long long)vLen, (long long)vTotal]);

        conn.txHeaderData = [vhdr dataUsingEncoding:NSUTF8StringEncoding];
        conn.txHeaderOffset = 0;
        if ([conn.method isEqualToString:@"HEAD"] || vLen == 0) {
            close(vfd);
            conn.fileFD = -1;
            conn.fileRemaining = 0;
        } else {
            conn.fileFD = vfd;
            conn.fileRemaining = vLen;
        }
        [self beginWriteForConnection:conn];
        return;
    }

    NSDictionary *reqDict = nil;
    if (conn.isStreamingUpload) {
        reqDict = @{
            @"method": conn.method ?: @"POST",
            @"url": conn.rawUrl ?: @"/api/upload",
            @"path": conn.path ?: @"/api/upload",
            @"query": conn.query ?: @"",
            @"headers": conn.headers ?: @{},
            @"bodyText": @"",
            @"bodyBase64": @"",
            @"bodyFilePath": conn.uploadTempPath ?: @"",
            @"remoteAddress": conn.remoteAddress ?: @""
        };
    } else {
        NSUInteger bodyStart = conn.headerEndOffset + 4;
        NSData *bodyData = nil;
        if (conn.contentLength > 0 && conn.rxBuffer.length >= bodyStart + (NSUInteger)conn.contentLength) {
            bodyData = [conn.rxBuffer subdataWithRange:NSMakeRange(bodyStart, (NSUInteger)conn.contentLength)];
        } else {
            bodyData = [NSData data];
        }

        NSString *bodyText = @"";
        if (bodyData.length > 0) {
            bodyText = [[NSString alloc] initWithData:bodyData encoding:NSUTF8StringEncoding] ?: @"";
        }
        NSString *bodyBase64 = (bodyData.length > 0) ? [bodyData base64EncodedStringWithOptions:0] : @"";

        reqDict = @{
            @"method": conn.method ?: @"GET",
            @"url": conn.rawUrl ?: @"/",
            @"path": conn.path ?: @"/",
            @"query": conn.query ?: @"",
            @"headers": conn.headers ?: @{},
            @"bodyText": bodyText,
            @"bodyBase64": bodyBase64,
            @"remoteAddress": conn.remoteAddress ?: @""
        };
    }

    JSValue *respVal = [self.httpHandler callWithArguments:@[reqDict]];
    if (conn.isStreamingUpload && conn.uploadTempPath && conn.uploadTempPath.length > 0) {
        const char *tmpC = [conn.uploadTempPath UTF8String];
        if (tmpC) unlink(tmpC);
        conn.uploadTempPath = nil;
    }
    if (!respVal || respVal.isUndefined || respVal.isNull || !respVal.isObject) {
        [self sendSimpleResponse:conn status:500 body:@"Invalid handler response" extraHeaders:nil];
        return;
    }

    JSValue *statusVal = respVal[@"status"];
    int status = (statusVal && !statusVal.isUndefined && !statusVal.isNull) ? [statusVal toInt32] : 200;
    if (status <= 0) status = 200;

    NSMutableArray *headerOrder = [[NSMutableArray alloc] init];
    NSMutableDictionary *headerMap = [[NSMutableDictionary alloc] init];

    JSValue *headersVal = respVal[@"headers"];
    if (headersVal && !headersVal.isUndefined && !headersVal.isNull && headersVal.isObject) {
        NSDictionary *rawHeaders = [headersVal toDictionary];
        for (id keyObj in rawHeaders) {
            NSString *k = [keyObj description];
            NSString *lk = [k lowercaseString];
            NSString *v = [rawHeaders[keyObj] description];
            if ([lk isEqualToString:@"connection"] || [lk isEqualToString:@"transfer-encoding"]) {
                continue;
            }
            if (!headerMap[lk]) {
                [headerOrder addObject:lk];
            }
            headerMap[lk] = @{@"name": k, @"value": v};
        }
    }

    void (^setHeaderIfMissing)(NSString *, NSString *) = ^(NSString *name, NSString *value) {
        NSString *lk = [name lowercaseString];
        if (!headerMap[lk]) {
            [headerOrder addObject:lk];
            headerMap[lk] = @{@"name": name, @"value": value};
        }
    };
    void (^setHeaderForce)(NSString *, NSString *) = ^(NSString *name, NSString *value) {
        NSString *lk = [name lowercaseString];
        if (!headerMap[lk]) {
            [headerOrder addObject:lk];
        }
        headerMap[lk] = @{@"name": name, @"value": value};
    };

    JSValue *filePathVal = respVal[@"filePath"];
    NSString *filePath = (filePathVal && !filePathVal.isUndefined && !filePathVal.isNull) ? [filePathVal toString] : nil;

    if (filePath && filePath.length > 0) {
        struct stat st;
        int ffd = open([filePath UTF8String], O_RDONLY);
        if (ffd < 0 || fstat(ffd, &st) != 0 || !S_ISREG(st.st_mode)) {
            if (ffd >= 0) close(ffd);
            [self sendSimpleResponse:conn status:404 body:@"File Not Found" extraHeaders:nil];
            return;
        }

        off_t totalSize = st.st_size;
        off_t startOffset = 0;
        off_t endOffset = (totalSize > 0) ? (totalSize - 1) : -1;
        BOOL unsatisfiable = NO;
        BOOL hasRange = ParseByteRange(conn.headers[@"range"], totalSize, &startOffset, &endOffset, &unsatisfiable);

        if (hasRange && unsatisfiable) {
            close(ffd);
            [self sendSimpleResponse:conn
                              status:416
                                body:@"Range Not Satisfiable"
                        extraHeaders:@{@"Content-Range": [NSString stringWithFormat:@"bytes */%lld", (long long)totalSize]}];
            return;
        }

        if (hasRange) {
            status = 206;
            setHeaderForce(@"Content-Range", [NSString stringWithFormat:@"bytes %lld-%lld/%lld",
                                              (long long)startOffset, (long long)endOffset, (long long)totalSize]);
        }

        off_t contentLength = (totalSize > 0) ? (endOffset - startOffset + 1) : 0;
        if (startOffset > 0) {
            if (lseek(ffd, startOffset, SEEK_SET) < 0) {
                close(ffd);
                [self sendSimpleResponse:conn status:500 body:@"Seek failed" extraHeaders:nil];
                return;
            }
        }

        setHeaderIfMissing(@"Content-Type", @"application/octet-stream");
        setHeaderIfMissing(@"Accept-Ranges", @"bytes");
        setHeaderForce(@"Content-Length", [NSString stringWithFormat:@"%lld", (long long)contentLength]);
        if (conn.keepAlive && self.running && conn.requestCount < 100 && status < 500) {
            setHeaderForce(@"Connection", @"keep-alive");
            setHeaderForce(@"Keep-Alive", @"timeout=15, max=100");
        } else {
            conn.keepAlive = NO;
            setHeaderForce(@"Connection", @"close");
        }

        NSMutableString *hdr = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\n", status, ReasonPhraseForStatus(status)];
        for (NSString *lk in headerOrder) {
            NSDictionary *pair = headerMap[lk];
            [hdr appendFormat:@"%@: %@\r\n", pair[@"name"], pair[@"value"]];
        }
        [hdr appendString:@"\r\n"];
        conn.txHeaderData = [hdr dataUsingEncoding:NSUTF8StringEncoding];
        conn.txHeaderOffset = 0;

        if ([conn.method isEqualToString:@"HEAD"] || contentLength == 0) {
            close(ffd);
            conn.fileFD = -1;
            conn.fileRemaining = 0;
        } else {
            conn.fileFD = ffd;
            conn.fileRemaining = contentLength;
        }
        [self beginWriteForConnection:conn];
        return;
    }

    NSData *respBody = [NSData data];
    JSValue *b64Val = respVal[@"bodyBase64"];
    JSValue *textVal = respVal[@"bodyText"];

    if (b64Val && !b64Val.isUndefined && !b64Val.isNull) {
        NSString *b64Str = [b64Val toString];
        if (b64Str.length > 0) {
            respBody = [[NSData alloc] initWithBase64EncodedString:b64Str
                                                           options:NSDataBase64DecodingIgnoreUnknownCharacters] ?: [NSData data];
        }
    } else if (textVal && !textVal.isUndefined && !textVal.isNull) {
        NSString *textStr = [textVal toString];
        respBody = [textStr dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    }

    setHeaderIfMissing(@"Content-Type", @"text/plain; charset=utf-8");
    setHeaderForce(@"Content-Length", [NSString stringWithFormat:@"%lu", (unsigned long)respBody.length]);
    if (conn.keepAlive && self.running && conn.requestCount < 100 && status != 400 && status != 413 && status < 500) {
        setHeaderForce(@"Connection", @"keep-alive");
        setHeaderForce(@"Keep-Alive", @"timeout=15, max=100");
    } else {
        conn.keepAlive = NO;
        setHeaderForce(@"Connection", @"close");
    }

    NSMutableString *hdr = [NSMutableString stringWithFormat:@"HTTP/1.1 %d %@\r\n", status, ReasonPhraseForStatus(status)];
    for (NSString *lk in headerOrder) {
        NSDictionary *pair = headerMap[lk];
        [hdr appendFormat:@"%@: %@\r\n", pair[@"name"], pair[@"value"]];
    }
    [hdr appendString:@"\r\n"];

    conn.txHeaderData = [hdr dataUsingEncoding:NSUTF8StringEncoding];
    conn.txHeaderOffset = 0;
    conn.txBodyData = [conn.method isEqualToString:@"HEAD"] ? nil : respBody;
    conn.txBodyOffset = 0;
    [self beginWriteForConnection:conn];
}

- (BOOL)processBufferedRequest:(HTTPConnection *)conn {
    if (conn.closed || conn.requestHandled || conn.clientFD < 0) return YES;

    if (!conn.headersParsed) {
        if (conn.rxBuffer.length > 65536) {
            conn.keepAlive = NO;
            conn.requestHandled = YES;
            [self sendSimpleResponse:conn status:400 body:@"Headers too large" extraHeaders:nil];
            return YES;
        }
        NSData *sep = [NSData dataWithBytes:"\r\n\r\n" length:4];
        NSRange found = [conn.rxBuffer rangeOfData:sep options:0 range:NSMakeRange(0, conn.rxBuffer.length)];
        if (found.location == NSNotFound) {
            return NO;
        }

        [conn cancelIdleTimer];
        conn.headersParsed = YES;
        conn.headerEndOffset = found.location;

        NSData *hdrData = [conn.rxBuffer subdataWithRange:NSMakeRange(0, found.location)];
        NSString *hdrStr = [[NSString alloc] initWithData:hdrData encoding:NSISOLatin1StringEncoding] ?: @"";
        NSArray *lines = [hdrStr componentsSeparatedByString:@"\r\n"];
        if (lines.count == 0) {
            conn.keepAlive = NO;
            conn.requestHandled = YES;
            [self sendSimpleResponse:conn status:400 body:@"Bad Request" extraHeaders:nil];
            return YES;
        }

        NSArray *reqLine = [lines[0] componentsSeparatedByString:@" "];
        if (reqLine.count < 2) {
            conn.keepAlive = NO;
            conn.requestHandled = YES;
            [self sendSimpleResponse:conn status:400 body:@"Bad Request" extraHeaders:nil];
            return YES;
        }

        conn.method = [reqLine[0] uppercaseString];
        conn.rawUrl = reqLine[1];
        NSString *httpVer = (reqLine.count >= 3) ? [reqLine[2] uppercaseString] : @"HTTP/1.0";
        NSRange qMark = [conn.rawUrl rangeOfString:@"?"];
        if (qMark.location == NSNotFound) {
            conn.path = conn.rawUrl;
            conn.query = @"";
        } else {
            conn.path = [conn.rawUrl substringToIndex:qMark.location];
            conn.query = [conn.rawUrl substringFromIndex:qMark.location + 1];
        }

        NSMutableDictionary *parsedHeaders = [[NSMutableDictionary alloc] init];
        for (NSUInteger i = 1; i < lines.count; i++) {
            NSString *line = lines[i];
            NSRange colon = [line rangeOfString:@":"];
            if (colon.location == NSNotFound) continue;
            NSString *k = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]].lowercaseString;
            NSString *v = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (k.length > 0) {
                parsedHeaders[k] = v;
            }
        }
        conn.headers = parsedHeaders;

        NSString *connHdr = [parsedHeaders[@"connection"] lowercaseString] ?: @"";
        BOOL wantsKeepAlive = NO;
        if ([httpVer hasPrefix:@"HTTP/1.1"]) {
            wantsKeepAlive = ([connHdr rangeOfString:@"close"].location == NSNotFound);
        } else {
            wantsKeepAlive = ([connHdr rangeOfString:@"keep-alive"].location != NSNotFound);
        }
        conn.requestCount++;
        conn.keepAlive = wantsKeepAlive && (conn.requestCount < 100);

        BOOL isUploadPost = [conn.method isEqualToString:@"POST"] && [conn.path isEqualToString:@"/api/upload"];
        long long maxLen = isUploadPost ? (512LL * 1024LL * 1024LL) : (16LL * 1024LL * 1024LL);
        NSString *clStr = parsedHeaders[@"content-length"];
        long long cl = clStr ? strtoll([clStr UTF8String], NULL, 10) : 0;
        if (cl < 0 || cl > maxLen) {
            conn.keepAlive = NO;
            conn.requestHandled = YES;
            [self sendSimpleResponse:conn status:413 body:@"Payload Too Large" extraHeaders:nil];
            return YES;
        }
        conn.contentLength = cl;

        if (isUploadPost) {
            EnsureMediaDirs();
            NSString *tmpName = [NSString stringWithFormat:@".stream-%u-%llu.part",
                                 (unsigned)arc4random(),
                                 (unsigned long long)([[NSDate date] timeIntervalSince1970] * 1000.0)];
            NSString *tmpPath = [InboxDir() stringByAppendingPathComponent:tmpName];
            int ufd = open([tmpPath UTF8String], O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (ufd < 0) {
                conn.keepAlive = NO;
                conn.requestHandled = YES;
                [self sendSimpleResponse:conn status:500 body:@"Cannot create temp upload file" extraHeaders:nil];
                return YES;
            }
            conn.isStreamingUpload = YES;
            conn.uploadFD = ufd;
            conn.uploadTempPath = tmpPath;
            conn.uploadReceived = 0;

            NSUInteger bodyStart = conn.headerEndOffset + 4;
            NSData *trailingData = nil;
            if (conn.rxBuffer.length > bodyStart) {
                size_t avail = conn.rxBuffer.length - bodyStart;
                size_t toWrite = (avail > (size_t)conn.contentLength) ? (size_t)conn.contentLength : avail;
                const uint8_t *ptr = (const uint8_t *)conn.rxBuffer.bytes + bodyStart;
                if (toWrite > 0 && !WriteAllFD(ufd, ptr, toWrite)) {
                    conn.keepAlive = NO;
                    conn.requestHandled = YES;
                    [self sendSimpleResponse:conn status:500 body:@"Failed to write upload body" extraHeaders:nil];
                    return YES;
                }
                conn.uploadReceived += (long long)toWrite;
                if (avail > toWrite) {
                    trailingData = [NSData dataWithBytes:(ptr + toWrite) length:(avail - toWrite)];
                }
            }
            [conn.rxBuffer setLength:0];
            if (trailingData) {
                [conn.rxBuffer appendData:trailingData];
            }
            conn.consumedBytes = 0;

            NSString *expectHdr = parsedHeaders[@"expect"];
            if (expectHdr && [[expectHdr lowercaseString] rangeOfString:@"100-continue"].location != NSNotFound) {
                static const char kContinue[] = "HTTP/1.1 100 Continue\r\n\r\n";
                ssize_t cw = write(conn.clientFD, kContinue, sizeof(kContinue) - 1);
                (void)cw;
            }

            if (conn.uploadReceived >= conn.contentLength) {
                close(conn.uploadFD);
                conn.uploadFD = -1;
                conn.requestHandled = YES;
                [self dispatchHTTPRequest:conn];
                if (conn.readSource) {
                    dispatch_source_cancel(conn.readSource);
                    conn.readSource = nil;
                }
                return YES;
            }
            return NO;
        }
    }

    if (!conn.isStreamingUpload) {
        NSUInteger needed = conn.headerEndOffset + 4 + (NSUInteger)conn.contentLength;
        if (conn.rxBuffer.length >= needed) {
            conn.consumedBytes = needed;
            conn.requestHandled = YES;
            [self dispatchHTTPRequest:conn];
            if (conn.readSource) {
                dispatch_source_cancel(conn.readSource);
                conn.readSource = nil;
            }
            return YES;
        }
    }
    return NO;
}

- (void)handleReadableConnection:(HTTPConnection *)conn {
    if (conn.closed || conn.requestHandled || conn.clientFD < 0) return;

    uint8_t buf[65536];
    for (int iter = 0; iter < 16; iter++) {
        if (conn.closed || conn.requestHandled || conn.clientFD < 0) return;

        ssize_t n = read(conn.clientFD, buf, sizeof(buf));
        if (n > 0) {
            if (conn.isStreamingUpload) {
                long long rem = conn.contentLength - conn.uploadReceived;
                size_t toWrite = (rem > 0 && (long long)n > rem) ? (size_t)rem : (size_t)n;
                if (toWrite > 0 && (conn.uploadFD < 0 || !WriteAllFD(conn.uploadFD, buf, toWrite))) {
                    conn.keepAlive = NO;
                    conn.requestHandled = YES;
                    [self sendSimpleResponse:conn status:500 body:@"Failed to write upload stream" extraHeaders:nil];
                    return;
                }
                conn.uploadReceived += (long long)toWrite;
                if ((size_t)n > toWrite) {
                    [conn.rxBuffer appendBytes:(buf + toWrite) length:((size_t)n - toWrite)];
                }
                if (conn.uploadReceived >= conn.contentLength) {
                    close(conn.uploadFD);
                    conn.uploadFD = -1;
                    conn.requestHandled = YES;
                    [self dispatchHTTPRequest:conn];
                    if (conn.readSource) {
                        dispatch_source_cancel(conn.readSource);
                        conn.readSource = nil;
                    }
                    return;
                }
                continue;
            }
            [conn.rxBuffer appendBytes:buf length:(NSUInteger)n];
        } else if (n == 0) {
            [conn closeConnection];
            return;
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) return;
            if (errno == EINTR) continue;
            [conn closeConnection];
            return;
        }

        if ([self processBufferedRequest:conn]) {
            return;
        }
    }
}

- (void)acceptConnections {
    while (self.listenFD >= 0) {
        struct sockaddr_in addr;
        socklen_t addrLen = sizeof(addr);
        int clientFD = accept(self.listenFD, (struct sockaddr *)&addr, &addrLen);
        if (clientFD < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            break;
        }

        int flags = fcntl(clientFD, F_GETFL, 0);
        if (flags >= 0) {
            fcntl(clientFD, F_SETFL, flags | O_NONBLOCK);
        }
        int one = 1;
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        int bufSize = 262144;
        setsockopt(clientFD, SOL_SOCKET, SO_RCVBUF, &bufSize, sizeof(bufSize));
        setsockopt(clientFD, SOL_SOCKET, SO_SNDBUF, &bufSize, sizeof(bufSize));

        char ipBuf[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &addr.sin_addr, ipBuf, sizeof(ipBuf));

        HTTPConnection *conn = [[HTTPConnection alloc] init];
        conn.daemon = self;
        conn.clientFD = clientFD;
        conn.remoteAddress = [NSString stringWithUTF8String:ipBuf];

        [self.activeConnections addObject:conn];
        [self armReadForConnection:conn withIdleTimeout:YES];
    }
}

- (int)startHttpServerOnPort:(int)port handler:(JSValue *)handler {
    [self stopHttpServer];
    if (!handler || handler.isUndefined || handler.isNull) {
        return 0;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        AppendLog([NSString stringWithFormat:@"socket() failed: %s", strerror(errno)]);
        return 0;
    }

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        AppendLog([NSString stringWithFormat:@"bind(%d) failed: %s", port, strerror(errno)]);
        close(fd);
        return 0;
    }

    if (listen(fd, 64) != 0) {
        AppendLog([NSString stringWithFormat:@"listen(%d) failed: %s", port, strerror(errno)]);
        close(fd);
        return 0;
    }

    struct sockaddr_in boundAddr;
    socklen_t boundLen = sizeof(boundAddr);
    int boundPort = port;
    if (getsockname(fd, (struct sockaddr *)&boundAddr, &boundLen) == 0) {
        boundPort = (int)ntohs(boundAddr.sin_port);
    }

    dispatch_source_t lsrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.queue);
    if (!lsrc) {
        close(fd);
        return 0;
    }

    self.listenFD = fd;
    self.boundPort = boundPort;
    self.listenSource = lsrc;
    self.httpHandler = handler;

    __weak TransferDaemon *weakSelf = self;
    dispatch_source_set_cancel_handler(lsrc, ^{
        TransferDaemon *strong = weakSelf;
        if (strong && strong.listenFD >= 0) {
            close(strong.listenFD);
            strong.listenFD = -1;
        }
    });
    dispatch_source_set_event_handler(lsrc, ^{
        [weakSelf acceptConnections];
    });
    dispatch_resume(lsrc);

    AppendLog([NSString stringWithFormat:@"HTTP server listening on 0.0.0.0:%d", boundPort]);
    return boundPort;
}

#pragma mark - JSContext Lifecycle & Bridge

- (void)installBridgeOnContext:(JSContext *)ctx {
    __weak TransferDaemon *weakSelf = self;

    ctx.exceptionHandler = ^(JSContext *context, JSValue *exception) {
        NSString *stack = [exception[@"stack"] toString];
        AppendLog([NSString stringWithFormat:@"JS Exception: %@ %@", exception, stack ?: @""]);
    };

    void (^logArgsBlock)(void) = ^{
        NSArray *args = [JSContext currentArguments];
        NSMutableArray *parts = [NSMutableArray arrayWithCapacity:args.count];
        for (JSValue *v in args) {
            [parts addObject:([v toString] ?: @"")];
        }
        AppendLog([parts componentsJoinedByString:@" "]);
    };

    ctx[@"__ios7Log"] = ^(JSValue *msg) {
        AppendLog([msg toString] ?: @"");
    };

    ctx[@"console"] = @{
        @"log": logArgsBlock,
        @"info": logArgsBlock,
        @"warn": logArgsBlock,
        @"error": logArgsBlock
    };

    ctx[@"__ios7GetLanIp"] = ^NSString *{
        return GetLanIPAddress();
    };

    ctx[@"__ios7IsUserToggle"] = ^BOOL{
        TransferDaemon *s = weakSelf;
        return s ? s.isUserToggle : NO;
    };

    ctx[@"__ios7OpenUrl"] = ^BOOL(JSValue *urlVal) {
        NSString *rawUrl = (urlVal && !urlVal.isUndefined && !urlVal.isNull) ? [urlVal toString] : nil;
        NSString *localUrl = NormalizeLocalhostUrl(rawUrl);
        if (IsSpringBoardTweakActive()) {
            AppendLog([NSString stringWithFormat:@"Deferring Safari open of %@ to SpringBoard tweak", localUrl]);
            return YES;
        }
        return OpenURLInSafari(localUrl);
    };

    ctx[@"__ios7SetTimeout"] = ^double(JSValue *fnVal, JSValue *msVal) {
        TransferDaemon *s = weakSelf;
        if (!s || !s.running || !fnVal || fnVal.isUndefined || fnVal.isNull) return 0;

        double ms = (msVal && !msVal.isUndefined && !msVal.isNull) ? [msVal toDouble] : 0;
        if (ms < 0 || isnan(ms)) ms = 0;

        uint64_t tid = s.nextTimerId++;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s.queue);
        if (!timer) return 0;

        uint64_t delayNs = (uint64_t)(ms * (double)NSEC_PER_MSEC);
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNs),
                                  DISPATCH_TIME_FOREVER,
                                  1ull * NSEC_PER_MSEC);

        s.timers[@(tid)] = @{@"source": timer, @"callback": fnVal};

        dispatch_source_set_event_handler(timer, ^{
            TransferDaemon *strong = weakSelf;
            if (!strong) return;
            NSDictionary *entry = strong.timers[@(tid)];
            if (!entry) return;
            JSValue *cb = entry[@"callback"];
            [strong.timers removeObjectForKey:@(tid)];
            dispatch_source_cancel(timer);
            if (strong.running && cb && !cb.isUndefined && !cb.isNull) {
                [cb callWithArguments:@[]];
            }
        });

        dispatch_resume(timer);
        return (double)tid;
    };

    ctx[@"__ios7ClearTimeout"] = ^(JSValue *idVal) {
        TransferDaemon *s = weakSelf;
        if (!s || !idVal || idVal.isUndefined || idVal.isNull) return;
        uint64_t tid = (uint64_t)[idVal toDouble];
        NSDictionary *entry = s.timers[@(tid)];
        if (entry) {
            dispatch_source_t timer = entry[@"source"];
            if (timer) dispatch_source_cancel(timer);
            [s.timers removeObjectForKey:@(tid)];
        }
    };

    ctx[@"__ios7ListFiles"] = ^NSArray *(JSValue *dirVal) {
        NSString *dirPath = (dirVal && !dirVal.isUndefined && !dirVal.isNull) ? [dirVal toString] : @"/var/mobile/Media/DCIM";
        if (dirPath.length == 0) dirPath = @"/var/mobile/Media/DCIM";

        DIR *dir = opendir([dirPath UTF8String]);
        if (!dir) return @[];

        NSMutableArray *items = [[NSMutableArray alloc] init];
        struct dirent *ent = NULL;
        while ((ent = readdir(dir)) != NULL) {
            if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
            NSString *name = [NSString stringWithUTF8String:ent->d_name];
            if (!name) continue;
            NSString *fullPath = [dirPath stringByAppendingPathComponent:name];
            struct stat st;
            if (lstat([fullPath UTF8String], &st) != 0) continue;
            if (S_ISLNK(st.st_mode)) continue;

            [items addObject:@{
                @"name": name,
                @"path": fullPath,
                @"isDirectory": @(S_ISDIR(st.st_mode) ? YES : NO),
                @"size": @((double)st.st_size),
                @"mtimeMs": @(((double)st.st_mtime) * 1000.0)
            }];
        }
        closedir(dir);
        return items;
    };

    ctx[@"__ios7StatFile"] = ^NSDictionary *(JSValue *pathVal) {
        if (!pathVal || pathVal.isUndefined || pathVal.isNull) {
            return @{@"exists": @NO, @"isDirectory": @NO, @"isFile": @NO, @"size": @0, @"mtimeMs": @0};
        }
        NSString *path = [pathVal toString];
        struct stat st;
        if (stat([path UTF8String], &st) != 0) {
            return @{@"exists": @NO, @"isDirectory": @NO, @"isFile": @NO, @"size": @0, @"mtimeMs": @0};
        }
        return @{
            @"exists": @YES,
            @"isDirectory": @(S_ISDIR(st.st_mode) ? YES : NO),
            @"isFile": @(S_ISREG(st.st_mode) ? YES : NO),
            @"size": @((double)st.st_size),
            @"mtimeMs": @(((double)st.st_mtime) * 1000.0)
        };
    };

    ctx[@"__ios7ReadFileBase64"] = ^id(JSValue *pathVal, JSValue *offsetVal, JSValue *lenVal) {
        if (!pathVal || pathVal.isUndefined || pathVal.isNull) return [NSNull null];
        NSString *path = [pathVal toString];
        off_t offset = (offsetVal && !offsetVal.isUndefined && !offsetVal.isNull) ? (off_t)[offsetVal toDouble] : 0;
        if (offset < 0) offset = 0;

        ssize_t maxLen = (lenVal && !lenVal.isUndefined && !lenVal.isNull) ? (ssize_t)[lenVal toDouble] : -1;
        const size_t hardCap = 32 * 1024 * 1024;

        int fd = open([path UTF8String], O_RDONLY);
        if (fd < 0) return [NSNull null];

        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
            close(fd);
            return [NSNull null];
        }
        if (offset >= st.st_size) {
            close(fd);
            return @"";
        }

        off_t avail = st.st_size - offset;
        size_t toRead = (maxLen < 0 || (off_t)maxLen > avail) ? (size_t)avail : (size_t)maxLen;
        if (toRead > hardCap) toRead = hardCap;

        if (offset > 0 && lseek(fd, offset, SEEK_SET) < 0) {
            close(fd);
            return [NSNull null];
        }

        NSMutableData *data = [NSMutableData dataWithLength:toRead];
        uint8_t *ptr = (uint8_t *)data.mutableBytes;
        size_t totalRead = 0;
        while (totalRead < toRead) {
            ssize_t r = read(fd, ptr + totalRead, toRead - totalRead);
            if (r <= 0) break;
            totalRead += (size_t)r;
        }
        close(fd);
        [data setLength:totalRead];
        return [data base64EncodedStringWithOptions:0];
    };

    ctx[@"__ios7WriteFileBase64"] = ^BOOL(JSValue *pathVal, JSValue *b64Val, JSValue *appendVal) {
        if (!pathVal || pathVal.isUndefined || pathVal.isNull || !b64Val || b64Val.isUndefined || b64Val.isNull) {
            return NO;
        }
        NSString *path = [pathVal toString];
        NSString *b64 = [b64Val toString];
        BOOL append = (appendVal && !appendVal.isUndefined && !appendVal.isNull) ? [appendVal toBool] : NO;

        NSData *data = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!data) return NO;

        int flags = O_WRONLY | O_CREAT | (append ? O_APPEND : O_TRUNC);
        int fd = open([path UTF8String], flags, 0644);
        if (fd < 0) return NO;

        const uint8_t *bytes = (const uint8_t *)data.bytes;
        size_t rem = data.length;
        BOOL ok = YES;
        while (rem > 0) {
            ssize_t w = write(fd, bytes, rem);
            if (w <= 0) {
                ok = NO;
                break;
            }
            bytes += w;
            rem -= (size_t)w;
        }
        close(fd);
        return ok;
    };

    ctx[@"__ios7Mkdirp"] = ^BOOL(JSValue *pathVal) {
        if (!pathVal || pathVal.isUndefined || pathVal.isNull) return NO;
        NSString *path = [pathVal toString];
        return [[NSFileManager defaultManager] createDirectoryAtPath:path
                                         withIntermediateDirectories:YES
                                                          attributes:nil
                                                               error:nil];
    };

    ctx[@"__ios7DeleteFile"] = ^BOOL(JSValue *pathVal) {
        if (!pathVal || pathVal.isUndefined || pathVal.isNull) return NO;
        NSString *path = [pathVal toString];
        struct stat st;
        if (lstat([path UTF8String], &st) != 0 || !S_ISREG(st.st_mode)) {
            return NO;
        }
        return unlink([path UTF8String]) == 0;
    };

    ctx[@"__ios7MoveFile"] = ^BOOL(JSValue *srcVal, JSValue *destVal, JSValue *appendVal) {
        if (!srcVal || srcVal.isUndefined || srcVal.isNull || !destVal || destVal.isUndefined || destVal.isNull) {
            return NO;
        }
        NSString *srcPath = [srcVal toString];
        NSString *destPath = [destVal toString];
        BOOL append = (appendVal && !appendVal.isUndefined && !appendVal.isNull) ? [appendVal toBool] : NO;
        return MoveOrAppendFile(srcPath, destPath, append);
    };

    ctx[@"__ios7EnqueueMediaImport"] = ^NSDictionary *(JSValue *pathVal, JSValue *nameVal, JSValue *albumVal, JSValue *routeVal) {
        TransferDaemon *s = weakSelf;
        NSString *stagedPath = (pathVal && !pathVal.isUndefined && !pathVal.isNull) ? [pathVal toString] : @"";
        NSString *fileName = (nameVal && !nameVal.isUndefined && !nameVal.isNull) ? [nameVal toString] : [stagedPath lastPathComponent];
        NSString *albumName = (albumVal && !albumVal.isUndefined && !albumVal.isNull) ? [albumVal toString] : @"";
        NSString *routeKind = (routeVal && !routeVal.isUndefined && !routeVal.isNull) ? [routeVal toString] : @"photos-image";
        int port = s ? s.boundPort : 0;
        return EnqueueMediaImportAsync(stagedPath, fileName, albumName, routeKind, port);
    };

    ctx[@"__ios7GetBaseDir"] = ^NSString *{
        return BaseDir();
    };

    ctx[@"__ios7GetThumbnail"] = ^NSString *(JSValue *pathVal, JSValue *sizeVal) {
        if (!pathVal || pathVal.isUndefined || pathVal.isNull) {
            return @"";
        }
        NSString *srcPath = [pathVal toString];
        int maxPx = (sizeVal && !sizeVal.isUndefined && !sizeVal.isNull) ? [sizeVal toInt32] : 320;
        NSString *thumbPath = EnsureThumbnailForFile(srcPath, maxPx);
        return thumbPath ?: @"";
    };

    ctx[@"__ios7SaveToPhotos"] = ^NSDictionary *(JSValue *pathVal, JSValue *albumVal, JSValue *isVideoVal) {
        NSString *stagedPath = (pathVal && !pathVal.isUndefined && !pathVal.isNull) ? [pathVal toString] : @"";
        NSString *albumName = (albumVal && !albumVal.isUndefined && !albumVal.isNull) ? [albumVal toString] : @"";
        BOOL isVideo = (isVideoVal && !isVideoVal.isUndefined && !isVideoVal.isNull) ? [isVideoVal toBool] : NO;
        return SaveMediaToPhotosAppSync(stagedPath, albumName, isVideo);
    };

    ctx[@"__ios7SaveToVideos"] = ^NSDictionary *(JSValue *pathVal, JSValue *nameVal, JSValue *albumVal) {
        TransferDaemon *s = weakSelf;
        NSString *stagedPath = (pathVal && !pathVal.isUndefined && !pathVal.isNull) ? [pathVal toString] : @"";
        NSString *fileName = (nameVal && !nameVal.isUndefined && !nameVal.isNull) ? [nameVal toString] : [stagedPath lastPathComponent];
        NSString *albumName = (albumVal && !albumVal.isUndefined && !albumVal.isNull) ? [albumVal toString] : @"";
        int port = s ? s.boundPort : 0;
        return SaveVideoToVideosApp(stagedPath, fileName, albumName, port);
    };

    ctx[@"__ios7CreatePhotoAlbum"] = ^NSDictionary *(JSValue *albumVal) {
        NSString *albumName = (albumVal && !albumVal.isUndefined && !albumVal.isNull) ? [albumVal toString] : @"";
        return CreatePhotoAlbumSync(albumName);
    };

    ctx[@"__ios7ListSyncedAlbums"] = ^NSArray *{
        return ListSyncedPhotoFoldersSync();
    };

    ctx[@"__ios7DeleteSyncedAlbum"] = ^NSDictionary *(JSValue *idVal, JSValue *nameVal) {
        NSString *albumId = (idVal && !idVal.isUndefined && !idVal.isNull) ? [idVal toString] : @"";
        NSString *albumName = (nameVal && !nameVal.isUndefined && !nameVal.isNull) ? [nameVal toString] : @"";
        return DeleteSyncedPhotoFolderSync(albumId, albumName);
    };

    ctx[@"__ios7NotifyUploadComplete"] = ^BOOL(JSValue *titleVal, JSValue *msgVal, JSValue *albumVal, JSValue *targetVal, JSValue *videoVal) {
        NSString *title = (titleVal && !titleVal.isUndefined && !titleVal.isNull) ? [titleVal toString] : @"";
        NSString *message = (msgVal && !msgVal.isUndefined && !msgVal.isNull) ? [msgVal toString] : @"";
        NSString *album = (albumVal && !albumVal.isUndefined && !albumVal.isNull) ? [albumVal toString] : @"";
        NSString *target = (targetVal && !targetVal.isUndefined && !targetVal.isNull) ? [targetVal toString] : @"";
        NSString *video = (videoVal && !videoVal.isUndefined && !videoVal.isNull) ? [videoVal toString] : @"";
        if (!message || message.length == 0) return NO;
        NSString *titleCopy = [title copy];
        NSString *msgCopy = [message copy];
        NSString *albumCopy = [album copy];
        NSString *targetCopy = [target copy];
        NSString *videoCopy = [video copy];
        dispatch_async(MediaImportSerialQueue(), ^{
            @autoreleasepool {
                TriggerSystemUploadNotification(targetCopy, titleCopy, msgCopy, albumCopy, videoCopy);
            }
        });
        return YES;
    };

    ctx[@"__ios7HttpStart"] = ^int(JSValue *portVal, JSValue *handlerVal) {
        TransferDaemon *s = weakSelf;
        if (!s || !s.running) return 0;
        int port = (portVal && !portVal.isUndefined && !portVal.isNull) ? [portVal toInt32] : 8787;
        if (port < 0 || port > 65535) port = 8787;
        return [s startHttpServerOnPort:port handler:handlerVal];
    };

    ctx[@"__ios7HttpStop"] = ^{
        [weakSelf stopHttpServer];
    };
}

- (void)startWithUserToggle:(BOOL)isUserToggle {
    if (self.running) {
        [self stop];
    }

    self.running = YES;
    self.isUserToggle = isUserToggle;
    AcquirePowerAssertion();

    NSString *scriptPath = MainScriptPath();
    NSError *err = nil;
    NSString *script = [NSString stringWithContentsOfFile:scriptPath encoding:NSUTF8StringEncoding error:&err];
    if (!script) {
        AppendLog([NSString stringWithFormat:@"Cannot load %@: %@", scriptPath, err.localizedDescription ?: @"missing"]);
        self.running = NO;
        ReleasePowerAssertion();
        PostStateSync(0);
        return;
    }

    JSContext *ctx = [[JSContext alloc] init];
    self.context = ctx;
    [self installBridgeOnContext:ctx];

    AppendLog([NSString stringWithFormat:@"Starting JSContext from %@ (userToggle=%@)",
               scriptPath, isUserToggle ? @"YES" : @"NO"]);

    [ctx evaluateScript:script];

    JSValue *hostObj = ctx[@"TransferHost"];
    if (hostObj && !hostObj.isUndefined && !hostObj.isNull) {
        JSValue *startFn = hostObj[@"start"];
        if (startFn && !startFn.isUndefined && !startFn.isNull) {
            NSDictionary *opts = @{
                @"isUserToggle": @(isUserToggle),
                @"rootDir": @"/var/mobile/Media/DCIM",
                @"port": @8787
            };
            [startFn callWithArguments:@[opts]];
        }
    }

    if (self.listenFD < 0) {
        AppendLog(@"HTTP server failed to bind port 8787; reverting state to stopped");
        self.running = NO;
        self.context = nil;
        ReleasePowerAssertion();
        PostStateSync(0);
        return;
    }
    PostStateSync(1);
}

- (void)stop {
    AppendLog(@"Stopping JSContext host");

    if (self.context) {
        JSValue *hostObj = self.context[@"TransferHost"];
        if (hostObj && !hostObj.isUndefined && !hostObj.isNull) {
            JSValue *stopFn = hostObj[@"stop"];
            if (stopFn && !stopFn.isUndefined && !stopFn.isNull) {
                [stopFn callWithArguments:@[]];
            }
        }
    }

    self.running = NO;
    [self stopHttpServer];
    [self cancelAllTimers];
    self.context = nil;
    ReleasePowerAssertion();
    PostStateSync(0);
}

@end

#pragma mark - Daemon Entry Point

int main(int argc, char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        EnsureBaseDir();
        CleanupStartupMediaDirs();
        WriteDaemonPid();

        dispatch_queue_t transferQueue = dispatch_queue_create("com.local.transfer.queue", DISPATCH_QUEUE_SERIAL);
        TransferDaemon *daemon = [[TransferDaemon alloc] initWithQueue:transferQueue];

        uint64_t initialState = ReadPersistedState();
        int notifyToken = 0;
        int startToken = 0;
        int stopToken = 0;

        uint32_t status = notify_register_dispatch("com.local.transfer.toggle", &notifyToken, transferQueue, ^(int token) {
            uint64_t rawState = 0;
            uint32_t gst = notify_get_state(token, &rawState);
            uint64_t normalized = (gst == NOTIFY_STATUS_OK) ? ((rawState != 0) ? 1 : 0) : ReadPersistedState();
            WritePersistedState(normalized);

            if (normalized == 1) {
                if (!daemon.running || daemon.listenFD < 0) {
                    [daemon startWithUserToggle:YES];
                }
            } else {
                if (daemon.running) {
                    [daemon stop];
                }
            }
        });

        notify_register_dispatch("com.local.transfer.start", &startToken, transferQueue, ^(int token) {
            (void)token;
            WritePersistedState(1);
            if (status == NOTIFY_STATUS_OK) {
                notify_set_state(notifyToken, 1);
            }
            if (!daemon.running || daemon.listenFD < 0) {
                [daemon startWithUserToggle:YES];
            }
        });

        notify_register_dispatch("com.local.transfer.stop", &stopToken, transferQueue, ^(int token) {
            (void)token;
            WritePersistedState(0);
            if (status == NOTIFY_STATUS_OK) {
                notify_set_state(notifyToken, 0);
            }
            if (daemon.running) {
                [daemon stop];
            }
        });

        daemon.notifyToken = notifyToken;
        if (status == NOTIFY_STATUS_OK) {
            notify_set_state(notifyToken, initialState);
        } else {
            AppendLog([NSString stringWithFormat:@"notify_register_dispatch failed: %u", (unsigned)status]);
        }
        PostStateSync(initialState);

        AppendLog([NSString stringWithFormat:@"transferd initialized (pid=%d, uid=%d, bootState=%llu)",
                   (int)getpid(), (int)getuid(), (unsigned long long)initialState]);

        if (initialState == 1) {
            dispatch_async(transferQueue, ^{
                [daemon startWithUserToggle:NO];
            });
        }

        NSRunLoop *mainLoop = [NSRunLoop mainRunLoop];
        [mainLoop addPort:[NSPort port] forMode:NSDefaultRunLoopMode];
        while (YES) {
            @autoreleasepool {
                [mainLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:60.0]];
            }
        }
    }
    return 0;
}
