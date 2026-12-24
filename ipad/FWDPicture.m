#import "FWDPicture.h"
#import <Accelerate/Accelerate.h>
#import <QuartzCore/QuartzCore.h>
#import <compression.h>
#import <dlfcn.h>

enum {
    kMsgBegin = 0x04, kMsgMove = 0x05, kMsgPixels = 0x06, kMsgJPEG = 0x07, kMsgShow = 0x08,

    kTile    = 32,    // pixels, the sender uses the same
    kMaxSide = 4096,
    // For the picture on the screen, the one before it, up to two that the decoder works
    // on and one that waits for it, and the one that is being drawn. The display may also
    // not be done with an older one yet. Most of the time fewer are enough.
    kFirstBuffers = 4, kBuffers = 8,
    kMoveRows = 64,   // moved at once, so that both cores have something to do
};

// Long side of a blurred picture in pixels, and over how many of them each one is
// smeared (must be odd). Scaling it up to the screen does the rest of the blurring.
enum { kBlurredSize = 128, kBlurWidth = 19 };

// Screen memory: Core Animation shows it without copying it first. Not public on iOS 9.
typedef struct __IOSurface *FWDSurfaceRef;
static struct {
    FWDSurfaceRef (*create)(CFDictionaryRef properties);
    int (*lock)(FWDSurfaceRef surface, uint32_t options, uint32_t *seed);
    int (*unlock)(FWDSurfaceRef surface, uint32_t options, uint32_t *seed);
    void *(*baseAddress)(FWDSurfaceRef surface);
    size_t (*bytesPerRow)(FWDSurfaceRef surface);
    size_t (*width)(FWDSurfaceRef surface);
    size_t (*height)(FWDSurfaceRef surface);
    int (*isInUse)(FWDSurfaceRef surface);
    void (*incrementUseCount)(FWDSurfaceRef surface);
    void (*decrementUseCount)(FWDSurfaceRef surface);
} Surface;
enum { kLockReadOnly = 1 };

typedef struct {
    FWDSurfaceRef surface;
    uint8_t *stale;       // for each tile: 1 if it is older than the shown picture
} FWDBuffer;

typedef struct { size_t x, y, width, height; } FWDArea;

static size_t FWDReadNumber(const uint8_t *p, int index) {
    return ((size_t)p[2 * index] << 8) | p[2 * index + 1];
}

// Keeps a surface from being drawn into
@interface FWDSurfacePixels : NSObject <FWDPixels>
@property (nonatomic, readonly) FWDSurfaceRef surface;
@end

@implementation FWDSurfacePixels

- (instancetype)initWithSurface:(FWDSurfaceRef)surface {
    self = [super init];
    if (self) {
        _surface = (FWDSurfaceRef)CFRetain(surface);
        Surface.incrementUseCount(surface);
    }
    return self;
}

- (void)dealloc {
    Surface.decrementUseCount(_surface);
    CFRelease(_surface);
}

- (id)layerContents {
    return (__bridge id)_surface;
}

- (CGSize)size {
    return CGSizeMake(Surface.width(_surface), Surface.height(_surface));
}

@end

@implementation FWDPicture {
    FWDFrameDecoder *_decoder;
    dispatch_queue_t _workQueue;
    dispatch_group_t _work;   // on the picture that is being drawn

    // Only used by handleMessage: and reset
    FWDBuffer _buffers[kBuffers];
    size_t _width, _height, _columns, _rows;
    int _drawing;                // buffer for the next picture, -1 if it has not begun
    int _latest;                 // buffer with the newest complete picture, or -1
    FWDSurfacePixels *_pixels;   // that picture
    FWDJPEG *_jpeg;              // on top of it, or nil
    volatile BOOL _broken;       // set while unpacking
}

+ (BOOL)isSupported {
    static BOOL supported;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *library = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface", RTLD_NOW);
        if (!library) return;
        Surface.create = dlsym(library, "IOSurfaceCreate");
        Surface.lock = dlsym(library, "IOSurfaceLock");
        Surface.unlock = dlsym(library, "IOSurfaceUnlock");
        Surface.baseAddress = dlsym(library, "IOSurfaceGetBaseAddress");
        Surface.bytesPerRow = dlsym(library, "IOSurfaceGetBytesPerRow");
        Surface.width = dlsym(library, "IOSurfaceGetWidth");
        Surface.height = dlsym(library, "IOSurfaceGetHeight");
        Surface.isInUse = dlsym(library, "IOSurfaceIsInUse");
        Surface.incrementUseCount = dlsym(library, "IOSurfaceIncrementUseCount");
        Surface.decrementUseCount = dlsym(library, "IOSurfaceDecrementUseCount");
        if (!Surface.create || !Surface.lock || !Surface.unlock || !Surface.baseAddress ||
            !Surface.bytesPerRow || !Surface.width || !Surface.height || !Surface.isInUse ||
            !Surface.incrementUseCount || !Surface.decrementUseCount) return;
        FWDSurfaceRef test = [self newSurfaceWithWidth:kTile height:kTile];
        if (!test) return;
        CFRelease(test);
        supported = YES;
    });
    return supported;
}

+ (FWDSurfaceRef)newSurfaceWithWidth:(size_t)width height:(size_t)height CF_RETURNS_RETAINED {
    return Surface.create((__bridge CFDictionaryRef)@{
        @"IOSurfaceWidth": @(width),
        @"IOSurfaceHeight": @(height),
        @"IOSurfaceBytesPerElement": @4,
        @"IOSurfacePixelFormat": @((uint32_t)'BGRA'),
    });
}

- (instancetype)initWithDecoder:(FWDFrameDecoder *)decoder {
    self = [super init];
    if (self) {
        _decoder = decoder;
        _drawing = _latest = -1;
        _work = dispatch_group_create();
        _workQueue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    }
    return self;
}

- (void)dealloc {
    [self releaseBuffers];
}

- (void)releaseBuffers {
    // The decoder still has what it needs to show
    for (int i = 0; i < kBuffers; i++) {
        if (_buffers[i].surface) CFRelease(_buffers[i].surface);
        free(_buffers[i].stale);
        _buffers[i] = (FWDBuffer){ NULL, NULL };
    }
    _pixels = nil;
    _jpeg = nil;
    _latest = -1;
    _width = _height = 0;
}

#pragma mark - Messages

- (BOOL)handleMessage:(uint8_t)type data:(NSData *)data index:(uint32_t)frameIndex {
    if (type == kMsgBegin) return _drawing < 0 && [self begin:data];
    if (_drawing < 0) return NO;
    if (type == kMsgMove) return [self move:data];
    if (type == kMsgPixels) return [self unpack:data];
    if (type == kMsgJPEG) return [self takeJPEG:data];
    return [self showWithIndex:frameIndex];
}

- (BOOL)begin:(NSData *)data {
    const uint8_t *bytes = data.bytes;
    if (data.length < 4) return NO;
    size_t width = FWDReadNumber(bytes, 0), height = FWDReadNumber(bytes, 1);
    if (width == 0 || height == 0 || width > kMaxSide || height > kMaxSide) return NO;
    if ((width != _width || height != _height) && ![self setWidth:width height:height]) return NO;
    size_t tiles = _columns * _rows;
    if (data.length != 4 + (tiles + 7) / 8) return NO;

    _drawing = [self findFreeBuffer];
    _broken = NO;
    FWDBuffer buffer = _buffers[_drawing];
    Surface.lock(buffer.surface, 0, NULL);
    if (_latest >= 0) Surface.lock(_buffers[_latest].surface, kLockReadOnly, NULL);

    // This buffer missed some pictures. Get what they changed, but not what this one
    // changes again.
    for (size_t row = 0; row < _rows; row++) {
        size_t column = 0;
        while (column < _columns) {
            size_t start = column;
            while (column < _columns) {
                size_t i = row * _columns + column;
                BOOL changes = (bytes[4 + i / 8] & (0x80 >> (i % 8))) != 0;
                if (changes) {
                    for (int b = 0; b < kBuffers; b++) {
                        if (_buffers[b].stale) _buffers[b].stale[i] = 1;
                    }
                }
                BOOL copy = buffer.stale[i] && !changes;
                buffer.stale[i] = 0;
                if (!copy) break;
                column++;
            }
            if (column > start && _latest >= 0) {
                [self copyArea:[self areaOfTilesFrom:start to:column row:row] fromX:start * kTile
                             y:row * kTile];
            }
            column++;
        }
    }
    return YES;
}

- (BOOL)setWidth:(size_t)width height:(size_t)height {
    [self releaseBuffers];
    _width = width;
    _height = height;
    _columns = (width + kTile - 1) / kTile;
    _rows = (height + kTile - 1) / kTile;
    for (int i = 0; i < kFirstBuffers; i++) {
        if (![self createBuffer:i]) {
            [self releaseBuffers];
            return NO;
        }
    }
    return YES;
}

- (BOOL)createBuffer:(int)i {
    FWDSurfaceRef surface = [FWDPicture newSurfaceWithWidth:_width height:_height];
    uint8_t *stale = malloc(_columns * _rows);
    if (!surface || !stale) {
        NSLog(@"[FWDisplay] No memory for a picture of %zu x %zu", _width, _height);
        if (surface) CFRelease(surface);
        free(stale);
        return NO;
    }
    memset(stale, 1, _columns * _rows);
    _buffers[i] = (FWDBuffer){ surface, stale };
    return YES;
}

- (int)findFreeBuffer {
    // The decoder and the display are done with one after two frames at most
    for (int attempt = 0; attempt < 50; attempt++) {
        int missing = -1;
        for (int i = 0; i < kBuffers; i++) {
            if (!_buffers[i].surface) {
                if (missing < 0) missing = i;
            } else if (!Surface.isInUse(_buffers[i].surface)) {
                return i;
            }
        }
        if (missing >= 0 && [self createBuffer:missing]) return missing;
        usleep(1000);
    }
    // Rather a torn picture than none
    for (int i = 0; i < kBuffers; i++) {
        if (i != _latest && _buffers[i].surface) return i;
    }
    return 0;
}

- (FWDArea)areaOfTilesFrom:(size_t)start to:(size_t)end row:(size_t)row {
    size_t right = MIN(end * kTile, _width), bottom = MIN((row + 1) * kTile, _height);
    return (FWDArea){ start * kTile, row * kTile, right - start * kTile, bottom - row * kTile };
}

// Reads an area from the start of a message. Returns NO if it is not inside the picture.
- (BOOL)readArea:(FWDArea *)area from:(NSData *)data {
    if (data.length < 8) return NO;
    const uint8_t *bytes = data.bytes;
    *area = (FWDArea){ FWDReadNumber(bytes, 0), FWDReadNumber(bytes, 1),
                       FWDReadNumber(bytes, 2), FWDReadNumber(bytes, 3) };
    return area->width > 0 && area->height > 0 &&
           area->x + area->width <= _width && area->y + area->height <= _height;
}

// Copies from the latest picture to the one that is being drawn
- (void)copyArea:(FWDArea)area fromX:(size_t)x y:(size_t)y {
    FWDSurfaceRef from = _buffers[_latest].surface, to = _buffers[_drawing].surface;
    size_t rowBytes = Surface.bytesPerRow(to);
    const uint8_t *source = (uint8_t *)Surface.baseAddress(from) + y * rowBytes + x * 4;
    uint8_t *target = (uint8_t *)Surface.baseAddress(to) + area.y * rowBytes + area.x * 4;
    for (size_t start = 0; start < area.height; start += kMoveRows) {
        size_t end = MIN(start + kMoveRows, area.height);
        dispatch_group_async(_work, _workQueue, ^{
            for (size_t row = start; row < end; row++) {
                memcpy(target + row * rowBytes, source + row * rowBytes, area.width * 4);
            }
        });
    }
}

- (BOOL)move:(NSData *)data {
    FWDArea area;
    if (data.length != 12 || _latest < 0 || ![self readArea:&area from:data]) return NO;
    size_t x = FWDReadNumber(data.bytes, 4), y = FWDReadNumber(data.bytes, 5);
    if (x + area.width > _width || y + area.height > _height) return NO;
    [self copyArea:area fromX:x y:y];
    return YES;
}

- (BOOL)unpack:(NSData *)data {
    FWDArea area;
    if (![self readArea:&area from:data]) return NO;
    FWDSurfaceRef surface = _buffers[_drawing].surface;
    size_t rowBytes = Surface.bytesPerRow(surface);
    uint8_t *target = (uint8_t *)Surface.baseAddress(surface) + area.y * rowBytes + area.x * 4;
    dispatch_group_async(_work, _workQueue, ^{
        size_t areaRowBytes = area.width * 4, size = areaRowBytes * area.height;
        BOOL direct = (areaRowBytes == rowBytes);
        uint8_t *pixels = direct ? target : malloc(size);
        if (!pixels ||
            compression_decode_buffer(pixels, size, (const uint8_t *)data.bytes + 8, data.length - 8,
                                      NULL, COMPRESSION_LZ4_RAW) != size) {
            self->_broken = YES;
        } else if (!direct) {
            for (size_t row = 0; row < area.height; row++) {
                memcpy(target + row * rowBytes, pixels + row * areaRowBytes, areaRowBytes);
            }
        }
        if (!direct) free(pixels);
    });
    return YES;
}

- (BOOL)takeJPEG:(NSData *)data {
    if (data.length == 8) {
        _jpeg = nil;
        return YES;
    }
    FWDArea area;
    if (![self readArea:&area from:data]) return NO;
    CGRect rect = CGRectMake((CGFloat)area.x / _width, (CGFloat)area.y / _height,
                             (CGFloat)area.width / _width, (CGFloat)area.height / _height);
    _jpeg = [[FWDJPEG alloc] initWithData:[data subdataWithRange:NSMakeRange(8, data.length - 8)]
                                     rect:rect];
    return YES;
}

- (BOOL)showWithIndex:(uint32_t)frameIndex {
    NSTimeInterval start = CACurrentMediaTime();
    [self finishDrawing];
    if (_broken) {
        NSLog(@"[FWDisplay] Could not unpack picture %u", frameIndex);
        _drawing = -1;
        return NO;
    }
    _latest = _drawing;
    _drawing = -1;
    _pixels = [[FWDSurfacePixels alloc] initWithSurface:_buffers[_latest].surface];
    [_decoder submitPixels:_pixels jpeg:_jpeg index:frameIndex receivedAt:start];
    return YES;
}

- (void)finishDrawing {
    dispatch_group_wait(_work, DISPATCH_TIME_FOREVER);
    if (_drawing >= 0) Surface.unlock(_buffers[_drawing].surface, 0, NULL);
    if (_latest >= 0) Surface.unlock(_buffers[_latest].surface, kLockReadOnly, NULL);
}

- (void)reset {
    if (_drawing >= 0) [self finishDrawing];
    _drawing = -1;
    [self releaseBuffers];
    [_decoder reset];
}

#pragma mark - Copies

static CGContextRef FWDCreateBitmap(void *data, size_t width, size_t height, size_t rowBytes) {
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(data, width, height, 8, rowBytes, colorSpace,
        kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(colorSpace);
    return context;
}

- (UIImageView *)copyShownPicture NS_RETURNS_RETAINED {
    FWDFrame *frame = [_decoder shownFrame];
    UIImageView *picture = nil;
    FWDSurfaceRef surface = ((FWDSurfacePixels *)frame.pixels).surface;
    if (surface) {
        Surface.lock(surface, kLockReadOnly, NULL);
        CGContextRef context = FWDCreateBitmap(Surface.baseAddress(surface),
                                               Surface.width(surface), Surface.height(surface),
                                               Surface.bytesPerRow(surface));
        CGImageRef image = context ? CGBitmapContextCreateImage(context) : NULL;
        if (image) picture = [[UIImageView alloc] initWithImage:[UIImage imageWithCGImage:image]];
        CGImageRelease(image);
        CGContextRelease(context);
        Surface.unlock(surface, kLockReadOnly, NULL);
    }
    if (frame.jpeg) {
        CGImageRef image = frame.jpeg.image;
        UIImageView *top = [[UIImageView alloc] initWithImage:[UIImage imageWithCGImage:image]];
        if (!picture) return top;
        CGSize size = picture.bounds.size;
        CGRect rect = frame.jpeg.rect;
        top.frame = CGRectMake(rect.origin.x * size.width, rect.origin.y * size.height,
                               rect.size.width * size.width, rect.size.height * size.height);
        top.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight |
            UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        [picture addSubview:top];
    }
    return picture;
}

- (void)blurShownPicture:(void (^)(CGImageRef image))handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        CGImageRef image = [self newBlurredPicture];
        handler(image);
        CGImageRelease(image);
    });
}

- (CGImageRef)newBlurredPicture CF_RETURNS_RETAINED {
    CGContextRef sharp = NULL;
    FWDFrame *shown = [_decoder shownFrame];
    FWDSurfaceRef surface = ((FWDSurfacePixels *)shown.pixels).surface;
    if (surface) {
        Surface.lock(surface, kLockReadOnly, NULL);
        size_t width = Surface.width(surface), height = Surface.height(surface);
        CGFloat scale = (CGFloat)kBlurredSize / MAX(width, height);
        size_t smallWidth = MAX(1, (size_t)(width * scale)), smallHeight = MAX(1, (size_t)(height * scale));
        sharp = FWDCreateBitmap(NULL, smallWidth, smallHeight, 0);
        if (sharp) {
            vImage_Buffer from = { Surface.baseAddress(surface), height, width,
                                   Surface.bytesPerRow(surface) };
            vImage_Buffer to = { CGBitmapContextGetData(sharp), smallHeight, smallWidth,
                                 CGBitmapContextGetBytesPerRow(sharp) };
            vImageScale_ARGB8888(&from, &to, NULL, kvImageNoFlags);
        }
        Surface.unlock(surface, kLockReadOnly, NULL);
    }

    CGImageRef jpeg = [shown.jpeg newImageWithMaxSize:kBlurredSize];
    if (jpeg) {
        CGRect rect = shown.jpeg.rect;
        if (!sharp) sharp = FWDCreateBitmap(NULL, CGImageGetWidth(jpeg), CGImageGetHeight(jpeg), 0);
        if (sharp) {
            CGFloat width = CGBitmapContextGetWidth(sharp), height = CGBitmapContextGetHeight(sharp);
            CGContextDrawImage(sharp, CGRectMake(rect.origin.x * width,
                                                 (1 - CGRectGetMaxY(rect)) * height,
                                                 rect.size.width * width, rect.size.height * height), jpeg);
        }
        CGImageRelease(jpeg);
    }
    if (!sharp) return NULL;

    size_t width = CGBitmapContextGetWidth(sharp), height = CGBitmapContextGetHeight(sharp);
    CGContextRef blurred = FWDCreateBitmap(NULL, width, height, 0);
    CGImageRef result = NULL;
    if (blurred) {
        vImage_Buffer from = { CGBitmapContextGetData(sharp), height, width,
                               CGBitmapContextGetBytesPerRow(sharp) };
        vImage_Buffer to = { CGBitmapContextGetData(blurred), height, width,
                             CGBitmapContextGetBytesPerRow(blurred) };
        if (vImageTentConvolve_ARGB8888(&from, &to, NULL, 0, 0, kBlurWidth, kBlurWidth,
                                        NULL, kvImageEdgeExtend) == kvImageNoError) {
            result = CGBitmapContextCreateImage(blurred);
        }
    }
    CGContextRelease(blurred);
    CGContextRelease(sharp);
    return result;
}

@end
