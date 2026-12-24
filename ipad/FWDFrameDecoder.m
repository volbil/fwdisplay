#import "FWDFrameDecoder.h"
#import <Accelerate/Accelerate.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

// Showing a frame takes an iPad 2 20 ms, longer than the 17 ms between frames. But
// the hardware decoder is only busy for some 14 ms of that, so the next frame can
// start before the previous one is done. More than two at once would just queue up.
enum { kWorkers = 2 };

// Long side of a blurred frame in pixels, and over how many of them each one is
// smeared (must be odd). Scaling it up to the screen does the rest of the blurring.
enum { kBlurredSize = 128, kBlurWidth = 19 };

@implementation FWDFrameDecoder {
    CALayer *_layer;
    CGColorRef _black;

    // Each worker has a queue and a layer of its own, only used on that queue
    dispatch_queue_t _queues[kWorkers];
    CALayer *_frameLayers[kWorkers];
    uint64_t _layerSequence[kWorkers];  // frame in the layer

    // Guarded by @synchronized(self)
    NSData *_pendingData;
    uint32_t _pendingIndex;
    NSTimeInterval _pendingSubmittedAt;
    BOOL _busy[kWorkers];
    uint64_t _sequence;         // counts submitted frames, on all connections
    uint64_t _resetSequence;    // frames up to this one must not be shown any more
    CGRect _frame;              // of the frame layers

    // Guarded by @synchronized(_layer), as is the zPosition of the frame layers
    uint64_t _shownSequence;    // newest frame shown
    int _topWorker;             // whose layer is in front
    CGSize _shownSize;          // of that frame, in pixels
    NSData *_shownData;         // that frame as a JPEG
    CGImageRef _shownImage;     // and as an image
}

- (instancetype)initWithLayer:(CALayer *)layer {
    self = [super init];
    if (self) {
        _layer = layer;
        _frame = layer.bounds;
        CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
        _black = CGColorCreate(colorSpace, (CGFloat[]){ 0, 0, 0, 1 });
        CGColorSpaceRelease(colorSpace);
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        for (int i = 0; i < kWorkers; i++) {
            _queues[i] = dispatch_queue_create("com.fwdisplay.decode", attr);
            _frameLayers[i] = [CALayer layer];
            _frameLayers[i].zPosition = (i == _topWorker) ? 1 : 0;
            _frameLayers[i].contentsGravity = kCAGravityResizeAspect;
            [_layer addSublayer:_frameLayers[i]];
        }
    }
    return self;
}

- (void)dealloc {
    CGColorRelease(_black);
    CGImageRelease(_shownImage);
}

- (void)submitFrame:(NSData *)jpegData index:(uint32_t)frameIndex {
    int worker = 0;
    @synchronized(self) {
        _sequence++;
        _pendingData = jpegData;
        _pendingIndex = frameIndex;
        _pendingSubmittedAt = CACurrentMediaTime();
        while (worker < kWorkers && _busy[worker]) worker++;
        if (worker == kWorkers) return;  // the first one to finish takes it
        _busy[worker] = YES;
    }
    dispatch_async(_queues[worker], ^{
        [self showPendingFramesWithWorker:worker];
    });
}

- (void)reset {
    @synchronized(self) {
        _pendingData = nil;
        _resetSequence = _sequence;
    }
    @synchronized(_layer) {
        if ([self wasReset:_shownSequence]) {
            _shownData = nil;
            CGImageRelease(_shownImage);
            _shownImage = NULL;
        }
    }
    for (int i = 0; i < kWorkers; i++) {
        dispatch_async(_queues[i], ^{
            // Keep a frame that was submitted and shown after the reset
            if ([self wasReset:self->_layerSequence[i]]) {
                [self setImage:NULL worker:i];
            }
        });
    }
}

- (void)updateLayout {
    @synchronized(self) {
        _frame = _layer.bounds;
    }
    for (int i = 0; i < kWorkers; i++) {
        dispatch_async(_queues[i], ^{
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            self->_frameLayers[i].frame = [self currentFrame];
            [CATransaction commit];
            [CATransaction flush];
        });
    }
}

- (CGRect)currentFrame {
    @synchronized(self) {
        return _frame;
    }
}

- (BOOL)wasReset:(uint64_t)sequence {
    @synchronized(self) {
        return sequence <= _resetSequence;
    }
}

- (void)showPendingFramesWithWorker:(int)worker {
    while (YES) {
        @autoreleasepool {
            NSData *data;
            uint32_t index;
            NSTimeInterval submittedAt;
            uint64_t sequence;
            @synchronized(self) {
                if (!_pendingData) {
                    _busy[worker] = NO;
                    return;
                }
                data = _pendingData;
                index = _pendingIndex;
                submittedAt = _pendingSubmittedAt;
                sequence = _sequence;
                _pendingData = nil;
            }

            NSTimeInterval start = CACurrentMediaTime();
            CGImageRef image = [self newImageFromJPEG:data];
            if (!image) {
                NSLog(@"[FWDisplay] Could not decode frame %u", index);
                continue;
            }
            _layerSequence[worker] = sequence;
            [self setImage:image worker:worker];
            BOOL isNewest = [self bringToFront:worker sequence:sequence image:image data:data];
            CGImageRelease(image);
            if (!isNewest) continue;

            NSTimeInterval now = CACurrentMediaTime();
            FWDDisplayedHandler handler = self.displayedHandler;
            if (handler && ![self wasReset:sequence]) {
                handler(index, now - start, now - submittedAt);
            }
        }
    }
}

// The image is not decoded here but by Core Animation, in setImage:worker:. On an
// iPad 2 that takes 20 ms in total. Decoding here first, with
// kCGImageSourceShouldCacheImmediately, takes a slower path: 50 ms in total.
- (CGImageRef)newImageFromJPEG:(NSData *)data CF_RETURNS_RETAINED {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return NULL;
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    return image;
}

- (void)setImage:(CGImageRef)image worker:(int)worker {
    CALayer *layer = _frameLayers[worker];
    CGRect frame = [self currentFrame];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!CGRectEqualToRect(layer.frame, frame)) layer.frame = frame;
    layer.contents = (__bridge id)image;
    // For the bars, or the previous frame would show there. Without an image the
    // layer has to be clear: there is a label below it.
    layer.backgroundColor = image ? _black : NULL;
    [CATransaction commit];
    // This queue has no run loop to do it: decode and pass on to the display now
    [CATransaction flush];
}

// Returns NO if a newer frame is shown already. That stays in front.
- (BOOL)bringToFront:(int)worker
            sequence:(uint64_t)sequence
               image:(CGImageRef)image
                data:(NSData *)data {
    CGSize size = CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image));
    @synchronized(_layer) {
        if (sequence < _shownSequence) return NO;
        _shownSequence = sequence;
        _shownData = data;
        CGImageRetain(image);
        CGImageRelease(_shownImage);
        _shownImage = image;
        if (_topWorker != worker) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            _frameLayers[_topWorker].zPosition = 0;
            _frameLayers[worker].zPosition = 1;
            [CATransaction commit];
            [CATransaction flush];
            _topWorker = worker;
        }
        if (!CGSizeEqualToSize(size, _shownSize)) {
            _shownSize = size;
            FWDFrameSizeHandler handler = self.sizeHandler;
            if (handler) handler(size);
        }
        return YES;
    }
}

- (CGImageRef)copyShownFrame {
    @synchronized(_layer) {
        return [self wasReset:_shownSequence] ? NULL : CGImageRetain(_shownImage);
    }
}

- (void)blurShownFrame:(void (^)(CGImageRef image))handler {
    NSData *data;
    @synchronized(_layer) {
        data = [self wasReset:_shownSequence] ? nil : _shownData;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        CGImageRef image = data ? [self newBlurredImageFromJPEG:data] : NULL;
        handler(image);
        CGImageRelease(image);
    });
}

- (CGImageRef)newBlurredImageFromJPEG:(NSData *)data CF_RETURNS_RETAINED {
    // Much faster than decoding the whole frame: a JPEG can be decoded in a smaller size
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return NULL;
    CGImageRef small = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
        (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @(kBlurredSize),
    });
    CFRelease(source);
    if (!small) return NULL;

    size_t width = CGImageGetWidth(small), height = CGImageGetHeight(small);
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo info = kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst;
    CGContextRef sharp = CGBitmapContextCreate(NULL, width, height, 8, 0, colorSpace, info);
    CGContextRef blurred = CGBitmapContextCreate(NULL, width, height, 8, 0, colorSpace, info);
    CGColorSpaceRelease(colorSpace);
    CGImageRef result = NULL;
    if (sharp && blurred) {
        CGContextDrawImage(sharp, CGRectMake(0, 0, width, height), small);
        vImage_Buffer from = { CGBitmapContextGetData(sharp), height, width,
                               CGBitmapContextGetBytesPerRow(sharp) };
        vImage_Buffer to = { CGBitmapContextGetData(blurred), height, width,
                             CGBitmapContextGetBytesPerRow(blurred) };
        if (vImageTentConvolve_ARGB8888(&from, &to, NULL, 0, 0, kBlurWidth, kBlurWidth,
                                        NULL, kvImageEdgeExtend) == kvImageNoError) {
            result = CGBitmapContextCreateImage(blurred);
        }
    }
    CGContextRelease(sharp);
    CGContextRelease(blurred);
    CGImageRelease(small);
    return result;
}

@end
