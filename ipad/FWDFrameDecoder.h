#import <Foundation/Foundation.h>

@class CALayer;

// Called on a background queue after a frame has been displayed.
// decodeTime covers decoding and handing the frame to the display, which happen
// together. totalTime runs from the frame being submitted to it being displayed.
typedef void (^FWDDisplayedHandler)(uint32_t frameIndex,
                                    NSTimeInterval decodeTime,
                                    NSTimeInterval totalTime);

// Decodes frames and shows them in a layer, all on its own queue, so neither the
// network reader nor the main thread waits for it. If frames arrive faster than
// they can be shown, only the newest one is kept.
@interface FWDFrameDecoder : NSObject

@property (nonatomic, copy) FWDDisplayedHandler displayedHandler;

// layer must not be the backing layer of a view: those are main thread only.
- (instancetype)initWithLayer:(CALayer *)layer;

// jpegData must not change after this call. Thread-safe.
- (void)submitFrame:(NSData *)jpegData index:(uint32_t)frameIndex;

// Drop every frame that has not been displayed yet and clear the layer.
// Thread-safe.
- (void)reset;

@end
