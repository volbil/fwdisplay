/*
 * virtual_display.m -- create a macOS virtual display via private API
 */

#ifdef __APPLE__

#import "virtual_display.h"
#import <Foundation/Foundation.h>
#import <ApplicationServices/ApplicationServices.h>
#include <crt_externs.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

/* ---------- Private API declarations ---------- */

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, retain, nullable) dispatch_queue_t queue;
@property (nonatomic, copy, nullable) NSString *name;
@property (nonatomic) NSUInteger maxPixelsWide;
@property (nonatomic) NSUInteger maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNum;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) int hiDPI;
@property (nonatomic, copy) NSArray<CGVirtualDisplayMode *> *modes;
@end

@interface CGVirtualDisplay : NSObject
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (CGDirectDisplayID)displayID;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

/* ---------- Implementation ---------- */

#define RESIZE_TIMEOUT_SEC 3.0  /* it usually takes about half a second */
#define HELPER_TIMEOUT_SEC 2.0  /* it usually takes less than one second */

static CGVirtualDisplay *s_vdisplay = nil;

/* ---------- Place among the other displays ---------- */

#define MAX_DISPLAYS 16

/* The connected displays without the virtual one. Returns how many there are. */
static uint32_t other_displays(CGDirectDisplayID own, CGDirectDisplayID ids[MAX_DISPLAYS]) {
    uint32_t count = 0, kept = 0;
    if (CGGetOnlineDisplayList(MAX_DISPLAYS, ids, &count) != kCGErrorSuccess) return 0;
    for (uint32_t i = 0; i < count; i++) {
        if (ids[i] != own) ids[kept++] = ids[i];
    }
    return kept;
}

/* The shapes are kept in ~/Library/Preferences/com.fwdisplay.sender.plist */
static NSUserDefaults *preferences(void) {
    static NSUserDefaults *prefs;
    if (!prefs) prefs = [[NSUserDefaults alloc] initWithSuiteName:@"com.fwdisplay.sender"];
    return prefs;
}

static NSString *const kPlacedPortrait = @"PlacedPortrait";

/* A name for this combination of displays */
static NSString *displays_key(const CGDirectDisplayID *ids, uint32_t count) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
        CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(ids[i]);
        if (!uuid) continue;
        [names addObject:CFBridgingRelease(CFUUIDCreateString(NULL, uuid))];
        CFRelease(uuid);
    }
    return [[names sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@" "];
}

int vdisplay_placed_portrait(void) {
    @autoreleasepool {
        CGDirectDisplayID ids[MAX_DISPLAYS];
        uint32_t count = other_displays(kCGNullDirectDisplay, ids);
        NSNumber *portrait = [preferences() dictionaryForKey:kPlacedPortrait]
                                 [displays_key(ids, count)];
        return portrait ? portrait.boolValue : -1;
    }
}

static void save_shape(int portrait, const CGDirectDisplayID *others, uint32_t count) {
    NSMutableDictionary *shapes =
        [[preferences() dictionaryForKey:kPlacedPortrait] mutableCopy] ?: [NSMutableDictionary dictionary];
    shapes[displays_key(others, count)] = @(portrait);
    [preferences() setObject:shapes forKey:kPlacedPortrait];
}

static int s_noted_portrait = -1;  /* the shape that was saved last */

void vdisplay_note_shape(void) {
    static CGDirectDisplayID noted_ids[MAX_DISPLAYS];
    static uint32_t noted_count;

    @autoreleasepool {
        if (!s_vdisplay) return;
        CGDirectDisplayID did = [s_vdisplay displayID];
        CGSize size = CGDisplayBounds(did).size;
        CGDirectDisplayID ids[MAX_DISPLAYS];
        uint32_t count = other_displays(did, ids);
        int portrait = size.height > size.width;
        if (count == 0 || size.width == 0) return;
        if (portrait == s_noted_portrait && count == noted_count &&
            memcmp(ids, noted_ids, count * sizeof(ids[0])) == 0) return;

        save_shape(portrait, ids, count);
        s_noted_portrait = portrait;
        noted_count = count;
        memcpy(noted_ids, ids, count * sizeof(ids[0]));
    }
}

/* Where a display goes when its size changes, so that it still touches the display it
 * was next to. Its top edge stays at the same height if that one is on the left or
 * right, its left edge stays if that one is above or below. */
static CGPoint place_after_resize(CGRect from, CGSize size, const CGRect *others, uint32_t count) {
    CGPoint to = from.origin;
    CGFloat longest = 0;  /* edge in common with another display */

    for (uint32_t i = 0; i < count; i++) {
        CGRect o = others[i];
        CGFloat side = MIN(CGRectGetMaxY(from), CGRectGetMaxY(o)) -
                       MAX(CGRectGetMinY(from), CGRectGetMinY(o));
        CGFloat top = MIN(CGRectGetMaxX(from), CGRectGetMaxX(o)) -
                      MAX(CGRectGetMinX(from), CGRectGetMinX(o));
        BOOL on_left = CGRectGetMaxX(from) == CGRectGetMinX(o);
        BOOL above = CGRectGetMaxY(from) == CGRectGetMinY(o);

        if (side > longest && (on_left || CGRectGetMinX(from) == CGRectGetMaxX(o))) {
            longest = side;
            to = CGPointMake(on_left ? CGRectGetMinX(o) - size.width : from.origin.x, from.origin.y);
        }
        if (top > longest && (above || CGRectGetMinY(from) == CGRectGetMaxY(o))) {
            longest = top;
            to = CGPointMake(from.origin.x, above ? CGRectGetMinY(o) - size.height : from.origin.y);
        }
    }
    return to;
}

/* Put the display there and have macOS remember it. That is needed even if it is there
 * already: macOS doesn't save where a display is after its modes have changed. */
static int save_place(CGDirectDisplayID display, int32_t x, int32_t y) {
    if (!CGDisplayIsActive(display)) return 1;  /* asleep: this would block for 10 seconds */

    CGDisplayConfigRef config;
    CGError error = CGBeginDisplayConfiguration(&config);
    if (error == kCGErrorSuccess) {
        error = CGConfigureDisplayOrigin(config, display, x, y);
        if (error == kCGErrorSuccess)
            error = CGCompleteDisplayConfiguration(config, kCGConfigurePermanently);
        else
            CGCancelDisplayConfiguration(config);
    }
    if (error != kCGErrorSuccess)
        fprintf(stderr, "[fwdisplay] WARNING: Could not save the place of the display (%d)\n", error);
    return error != kCGErrorSuccess;
}

/* A process that has changed the arrangement may not notice any later change to it, and
 * CGDisplayBounds() returns old values. So another process has to do that: this program
 * itself, started with this option. */
#define SAVE_PLACE_OPTION "--save-place"

static pid_t s_helper;         /* 0 if there is none */
static CGPoint s_place;        /* where the display goes after it was turned */
static BOOL s_place_unsaved;

int vdisplay_run_helper(int argc, char **argv, int *exit_code) {
    if (argc != 5 || strcmp(argv[1], SAVE_PLACE_OPTION) != 0) return 0;
    @autoreleasepool {
        CGDirectDisplayID display = (CGDirectDisplayID)strtoul(argv[2], NULL, 10);
        *exit_code = save_place(display, atoi(argv[3]), atoi(argv[4]));
        if (*exit_code == 0) {
            CGSize size = CGDisplayBounds(display).size;
            CGDirectDisplayID others[MAX_DISPLAYS];
            uint32_t count = other_displays(display, others);
            save_shape(size.height > size.width, others, count);
        }
    }
    return 1;
}

/* It takes up to a second, so don't wait for it here */
static void start_helper(CGDirectDisplayID display, CGPoint origin) {
    char path[PATH_MAX], id[16], x[16], y[16];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return;
    snprintf(id, sizeof(id), "%u", display);
    snprintf(x, sizeof(x), "%d", (int)origin.x);
    snprintf(y, sizeof(y), "%d", (int)origin.y);
    char *args[] = { path, SAVE_PLACE_OPTION, id, x, y, NULL };

    /* Only stderr: the connection to the iPad must not stay open because of it */
    posix_spawnattr_t attr;
    posix_spawn_file_actions_t files;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_init(&files);
    posix_spawn_file_actions_addinherit_np(&files, STDERR_FILENO);
    int error = posix_spawn(&s_helper, path, &files, &attr, args, *_NSGetEnviron());
    if (error) {
        s_helper = 0;
        fprintf(stderr, "[fwdisplay] WARNING: Could not save the place of the display: %s\n",
                strerror(error));
    }
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&attr);
}

/* Before the display changes again */
static void finish_helper(void) {
    if (!s_helper) return;
    for (double waited = 0; waited < HELPER_TIMEOUT_SEC; waited += 0.01) {
        if (waitpid(s_helper, NULL, WNOHANG) != 0) {
            s_helper = 0;
            return;
        }
        usleep(10000);
    }
    kill(s_helper, SIGKILL);
    waitpid(s_helper, NULL, 0);
    s_helper = 0;
}

/* ---------- Creating and changing it ---------- */

static BOOL apply_mode(CGVirtualDisplay *vd, unsigned int width, unsigned int height,
                       int refresh_rate) {
    CGVirtualDisplayMode *mode =
        [[CGVirtualDisplayMode alloc] initWithWidth:width height:height refreshRate:refresh_rate];

    CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
    settings.hiDPI = 0;  /* non-retina, matches iPad 2 */
    settings.modes = @[mode];
    return [vd applySettings:settings];
}

CGDirectDisplayID vdisplay_create(unsigned int width, unsigned int height, int refresh_rate) {
    @autoreleasepool {
        CGVirtualDisplayDescriptor *desc = [[CGVirtualDisplayDescriptor alloc] init];
        desc.queue            = dispatch_get_main_queue();
        desc.name             = @"FWDisplay";
        /* Leave room for turning it, see vdisplay_resize() */
        desc.maxPixelsWide    = MAX(width, height);
        desc.maxPixelsHigh    = MAX(width, height);
        desc.sizeInMillimeters = CGSizeMake(197, 148); /* iPad 2 physical size */
        desc.vendorID         = 0xF0D1;
        desc.productID        = 0x0001;
        desc.serialNum        = 1;

        CGVirtualDisplay *vd = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
        if (!vd) {
            fprintf(stderr, "[fwdisplay] ERROR: CGVirtualDisplay creation failed\n");
            return 0;
        }

        if (!apply_mode(vd, width, height, refresh_rate)) {
            fprintf(stderr, "[fwdisplay] ERROR: Failed to apply display settings\n");
            return 0;
        }

        CGDirectDisplayID did = [vd displayID];
        s_vdisplay = vd;  /* prevent ARC from releasing */
        vdisplay_note_shape();

        return did;
    }
}

int vdisplay_resize(unsigned int width, unsigned int height, int refresh_rate) {
    @autoreleasepool {
        if (!s_vdisplay) return -1;
        finish_helper();

        CGDirectDisplayID did = [s_vdisplay displayID];
        CGDirectDisplayID ids[MAX_DISPLAYS];
        CGRect others[MAX_DISPLAYS];
        uint32_t count = other_displays(did, ids);
        for (uint32_t i = 0; i < count; i++) others[i] = CGDisplayBounds(ids[i]);
        /* The main display is always at 0,0, and macOS moves the other ones */
        CGPoint place = CGDisplayIsMain(did) ? CGPointZero
            : place_after_resize(CGDisplayBounds(did), CGSizeMake(width, height), others, count);

        if (!apply_mode(s_vdisplay, width, height, refresh_rate)) return -1;

        /* The change arrives a little later */
        for (double waited = 0; waited < RESIZE_TIMEOUT_SEC; waited += 0.01) {
            CGSize size = CGDisplayBounds(did).size;
            if (size.width == width && size.height == height) {
                s_place = place;
                s_place_unsaved = !CGDisplayIsInMirrorSet(did);
                return 0;
            }
            usleep(10000);
        }
        return -1;
    }
}

void vdisplay_save_place(void) {
    @autoreleasepool {
        if (!s_vdisplay || !s_place_unsaved) return;
        s_place_unsaved = NO;
        CGDirectDisplayID did = [s_vdisplay displayID];
        CGSize size = CGDisplayBounds(did).size;
        start_helper(did, s_place);
        if (s_helper) s_noted_portrait = size.height > size.width;  /* it saves the shape too */
    }
}

void vdisplay_destroy(void) {
    s_place_unsaved = NO;
    finish_helper();
    s_vdisplay = nil;
}

#endif /* __APPLE__ */
