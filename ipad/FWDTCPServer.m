#import "FWDTCPServer.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <unistd.h>
#import <signal.h>

// Wire protocol:
//
// Sender → iPad:
//   [ 1 byte: msg type ][ 3 bytes: BE length N ][ N bytes: data ]
//   type 0x00, frame: JPEG data
//   type 0x01, cursor position:
//     [ 4 bytes: uint32 BE index ][ 1 byte: visible ][ 4 bytes: float BE x ][ 4 bytes: float BE y ]
//   type 0x02, cursor image:
//     [ 4 x 4 bytes: float BE width, height, hotspot x, hotspot y ]
//     [ 2 x 2 bytes: uint16 BE width and height in pixels ][ pixels: BGRA premultiplied ]
//   Cursor positions and sizes are fractions of the screen, 0.0–1.0.
//   type 0x03, the Mac is locked or its displays are off: [ 1 byte: 1 ]
//     Repeated every second until the next frame.
//
// Sender → iPad, instead of frames if the iPad supports it. Each picture starts with
// "begin" and ends with "show". Numbers are uint16 BE, in pixels.
//   type 0x04, begin: [ width ][ height ][ 1 bit per tile of 32 x 32 pixels, row by row ]
//     The bit is set if the tile changes. The other ones stay as they are.
//   type 0x05, move: [ x ][ y ][ width ][ height ][ from x ][ from y ]
//     The pixels come from the previous picture.
//   type 0x06, pixels: [ x ][ y ][ width ][ height ][ LZ4 block: BGRA ]
//   type 0x07, JPEG on top of the tiles: [ x ][ y ][ width ][ height ][ JPEG data ]
//     It stays there until the next one. Without JPEG data: there is none any more.
//   type 0x08, show: [ 1 byte: 1 ]
//
// iPad → Sender (touch events):
//   [ 1 byte: msg type 0x01 ][ 1 byte: phase ][ 4 bytes: float BE x ][ 4 bytes: float BE y ]
//
// iPad → Sender (confirmations):
//   [ 1 byte: msg type 0x02 ][ 1 byte: stage ][ 4 bytes: uint32 BE index ]
//   [ 2 bytes: uint16 BE decode time ][ 2 bytes: uint16 BE received-to-displayed time ]
//   stage: 0=frame received, 1=frame displayed, 2=cursor position displayed
//   Frames and positions that a newer one replaced are never displayed.
//   Times are in units of 0.1 ms and only set once displayed.
//   Both are counted from 1 on each connection. A picture made of tiles counts as a frame.
//
// iPad → Sender (once, right after connecting):
//   [ 1 byte: msg type 0x03 ][ 1 byte: features ][ 8 bytes: 0 ]
//   features: bit 0=draws the cursor by itself; without it, it is part of the frames
//             bit 1=understands the messages 0x04 to 0x08
//
// iPad → Sender (after connecting and whenever it changes):
//   [ 1 byte: msg type 0x04 ][ 1 byte: orientation ][ 8 bytes: 0 ]
//   orientation: 0=landscape, 1=portrait
//
// Both directions use the same full-duplex TCP connection.

enum {
    kHeaderSize  = 4,
    kMessageSize = 10,   // every iPad → Sender message
    kCursorPositionSize  = 13,
    kCursorImageInfoSize = 20,
};
static const uint32_t kMaxFrameSize = 8 * 1024 * 1024;
// Sender → iPad
static const uint8_t kMsgTypeFrame          = 0x00;
static const uint8_t kMsgTypeCursorPosition = 0x01;
static const uint8_t kMsgTypeCursorImage    = 0x02;
static const uint8_t kMsgTypeAsleep         = 0x03;
static const uint8_t kMsgTypeBegin          = 0x04;  // up to kMsgTypeShow: see FWDPicture
static const uint8_t kMsgTypeShow           = 0x08;
// iPad → Sender
static const uint8_t kMsgTypeTouch = 0x01;
static const uint8_t kMsgTypeAck   = 0x02;
static const uint8_t kMsgTypeHello = 0x03;
static const uint8_t kMsgTypeOrientation = 0x04;
static const uint8_t kFeatureCursor = 0x01;
static const uint8_t kFeatureTiles  = 0x02;

enum {
    FWDStageFrameReceived   = 0,
    FWDStageFrameDisplayed  = 1,
    FWDStageCursorDisplayed = 2,
};

@interface FWDTCPServer ()
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, assign) int listenFd;
@property (nonatomic, assign) int clientFd;       // current connected client (-1 if none)
@property (nonatomic, assign) BOOL running;
@property (nonatomic, strong) dispatch_queue_t acceptQueue;
@property (nonatomic, strong) dispatch_queue_t readQueue;
@property (nonatomic, strong) dispatch_queue_t writeQueue;
@end

@implementation FWDTCPServer {
    BOOL _portrait;     // only used on writeQueue
    BOOL _asleep;       // only used on readQueue
    BOOL _showing;      // only used on readQueue
}

- (instancetype)initWithPort:(uint16_t)port {
    self = [super init];
    if (self) {
        _port = port;
        _listenFd = -1;
        _clientFd = -1;
        _acceptQueue = dispatch_queue_create("com.fwdisplay.accept", DISPATCH_QUEUE_SERIAL);
        _readQueue   = dispatch_queue_create("com.fwdisplay.read",   DISPATCH_QUEUE_SERIAL);
        _writeQueue  = dispatch_queue_create("com.fwdisplay.write",  DISPATCH_QUEUE_SERIAL);

        // Ignore SIGPIPE — we handle send() errors via return codes
        signal(SIGPIPE, SIG_IGN);
    }
    return self;
}

- (void)start {
    self.running = YES;
    dispatch_async(self.acceptQueue, ^{
        [self runServer];
    });
}

- (void)stop {
    self.running = NO;
    if (self.listenFd >= 0) {
        close(self.listenFd);
        self.listenFd = -1;
    }
}

#pragma mark - Accept loop

- (void)runServer {
    while (self.running) {
        self.listenFd = [self openListener];
        if (self.listenFd >= 0) {
            [self acceptClientsOnListener:self.listenFd];
        }
        if (self.listenFd >= 0) {
            close(self.listenFd);
            self.listenFd = -1;
        }
        // iOS takes the socket away while the app is suspended, and accept()
        // fails once it is back. Start over with a new one.
        if (self.running) sleep(1);
    }
}

// Returns a listening socket, or -1
- (int)openListener {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        NSLog(@"[FWDisplay] socket() failed: %s", strerror(errno));
        return -1;
    }

    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family      = AF_INET;
    // USB connections arrive from the iPad itself; don't accept any from Wi-Fi
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port        = htons(self.port);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        NSLog(@"[FWDisplay] bind() failed: %s", strerror(errno));
        close(fd);
        return -1;
    }

    if (listen(fd, 1) < 0) {
        NSLog(@"[FWDisplay] listen() failed: %s", strerror(errno));
        close(fd);
        return -1;
    }

    NSLog(@"[FWDisplay] Listening on port %d", self.port);
    return fd;
}

// Serves one client after another until accept() fails
- (void)acceptClientsOnListener:(int)fd {
    while (self.running) {
        struct sockaddr_in clientAddr;
        socklen_t clientLen = sizeof(clientAddr);
        int cfd = accept(fd, (struct sockaddr *)&clientAddr, &clientLen);
        if (cfd < 0) {
            if (self.running) {
                NSLog(@"[FWDisplay] accept() failed: %s", strerror(errno));
            }
            break;
        }

        NSLog(@"[FWDisplay] Client connected (fd=%d)", cfd);
        self.clientFd = cfd;

        // Set read timeout so we detect dead connections (e.g. Mac sleep)
        struct timeval tv;
        tv.tv_sec = 5;
        tv.tv_usec = 0;
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

        // Touches and confirmations are tiny; send each one right away
        int noDelay = 1;
        setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));

        // Confirm received data right away. By default iOS waits for up to 8 packets,
        // while the other end sometimes sends only 2 before it waits for the
        // confirmation: then the video stops for some 120 ms, until a timer runs out
        int moreAcks = 1;
        setsockopt(cfd, IPPROTO_TCP, TCP_SENDMOREACKS, &moreAcks, sizeof(moreAcks));

        uint8_t hello[kMessageSize] = {
            kMsgTypeHello, kFeatureCursor | (self.updateHandler ? kFeatureTiles : 0)
        };
        [self sendMessage:[NSData dataWithBytes:hello length:sizeof(hello)]];
        dispatch_async(self.writeQueue, ^{
            [self sendCurrentOrientation];
        });

        // Read loop runs synchronously on readQueue; blocks until disconnect
        dispatch_sync(self.readQueue, ^{
            [self runReadLoopOnSocket:cfd];
            [self setShowing:NO];
        });

        // Interrupt a send that is still waiting, then let the write queue
        // finish so that nothing meant for this client goes to the next one
        shutdown(cfd, SHUT_RDWR);
        dispatch_sync(self.writeQueue, ^{
            self.clientFd = -1;
        });
        close(cfd);
        NSLog(@"[FWDisplay] Client disconnected, waiting for next connection");

        // Notify disconnect
        FWDDisconnectHandler dh = self.disconnectHandler;
        if (dh) {
            dh();
        }
    }
}

#pragma mark - Read loop

- (void)runReadLoopOnSocket:(int)fd {
    uint8_t header[kHeaderSize];
    uint32_t frameIndex = 0;

    while (self.running) {
        @autoreleasepool {
            // 1. Read 4-byte header: message type and big-endian length
            if (![self readExact:fd buffer:header length:kHeaderSize]) {
                break;
            }

            uint8_t type = header[0];
            uint32_t length = ((uint32_t)header[1] << 16) |
                              ((uint32_t)header[2] <<  8) |
                              ((uint32_t)header[3]);

            if (length == 0 || length > kMaxFrameSize) {
                NSLog(@"[FWDisplay] Invalid message length %u, dropping connection", length);
                break;
            }

            // 2. Read the message. Each one gets its own buffer because frames are
            //    decoded on another queue while the next one is being received.
            uint8_t *body = (uint8_t *)malloc(length);
            if (!body) {
                NSLog(@"[FWDisplay] malloc failed for %u bytes", length);
                break;
            }
            if (![self readExact:fd buffer:body length:length]) {
                free(body);
                break;
            }
            // NSData takes ownership of the buffer
            NSData *data = [NSData dataWithBytesNoCopy:body length:length freeWhenDone:YES];

            // 3. Deliver to handler
            if (type == kMsgTypeFrame) {
                [self setAsleep:NO];
                frameIndex++;
                [self sendStage:FWDStageFrameReceived index:frameIndex decodeTime:0 totalTime:0];
                FWDFrameHandler handler = self.frameHandler;
                if (handler) {
                    handler(data, frameIndex);
                }
            } else if (type >= kMsgTypeBegin && type <= kMsgTypeShow) {
                if (type == kMsgTypeShow) {
                    [self setAsleep:NO];
                    frameIndex++;
                    [self sendStage:FWDStageFrameReceived index:frameIndex decodeTime:0 totalTime:0];
                }
                FWDUpdateHandler handler = self.updateHandler;
                if (handler && !handler(type, data, frameIndex)) {
                    NSLog(@"[FWDisplay] Broken picture, dropping connection");
                    break;
                }
            } else if (type == kMsgTypeCursorPosition) {
                [self handleCursorPosition:data];
            } else if (type == kMsgTypeCursorImage) {
                [self handleCursorImage:data];
            } else if (type == kMsgTypeAsleep) {
                [self setAsleep:YES];
            }
        }
    }
}

- (void)setAsleep:(BOOL)asleep {
    [self setShowing:!asleep];
    if (asleep == _asleep) return;
    _asleep = asleep;
    FWDSleepHandler handler = self.sleepHandler;
    if (handler) {
        handler(asleep);
    }
}

- (void)setShowing:(BOOL)showing {
    if (showing == _showing) return;
    _showing = showing;
    FWDShowingHandler handler = self.showingHandler;
    if (handler) {
        handler(showing);
    }
}

static uint32_t FWDReadUInt32(const uint8_t *p) {
    uint32_t value;
    memcpy(&value, p, 4);
    return ntohl(value);
}

static float FWDReadFloat(const uint8_t *p) {
    uint32_t bits = FWDReadUInt32(p);
    float value;
    memcpy(&value, &bits, 4);
    return value;
}

- (void)handleCursorPosition:(NSData *)data {
    if (data.length != kCursorPositionSize) return;
    const uint8_t *p = (const uint8_t *)data.bytes;

    FWDCursorMoveHandler handler = self.cursorMoveHandler;
    if (handler) {
        handler(CGPointMake(FWDReadFloat(p + 5), FWDReadFloat(p + 9)), p[4] != 0, FWDReadUInt32(p));
    }
}

- (void)handleCursorImage:(NSData *)data {
    if (data.length < kCursorImageInfoSize) return;
    const uint8_t *p = (const uint8_t *)data.bytes;
    size_t width  = ((size_t)p[16] << 8) | p[17];
    size_t height = ((size_t)p[18] << 8) | p[19];
    if (width == 0 || height == 0 ||
        data.length != kCursorImageInfoSize + width * height * 4) return;

    NSData *pixels = [data subdataWithRange:NSMakeRange(kCursorImageInfoSize, width * height * 4)];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGImageRef image = CGImageCreate(width, height, 8, 32, width * 4, colorSpace,
                                     kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst,
                                     provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(colorSpace);
    CGDataProviderRelease(provider);
    if (!image) return;

    FWDCursorImageHandler handler = self.cursorImageHandler;
    if (handler) {
        handler(image,
                CGSizeMake(FWDReadFloat(p), FWDReadFloat(p + 4)),
                CGPointMake(FWDReadFloat(p + 8), FWDReadFloat(p + 12)));
    }
    CGImageRelease(image);
}

#pragma mark - Sending to the sender

- (void)sendOrientation:(BOOL)portrait {
    dispatch_async(self.writeQueue, ^{
        if (portrait == self->_portrait) return;
        self->_portrait = portrait;
        [self sendCurrentOrientation];
    });
}

- (void)sendCurrentOrientation {
    uint8_t buf[kMessageSize] = { kMsgTypeOrientation, _portrait ? 1 : 0 };
    [self sendMessage:[NSData dataWithBytes:buf length:sizeof(buf)]];
}

- (void)sendTouchWithPhase:(uint8_t)phase x:(float)x y:(float)y {
    // Pack: [type 1B][phase 1B][x 4B float BE][y 4B float BE]
    uint8_t buf[kMessageSize];
    buf[0] = kMsgTypeTouch;
    buf[1] = phase;

    // Float to big-endian bytes
    uint32_t fx, fy;
    memcpy(&fx, &x, 4);
    memcpy(&fy, &y, 4);
    fx = htonl(fx);
    fy = htonl(fy);
    memcpy(&buf[2], &fx, 4);
    memcpy(&buf[6], &fy, 4);

    [self sendMessage:[NSData dataWithBytes:buf length:sizeof(buf)]];
}

// Seconds to 0.1 ms units, limited to what fits in the message
static uint16_t FWDTenthsOfMs(NSTimeInterval seconds) {
    double units = seconds * 10000.0;
    if (units < 0) return 0;
    if (units > UINT16_MAX) return UINT16_MAX;
    return (uint16_t)units;
}

- (void)sendDisplayedFrame:(uint32_t)frameIndex
                decodeTime:(NSTimeInterval)decodeTime
                 totalTime:(NSTimeInterval)totalTime {
    [self sendStage:FWDStageFrameDisplayed
              index:frameIndex
         decodeTime:decodeTime
          totalTime:totalTime];
}

- (void)sendDisplayedCursor:(uint32_t)index totalTime:(NSTimeInterval)totalTime {
    [self sendStage:FWDStageCursorDisplayed index:index decodeTime:0 totalTime:totalTime];
}

- (void)sendStage:(uint8_t)stage
            index:(uint32_t)index
       decodeTime:(NSTimeInterval)decodeTime
        totalTime:(NSTimeInterval)totalTime {
    // Pack: [type 1B][stage 1B][index 4B BE][decode 2B BE][total 2B BE]
    uint8_t buf[kMessageSize];
    buf[0] = kMsgTypeAck;
    buf[1] = stage;

    uint32_t indexBE = htonl(index);
    uint16_t decode = htons(FWDTenthsOfMs(decodeTime));
    uint16_t total = htons(FWDTenthsOfMs(totalTime));
    memcpy(&buf[2], &indexBE, 4);
    memcpy(&buf[6], &decode, 2);
    memcpy(&buf[8], &total, 2);

    [self sendMessage:[NSData dataWithBytes:buf length:sizeof(buf)]];
}

- (void)sendMessage:(NSData *)message {
    dispatch_async(self.writeQueue, ^{
        int fd = self.clientFd;
        if (fd < 0) return;

        size_t remaining = message.length;
        const uint8_t *ptr = (const uint8_t *)message.bytes;
        while (remaining > 0) {
            ssize_t n = send(fd, ptr, remaining, 0);
            if (n <= 0) break;
            ptr += n;
            remaining -= n;
        }
    });
}

#pragma mark - Helpers

- (BOOL)readExact:(int)fd buffer:(void *)buf length:(size_t)length {
    size_t remaining = length;
    uint8_t *ptr = (uint8_t *)buf;

    while (remaining > 0) {
        ssize_t n = recv(fd, ptr, remaining, 0);
        if (n <= 0) {
            if (n < 0) {
                NSLog(@"[FWDisplay] recv() error: %s", strerror(errno));
            }
            return NO;
        }
        ptr += n;
        remaining -= n;
    }
    return YES;
}

@end
