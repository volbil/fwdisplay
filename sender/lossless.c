/*
 * lossless.c -- send only what has changed, with exact colors (macOS)
 */

#include "lossless.h"

#include <dispatch/dispatch.h>
#include <lz4.h>
#include <lz4hc.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define TILE         32            /* pixels, the iPad app uses the same */
#define TILE_BYTES   (TILE * TILE * 4)
#define PIECE_BYTES  (128 * 1024)  /* unpacked; the iPad has two cores to share them */

/* USB carries some 27 MB/s to an iPad 2 */
#define FRAME_BYTES  (440 * 1024)  /* what fits in 1/60 s */
#define ONCE_BYTES   (1000 * 1024) /* for a single change: 40 ms, no more than a JPEG takes
                                    * until it is unpacked, too */
#define LARGE_BYTES  (200 * 1024)
#define BURST_SEC    0.15          /* between two large changes, then they are not single */

#define CALM_SEC     0.4           /* without a change, then a tile is not part of a video */
#define CALM_BYTES   (120 * 1024)  /* what may still change when a video is over */
#define PHOTO_BYTES  1800          /* a tile that LZ4 does not get below this is a photo */
#define MOVING_TIMES 3             /* changes in a row, then a tile is part of a video */
#define JPEG_BYTES   (100 * 1024)  /* to leave for the JPEG of a video */
#define EXACT_BYTES  (350 * 1024)  /* below this it does not take a JPEG at all */

#define MOVE_TILES   40            /* look for scrolling if more tiles than this change */
#define MOVE_VOTES   64            /* rows of tiles that must have moved the same way */
#define MAX_MOVES    2             /* different ways at the same time */

enum { MSG_BEGIN = 4, MSG_MOVE = 5, MSG_PIXELS = 6, MSG_JPEG = 7, MSG_SHOW = 8 };

typedef struct { int x0, y0, x1, y1; } area_t;  /* in tiles, x1 and y1 not included */

enum { TILE_SAME, TILE_WAITS, TILE_MOVES, TILE_SENT };

typedef struct {
    double   changed_at;
    uint16_t changes;    /* without a longer break than CALM_SEC */
    uint32_t bytes;      /* estimated size when packed, if it is not the same */
    int16_t  dy;         /* if it moves: how much further down it was */
    uint8_t  known;      /* the iPad has some picture of it */
    uint8_t  state;
} tile_t;

static int      s_width, s_height, s_cols, s_rows;
static uint8_t *s_current;     /* the newest picture */
static uint8_t *s_shown;       /* what the iPad has, without the JPEG on top */
static tile_t  *s_tiles;
static uint64_t *s_hashes[3];  /* of the rows of all tiles: in s_current, s_shown and the
                                * picture before the current one */
static int      s_has_hashes;  /* of the current picture */
static area_t   s_video;       /* where the JPEG is */
static int      s_has_video;
static int      s_scroll;      /* how far the picture has moved below it, 0 if it has not */
static double   s_large_at;
static int      s_has_current;
static double   s_due = INFINITY;

/* ---------- tiles ---------- */

static int tile_width(int col)  { return (col + 1) * TILE > s_width ? s_width - col * TILE : TILE; }
static int tile_height(int row) { return (row + 1) * TILE > s_height ? s_height - row * TILE : TILE; }

static uint8_t *pixel(uint8_t *picture, int x, int y) {
    return picture + ((size_t)y * s_width + x) * 4;
}

static void copy_tile(uint8_t *to, uint8_t *from, int col, int row) {
    for (int y = row * TILE, end = y + tile_height(row); y < end; y++)
        memcpy(pixel(to, col * TILE, y), pixel(from, col * TILE, y), (size_t)tile_width(col) * 4);
}

static int tile_differs(int col, int row) {
    for (int y = row * TILE, end = y + tile_height(row); y < end; y++) {
        if (memcmp(pixel(s_current, col * TILE, y), pixel(s_shown, col * TILE, y),
                   (size_t)tile_width(col) * 4) != 0) return 1;
    }
    return 0;
}

/* LZ4 can only shorten what repeats, and that is mostly the pixel to the left or
 * above. Counting the other ones takes much less time than packing. */
static uint32_t estimate_tile(int col, int row) {
    uint32_t count = 0;
    int x0 = col * TILE, width = tile_width(col);
    for (int y = row * TILE, end = y + tile_height(row); y < end; y++) {
        const uint32_t *p = (const uint32_t *)pixel(s_current, x0, y);
        const uint32_t *above = y > row * TILE ? p - s_width : p;
        uint32_t in_row = 0;
        if (above == p) {
            for (int x = 1; x < width; x++) in_row += p[x] != p[x - 1];
        } else {
            for (int x = 1; x < width; x++) in_row += (p[x] != p[x - 1]) & (p[x] != above[x]);
        }
        count += in_row;
    }
    return 40 + count * 4;
}

/* ---------- scrolling ---------- */

static uint64_t hash_row(const uint8_t *p, int width) {
    uint64_t h = 0x9E3779B97F4A7C15u;
    for (int i = 0; i + 2 <= width; i += 2, p += 8) {
        uint64_t v;
        memcpy(&v, p, 8);
        h = (h ^ v) * 0xD6E8FEB86659FD93u;
        h ^= h >> 32;
    }
    return h;
}

static void hash_picture(uint8_t *picture, uint64_t *hashes) {
    dispatch_apply((size_t)s_cols, DISPATCH_APPLY_AUTO, ^(size_t col) {
        for (int y = 0; y < s_height; y++)
            hashes[col * s_height + y] = hash_row(pixel(picture, (int)col * TILE, y),
                                                  tile_width((int)col));
    });
}

/* How far down most of the changed rows were before. Returns 0 if they were nowhere.
 * Sets `matches` to how many of `changed` rows were there. */
static int find_move(const uint64_t *before, int *matches, int *changed) {
    enum { SLOTS = 8192 };  /* more than twice the largest height */
    static struct { uint64_t hash; int16_t y; } slots[SLOTS];
    static int votes[2 * 4096 + 1];
    memset(votes, 0, sizeof(votes));
    *changed = 0;

    for (int col = 0; col < s_cols; col++) {
        const uint64_t *now = s_hashes[0] + col * s_height, *old = before + col * s_height;
        memset(slots, 0, sizeof(slots));
        for (int y = 0; y < s_height; y++) {
            unsigned i = (unsigned)(old[y] >> 40) % SLOTS;
            while (slots[i].hash != 0 && slots[i].hash != old[y]) i = (i + 1) % SLOTS;
            /* Rows that look alike, like empty ones, don't tell anything */
            slots[i].y = slots[i].hash == 0 ? (int16_t)y : -1;
            slots[i].hash = old[y];
        }
        for (int y = 0; y < s_height; y++) {
            if (now[y] == old[y] || s_tiles[y / TILE * s_cols + col].state != TILE_WAITS) continue;
            ++*changed;
            unsigned i = (unsigned)(now[y] >> 40) % SLOTS;
            while (slots[i].hash != 0 && slots[i].hash != now[y]) i = (i + 1) % SLOTS;
            if (slots[i].hash != 0 && slots[i].y >= 0) votes[slots[i].y - y + 4096]++;
        }
    }
    int best = 4096;
    for (int i = 0; i <= 2 * 4096; i++) {
        if (votes[i] > votes[best]) best = i;
    }
    *matches = votes[best];
    return votes[best] >= MOVE_VOTES ? best - 4096 : 0;
}

static int tile_moved(int col, int row, int dy) {
    int y0 = row * TILE, y1 = y0 + tile_height(row);
    if (y0 + dy < 0 || y1 + dy > s_height) return 0;
    const uint64_t *now = s_hashes[0] + col * s_height, *old = s_hashes[1] + col * s_height;
    for (int y = y0; y < y1; y++) {
        if (now[y] != old[y + dy]) return 0;
    }
    /* Different pixels can have the same hash */
    for (int y = y0; y < y1; y++) {
        if (memcmp(pixel(s_current, col * TILE, y), pixel(s_shown, col * TILE, y + dy),
                   (size_t)tile_width(col) * 4) != 0) return 0;
    }
    /* It must have been known to the iPad there */
    for (int r = (y0 + dy) / TILE; r <= (y1 + dy - 1) / TILE; r++) {
        if (!s_tiles[r * s_cols + col].known) return 0;
    }
    return 1;
}

static void find_moves(int had_hashes) {
    int matches, changed;
    hash_picture(s_shown, s_hashes[1]);
    s_scroll = 0;
    if (s_has_video && had_hashes) {
        /* What is below the JPEG is out of date, so compare with the previous picture.
         * Rows without a match are common even then: many look alike. */
        int dy = find_move(s_hashes[2], &matches, &changed);
        if (matches * 4 > changed) s_scroll = dy;
    }
    for (int i = 0; i < MAX_MOVES; i++) {
        int dy = find_move(s_hashes[1], &matches, &changed), found = 0;
        if (dy == 0) return;
        for (int row = 0; row < s_rows; row++) {
            for (int col = 0; col < s_cols; col++) {
                tile_t *t = &s_tiles[row * s_cols + col];
                if (t->state != TILE_WAITS || !tile_moved(col, row, dy)) continue;
                t->state = TILE_MOVES;
                t->dy = (int16_t)dy;
                found = 1;
            }
        }
        if (!found) return;
    }
}

/* ---------- messages ---------- */

static uint8_t *put_header(uint8_t *p, int type, size_t length) {
    p[0] = (uint8_t)type;
    p[1] = (uint8_t)(length >> 16);
    p[2] = (uint8_t)(length >> 8);
    p[3] = (uint8_t)length;
    return p + 4;
}

static uint8_t *put_numbers(uint8_t *p, const int *numbers, int count) {
    for (int i = 0; i < count; i++) {
        *p++ = (uint8_t)(numbers[i] >> 8);
        *p++ = (uint8_t)numbers[i];
    }
    return p;
}

/* Sends small messages together: a packet for each one would take longer */
typedef struct {
    const lossless_output_t *out;
    uint8_t buffer[16 * 1024];
    size_t used, sent;
} writer_t;

static int writer_flush(writer_t *w) {
    if (w->used == 0) return 0;
    if (w->out->send(w->out->context, w->buffer, w->used) != 0) return -1;
    w->sent += w->used;
    w->used = 0;
    return 0;
}

static int writer_add(writer_t *w, const uint8_t *message, size_t size) {
    if (w->used + size > sizeof(w->buffer) && writer_flush(w) < 0) return -1;
    if (size <= sizeof(w->buffer)) {
        memcpy(w->buffer + w->used, message, size);
        w->used += size;
        return 0;
    }
    if (w->out->send(w->out->context, message, size) != 0) return -1;
    w->sent += size;
    return 0;
}

/* The next rectangle of tiles in a state, or 0 if there is none left. Takes them out of
 * `left`. Tiles that move only go together if they move the same way. */
static int next_area(uint8_t *left, int state, int max_tiles, area_t *area) {
    for (int i = 0; i < s_cols * s_rows; i++) {
        if (!left[i] || s_tiles[i].state != state) continue;
        int col = i % s_cols, row = i / s_cols, dy = s_tiles[i].dy;
        #define FITS(c, r) (left[(r) * s_cols + (c)] && \
                            s_tiles[(r) * s_cols + (c)].state == state && \
                            (state != TILE_MOVES || s_tiles[(r) * s_cols + (c)].dy == dy))
        int x1 = col + 1, y1 = row + 1;
        while (x1 < s_cols && x1 - col < max_tiles && FITS(x1, row)) x1++;
        for (; y1 < s_rows && (y1 + 1 - row) * (x1 - col) <= max_tiles; y1++) {
            int c = col;
            while (c < x1 && FITS(c, y1)) c++;
            if (c < x1) break;
        }
        #undef FITS
        for (int r = row; r < y1; r++) memset(left + r * s_cols + col, 0, (size_t)(x1 - col));
        *area = (area_t){ col, row, x1, y1 };
        return 1;
    }
    return 0;
}

static void area_pixels(area_t a, int *numbers) {
    numbers[0] = a.x0 * TILE;
    numbers[1] = a.y0 * TILE;
    numbers[2] = (a.x1 * TILE > s_width ? s_width : a.x1 * TILE) - numbers[0];
    numbers[3] = (a.y1 * TILE > s_height ? s_height : a.y1 * TILE) - numbers[1];
}

/* Returns a complete message to free(), or NULL */
static uint8_t *pack_pixels(area_t area, int level, size_t *size) {
    int n[4];
    area_pixels(area, n);
    size_t row_bytes = (size_t)n[2] * 4, bytes = row_bytes * n[3];
    int bound = LZ4_compressBound((int)bytes);
    uint8_t *message = malloc(12 + (size_t)bound), *rows = NULL;
    const uint8_t *from = pixel(s_current, n[0], n[1]);
    if (message && n[2] != s_width) {
        rows = malloc(bytes);
        for (int y = 0; rows && y < n[3]; y++)
            memcpy(rows + y * row_bytes, pixel(s_current, n[0], n[1] + y), row_bytes);
        from = rows;
    }
    int packed = 0;
    if (message && from) {
        packed = level > 0
            ? LZ4_compress_HC((const char *)from, (char *)message + 12, (int)bytes, bound, level)
            : LZ4_compress_default((const char *)from, (char *)message + 12, (int)bytes, bound);
    }
    free(rows);
    if (packed <= 0) {
        free(message);
        return NULL;
    }
    put_numbers(put_header(message, MSG_PIXELS, 8 + (size_t)packed), n, 4);
    *size = 12 + (size_t)packed;
    return message;
}

/* Packs on all cores and sends each piece as soon as it is ready */
static int send_pixels(writer_t *w, uint8_t *left, int tiles) {
    typedef struct { area_t area; uint8_t *message; size_t size; } piece_t;
    piece_t *pieces = malloc(sizeof(piece_t) * (size_t)tiles);
    if (!pieces) return -1;
    int count = 0;
    while (count < tiles &&
           next_area(left, TILE_SENT, PIECE_BYTES / TILE_BYTES, &pieces[count].area)) count++;

    /* Packing better takes longer, but only pays off while USB has to wait for it */
    int level = 9, rc = 0;
    if (count == 1) {
        pieces[0].message = pack_pixels(pieces[0].area, level, &pieces[0].size);
        rc = pieces[0].message ? writer_add(w, pieces[0].message, pieces[0].size) : -1;
        free(pieces[0].message);
        free(pieces);
        return rc;
    }

    __block pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    __block int ready_count = 0;
    int *ready = malloc(sizeof(int) * (size_t)count);
    dispatch_semaphore_t any_ready = dispatch_semaphore_create(0);
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    for (int i = 0; i < count; i++) {
        dispatch_async(queue, ^{
            pieces[i].message = pack_pixels(pieces[i].area, level, &pieces[i].size);
            pthread_mutex_lock(&lock);
            ready[ready_count++] = i;
            pthread_mutex_unlock(&lock);
            dispatch_semaphore_signal(any_ready);
        });
    }
    for (int sent = 0; sent < count; sent++) {
        /* Don't keep the iPad waiting for what is ready */
        if (dispatch_semaphore_wait(any_ready, DISPATCH_TIME_NOW) != 0) {
            if (rc == 0) rc = writer_flush(w);
            dispatch_semaphore_wait(any_ready, DISPATCH_TIME_FOREVER);
        }
        pthread_mutex_lock(&lock);
        piece_t *piece = &pieces[ready[sent]];
        pthread_mutex_unlock(&lock);
        if (!piece->message) rc = -1;
        if (rc == 0) rc = writer_add(w, piece->message, piece->size);
        free(piece->message);
    }
    dispatch_release(any_ready);
    free(ready);
    free(pieces);
    return rc;
}

/* ---------- what to send ---------- */

static int in_area(area_t a, int col, int row) {
    return col >= a.x0 && col < a.x1 && row >= a.y0 && row < a.y1;
}

static int area_size(area_t a) {
    return a.x1 > a.x0 ? (a.x1 - a.x0) * (a.y1 - a.y0) : 0;
}

static void area_add(area_t *a, int col, int row) {
    if (area_size(*a) == 0) {
        *a = (area_t){ col, row, col + 1, row + 1 };
        return;
    }
    if (col < a->x0) a->x0 = col;
    if (row < a->y0) a->y0 = row;
    if (col >= a->x1) a->x1 = col + 1;
    if (row >= a->y1) a->y1 = row + 1;
}

/* Whether so much of a line of tiles is moving that it belongs to the video beside it */
static int line_moves(int x0, int y0, int x1, int y1, double now) {
    if (x0 < 0 || y0 < 0 || x1 > s_cols || y1 > s_rows) return 0;
    int moving = 0, all = (x1 - x0) * (y1 - y0);
    for (int row = y0; row < y1; row++) {
        for (int col = x0; col < x1; col++) {
            const tile_t *t = &s_tiles[row * s_cols + col];
            moving += t->state == TILE_WAITS && t->changed_at == now && t->changes >= MOVING_TIMES;
        }
    }
    return moving >= 2 && moving * 5 >= all;
}

/* Smooth and dark parts of a video are small enough to send as exact pixels, but then the
 * edge of the JPEG can be seen in the middle of the video. Returns 1 if it had to grow. */
static int grow_video(double now) {
    area_t *v = &s_video;
    int grown = 0, more = 1;
    while (more) {
        more = 0;
        if (line_moves(v->x0, v->y0 - 1, v->x1, v->y0, now)) v->y0--, more = 1;
        if (line_moves(v->x0, v->y1, v->x1, v->y1 + 1, now)) v->y1++, more = 1;
        if (line_moves(v->x0 - 1, v->y0, v->x0, v->y1, now)) v->x0--, more = 1;
        if (line_moves(v->x1, v->y0, v->x1 + 1, v->y1, now)) v->x1++, more = 1;
        grown |= more;
    }
    return grown;
}

/* Marks the tiles to send as exact pixels. The other ones that wait are covered by the
 * JPEG. Returns 1 if that is needed, too. */
static int choose_tiles(double now) {
    #define EACH_WAITING(t, col, row) \
        for (int row = 0; row < s_rows; row++) for (int col = 0; col < s_cols; col++) \
            for (tile_t *t = &s_tiles[row * s_cols + col]; t && t->state == TILE_WAITS; t = NULL)

    size_t inside = 0, outside = 0, hot = 0;
    int video_changed = 0;
    area_t photos = { 0, 0, 0, 0 }, moving = { 0, 0, 0, 0 };
    EACH_WAITING(t, col, row) {
        int is_hot = now - t->changed_at < CALM_SEC;
        if (is_hot) hot += t->bytes;
        if (s_has_video && in_area(s_video, col, row)) {
            inside += t->bytes;
            if (is_hot) area_add(&moving, col, row);
        } else {
            outside += t->bytes;
            if (t->bytes > PHOTO_BYTES) area_add(&photos, col, row);
        }
    }
    /* Tiles that have changed back to what the iPad has under the JPEG count, too */
    for (int row = 0; s_has_video && row < s_rows; row++) {
        for (int col = 0; col < s_cols; col++) {
            if (in_area(s_video, col, row) && s_tiles[row * s_cols + col].changed_at == now)
                video_changed = 1;
        }
    }

    if (s_has_video && (hot <= CALM_BYTES || inside + outside <= EXACT_BYTES)) {
        if (inside + outside <= ONCE_BYTES) {
            /* The video is over or small, and this is all that is left of it */
            EACH_WAITING(t, col, row) t->state = TILE_SENT;
            s_has_video = 0;
            return 0;
        }
        size_t room = FRAME_BYTES;
        EACH_WAITING(t, col, row) {
            if (in_area(s_video, col, row) && (now - t->changed_at < CALM_SEC || t->bytes > room))
                continue;
            room -= t->bytes < room ? t->bytes : room;
            t->state = TILE_SENT;
        }
        return video_changed;
    }

    size_t limit = now - s_large_at < BURST_SEC || s_has_video ? FRAME_BYTES : ONCE_BYTES;
    if (outside > LARGE_BYTES) s_large_at = now;
    int added = 0;
    if (outside > limit && area_size(photos) > 0) {
        if (s_has_video) {
            area_add(&s_video, photos.x0, photos.y0);
            area_add(&s_video, photos.x1 - 1, photos.y1 - 1);
        } else {
            s_video = photos;
        }
        s_has_video = added = 1;
    }
    if (!s_has_video) {
        EACH_WAITING(t, col, row) t->state = TILE_SENT;
        return 0;
    }
    added |= grow_video(now);

    size_t room = FRAME_BYTES - JPEG_BYTES;
    EACH_WAITING(t, col, row) {
        if (in_area(s_video, col, row)) continue;
        t->state = TILE_SENT;
        room -= t->bytes < room ? t->bytes : room;
    }
    /* While scrolling, exact tiles are not lost: they can move with the next picture.
     * Start with those that stay on the screen the longest. */
    for (int i = 0; s_has_video && !added && s_scroll != 0 && i < s_cols * s_rows; i++) {
        tile_t *t = &s_tiles[s_scroll > 0 ? s_cols * s_rows - 1 - i : i];
        if (t->state != TILE_WAITS || t->bytes > room) continue;
        room -= t->bytes;
        t->state = TILE_SENT;
    }
    /* If only a smaller part is still moving, use what is left of the time to replace
     * the rest below the JPEG, then make that smaller */
    if (!added && area_size(moving) > 0 && area_size(moving) * 10 < area_size(s_video) * 7) {
        int missing = 0;
        EACH_WAITING(t, col, row) {
            if (in_area(moving, col, row)) continue;
            if (t->bytes > room) {
                missing = 1;
                continue;
            }
            room -= t->bytes;
            t->state = TILE_SENT;
        }
        if (!missing) {
            s_video = moving;
            return 1;
        }
    }
    return added || video_changed;
    #undef EACH_WAITING
}

/* ---------- interface ---------- */

int lossless_reset(int width, int height) {
    if (width != s_width || height != s_height || !s_tiles) {
        lossless_cleanup();
        s_width = width;
        s_height = height;
        s_cols = (width + TILE - 1) / TILE;
        s_rows = (height + TILE - 1) / TILE;
        size_t rows = (size_t)s_cols * s_height;
        s_current = malloc((size_t)width * height * 4);
        s_shown = malloc((size_t)width * height * 4);
        s_tiles = malloc(sizeof(tile_t) * (size_t)s_cols * s_rows);
        s_hashes[0] = malloc(sizeof(uint64_t) * rows);
        s_hashes[1] = malloc(sizeof(uint64_t) * rows);
        s_hashes[2] = malloc(sizeof(uint64_t) * rows);
        if (!s_current || !s_shown || !s_tiles || !s_hashes[0] || !s_hashes[1] || !s_hashes[2]) {
            lossless_cleanup();
            return -1;
        }
    }
    memset(s_tiles, 0, sizeof(tile_t) * (size_t)s_cols * s_rows);
    memset(s_shown, 0, (size_t)width * height * 4);
    s_has_current = 0;
    s_has_hashes = 0;
    s_scroll = 0;
    s_has_video = 0;
    s_large_at = -INFINITY;
    s_due = INFINITY;
    return 0;
}

int lossless_send(const uint8_t *bgra, int stride, double now, int force,
                  const lossless_output_t *out, lossless_result_t *result) {
    memset(result, 0, sizeof(*result));
    int tiles = s_cols * s_rows, waiting = 0;

    /* What has changed since the last picture */
    for (int y = 0; y < s_height; y++) {
        const uint8_t *from = bgra + (size_t)y * stride;
        uint8_t *to = pixel(s_current, 0, y);
        tile_t *row = &s_tiles[y / TILE * s_cols];
        if (memcmp(to, from, (size_t)s_width * 4) == 0 && s_has_current) continue;
        for (int col = 0; col < s_cols; col++) {
            size_t offset = (size_t)col * TILE * 4, bytes = (size_t)tile_width(col) * 4;
            if (memcmp(to + offset, from + offset, bytes) != 0 || !s_has_current) {
                tile_t *t = &row[col];
                if (t->changed_at != now) {
                    if (now - t->changed_at >= CALM_SEC) t->changes = 0;
                    if (t->changes < UINT16_MAX) t->changes++;
                }
                t->changed_at = now;
                memcpy(to + offset, from + offset, bytes);
            }
        }
    }
    s_has_current = 1;
    /* What differs from the iPad */
    for (int i = 0; i < tiles; i++) {
        tile_t *t = &s_tiles[i];
        t->state = !t->known || tile_differs(i % s_cols, i / s_cols) ? TILE_WAITS : TILE_SAME;
        waiting += t->state == TILE_WAITS;
    }
    int had_hashes = s_has_hashes;
    s_has_hashes = waiting > MOVE_TILES;
    if (s_has_hashes) {
        uint64_t *previous = s_hashes[0];
        s_hashes[0] = s_hashes[2];
        s_hashes[2] = previous;
        hash_picture(s_current, s_hashes[0]);
        find_moves(had_hashes);
    }
    for (int i = 0; i < tiles; i++) {
        if (s_tiles[i].state == TILE_WAITS)
            s_tiles[i].bytes = estimate_tile(i % s_cols, i / s_cols);
    }

    int had_video = s_has_video;
    int need_jpeg = choose_tiles(now);
    int left_over = 0;
    for (int i = 0; i < tiles; i++) {
        result->tiles += s_tiles[i].state == TILE_SENT;
        result->moved_tiles += s_tiles[i].state == TILE_MOVES;
        left_over |= s_tiles[i].state == TILE_WAITS;
    }
    s_due = s_has_video || left_over ? now + 0.05 : INFINITY;
    int changes = result->tiles + result->moved_tiles;
    if (changes == 0 && !need_jpeg && had_video == s_has_video && !force) return 0;

    writer_t *w = malloc(sizeof(*w));
    uint8_t *left = malloc((size_t)tiles);
    if (!w || !left) {
        free(w);
        free(left);
        return -1;
    }
    w->out = out;
    w->used = w->sent = 0;

    int bitmap = (tiles + 7) / 8, rc = 0;
    uint8_t *begin = calloc(1, 8 + (size_t)bitmap);
    if (!begin) rc = -1;
    if (rc == 0) {
        uint8_t *p = put_numbers(put_header(begin, MSG_BEGIN, 4 + (size_t)bitmap),
                                 (int[]){ s_width, s_height }, 2);
        for (int i = 0; i < tiles; i++) {
            left[i] = s_tiles[i].state == TILE_SENT || s_tiles[i].state == TILE_MOVES;
            if (left[i]) p[i / 8] |= (uint8_t)(0x80 >> (i % 8));
        }
        rc = writer_add(w, begin, 8 + (size_t)bitmap);
    }
    free(begin);

    area_t area;
    while (rc == 0 && result->moved_tiles > 0 && next_area(left, TILE_MOVES, tiles, &area)) {
        uint8_t message[16];
        int n[6];
        area_pixels(area, n);
        n[4] = n[0];
        n[5] = n[1] + s_tiles[area.y0 * s_cols + area.x0].dy;
        put_numbers(put_header(message, MSG_MOVE, 12), n, 6);
        rc = writer_add(w, message, sizeof(message));
    }

    if (rc == 0 && (need_jpeg || (had_video && !s_has_video))) {
        int n[4] = { 0, 0, 0, 0 };
        const uint8_t *jpeg = NULL;
        size_t size = 0;
        if (need_jpeg) {
            area_pixels(s_video, n);
            result->jpeg_tiles = area_size(s_video);
            rc = out->jpeg(out->context, pixel(s_current, n[0], n[1]), n[2], n[3],
                           s_width * 4, &jpeg, &size);
        }
        uint8_t *message = rc == 0 ? malloc(12 + size) : NULL;
        if (message) {
            uint8_t *p = put_numbers(put_header(message, MSG_JPEG, 8 + size), n, 4);
            if (size > 0) memcpy(p, jpeg, size);
            rc = writer_add(w, message, 12 + size);
            free(message);
        } else {
            rc = -1;
        }
    }

    if (rc == 0 && result->tiles > 0) rc = send_pixels(w, left, result->tiles);
    if (rc == 0) rc = writer_add(w, (const uint8_t[]){ MSG_SHOW, 0, 0, 1, 1 }, 5);
    if (rc == 0) rc = writer_flush(w);
    result->bytes = w->sent;
    free(w);
    free(left);
    if (rc < 0) return -1;

    for (int i = 0; i < tiles; i++) {
        if (s_tiles[i].state != TILE_SENT && s_tiles[i].state != TILE_MOVES) continue;
        copy_tile(s_shown, s_current, i % s_cols, i / s_cols);
        s_tiles[i].known = 1;
    }
    return 1;
}

double lossless_due(void) {
    return s_due;
}

void lossless_cleanup(void) {
    free(s_current);
    free(s_shown);
    free(s_tiles);
    free(s_hashes[0]);
    free(s_hashes[1]);
    free(s_hashes[2]);
    s_current = s_shown = NULL;
    s_tiles = NULL;
    s_hashes[0] = s_hashes[1] = s_hashes[2] = NULL;
    s_width = s_height = 0;
}
