/*
 * Frames of the hardware decoder that cannot be turned into textures make mpv
 * take the next method of --hwdec, instead of playing on over a black picture.
 * One or two failures in a row change nothing.
 *
 * Built twice: with -DINTERPOSER as a library for DYLD_INSERT_LIBRARIES, which
 * makes CVMetalTextureCacheCreateTextureFromImage fail on demand, and without
 * as the test.
 *
 * usage: DYLD_INSERT_LIBRARIES=interposer map_fallback FILE   (H.264, 8 s)
 */
#include <stdatomic.h>

#ifdef INTERPOSER

#import <CoreVideo/CoreVideo.h>
#import <CoreVideo/CVMetalTextureCache.h>

atomic_int velox_fail_maps; // number of calls still to fail

static CVReturn create_texture(CFAllocatorRef allocator, CVMetalTextureCacheRef cache,
                               CVImageBufferRef image, CFDictionaryRef attributes,
                               MTLPixelFormat format, size_t width, size_t height,
                               size_t plane, CVMetalTextureRef *texture)
{
    if (atomic_load(&velox_fail_maps) > 0) {
        atomic_fetch_sub(&velox_fail_maps, 1);
        *texture = NULL;
        return kCVReturnAllocationFailed;
    }
    return CVMetalTextureCacheCreateTextureFromImage(allocator, cache, image, attributes,
                                                     format, width, height, plane, texture);
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement, *replacee; } interpose = {
    (const void *) create_texture,
    (const void *) CVMetalTextureCacheCreateTextureFromImage,
};

#else

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <AppKit/AppKit.h>
#include <dlfcn.h>
#include <mpv/client.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures, map_errors, render_errors;
static atomic_int *fail_maps;

static void check(bool ok, const char *context, const char *what)
{
    printf("%s %s: %s\n", ok ? "ok  " : "FAIL", context, what);
    failures += !ok;
}

static void pump(mpv_handle *ctx, double seconds)
{
    const double until = CFAbsoluteTimeGetCurrent() + seconds;
    while (CFAbsoluteTimeGetCurrent() < until) {
        mpv_event *event = mpv_wait_event(ctx, 0.01);
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *msg = event->data;
            fprintf(stderr, "mpv[%s]: %s", msg->prefix, msg->text);
            map_errors += !!strstr(msg->text, "Mapping hardware decoded surface failed");
            render_errors += !!strstr(msg->text, "Failed rendering frame");
        }
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
}

static bool hwdec_is(mpv_handle *ctx, const char *name)
{
    char *value = mpv_get_property_string(ctx, "hwdec-current");
    const bool same = value && !strcmp(value, name);
    mpv_free(value);
    return same;
}

static double position(mpv_handle *ctx)
{
    double value = -1;
    mpv_get_property(ctx, "time-pos", MPV_FORMAT_DOUBLE, &value);
    return value;
}

static CAMetalLayer *new_layer(void)
{
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.bounds = CGRectMake(0, 0, 640, 360);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(-20000, -20000, 640, 360)
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 360)];
    view.layer = layer;
    view.wantsLayer = YES;
    window.contentView = view;
    [window orderBack:nil];
    static NSMutableArray *windows;
    if (!windows)
        windows = [NSMutableArray array];
    [windows addObject:window];
    [CATransaction flush];
    return layer;
}

static void run(const char *context, const char *path)
{
    CAMetalLayer *layer = new_layer();
    int64_t wid = (intptr_t) (__bridge void *) layer;
    mpv_handle *ctx = mpv_create();
    const char *options[][2] = {
        {"vo", "gpu-next"}, {"ao", "null"}, {"hwdec", "videotoolbox,videotoolbox-copy"},
        {"gpu-api", strcmp(context, "metal") ? "vulkan" : "metal"},
        {"gpu-context", context}, {"keep-open", "yes"}, {"osd-level", "0"},
    };
    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++)
        mpv_set_option_string(ctx, options[i][0], options[i][1]);
    mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &wid);
    mpv_request_log_messages(ctx, "warn");
    const char *load[] = { "loadfile", path, NULL };
    if (mpv_initialize(ctx) < 0 || mpv_command(ctx, load) < 0)
        exit(2);

    atomic_store(fail_maps, 0);
    for (int i = 0; i < 1000 && position(ctx) < 0.5; i++)
        pump(ctx, 0.01);
    check(hwdec_is(ctx, "videotoolbox"), context, "plays with videotoolbox");

    // Twice two failures: the count starts over after each success
    map_errors = 0;
    for (int i = 0; i < 2; i++) {
        atomic_store(fail_maps, 2);
        pump(ctx, 0.5);
    }
    check(map_errors == 4 && hwdec_is(ctx, "videotoolbox"), context,
          "two failures in a row change nothing");

    map_errors = 0;
    atomic_store(fail_maps, 1000000);
    double last = position(ctx), at = CFAbsoluteTimeGetCurrent();
    const double first = last;
    double back = 0, ahead = 0; // the largest jumps of the position
    for (int i = 0; i < 100; i++) {
        pump(ctx, 0.02);
        const double pos = position(ctx), now = CFAbsoluteTimeGetCurrent();
        if (pos < 0)
            continue;
        back = MAX(back, last - pos);
        ahead = MAX(ahead, pos - last - (now - at));
        last = pos;
        at = now;
    }
    const int errors = map_errors, unrendered = render_errors;
    pump(ctx, 0.5);

    char what[200];
    check(hwdec_is(ctx, "videotoolbox-copy"), context,
          "permanent failure switches to videotoolbox-copy");
    snprintf(what, sizeof(what), "%d failed mappings, none after the switch",
             map_errors);
    check(errors >= 3 && map_errors == errors, context, what);
    snprintf(what, sizeof(what), "position goes on: +%.2f s, jumps back %.2f s, "
             "ahead %.2f s", last - first, back, ahead);
    check(last - first > 1.0 && back < 0.2 && ahead < 0.5, context, what);
    // mpv fills the window with one colour when it cannot render a frame
    snprintf(what, sizeof(what), "frames are rendered again (%d failed before, %d after)",
             unrendered, render_errors - unrendered);
    check(render_errors == unrendered, context, what);

    atomic_store(fail_maps, 0);
    mpv_terminate_destroy(ctx);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        fail_maps = dlsym(RTLD_DEFAULT, "velox_fail_maps");
        if (argc != 2 || !fail_maps) {
            fprintf(stderr, "usage: DYLD_INSERT_LIBRARIES=interposer map_fallback FILE\n");
            return 2;
        }
        [NSApplication sharedApplication];
        run("moltenvk", argv[1]);
        run("metal", argv[1]);
        printf("map_fallback: %s\n", failures ? "FAILED" : "all checks passed");
        return failures != 0;
    }
}

#endif
