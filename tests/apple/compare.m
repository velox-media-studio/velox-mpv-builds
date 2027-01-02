/*
 * Render the same frame with gpu-context=moltenvk and gpu-context=metal and
 * compare the pixels of screenshot-raw window. No window, no NSApplication,
 * no focus. Exits non-zero when a channel differs by more than COMPARE_MAX
 * (default 1) or mpv logged an error.
 *
 * usage: compare NAME OUTDIR FILE WIDTH HEIGHT [option=value ...]
 *
 * COMPARE_A and COMPARE_B name the two sides (default moltenvk and metal).
 * "default" sets neither gpu-api nor gpu-context, so it must end up on
 * moltenvk. COMPARE_B_EXTRA=opt=value changes only side B, as a control.
 * COMPARE_DEPTH=10 takes 16-bit screenshots and counts differences (and
 * COMPARE_MAX) in 10-bit steps; PNGs are still 8-bit.
 * COMPARE_SAVE saves PNGs; COMPARE_RAW saves side A's RGBA bytes, to compare
 * two builds of the library.
 */
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

#include <mpv/client.h>

#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

struct shot {
    int w, h;
    unsigned char *data; // tightly packed RGBA
    uint16_t *deep;      // the same at 16 bits, with COMPARE_DEPTH=10
    char hwdec[64];
    double time_pos;
    int errors;
};

static void die(const char *what, const char *detail)
{
    fprintf(stderr, "FAIL: %s: %s\n", what, detail);
    exit(1);
}

static double now(void)
{
    return [NSDate timeIntervalSinceReferenceDate];
}

// libplacebo is built without LittleCMS, and mpv's first ICC update logs it
// as an error, with MoltenVK too. It is not a failure of the context.
static bool known_error(const char *text)
{
    return strstr(text, "compiled without LittleCMS") != NULL;
}

static void handle_log(mpv_event *event, struct shot *out)
{
    if (event->event_id != MPV_EVENT_LOG_MESSAGE)
        return;
    mpv_event_log_message *msg = event->data;
    if (msg->log_level <= MPV_LOG_LEVEL_WARN || getenv("COMPARE_VERBOSE"))
        fprintf(stderr, "mpv[%s/%s]: %s", msg->prefix, msg->level, msg->text);
    if (msg->log_level <= MPV_LOG_LEVEL_ERROR && !known_error(msg->text))
        out->errors++;
}

static mpv_node *map_get(mpv_node *map, const char *key)
{
    if (map->format != MPV_FORMAT_NODE_MAP)
        return NULL;
    for (int i = 0; i < map->u.list->num; i++) {
        if (!strcmp(map->u.list->keys[i], key))
            return &map->u.list->values[i];
    }
    return NULL;
}

static bool deep(void)
{
    const char *depth = getenv("COMPARE_DEPTH");
    return depth && !strcmp(depth, "10");
}

static void take_shot(mpv_handle *ctx, struct shot *out)
{
    const char *args[] = {"screenshot-raw", "window", deep() ? "rgba64" : "rgba", NULL};
    mpv_node reply = {0};
    int err = mpv_command_ret(ctx, args, &reply);
    if (err < 0)
        die("screenshot-raw", mpv_error_string(err));
    mpv_node *w = map_get(&reply, "w"), *h = map_get(&reply, "h");
    mpv_node *stride = map_get(&reply, "stride"), *data = map_get(&reply, "data");
    if (!w || !h || !stride || !data)
        die("screenshot-raw", "unexpected reply");
    out->w = (int)w->u.int64;
    out->h = (int)h->u.int64;
    out->data = malloc((size_t)out->w * out->h * 4);
    out->deep = deep() ? malloc((size_t)out->w * out->h * 8) : NULL;
    for (int y = 0; y < out->h; y++) {
        const char *row = (char *)data->u.ba->data + (ptrdiff_t)y * stride->u.int64;
        unsigned char *to = out->data + (size_t)y * out->w * 4;
        if (!out->deep) {
            memcpy(to, row, (size_t)out->w * 4);
            continue;
        }
        uint16_t *wide = out->deep + (size_t)y * out->w * 4;
        memcpy(wide, row, (size_t)out->w * 8);
        for (int x = 0; x < out->w * 4; x++)
            to[x] = wide[x] >> 8;
    }
    mpv_free_node_contents(&reply);
}

static void render(const char *context, const char *file, int width, int height,
                   int nopts, char **opts, struct shot *out)
{
    @autoreleasepool {
        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.bounds = CGRectMake(0, 0, width, height);
        layer.contentsScale = 1.0;

        mpv_handle *ctx = mpv_create();
        if (!ctx)
            die("mpv_create", "NULL");
        const char *defaults[][2] = {
            {"config", "no"}, {"terminal", "no"}, {"idle", "yes"},
            {"vo", "gpu-next"}, {"ao", "null"}, {"hwdec", "no"},
            {"pause", "yes"}, {"hr-seek", "yes"}, {"keep-open", "yes"},
            {"osd-level", "0"}, {"background-color", "#000000"},
            {"dither-depth", "no"}, {"deband", "no"}, {"interpolation", "no"},
            {"screenshot-high-bit-depth", deep() ? "yes" : "no"},
            // The player's setting, so the swapchain's color space matters.
            {"target-colorspace-hint", "yes"},
            {"sub-auto", "no"},
        };
        for (size_t i = 0; i < sizeof(defaults) / sizeof(defaults[0]); i++) {
            if (mpv_set_option_string(ctx, defaults[i][0], defaults[i][1]) < 0)
                die("default option", defaults[i][0]);
        }
        const bool unset = !strcmp(context, "default");
        const char *api = strcmp(context, "metal") ? "vulkan" : "metal";
        if (!unset && (mpv_set_option_string(ctx, "gpu-api", api) < 0 ||
                       mpv_set_option_string(ctx, "gpu-context", context) < 0))
            die("gpu-context", context);
        for (int i = 0; i < nopts; i++) {
            char *copy = strdup(opts[i]);
            char *eq = strchr(copy, '=');
            if (!eq)
                die("bad option", opts[i]);
            *eq = 0;
            int err = mpv_set_option_string(ctx, copy, eq + 1);
            if (err < 0)
                die(opts[i], mpv_error_string(err));
            free(copy);
        }
        int64_t wid = (int64_t)(intptr_t)(__bridge void *)layer;
        mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &wid);
        if (mpv_initialize(ctx) < 0)
            die("mpv_initialize", context);
        mpv_request_log_messages(ctx, getenv("COMPARE_VERBOSE") ? "v" : "warn");

        const char *cmd[] = {"loadfile", file, NULL};
        if (mpv_command(ctx, cmd) < 0)
            die("loadfile", file);
        double deadline = now() + 30.0;
        bool restarted = false;
        while (!restarted) {
            if (now() > deadline)
                die(context, "timed out waiting for playback restart");
            mpv_event *event = mpv_wait_event(ctx, 0.05);
            handle_log(event, out);
            if (event->event_id == MPV_EVENT_PLAYBACK_RESTART)
                restarted = true;
            if (event->event_id == MPV_EVENT_END_FILE)
                die(context, "file ended before the first frame");
        }
        // Let the VO draw the paused frame (subtitles included).
        for (double until = now() + 0.4; now() < until;)
            handle_log(mpv_wait_event(ctx, 0.05), out);

        take_shot(ctx, out);
        for (;;) {
            mpv_event *event = mpv_wait_event(ctx, 0);
            if (event->event_id == MPV_EVENT_NONE)
                break;
            handle_log(event, out);
        }
        char *hw = mpv_get_property_string(ctx, "hwdec-current");
        snprintf(out->hwdec, sizeof(out->hwdec), "%s", hw ? hw : "?");
        mpv_free(hw);
        mpv_get_property(ctx, "time-pos", MPV_FORMAT_DOUBLE, &out->time_pos);
        char *vo = mpv_get_property_string(ctx, "current-vo");
        char *gpu = mpv_get_property_string(ctx, "current-gpu-context");
        const char *want_vo = "gpu-next";
        for (int i = 0; i < nopts; i++) {
            if (!strncmp(opts[i], "vo=", 3))
                want_vo = opts[i] + 3;
        }
        if (!vo || strcmp(vo, want_vo) || !gpu ||
            strcmp(gpu, unset ? "moltenvk" : context))
            die(context, "did not end up on the requested vo/context");
        mpv_free(vo);
        mpv_free(gpu);
        mpv_terminate_destroy(ctx);
    }
}

static void put_be32(FILE *f, uint32_t v)
{
    unsigned char b[4] = {v >> 24, v >> 16, v >> 8, v};
    fwrite(b, 1, 4, f);
}

static void put_chunk(FILE *f, const char *kind, const unsigned char *data, size_t size)
{
    put_be32(f, (uint32_t)size);
    fwrite(kind, 1, 4, f);
    if (size)
        fwrite(data, 1, size, f);
    uLong crc = crc32(crc32(0L, Z_NULL, 0), (const Bytef *)kind, 4);
    if (size)
        crc = crc32(crc, data, (uInt)size);
    put_be32(f, (uint32_t)crc);
}

static void save_png(const char *dir, const char *name, const char *suffix,
                     const unsigned char *rgba, int w, int h)
{
    char path[1200];
    snprintf(path, sizeof(path), "%s/%s-%s.png", dir, name, suffix);
    size_t row = (size_t)w * 4, raw_size = (size_t)h * (row + 1);
    unsigned char *raw = malloc(raw_size);
    for (int y = 0; y < h; y++) {
        raw[y * (row + 1)] = 0;
        memcpy(raw + y * (row + 1) + 1, rgba + y * row, row);
    }
    uLongf size = compressBound(raw_size);
    unsigned char *packed = malloc(size);
    compress2(packed, &size, raw, raw_size, Z_BEST_SPEED);
    FILE *f = fopen(path, "wb");
    if (!f)
        die("cannot write", path);
    fwrite("\x89PNG\r\n\x1a\n", 1, 8, f);
    unsigned char ihdr[13] = {w >> 24, w >> 16, w >> 8, w,
                              h >> 24, h >> 16, h >> 8, h, 8, 6, 0, 0, 0};
    put_chunk(f, "IHDR", ihdr, 13);
    put_chunk(f, "IDAT", packed, size);
    put_chunk(f, "IEND", NULL, 0);
    fclose(f);
    free(raw);
    free(packed);
}

int main(int argc, char **argv)
{
    if (argc < 6) {
        fprintf(stderr, "usage: compare NAME OUTDIR FILE WIDTH HEIGHT [opt=val ...]\n");
        return 2;
    }
    const char *name = argv[1], *dir = argv[2], *file = argv[3];
    int width = atoi(argv[4]), height = atoi(argv[5]);
    // Reference and candidate; overridable to measure one context against itself.
    const char *ctx_a = getenv("COMPARE_A") ? getenv("COMPARE_A") : "moltenvk";
    const char *ctx_b = getenv("COMPARE_B") ? getenv("COMPARE_B") : "metal";

    struct shot a = {0}, b = {0};
    render(ctx_a, file, width, height, argc - 6, argv + 6, &a);
    // Negative control: COMPARE_B_EXTRA="brightness=1" changes only side B.
    char *opts_b[64];
    int nb = 0;
    for (int i = 6; i < argc && nb < 63; i++)
        opts_b[nb++] = argv[i];
    if (getenv("COMPARE_B_EXTRA"))
        opts_b[nb++] = getenv("COMPARE_B_EXTRA");
    render(ctx_b, file, width, height, nb, opts_b, &b);
    if (a.w != b.w || a.h != b.h)
        die(name, "screenshot sizes differ");

    size_t pixels = (size_t)a.w * a.h, over = 0, nonblack = 0;
    int max[3] = {0};
    double sum[3] = {0};
    unsigned char *diff = malloc(pixels * 4);
    for (size_t i = 0; i < pixels; i++) {
        int worst = 0;
        for (int c = 0; c < 3; c++) {
            int d = a.deep
                ? (int)lround(abs(a.deep[i * 4 + c] - b.deep[i * 4 + c]) * (1023.0 / 65535.0))
                : abs(a.data[i * 4 + c] - b.data[i * 4 + c]);
            sum[c] += d;
            if (d > max[c])
                max[c] = d;
            if (d > worst)
                worst = d;
            diff[i * 4 + c] = d * 40 > 255 ? 255 : d * 40;
        }
        diff[i * 4 + 3] = 255;
        over += worst > 2;
        nonblack += a.data[i * 4] > 8 || a.data[i * 4 + 1] > 8 || a.data[i * 4 + 2] > 8;
    }
    int worst = max[0] > max[1] ? max[0] : max[1];
    worst = max[2] > worst ? max[2] : worst;
    printf("%-22s %dx%d max=%d (R%d G%d B%d) mean=%.4f over2=%.4f%% "
           "nonblack=%.1f%% t=%.3f/%.3f hwdec=%s/%s errors=%d/%d\n",
           name, a.w, a.h, worst, max[0], max[1], max[2],
           (sum[0] + sum[1] + sum[2]) / (3.0 * pixels), 100.0 * over / pixels,
           100.0 * nonblack / pixels, a.time_pos, b.time_pos, a.hwdec, b.hwdec,
           a.errors, b.errors);
    const int limit = getenv("COMPARE_MAX") ? atoi(getenv("COMPARE_MAX")) : 1;
    if (getenv("COMPARE_RAW")) {
        char path[1200];
        snprintf(path, sizeof(path), "%s/%s.rgba", dir, name);
        FILE *f = fopen(path, "wb");
        if (!f || fwrite(a.data, 4, pixels, f) != pixels)
            die("cannot write", path);
        fclose(f);
    }
    if (worst > limit || getenv("COMPARE_SAVE")) {
        save_png(dir, name, ctx_a, a.data, a.w, a.h);
        save_png(dir, name, "other", b.data, b.w, b.h);
        save_png(dir, name, "diff40x", diff, a.w, a.h);
    }
    return worst > limit || a.errors || b.errors;
}
