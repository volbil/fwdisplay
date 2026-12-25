/*
 * sender.c — FWDisplay sender
 *
 * Captures a screen, encodes to JPEG, and streams to iPad over USB.
 * Cross-platform: macOS, Linux, Windows.
 *
 * Usage: fwdisplay-sender [--monitor N] [--fps N] [--quality N]
 *                         [--width W] [--height H]
 */

#include "usbmux.h"
#include "capture.h"
#ifdef __APPLE__
#include "virtual_display.h"
#include "touch.h"
#include "cursor_stream.h"
#include "lossless.h"
#include <math.h>
#include <pthread.h>
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <signal.h>
#include <time.h>

#include <turbojpeg.h>

#ifdef _WIN32
#include <winsock2.h>
#include <windows.h>
#define usleep(us) Sleep((us) / 1000)
#else
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#endif

#define DEFAULT_PORT     8765
#define DEFAULT_FPS      60
#define JPEG_QUALITY     85
/* Half of the color detail, but only sideways. The iPad 2 unpacks this as fast as 4:2:0,
 * while 4:4:0 and 4:4:4 take it two to four times as long. */
#define JPEG_SAMPLING    TJSAMP_422
#define DEFAULT_WIDTH    1024
#define DEFAULT_HEIGHT   768
#define DEFAULT_MONITOR  0

#define REPORT_SEC       5.0  /* how often to print statistics */
#define MAX_DEVICES      16   /* iOS devices to look for the app on */
#define MAX_BACKOFF      5    /* longest wait between reconnects, in seconds */
#define STABLE_SEC       10.0 /* a connection that lasted this long was fine */
#ifdef __APPLE__
#define KEEPALIVE_SEC    1.0  /* resend an unchanged screen this often; the iPad
                               * drops the connection after 5 s of silence */
#define RESIZE_WAIT_SEC  1.0  /* for the first frame after the display was turned */
#define AWAY_CHECK_SEC   0.2  /* how often to look whether the Mac was locked */
#define MAX_IN_FLIGHT    2    /* frames sent but not yet received by the iPad:
                               * one on its way and one ready to follow it */
#endif

static volatile int g_running = 1;
static volatile mux_socket_t g_active_sock = MUX_INVALID_SOCKET;  /* for signal cleanup */

static void signal_handler(int sig) {
    (void)sig;
    g_running = 0;
    /* Shutdown active sockets to unblock any recv()/send() calls */
    mux_socket_t s = g_active_sock;
    if (s != MUX_INVALID_SOCKET) {
#ifdef _WIN32
        shutdown(s, SD_BOTH);
#else
        shutdown(s, SHUT_RDWR);
#endif
    }
}

/* ---------- time helpers ---------- */

static double time_now(void) {
#ifdef _WIN32
    LARGE_INTEGER freq, cnt;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&cnt);
    return (double)cnt.QuadPart / (double)freq.QuadPart;
#elif defined(__APPLE__)
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
#endif
}

/* ---------- frame sending ---------- */

#ifdef __APPLE__
/* Cursor updates are sent from another thread, in between frames */
static pthread_mutex_t s_send_lock = PTHREAD_MUTEX_INITIALIZER;
#endif

#ifdef __APPLE__

/* ---------- frame confirmations ---------- */

/* The iPad confirms each frame twice. "Received" limits how many frames can queue
 * up on the way; from there the iPad skips to the newest one by itself.
 * "Displayed" tells us how old the frame was by then. */

#define SENT_RING 64

static pthread_mutex_t s_ack_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  s_ack_cond = PTHREAD_COND_INITIALIZER;
static uint32_t s_sent;                      /* index of the last frame sent */
static uint32_t s_received;                  /* index of the last one received */
static double   s_captured_at[SENT_RING];    /* by frame index */

typedef struct {
    int    count;              /* frames displayed */
    double delay, max_delay;   /* captured to displayed */
    double ipad, decode;       /* part of it spent on the iPad */
} delay_stats_t;

static delay_stats_t s_delays;               /* since the last report */

static void acks_reset(void) {
    pthread_mutex_lock(&s_ack_lock);
    s_sent = 0;
    s_received = 0;
    memset(&s_delays, 0, sizeof(s_delays));
    pthread_mutex_unlock(&s_ack_lock);
}

/* Call before sending a frame: it can be confirmed before send() returns. captured_at is
 * 0 if nothing has changed, then it does not count as shown in the statistics. */
static void acks_frame_sending(double captured_at) {
    pthread_mutex_lock(&s_ack_lock);
    s_sent++;
    s_captured_at[s_sent % SENT_RING] = captured_at;
    pthread_mutex_unlock(&s_ack_lock);
}

static void on_ack(uint32_t index, int stage, double decode_sec, double ipad_sec) {
    if (stage == ACK_CURSOR_DISPLAYED) {
        cursor_stream_displayed(index);
        return;
    }

    pthread_mutex_lock(&s_ack_lock);
    if (index > s_sent) {
        /* not a frame we sent */
    } else if (stage == ACK_FRAME_RECEIVED) {
        if (index > s_received) s_received = index;
        pthread_cond_signal(&s_ack_cond);
    } else if (s_sent - index < SENT_RING && s_captured_at[index % SENT_RING] > 0) {
        double captured_at = s_captured_at[index % SENT_RING];
        double delay = time_now() - captured_at;
        s_delays.count++;
        s_delays.delay += delay;
        if (delay > s_delays.max_delay) s_delays.max_delay = delay;
        s_delays.ipad += ipad_sec;
        s_delays.decode += decode_sec;
    }
    pthread_mutex_unlock(&s_ack_lock);
}

/* Wait until another frame may be sent, but not past `deadline`. Never waits if
 * nothing has been confirmed yet: older iPad apps don't send confirmations. */
static void acks_wait_for_room(double deadline) {
    pthread_mutex_lock(&s_ack_lock);
    while (g_running && s_received > 0 && s_sent - s_received >= MAX_IN_FLIGHT) {
        double left = deadline - time_now();
        if (left <= 0) break;
        if (left > 0.1) left = 0.1;  /* to notice Ctrl-C */
        struct timespec ts = { 0, (long)(left * 1e9) };
        pthread_cond_timedwait_relative_np(&s_ack_cond, &s_ack_lock, &ts);
    }
    pthread_mutex_unlock(&s_ack_lock);
}

static delay_stats_t acks_take_stats(void) {
    pthread_mutex_lock(&s_ack_lock);
    delay_stats_t d = s_delays;
    memset(&s_delays, 0, sizeof(s_delays));
    pthread_mutex_unlock(&s_ack_lock);
    return d;
}

/* ---------- cursor ---------- */

/* The cursor is part of the frames until the iPad says it can draw it by itself */
static volatile int s_ipad_draws_cursor;
/* Whether to send only what has changed, see lossless.h. Older iPad apps can't show it. */
static volatile int s_ipad_takes_tiles;

static void on_features(mux_socket_t sock, CGDirectDisplayID display, int features) {
    s_ipad_takes_tiles = (features & FEATURE_TILES) != 0;
    if (features & FEATURE_CURSOR) {
        cursor_stream_start(sock, &s_send_lock, display);
        s_ipad_draws_cursor = 1;
        capture_draw_cursor(0);
    }
}

/* ---------- orientation ---------- */

/* How the iPad is held: 1 = portrait, 0 = landscape, -1 = it has not said yet.
 * Kept between connections, so that the next one starts out right. */
static volatile int s_portrait = -1;

static void on_orientation(int portrait) {
    s_portrait = portrait;
    capture_interrupt();  /* don't wait for the next frame */
}

/* Swap width and height if they don't fit the way the iPad is held */
static void orient(int portrait, int *width, int *height) {
    if (portrait < 0) return;
    if (portrait ? *width > *height : *width < *height) {
        int tmp = *width;
        *width = *height;
        *height = tmp;
    }
}

/* ---------- lock and sleep ---------- */

#define MSG_TYPE_ASLEEP 0x03  /* see cursor_stream.h for the other ones */

/* Whether nobody is using the Mac: it is locked, or its displays are off */
static int mac_is_away(void) {
    /* The virtual display goes off with the other ones */
    uint32_t count = 0;
    if (CGGetActiveDisplayList(0, NULL, &count) == kCGErrorSuccess && count == 0) return 1;

    CFDictionaryRef session = CGSessionCopyCurrentDictionary();
    if (!session) return 0;
    /* Not in the headers. It is missing while the Mac is not locked. */
    CFTypeRef locked = CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked"));
    int result = locked && CFEqual(locked, kCFBooleanTrue);
    CFRelease(session);
    return result;
}

/* Keep the iPad black until the Mac is used again. It lights up with the next frame.
 * Returns -1 if the connection was lost, or if it is time to quit. */
static int wait_while_away(mux_socket_t sock) {
    static const uint8_t msg[] = { MSG_TYPE_ASLEEP, 0, 0, 1, 1 };
    fprintf(stderr, "[fwdisplay] The Mac is locked or its displays are off, turning the iPad black\n");

    double last_send = 0;
    while (g_running && mac_is_away()) {
        if (time_now() - last_send >= KEEPALIVE_SEC) {
            pthread_mutex_lock(&s_send_lock);
            int rc = mux_send_all(sock, msg, sizeof(msg));
            pthread_mutex_unlock(&s_send_lock);
            if (rc < 0) {
                fprintf(stderr, "[fwdisplay] Connection lost\n");
                return -1;
            }
            last_send = time_now();
        }
        usleep(100000);
    }
    if (!g_running) return -1;
    fprintf(stderr, "[fwdisplay] The Mac is in use again\n");
    return 0;
}

/* Index of a display for capture_init(), or -1 */
static int find_display(CGDirectDisplayID display) {
    CGDirectDisplayID ids[16];
    uint32_t count = 0;
    CGGetActiveDisplayList(16, ids, &count);
    for (uint32_t i = 0; i < count; i++) {
        if (ids[i] == display) return (int)i;
    }
    return -1;
}

/* Reshape the virtual display while streaming. The connection and the display
 * stay. Returns 0 if streaming can go on. */
static int resize_display(CGDirectDisplayID display, int width, int height, int fps) {
    double start = time_now();
    capture_begin_resize(width, height);
    if (vdisplay_resize(width, height, fps) < 0) {
        /* The picture will still be complete, just scaled */
        fprintf(stderr, "[fwdisplay] WARNING: The display did not change to %dx%d\n",
                width, height);
    } else {
        int finished = capture_finish_resize(RESIZE_WAIT_SEC) == 0;
        vdisplay_save_place();
        if (finished) {
            fprintf(stderr, "[fwdisplay] Display changed in %.0f ms\n",
                    (time_now() - start) * 1e3);
            return 0;
        }
    }
    if (capture_wait(0) == CAPTURE_STOPPED_BY_USER) return 0;  /* the caller will see it too */

    fprintf(stderr, "[fwdisplay] Restarting screen capture\n");
    capture_cleanup();
    int index = find_display(display);
    if (index < 0 || capture_init(index, fps) < 0) return -1;
    if (s_ipad_draws_cursor) capture_draw_cursor(0);  /* capture_init() turned it on */
    return 0;
}

#else

/* Touches and confirmations are only used on macOS. Elsewhere they still have
 * to be read, or they pile up until the iPad can't send any more. */
static void discard_input(mux_socket_t sock) {
    char buf[256];
#ifdef _WIN32
    u_long available = 0;
    while (ioctlsocket(sock, FIONREAD, &available) == 0 && available > 0) {
        if (recv(sock, buf, sizeof(buf), 0) <= 0) return;
    }
#else
    while (recv(sock, buf, sizeof(buf), MSG_DONTWAIT) > 0) {
        /* keep reading */
    }
#endif
}

#endif /* __APPLE__ */

/* ---------- JPEG encoding ---------- */

typedef struct {
    tjhandle     handle;
    unsigned char *out_buf;
    unsigned long  out_size;
    int quality;
    int target_width;
    int target_height;
    unsigned char *scale_buf;
} encoder_t;

static int encoder_init(encoder_t *enc, int quality, int tw, int th) {
    memset(enc, 0, sizeof(*enc));
    enc->handle = tjInitCompress();
    if (!enc->handle) return -1;
    enc->quality = quality;
    enc->target_width = tw;
    enc->target_height = th;
    enc->scale_buf = NULL;
    return 0;
}

#ifdef __APPLE__
static void encoder_set_size(encoder_t *enc, int tw, int th) {
    enc->target_width = tw;
    enc->target_height = th;
    free(enc->scale_buf);
    enc->scale_buf = NULL;
}
#endif

/* Simple nearest-neighbor downscale from BGRA src to BGRA dst */
static void scale_bgra(const uint8_t *src, int sw, int sh, int sstride,
                        uint8_t *dst, int dw, int dh) {
    for (int y = 0; y < dh; y++) {
        int sy = y * sh / dh;
        const uint8_t *srow = src + sy * sstride;
        uint8_t *drow = dst + y * dw * 4;
        for (int x = 0; x < dw; x++) {
            int sx = x * sw / dw;
            const uint8_t *sp = srow + sx * 4;
            drow[x * 4 + 0] = sp[0];
            drow[x * 4 + 1] = sp[1];
            drow[x * 4 + 2] = sp[2];
            drow[x * 4 + 3] = sp[3];
        }
    }
}

/* Scale a frame to the target size if it has another one. Returns the pixels. */
static const uint8_t *encoder_scale(encoder_t *enc, const capture_frame_t *frame, int *stride) {
    if (frame->width == enc->target_width && frame->height == enc->target_height) {
        *stride = frame->stride;
        return frame->pixels;
    }
    if (!enc->scale_buf) {
        enc->scale_buf = (unsigned char *)malloc(enc->target_width * enc->target_height * 4);
    }
    scale_bgra(frame->pixels, frame->width, frame->height, frame->stride,
               enc->scale_buf, enc->target_width, enc->target_height);
    *stride = enc->target_width * 4;
    return enc->scale_buf;
}

static int encoder_encode(encoder_t *enc,
                           const uint8_t *bgra, int width, int height, int stride) {

    /* Let turbojpeg manage the output buffer (it allocates/reallocs as needed) */
    if (enc->out_buf) {
        tjFree(enc->out_buf);
        enc->out_buf = NULL;
    }
    enc->out_size = 0;

    int rc = tjCompress2(enc->handle,
                         bgra, width, stride, height,
                         TJPF_BGRA,
                         &enc->out_buf, &enc->out_size,
                         JPEG_SAMPLING, enc->quality,
                         TJFLAG_FASTDCT);
    return rc;
}

static void encoder_cleanup(encoder_t *enc) {
    if (enc->handle) tjDestroy(enc->handle);
    if (enc->out_buf) tjFree(enc->out_buf);
    free(enc->scale_buf);
    memset(enc, 0, sizeof(*enc));
}

/* ---------- sending whole pictures ---------- */

static int send_frame(mux_socket_t sock, const unsigned char *jpeg, unsigned long jpeg_size) {
    /* Wire format: [4-byte BE length][JPEG data]. The first byte of the length is
     * always 0: that sets frames apart from the messages in cursor_stream.h. */
    uint32_t hdr = htonl((uint32_t)jpeg_size);
#ifdef __APPLE__
    pthread_mutex_lock(&s_send_lock);
#endif
    int rc = mux_send_all(sock, &hdr, 4);
    if (rc == 0) rc = mux_send_all(sock, jpeg, jpeg_size);
#ifdef __APPLE__
    pthread_mutex_unlock(&s_send_lock);
#endif
    return rc;
}

/* Returns 1, or -1 if sending failed. Adds the size to `bytes`. */
static int send_jpeg(mux_socket_t sock, encoder_t *enc, const uint8_t *pixels, int stride,
                     double captured_at, size_t *bytes) {
    if (encoder_encode(enc, pixels, enc->target_width, enc->target_height, stride) < 0) {
        fprintf(stderr, "[fwdisplay] JPEG encode failed\n");
        return -1;
    }
#ifdef __APPLE__
    acks_frame_sending(captured_at);
#else
    (void)captured_at;
#endif
    if (send_frame(sock, enc->out_buf, enc->out_size) < 0) return -1;
    *bytes += enc->out_size;
    return 1;
}

#ifdef __APPLE__

/* ---------- sending only what has changed ---------- */

typedef struct {
    mux_socket_t sock;
    encoder_t *enc;
    double captured_at;
    int started;
} tiles_context_t;

static int send_tiles_message(void *context, const uint8_t *message, size_t size) {
    tiles_context_t *c = context;
    if (!c->started) {
        c->started = 1;
        acks_frame_sending(c->captured_at);
    }
    /* The cursor can move in between */
    pthread_mutex_lock(&s_send_lock);
    int rc = mux_send_all(c->sock, message, size);
    pthread_mutex_unlock(&s_send_lock);
    return rc;
}

static int make_tiles_jpeg(void *context, const uint8_t *bgra, int width, int height, int stride,
                           const uint8_t **out, size_t *out_size) {
    encoder_t *enc = ((tiles_context_t *)context)->enc;
    if (encoder_encode(enc, bgra, width, height, stride) < 0) return -1;
    *out = enc->out_buf;
    *out_size = enc->out_size;
    return 0;
}

/* Returns 1 if it has sent something, 0 if nothing has changed and `force` is not set,
 * or -1 if sending failed. Adds the size to `bytes`. */
static int send_tiles(mux_socket_t sock, encoder_t *enc, const uint8_t *pixels, int stride,
                      double now, double captured_at, int force, size_t *bytes, int *has_jpeg) {
    tiles_context_t context = { sock, enc, captured_at, 0 };
    lossless_output_t output = { send_tiles_message, make_tiles_jpeg, &context };
    lossless_result_t result;
    int sent = lossless_send(pixels, stride, now, force, &output, &result);
    *bytes += result.bytes;
    *has_jpeg = result.jpeg_tiles > 0;
    return sent;
}

#endif /* __APPLE__ */

/* ---------- main ---------- */

/* Parse a whole number between min and max. Returns 0 on success. */
static int parse_number(const char *option, const char *value,
                        int min, int max, int *out) {
    char *end = NULL;
    long n = value ? strtol(value, &end, 10) : 0;
    if (!value || end == value || *end != '\0' || n < min || n > max) {
        fprintf(stderr, "%s needs a number from %d to %d\n", option, min, max);
        return -1;
    }
    *out = (int)n;
    return 0;
}

/* Wait before connecting again: 1 second at first, longer if it keeps failing */
static void wait_to_reconnect(int *backoff) {
    if (!g_running) return;
    if (*backoff < MAX_BACKOFF) (*backoff)++;
    fprintf(stderr, "[fwdisplay] Reconnecting in %d second%s...\n",
            *backoff, *backoff == 1 ? "" : "s");
    for (int i = 0; i < *backoff && g_running; i++)
        usleep(1000000);
}

static void print_usage(const char *prog) {
    fprintf(stderr,
        "Usage: %s [options]\n"
        "\n"
        "Options:\n"
        "  --monitor N     Display index to capture (default: %d)\n"
        "  --fps N         Target frame rate (default: %d)\n"
        "  --quality N     JPEG quality 1-100 (default: %d)\n"
        "  --width W       Output width (default: %d)\n"
        "  --height H      Output height (default: %d)\n"
#ifndef _WIN32
        "  --daemon, -d    Run in background (log to /tmp/fwdisplay.log)\n"
        "  --log FILE      Log file path (use with --daemon)\n"
#endif
#ifdef __APPLE__
        "  --no-virtual    Don't create virtual display, capture --monitor instead\n"
        "  --jpeg          Always send whole pictures as JPEG, not just what has changed\n"
#endif
        "\n"
#ifdef __APPLE__
        "On macOS, a virtual display is created automatically when connected.\n"
        "Use --no-virtual --monitor N to capture an existing display instead.\n"
        "Turning the iPad to portrait swaps width and height of the virtual display.\n"
#endif
#ifdef _WIN32
        "Prerequisites:\n"
        "  Apple Mobile Device Support (provides usbmuxd for USB communication):\n"
        "    https://github.com/koush/AppleMobileDeviceSupport/releases/tag/v14.5.0.7\n"
        "\n"
        "Windows does not support virtual display creation. The sender captures\n"
        "an existing monitor. To use as a second display, install a virtual\n"
        "display driver such as Virtual Display Driver (VDD):\n"
        "  https://github.com/VirtualDrivers/Virtual-Display-Driver/releases\n"
        "Then run: %s --monitor N  (where N is the virtual display index)\n"
#endif
#ifdef __linux__
        "Linux does not support virtual display creation. The sender captures\n"
        "an existing X11 screen. Use xrandr to create a virtual output if needed.\n"
#endif
        ,
        prog, DEFAULT_MONITOR, DEFAULT_FPS, JPEG_QUALITY,
        DEFAULT_WIDTH, DEFAULT_HEIGHT
#ifdef _WIN32
        , prog
#endif
        );
}

int main(int argc, char **argv) {
#ifdef __APPLE__
    int helper_result;
    if (vdisplay_run_helper(argc, argv, &helper_result)) return helper_result;
#endif

    int monitor = -1;  /* -1 = auto (create virtual display on macOS) */
    int fps     = DEFAULT_FPS;
    int quality = JPEG_QUALITY;
    int width   = DEFAULT_WIDTH;
    int height  = DEFAULT_HEIGHT;
    int daemonize = 0;
    const char *log_path = NULL;
#ifdef __APPLE__
    int no_virtual = 0;
    int only_jpeg = 0;
#endif

    /* Parse arguments */
    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        const char *value = i + 1 < argc ? argv[i + 1] : NULL;

        /* Options with a number */
        int *number = NULL, min = 1, max = 0;
        if (strcmp(arg, "--monitor") == 0)      { number = &monitor; min = 0; max = 15; }
        else if (strcmp(arg, "--fps") == 0)     { number = &fps; max = 120; }
        else if (strcmp(arg, "--quality") == 0) { number = &quality; max = 100; }
        else if (strcmp(arg, "--width") == 0)   { number = &width; min = 16; max = 4096; }
        else if (strcmp(arg, "--height") == 0)  { number = &height; min = 16; max = 4096; }
        if (number) {
            if (parse_number(arg, value, min, max, number) < 0) return 1;
            i++;
            continue;
        }

        if (strcmp(arg, "--daemon") == 0 || strcmp(arg, "-d") == 0)
            daemonize = 1;
        else if (strcmp(arg, "--log") == 0 && value)
            log_path = argv[++i];
#ifdef __APPLE__
        else if (strcmp(arg, "--no-virtual") == 0)
            no_virtual = 1;
        else if (strcmp(arg, "--jpeg") == 0)
            only_jpeg = 1;
#endif
        else if (strcmp(arg, "--help") == 0 || strcmp(arg, "-h") == 0) {
            print_usage(argv[0]);
            return 0;
        } else {
            fprintf(stderr, "Unknown or incomplete option: %s (see --help)\n", arg);
            return 1;
        }
    }

#ifndef _WIN32
    /* Daemonize: fork to background */
    if (daemonize) {
        pid_t pid = fork();
        if (pid < 0) {
            perror("fork");
            return 1;
        }
        if (pid > 0) {
            /* Parent: print child PID and exit */
            fprintf(stderr, "[fwdisplay] Daemon started (PID %d)\n", pid);
            return 0;
        }
        /* Child: new session, redirect output */
        setsid();

        const char *lp = log_path ? log_path : "/tmp/fwdisplay.log";
        FILE *lf = fopen(lp, "a");
        if (lf) {
            dup2(fileno(lf), STDOUT_FILENO);
            dup2(fileno(lf), STDERR_FILENO);
            fclose(lf);
            fprintf(stderr, "[fwdisplay] Logging to %s\n", lp);
        }

        /* Close stdin */
        fclose(stdin);
    }
#endif

    signal(SIGINT, signal_handler);
    signal(SIGTERM, signal_handler);
#ifndef _WIN32
    signal(SIGPIPE, SIG_IGN);
#endif

    fprintf(stderr, "[fwdisplay] Starting...\n");
    fprintf(stderr, "[fwdisplay]   Output: %dx%d @ %d fps, JPEG quality %d\n",
            width, height, fps, quality);

#ifdef __APPLE__
    int use_virtual = (!no_virtual && monitor < 0);
    if (use_virtual)
        fprintf(stderr, "[fwdisplay]   Mode: virtual display (auto-created)\n");
    else
        fprintf(stderr, "[fwdisplay]   Capturing monitor %d\n", monitor >= 0 ? monitor : 0);
#elif defined(_WIN32)
    if (monitor >= 0)
        fprintf(stderr, "[fwdisplay]   Capturing monitor %d\n", monitor);
    else
        fprintf(stderr, "[fwdisplay]   Mode: auto-detect virtual display\n");
#else
    fprintf(stderr, "[fwdisplay]   Capturing monitor %d\n", monitor >= 0 ? monitor : 0);
#endif

    /* Initialize JPEG encoder (reused across connections) */
    encoder_t enc;
    if (encoder_init(&enc, quality, width, height) < 0) {
        fprintf(stderr, "[fwdisplay] ERROR: Failed to init JPEG encoder\n");
        return 1;
    }

#ifndef __APPLE__
    double frame_interval = 1.0 / fps;
#endif

    int backoff = 0;           /* see wait_to_reconnect() */
    int waiting_reported = 0;  /* don't repeat it on every attempt */

    /* Outer reconnect loop */
    while (g_running) {
        if (!waiting_reported)
            fprintf(stderr, "[fwdisplay] Waiting for iOS device on USB...\n");

        /* Connect to usbmuxd and wait for device */
        mux_socket_t listen_sock = mux_connect_daemon();
        if (listen_sock == MUX_INVALID_SOCKET) {
            fprintf(stderr, "[fwdisplay] ERROR: Cannot connect to usbmuxd\n");
#ifdef _WIN32
            fprintf(stderr, "[fwdisplay] Install Apple Mobile Device Support:\n");
            fprintf(stderr, "[fwdisplay]   https://github.com/koush/AppleMobileDeviceSupport/releases/tag/v14.5.0.7\n");
#else
            fprintf(stderr, "[fwdisplay] Is usbmuxd running?\n");
#endif
            usleep(3000000);
            continue;
        }

        g_active_sock = listen_sock;
        int devices[MAX_DEVICES];
        int device_count = mux_wait_for_devices(listen_sock, devices, MAX_DEVICES);
        g_active_sock = MUX_INVALID_SOCKET;
        mux_close(listen_sock);

        if (!g_running) break;
        if (device_count < 0) {
            fprintf(stderr, "[fwdisplay] ERROR: Device discovery failed\n");
            usleep(2000000);
            continue;
        }

        /* Connect to the iPad app, on whichever device it is running */
        mux_socket_t sock = MUX_INVALID_SOCKET;
        for (int i = 0; i < device_count && sock == MUX_INVALID_SOCKET; i++)
            sock = mux_connect_device(devices[i], DEFAULT_PORT);
        if (sock == MUX_INVALID_SOCKET) {
            if (!waiting_reported) {
                fprintf(stderr, "[fwdisplay] FWDisplay is not open on any of %d connected "
                                "device(s), will keep trying\n", device_count);
                waiting_reported = 1;
            }
            usleep(2000000);
            continue;
        }
        waiting_reported = 0;
        fprintf(stderr, "[fwdisplay] Connected!\n");
        g_active_sock = sock;
        double connected_at = time_now();

#ifdef __APPLE__
        /* There is nothing to show yet */
        if (mac_is_away() && wait_while_away(sock) < 0) {
            g_active_sock = MUX_INVALID_SOCKET;
            mux_close(sock);
            wait_to_reconnect(&backoff);
            continue;
        }
#endif

        /* Create virtual display and init capture now that we have a connection */
        int capture_display = 0;
#ifdef __APPLE__
        CGDirectDisplayID vdid = 0;
        int portrait = s_portrait;  /* what the display is set up for */
        if (use_virtual) {
            /* In any other shape, macOS would forget where the display was placed. If the
             * iPad is held differently now, the display is turned as soon as it streams. */
            int placed = vdisplay_placed_portrait();
            if (placed >= 0) portrait = placed;
            orient(portrait, &width, &height);
            encoder_set_size(&enc, width, height);
            vdid = vdisplay_create(width, height, fps);
            if (vdid == 0) {
                fprintf(stderr, "[fwdisplay] ERROR: Failed to create virtual display\n");
                g_active_sock = MUX_INVALID_SOCKET;
                mux_close(sock);
                wait_to_reconnect(&backoff);
                continue;
            }
            fprintf(stderr, "[fwdisplay] Virtual display created (ID: %u)\n", vdid);
            fprintf(stderr, "[fwdisplay]   %dx%d @ %d Hz\n", width, height, fps);

            usleep(1000000); /* give the system a moment to register */
            capture_display = find_display(vdid);
            if (capture_display < 0) {
                fprintf(stderr, "[fwdisplay] ERROR: Virtual display not found\n");
                vdisplay_destroy();
                g_active_sock = MUX_INVALID_SOCKET;
                mux_close(sock);
                wait_to_reconnect(&backoff);
                continue;
            }
        } else {
            capture_display = (monitor >= 0) ? monitor : 0;
        }
#elif defined(_WIN32)
        if (monitor >= 0) {
            capture_display = monitor;
        } else {
            /* Auto-detect virtual display */
            capture_display = capture_find_virtual_display();
            if (capture_display < 0) {
                fprintf(stderr, "[fwdisplay] No virtual display found, using primary monitor\n");
                capture_display = 0;
            }
        }
#else
        capture_display = (monitor >= 0) ? monitor : 0;
#endif

        if (capture_init(capture_display, fps) < 0) {
            fprintf(stderr, "[fwdisplay] ERROR: Failed to init screen capture\n");
#ifdef __APPLE__
            if (use_virtual) vdisplay_destroy();
#endif
            g_active_sock = MUX_INVALID_SOCKET;
            mux_close(sock);
            wait_to_reconnect(&backoff);
            continue;
        }

        fprintf(stderr, "[fwdisplay] Streaming - press Ctrl-C to stop.\n");

#ifdef __APPLE__
        /* Start touch input reader thread */
        {
            CGDirectDisplayID ids[16];
            uint32_t id_count = 0;
            CGGetActiveDisplayList(16, ids, &id_count);
            CGDirectDisplayID display = (uint32_t)capture_display < id_count
                                        ? ids[capture_display] : CGMainDisplayID();
            acks_reset();
            s_ipad_draws_cursor = 0;
            s_ipad_takes_tiles = 0;
            touch_start(sock, display, on_ack, on_features, on_orientation);
        }
#endif

        /* Inner streaming loop */
        uint64_t frame_count = 0;
        uint64_t reported_count = 0;
        double report_time = time_now();
#ifdef __APPLE__
        double last_send = time_now();
        double away_checked_at = 0;
        int tiles_ready = 0;    /* whether the iPad has what lossless.c thinks it has */
        int jpeg_count = 0;     /* since the last report */
#endif
        size_t sent_bytes = 0;  /* since the last report */

        while (g_running) {
#ifdef __APPLE__
            if (time_now() - away_checked_at >= AWAY_CHECK_SEC) {
                if (mac_is_away()) {
                    if (wait_while_away(sock) < 0) break;
                    capture_frame_t old;
                    capture_grab(&old);  /* skip the one from the locked screen */
                    tiles_ready = 0;     /* the iPad has cleared its picture */
                    last_send = time_now();  /* give the first frame time to arrive */
                    /* Leave the break out of the statistics */
                    acks_take_stats();
                    cursor_stream_take_stats();
                    report_time = time_now();
                    reported_count = frame_count;
                    sent_bytes = 0;
                    jpeg_count = 0;
                }
                if (use_virtual) vdisplay_note_shape();
                away_checked_at = time_now();
            }

            if (use_virtual && s_portrait != portrait) {
                portrait = s_portrait;
                int old_width = width;
                orient(portrait, &width, &height);
                if (width != old_width) {
                    fprintf(stderr, "[fwdisplay] iPad turned to %s, changing the display to %dx%d\n",
                            portrait ? "portrait" : "landscape", width, height);
                    encoder_set_size(&enc, width, height);
                    tiles_ready = 0;
                    if (resize_display(vdid, width, height, fps) < 0) {
                        fprintf(stderr, "[fwdisplay] ERROR: Failed to restart screen capture\n");
                        break;
                    }
                    last_send = time_now();  /* give the first frame time to arrive */
                }
            }

            /* Send as soon as something changes. Wait for the iPad first, so
             * that what gets captured afterwards is as fresh as possible. */
            double keepalive = last_send + KEEPALIVE_SEC;
            acks_wait_for_room(keepalive);
            /* Exact pixels may have to follow even if nothing changes any more */
            double due = tiles_ready ? fmin(keepalive, lossless_due()) : keepalive;
            int changed = 0;
            while (g_running &&
                   (changed = capture_wait(fmax(0, fmin(0.1, due - time_now())))) == 0 &&
                   time_now() < due &&
                   (!use_virtual || s_portrait == portrait)) {
                /* keep waiting */
            }
            if (changed == 0 && use_virtual && s_portrait != portrait) continue;
            if (changed == CAPTURE_STOPPED_BY_USER) {
                fprintf(stderr, "[fwdisplay] Stopped from the menu bar, exiting\n");
                g_running = 0;
            }
            if (!g_running || changed < 0) break;
#else
            double t0 = time_now();
            discard_input(sock);
#endif

            /* Capture screen */
            capture_frame_t frame;
            if (capture_grab(&frame) < 0) {
                fprintf(stderr, "[fwdisplay] Capture failed, retrying...\n");
                usleep(100000);
                continue;
            }

            int stride = 0;
            const uint8_t *pixels = encoder_scale(&enc, &frame, &stride);
            int sent;
#ifdef __APPLE__
            double now = time_now();
            if (s_ipad_takes_tiles && !only_jpeg) {
                if (!tiles_ready && lossless_reset(width, height) < 0) {
                    fprintf(stderr, "[fwdisplay] ERROR: Out of memory\n");
                    break;
                }
                tiles_ready = 1;
                int has_jpeg = 0;
                sent = send_tiles(sock, &enc, pixels, stride, now, changed ? frame.captured_at : 0,
                                  now >= keepalive, &sent_bytes, &has_jpeg);
                if (sent == 0) continue;  /* nothing looks different */
                jpeg_count += has_jpeg;
            } else {
                sent = send_jpeg(sock, &enc, pixels, stride, frame.captured_at, &sent_bytes);
            }
            last_send = now;
#else
            sent = send_jpeg(sock, &enc, pixels, stride, frame.captured_at, &sent_bytes);
#endif
            if (sent < 0) {
                fprintf(stderr, "[fwdisplay] Connection lost\n");
                break;
            }

            frame_count++;
            double elapsed = time_now() - report_time;
            if (elapsed >= REPORT_SEC) {
                fprintf(stderr, "[fwdisplay] %llu frames | %.1f fps | %lu KB/frame",
                        (unsigned long long)frame_count,
                        (frame_count - reported_count) / elapsed,
                        (unsigned long)(sent_bytes / 1024 / (frame_count - reported_count)));
                sent_bytes = 0;
#ifdef __APPLE__
                if (jpeg_count > 0) fprintf(stderr, " | %d with JPEG", jpeg_count);
                jpeg_count = 0;
                delay_stats_t d = acks_take_stats();
                if (d.count > 0) {
                    fprintf(stderr, " | shown %.1f fps | delay %.0f ms (max %.0f), on iPad %.0f, decode %.0f",
                            d.count / elapsed, d.delay / d.count * 1e3, d.max_delay * 1e3,
                            d.ipad / d.count * 1e3, d.decode / d.count * 1e3);
                }
                cursor_stats_t c = cursor_stream_take_stats();
                if (c.count > 0) {
                    fprintf(stderr, " | cursor %.0f/s, delay %.0f ms (max %.0f)",
                            c.count / elapsed, c.delay / c.count * 1e3, c.max_delay * 1e3);
                }
#endif
                fprintf(stderr, "\n");
                reported_count = frame_count;
                report_time = time_now();
            }

#ifndef __APPLE__
            /* Frame rate control: sleep for the bulk, spin-wait for precision */
            double target = t0 + frame_interval;
            double remaining = target - time_now();
            if (remaining > 0.002) {
                usleep((unsigned)((remaining - 0.001) * 1e6));
            }
            while (time_now() < target) {
                /* spin */
            }
#endif
        }

        g_active_sock = MUX_INVALID_SOCKET;
#ifdef __APPLE__
        touch_stop();
        cursor_stream_stop();
#endif
        mux_close(sock);
        capture_cleanup();
#ifdef __APPLE__
        if (use_virtual) {
            vdisplay_destroy();
            fprintf(stderr, "[fwdisplay] Virtual display removed\n");
        }
#endif

        if (time_now() - connected_at >= STABLE_SEC) backoff = 0;
        wait_to_reconnect(&backoff);
    }

    fprintf(stderr, "\n[fwdisplay] Shutting down.\n");
    encoder_cleanup(&enc);
#ifdef __APPLE__
    lossless_cleanup();
#endif
    return 0;
}
