#import <UIKit/UIKit.h>

@class FWDCursor;
@class FWDFrameDecoder;
@class FWDTCPServer;

@interface FWDViewController : UIViewController

// Weak reference to the server for sending touch events
@property (nonatomic, weak) FWDTCPServer *server;

// Weak reference to the decoder, for the picture that is shown during a turn
@property (nonatomic, weak) FWDFrameDecoder *decoder;

// Weak reference to the mouse cursor, to hide it while scrolling
@property (nonatomic, weak) FWDCursor *cursor;

// Full-screen layer for the received frames. It covers the waiting label, which
// shows whenever the layer is empty. May be updated from any thread.
@property (nonatomic, strong, readonly) CALayer *frameLayer;

// Layer for the mouse cursor, on top of the frames. Its superlayer covers just the
// video, without black bars. May be updated from any thread.
@property (nonatomic, strong, readonly) CALayer *cursorLayer;

// Size of the frames in pixels. Only its shape matters: they fill as much of the
// screen as they can.
@property (nonatomic, assign) CGSize videoSize;

// Called after the layers have changed size, for example because the iPad was turned,
// and once that is on the screen.
@property (nonatomic, copy) void (^layoutHandler)(void);

// Tell the sender whether the app is in portrait or landscape.
- (void)reportOrientation;

// Whether the Mac is locked or has turned its displays off. The screen is black then.
@property (nonatomic, assign) BOOL senderAsleep;

// Call when the sender is gone.
- (void)senderDisconnected;

- (void)showLoadingIndicator;
- (void)hideLoadingIndicator;

@end
