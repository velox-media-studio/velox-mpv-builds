/*
 * What gpu-context=moltenvk does when the layer is hidden, resized or the app
 * goes to the background, and what it reports about the display. Runs on macOS
 * and in the iOS Simulator; the layer is in no window except in "window".
 *
 * usage: layer_state FILE runloop|norunloop|stress|window
 *
 * "runloop" services the main run loop while waiting, as an app does.
 * "stress" closes players on another thread while the main thread keeps
 * changing the layer. Run it with NSZombieEnabled=YES and MallocScribble=1.
 * "window" (macOS) puts the layer in a transparent window that never takes
 * focus, checks which screen is used, and switches the display link on and off
 * while the screen is being looked up again.
 * Exits non-zero on any unexpected result.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#endif

#include <mpv/client.h>

#include <mach/mach.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static atomic_int g_vended, g_width, g_observers_freed;
static bool g_runloop;
static int failures;
static int g_log_window, g_log_fallback;
static _Atomic(void *) g_observer; // the newest one that drew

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

static BOOL (*real_visible)(__unsafe_unretained id, SEL);

static BOOL noting_visible(__unsafe_unretained id self, SEL _cmd)
{
    atomic_store(&g_observer, (__bridge void *)self);
    return real_visible(self, _cmd);
}

static void *observer_ivar(const char *name)
{
    void *observer = atomic_load(&g_observer);
    Ivar ivar = class_getInstanceVariable(objc_getClass("MpvMoltenVKLayerObserver"), name);
    return observer && ivar ? (char *)observer + ivar_getOffset(ivar) : NULL;
}

static bool has_display_link(void)
{
    void **link = observer_ivar("display_link");
    if (!link) {
        fprintf(stderr, "FAIL: no observer to look at\n");
        exit(1);
    }
    return *(void *volatile *)link != NULL;
}

// Threads CoreVideo runs for display links; always 0 on iOS.
static int link_threads(void)
{
    thread_act_array_t threads;
    mach_msg_type_number_t count = 0;
    int found = 0;
    if (task_threads(mach_task_self(), &threads, &count))
        return -1;
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        char name[64] = "";
        pthread_t thread = pthread_from_mach_thread_np(threads[i]);
        if (thread && !pthread_getname_np(thread, name, sizeof(name)))
            found += strstr(name, "CVDisplayLink") != NULL;
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof(*threads));
    return found;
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
            mpv_event *event = mpv_wait_event(ctx, 0.005);
            if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
                const char *text = ((mpv_event_log_message *)event->data)->text;
                if (strstr(text, "Using display 0x")) {
                    printf("log: %s", text);
                    if (strstr(text, "(window screen)"))
                        g_log_window++;
                    else
                        g_log_fallback++;
                }
            }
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
    snprintf(line, sizeof(line), "video-sync=audio: display link %s, %d link threads",
             has_display_link() ? "exists" : "not made", link_threads());
    check(!has_display_link() && link_threads() == 0, line);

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
    // The link needs the main loop only on iOS.
    if (TARGET_OS_OSX || g_runloop) {
        snprintf(line, sizeof(line), "display-resample: display link %s, %d link threads",
                 has_display_link() ? "exists" : "not made", link_threads());
        check(has_display_link() && (!TARGET_OS_OSX || link_threads() > 0), line);
        mpv_set_property_string(ctx, "video-sync", "audio");
        pump(ctx, 1.0);
        snprintf(line, sizeof(line), "back to audio: display link %s, %d link threads",
                 has_display_link() ? "exists" : "gone", link_threads());
        check(!has_display_link() && link_threads() == 0, line);
    }
    mpv_terminate_destroy(ctx);
}

// Observers are released a little after their player is gone.
static void wait_freed(int target)
{
    for (int i = 0; i < 500 && atomic_load(&g_observers_freed) < target; i++) {
        if (g_runloop)
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
        else
            usleep(10000);
    }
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
    wait_freed(freed_before + 40);
    int freed = atomic_load(&g_observers_freed) - freed_before;
    // Without a main loop, work queued there still holds its observer.
    bool need_all = g_runloop;
    snprintf(line, sizeof(line),
             "40 opens: %d observers freed%s, footprint %.1f -> %.1f MB", freed,
             need_all ? "" : " (they wait for a main loop)", start_mb, footprint_mb());
    check(!need_all || freed == 40, line);
}

enum { STRESS_OPENS = 200 };

struct stress {
    const char *file;
    CountingLayer *layer;
    atomic_int opened, closed;
};

static void *stress_player(void *arg)
{
    struct stress *s = arg;
    for (int i = 0; i < STRESS_OPENS; i++) {
        @autoreleasepool {
            mpv_handle *ctx = open_player(s->layer, s->file);
            // Wait for the video output, which owns the observer.
            double until = now() + 30.0;
            while (now() < until) {
                mpv_event *event = mpv_wait_event(ctx, 0.1);
                if (event->event_id == MPV_EVENT_VIDEO_RECONFIG) {
                    atomic_fetch_add(&s->opened, 1);
                    break;
                }
            }
            usleep(arc4random_uniform(30000));
            mpv_terminate_destroy(ctx);
        }
    }
    atomic_store(&s->closed, 1);
    return NULL;
}

static void stress(const char *file)
{
    char line[256];
    struct stress s = {.file = file, .layer = make_layer()};
    int freed_before = atomic_load(&g_observers_freed);
    pthread_t thread;
    pthread_create(&thread, NULL, stress_player, &s);
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    long changes = 0;
    while (!atomic_load(&s.closed)) {
        @autoreleasepool {
            for (int i = 0; i < 50; i++, changes++) {
                s.layer.bounds = CGRectMake(0, 0, 640 + (changes % 2) * 160,
                                            360 + (changes % 2) * 90);
                s.layer.contentsScale = 2.0 + (changes % 3 == 0);
                s.layer.hidden = changes % 7 == 0;
            }
            s.layer.hidden = NO;
#if TARGET_OS_OSX
            [nc postNotificationName:@"NSWindowDidChangeScreenNotification" object:nil];
            [nc postNotificationName:@"NSApplicationDidChangeScreenParametersNotification"
                              object:nil];
#else
            [nc postNotificationName:@"UIApplicationDidEnterBackgroundNotification" object:nil];
            [nc postNotificationName:@"UIApplicationWillEnterForegroundNotification" object:nil];
#endif
            [CATransaction flush];
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.001, false);
        }
    }
    pthread_join(thread, NULL);
    wait_freed(freed_before + STRESS_OPENS);
    int freed = atomic_load(&g_observers_freed) - freed_before;
    snprintf(line, sizeof(line),
             "stress: %d of %d players had video, %d observers freed, %ld layer changes",
             atomic_load(&s.opened), STRESS_OPENS, freed, changes);
    check(atomic_load(&s.opened) == STRESS_OPENS && freed == STRESS_OPENS, line);
}

#if TARGET_OS_OSX
enum { SWITCHES = 300 };

struct switching {
    mpv_handle *ctx;
    atomic_int done, took_effect;
};

static void *switch_sync(void *arg)
{
    struct switching *s = arg;
    for (int i = 0; i < SWITCHES; i++) {
        bool on = i % 2 == 0;
        mpv_set_property_string(s->ctx, "video-sync", on ? "display-resample" : "audio");
        double until = now() + 2.0;
        while (has_display_link() != on && now() < until)
            usleep(1000);
        if (has_display_link() == on)
            atomic_fetch_add(&s->took_effect, 1);
        usleep(arc4random_uniform(5000));
    }
    atomic_store(&s->done, 1);
    return NULL;
}

static void in_window(const char *file)
{
    char line[256];
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 640, 360)
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    window.releasedWhenClosed = NO;
    window.alphaValue = 0;
    window.ignoresMouseEvents = YES;
    window.contentView.wantsLayer = YES;
    CountingLayer *layer = make_layer();
    [window.contentView.layer addSublayer:layer];
    [window orderBack:nil];
    check(layer.delegate == nil && window.screen != nil, "a sublayer with no delegate, on a screen");

    mpv_handle *ctx = open_player(layer, file);
    mpv_request_log_messages(ctx, "v");
    pump(ctx, 2.0);
    unsigned want = [window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    unsigned *display = observer_ivar("display_id");
    snprintf(line, sizeof(line), "window screen 0x%x, used 0x%x; logged: %d window, %d fallback",
             want, display ? *display : 0, g_log_window, g_log_fallback);
    check(display && *display == want && g_log_window >= 1 && g_log_fallback == 0, line);
    check(!has_display_link() && link_threads() == 0, "video-sync=audio: no display link");
    mpv_request_log_messages(ctx, "no");

    struct switching s = {.ctx = ctx};
    pthread_t thread;
    double start = now();
    pthread_create(&thread, NULL, switch_sync, &s);
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    long lookups = 0;
    while (!atomic_load(&s.done)) {
        @autoreleasepool {
            // There may be only one screen: pretend the last one was another, so
            // that the running link is moved each time.
            *(volatile unsigned *)observer_ivar("display_id") = want + 1;
            switch (lookups++ % 3) {
            case 0: layer.contentsScale = 2.0 + (lookups % 2); break;
            case 1:
                [nc postNotificationName:@"NSWindowDidChangeScreenNotification" object:window];
                break;
            case 2:
                [nc postNotificationName:@"NSApplicationDidChangeScreenParametersNotification"
                                  object:nil];
                break;
            }
            [CATransaction flush];
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.001, false);
        }
    }
    pthread_join(thread, NULL);
    snprintf(line, sizeof(line), "%d of %d switches took effect, %ld lookups, %.1f s",
             atomic_load(&s.took_effect), SWITCHES, lookups, now() - start);
    check(atomic_load(&s.took_effect) == SWITCHES, line);
    int before = atomic_load(&g_vended);
    pump(ctx, 1.0);
    check(atomic_load(&g_vended) - before > 10, "still drawing");
    mpv_terminate_destroy(ctx);
    [window close];
}
#endif

int main(int argc, char **argv)
{
    setbuf(stdout, NULL);
    if (argc != 3) {
        fprintf(stderr, "usage: %s FILE runloop|norunloop|stress|window\n", argv[0]);
        return 2;
    }
    bool stressing = !strcmp(argv[2], "stress");
    bool windowed = !strcmp(argv[2], "window");
    g_runloop = stressing || windowed || !strcmp(argv[2], "runloop");
    @autoreleasepool {
        Class cls = objc_getClass("MpvMoltenVKLayerObserver");
        Method method = cls ? class_getInstanceMethod(cls, sel_registerName("dealloc")) : NULL;
        if (method)
            real_dealloc = (void (*)(__unsafe_unretained id, SEL))method_setImplementation(method, (IMP)counting_dealloc);
        check(method != NULL, "the layer observer class is there");
        Method visible = cls ? class_getInstanceMethod(cls, sel_registerName("isVisible")) : NULL;
        if (visible)
            real_visible = (BOOL (*)(__unsafe_unretained id, SEL))method_setImplementation(visible, (IMP)noting_visible);
        if (windowed) {
#if TARGET_OS_OSX
            in_window(argv[1]);
#endif
        } else if (stressing) {
            stress(argv[1]);
        } else {
            states(argv[1]);
            reopen(argv[1]);
        }
    }
    printf("layer_state (%s): %s\n", argv[2], failures ? "FAILED" : "all checks passed");
    return failures != 0;
}
