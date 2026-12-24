#import <UIKit/UIKit.h>

@class FWDTCPServer;

@interface FWDViewController : UIViewController

// Weak reference to the server for sending touch events
@property (nonatomic, weak) FWDTCPServer *server;

// Full-screen layer for the received frames. It covers the waiting label, which
// shows whenever the layer is empty. May be updated from any thread.
@property (nonatomic, strong, readonly) CALayer *frameLayer;

// Layer for the mouse cursor, on top of the frames. May be updated from any thread.
@property (nonatomic, strong, readonly) CALayer *cursorLayer;

- (void)showLoadingIndicator;
- (void)hideLoadingIndicator;

@end
