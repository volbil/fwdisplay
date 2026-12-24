#import <UIKit/UIKit.h>

@class FWDCursor;
@class FWDTCPServer;

// Turns fingers on the screen into mouse input for the sender:
//   one finger: click, double-click, drag
//   two fingers: tap for a right click, move to scroll
// Main thread only.
@interface FWDTouchInput : NSObject

// Weak reference to the server for sending the events
@property (nonatomic, weak) FWDTCPServer *server;

// Weak reference to the cursor, which is hidden while scrolling
@property (nonatomic, weak) FWDCursor *cursor;

// Where the video is in the view. A finger that lands next to it can't click.
@property (nonatomic, assign) CGRect videoFrame;

// NO: ignore fingers that land from now on, and let go of what the others hold.
// Default is YES.
@property (nonatomic, assign) BOOL enabled;

- (instancetype)initWithView:(UIView *)view;

// Pass on every touch in the view.
- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event;
- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event;
- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event;
- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event;

@end
