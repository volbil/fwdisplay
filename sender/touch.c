/*
 * touch.c — read touch events from iPad and simulate mouse input
 *           (also reads frame confirmations, which share the connection)
 *
 * Left click:       single-finger tap
 * Double-click:     two of them
 * Right click:      two-finger tap (phase=4 from iPad)
 * Drag:             touch and move
 * Scroll:           move two fingers (phase=5 from iPad)
 */

#ifdef __APPLE__

#include "touch.h"

#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/socket.h>

#define MSG_TYPE_TOUCH  0x01
#define MSG_TYPE_ACK    0x02
#define MSG_TYPE_HELLO  0x03
#define MSG_TYPE_ORIENTATION 0x04
#define MSG_SIZE        10

#define FEATURE_CURSOR  0x01

/* Presses that follow each other this closely are one double-click. A finger does not
 * hit the same spot twice as well as a mouse does. */
#define DOUBLE_CLICK_SEC      0.5
#define DOUBLE_CLICK_DISTANCE 24.0  /* points */

enum {
    PHASE_BEGAN      = 0,
    PHASE_MOVED      = 1,
    PHASE_ENDED      = 2,
    PHASE_CANCELLED  = 3,
    PHASE_RIGHTCLICK = 4,
    PHASE_SCROLL     = 5,
};

static pthread_t s_thread;
static volatile int s_running;
static mux_socket_t s_sock;
static CGDirectDisplayID s_display;
static ack_fn s_on_ack;
static cursor_support_fn s_on_cursor_support;
static orientation_fn s_on_orientation;
static int s_mouse_down;
static CGPoint s_mouse_pos;    /* where the last touch was */

static CGPoint s_press_pos;    /* where the button was last pressed */
static double s_press_time;
static int s_clicks;           /* 1 = single click, 2 = double-click, ... */
static CGPoint s_offset;       /* added to touches while the button is down */
static CGPoint s_scroll_rest;  /* fraction of a point, still to be scrolled */

static int recv_all(mux_socket_t sock, void *buf, size_t len) {
    char *p = (char *)buf;
    while (len > 0) {
        ssize_t n = recv(sock, p, len, 0);
        if (n <= 0) return -1;
        p += n;
        len -= n;
    }
    return 0;
}

static float decode_be_float(const uint8_t *p) {
    uint32_t bits;
    memcpy(&bits, p, 4);
    bits = ntohl(bits);
    float f;
    memcpy(&f, &bits, 4);
    return f;
}

static uint32_t decode_be32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return ntohl(v);
}

/* uint16 BE in units of 0.1 ms, to seconds */
static double decode_be_time(const uint8_t *p) {
    uint16_t v;
    memcpy(&v, p, 2);
    return ntohs(v) * 1e-4;
}

static double now_sec(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

static void post_mouse_event(CGEventType type, CGPoint pos, CGMouseButton button, int clicks) {
    CGEventRef ev = CGEventCreateMouseEvent(NULL, type, pos, button);
    if (ev) {
        /* Without this, no app would see a double-click */
        CGEventSetIntegerValueField(ev, kCGMouseEventClickState, clicks);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

static void press_mouse(CGPoint pos) {
    double now = now_sec();
    if (now - s_press_time < DOUBLE_CLICK_SEC &&
        hypot(pos.x - s_press_pos.x, pos.y - s_press_pos.y) < DOUBLE_CLICK_DISTANCE) {
        /* Click the very same spot again, not what is next to it */
        s_clicks++;
        s_offset = CGPointMake(s_press_pos.x - pos.x, s_press_pos.y - pos.y);
    } else {
        s_clicks = 1;
        s_offset = CGPointZero;
        s_press_pos = pos;
    }
    s_press_time = now;
    post_mouse_event(kCGEventLeftMouseDown, s_press_pos, kCGMouseButtonLeft, s_clicks);
    s_mouse_down = 1;
}

static CGPoint held_position(CGPoint pos) {
    return CGPointMake(pos.x + s_offset.x, pos.y + s_offset.y);
}

static void release_mouse(CGPoint pos) {
    if (!s_mouse_down) return;
    post_mouse_event(kCGEventLeftMouseUp, held_position(pos), kCGMouseButtonLeft, s_clicks);
    s_mouse_down = 0;
}

/* Scrolls what is under the mouse cursor, so that it follows the fingers */
static void scroll(double dx, double dy) {
    s_scroll_rest.x += dx;
    s_scroll_rest.y += dy;
    int32_t x = (int32_t)lround(s_scroll_rest.x), y = (int32_t)lround(s_scroll_rest.y);
    if (x == 0 && y == 0) return;
    s_scroll_rest.x -= x;
    s_scroll_rest.y -= y;

    CGEventRef ev = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, y, x);
    if (ev) {
        /* The cursor may still be on its way there */
        CGEventSetLocation(ev, s_mouse_pos);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

static void handle_touch(uint8_t phase, float nx, float ny) {
    /* Look this up every time: displays can be rearranged while streaming */
    CGRect bounds = CGDisplayBounds(s_display);
    if (phase == PHASE_SCROLL) {
        scroll(nx * bounds.size.width, ny * bounds.size.height);
        return;
    }

    CGPoint pos;
    pos.x = bounds.origin.x + nx * bounds.size.width;
    pos.y = bounds.origin.y + ny * bounds.size.height;
    s_mouse_pos = pos;

    switch (phase) {
        case PHASE_BEGAN:
            press_mouse(pos);
            break;

        case PHASE_MOVED:
            if (s_mouse_down) {
                s_press_time = -DOUBLE_CLICK_SEC;  /* a click after a drag is a new one */
                post_mouse_event(kCGEventLeftMouseDragged, held_position(pos),
                                 kCGMouseButtonLeft, s_clicks);
            } else {
                post_mouse_event(kCGEventMouseMoved, pos, kCGMouseButtonLeft, 0);
            }
            break;

        case PHASE_ENDED:
        case PHASE_CANCELLED:
            release_mouse(pos);
            break;

        case PHASE_RIGHTCLICK:
            post_mouse_event(kCGEventRightMouseDown, pos, kCGMouseButtonRight, 1);
            post_mouse_event(kCGEventRightMouseUp, pos, kCGMouseButtonRight, 1);
            break;
    }
}

static void *touch_thread(void *arg) {
    (void)arg;
    uint8_t buf[MSG_SIZE];

    fprintf(stderr, "[fwdisplay] Touch input active (two fingers: tap = right click, move = scroll)\n");

    while (s_running) {
        if (recv_all(s_sock, buf, MSG_SIZE) < 0) {
            if (s_running) {
                fprintf(stderr, "[fwdisplay] Touch reader: connection closed\n");
            }
            break;
        }

        if (buf[0] == MSG_TYPE_HELLO) {
            if (buf[1] & FEATURE_CURSOR) s_on_cursor_support(s_sock, s_display);
            continue;
        }
        if (buf[0] == MSG_TYPE_ORIENTATION) {
            s_on_orientation(buf[1] == 1);
            continue;
        }
        if (buf[0] == MSG_TYPE_ACK) {
            s_on_ack(decode_be32(&buf[2]), buf[1],
                     decode_be_time(&buf[6]), decode_be_time(&buf[8]));
            continue;
        }
        if (buf[0] != MSG_TYPE_TOUCH) continue;

        uint8_t phase = buf[1];
        float x = decode_be_float(&buf[2]);
        float y = decode_be_float(&buf[6]);

        handle_touch(phase, x, y);
    }

    /* The connection can end in the middle of a drag */
    release_mouse(s_mouse_pos);
    return NULL;
}

void touch_start(mux_socket_t sock, CGDirectDisplayID display,
                 ack_fn on_ack, cursor_support_fn on_cursor_support,
                 orientation_fn on_orientation) {
    s_sock = sock;
    s_display = display;
    s_on_ack = on_ack;
    s_on_cursor_support = on_cursor_support;
    s_on_orientation = on_orientation;
    s_mouse_down = 0;
    s_press_time = -DOUBLE_CLICK_SEC;
    s_scroll_rest = CGPointZero;
    s_running = 1;
    pthread_create(&s_thread, NULL, touch_thread, NULL);
}

void touch_stop(void) {
    s_running = 0;
    shutdown(s_sock, SHUT_RDWR); /* the thread may be waiting in recv() */
    pthread_join(s_thread, NULL);
}

#endif /* __APPLE__ */
