/*
 * cursor_stream.c — send the mouse cursor to the iPad
 */

#ifdef __APPLE__

#include "cursor_stream.h"
#include "cursor_mac.h"

#include <arpa/inet.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define MSG_TYPE_POSITION 0x01
#define MSG_TYPE_IMAGE    0x02
#define HEADER_SIZE       4
#define POSITION_SIZE     13
#define IMAGE_INFO_SIZE   20

/* Reading the position costs next to nothing. The iPad shows 60 per second;
 * looking more often makes the one it shows more recent. */
#define POSITION_SEC      0.004
/* The image and the place of the display are slower to read and rarely change */
#define LOOKUP_SEC        0.033

#define SENT_RING         64

typedef struct {
    int   visible;
    float x, y;
} position_t;

static pthread_t s_thread;
static volatile int s_running;
static mux_socket_t s_sock;
static pthread_mutex_t *s_send_lock;
static CGDirectDisplayID s_display;

static pthread_mutex_t s_stats_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t s_sent;                  /* index of the last position sent */
static double   s_read_at[SENT_RING];    /* by index */
static cursor_stats_t s_stats;

/* Same clock as time_now() in sender.c */
static double now_sec(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
}

/* ---------- messages ---------- */

static void put_header(uint8_t *p, uint8_t type, size_t length) {
    uint32_t header = htonl(((uint32_t)type << 24) | (uint32_t)length);
    memcpy(p, &header, 4);
}

static void put_float(uint8_t *p, float value) {
    uint32_t bits;
    memcpy(&bits, &value, 4);
    bits = htonl(bits);
    memcpy(p, &bits, 4);
}

static int send_position(position_t pos, double read_at) {
    pthread_mutex_lock(&s_stats_lock);
    s_sent++;
    s_read_at[s_sent % SENT_RING] = read_at;
    uint32_t index = htonl(s_sent);
    pthread_mutex_unlock(&s_stats_lock);

    uint8_t msg[HEADER_SIZE + POSITION_SIZE];
    put_header(msg, MSG_TYPE_POSITION, POSITION_SIZE);
    memcpy(msg + 4, &index, 4);
    msg[8] = (uint8_t)pos.visible;
    put_float(msg + 9, pos.x);
    put_float(msg + 13, pos.y);
    return mux_send_all(s_sock, msg, sizeof(msg));
}

static int send_image(const cursor_info_t *ci, CGSize display) {
    size_t pixels = (size_t)ci->width * ci->height * 4;
    size_t length = IMAGE_INFO_SIZE + pixels;
    uint8_t *msg = malloc(HEADER_SIZE + length);
    if (!msg) return 0;  /* keep the previous image */

    put_header(msg, MSG_TYPE_IMAGE, length);
    put_float(msg + 4,  ci->width / display.width);
    put_float(msg + 8,  ci->height / display.height);
    put_float(msg + 12, ci->hotspot_x / display.width);
    put_float(msg + 16, ci->hotspot_y / display.height);
    uint16_t size[2] = { htons((uint16_t)ci->width), htons((uint16_t)ci->height) };
    memcpy(msg + 20, size, 4);
    memcpy(msg + HEADER_SIZE + IMAGE_INFO_SIZE, ci->pixels, pixels);

    pthread_mutex_lock(s_send_lock);
    int rc = mux_send_all(s_sock, msg, HEADER_SIZE + length);
    pthread_mutex_unlock(s_send_lock);
    free(msg);
    return rc;
}

/* ---------- thread ---------- */

static position_t read_position(CGRect bounds) {
    position_t pos = { 0, 0, 0 };
    double x, y;
    if (cursor_position(&x, &y) == 0 && CGRectContainsPoint(bounds, CGPointMake(x, y))) {
        pos.visible = 1;
        pos.x = floor(x - bounds.origin.x) / bounds.size.width;
        pos.y = floor(y - bounds.origin.y) / bounds.size.height;
    }
    return pos;
}

static int same_image(const cursor_info_t *a, const cursor_info_t *b) {
    return a->pixels && a->width == b->width && a->height == b->height &&
           a->hotspot_x == b->hotspot_x && a->hotspot_y == b->hotspot_y &&
           memcmp(a->pixels, b->pixels, (size_t)a->width * a->height * 4) == 0;
}

static void *cursor_thread(void *arg) {
    (void)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    CGRect bounds = CGRectZero;
    double looked_up_at = 0;
    cursor_info_t image = { 0 };          /* last one sent */
    CGSize image_display = CGSizeZero;    /* size of the display at that time */
    position_t sent = { 0, 0, 0 };
    int rc = 0;

    while (s_running && rc == 0) {
        double now = now_sec();
        int lookup = now - looked_up_at >= LOOKUP_SEC;
        if (lookup) {
            /* No cursor while the display is off */
            bounds = CGDisplayIsAsleep(s_display) ? CGRectZero : CGDisplayBounds(s_display);
            looked_up_at = now;
        }

        /* Send the image first, so that the cursor never shows up with an old one */
        cursor_info_t ci;
        if (read_position(bounds).visible && (lookup || !sent.visible) &&
            cursor_get(&ci) == 0) {
            if (same_image(&image, &ci) && CGSizeEqualToSize(image_display, bounds.size)) {
                free(ci.pixels);
            } else {
                rc = send_image(&ci, bounds.size);
                free(image.pixels);
                image = ci;
                image_display = bounds.size;
            }
        }

        /* A frame may be on its way. Read the position after waiting for that,
         * not before, so that it is up to date. */
        pthread_mutex_lock(s_send_lock);
        double read_at = now_sec();
        position_t pos = read_position(bounds);
        if (rc == 0 && (pos.visible != sent.visible || pos.x != sent.x || pos.y != sent.y)) {
            rc = send_position(pos, read_at);
            sent = pos;
        }
        pthread_mutex_unlock(s_send_lock);

        struct timespec ts = { 0, (long)(POSITION_SEC * 1e9) };
        nanosleep(&ts, NULL);
    }

    free(image.pixels);
    return NULL;
}

/* ---------- Public interface ---------- */

void cursor_stream_start(mux_socket_t sock, pthread_mutex_t *send_lock,
                         CGDirectDisplayID display) {
    if (s_running) return;
    s_sock = sock;
    s_send_lock = send_lock;
    s_display = display;
    pthread_mutex_lock(&s_stats_lock);
    s_sent = 0;
    memset(&s_stats, 0, sizeof(s_stats));
    pthread_mutex_unlock(&s_stats_lock);
    s_running = 1;
    pthread_create(&s_thread, NULL, cursor_thread, NULL);
}

void cursor_stream_stop(void) {
    if (!s_running) return;
    s_running = 0;
    pthread_join(s_thread, NULL);
}

void cursor_stream_displayed(uint32_t index) {
    pthread_mutex_lock(&s_stats_lock);
    if (index <= s_sent && s_sent - index < SENT_RING) {
        double delay = now_sec() - s_read_at[index % SENT_RING];
        s_stats.count++;
        s_stats.delay += delay;
        if (delay > s_stats.max_delay) s_stats.max_delay = delay;
    }
    pthread_mutex_unlock(&s_stats_lock);
}

cursor_stats_t cursor_stream_take_stats(void) {
    pthread_mutex_lock(&s_stats_lock);
    cursor_stats_t stats = s_stats;
    memset(&s_stats, 0, sizeof(s_stats));
    pthread_mutex_unlock(&s_stats_lock);
    return stats;
}

#endif /* __APPLE__ */
