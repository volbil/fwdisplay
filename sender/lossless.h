/*
 * lossless.h -- send only what has changed, with exact colors (macOS)
 *
 * The picture is divided into tiles. The ones that differ from what the iPad has are
 * packed with LZ4, which an iPad 2 unpacks four times as fast as a JPEG. Scrolling is
 * found and sent as a move. What changes too much for USB, like a video, is sent as a
 * JPEG of only that part. Once it has calmed down, exact pixels replace it.
 *
 * Messages, in the format described in cursor_stream.h. Numbers are 2 bytes, BE, and
 * in pixels:
 *   0x04 begin:  [width][height][one bit for each tile that will change, row by row,
 *                highest bit first]. The other tiles stay as they are.
 *   0x05 move:   [x][y][width][height][from x][from y], from the previous picture
 *   0x06 pixels: [x][y][width][height][LZ4 block with BGRA pixels]
 *   0x07 JPEG:   [x][y][width][height][JPEG], shown on top of the tiles until the next
 *                one. All 0 without a JPEG: nothing is on top any more.
 *   0x08 show:   [1 byte: 1], the picture is complete
 */

#ifndef LOSSLESS_H
#define LOSSLESS_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    /* Sends one message as it is. Returns 0 on success. */
    int (*send)(void *context, const uint8_t *message, size_t size);
    /* Makes a JPEG, which stays valid until the next one. Returns 0 on success. */
    int (*jpeg)(void *context, const uint8_t *bgra, int width, int height, int stride,
                const uint8_t **out, size_t *out_size);
    void *context;
} lossless_output_t;

typedef struct {
    size_t bytes;     /* sent */
    int tiles;        /* sent as exact pixels */
    int moved_tiles;
    int jpeg_tiles;
} lossless_result_t;

/* Start over with a new size, or because the iPad has lost its picture.
 * Returns 0 on success. */
int lossless_reset(int width, int height);

/* Send the difference to what the iPad shows. Sends nothing if there is none, unless
 * `force` is set. Returns 1 if it has sent something, 0 if not, -1 if sending failed. */
int lossless_send(const uint8_t *bgra, int stride, double now, int force,
                  const lossless_output_t *out, lossless_result_t *result);

/* When to call lossless_send() again even if nothing changes, to replace a JPEG by
 * exact pixels. INFINITY if everything is exact. */
double lossless_due(void);

void lossless_cleanup(void);

#endif /* LOSSLESS_H */
