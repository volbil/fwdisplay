#import "FWDFrameDecoder.h"
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

// Showing a frame takes an iPad 2 20 ms, longer than the 17 ms between frames. But
// the hardware decoder is only busy for some 14 ms of that, so the next frame can
// start before the previous one is done. More than two at once would just queue up.
enum { kWorkers = 2 };

@implementation FWDFrameDecoder {
    CALayer *_layer;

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

    // Guarded by @synchronized(_layer), as is the zPosition of the frame layers
    uint64_t _shownSequence;    // newest frame shown
    int _topWorker;             // whose layer is in front
}

- (instancetype)initWithLayer:(CALayer *)layer {
    self = [super init];
    if (self) {
        _layer = layer;
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        for (int i = 0; i < kWorkers; i++) {
            _queues[i] = dispatch_queue_create("com.fwdisplay.decode", attr);
            _frameLayers[i] = [CALayer layer];
            _frameLayers[i].zPosition = (i == _topWorker) ? 1 : 0;
            [_layer addSublayer:_frameLayers[i]];
        }
    }
    return self;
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
    for (int i = 0; i < kWorkers; i++) {
        dispatch_async(_queues[i], ^{
            // Keep a frame that was submitted and shown after the reset
            if ([self wasReset:self->_layerSequence[i]]) {
                [self setImage:NULL worker:i];
            }
        });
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
            CGImageRelease(image);
            if (![self bringToFront:worker sequence:sequence]) continue;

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
    CGRect frame = _layer.bounds;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!CGRectEqualToRect(layer.frame, frame)) layer.frame = frame;
    layer.contents = (__bridge id)image;
    [CATransaction commit];
    // This queue has no run loop to do it: decode and pass on to the display now
    [CATransaction flush];
}

// Returns NO if a newer frame is shown already. That stays in front.
- (BOOL)bringToFront:(int)worker sequence:(uint64_t)sequence {
    @synchronized(_layer) {
        if (sequence < _shownSequence) return NO;
        _shownSequence = sequence;
        if (_topWorker != worker) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            _frameLayers[_topWorker].zPosition = 0;
            _frameLayers[worker].zPosition = 1;
            [CATransaction commit];
            [CATransaction flush];
            _topWorker = worker;
        }
        return YES;
    }
}

@end
