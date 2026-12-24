#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

// Called on the main queue with each decoded frame. image is NULL if the JPEG
// could not be decoded. receivedAt is on the CACurrentMediaTime() clock.
typedef void (^FWDDisplayHandler)(CGImageRef image,
                                  uint32_t frameIndex,
                                  NSTimeInterval receivedAt,
                                  NSTimeInterval decodeTime);

// Decodes frames on its own queue, so neither the network reader nor the main
// thread waits for it. If frames arrive faster than they can be decoded, only
// the newest one is kept.
@interface FWDFrameDecoder : NSObject

@property (nonatomic, copy) FWDDisplayHandler displayHandler;

// jpegData must not change after this call. Thread-safe.
- (void)submitFrame:(NSData *)jpegData index:(uint32_t)frameIndex;

// Drop every frame that has not been displayed yet. Thread-safe.
- (void)reset;

@end
