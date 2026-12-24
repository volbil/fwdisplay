/*
 * capture.h -- platform-specific screen capture
 *
 * macOS:   ScreenCaptureKit
 * Windows: GDI BitBlt
 * Linux:   X11 XShmGetImage
 */

#ifndef CAPTURE_H
#define CAPTURE_H

#include <stdint.h>
#include <stddef.h>

typedef struct {
    uint8_t *pixels;     /* BGRA 8-bit per channel */
    int      width;
    int      height;
    int      stride;     /* bytes per row */
    double   captured_at; /* macOS only: when these pixels became available,
                           * in seconds on the CLOCK_UPTIME_RAW clock */
} capture_frame_t;

/* Initialize capture for the given display index (0 = primary).
 * fps is the highest rate at which new frames are wanted.
 * Returns 0 on success. */
int capture_init(int display_index, int fps);

#ifdef __APPLE__
#define CAPTURE_STOPPED          (-1)  /* by an error or by the system */
#define CAPTURE_STOPPED_BY_USER  (-2)  /* "Stop Sharing" in the menu bar */

/* Wait until the screen or the cursor on it has changed since the last
 * capture_grab(), or until timeout_sec has passed.
 * Returns 1 if something changed, 0 on timeout, or one of the values above if
 * there will be no more frames. */
int capture_wait(double timeout_sec);

/* Make capture_wait() return early, with 0 if nothing has changed. May be called
 * from any thread. */
void capture_interrupt(void);

/* Go on in a new size without starting over, which would take up to a second
 * longer. Call capture_begin_resize() right before the display changes to that size,
 * and capture_finish_resize() after. That waits for the first frame that shows the
 * display in its new shape; older ones are dropped. Returns 0 on success. If it
 * fails, use capture_cleanup() and capture_init() instead. */
void capture_begin_resize(int width, int height);
int capture_finish_resize(double timeout_sec);

/* Whether to draw the cursor into the frames. capture_init() turns it on.
 * May be called from any thread. */
void capture_draw_cursor(int enabled);
#endif

/* Grab one frame. Fills `frame` with a pointer to an internal buffer.
 * The buffer is valid until the next call to capture_grab().
 * Returns 0 on success. */
int capture_grab(capture_frame_t *frame);

/* Clean up. */
void capture_cleanup(void);

#ifdef _WIN32
/* Auto-detect a virtual display (IddSampleDriver etc).
 * Returns monitor index or -1 if not found. */
int capture_find_virtual_display(void);
#endif

#endif /* CAPTURE_H */
