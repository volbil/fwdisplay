#import "FWDFrameDecoder.h"
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

// Showing a full-screen JPEG takes an iPad 2 20 ms, longer than the 17 ms between frames.
// But the hardware decoder is only busy for some 14 ms of that, so the next frame can
// start before the previous one is done. More than two at once would just queue up.
enum { kWorkers = 2 };

@implementation FWDJPEG {
    NSData *_data;
    CGImageRef _image;
}

- (instancetype)initWithData:(NSData *)data rect:(CGRect)rect {
    self = [super init];
    if (self) {
        _data = data;
        _rect = rect;
    }
    return self;
}

- (void)dealloc {
    CGImageRelease(_image);
}

// The image is not decoded here but by Core Animation, in setFrame:worker:. On an
// iPad 2 that takes 20 ms in total. Decoding here first, with
// kCGImageSourceShouldCacheImmediately, takes a slower path: 50 ms in total.
- (CGImageRef)image {
    @synchronized(self) {
        if (!_image) {
            CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)_data, NULL);
            if (source) {
                _image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
                CFRelease(source);
            }
        }
        return _image;
    }
}

- (CGImageRef)newImageWithMaxSize:(size_t)maxSize {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)_data, NULL);
    if (!source) return NULL;
    CGImageRef small = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
        (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @(maxSize),
    });
    CFRelease(source);
    return small;
}

@end

@interface FWDFrame ()
@property (nonatomic, strong) id<FWDPixels> pixels;
@property (nonatomic, strong) FWDJPEG *jpeg;
@property (nonatomic, assign) uint32_t index;
@property (nonatomic, assign) uint64_t sequence;
@property (nonatomic, assign) NSTimeInterval receivedAt;
@end

@implementation FWDFrame

- (CGSize)size {
    if (self.pixels) return self.pixels.size;
    CGImageRef image = self.jpeg.image;
    return CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image));
}

// Where the JPEG goes in a layer of that size
- (CGRect)jpegRectInSize:(CGSize)whole {
    CGSize picture = self.pixels.size;
    // The layer fits a whole JPEG in by itself
    if (picture.width == 0 || picture.height == 0) {
        return CGRectMake(0, 0, whole.width, whole.height);
    }
    CGRect rect = self.jpeg.rect;
    CGFloat scale = MIN(whole.width / picture.width, whole.height / picture.height);
    CGSize size = CGSizeMake(picture.width * scale, picture.height * scale);
    CGFloat left = (whole.width - size.width) / 2, top = (whole.height - size.height) / 2;
    return CGRectMake(left + rect.origin.x * size.width, top + rect.origin.y * size.height,
                      rect.size.width * size.width, rect.size.height * size.height);
}

@end

@implementation FWDFrameDecoder {
    CALayer *_layer;
    CGColorRef _black;

    // Each worker has a queue and two layers of its own, only used on that queue
    dispatch_queue_t _queues[kWorkers];
    CALayer *_frameLayers[kWorkers];  // for the pixels, fills _layer
    CALayer *_jpegLayers[kWorkers];   // in the frame layer

    // Guarded by @synchronized(self)
    FWDFrame *_pending;
    FWDFrame *_layerFrames[kWorkers]; // what is in the layers of each worker
    BOOL _busy[kWorkers];
    int _topWorker;                   // whose layer is in front
    uint64_t _sequence;               // counts submitted frames, on all connections
    uint64_t _resetSequence;          // frames up to this one must not be shown any more
    CGRect _bounds;                   // of _layer

    // Guarded by @synchronized(_layer), as is the zPosition of the frame layers
    uint64_t _shownSequence;          // newest frame shown
    FWDFrame *_shown;                 // that frame
    CGSize _shownSize;                // its size in pixels, also after a reset
}

- (instancetype)initWithLayer:(CALayer *)layer {
    self = [super init];
    if (self) {
        _layer = layer;
        _bounds = layer.bounds;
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
            _jpegLayers[i] = [CALayer layer];
            _jpegLayers[i].contentsGravity = kCAGravityResizeAspect;
            [_frameLayers[i] addSublayer:_jpegLayers[i]];
            [_layer addSublayer:_frameLayers[i]];
        }
    }
    return self;
}

- (void)dealloc {
    CGColorRelease(_black);
}

- (void)submitFrame:(NSData *)jpegData index:(uint32_t)frameIndex {
    FWDJPEG *jpeg = [[FWDJPEG alloc] initWithData:jpegData rect:CGRectMake(0, 0, 1, 1)];
    [self submitPixels:nil jpeg:jpeg index:frameIndex receivedAt:CACurrentMediaTime()];
}

- (void)submitPixels:(id<FWDPixels>)pixels
                jpeg:(FWDJPEG *)jpeg
               index:(uint32_t)frameIndex
          receivedAt:(NSTimeInterval)receivedAt {
    FWDFrame *frame = [[FWDFrame alloc] init];
    frame.pixels = pixels;
    frame.jpeg = jpeg;
    frame.index = frameIndex;
    frame.receivedAt = receivedAt;
    int worker;
    @synchronized(self) {
        frame.sequence = ++_sequence;
        _pending = frame;
        worker = [self idleWorkerForFrame:frame];
        if (worker < 0) return;  // the first one to finish takes it
        _busy[worker] = YES;
    }
    dispatch_async(_queues[worker], ^{
        [self showPendingFramesWithWorker:worker];
    });
}

// Returns -1 if both are busy
- (int)idleWorkerForFrame:(FWDFrame *)frame {
    int other = (_topWorker + 1) % kWorkers;
    // One that has the same JPEG in its layer does not have to decode it again
    if (frame.jpeg && !_busy[other] && _layerFrames[other].jpeg == frame.jpeg) return other;
    // The layer of this one is in front already
    if (!_busy[_topWorker]) return _topWorker;
    return _busy[other] ? -1 : other;
}

- (void)reset {
    @synchronized(self) {
        _pending = nil;
        _resetSequence = _sequence;
    }
    @synchronized(_layer) {
        if ([self wasReset:_shownSequence]) _shown = nil;
    }
    for (int i = 0; i < kWorkers; i++) {
        dispatch_async(_queues[i], ^{
            // Keep a frame that was submitted and shown after the reset
            FWDFrame *frame = [self frameOfWorker:i];
            if (frame && [self wasReset:frame.sequence]) [self setFrame:nil worker:i];
        });
    }
}

- (void)updateLayout {
    @synchronized(self) {
        _bounds = _layer.bounds;
    }
    for (int i = 0; i < kWorkers; i++) {
        dispatch_async(_queues[i], ^{
            [self setFrame:[self frameOfWorker:i] worker:i];
        });
    }
}

- (BOOL)wasReset:(uint64_t)sequence {
    @synchronized(self) {
        return sequence <= _resetSequence;
    }
}

- (FWDFrame *)frameOfWorker:(int)worker {
    @synchronized(self) {
        return _layerFrames[worker];
    }
}

- (void)showPendingFramesWithWorker:(int)worker {
    while (YES) {
        @autoreleasepool {
            FWDFrame *frame;
            @synchronized(self) {
                frame = _pending;
                _pending = nil;
                if (!frame) {
                    _busy[worker] = NO;
                    return;
                }
            }

            NSTimeInterval start = CACurrentMediaTime();
            if (frame.jpeg && !frame.jpeg.image) {
                NSLog(@"[FWDisplay] Could not decode frame %u", frame.index);
                continue;
            }
            [self setFrame:frame worker:worker];
            if (![self bringToFront:worker frame:frame]) continue;

            NSTimeInterval now = CACurrentMediaTime();
            FWDDisplayedHandler handler = self.displayedHandler;
            if (handler && ![self wasReset:frame.sequence]) {
                handler(frame.index, now - start, now - frame.receivedAt);
            }
        }
    }
}

// Shows the pixels and the JPEG at the same time: if one came later, the edge between
// them would be visible whenever something moves across it. frame is nil to clear both.
- (void)setFrame:(FWDFrame *)frame worker:(int)worker {
    CALayer *layer = _frameLayers[worker], *jpegLayer = _jpegLayers[worker];
    id image = (__bridge id)frame.jpeg.image;
    CGRect bounds;
    @synchronized(self) {
        bounds = _bounds;
    }
    CGRect jpegRect = [frame jpegRectInSize:bounds.size];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!CGRectEqualToRect(layer.frame, bounds)) layer.frame = bounds;
    layer.contents = frame.pixels.layerContents;
    if (image && !CGRectEqualToRect(jpegLayer.frame, jpegRect)) jpegLayer.frame = jpegRect;
    if (jpegLayer.contents != image) jpegLayer.contents = image;
    // For the bars, or the previous frame would show there. Without a frame the layer
    // has to be clear: there is a label below it.
    layer.backgroundColor = frame ? _black : NULL;
    layer.opaque = (frame != nil);
    [CATransaction commit];
    // This queue has no run loop to do it: decode and pass on to the display now
    [CATransaction flush];

    @synchronized(self) {
        _layerFrames[worker] = frame;  // only now the pixels of the previous one are free
    }
}

// Returns NO if a newer frame is shown already. That stays in front.
- (BOOL)bringToFront:(int)worker frame:(FWDFrame *)frame {
    CGSize size = [frame size];
    @synchronized(_layer) {
        if (frame.sequence < _shownSequence) return NO;
        _shownSequence = frame.sequence;
        _shown = frame;
        BOOL isInFront;
        @synchronized(self) {
            isInFront = (_topWorker == worker);
            _topWorker = worker;
        }
        if (!isInFront) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            for (int i = 0; i < kWorkers; i++) {
                _frameLayers[i].zPosition = (i == worker) ? 1 : 0;
            }
            [CATransaction commit];
            [CATransaction flush];
        }
        if (!CGSizeEqualToSize(size, _shownSize)) {
            _shownSize = size;
            FWDFrameSizeHandler handler = self.sizeHandler;
            if (handler) handler(size);
        }
        return YES;
    }
}

- (FWDFrame *)shownFrame {
    @synchronized(_layer) {
        return [self wasReset:_shownSequence] ? nil : _shown;
    }
}

@end
