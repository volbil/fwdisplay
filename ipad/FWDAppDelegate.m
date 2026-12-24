#import "FWDAppDelegate.h"
#import "FWDViewController.h"
#import "FWDTCPServer.h"
#import "FWDFrameDecoder.h"

@interface FWDAppDelegate ()
@property (nonatomic, strong) FWDFrameDecoder *decoder;
@end

@implementation FWDAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = [UIColor blackColor];

    self.viewController = [[FWDViewController alloc] init];
    self.window.rootViewController = self.viewController;
    [self.window makeKeyAndVisible];

    // Start TCP server
    self.server = [[FWDTCPServer alloc] initWithPort:8765];
    self.viewController.server = self.server;

    self.decoder = [[FWDFrameDecoder alloc] initWithLayer:self.viewController.frameLayer];
    __weak FWDFrameDecoder *decoder = self.decoder;
    __weak FWDTCPServer *server = self.server;

    self.server.frameHandler = ^(NSData *jpegData, uint32_t frameIndex) {
        [decoder submitFrame:jpegData index:frameIndex];
    };

    self.decoder.displayedHandler = ^(uint32_t frameIndex,
                                      NSTimeInterval decodeTime, NSTimeInterval totalTime) {
        [server sendDisplayedFrame:frameIndex decodeTime:decodeTime totalTime:totalTime];
    };

    self.server.disconnectHandler = ^{
        [decoder reset];
    };

    [self.server start];

    NSLog(@"[FWDisplay] App launched, TCP server started on port 8765");
    return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    [UIApplication sharedApplication].idleTimerDisabled = YES;
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application {
    NSLog(@"[FWDisplay] Memory warning!");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.viewController showLoadingIndicator];
    });
}

@end
