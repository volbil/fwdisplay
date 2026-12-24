/*
 * cursor_stream.h — send the mouse cursor to the iPad, which draws it by itself
 *
 * Moving the cursor then takes a few bytes instead of a whole new frame. Only
 * for iPad apps that say they can do it (see touch.h).
 *
 * Wire format (sender → iPad). Every message starts with a 4-byte header:
 *   [1 byte: msg type][3 bytes: BE length of the rest]
 *   type 0x00 is a frame, see send_frame() in sender.c
 *   type 0x03 says that the Mac is locked or asleep, see wait_while_away() there
 *   types 0x04 to 0x08 are the parts of a picture that have changed, see lossless.h
 *
 * Position, msg type 0x01:
 *   [4 bytes: uint32 BE index][1 byte: visible][4 bytes: float BE x][4 bytes: float BE y]
 *   index: counted from 1 on each connection, for the confirmation
 *
 * Image, msg type 0x02:
 *   [4 x 4 bytes: float BE width, height, hotspot x, hotspot y]
 *   [2 x 2 bytes: uint16 BE width and height in pixels][pixels: BGRA premultiplied]
 *
 * Positions and sizes are fractions of the screen, 0.0–1.0.
 */

#ifndef CURSOR_STREAM_H
#define CURSOR_STREAM_H

#include "usbmux.h"
#include <CoreGraphics/CoreGraphics.h>
#include <pthread.h>
#include <stdint.h>

typedef struct {
    int    count;              /* positions displayed */
    double delay, max_delay;   /* from reading the position to it being displayed */
} cursor_stats_t;

/* Start sending the cursor on `display` from a background thread. Does nothing
 * if that is running already. send_lock is held while writing to the socket. */
void cursor_stream_start(mux_socket_t sock, pthread_mutex_t *send_lock,
                         CGDirectDisplayID display);

/* Stop the thread, if it is running. Shut the connection down first: the thread
 * may be waiting in send(). */
void cursor_stream_stop(void);

/* The iPad has displayed the position with this index. */
void cursor_stream_displayed(uint32_t index);

/* Statistics since the last call. */
cursor_stats_t cursor_stream_take_stats(void);

#endif /* CURSOR_STREAM_H */
