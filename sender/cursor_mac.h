/*
 * cursor_mac.h — get cursor image and position on macOS
 */

#ifndef CURSOR_MAC_H
#define CURSOR_MAC_H

#include <stdint.h>

typedef struct {
    uint8_t *pixels;   /* BGRA premultiplied, caller must free() */
    int      width;
    int      height;
    int      hotspot_x;
    int      hotspot_y;
    double   cursor_x; /* global logical screen coords */
    double   cursor_y;
} cursor_info_t;

/* Get current cursor position only, which is much cheaper than cursor_get().
 * Returns 0 on success, -1 if there is no cursor on the screen: an app can hide it,
 * for example while it plays a video. */
int cursor_position(double *x, double *y);

/* Get current cursor image and position. Returns 0 on success, like cursor_position().
 * Caller must free(info->pixels) after use. */
int cursor_get(cursor_info_t *info);

#endif
