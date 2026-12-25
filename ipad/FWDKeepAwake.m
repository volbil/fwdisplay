#import "FWDKeepAwake.h"
#import <UIKit/UIKit.h>

static const NSTimeInterval kAwayDuration = 10 * 60;

@implementation FWDKeepAwake {
    NSTimer *_awayTimer;    // while nothing is shown and the iPad is still kept awake
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [self restart];
    }
    return self;
}

- (void)setShowing:(BOOL)showing {
    if (showing == _showing) return;
    _showing = showing;
    [self restart];
}

- (void)restart {
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    [_awayTimer invalidate];
    _awayTimer = nil;
    if (self.showing) return;
    _awayTimer = [NSTimer scheduledTimerWithTimeInterval:kAwayDuration
                                                  target:self
                                                selector:@selector(allowSleep)
                                                userInfo:nil
                                                 repeats:NO];
}

- (void)allowSleep {
    _awayTimer = nil;
    [UIApplication sharedApplication].idleTimerDisabled = NO;
    NSLog(@"[FWDisplay] Nothing from the Mac for a while, letting the iPad sleep");
}

@end
