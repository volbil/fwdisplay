/*
 * touch.c — read touch events from iPad and simulate mouse input
 *           (also reads frame confirmations, which share the connection)
 *
 * Left click:       single-finger tap
 * Right click:      two-finger tap (phase=4 from iPad)
 * Drag:             touch and move
 */

#ifdef __APPLE__

#include "touch.h"

#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/socket.h>

#define MSG_TYPE_TOUCH  0x01
#define MSG_TYPE_ACK    0x02
#define MSG_TYPE_HELLO  0x03
#define MSG_TYPE_ORIENTATION 0x04
#define MSG_SIZE        10

#define FEATURE_CURSOR  0x01

enum {
    PHASE_BEGAN      = 0,
    PHASE_MOVED      = 1,
    PHASE_ENDED      = 2,
    PHASE_CANCELLED  = 3,
    PHASE_RIGHTCLICK = 4,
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

static void post_mouse_event(CGEventType type, CGPoint pos, CGMouseButton button) {
    CGEventRef ev = CGEventCreateMouseEvent(NULL, type, pos, button);
    if (ev) {
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

static void release_mouse(CGPoint pos) {
    if (!s_mouse_down) return;
    post_mouse_event(kCGEventLeftMouseUp, pos, kCGMouseButtonLeft);
    s_mouse_down = 0;
}

static void handle_touch(uint8_t phase, float nx, float ny) {
    /* Look this up every time: displays can be rearranged while streaming */
    CGRect bounds = CGDisplayBounds(s_display);
    CGPoint pos;
    pos.x = bounds.origin.x + nx * bounds.size.width;
    pos.y = bounds.origin.y + ny * bounds.size.height;
    s_mouse_pos = pos;

    switch (phase) {
        case PHASE_BEGAN:
            post_mouse_event(kCGEventLeftMouseDown, pos, kCGMouseButtonLeft);
            s_mouse_down = 1;
            break;

        case PHASE_MOVED:
            if (s_mouse_down) {
                post_mouse_event(kCGEventLeftMouseDragged, pos, kCGMouseButtonLeft);
            } else {
                post_mouse_event(kCGEventMouseMoved, pos, kCGMouseButtonLeft);
            }
            break;

        case PHASE_ENDED:
        case PHASE_CANCELLED:
            release_mouse(pos);
            break;

        case PHASE_RIGHTCLICK: {
            /* Two-finger tap → right click at current cursor position */
            CGEventRef locEv = CGEventCreate(NULL);
            CGPoint cur = CGEventGetLocation(locEv);
            CFRelease(locEv);
            post_mouse_event(kCGEventRightMouseDown, cur, kCGMouseButtonRight);
            post_mouse_event(kCGEventRightMouseUp, cur, kCGMouseButtonRight);
            break;
        }
    }
}

static void *touch_thread(void *arg) {
    (void)arg;
    uint8_t buf[MSG_SIZE];

    fprintf(stderr, "[fwdisplay] Touch input active (two-finger tap = right click)\n");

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
    s_running = 1;
    pthread_create(&s_thread, NULL, touch_thread, NULL);
}

void touch_stop(void) {
    s_running = 0;
    shutdown(s_sock, SHUT_RDWR); /* the thread may be waiting in recv() */
    pthread_join(s_thread, NULL);
}

#endif /* __APPLE__ */
