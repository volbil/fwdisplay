/*
 * capture.h -- platform-specific screen capture
 *
 * macOS:   CGDisplayCreateImage (runtime loaded)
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
/* Wait until the screen or the cursor on it has changed since the last
 * capture_grab(), or until timeout_sec has passed.
 * Returns 1 if something changed, 0 on timeout. */
int capture_wait(double timeout_sec);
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
