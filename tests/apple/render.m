/*
 * Apple render test: drives mpv's moltenvk context with a standalone
 * CAMetalLayer (no NSApplication, no window, no focus).
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include <mpv/client.h>

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct shot {
    int w;
    int h;
    int stride;
    unsigned char *data;
};

static void fail(const char *message)
{
    fprintf(stderr, "FAIL: %s\n", message);
    exit(1);
}

static void fail_cmd(const char *what, int err)
{
    fprintf(stderr, "FAIL: %s: %s\n", what, mpv_error_string(err));
    exit(1);
}

static double wall_time(void)
{
    return [NSDate timeIntervalSinceReferenceDate];
}

static void set_option_string(mpv_handle *ctx, const char *name, const char *value)
{
    int err = mpv_set_option_string(ctx, name, value);
    if (err < 0) {
        fprintf(stderr, "FAIL: option %s=%s: %s\n", name, value,
                mpv_error_string(err));
        exit(1);
    }
}

static void set_option_int(mpv_handle *ctx, const char *name, int64_t value)
{
    int err = mpv_set_option(ctx, name, MPV_FORMAT_INT64, &value);
    if (err < 0) {
        fprintf(stderr, "FAIL: option %s=%lld: %s\n", name,
                (long long)value, mpv_error_string(err));
        exit(1);
    }
}

static void handle_log(mpv_event *event)
{
    if (event->event_id != MPV_EVENT_LOG_MESSAGE)
        return;
    mpv_event_log_message *msg = event->data;
    fprintf(stderr, "mpv[%s/%s]: %s", msg->prefix, msg->level, msg->text);
}

static void command_ok(mpv_handle *ctx, const char *what, const char **args)
{
    int err = mpv_command(ctx, args);
    if (err < 0)
        fail_cmd(what, err);
}

static void load_file(mpv_handle *ctx, const char *path)
{
    fprintf(stderr, "render: loading %s\n", path);
    const char *cmd[] = {"loadfile", path, NULL};
    command_ok(ctx, "loadfile", cmd);
    double deadline = wall_time() + 10.0;
    for (;;) {
        double left = deadline - wall_time();
        if (left <= 0.0) {
            fprintf(stderr, "FAIL: timed out loading %s\n", path);
            exit(1);
        }
        mpv_event *event = mpv_wait_event(ctx, left < 0.05 ? left : 0.05);
        handle_log(event);
        if (event->event_id == MPV_EVENT_FILE_LOADED)
            return;
        if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = event->data;
            /* Replacing a playing file emits STOP for the previous entry. */
            if (ef->reason == MPV_END_FILE_REASON_ERROR) {
                fprintf(stderr, "FAIL: %s ended before loading (reason %d, %s)\n",
                        path, (int)ef->reason, mpv_error_string(ef->error));
                exit(1);
            }
        }
    }
}

static bool get_int_prop(mpv_handle *ctx, const char *name, int64_t *out)
{
    int64_t value = 0;
    if (mpv_get_property(ctx, name, MPV_FORMAT_INT64, &value) < 0)
        return false;
    *out = value;
    return true;
}

static void wait_osd_size(mpv_handle *ctx, int want_w, int want_h,
                          double timeout, const char *label)
{
    double start = wall_time();
    double deadline = start + timeout;
    int64_t w = 0, h = 0;
    for (;;) {
        bool ok_w = get_int_prop(ctx, "osd-width", &w);
        bool ok_h = get_int_prop(ctx, "osd-height", &h);
        if (ok_w && ok_h && w == want_w && h == want_h) {
            printf("render: %s: osd-width=%lld osd-height=%lld after %.3fs\n",
                   label, (long long)w, (long long)h, wall_time() - start);
            return;
        }
        if (wall_time() >= deadline) {
            fprintf(stderr,
                    "FAIL: %s: osd dimensions became %lldx%lld, expected %dx%d within %.1fs\n",
                    label, (long long)w, (long long)h, want_w, want_h, timeout);
            exit(1);
        }
        mpv_event *event = mpv_wait_event(ctx, 0.02);
        handle_log(event);
    }
}

static mpv_node *map_get(mpv_node *map, const char *key)
{
    if (map->format != MPV_FORMAT_NODE_MAP)
        return NULL;
    mpv_node_list *list = map->u.list;
    for (int i = 0; i < list->num; i++) {
        if (strcmp(list->keys[i], key) == 0)
            return &list->values[i];
    }
    return NULL;
}

static bool take_shot(mpv_handle *ctx, struct shot *out)
{
    memset(out, 0, sizeof(*out));
    mpv_node args[3];
    memset(args, 0, sizeof(args));
    args[0].format = MPV_FORMAT_STRING;
    args[0].u.string = "screenshot-raw";
    args[1].format = MPV_FORMAT_STRING;
    args[1].u.string = "window";
    args[2].format = MPV_FORMAT_STRING;
    args[2].u.string = "rgba";
    mpv_node_list list = {
        .num = 3,
        .values = args,
        .keys = NULL,
    };
    mpv_node node = {0};
    node.format = MPV_FORMAT_NODE_ARRAY;
    node.u.list = &list;
    mpv_node reply = {0};
    int err = mpv_command_node(ctx, &node, &reply);
    if (err < 0) {
        fprintf(stderr, "FAIL: screenshot-raw: %s\n", mpv_error_string(err));
        exit(1);
    }
    if (reply.format != MPV_FORMAT_NODE_MAP) {
        mpv_free_node_contents(&reply);
        fail("screenshot-raw did not return a map");
    }
    mpv_node *w_node = map_get(&reply, "w");
    mpv_node *h_node = map_get(&reply, "h");
    mpv_node *stride_node = map_get(&reply, "stride");
    mpv_node *format_node = map_get(&reply, "format");
    mpv_node *data_node = map_get(&reply, "data");
    if (!w_node || !h_node || !stride_node || !format_node || !data_node ||
        w_node->format != MPV_FORMAT_INT64 || h_node->format != MPV_FORMAT_INT64 ||
        stride_node->format != MPV_FORMAT_INT64 ||
        format_node->format != MPV_FORMAT_STRING ||
        data_node->format != MPV_FORMAT_BYTE_ARRAY) {
        mpv_free_node_contents(&reply);
        fail("screenshot-raw returned unexpected fields");
    }
    if (strcmp(format_node->u.string, "rgba") != 0) {
        mpv_free_node_contents(&reply);
        fail("screenshot-raw did not use rgba format");
    }
    out->w = (int)w_node->u.int64;
    out->h = (int)h_node->u.int64;
    out->stride = (int)stride_node->u.int64;
    size_t bytes = (size_t)(out->stride > 0 ? out->stride : -out->stride) *
                   (size_t)out->h;
    if (bytes != data_node->u.ba->size) {
        mpv_free_node_contents(&reply);
        fail("screenshot-raw byte size does not match dimensions");
    }
    out->data = malloc(bytes);
    if (!out->data) {
        mpv_free_node_contents(&reply);
        fail("out of memory copying screenshot");
    }
    memcpy(out->data, data_node->u.ba->data, bytes);
    mpv_free_node_contents(&reply);
    return true;
}

static void free_shot(struct shot *shot)
{
    free(shot->data);
    shot->data = NULL;
}

static void pixel_at(struct shot *shot, int x, int y,
                     int *r, int *g, int *b)
{
    if (x < 0 || y < 0 || x >= shot->w || y >= shot->h)
        fail("pixel sample out of bounds");
    int bpp = 4;
    int index = y * shot->stride + x * bpp;
    const unsigned char *p = shot->data + index;
    *r = p[0];
    *g = p[1];
    *b = p[2];
}

static bool near_rgb(struct shot *shot, int x, int y,
                     int er, int eg, int eb, int tol)
{
    int r, g, b;
    pixel_at(shot, x, y, &r, &g, &b);
    return abs(r - er) <= tol && abs(g - eg) <= tol && abs(b - eb) <= tol;
}

static bool check_quadrants(struct shot *shot)
{
    if (shot->w != 1280 || shot->h != 720)
        return false;
    return near_rgb(shot, 320, 180, 255, 0, 0, 16) &&
           near_rgb(shot, 960, 180, 0, 255, 0, 16) &&
           near_rgb(shot, 320, 540, 0, 0, 255, 16) &&
           near_rgb(shot, 960, 540, 255, 255, 0, 16);
}

static bool check_letterbox(struct shot *shot)
{
    if (shot->w != 1600 || shot->h != 900)
        return false;
    bool center = near_rgb(shot, 800, 450, 0, 255, 255, 16);
    bool top = near_rgb(shot, 800, 10, 0, 255, 255, 16);
    bool bottom = near_rgb(shot, 800, 890, 0, 255, 255, 16);
    bool inner_left = near_rgb(shot, 460, 450, 0, 255, 255, 16);
    bool inner_right = near_rgb(shot, 1140, 450, 0, 255, 255, 16);
    bool outer_left = near_rgb(shot, 420, 450, 0, 0, 0, 4);
    bool outer_right = near_rgb(shot, 1180, 450, 0, 0, 0, 4);
    bool far_left = near_rgb(shot, 100, 450, 0, 0, 0, 4);
    bool far_right = near_rgb(shot, 1500, 450, 0, 0, 0, 4);
    return center && top && bottom && inner_left && inner_right &&
           outer_left && outer_right && far_left && far_right;
}

static void wait_for_shot_pattern(mpv_handle *ctx, const char *label,
                                  bool (*predicate)(struct shot *))
{
    double deadline = wall_time() + 8.0;
    struct shot last = {0};
    bool have_last = false;
    while (wall_time() < deadline) {
        struct shot shot;
        take_shot(ctx, &shot);
        if (predicate(&shot)) {
            printf("render: %s: screenshot %dx%d matched\n",
                   label, shot.w, shot.h);
            free_shot(&shot);
            if (have_last)
                free_shot(&last);
            return;
        }
        if (have_last)
            free_shot(&last);
        last = shot;
        have_last = true;
        mpv_event *event = mpv_wait_event(ctx, 0);
        handle_log(event);
        [NSThread sleepForTimeInterval:0.05];
    }
    if (have_last) {
        int r, g, b;
        fprintf(stderr, "FAIL: %s: last screenshot %dx%d\n", label,
                last.w, last.h);
        if (last.w > 0 && last.h > 0) {
            pixel_at(&last, last.w / 2, last.h / 2, &r, &g, &b);
            fprintf(stderr, "render: center pixel was %d,%d,%d\n", r, g, b);
        }
        free_shot(&last);
    }
    fprintf(stderr, "FAIL: %s: timed out waiting for expected pixels\n", label);
    exit(1);
}

int main(int argc, char **argv)
{
    setbuf(stdout, NULL);
    if (argc != 3) {
        fprintf(stderr, "usage: %s <quadrants.png> <portrait.png>\n", argv[0]);
        return 2;
    }

    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) {
            fprintf(stderr,
                    "skipped: no Metal device available (MTLCreateSystemDefaultDevice returned nil)\n");
            return 77;
        }
        if ([device.name rangeOfString:@"Apple Paravirtual"].location != NSNotFound) {
            fprintf(stderr,
                    "skipped: Metal device is '%s' (Apple Paravirtual device). "
                    "MoltenVK cannot create images on this virtual GPU; "
                    "the render test requires a real Metal GPU.\n",
                    [device.name UTF8String]);
            return 77;
        }

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;
        layer.bounds = CGRectMake(0, 0, 640, 360);
        layer.contentsScale = 2.0;

        mpv_handle *ctx = mpv_create();
        if (!ctx)
            fail("mpv_create returned NULL");
        set_option_string(ctx, "config", "no");
        set_option_string(ctx, "terminal", "no");
        set_option_string(ctx, "idle", "yes");
        set_option_string(ctx, "vo", "gpu");
        set_option_string(ctx, "gpu-api", "vulkan");
        set_option_string(ctx, "gpu-context", "moltenvk");
        set_option_string(ctx, "ao", "null");
        set_option_string(ctx, "hwdec", "no");
        set_option_string(ctx, "keepaspect", "yes");
        set_option_string(ctx, "background-color", "#000000");
        set_option_string(ctx, "osd-level", "0");
        set_option_string(ctx, "image-display-duration", "inf");
        set_option_string(ctx, "input-default-bindings", "no");
        set_option_string(ctx, "input-vo-keyboard", "no");
        set_option_int(ctx, "wid", (int64_t)(intptr_t)(__bridge void *)layer);

        int err = mpv_initialize(ctx);
        if (err < 0)
            fail_cmd("mpv_initialize", err);
        mpv_request_log_messages(ctx, "warn");

        load_file(ctx, argv[1]);
        wait_osd_size(ctx, 1280, 720, 8.0, "initial 640x360 @2x");
        wait_for_shot_pattern(ctx, "initial four-color image", check_quadrants);

        layer.bounds = CGRectMake(0, 0, 800, 450);
        wait_osd_size(ctx, 1600, 900, 1.0, "resized 800x450 @2x");

        load_file(ctx, argv[2]);
        wait_for_shot_pattern(ctx, "portrait image aspect fit", check_letterbox);

        mpv_terminate_destroy(ctx);
        printf("render: all checks passed\n");
    }
    return 0;
}
