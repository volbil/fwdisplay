/*
 * touch.h — read messages from iPad: touch events and frame confirmations
 *
 * Runs a background thread that reads 10-byte messages from the socket.
 * Touch events are translated to mouse events on the host OS, confirmations
 * are passed to a callback.
 *
 * Wire format (iPad → sender):
 *   [1 byte: msg type 0x01][1 byte: phase][4 bytes: float BE x][4 bytes: float BE y]
 *   phase: 0=began, 1=moved, 2=ended, 3=cancelled, 4=right click
 *   x, y: normalized 0.0–1.0
 *
 *   [1 byte: msg type 0x02][1 byte: stage][4 bytes: uint32 BE frame index]
 *   [2 bytes: uint16 BE decode time][2 bytes: uint16 BE received-to-displayed time]
 *   stage: 0=received, 1=displayed (frames replaced by a newer one never are)
 *   frame index: counted from 1 on each connection
 *   times: in units of 0.1 ms, only set once displayed
 */

#ifndef TOUCH_H
#define TOUCH_H

#include "usbmux.h"
#include <CoreGraphics/CoreGraphics.h>

/* Called on the reader thread when the iPad has received frame `index`
 * (displayed = 0) and when it has displayed it (displayed = 1, with the times
 * that the iPad measured). */
typedef void (*frame_ack_fn)(uint32_t index, int displayed,
                             double decode_sec, double ipad_sec);

/* Start the touch reader thread.
 * display: the display being captured (for coordinate mapping).
 * sock: the TCP socket (shared with frame sender — reads are safe alongside writes). */
void touch_start(mux_socket_t sock, CGDirectDisplayID display, frame_ack_fn on_ack);

/* Stop the touch reader thread. Shuts the connection down in both directions. */
void touch_stop(void);

#endif /* TOUCH_H */
