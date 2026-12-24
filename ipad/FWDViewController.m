#import "FWDViewController.h"
#import "FWDFrameDecoder.h"
#import "FWDSleepView.h"
#import "FWDTCPServer.h"
#import "FWDTouchInput.h"
#import <QuartzCore/QuartzCore.h>

// How long to wait for a frame in the new shape after the iPad was turned
static const NSTimeInterval kNewShapeTimeout = 1.5;
static const NSTimeInterval kUncoverDuration = 0.3;

static NSString *const kWaitingText = @"Waiting for connection…";

static BOOL isPortrait(CGSize size) {
    return size.height > size.width;
}

// Where a picture is if it fills the whole screen, like UIViewContentModeScaleAspectFill
static CGRect fillingRect(CGSize picture, CGSize screen) {
    CGFloat scale = MAX(screen.width / picture.width, screen.height / picture.height);
    CGSize size = CGSizeMake(picture.width * scale, picture.height * scale);
    return CGRectMake((screen.width - size.width) / 2, (screen.height - size.height) / 2,
                      size.width, size.height);
}

@interface FWDViewController ()
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) NSTimer *spinnerTimer;
// Covers the video on the screen, without the black bars
@property (nonatomic, strong) CALayer *videoLayer;
@property (nonatomic, strong) FWDTouchInput *touchInput;
// Turns that iOS is still animating
@property (nonatomic, assign) NSInteger turns;
// Blurred picture on top of the frames, from the start of a turn until there is a
// frame in the new shape
@property (nonatomic, strong) UIView *cover;
@property (nonatomic, strong) NSTimer *coverTimer;
// NO if the sender did not change the shape of its frames after the last turn
@property (nonatomic, assign) BOOL senderTurns;
@property (nonatomic, strong) FWDSleepView *sleepView;
@end

@implementation FWDViewController

- (instancetype)init {
    self = [super init];
    if (self) {
        _frameLayer = [CALayer layer];
        _videoLayer = [CALayer layer];
        _videoLayer.zPosition = 2;  // FWDFrameDecoder uses 0 and 1 for the frames
        [_frameLayer addSublayer:_videoLayer];
        _cursorLayer = [CALayer layer];
        [_videoLayer addSublayer:_cursorLayer];
        _senderTurns = YES;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.view.multipleTouchEnabled = YES;

    // Waiting label
    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = kWaitingText;
    self.statusLabel.textColor = [UIColor colorWithWhite:0.5 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:18.0];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.statusLabel.frame = self.view.bounds;
    [self.view addSubview:self.statusLabel];

    [self.view.layer addSublayer:self.frameLayer];

    // Loading spinner (shown during frame drops)
    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhiteLarge];
    self.spinner.center = CGPointMake(self.view.bounds.size.width - 30,
                                      self.view.bounds.size.height - 30);
    self.spinner.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                                    UIViewAutoresizingFlexibleTopMargin;
    self.spinner.hidesWhenStopped = YES;
    self.spinner.alpha = 0.6;
    [self.view addSubview:self.spinner];

    self.touchInput = [[FWDTouchInput alloc] initWithView:self.view];
    self.touchInput.server = self.server;
    self.touchInput.cursor = self.cursor;

    self.sleepView = [[FWDSleepView alloc] initWithFrame:self.view.bounds];
    [self.view addSubview:self.sleepView];
}

- (void)setServer:(FWDTCPServer *)server {
    _server = server;
    self.touchInput.server = server;
}

- (void)setCursor:(FWDCursor *)cursor {
    _cursor = cursor;
    self.touchInput.cursor = cursor;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutVideo];
    [self reportOrientation];
}

- (void)setVideoSize:(CGSize)videoSize {
    _videoSize = videoSize;
    [self layoutVideo];
    if ([self videoFitsScreen]) self.senderTurns = YES;
    [self uncoverIfReady];
}

- (void)layoutVideo {
    CGRect bounds = self.view.bounds;
    CGRect video = bounds;
    if (self.videoSize.width > 0 && self.videoSize.height > 0) {
        CGFloat scale = MIN(bounds.size.width / self.videoSize.width,
                            bounds.size.height / self.videoSize.height);
        video.size = CGSizeMake(round(self.videoSize.width * scale),
                                round(self.videoSize.height * scale));
        video.origin = CGPointMake(round((bounds.size.width - video.size.width) / 2),
                                   round((bounds.size.height - video.size.height) / 2));
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.frameLayer.frame = bounds;
    self.videoLayer.frame = video;
    [CATransaction commit];
    self.touchInput.videoFrame = video;

    // The frames and the cursor are laid out on other threads, which show the result
    // right away. Everything here must be on the screen before that, and while iOS sets
    // up a turn, it can't be.
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction flush];
        if (self.layoutHandler) self.layoutHandler();
    });
}

- (void)showLoadingIndicator {
    if (!self.spinner.isAnimating) {
        [self.spinner startAnimating];
        [self.view bringSubviewToFront:self.spinner];
    }
    // Auto-hide after 1 second of no further drops
    [self.spinnerTimer invalidate];
    self.spinnerTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                        target:self
                                                      selector:@selector(hideLoadingIndicator)
                                                      userInfo:nil
                                                       repeats:NO];
}

- (void)hideLoadingIndicator {
    [self.spinnerTimer invalidate];
    self.spinnerTimer = nil;
    [self.spinner stopAnimating];
}

#pragma mark - Touches

// Not while nobody can see what they would click
- (void)updateTouchInput {
    self.touchInput.enabled = !self.cover && !self.senderAsleep;
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    [self.sleepView showScreenBriefly];
    [self.touchInput touchesBegan:touches withEvent:event];
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    [self.touchInput touchesMoved:touches withEvent:event];
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    [self.touchInput touchesEnded:touches withEvent:event];
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [self.touchInput touchesCancelled:touches withEvent:event];
}

#pragma mark - Orientation

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (void)reportOrientation {
    // In the background iOS turns the app both ways to take pictures of it for the
    // app switcher. The iPad itself has not been turned then.
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) return;
    // Reported already, and the view may still have its old size
    if (self.turns > 0) return;

    [self.server sendOrientation:isPortrait(self.view.bounds.size)];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) return;

    if (isPortrait(size) == isPortrait(self.view.bounds.size)) return;

    // First of all, so that the sender can get to work
    [self.server sendOrientation:isPortrait(size)];

    self.turns++;
    [self.coverTimer invalidate];
    self.coverTimer = nil;
    [self coverPicture];
    UIView *cover = self.cover;
    UIImageView *sharp = cover.subviews.firstObject;
    // The frames get their new size at once and would stick out while the view changes
    // its shape
    self.view.clipsToBounds = YES;
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        cover.frame = CGRectMake(0, 0, size.width, size.height);
        if (sharp) sharp.frame = fillingRect(sharp.image.size, size);
        sharp.alpha = 0;
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        [sharp removeFromSuperview];
        self.turns--;
        self.view.clipsToBounds = (self.turns > 0);
        [self reportOrientation];
        [self uncoverIfReady];
        if (self.cover) {
            self.coverTimer = [NSTimer scheduledTimerWithTimeInterval:kNewShapeTimeout
                                                               target:self
                                                             selector:@selector(newShapeTimedOut)
                                                             userInfo:nil
                                                              repeats:NO];
        }
    }];
}

#pragma mark - Cover

// Puts a blurred picture on top of the frames, and the sharp one on top of that, just
// where it is now. Does nothing if there is no picture.
- (void)coverPicture {
    if (self.cover) return;  // from another turn just before
    CGImageRef frame = [self.decoder copyShownFrame];
    if (!frame) return;
    UIImageView *sharp = [[UIImageView alloc] initWithImage:[UIImage imageWithCGImage:frame]];
    CGImageRelease(frame);
    sharp.frame = self.videoLayer.frame;

    UIImageView *cover = [[UIImageView alloc] initWithFrame:self.view.bounds];
    cover.contentMode = UIViewContentModeScaleAspectFill;
    [cover addSubview:sharp];
    // Blurring takes an iPad 2 some 40 ms. The turn does not wait for that: at first,
    // the sharp picture hides that the blurred one is missing.
    [self.decoder blurShownFrame:^(CGImageRef image) {
        UIImage *blurred = image ? [UIImage imageWithCGImage:image] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            cover.image = blurred;
        });
    }];
    [self.view insertSubview:cover belowSubview:self.spinner];
    self.cover = cover;
    [self updateTouchInput];
}

- (BOOL)videoFitsScreen {
    return isPortrait(self.videoSize) == isPortrait(self.view.bounds.size);
}

- (void)uncoverIfReady {
    if (self.turns > 0) return;
    if ([self videoFitsScreen] || !self.senderTurns) [self uncover];
}

- (void)newShapeTimedOut {
    self.senderTurns = NO;  // don't wait the next time
    [self uncover];
}

- (void)uncover {
    [self.coverTimer invalidate];
    self.coverTimer = nil;
    UIView *cover = self.cover;
    if (!cover) return;
    self.cover = nil;
    [self updateTouchInput];
    [UIView animateWithDuration:kUncoverDuration
                     animations:^{ cover.alpha = 0; }
                     completion:^(BOOL finished) { [cover removeFromSuperview]; }];
}

#pragma mark - Sender

- (void)setSenderAsleep:(BOOL)senderAsleep {
    _senderAsleep = senderAsleep;
    self.statusLabel.text = senderAsleep ? @"The Mac is asleep" : kWaitingText;
    self.sleepView.asleep = senderAsleep;
    [self updateTouchInput];
}

- (void)senderDisconnected {
    self.senderTurns = YES;  // the next one may be another
    [self uncover];
}

@end
