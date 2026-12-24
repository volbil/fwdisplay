#import "FWDFrameDecoder.h"
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

@implementation FWDFrameDecoder {
    dispatch_queue_t _decodeQueue;

    // Guarded by @synchronized(self)
    NSData *_pendingData;
    uint32_t _pendingIndex;
    NSTimeInterval _pendingReceivedAt;
    BOOL _decoding;
    NSUInteger _generation;     // bumped by reset
}

- (instancetype)init {
    self = [super init];
    if (self) {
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
        _pendingReceivedAt = CACurrentMediaTime();
        if (_decoding) return;
        _decoding = YES;
    }
    dispatch_async(_decodeQueue, ^{
        [self decodePendingFrames];
    });
}

- (void)reset {
    @synchronized(self) {
        _pendingData = nil;
        _generation++;
    }
}

- (void)decodePendingFrames {
    while (YES) {
        @autoreleasepool {
            NSData *data;
            uint32_t index;
            NSTimeInterval receivedAt;
            NSUInteger generation;
            @synchronized(self) {
                if (!_pendingData) {
                    _decoding = NO;
                    return;
                }
                data = _pendingData;
                index = _pendingIndex;
                receivedAt = _pendingReceivedAt;
                generation = _generation;
                _pendingData = nil;
            }

            NSTimeInterval start = CACurrentMediaTime();
            CGImageRef image = [self newImageFromJPEG:data];
            NSTimeInterval decodeTime = CACurrentMediaTime() - start;
            if (!image) {
                NSLog(@"[FWDisplay] Could not decode frame %u", index);
            }

            // Waiting for the main queue means at most one decoded frame exists
            // at a time, and a newer JPEG can still replace the pending one.
            dispatch_sync(dispatch_get_main_queue(), ^{
                BOOL current;
                @synchronized(self) {
                    current = (generation == self->_generation);
                }
                FWDDisplayHandler handler = self.displayHandler;
                if (current && handler) {
                    handler(image, index, receivedAt, decodeTime);
                }
            });
            CGImageRelease(image);
        }
    }
}

- (CGImageRef)newImageFromJPEG:(NSData *)data CF_RETURNS_RETAINED {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return NULL;

    // Without this ImageIO decodes lazily, on the main thread, at first draw
    NSDictionary *options = @{ (__bridge id)kCGImageSourceShouldCacheImmediately : @YES };
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    return image;
}

@end
