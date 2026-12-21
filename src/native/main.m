#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#include <notify.h>
#include <stdlib.h>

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
    if (regStatus == NOTIFY_STATUS_OK) {
        notify_cancel(token);
    }

    application.applicationIconBadgeNumber = (nextState != 0) ? 1 : 0;
    AudioServicesPlaySystemSound(nextState != 0 ? 1104 : 1105);

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = [UIColor colorWithRed:0.13 green:0.13 blue:0.12 alpha:1.0];
    self.window.rootViewController = [[UIViewController alloc] init];
    [self.window makeKeyAndVisible];

    dispatch_async(dispatch_get_main_queue(), ^{
        SEL suspendSel = NSSelectorFromString(@"suspend");
        if ([application respondsToSelector:suspendSel]) {
            IMP imp = [application methodForSelector:suspendSel];
            void (*suspendFn)(id, SEL) = (void (*)(id, SEL))imp;
            suspendFn(application, suspendSel);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            exit(0);
        });
    });

    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([TransferAppDelegate class]));
    }
}
