#import "FWDFrameDecoder.h"
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

@implementation FWDFrameDecoder {
    dispatch_queue_t _decodeQueue;

    // Only used on _decodeQueue
    CALayer *_layer;
    NSUInteger _shownGeneration;

    // Guarded by @synchronized(self)
    NSData *_pendingData;
    uint32_t _pendingIndex;
    NSTimeInterval _pendingSubmittedAt;
    BOOL _decoding;
    NSUInteger _generation;     // bumped by reset
}

- (instancetype)initWithLayer:(CALayer *)layer {
    self = [super init];
    if (self) {
        _layer = layer;
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _decodeQueue = dispatch_queue_create("com.fwdisplay.decode", attr);
    }
    return self;
}

- (void)submitFrame:(NSData *)jpegData index:(uint32_t)frameIndex {
    @synchronized(self) {
        _pendingData = jpegData;
        _pendingIndex = frameIndex;
        _pendingSubmittedAt = CACurrentMediaTime();
        if (_decoding) return;
        _decoding = YES;
    }
    dispatch_async(_decodeQueue, ^{
        [self showPendingFrames];
    });
}

- (void)reset {
    @synchronized(self) {
        _pendingData = nil;
        _generation++;
    }
    dispatch_async(_decodeQueue, ^{
        NSUInteger generation;
        @synchronized(self) {
            generation = self->_generation;
        }
        // Keep a frame that was submitted and shown after the reset
        if (self->_shownGeneration != generation) {
            [self showImage:NULL];
        }
    });
}

- (void)showPendingFrames {
    while (YES) {
        @autoreleasepool {
            NSData *data;
            uint32_t index;
            NSTimeInterval submittedAt;
            @synchronized(self) {
                if (!_pendingData) {
                    _decoding = NO;
                    return;
                }
                data = _pendingData;
                index = _pendingIndex;
                submittedAt = _pendingSubmittedAt;
                _shownGeneration = _generation;
                _pendingData = nil;
            }

            NSTimeInterval start = CACurrentMediaTime();
            CGImageRef image = [self newImageFromJPEG:data];
            if (!image) {
                NSLog(@"[FWDisplay] Could not decode frame %u", index);
                continue;
            }
            [self showImage:image];
            CGImageRelease(image);

            NSTimeInterval now = CACurrentMediaTime();
            FWDDisplayedHandler handler = self.displayedHandler;
            if (handler) {
                handler(index, now - start, now - submittedAt);
            }
        }
    }
}

// The image is not decoded here but by Core Animation, in showImage:. On an iPad 2
// that takes 18 ms in total. Decoding here first, with
// kCGImageSourceShouldCacheImmediately, takes a slower path: 50 ms in total.
- (CGImageRef)newImageFromJPEG:(NSData *)data CF_RETURNS_RETAINED {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return NULL;
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    return image;
}

- (void)showImage:(CGImageRef)image {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _layer.contents = (__bridge id)image;
    [CATransaction commit];
    // This queue has no run loop to do it: decode and pass on to the display now
    [CATransaction flush];
}

@end
