#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@class CALayer;

// Called on a background queue after a cursor position has been displayed.
// totalTime runs from the position being submitted to it being displayed.
typedef void (^FWDCursorDisplayedHandler)(uint32_t index, NSTimeInterval totalTime);

// Shows the mouse cursor in a layer on top of the frames, so that moving it does
// not take a new frame. Works on its own queue, like FWDFrameDecoder. If positions
// arrive faster than they can be shown, only the newest one is kept.
// All methods are thread-safe. Positions and sizes are fractions of the video.
@interface FWDCursor : NSObject

@property (nonatomic, copy) FWDCursorDisplayedHandler displayedHandler;

// layer has to be in a superlayer that covers the video, and must not be the
// backing layer of a view: those are main thread only.
- (instancetype)initWithLayer:(CALayer *)layer;

// hotspot is the point within the image that is placed at the cursor position.
- (void)setImage:(CGImageRef)image size:(CGSize)size hotspot:(CGPoint)hotspot;

- (void)moveTo:(CGPoint)position visible:(BOOL)visible index:(uint32_t)index;

// Call after the size of the superlayer has changed.
- (void)updateLayout;

// Hide the cursor until it moves away from this position, for scrolling with fingers:
// the sender moves it below them.
- (void)hideAt:(CGPoint)position;

// Hide the cursor until the next position arrives.
- (void)reset;

@end
