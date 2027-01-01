/*
 * Apple render test: drives mpv's moltenvk context with a standalone
 * CAMetalLayer (no NSApplication, no window, no focus).
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include "layer_capture.h"

#include <mpv/client.h>

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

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

static mpv_node * __attribute__((unused)) map_get(mpv_node *map, const char *key)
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

static void __attribute__((unused)) take_shot_mpv(mpv_handle *ctx, struct shot *out)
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
    return;
}

// VELOX_GPU_CONTEXT picks the renderer (moltenvk or metal), VELOX_VO the VO.
static const char *env_or(const char *name, const char *fallback)
{
    const char *value = getenv(name);
    return value && *value ? value : fallback;
}

#if TARGET_OS_IPHONE
static id<MTLDevice> gShotDevice = nil;
#endif

static void take_shot(mpv_handle *ctx, struct shot *out)
{
#if TARGET_OS_IPHONE
    if (!strcmp(env_or("VELOX_GPU_CONTEXT", "moltenvk"), "metal")) {
        take_shot_mpv(ctx, out);
        return;
    }
    double deadline = wall_time() + 5.0;
    while (wall_time() < deadline) {
        struct vlx_capture_shot captured;
        if (vlx_layer_capture_shot(gShotDevice, &captured)) {
            out->w = captured.w;
            out->h = captured.h;
            out->stride = captured.stride;
            out->data = captured.data;
            return;
        }
        [NSThread sleepForTimeInterval:0.02];
    }
    fail("no presented CAMetalLayer drawable available");
#else
    take_shot_mpv(ctx, out);
#endif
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

static void write_be32(FILE *f, uint32_t value)
{
    unsigned char buf[4] = {
        (unsigned char)(value >> 24),
        (unsigned char)(value >> 16),
        (unsigned char)(value >> 8),
        (unsigned char)value,
    };
    fwrite(buf, 1, sizeof(buf), f);
}

static void write_png_chunk(FILE *f, const char kind[4],
                            const unsigned char *data, size_t size)
{
    write_be32(f, (uint32_t)size);
    fwrite(kind, 1, 4, f);
    if (size > 0)
        fwrite(data, 1, size, f);
    uLong crc = crc32(0L, Z_NULL, 0);
    crc = crc32(crc, (const Bytef *)kind, 4);
    if (size > 0)
        crc = crc32(crc, (const Bytef *)data, (uInt)size);
    write_be32(f, (uint32_t)crc);
}

static void save_png(const char *path, const struct shot *shot)
{
    if (!path || !*path)
        return;
    int bpp = 4;
    size_t row_bytes = (size_t)shot->w * (size_t)bpp;
    size_t raw_size = (size_t)shot->h * (row_bytes + 1);
    unsigned char *raw = malloc(raw_size);
    if (!raw)
        fail("out of memory encoding screenshot");
    for (int y = 0; y < shot->h; y++) {
        unsigned char *dst = raw + (size_t)y * (row_bytes + 1);
        dst[0] = 0;
        const unsigned char *src = shot->data + (ptrdiff_t)y * shot->stride;
        memcpy(dst + 1, src, row_bytes);
    }
    uLongf compressed_size = compressBound((uLong)raw_size);
    unsigned char *compressed = malloc((size_t)compressed_size);
    if (!compressed)
        fail("out of memory compressing screenshot");
    if (compress2(compressed, &compressed_size, raw, (uLong)raw_size,
                  Z_BEST_SPEED) != Z_OK)
        fail("failed to compress screenshot");
    FILE *f = fopen(path, "wb");
    if (!f) {
        fprintf(stderr, "FAIL: cannot open screenshot for writing: %s\n", path);
        exit(1);
    }
    static const unsigned char signature[8] = {
        0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a,
    };
    fwrite(signature, 1, sizeof(signature), f);
    unsigned char ihdr[13];
    ihdr[0] = (unsigned char)(shot->w >> 24);
    ihdr[1] = (unsigned char)(shot->w >> 16);
    ihdr[2] = (unsigned char)(shot->w >> 8);
    ihdr[3] = (unsigned char)shot->w;
    ihdr[4] = (unsigned char)(shot->h >> 24);
    ihdr[5] = (unsigned char)(shot->h >> 16);
    ihdr[6] = (unsigned char)(shot->h >> 8);
    ihdr[7] = (unsigned char)shot->h;
    ihdr[8] = 8;  /* bit depth */
    ihdr[9] = 6;  /* RGBA */
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    write_png_chunk(f, "IHDR", ihdr, sizeof(ihdr));
    write_png_chunk(f, "IDAT", compressed, (size_t)compressed_size);
    write_png_chunk(f, "IEND", NULL, 0);
    fclose(f);
    free(compressed);
    free(raw);
    printf("render: saved screenshot %s (%dx%d)\n", path, shot->w, shot->h);
}

static void wait_for_shot_pattern(mpv_handle *ctx, const char *label,
                                  bool (*predicate)(struct shot *),
                                  const char *save_path)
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
            save_png(save_path, &shot);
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
        if (save_path && *save_path) {
            char last_path[1100];
            snprintf(last_path, sizeof(last_path), "%s.last.png", save_path);
            save_png(last_path, &last);
        }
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

static void expect_prop(mpv_handle *ctx, const char *name, const char *want)
{
    char *got = mpv_get_property_string(ctx, name);
    if (!got || strcmp(got, want)) {
        fprintf(stderr, "FAIL: %s is %s, not %s\n", name, got ? got : "unset", want);
        exit(1);
    }
    mpv_free(got);
}

int main(int argc, char **argv)
{
    setbuf(stdout, NULL);
    if (argc != 3 && argc != 4) {
        fprintf(stderr,
                "usage: %s <quadrants.png> <portrait.png> [save-dir]\n",
                argv[0]);
        return 2;
    }
    char shot_quadrants[1024] = "";
    char shot_portrait[1024] = "";
    if (argc == 4) {
        snprintf(shot_quadrants, sizeof(shot_quadrants),
                 "%s/quadrants.png", argv[3]);
        snprintf(shot_portrait, sizeof(shot_portrait),
                 "%s/portrait.png", argv[3]);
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

#if TARGET_OS_IPHONE
        vlx_layer_capture_install();
        gShotDevice = device;
#endif

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
#if TARGET_OS_IPHONE
        layer.framebufferOnly = NO;
#else
        layer.framebufferOnly = YES;
#endif
        layer.bounds = CGRectMake(0, 0, 640, 360);
        layer.contentsScale = 2.0;

        mpv_handle *ctx = mpv_create();
        if (!ctx)
            fail("mpv_create returned NULL");
        set_option_string(ctx, "config", "no");
        set_option_string(ctx, "terminal", "no");
        set_option_string(ctx, "idle", "yes");
        const char *context = env_or("VELOX_GPU_CONTEXT", "moltenvk");
        const char *vo = env_or("VELOX_VO", "gpu");
        set_option_string(ctx, "vo", vo);
        set_option_string(ctx, "gpu-api", strcmp(context, "metal") ? "vulkan" : "metal");
        set_option_string(ctx, "gpu-context", context);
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
        expect_prop(ctx, "current-vo", vo);
        expect_prop(ctx, "current-gpu-context", context);
        wait_for_shot_pattern(ctx, "initial four-color image", check_quadrants,
                              shot_quadrants);

        layer.bounds = CGRectMake(0, 0, 800, 450);
        wait_osd_size(ctx, 1600, 900, 1.0, "resized 800x450 @2x");

        load_file(ctx, argv[2]);
        wait_for_shot_pattern(ctx, "portrait image aspect fit", check_letterbox,
                              shot_portrait);

        mpv_terminate_destroy(ctx);
        printf("render: all checks passed (%s, vo=%s)\n", context, vo);
    }
    return 0;
}
