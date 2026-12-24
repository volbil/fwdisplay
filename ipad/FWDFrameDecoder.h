#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@class CALayer;

// Called after a frame has been displayed, on a background queue. Can be called for
// two frames at the same time.
// decodeTime covers decoding and handing the frame to the display, which happen
// together. totalTime runs from the frame being received to it being displayed.
typedef void (^FWDDisplayedHandler)(uint32_t frameIndex,
                                    NSTimeInterval decodeTime,
                                    NSTimeInterval totalTime);

// Called on a background queue when the frames shown have a different size than before,
// in pixels, and for the first one. Never for two frames at the same time.
typedef void (^FWDFrameSizeHandler)(CGSize size);

// Pixels that are ready to be shown. They must not change while there is a reference
// to this object.
@protocol FWDPixels <NSObject>
@property (nonatomic, readonly) id layerContents;
@property (nonatomic, readonly) CGSize size;
@end

// Thread-safe
@interface FWDJPEG : NSObject

// Where it goes, in fractions of the frame
@property (nonatomic, readonly) CGRect rect;
// NULL if the data is broken. Not decoded yet: that happens when it is shown.
@property (nonatomic, readonly) CGImageRef image;

// data must not change after this call
- (instancetype)initWithData:(NSData *)data rect:(CGRect)rect;

// A smaller copy, which takes much less time than scaling the image
- (CGImageRef)newImageWithMaxSize:(size_t)maxSize CF_RETURNS_RETAINED;

@end

// Pixels, a JPEG, or pixels with a JPEG on top of a part of them
@interface FWDFrame : NSObject
@property (nonatomic, readonly) id<FWDPixels> pixels;
@property (nonatomic, readonly) FWDJPEG *jpeg;
@end

// Decodes frames and shows them in a layer, all on its own queues, so neither the
// network reader nor the main thread waits for it. Works on up to two frames at
// once. If they arrive faster than they can be shown, only the newest one is kept.
// Everything in a frame appears on the screen at the same time.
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

// A frame that is one JPEG. jpegData must not change after this call. Thread-safe.
- (void)submitFrame:(NSData *)jpegData index:(uint32_t)frameIndex;

// The same with pixels. jpeg goes on top of them, and is nil if there is none. If it is
// the same object as in the previous frame, it is not decoded again. Thread-safe.
- (void)submitPixels:(id<FWDPixels>)pixels
                jpeg:(FWDJPEG *)jpeg
               index:(uint32_t)frameIndex
          receivedAt:(NSTimeInterval)receivedAt;

// The frame on the screen, or nil if there is none. Thread-safe.
- (FWDFrame *)shownFrame;

// Drop every frame that has not been displayed yet and clear the layer.
// Thread-safe.
- (void)reset;

@end
