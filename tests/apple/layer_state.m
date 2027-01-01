/*
 * What gpu-context=moltenvk does when the layer is hidden, resized or the app
 * goes to the background, and what it reports about the display. The layer is
 * in no window. Runs on macOS and in the iOS Simulator.
 *
 * usage: layer_state FILE runloop|norunloop
 *
 * "runloop" services the main run loop while waiting, as an app does.
 * Exits non-zero on any unexpected result.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#import <CoreGraphics/CoreGraphics.h>
#endif

#include <mpv/client.h>

#include <mach/mach.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static atomic_int g_vended, g_width, g_observers_freed;
static bool g_runloop;
static int failures;

@interface CountingLayer : CAMetalLayer
@end

@implementation CountingLayer
- (id<CAMetalDrawable>)nextDrawable
{
    id<CAMetalDrawable> d = [super nextDrawable];
    if (d) {
        atomic_store(&g_width, (int)d.texture.width);
        atomic_fetch_add(&g_vended, 1);
    }
    return d;
}
@end

static void (*real_dealloc)(__unsafe_unretained id, SEL);

static void counting_dealloc(__unsafe_unretained id self, SEL _cmd)
{
    atomic_fetch_add(&g_observers_freed, 1);
    real_dealloc(self, _cmd);
}

static void check(bool ok, const char *what)
{
    printf("%s: %s\n", ok ? "ok" : "FAIL", what);
    failures += !ok;
}

static double now(void)
{
    return CACurrentMediaTime();
}

static void pump(mpv_handle *ctx, double seconds)
{
    double until = now() + seconds;
    do {
        @autoreleasepool {
            if (g_runloop)
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, false);
            mpv_wait_event(ctx, 0.005);
            [CATransaction flush];
        }
    } while (now() < until);
}

// Drawables taken during `seconds`.
static int drawn(mpv_handle *ctx, double seconds)
{
    int before = atomic_load(&g_vended);
    pump(ctx, seconds);
    return atomic_load(&g_vended) - before;
}

// Milliseconds until a drawable `width` pixels wide is taken, or -1.
static double wait_width(mpv_handle *ctx, int width, int after)
{
    double start = now();
    while (now() - start < 2.0) {
        pump(ctx, 0.005);
        if (atomic_load(&g_vended) > after && atomic_load(&g_width) == width)
            return (now() - start) * 1000;
    }
    return -1;
}

static double number(mpv_handle *ctx, const char *name)
{
    double v = -1;
    mpv_get_property(ctx, name, MPV_FORMAT_DOUBLE, &v);
    return v;
}

static CountingLayer *make_layer(void)
{
    CountingLayer *layer = [CountingLayer layer];
    layer.bounds = CGRectMake(0, 0, 640, 360);
    layer.contentsScale = 2.0;
    return layer;
}

static mpv_handle *open_player(CAMetalLayer *layer, const char *file)
{
    mpv_handle *ctx = mpv_create();
    const char *opts[][2] = {
        {"config", "no"}, {"terminal", "no"}, {"idle", "yes"}, {"vo", "gpu-next"},
        {"ao", "null"}, {"gpu-api", "vulkan"}, {"gpu-context", "moltenvk"},
        {"loop-file", "inf"}, {"osd-level", "0"},
    };
    for (size_t i = 0; i < sizeof(opts) / sizeof(opts[0]); i++)
        mpv_set_option_string(ctx, opts[i][0], opts[i][1]);
    int64_t wid = (int64_t)(intptr_t)(__bridge void *)layer;
    mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &wid);
    const char *cmd[] = {"loadfile", file, NULL};
    if (mpv_initialize(ctx) < 0 || mpv_command(ctx, cmd) < 0) {
        fprintf(stderr, "FAIL: cannot start mpv\n");
        exit(1);
    }
    return ctx;
}

static double footprint_mb(void)
{
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count))
        return -1;
    return info.phys_footprint / 1048576.0;
}

static void states(const char *file)
{
    char line[256];
    CountingLayer *layer = make_layer();
    mpv_handle *ctx = open_player(layer, file);
    pump(ctx, 1.5);
    snprintf(line, sizeof(line), "playing: %d drawables in 1 s", drawn(ctx, 1.0));
    check(atomic_load(&g_vended) > 10, line);

    layer.hidden = YES;
    pump(ctx, 0.3);
    int n = drawn(ctx, 1.0);
    snprintf(line, sizeof(line), "hidden: %d drawables in 1 s", n);
    check(n == 0, line);
    int after = atomic_load(&g_vended);
    layer.hidden = NO;
    double ms = wait_width(ctx, 1280, after);
    snprintf(line, sizeof(line), "shown again: drew after %.0f ms", ms);
    check(ms >= 0 && ms < 250, line);

#if !TARGET_OS_OSX
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc postNotificationName:@"UIApplicationDidEnterBackgroundNotification" object:nil];
    pump(ctx, 0.3);
    n = drawn(ctx, 1.0);
    snprintf(line, sizeof(line), "background: %d drawables in 1 s", n);
    check(n == 0, line);
    after = atomic_load(&g_vended);
    [nc postNotificationName:@"UIApplicationWillEnterForegroundNotification" object:nil];
    ms = wait_width(ctx, 1280, after);
    snprintf(line, sizeof(line), "foreground: drew after %.0f ms", ms);
    check(ms >= 0 && ms < 250, line);
#endif

    after = atomic_load(&g_vended);
    layer.bounds = CGRectMake(0, 0, 800, 450);
    ms = wait_width(ctx, 1600, after);
    snprintf(line, sizeof(line), "resize while playing: %.0f ms", ms);
    check(ms >= 0 && ms < 250, line);

    mpv_set_property_string(ctx, "pause", "yes");
    pump(ctx, 0.5);
    after = atomic_load(&g_vended);
    layer.bounds = CGRectMake(0, 0, 640, 360);
    ms = wait_width(ctx, 1280, after);
    snprintf(line, sizeof(line), "resize while paused: %.0f ms", ms);
    check(ms >= 0 && ms < 250, line);

    // The layer changes size while it cannot be seen, as on a rotation.
    layer.hidden = YES;
    pump(ctx, 0.2);
    layer.bounds = CGRectMake(0, 0, 800, 450);
    pump(ctx, 0.5);
    after = atomic_load(&g_vended);
    layer.hidden = NO;
    ms = wait_width(ctx, 1600, after);
    snprintf(line, sizeof(line), "paused, resized while hidden, shown: redrawn after %.0f ms", ms);
    check(ms >= 0 && ms < 250, line);

    double fps = number(ctx, "display-fps");
#if TARGET_OS_OSX
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
    double real = mode ? CGDisplayModeGetRefreshRate(mode) : 0;
    CGDisplayModeRelease(mode);
#else
    double real = 60; // the simulated iPhone screen is reported as 60 Hz
#endif
    snprintf(line, sizeof(line), "display-fps %.3f, system says %.3f", fps, real);
    check(real <= 0 ? fps <= 0 : fabs(fps - real) < 0.5, line);
    snprintf(line, sizeof(line), "display-hidpi-scale %.2f", number(ctx, "display-hidpi-scale"));
    check(number(ctx, "display-hidpi-scale") == 2.0, line);
    layer.contentsScale = 3.0;
    pump(ctx, 0.3);
    snprintf(line, sizeof(line), "after contentsScale=3: %.2f", number(ctx, "display-hidpi-scale"));
    check(number(ctx, "display-hidpi-scale") == 3.0, line);

    mpv_set_property_string(ctx, "video-sync", "display-resample");
    mpv_set_property_string(ctx, "pause", "no");
    pump(ctx, 3.0);
    double before = number(ctx, "time-pos");
    pump(ctx, 1.0);
    double moved = number(ctx, "time-pos") - before;
    if (moved < 0) // the clip loops
        moved += number(ctx, "duration");
    snprintf(line, sizeof(line),
             "display-resample: time moved %.2f s in 1 s, estimated-display-fps %.2f, jitter %.4f",
             moved, number(ctx, "estimated-display-fps"), number(ctx, "vsync-jitter"));
    check(moved > 0.7 && moved < 1.3, line);
    mpv_terminate_destroy(ctx);
}

static void reopen(const char *file)
{
    char line[256];
    int freed_before = atomic_load(&g_observers_freed);
    double start_mb = 0;
    for (int i = 1; i <= 40; i++) {
        @autoreleasepool {
            CountingLayer *layer = make_layer();
            mpv_handle *ctx = open_player(layer, file);
            pump(ctx, 0.25);
            mpv_terminate_destroy(ctx);
        }
        [CATransaction flush];
        if (i == 10)
            start_mb = footprint_mb();
    }
    for (int i = 0; i < 100 && g_runloop; i++)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    int freed = atomic_load(&g_observers_freed) - freed_before;
    bool need_all = TARGET_OS_OSX || g_runloop;
    snprintf(line, sizeof(line),
             "40 opens: %d observers freed%s, footprint %.1f -> %.1f MB", freed,
             need_all ? "" : " (they wait for a main loop)", start_mb, footprint_mb());
    check(!need_all || freed == 40, line);
}

int main(int argc, char **argv)
{
    setbuf(stdout, NULL);
    if (argc != 3) {
        fprintf(stderr, "usage: %s FILE runloop|norunloop\n", argv[0]);
        return 2;
    }
    g_runloop = !strcmp(argv[2], "runloop");
    @autoreleasepool {
        Class cls = objc_getClass("MpvMoltenVKLayerObserver");
        Method method = cls ? class_getInstanceMethod(cls, sel_registerName("dealloc")) : NULL;
        if (method)
            real_dealloc = (void (*)(__unsafe_unretained id, SEL))method_setImplementation(method, (IMP)counting_dealloc);
        check(method != NULL, "the layer observer class is there");
        states(argv[1]);
        reopen(argv[1]);
    }
    printf("layer_state (%s): %s\n", argv[2], failures ? "FAILED" : "all checks passed");
    return failures != 0;
}
