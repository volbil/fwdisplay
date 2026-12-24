#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@class CALayer;

// Called after a frame has been displayed, on a background queue. Can be called for
// two frames at the same time.
// decodeTime covers decoding and handing the frame to the display, which happen
// together. totalTime runs from the frame being submitted to it being displayed.
typedef void (^FWDDisplayedHandler)(uint32_t frameIndex,
                                    NSTimeInterval decodeTime,
                                    NSTimeInterval totalTime);

// Called on a background queue when the frames shown have a different size than before,
// in pixels, and for the first one. Never for two frames at the same time.
typedef void (^FWDFrameSizeHandler)(CGSize size);

// Decodes frames and shows them in a layer, all on its own queues, so neither the
// network reader nor the main thread waits for it. Works on up to two frames at
// once. If they arrive faster than they can be shown, only the newest one is kept.
// Frames of another shape than the layer are shown whole, with black bars.
@interface FWDFrameDecoder : NSObject

@property (nonatomic, copy) FWDDisplayedHandler displayedHandler;
@property (nonatomic, copy) FWDFrameSizeHandler sizeHandler;

// The frames are shown in sublayers of layer, with a zPosition of 0 or 1.
// layer must not be the backing layer of a view: those are main thread only.
- (instancetype)initWithLayer:(CALayer *)layer;

// Call after the size of the layer has changed. The frames keep their size until then.
// They change on the screen right away, not with the current transaction.
- (void)updateLayout;

// jpegData must not change after this call. Thread-safe.
- (void)submitFrame:(NSData *)jpegData index:(uint32_t)frameIndex;

// The frame on the screen, or NULL if there is none. Thread-safe.
- (CGImageRef)copyShownFrame CF_RETURNS_RETAINED;

// Makes a tiny blurred copy of that frame, to be scaled up. The handler is called on a
// background queue, with NULL if there is none. Thread-safe.
- (void)blurShownFrame:(void (^)(CGImageRef image))handler;

// Drop every frame that has not been displayed yet and clear the layer.
// Thread-safe.
- (void)reset;

@end
