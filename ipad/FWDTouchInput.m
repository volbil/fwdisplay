#import "FWDTouchInput.h"
#import "FWDCursor.h"
#import "FWDTCPServer.h"
#import <QuartzCore/QuartzCore.h>

// Touch phases matching the wire protocol
enum {
    FWDTouchPhaseBegan      = 0,
    FWDTouchPhaseMoved      = 1,
    FWDTouchPhaseEnded      = 2,
    FWDTouchPhaseCancelled  = 3,
    FWDTouchPhaseRightClick = 4,
    FWDTouchPhaseScroll     = 5,
};

// Two fingers never land at exactly the same time. So the first one only presses the
// mouse button after this long, or once it moves or is lifted.
static const NSTimeInterval kPressDelay = 0.08;
// Two fingers that stay longer than this are not a tap
static const NSTimeInterval kTapDuration = 0.5;
// Fingers tremble. Moving less than this, in points, is not a drag or scrolling.
static const CGFloat kMoveDistance = 8;
// If the distance between two fingers changes by more, they are not a tap either
static const CGFloat kPinchDistance = 24;

// Speed is averaged over about this long
static const NSTimeInterval kSpeedTime = 0.04;
// How much speed is left after each ms of scrolling on, the same as in iOS
static const double kCoastRate = 0.998;
static const CGFloat kMinCoastSpeed = 20;  // points per second

typedef enum {
    FWDTouchStateIdle,
    FWDTouchStateWaiting,     // one finger, which has not pressed the button yet
    FWDTouchStatePressed,     // the first finger holds the button
    FWDTouchStateTwoFingers,  // tap or scrolling, not known yet
    FWDTouchStateScrolling,
    FWDTouchStateIgnoring,    // until all fingers are lifted
} FWDTouchState;

static CGFloat distance(CGPoint a, CGPoint b) {
    return hypot(a.x - b.x, a.y - b.y);
}

@implementation FWDTouchInput {
    __weak UIView *_view;
    NSMutableArray *_fingers;    // UITouch, in the order they landed
    FWDTouchState _state;
    CGPoint _start;              // where the finger landed, or the middle of two
    NSTimeInterval _startTime;
    CGFloat _startSpread;        // between two fingers
    BOOL _canPress;
    BOOL _dragging;              // moved far enough while pressed
    NSTimer *_pressTimer;

    // Scrolling
    BOOL _onlyX, _onlyY;
    CGPoint _last;               // where the fingers were
    NSTimeInterval _lastTime;
    CGPoint _speed;              // points per second
    NSTimer *_coastTimer;        // scrolls on after the fingers are lifted
}

- (instancetype)initWithView:(UIView *)view {
    self = [super init];
    if (self) {
        _view = view;
        _fingers = [NSMutableArray array];
        _enabled = YES;
    }
    return self;
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    if (!enabled) [self cancel];
}

#pragma mark - Fingers

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    BOOL wasCoasting = (_coastTimer != nil);
    [self stopCoasting];

    // Nothing else is touching the screen: forget fingers that iOS never said were lifted
    if ([event allTouches].count == touches.count) {
        [self cancel];
        [_fingers removeAllObjects];
        _state = FWDTouchStateIdle;
    }
    [_fingers addObjectsFromArray:touches.allObjects];
    NSUInteger count = _fingers.count;

    switch (_state) {
        case FWDTouchStateIdle:
        case FWDTouchStateWaiting:
            [self stopWaiting];
            _start = [self center];
            _startTime = CACurrentMediaTime();
            _dragging = NO;
            if (!self.enabled || count > 2) {
                _state = FWDTouchStateIgnoring;
            } else if (count == 2) {
                _startSpread = [self spread];
                _state = FWDTouchStateTwoFingers;
            } else {
                // A finger that stops the scrolling should not click as well
                _canPress = !wasCoasting && CGRectContainsPoint(self.videoFrame, _start);
                _state = FWDTouchStateWaiting;
                if (_canPress) {
                    _pressTimer = [NSTimer scheduledTimerWithTimeInterval:kPressDelay
                                                                   target:self
                                                                 selector:@selector(press)
                                                                 userInfo:nil
                                                                  repeats:NO];
                }
            }
            break;

        case FWDTouchStateTwoFingers:
        case FWDTouchStateScrolling:
            _state = FWDTouchStateIgnoring;
            break;

        case FWDTouchStatePressed:
        case FWDTouchStateIgnoring:
            break;
    }
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    CGPoint center = [self center];
    BOOL farEnough = distance(center, _start) >= kMoveDistance;

    if (_state == FWDTouchStateWaiting && _canPress && farEnough) [self press];

    if (_state == FWDTouchStatePressed) {
        // Hold still while other fingers are down
        if (_fingers.count > 1 || !(_dragging || farEnough)) return;
        _dragging = YES;
        [self sendPhase:FWDTouchPhaseMoved at:center];
        return;
    }

    if (_state == FWDTouchStateTwoFingers) {
        if (farEnough) {
            [self startScrollingTowards:center];
        } else if (fabs([self spread] - _startSpread) > kPinchDistance) {
            _state = FWDTouchStateIgnoring;
        }
    }
    if (_state == FWDTouchStateScrolling) [self scrollTo:center];
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    UITouch *first = _fingers.firstObject;
    [_fingers removeObjectsInArray:touches.allObjects];

    switch (_state) {
        case FWDTouchStateWaiting:
            [self stopWaiting];
            if (_canPress) {
                [self press];
                [self sendPhase:FWDTouchPhaseEnded at:_start];
            }
            _state = FWDTouchStateIgnoring;
            break;

        case FWDTouchStatePressed:
            // Always release the button, no matter how many fingers are down by now
            if (![touches containsObject:first]) break;
            [self sendPhase:FWDTouchPhaseEnded
                         at:_dragging ? [first locationInView:_view] : _start];
            _state = FWDTouchStateIgnoring;
            break;

        case FWDTouchStateTwoFingers:
            if (CACurrentMediaTime() - _startTime < kTapDuration) {
                [self sendPhase:FWDTouchPhaseRightClick at:_start];
            }
            _state = FWDTouchStateIgnoring;
            break;

        case FWDTouchStateScrolling:
            [self startCoasting];
            _state = FWDTouchStateIgnoring;
            break;

        case FWDTouchStateIdle:
        case FWDTouchStateIgnoring:
            break;
    }
    if (_fingers.count == 0) _state = FWDTouchStateIdle;
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [self cancel];
    [_fingers removeObjectsInArray:touches.allObjects];
    if (_fingers.count == 0) _state = FWDTouchStateIdle;
}

// Let go of everything. Fingers that are still down are ignored.
- (void)cancel {
    [self stopWaiting];
    [self stopCoasting];
    if (_state == FWDTouchStatePressed) {
        [self sendPhase:FWDTouchPhaseCancelled at:[_fingers.firstObject locationInView:_view]];
    }
    if (_state != FWDTouchStateIdle) _state = FWDTouchStateIgnoring;
}

// The middle of all fingers
- (CGPoint)center {
    CGPoint sum = CGPointZero;
    for (UITouch *finger in _fingers) {
        CGPoint p = [finger locationInView:_view];
        sum.x += p.x;
        sum.y += p.y;
    }
    NSUInteger count = MAX(_fingers.count, 1);
    return CGPointMake(sum.x / count, sum.y / count);
}

- (CGFloat)spread {
    return distance([_fingers.firstObject locationInView:_view],
                    [_fingers.lastObject locationInView:_view]);
}

#pragma mark - Pressing

- (void)press {
    [self stopWaiting];
    _state = FWDTouchStatePressed;
    [self sendPhase:FWDTouchPhaseBegan at:_start];
}

- (void)stopWaiting {
    [_pressTimer invalidate];
    _pressTimer = nil;
}

#pragma mark - Scrolling

- (void)startScrollingTowards:(CGPoint)center {
    _state = FWDTouchStateScrolling;
    // Nobody moves their fingers exactly straight
    CGFloat dx = fabs(center.x - _start.x), dy = fabs(center.y - _start.y);
    _onlyX = dx > 2 * dy;
    _onlyY = dy > 2 * dx;
    _last = _start;
    _lastTime = _startTime;
    _speed = CGPointZero;
    // The Mac scrolls what is under the mouse cursor. Nobody wants to see it there.
    [self.cursor hideAt:[self positionInVideo:_start]];
    [self sendPhase:FWDTouchPhaseMoved at:_start];
}

- (void)scrollTo:(CGPoint)center {
    CGPoint delta = CGPointMake(_onlyY ? 0 : center.x - _last.x, _onlyX ? 0 : center.y - _last.y);
    [self fadeSpeed];
    _speed.x += delta.x / kSpeedTime;
    _speed.y += delta.y / kSpeedTime;
    _last = center;
    [self sendScroll:delta];
}

// Older movements count less and less
- (void)fadeSpeed {
    NSTimeInterval now = CACurrentMediaTime();
    double left = exp(-(now - _lastTime) / kSpeedTime);
    _speed.x *= left;
    _speed.y *= left;
    _lastTime = now;
}

- (void)startCoasting {
    [self fadeSpeed];
    if (hypot(_speed.x, _speed.y) < kMinCoastSpeed) return;
    _coastTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60
                                                   target:self
                                                 selector:@selector(coast)
                                                 userInfo:nil
                                                  repeats:YES];
}

- (void)coast {
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval elapsed = now - _lastTime;
    _lastTime = now;
    [self sendScroll:CGPointMake(_speed.x * elapsed, _speed.y * elapsed)];

    double left = pow(kCoastRate, elapsed * 1000);
    _speed.x *= left;
    _speed.y *= left;
    if (hypot(_speed.x, _speed.y) < kMinCoastSpeed) [self stopCoasting];
}

- (void)stopCoasting {
    [_coastTimer invalidate];
    _coastTimer = nil;
}

#pragma mark - Sending

// As fractions of the video, from 0 to 1
- (CGPoint)positionInVideo:(CGPoint)point {
    CGRect video = self.videoFrame;
    if (video.size.width <= 0 || video.size.height <= 0) return CGPointZero;

    CGFloat x = (point.x - video.origin.x) / video.size.width;
    CGFloat y = (point.y - video.origin.y) / video.size.height;
    return CGPointMake(MIN(MAX(x, 0), 1), MIN(MAX(y, 0), 1));
}

- (void)sendPhase:(uint8_t)phase at:(CGPoint)point {
    CGRect video = self.videoFrame;
    if (video.size.width <= 0 || video.size.height <= 0) return;

    CGPoint position = [self positionInVideo:point];
    [self.server sendTouchWithPhase:phase x:position.x y:position.y];
}

- (void)sendScroll:(CGPoint)delta {
    CGRect video = self.videoFrame;
    if (video.size.width <= 0 || video.size.height <= 0) return;

    [self.server sendTouchWithPhase:FWDTouchPhaseScroll
                                  x:delta.x / video.size.width
                                  y:delta.y / video.size.height];
}

@end
