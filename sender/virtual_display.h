/*
 * virtual_display.h — create a macOS virtual display via private API
 *
 * Uses the private CGVirtualDisplay API (macOS 12.4+).
 * The display appears in System Settings → Displays.
 */

#ifndef VIRTUAL_DISPLAY_H
#define VIRTUAL_DISPLAY_H

#include <CoreGraphics/CoreGraphics.h>

/* Create a virtual display with the given resolution and refresh rate.
 * Returns the CGDirectDisplayID, or 0 on failure.
 * The display lives until the process exits (or vdisplay_destroy is called). */
CGDirectDisplayID vdisplay_create(unsigned int width, unsigned int height, int refresh_rate);

/* Change the resolution of the virtual display, for example to swap width and
 * height. Neither side may be longer than the longest one at creation. The display
 * keeps its ID. Returns 0 once the change has taken effect. */
int vdisplay_resize(unsigned int width, unsigned int height, int refresh_rate);

/* Call this after vdisplay_resize(), so that the display stays next to the same one and
 * macOS remembers its place. It goes on in the background and slows down other changes,
 * so it's best to have the first picture in the new shape before. */
void vdisplay_save_place(void);

/* macOS remembers where the display was placed, but only finds that again if the
 * display is created in the shape it had then. Returns that shape for the displays
 * that are connected now: 1 = portrait, 0 = landscape, -1 = not known. */
int vdisplay_placed_portrait(void);

/* Call this now and then, because displays can be connected and disconnected while
 * the virtual one exists, and macOS remembers a place for every combination. */
void vdisplay_note_shape(void);

/* Call this first in main(). The program starts itself with special arguments to change
 * the arrangement of the displays. Returns 1 if this is such a process: it has done its
 * job and should exit with *exit_code. */
int vdisplay_run_helper(int argc, char **argv, int *exit_code);

/* Destroy the virtual display. */
void vdisplay_destroy(void);

#endif /* VIRTUAL_DISPLAY_H */
