#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

// Called on a background queue with the raw JPEG bytes of each received frame.
// jpegData owns its bytes, so it can be kept after the handler returns.
// frameIndex counts frames on the current connection, starting at 1.
typedef void (^FWDFrameHandler)(NSData *jpegData, uint32_t frameIndex);

// Called on a background queue with each message that changes a part of the picture, one
// after the other. Return NO to drop the connection. frameIndex is set for "show".
// Without this handler, the sender only sends frames.
typedef BOOL (^FWDUpdateHandler)(uint8_t type, NSData *data, uint32_t frameIndex);

// Called on a background queue when the mouse cursor looks different or has moved.
// Positions and sizes are fractions of the screen. index counts positions on the
// current connection, starting at 1.
typedef void (^FWDCursorImageHandler)(CGImageRef image, CGSize size, CGPoint hotspot);
typedef void (^FWDCursorMoveHandler)(CGPoint position, BOOL visible, uint32_t index);

// Called on a background queue when the Mac is locked or has turned its displays off, and
// with NO when the first frame after that arrives. A lost connection does not change it.
typedef void (^FWDSleepHandler)(BOOL asleep);

// Called on a background queue with YES when the first frame arrives, and with NO when no
// more can be expected: the Mac is locked or asleep, or the connection is lost. A new
// connection alone does not change it.
typedef void (^FWDShowingHandler)(BOOL showing);

// Called on a background queue when the client disconnects.
typedef void (^FWDDisconnectHandler)(void);

@interface FWDTCPServer : NSObject

@property (nonatomic, copy) FWDFrameHandler frameHandler;
@property (nonatomic, copy) FWDUpdateHandler updateHandler;
@property (nonatomic, copy) FWDCursorImageHandler cursorImageHandler;
@property (nonatomic, copy) FWDCursorMoveHandler cursorMoveHandler;
@property (nonatomic, copy) FWDSleepHandler sleepHandler;
@property (nonatomic, copy) FWDShowingHandler showingHandler;
@property (nonatomic, copy) FWDDisconnectHandler disconnectHandler;

- (instancetype)initWithPort:(uint16_t)port;
- (void)start;
- (void)stop;

// Send a touch event to the connected sender.
// phase: 0=began, 1=moved, 2=ended, 3=cancelled, 4=right click, 5=scroll
// x, y: normalized coordinates 0.0–1.0. For scroll: how far the fingers have moved,
// as fractions of the video
// Thread-safe — can be called from any queue.
- (void)sendTouchWithPhase:(uint8_t)phase x:(float)x y:(float)y;

// Tell the sender how the iPad is held, now and on every new connection.
// Thread-safe. Does nothing if it has not changed.
- (void)sendOrientation:(BOOL)portrait;

// Tell the sender that a frame has been displayed. (That it was received is
// confirmed by the server itself.) totalTime runs from the frame being fully
// received to it being displayed. Thread-safe.
- (void)sendDisplayedFrame:(uint32_t)frameIndex
                decodeTime:(NSTimeInterval)decodeTime
                 totalTime:(NSTimeInterval)totalTime;

// Tell the sender that a cursor position has been displayed. Thread-safe.
- (void)sendDisplayedCursor:(uint32_t)index totalTime:(NSTimeInterval)totalTime;

@end
