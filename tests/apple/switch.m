/*
 * Fallback from Metal to MoltenVK, and changing gpu-context on a player that
 * is already running. No window, no NSApplication, no focus.
 *
 * usage: switch FILE      (a clip of a few seconds, H.264 or HEVC)
 *
 * Exits non-zero on any unexpected result.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include <mpv/client.h>

#include <objc/runtime.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;
static int errors;
static bool show_errors = true;

static void check(bool ok, const char *what)
{
    printf("%s: %s\n", ok ? "ok" : "FAIL", what);
    failures += !ok;
}

static double now(void)
{
    return [NSDate timeIntervalSinceReferenceDate];
}

static void pump(mpv_handle *ctx, double seconds)
{
    double until = now() + seconds;
    do {
        mpv_event *event = mpv_wait_event(ctx, 0.01);
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *msg = event->data;
            if (show_errors)
                fprintf(stderr, "mpv[%s/%s]: %s", msg->prefix, msg->level, msg->text);
            // Known without LittleCMS, with MoltenVK too; see compare.m.
            if (msg->log_level <= MPV_LOG_LEVEL_ERROR &&
                !strstr(msg->text, "compiled without LittleCMS"))
                errors++;
        }
    } while (now() < until);
}

static const char *prop(mpv_handle *ctx, const char *name)
{
    static char out[4][128];
    static int slot;
    char *value = mpv_get_property_string(ctx, name);
    slot = (slot + 1) % 4;
    snprintf(out[slot], sizeof(out[slot]), "%s", value ? value : "(none)");
    mpv_free(value);
    return out[slot];
}

static bool is(mpv_handle *ctx, const char *name, const char *want)
{
    return !strcmp(prop(ctx, name), want);
}

// Waits for current-gpu-context to become `want`; returns the seconds it took.
static double wait_context(mpv_handle *ctx, const char *want)
{
    double start = now();
    while (now() - start < 5.0) {
        pump(ctx, 0.01);
        if (is(ctx, "current-gpu-context", want))
            return now() - start;
    }
    return -1;
}

static bool screenshot_works(mpv_handle *ctx)
{
    const char *args[] = {"screenshot-raw", "window", "bgra", NULL};
    mpv_node reply = {0};
    if (mpv_command_ret(ctx, args, &reply) < 0)
        return false;
    mpv_free_node_contents(&reply);
    return true;
}

static mpv_handle *create(CAMetalLayer *layer, const char *api,
                          const char *context, const char *file)
{
    mpv_handle *ctx = mpv_create();
    if (!ctx)
        exit(1);
    const char *options[][2] = {
        {"config", "no"}, {"terminal", "no"}, {"idle", "yes"},
        {"force-window", "yes"}, {"vo", "gpu-next"}, {"ao", "null"},
        {"hwdec", "videotoolbox"}, {"gpu-api", api}, {"gpu-context", context},
        {"target-colorspace-hint", "yes"}, {"loop-file", "inf"},
    };
    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++) {
        if (mpv_set_option_string(ctx, options[i][0], options[i][1]) < 0) {
            fprintf(stderr, "FAIL: option %s\n", options[i][0]);
            exit(1);
        }
    }
    int64_t wid = (int64_t)(intptr_t)(__bridge void *)layer;
    mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &wid);
    if (mpv_initialize(ctx) < 0)
        exit(1);
    mpv_request_log_messages(ctx, "error");
    if (file) {
        const char *load[] = {"loadfile", file, NULL};
        if (mpv_command(ctx, load) < 0)
            exit(1);
    }
    return ctx;
}

static CAMetalLayer *make_layer(void)
{
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.bounds = CGRectMake(0, 0, 640, 360);
    layer.contentsScale = 2.0;
    return layer;
}

// Makes libplacebo's Metal backend fail to start. MoltenVK creates its queues
// with another selector and is not affected.
static IMP real_new_queue;

static id no_queue(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return nil;
}

static void break_metal(bool broken)
{
    Class cls = object_getClass(MTLCreateSystemDefaultDevice());
    SEL sel = @selector(newCommandQueue);
    Method method = class_getInstanceMethod(cls, sel);
    if (!real_new_queue)
        real_new_queue = method_getImplementation(method);
    class_replaceMethod(cls, sel, broken ? (IMP)no_queue : real_new_queue,
                        method_getTypeEncoding(method));
}

static void expect_playing(mpv_handle *ctx, const char *context, const char *what)
{
    char line[256];
    double before = atof(prop(ctx, "time-pos"));
    pump(ctx, 0.5);
    double after = atof(prop(ctx, "time-pos"));
    snprintf(line, sizeof(line),
             "%s: context=%s vo=%s hwdec=%s time %.2f -> %.2f screenshot=%d",
             what, prop(ctx, "current-gpu-context"), prop(ctx, "current-vo"),
             prop(ctx, "hwdec-current"), before, after, screenshot_works(ctx));
    check(is(ctx, "current-gpu-context", context) && is(ctx, "current-vo", "gpu-next") &&
          is(ctx, "hwdec-current", "videotoolbox") && after != before &&
          screenshot_works(ctx), line);
}

static void fallback(const char *file)
{
    @autoreleasepool {
        CAMetalLayer *layer = make_layer();
        mpv_handle *ctx = create(layer, "auto", "metal,moltenvk", file);
        pump(ctx, 1.5);
        expect_playing(ctx, "metal", "metal,moltenvk with Metal working");
        mpv_terminate_destroy(ctx);

        break_metal(true);
        show_errors = false;
        layer = make_layer();
        ctx = create(layer, "auto", "metal,moltenvk", file);
        pump(ctx, 1.5);
        expect_playing(ctx, "moltenvk", "metal,moltenvk with Metal failing");
        mpv_terminate_destroy(ctx);

        layer = make_layer();
        ctx = create(layer, "auto", "metal", file);
        pump(ctx, 1.5);
        check(!is(ctx, "current-gpu-context", "metal") &&
              !is(ctx, "current-gpu-context", "moltenvk"),
              "control: metal alone with Metal failing has no context");
        mpv_terminate_destroy(ctx);
        break_metal(false);
        show_errors = true;
        errors = 0;
    }
}

static void switching(const char *file, bool playing)
{
    const char *state = playing ? "playing" : "idle";
    char line[256];
    @autoreleasepool {
        CAMetalLayer *layer = make_layer();
        mpv_handle *ctx = create(layer, "auto", "moltenvk", playing ? file : NULL);
        pump(ctx, 1.5);
        check(is(ctx, "current-gpu-context", "moltenvk"),
              playing ? "playing: starts on moltenvk" : "idle: starts on moltenvk");

        const char *order[] = {"metal", "moltenvk", "metal", "moltenvk"};
        for (int i = 0; i < 4; i++) {
            int err = mpv_set_property_string(ctx, "gpu-context", order[i]);
            double took = wait_context(ctx, order[i]);
            snprintf(line, sizeof(line), "%s: set gpu-context=%s: %s, took %.0f ms",
                     state, order[i], mpv_error_string(err), took * 1000);
            check(err >= 0 && took >= 0, line);
            if (playing) {
                pump(ctx, 0.5);
                snprintf(line, sizeof(line), "playing on %s after the switch", order[i]);
                expect_playing(ctx, order[i], line);
            }
        }

        if (!playing) {
            // The player that was switched while idle then plays normally.
            mpv_set_property_string(ctx, "gpu-context", "metal");
            wait_context(ctx, "metal");
            const char *load[] = {"loadfile", file, NULL};
            mpv_command(ctx, load);
            pump(ctx, 1.5);
            expect_playing(ctx, "metal", "idle: loadfile after switching to metal");
        }
        snprintf(line, sizeof(line), "%s: no errors logged while switching", state);
        check(!errors, line);
        errors = 0;
        mpv_terminate_destroy(ctx);
    }
}

// The player sets gpu-api=vulkan today, which leaves Metal out.
static void wrong_api(const char *file)
{
    @autoreleasepool {
        CAMetalLayer *layer = make_layer();
        mpv_handle *ctx = create(layer, "vulkan", "moltenvk", file);
        pump(ctx, 1.5);
        show_errors = false;
        mpv_set_property_string(ctx, "gpu-context", "metal");
        pump(ctx, 1.5);
        printf("gpu-api=vulkan, then gpu-context=metal: current-gpu-context=%s vo=%s "
               "time-pos=%s errors=%d\n", prop(ctx, "current-gpu-context"),
               prop(ctx, "current-vo"), prop(ctx, "time-pos"), errors);
        check(!is(ctx, "current-gpu-context", "metal"),
              "gpu-api=vulkan does not give a metal context");
        mpv_set_property_string(ctx, "gpu-api", "auto");
        pump(ctx, 1.5);
        printf("then gpu-api=auto: current-gpu-context=%s vo=%s time-pos=%s\n",
               prop(ctx, "current-gpu-context"), prop(ctx, "current-vo"),
               prop(ctx, "time-pos"));
        const char *load[] = {"loadfile", file, NULL};
        mpv_command(ctx, load);
        pump(ctx, 1.5);
        expect_playing(ctx, "metal", "gpu-api=auto, then the file loaded again");
        mpv_terminate_destroy(ctx);
        show_errors = true;
        errors = 0;
    }
}

int main(int argc, char **argv)
{
    setbuf(stdout, NULL);
    if (argc != 2) {
        fprintf(stderr, "usage: %s FILE\n", argv[0]);
        return 2;
    }
    @autoreleasepool {
        fallback(argv[1]);
        switching(argv[1], false);
        switching(argv[1], true);
        wrong_api(argv[1]);
    }
    printf("switch: %s\n", failures ? "FAILED" : "all checks passed");
    return failures != 0;
}
