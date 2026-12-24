#import "FWDTCPServer.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <unistd.h>
#import <signal.h>

// Wire protocol:
//
// Sender → iPad (frames):
//   [ 4 bytes big-endian uint32: JPEG length ][ N bytes: JPEG data ]
//
// iPad → Sender (touch events):
//   [ 1 byte: msg type 0x01 ][ 1 byte: phase ][ 4 bytes: float BE x ][ 4 bytes: float BE y ]
//
// iPad → Sender (frame confirmations):
//   [ 1 byte: msg type 0x02 ][ 1 byte: stage ][ 4 bytes: uint32 BE frame index ]
//   [ 2 bytes: uint16 BE decode time ][ 2 bytes: uint16 BE received-to-displayed time ]
//   stage: 0=received, 1=displayed (frames replaced by a newer one never are)
//   Times are in units of 0.1 ms and only set once displayed.
//   Frames are counted from 1 on each connection.
//
// Both directions use the same full-duplex TCP connection.

enum {
    kHeaderSize  = 4,
    kMessageSize = 10,   // every iPad → Sender message
};
static const uint32_t kMaxFrameSize = 8 * 1024 * 1024;
static const uint8_t kMsgTypeTouch = 0x01;
static const uint8_t kMsgTypeFrame = 0x02;

enum {
    FWDFrameStageReceived  = 0,
    FWDFrameStageDisplayed = 1,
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

@implementation FWDTCPServer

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

        // Read loop runs synchronously on readQueue; blocks until disconnect
        dispatch_sync(self.readQueue, ^{
            [self runReadLoopOnSocket:cfd];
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
            // 1. Read 4-byte big-endian length header
            if (![self readExact:fd buffer:header length:kHeaderSize]) {
                break;
            }

            uint32_t frameLen = ((uint32_t)header[0] << 24) |
                                ((uint32_t)header[1] << 16) |
                                ((uint32_t)header[2] <<  8) |
                                ((uint32_t)header[3]);

            if (frameLen == 0 || frameLen > kMaxFrameSize) {
                NSLog(@"[FWDisplay] Invalid frame length %u, dropping connection", frameLen);
                break;
            }

            // 2. Read frame body. Each frame gets its own buffer because it is
            //    decoded on another queue while the next one is being received.
            uint8_t *body = (uint8_t *)malloc(frameLen);
            if (!body) {
                NSLog(@"[FWDisplay] malloc failed for %u bytes", frameLen);
                break;
            }
            if (![self readExact:fd buffer:body length:frameLen]) {
                free(body);
                break;
            }

            frameIndex++;
            [self sendFrameStage:FWDFrameStageReceived index:frameIndex decodeTime:0 totalTime:0];

            // 3. Deliver to handler — NSData takes ownership of the buffer
            NSData *frame = [NSData dataWithBytesNoCopy:body
                                                 length:frameLen
                                           freeWhenDone:YES];
            FWDFrameHandler handler = self.frameHandler;
            if (handler) {
                handler(frame, frameIndex);
            }
        }
    }
}

#pragma mark - Sending to the sender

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
    [self sendFrameStage:FWDFrameStageDisplayed
                   index:frameIndex
              decodeTime:decodeTime
               totalTime:totalTime];
}

- (void)sendFrameStage:(uint8_t)stage
                 index:(uint32_t)frameIndex
            decodeTime:(NSTimeInterval)decodeTime
             totalTime:(NSTimeInterval)totalTime {
    // Pack: [type 1B][stage 1B][index 4B BE][decode 2B BE][total 2B BE]
    uint8_t buf[kMessageSize];
    buf[0] = kMsgTypeFrame;
    buf[1] = stage;

    uint32_t index = htonl(frameIndex);
    uint16_t decode = htons(FWDTenthsOfMs(decodeTime));
    uint16_t total = htons(FWDTenthsOfMs(totalTime));
    memcpy(&buf[2], &index, 4);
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
