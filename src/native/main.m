#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#include <notify.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <sys/time.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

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
    uint64_t currentState = 0;
    uint32_t regStatus = notify_register_check("com.local.jsc.toggle", &token);
    if (regStatus == NOTIFY_STATUS_OK) {
        notify_get_state(token, &currentState);
    }

    uint64_t nextState = (currentState == 0) ? 1 : 0;
    if (regStatus == NOTIFY_STATUS_OK) {
        notify_set_state(token, nextState);
    }
    notify_post("com.local.jsc.toggle");

    application.applicationIconBadgeNumber = 0;
    AudioServicesPlaySystemSound(nextState != 0 ? 1104 : 1105);

    if (nextState == 1) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            for (int attempt = 0; attempt < 15; attempt++) {
                if (ProbeLocalPort8787()) {
                    break;
                }
                usleep(100000);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                NSURL *url = [NSURL URLWithString:@"http://127.0.0.1:8787/"];
                [application openURL:url];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    exit(0);
                });
            });
        });
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            SuspendAndExit(application, 0.15);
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
