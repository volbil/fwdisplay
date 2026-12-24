/*
 * touch.h — read messages from iPad: touch events and confirmations
 *
 * Runs a background thread that reads 10-byte messages from the socket.
 * Touch events are translated to mouse events on the host OS, confirmations
 * are passed to a callback.
 *
 * Wire format (iPad → sender):
 *   [1 byte: msg type 0x01][1 byte: phase][4 bytes: float BE x][4 bytes: float BE y]
 *   phase: 0=began, 1=moved, 2=ended, 3=cancelled, 4=right click, 5=scroll
 *   x, y: normalized 0.0–1.0. For scroll: how far the fingers have moved, as
 *         fractions of the display
 *
 *   [1 byte: msg type 0x02][1 byte: stage][4 bytes: uint32 BE index]
 *   [2 bytes: uint16 BE decode time][2 bytes: uint16 BE received-to-displayed time]
 *   stage: 0=frame received, 1=frame displayed (not if a newer one replaced it),
 *          2=cursor position displayed (the same goes for those)
 *   index: of the frame or cursor position, counted from 1 on each connection
 *   times: in units of 0.1 ms, only set once displayed
 *
 *   [1 byte: msg type 0x03][1 byte: features][8 bytes: 0]
 *   Sent once, right after connecting. features: see below
 *
 *   [1 byte: msg type 0x04][1 byte: orientation][8 bytes: 0]
 *   Sent after connecting and whenever it changes. orientation: 0=landscape, 1=portrait
 */

#ifndef TOUCH_H
#define TOUCH_H

#include "usbmux.h"
#include <CoreGraphics/CoreGraphics.h>

enum {
    ACK_FRAME_RECEIVED   = 0,
    ACK_FRAME_DISPLAYED  = 1,
    ACK_CURSOR_DISPLAYED = 2,
};

/* Called on the reader thread for each confirmation. The times are the ones that
 * the iPad measured. */
typedef void (*ack_fn)(uint32_t index, int stage, double decode_sec, double ipad_sec);

enum {
    FEATURE_CURSOR = 1,  /* draws the cursor by itself */
    FEATURE_TILES  = 2,  /* understands the messages in lossless.h */
};

/* Called on the reader thread when the iPad app says what it can do. */
typedef void (*features_fn)(mux_socket_t sock, CGDirectDisplayID display, int features);

/* Called on the reader thread when the iPad says how it is held. */
typedef void (*orientation_fn)(int portrait);

/* Start the touch reader thread.
 * display: the display being captured (for coordinate mapping).
 * sock: the TCP socket (shared with frame sender — reads are safe alongside writes). */
void touch_start(mux_socket_t sock, CGDirectDisplayID display,
                 ack_fn on_ack, features_fn on_features,
                 orientation_fn on_orientation);

/* Stop the touch reader thread. Shuts the connection down in both directions. */
void touch_stop(void);

#endif /* TOUCH_H */
