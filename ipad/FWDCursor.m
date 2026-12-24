#import "FWDCursor.h"
#import <QuartzCore/QuartzCore.h>

// The sender takes a moment to move the cursor to where it was hidden
static const NSTimeInterval kArrivalTime = 0.3;
// Being this close to that place, in points, is not moving away from it
static const CGFloat kSamePlace = 3;

@implementation FWDCursor {
    dispatch_queue_t _queue;

    // Only used on _queue
    CALayer *_layer;
    CGSize _videoSize;          // on the screen
    CGSize _size;
    CGPoint _hotspot;
    CGPoint _position;
    BOOL _visible;
    BOOL _hidden;               // by hideAt:
    CGPoint _hiddenPosition;
    NSTimeInterval _hiddenAt;

    // Guarded by @synchronized(self)
    BOOL _pending;
    CGPoint _pendingPosition;
    BOOL _pendingVisible;
    uint32_t _pendingIndex;     // 0 = don't confirm
    NSTimeInterval _pendingSubmittedAt;
}

- (instancetype)initWithLayer:(CALayer *)layer {
    self = [super init];
    if (self) {
        _layer = layer;
        _layer.hidden = YES;
        _videoSize = layer.superlayer.bounds.size;
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _queue = dispatch_queue_create("com.fwdisplay.cursor", attr);
    }
    return self;
}

- (void)setImage:(CGImageRef)image size:(CGSize)size hotspot:(CGPoint)hotspot {
    id contents = (__bridge id)image;
    dispatch_async(_queue, ^{
        self->_size = size;
        self->_hotspot = hotspot;
        [self updateLayerWithImage:contents];
    });
}

- (void)moveTo:(CGPoint)position visible:(BOOL)visible index:(uint32_t)index {
    @synchronized(self) {
        _pendingPosition = position;
        _pendingVisible = visible;
        _pendingIndex = index;
        _pendingSubmittedAt = CACurrentMediaTime();
        if (_pending) return;
        _pending = YES;
    }
    dispatch_async(_queue, ^{
        [self showPendingPosition];
    });
}

- (void)hideAt:(CGPoint)position {
    dispatch_async(_queue, ^{
        self->_hidden = YES;
        self->_hiddenPosition = position;
        self->_hiddenAt = CACurrentMediaTime();
        [self updateLayerWithImage:nil];
    });
}

- (void)updateLayout {
    CGSize videoSize = _layer.superlayer.bounds.size;
    dispatch_async(_queue, ^{
        self->_videoSize = videoSize;
        [self updateLayerWithImage:nil];
    });
}

- (void)reset {
    [self moveTo:CGPointZero visible:NO index:0];
}

- (void)showPendingPosition {
    uint32_t index;
    NSTimeInterval submittedAt;
    @synchronized(self) {
        _position = _pendingPosition;
        _visible = _pendingVisible;
        index = _pendingIndex;
        submittedAt = _pendingSubmittedAt;
        _pending = NO;
    }
    if (_hidden && CACurrentMediaTime() - _hiddenAt > kArrivalTime &&
        hypot((_position.x - _hiddenPosition.x) * _videoSize.width,
              (_position.y - _hiddenPosition.y) * _videoSize.height) > kSamePlace) {
        _hidden = NO;
    }
    [self updateLayerWithImage:nil];

    FWDCursorDisplayedHandler handler = self.displayedHandler;
    if (handler && index > 0) {
        handler(index, CACurrentMediaTime() - submittedAt);
    }
}

// image: nil to keep the current one
- (void)updateLayerWithImage:(id)image {
    CGSize video = _videoSize;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (image) _layer.contents = image;
    // Whole points, or the cursor would look blurred
    _layer.frame = CGRectMake(round(_position.x * video.width) - round(_hotspot.x * video.width),
                              round(_position.y * video.height) - round(_hotspot.y * video.height),
                              round(_size.width * video.width),
                              round(_size.height * video.height));
    _layer.hidden = !_visible || _hidden;
    [CATransaction commit];
    // This queue has no run loop to do it
    [CATransaction flush];
}

@end
