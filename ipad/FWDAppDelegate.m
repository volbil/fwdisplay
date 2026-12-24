#import "FWDAppDelegate.h"
#import "FWDViewController.h"
#import "FWDTCPServer.h"
#import "FWDFrameDecoder.h"
#import <QuartzCore/QuartzCore.h>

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

    __weak FWDViewController *vc = self.viewController;

    self.decoder = [[FWDFrameDecoder alloc] init];
    __weak FWDFrameDecoder *decoder = self.decoder;
    __weak FWDTCPServer *server = self.server;

    self.server.frameHandler = ^(NSData *jpegData, uint32_t frameIndex) {
        [decoder submitFrame:jpegData index:frameIndex];
    };

    self.decoder.displayHandler = ^(CGImageRef image, uint32_t frameIndex,
                                    NSTimeInterval receivedAt, NSTimeInterval decodeTime) {
        if (!image) return;

        [vc displayImage:[UIImage imageWithCGImage:image]];
        [vc hideLoadingIndicator];
        // Hand the frame to the render server now, so "displayed" means it will
        // be on screen at the next refresh
        [CATransaction flush];
        [server sendDisplayedFrame:frameIndex
                        decodeTime:decodeTime
                         totalTime:CACurrentMediaTime() - receivedAt];
    };

    self.server.disconnectHandler = ^{
        [decoder reset];
        dispatch_async(dispatch_get_main_queue(), ^{
            [vc showWaitingStatus];
        });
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
