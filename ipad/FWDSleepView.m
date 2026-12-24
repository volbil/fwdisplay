#import "FWDSleepView.h"

static const NSTimeInterval kShowDuration = 5;
static const NSTimeInterval kFadeDuration = 0.3;

@implementation FWDSleepView {
    NSTimer *_showTimer;    // while the screen is shown briefly
    BOOL _active;           // the app is; other ones need the normal brightness
    BOOL _dimmed;
    CGFloat _brightness;    // from before it was dimmed
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor blackColor];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.userInteractionEnabled = NO;
        self.alpha = 0;

        _active = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:self selector:@selector(didBecomeActive)
                       name:UIApplicationDidBecomeActiveNotification object:nil];
        [center addObserver:self selector:@selector(willResignActive)
                       name:UIApplicationWillResignActiveNotification object:nil];
        [center addObserver:self selector:@selector(willResignActive)
                       name:UIApplicationWillTerminateNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)didBecomeActive {
    _active = YES;
    [self update];
}

- (void)willResignActive {
    _active = NO;
    [self update];
}

- (void)setAsleep:(BOOL)asleep {
    if (asleep == _asleep) return;
    _asleep = asleep;
    [self stopShowing];
}

- (void)showScreenBriefly {
    if (!self.asleep) return;
    [_showTimer invalidate];
    _showTimer = [NSTimer scheduledTimerWithTimeInterval:kShowDuration
                                                  target:self
                                                selector:@selector(stopShowing)
                                                userInfo:nil
                                                 repeats:NO];
    [self update];
}

- (void)stopShowing {
    [_showTimer invalidate];
    _showTimer = nil;
    [self update];
}

- (void)update {
    BOOL black = self.asleep && !_showTimer;
    [UIView animateWithDuration:kFadeDuration
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self.alpha = black ? 1 : 0; }
                     completion:nil];

    BOOL dimmed = black && _active;
    if (dimmed == _dimmed) return;
    _dimmed = dimmed;
    UIScreen *screen = [UIScreen mainScreen];
    if (dimmed) _brightness = screen.brightness;
    screen.brightness = dimmed ? 0 : _brightness;
}

@end
