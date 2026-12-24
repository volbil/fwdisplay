#import <UIKit/UIKit.h>

// Makes the screen black and as dark as it gets while the Mac is locked or asleep. Goes
// on top of all other views and lets touches through. Main thread only.
@interface FWDSleepView : UIView

@property (nonatomic, assign) BOOL asleep;

// Show what is below for a few seconds, for somebody who wonders whether the iPad is
// still on. Does nothing if it is not asleep.
- (void)showScreenBriefly;

@end
