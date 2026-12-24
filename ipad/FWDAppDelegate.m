#import "FWDAppDelegate.h"
#import "FWDViewController.h"
#import "FWDTCPServer.h"
#import "FWDFrameDecoder.h"
#import "FWDPicture.h"
#import "FWDCursor.h"

@interface FWDAppDelegate ()
@property (nonatomic, strong) FWDFrameDecoder *decoder;
@property (nonatomic, strong) FWDPicture *picture;
@property (nonatomic, strong) FWDCursor *cursor;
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
    self.picture = [[FWDPicture alloc] initWithDecoder:self.decoder];
    self.viewController.picture = self.picture;
    self.cursor = [[FWDCursor alloc] initWithLayer:self.viewController.cursorLayer];
    self.viewController.cursor = self.cursor;
    __weak FWDFrameDecoder *decoder = self.decoder;
    __weak FWDPicture *picture = self.picture;
    __weak FWDCursor *cursor = self.cursor;
    __weak FWDTCPServer *server = self.server;

    self.server.frameHandler = ^(NSData *jpegData, uint32_t frameIndex) {
        [decoder submitFrame:jpegData index:frameIndex];
    };

    if ([FWDPicture isSupported]) {
        self.server.updateHandler = ^BOOL(uint8_t type, NSData *data, uint32_t frameIndex) {
            return [picture handleMessage:type data:data index:frameIndex];
        };
    }

    self.decoder.displayedHandler = ^(uint32_t frameIndex,
                                      NSTimeInterval decodeTime, NSTimeInterval totalTime) {
        [server sendDisplayedFrame:frameIndex decodeTime:decodeTime totalTime:totalTime];
    };

    __weak FWDViewController *viewController = self.viewController;
    self.decoder.sizeHandler = ^(CGSize size) {
        dispatch_async(dispatch_get_main_queue(), ^{
            viewController.videoSize = size;
        });
    };

    self.viewController.layoutHandler = ^{
        [decoder updateLayout];
        [cursor updateLayout];
    };

    self.server.cursorImageHandler = ^(CGImageRef image, CGSize size, CGPoint hotspot) {
        [cursor setImage:image size:size hotspot:hotspot];
    };

    self.server.cursorMoveHandler = ^(CGPoint position, BOOL visible, uint32_t index) {
        [cursor moveTo:position visible:visible index:index];
    };

    self.cursor.displayedHandler = ^(uint32_t index, NSTimeInterval totalTime) {
        [server sendDisplayedCursor:index totalTime:totalTime];
    };

    self.server.sleepHandler = ^(BOOL asleep) {
        if (asleep) [picture reset];
        dispatch_async(dispatch_get_main_queue(), ^{
            viewController.senderAsleep = asleep;
        });
    };

    self.server.disconnectHandler = ^{
        [picture reset];
        [cursor reset];
        dispatch_async(dispatch_get_main_queue(), ^{
            [viewController senderDisconnected];
        });
    };

    [self.server start];

    NSLog(@"[FWDisplay] App launched, TCP server started on port 8765");
    return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    [self.viewController reportOrientation];
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application {
    NSLog(@"[FWDisplay] Memory warning!");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.viewController showLoadingIndicator];
    });
}

@end
