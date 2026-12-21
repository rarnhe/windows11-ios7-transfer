#import <UIKit/UIKit.h>
#import <JavaScriptCore/JavaScriptCore.h>

@interface AlbumController : UIViewController
@property(nonatomic,strong) JSContext *context;
@property(nonatomic,strong) UITextField *address;
@property(nonatomic,strong) UIWebView *browser;
@end
@implementation AlbumController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.whiteColor;
    self.address = [[UITextField alloc] initWithFrame:CGRectMake(12,24,self.view.bounds.size.width-92,40)];
    self.address.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.address.keyboardType = UIKeyboardTypeURL;
    self.address.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.address.text = [[NSUserDefaults standardUserDefaults] stringForKey:@"galleryURL"] ?: @"http://192.168.1.10:8787/";
    [self.view addSubview:self.address];
    UIButton *go = [UIButton buttonWithType:UIButtonTypeSystem];
    go.frame = CGRectMake(self.view.bounds.size.width-76,24,72,40);
    go.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [go setTitle:@"打开" forState:UIControlStateNormal];
    [go addTarget:self action:@selector(openAlbum) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:go];
    self.browser = [[UIWebView alloc] initWithFrame:CGRectMake(0,68,self.view.bounds.size.width,self.view.bounds.size.height-68)];
    self.browser.autoresizingMask = UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.browser];
    self.context = [[JSContext alloc] init];
    __weak AlbumController *owner = self;
    self.context[@"galleryAddress"] = ^NSString *{return owner.address.text;};
    self.context[@"galleryOpen"] = ^(NSString *text){
        NSURL *url = [NSURL URLWithString:text];
        if (!url || !url.host) return;
        [[NSUserDefaults standardUserDefaults] setObject:text forKey:@"galleryURL"];
        [owner.browser loadRequest:[NSURLRequest requestWithURL:url]];
    };
    self.context[@"galleryReport"] = ^(NSString *message){
        [[[UIAlertView alloc] initWithTitle:@"相册" message:message delegate:nil cancelButtonTitle:@"好" otherButtonTitles:nil] show];
    };
    self.context.exceptionHandler = ^(JSContext *ctx, JSValue *err){NSLog(@"Gallery JS: %@",err);};
    NSString *file = [[NSBundle mainBundle] pathForResource:@"iPadGallery_ios7" ofType:@"js"];
    [self.context evaluateScript:[NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil]];
    [self openAlbum];
}
- (void)openAlbum { [self.address resignFirstResponder]; [self.context[@"openGallery"] callWithArguments:@[]]; }
@end
@interface AlbumApp : UIResponder <UIApplicationDelegate>
@property(nonatomic,strong) UIWindow *window;
@end
@implementation AlbumApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[AlbumController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end
int main(int argc,char **argv){@autoreleasepool{return UIApplicationMain(argc,argv,nil,NSStringFromClass([AlbumApp class]));}}
