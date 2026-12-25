#import <Foundation/Foundation.h>

// Keeps the iPad from locking itself while it shows the Mac, and for 10 minutes after
// that. Then iOS locks it as it does with any other app, so that it doesn't run its
// battery flat while the Mac sleeps or is somewhere else. Main thread only.
@interface FWDKeepAwake : NSObject

// Whether pictures arrive from the Mac
@property (nonatomic, assign) BOOL showing;

// Start the 10 minutes again. For when somebody has just opened the app.
- (void)restart;

@end
