#import <UIKit/UIKit.h>
#import "FWDFrameDecoder.h"

// The picture on the screen, made of exact pixels. The sender only tells what changes:
// some tiles get new pixels, others move. The parts are unpacked on both cores while the
// rest is still arriving. Where too much changes for that, there is a JPEG on top. The
// frame decoder shows the result. Older senders only use that.
@interface FWDPicture : NSObject

// NO if iOS does not let the app draw into screen memory
+ (BOOL)isSupported;

- (instancetype)initWithDecoder:(FWDFrameDecoder *)decoder;

// Handles a message of one of the types 0x04 to 0x08, see FWDTCPServer.m. Returns NO if
// it is broken: then the picture is, too, and the sender has to start over.
// Not thread-safe, and neither is reset.
- (BOOL)handleMessage:(uint8_t)type data:(NSData *)data index:(uint32_t)frameIndex;

// Start over, and clear the screen
- (void)reset;

// What is on the screen, or nil if there is nothing. The image views have the size in
// pixels, and scale together with the one returned. Main thread only.
- (UIImageView *)copyShownPicture NS_RETURNS_RETAINED;

// Makes a tiny blurred copy of that, to be scaled up. The handler is called on a
// background queue, with NULL if there is nothing. Thread-safe.
- (void)blurShownPicture:(void (^)(CGImageRef image))handler;

@end
