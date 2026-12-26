#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#include <notify.h>
#include <stdlib.h>
#include <spawn.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/time.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

extern char **environ;

static NSString *const kBaseDirPath = @"/var/mobile/Library/Transfer";
static NSString *const kStateFilePath = @"/var/mobile/Library/Transfer/.state";
static NSString *const kDaemonPidPath = @"/var/mobile/Library/Transfer/daemon.pid";
static NSString *const kDaemonBinPath = @"/usr/local/bin/transferd";

static BOOL ReadDiskState(void) {
    NSString *raw = [NSString stringWithContentsOfFile:kStateFilePath encoding:NSUTF8StringEncoding error:nil];
    if (!raw) return NO;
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
        tv.tv_usec = 80000;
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
    NSString *raw = [NSString stringWithContentsOfFile:kDaemonPidPath encoding:NSUTF8StringEncoding error:nil];
    if (!raw) return NO;
    int pid = [raw intValue];
    if (pid <= 1) return NO;
    return (kill((pid_t)pid, 0) == 0 || errno == EPERM);
}

static void EnsureDaemonRunning(void) {
    if (ProbeLocalPort8787() || IsDaemonProcessAlive()) {
        return;
    }

    NSString *bundledBin = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"daemon/transferd"];
    const char *candidates[2] = {
        [kDaemonBinPath UTF8String],
        [bundledBin UTF8String]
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

static void SuspendAndExit(UIApplication *application, double delaySec) {
    SEL suspendSel = NSSelectorFromString(@"suspend");
    if ([application respondsToSelector:suspendSel]) {
        IMP imp = [application methodForSelector:suspendSel];
        void (*suspendFn)(id, SEL) = (void (*)(id, SEL))imp;
        suspendFn(application, suspendSel);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        exit(0);
    });
}

@interface TransferAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation TransferAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    int token = 0;
    uint64_t currentState = ReadDiskState() ? 1 : 0;
    uint32_t regStatus = notify_register_check("com.local.transfer.toggle", &token);
    if (regStatus == NOTIFY_STATUS_OK) {
        uint64_t nState = 0;
        if (notify_get_state(token, &nState) == NOTIFY_STATUS_OK && nState != 0) {
            currentState = 1;
        }
    }

    uint64_t nextState = (currentState == 0) ? 1 : 0;
    WriteDiskState(nextState);
    if (regStatus == NOTIFY_STATUS_OK) {
        notify_set_state(token, nextState);
    }
    notify_post(nextState != 0 ? "com.local.transfer.start" : "com.local.transfer.stop");
    notify_post("com.local.transfer.toggle");

    application.applicationIconBadgeNumber = 0;
    AudioServicesPlaySystemSound(nextState != 0 ? 1104 : 1105);

    if (nextState == 1) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            EnsureDaemonRunning();
            for (int attempt = 0; attempt < 7; attempt++) {
                if (ProbeLocalPort8787()) {
                    break;
                }
                usleep(50000);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                NSURL *url = [NSURL URLWithString:@"http://127.0.0.1:8787/"];
                [application openURL:url];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    exit(0);
                });
            });
        });
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            SuspendAndExit(application, 0.1);
        });
    }

    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([TransferAppDelegate class]));
    }
}
