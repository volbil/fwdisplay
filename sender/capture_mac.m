/*
 * capture_mac.m — macOS screen capture via ScreenCaptureKit
 *
 * Uses SCStream (macOS 12.3+) for high-fps capture.
 * Frames are delivered asynchronously; capture_wait() waits for a change and
 * capture_grab() returns the latest.
 * Cursor composited via AppKit NSCursor (see cursor_mac.m).
 * Requires Screen Recording permission in System Settings.
 */

#ifdef __APPLE__

#include "capture.h"
#include "cursor_mac.h"

#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <pthread.h>
#include <time.h>

/* ---------- State ---------- */

static CGDirectDisplayID s_display_id;

static uint8_t          *s_buffer;       /* latest frame (BGRA) */
static size_t            s_buffer_size;
static int               s_pixel_width;
static int               s_pixel_height;
static int               s_stride;

static uint8_t          *s_back_buffer;  /* written by callback */
static uint8_t          *s_cursor_buf;   /* copy with cursor composited */
static pthread_mutex_t   s_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t    s_frame_cond = PTHREAD_COND_INITIALIZER;
static int               s_frame_ready;
static double            s_frame_time;   /* when the latest frame arrived */
static int               s_stopped;      /* 0, or what capture_wait() returns */
static int               s_draw_cursor;  /* into the frames */
static int               s_interrupted;  /* see capture_interrupt() */
static int               s_wanted_width; /* frames of another size are dropped */
static int               s_wanted_height;
static int               s_resizing;     /* until the first frame in the new shape */
static int               s_resize_failed;

/* The fields below are only used by the thread that calls capture_*() */
static double            s_frame_interval;
static int               s_fps;
static double            s_cursor_tick;  /* when the cursor was last checked */

static struct {
    int      visible;    /* on the captured display */
    int      x, y;       /* top-left corner in frame pixels */
    int      width, height;
    uint8_t *pixels;
} s_cursor;              /* cursor to draw on the next frame */

static SCStream         *s_stream;
static int               s_stream_started;
static dispatch_queue_t  s_capture_queue;

/* Same clock as time_now() in sender.c */
static double now_sec(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

/* ---------- SCStreamOutput delegate ---------- */

@interface FWDCaptureDelegate : NSObject <SCStreamOutput, SCStreamDelegate>
@end

/* Whether the picture of the display fills the frame. While the display changes its
 * shape, there can be frames with the old one inside the new one. */
static BOOL fills_frame(CMSampleBufferRef sampleBuffer, size_t width, size_t height) {
    NSArray *attachments = (__bridge NSArray *)
        CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    NSDictionary *rect = attachments.firstObject[SCStreamFrameInfoContentRect];
    CGRect content;
    if (!rect || !CGRectMakeWithDictionaryRepresentation(
                     (__bridge CFDictionaryRef)rect, &content)) return YES;
    return content.size.width > width - 2.0 && content.size.height > height - 2.0;
}

@implementation FWDCaptureDelegate

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen) return;

    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return;

    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

    void *base = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t w = CVPixelBufferGetWidth(pixelBuffer);
    size_t h = CVPixelBufferGetHeight(pixelBuffer);
    size_t bpr = CVPixelBufferGetBytesPerRow(pixelBuffer);

    if (base && w > 0 && h > 0) {
        pthread_mutex_lock(&s_lock);

        if ((int)w != s_wanted_width || (int)h != s_wanted_height ||
            (s_resizing && !fills_frame(sampleBuffer, w, h))) {
            pthread_mutex_unlock(&s_lock);
            CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
            return;
        }
        s_resizing = 0;

        /* Resize buffers if needed */
        size_t needed = h * w * 4;
        if (needed > s_buffer_size) {
            free(s_back_buffer);
            s_back_buffer = (uint8_t *)malloc(needed);
            free(s_buffer);
            s_buffer = (uint8_t *)malloc(needed);
            free(s_cursor_buf);
            s_cursor_buf = (uint8_t *)malloc(needed);
            s_buffer_size = needed;
        }

        s_pixel_width = (int)w;
        s_pixel_height = (int)h;
        s_stride = (int)(w * 4);

        /* Copy row by row (bpr may differ from w*4 due to padding) */
        for (size_t row = 0; row < h; row++) {
            memcpy(s_back_buffer + row * w * 4,
                   (uint8_t *)base + row * bpr,
                   w * 4);
        }

        s_frame_ready = 1;
        s_frame_time = now_sec();
        pthread_cond_signal(&s_frame_cond);
        pthread_mutex_unlock(&s_lock);
    }

    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    int by_user = [error.domain isEqualToString:SCStreamErrorDomain] &&
                  error.code == SCStreamErrorUserStopped;

    pthread_mutex_lock(&s_lock);
    int current = stream == s_stream;  /* not one that was already replaced */
    if (current) {
        s_stopped = by_user ? CAPTURE_STOPPED_BY_USER : CAPTURE_STOPPED;
        pthread_cond_signal(&s_frame_cond);
    }
    pthread_mutex_unlock(&s_lock);

    if (current)
        fprintf(stderr, "[fwdisplay] Screen capture stopped: %s\n",
                error.localizedDescription.UTF8String);
}

@end

static FWDCaptureDelegate *s_delegate;

/* ---------- Cursor ---------- */

/* Update s_cursor. Returns 1 if it now looks different in the frames. */
static int cursor_refresh(void) {
    double x, y;
    cursor_info_t ci;

    /* Look this up every time: displays can be rearranged while streaming */
    CGRect bounds = CGDisplayBounds(s_display_id);

    pthread_mutex_lock(&s_lock);
    int draw = s_draw_cursor;
    pthread_mutex_unlock(&s_lock);

    /* Check the position first: the image is not needed on other displays */
    int visible = draw && cursor_position(&x, &y) == 0 &&
                  CGRectContainsPoint(bounds, CGPointMake(x, y)) &&
                  cursor_get(&ci) == 0;
    if (!visible) {
        int changed = s_cursor.visible;
        s_cursor.visible = 0;
        return changed;
    }

    pthread_mutex_lock(&s_lock);
    double scale = s_pixel_width / bounds.size.width;
    pthread_mutex_unlock(&s_lock);
    int px = (int)((ci.cursor_x - bounds.origin.x) * scale) - ci.hotspot_x;
    int py = (int)((ci.cursor_y - bounds.origin.y) * scale) - ci.hotspot_y;

    int same_image = s_cursor.pixels &&
                     s_cursor.width == ci.width && s_cursor.height == ci.height &&
                     memcmp(s_cursor.pixels, ci.pixels,
                            (size_t)ci.width * ci.height * 4) == 0;
    int changed = !s_cursor.visible || !same_image ||
                  s_cursor.x != px || s_cursor.y != py;

    free(s_cursor.pixels);
    s_cursor.visible = 1;
    s_cursor.x = px;
    s_cursor.y = py;
    s_cursor.width = ci.width;
    s_cursor.height = ci.height;
    s_cursor.pixels = ci.pixels;
    return changed;
}

/* Alpha-blend s_cursor onto the framebuffer */
static void draw_cursor(uint8_t *buf, int buf_w, int buf_h) {
    if (!s_cursor.visible) return;

    for (int row = 0; row < s_cursor.height; row++) {
        int dy = s_cursor.y + row;
        if (dy < 0 || dy >= buf_h) continue;

        uint8_t *srow = s_cursor.pixels + row * s_cursor.width * 4;
        uint8_t *drow = buf + dy * buf_w * 4;

        for (int col = 0; col < s_cursor.width; col++) {
            int dx = s_cursor.x + col;
            if (dx < 0 || dx >= buf_w) continue;

            uint8_t *sp = srow + col * 4;
            uint8_t sa = sp[3];
            if (sa == 0) continue;

            uint8_t *dp = drow + dx * 4;
            if (sa == 255) {
                dp[0] = sp[0]; dp[1] = sp[1]; dp[2] = sp[2]; dp[3] = 255;
            } else {
                uint8_t inv = 255 - sa;
                dp[0] = sp[0] + (dp[0] * inv) / 255;
                dp[1] = sp[1] + (dp[1] * inv) / 255;
                dp[2] = sp[2] + (dp[2] * inv) / 255;
                dp[3] = 255;
            }
        }
    }
}

/* ---------- Public interface ---------- */

static SCStreamConfiguration *stream_config(int width, int height) {
    SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
    config.width = width;
    config.height = height;
    /* A little less than the time between two refreshes: with exactly that, a
     * frame that comes slightly early might be skipped */
    config.minimumFrameInterval = CMTimeMakeWithSeconds(0.85 / s_fps, 1000000);
    config.pixelFormat = kCVPixelFormatType_32BGRA;
    config.showsCursor = NO;  /* we composite cursor ourselves */
    config.queueDepth = 3;
    return config;
}

static int start_capture(int display_index, int fps) {
    @autoreleasepool {
        s_frame_interval = 1.0 / fps;
        s_fps = fps;
        s_stopped = 0;
        s_resizing = 0;
        s_draw_cursor = 1;

        /* Find the target display */
        uint32_t max_displays = 16;
        CGDirectDisplayID displays[16];
        uint32_t count = 0;
        CGGetActiveDisplayList(max_displays, displays, &count);

        if ((uint32_t)display_index >= count) {
            fprintf(stderr, "[fwdisplay] Display %d not found (%u available)\n",
                    display_index, count);
            return -1;
        }

        s_display_id = displays[display_index];

        /* Get shareable content synchronously */
        __block SCShareableContent *content = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);

        [SCShareableContent getShareableContentWithCompletionHandler:
            ^(SCShareableContent *shareableContent, NSError *error) {
                if (error) {
                    fprintf(stderr, "[fwdisplay] ERROR: ScreenCaptureKit: %s\n",
                            error.localizedDescription.UTF8String);
                } else {
                    content = shareableContent;
                }
                dispatch_semaphore_signal(sem);
            }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

        if (!content) {
            fprintf(stderr, "[fwdisplay] ERROR: Screen capture failed.\n");
            fprintf(stderr, "[fwdisplay] Grant Screen Recording permission in System Settings.\n");
            return -1;
        }

        /* Find our display in the shareable displays */
        SCDisplay *targetDisplay = nil;
        for (SCDisplay *d in content.displays) {
            if (d.displayID == s_display_id) {
                targetDisplay = d;
                break;
            }
        }

        if (!targetDisplay) {
            fprintf(stderr, "[fwdisplay] ERROR: Display %d not found in shareable content\n",
                    display_index);
            return -1;
        }

        s_pixel_width = (int)targetDisplay.width;
        s_pixel_height = (int)targetDisplay.height;
        s_wanted_width = s_pixel_width;
        s_wanted_height = s_pixel_height;

        /* Allocate buffers */
        s_buffer_size = (size_t)s_pixel_width * s_pixel_height * 4;
        s_buffer = (uint8_t *)calloc(1, s_buffer_size);  /* black until a frame arrives */
        s_back_buffer = (uint8_t *)malloc(s_buffer_size);
        s_cursor_buf = (uint8_t *)malloc(s_buffer_size);
        s_stride = s_pixel_width * 4;
        if (!s_buffer || !s_back_buffer || !s_cursor_buf) return -1;

        /* Create stream configuration */
        SCContentFilter *filter = [[SCContentFilter alloc]
            initWithDisplay:targetDisplay excludingWindows:@[]];

        SCStreamConfiguration *config = stream_config(s_pixel_width, s_pixel_height);

        /* Create and start stream */
        s_delegate = [[FWDCaptureDelegate alloc] init];
        SCStream *stream = [[SCStream alloc] initWithFilter:filter
                                              configuration:config
                                                   delegate:s_delegate];
        pthread_mutex_lock(&s_lock);
        s_stream = stream;
        pthread_mutex_unlock(&s_lock);
        s_capture_queue = dispatch_queue_create("com.fwdisplay.capture",
                                                 DISPATCH_QUEUE_SERIAL);

        NSError *addError = nil;
        [s_stream addStreamOutput:s_delegate
                             type:SCStreamOutputTypeScreen
                   sampleHandlerQueue:s_capture_queue
                            error:&addError];
        if (addError) {
            fprintf(stderr, "[fwdisplay] ERROR: addStreamOutput: %s\n",
                    addError.localizedDescription.UTF8String);
            return -1;
        }

        __block NSError *startError = nil;
        dispatch_semaphore_t startSem = dispatch_semaphore_create(0);
        [s_stream startCaptureWithCompletionHandler:^(NSError *error) {
            startError = error;
            dispatch_semaphore_signal(startSem);
        }];
        dispatch_semaphore_wait(startSem, DISPATCH_TIME_FOREVER);

        if (startError) {
            fprintf(stderr, "[fwdisplay] ERROR: startCapture: %s\n",
                    startError.localizedDescription.UTF8String);
            return -1;
        }

        s_stream_started = 1;

        fprintf(stderr, "[fwdisplay] Capturing display %d: %dx%d via ScreenCaptureKit\n",
                display_index, s_pixel_width, s_pixel_height);
        return 0;
    }
}

int capture_init(int display_index, int fps) {
    if (start_capture(display_index, fps) == 0) return 0;
    capture_cleanup();
    return -1;
}

static void wait_for_signal(double seconds) {
    struct timespec ts;
    ts.tv_sec = (time_t)seconds;
    ts.tv_nsec = (long)((seconds - ts.tv_sec) * 1e9);
    pthread_cond_timedwait_relative_np(&s_frame_cond, &s_lock, &ts);
}

int capture_wait(double timeout_sec) {
    double deadline = now_sec() + timeout_sec;

    pthread_mutex_lock(&s_lock);
    while (!s_frame_ready && !s_stopped && !s_interrupted) {
        double now = now_sec();
        if (now >= deadline) break;

        /* We draw the cursor ourselves, so moving it does not produce a frame
         * and has to be checked for. While frames keep arriving they carry the
         * cursor along: only check once the next one is overdue. */
        double tick = s_cursor_tick + s_frame_interval;
        double overdue = s_frame_time + 1.5 * s_frame_interval;
        if (tick < overdue) tick = overdue;
        if (!s_draw_cursor && !s_cursor.visible) tick = deadline;  /* no need to */

        if (now >= tick) {
            /* Step from the planned time, so late wakeups don't add up */
            s_cursor_tick = (now - tick < s_frame_interval) ? tick : now;
            pthread_mutex_unlock(&s_lock);
            if (cursor_refresh()) return 1;
            pthread_mutex_lock(&s_lock);
            continue;
        }

        wait_for_signal((tick < deadline ? tick : deadline) - now);
    }
    s_interrupted = 0;
    int result = s_stopped ? s_stopped : s_frame_ready;
    pthread_mutex_unlock(&s_lock);
    return result;
}

void capture_interrupt(void) {
    pthread_mutex_lock(&s_lock);
    s_interrupted = 1;
    pthread_cond_signal(&s_frame_cond);
    pthread_mutex_unlock(&s_lock);
}

void capture_begin_resize(int width, int height) {
    @autoreleasepool {
        pthread_mutex_lock(&s_lock);
        s_wanted_width = width;
        s_wanted_height = height;
        s_resizing = 1;
        s_resize_failed = 0;
        s_frame_ready = 0;  /* still in the old shape */
        SCStream *stream = s_stream;
        pthread_mutex_unlock(&s_lock);

        /* Don't wait for this: it can go on while the display changes */
        [stream updateConfiguration:stream_config(width, height)
                  completionHandler:^(NSError *error) {
            if (!error) return;
            pthread_mutex_lock(&s_lock);
            if (stream == s_stream) {
                s_resize_failed = 1;
                pthread_cond_signal(&s_frame_cond);
            }
            pthread_mutex_unlock(&s_lock);
        }];
    }
}

int capture_finish_resize(double timeout_sec) {
    double deadline = now_sec() + timeout_sec;

    pthread_mutex_lock(&s_lock);
    double now;
    while (!s_frame_ready && !s_stopped && !s_resize_failed && (now = now_sec()) < deadline)
        wait_for_signal(deadline - now);
    int result = s_frame_ready ? 0 : -1;
    pthread_mutex_unlock(&s_lock);
    return result;
}

void capture_draw_cursor(int enabled) {
    pthread_mutex_lock(&s_lock);
    s_draw_cursor = enabled;
    pthread_cond_signal(&s_frame_cond);
    pthread_mutex_unlock(&s_lock);
}

int capture_grab(capture_frame_t *frame) {
    /* Swap back buffer → front buffer if a new frame is ready */
    pthread_mutex_lock(&s_lock);
    double captured_at = now_sec();
    if (s_frame_ready) {
        captured_at = s_frame_time;
        uint8_t *tmp = s_buffer;
        s_buffer = s_back_buffer;
        s_back_buffer = tmp;
        s_frame_ready = 0;
    }
    int w = s_pixel_width;
    int h = s_pixel_height;
    int st = s_stride;

    if (!s_buffer || w == 0) {
        pthread_mutex_unlock(&s_lock);
        return -1;
    }

    /* Copy to cursor buffer so the original frame stays clean */
    memcpy(s_cursor_buf, s_buffer, (size_t)h * st);
    pthread_mutex_unlock(&s_lock);

    /* Composite cursor onto the copy */
    cursor_refresh();
    draw_cursor(s_cursor_buf, w, h);

    frame->pixels = s_cursor_buf;
    frame->width  = w;
    frame->height = h;
    frame->stride = st;
    frame->captured_at = captured_at;
    return 0;
}

void capture_cleanup(void) {
    @autoreleasepool {
        pthread_mutex_lock(&s_lock);
        int running = s_stream_started && !s_stopped;
        pthread_mutex_unlock(&s_lock);
        if (running) {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [s_stream stopCaptureWithCompletionHandler:^(NSError *error) {
                (void)error;
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
        }
        pthread_mutex_lock(&s_lock);
        s_stream = nil;
        pthread_mutex_unlock(&s_lock);
        s_stream_started = 0;

        /* Let a frame that is still being copied finish */
        if (s_capture_queue) dispatch_sync(s_capture_queue, ^{});
        s_delegate = nil;
        s_capture_queue = nil;

        free(s_buffer);
        free(s_back_buffer);
        free(s_cursor_buf);
        s_buffer = NULL;
        s_back_buffer = NULL;
        s_cursor_buf = NULL;
        s_buffer_size = 0;
        s_frame_ready = 0;
        s_frame_time = 0;

        free(s_cursor.pixels);
        memset(&s_cursor, 0, sizeof(s_cursor));
        s_cursor_tick = 0;
    }
}

#endif /* __APPLE__ */
