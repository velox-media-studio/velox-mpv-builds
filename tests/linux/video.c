/*
 * Video output test: plays colour bars through vo=gpu-next on a real Vulkan
 * surface and reads back what was drawn with screenshot-raw "window".
 *
 * usage: video <bars.mkv> <chinese.srt> <gpu-context> <output-dir>
 *
 * Checks that the requested output is in use, that the eight bars have their
 * colours within TOLERANCE per channel, and that a Chinese subtitle is drawn
 * with a CJK font and no missing glyphs.
 */
#include <mpv/client.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* Largest accepted difference of one 8-bit channel from the source colour:
 * room for dithering and rounding in the render pass. */
#define TOLERANCE 6
#define WIDTH 640
#define HEIGHT 360

static const uint8_t BARS[8][3] = {
    {191, 191, 191}, {191, 191, 0}, {0, 191, 191}, {0, 191, 0},
    {191, 0, 191},   {191, 0, 0},   {0, 0, 191},   {0, 0, 0},
};

static bool glyph_failure = false;
static bool cjk_font = false;
static bool restarted = false;

static void fail(const char *message)
{
    fprintf(stderr, "FAIL: %s\n", message);
    exit(1);
}

static void check(int err, const char *what)
{
    if (err < 0) {
        fprintf(stderr, "FAIL: %s: %s\n", what, mpv_error_string(err));
        exit(1);
    }
}

static double now_seconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/* Handle events for the given time. */
static void pump(mpv_handle *ctx, double seconds)
{
    double end = now_seconds() + seconds;
    do {
        mpv_event *event = mpv_wait_event(ctx, 0.05);
        if (event->event_id == MPV_EVENT_PLAYBACK_RESTART)
            restarted = true;
        if (event->event_id == MPV_EVENT_END_FILE)
            fail("playback ended early");
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *msg = event->data;
            const char *text = msg->text;
            if (msg->log_level <= MPV_LOG_LEVEL_WARN)
                fprintf(stderr, "[%s] %s: %s", msg->level, msg->prefix, text);
            if (strstr(text, "fontselect: (") && strstr(text, "CJK")) {
                printf("video: %s", text);
                cjk_font = true;
            }
            /* "selecting one more font" is an ordinary fallback. */
            if ((strstr(text, "Glyph") && strstr(text, "not found") &&
                 !strstr(text, "selecting one more font")) ||
                strstr(text, "failed to find any fallback") ||
                strstr(text, "fontselect: failed")) {
                fprintf(stderr, "missing glyph: %s", text);
                glyph_failure = true;
            }
        }
    } while (now_seconds() < end);
}

static void expect_string(mpv_handle *ctx, const char *property, const char *expected)
{
    char *value = mpv_get_property_string(ctx, property);
    printf("video: %s = %s\n", property, value ? value : "(unset)");
    if (!value || strcmp(value, expected) != 0)
        fail("unexpected video output");
    mpv_free(value);
}

/* The window picture as tightly packed RGB, written to <dir>/<name>.ppm too. */
static uint8_t *shot(mpv_handle *ctx, const char *dir, const char *name)
{
    const char *cmd[] = {"screenshot-raw", "window", "rgba", NULL};
    mpv_node result;
    check(mpv_command_ret(ctx, cmd, &result), "screenshot-raw window");
    if (result.format != MPV_FORMAT_NODE_MAP)
        fail("screenshot result is not a map");

    int64_t w = 0, h = 0, stride = 0;
    const uint8_t *data = NULL;
    size_t size = 0;
    for (int i = 0; i < result.u.list->num; i++) {
        const char *key = result.u.list->keys[i];
        mpv_node *v = &result.u.list->values[i];
        if (!strcmp(key, "w"))
            w = v->u.int64;
        else if (!strcmp(key, "h"))
            h = v->u.int64;
        else if (!strcmp(key, "stride"))
            stride = v->u.int64;
        else if (!strcmp(key, "data")) {
            data = v->u.ba->data;
            size = v->u.ba->size;
        }
    }
    printf("video: %s: %lldx%lld\n", name, (long long)w, (long long)h);
    if (w != WIDTH || h != HEIGHT || stride < w * 4 || !data || size < (size_t)(stride * h))
        fail("screenshot has the wrong geometry");

    uint8_t *rgb = malloc((size_t)WIDTH * HEIGHT * 3);
    if (!rgb)
        fail("out of memory");
    for (int y = 0; y < HEIGHT; y++)
        for (int x = 0; x < WIDTH; x++)
            memcpy(rgb + (y * WIDTH + x) * 3, data + y * stride + x * 4, 3);
    mpv_free_node_contents(&result);

    char path[2048];
    snprintf(path, sizeof(path), "%s/%s.ppm", dir, name);
    FILE *file = fopen(path, "wb");
    if (!file)
        fail("cannot write the screenshot");
    fprintf(file, "P6\n%d %d\n255\n", WIDTH, HEIGHT);
    fwrite(rgb, 3, (size_t)WIDTH * HEIGHT, file);
    fclose(file);
    return rgb;
}

static void check_bars(const uint8_t *rgb)
{
    int worst = 0;
    for (int bar = 0; bar < 8; bar++) {
        int x = bar * WIDTH / 8 + WIDTH / 16;
        const uint8_t *p = rgb + (HEIGHT / 4 * WIDTH + x) * 3;
        printf("video: bar %d: got %d,%d,%d expected %d,%d,%d\n", bar, p[0], p[1], p[2],
               BARS[bar][0], BARS[bar][1], BARS[bar][2]);
        for (int c = 0; c < 3; c++) {
            int d = abs((int)p[c] - (int)BARS[bar][c]);
            worst = d > worst ? d : worst;
        }
    }
    printf("video: largest channel difference %d (tolerance %d)\n", worst, TOLERANCE);
    if (worst > TOLERANCE)
        fail("colour bars are wrong");
}

int main(int argc, char **argv)
{
    if (argc != 5) {
        fprintf(stderr, "usage: %s <bars.mkv> <chinese.srt> <gpu-context> <output-dir>\n", argv[0]);
        return 2;
    }
    mpv_handle *ctx = mpv_create();
    if (!ctx)
        fail("mpv_create");
    const char *options[][2] = {
        {"config", "no"},          {"terminal", "no"},  {"idle", "yes"},
        {"pause", "yes"},          {"ao", "null"},      {"vo", "gpu-next"},
        {"gpu-api", "vulkan"},     {"gpu-context", argv[3]},
        {"gpu-sw", "yes"}, /* the test machine only has a software Vulkan driver */
        {"hidpi-window-scale", "no"}, {"osd-level", "0"},
        {"sub-visibility", "no"},
    };
    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++)
        check(mpv_set_option_string(ctx, options[i][0], options[i][1]), options[i][0]);
    check(mpv_initialize(ctx), "mpv_initialize");
    check(mpv_request_log_messages(ctx, "v"), "request log messages");

    const char *load[] = {"loadfile", argv[1], NULL};
    check(mpv_command(ctx, load), "loadfile");
    for (int i = 0; i < 300 && !restarted; i++)
        pump(ctx, 0.1);
    if (!restarted)
        fail("playback did not start");
    const char *add[] = {"sub-add", argv[2], NULL};
    check(mpv_command(ctx, add), "sub-add");
    pump(ctx, 2.0);

    expect_string(ctx, "current-vo", "gpu-next");
    expect_string(ctx, "current-gpu-context", argv[3]);

    uint8_t *plain = shot(ctx, argv[4], "plain");
    check_bars(plain);

    check(mpv_set_property_string(ctx, "sub-visibility", "yes"), "sub-visibility");
    pump(ctx, 2.0);
    uint8_t *subbed = shot(ctx, argv[4], "subtitled");

    long changed = 0;
    for (size_t i = (size_t)WIDTH * (HEIGHT * 2 / 3) * 3; i < (size_t)WIDTH * HEIGHT * 3; i += 3)
        if (abs(subbed[i] - plain[i]) + abs(subbed[i + 1] - plain[i + 1]) +
                abs(subbed[i + 2] - plain[i + 2]) > 60)
            changed++;
    printf("video: %ld pixels changed by the subtitle\n", changed);
    if (changed < 200)
        fail("the subtitle was not drawn");
    if (!cjk_font)
        fail("no CJK font was selected for the Chinese subtitle");
    if (glyph_failure)
        fail("the subtitle has missing glyphs");

    free(plain);
    free(subbed);
    mpv_terminate_destroy(ctx);
    printf("video: PASS\n");
    return 0;
}
