/*
 * Platform-neutral libmpv subtitle rendering smoke test.
 *
 * Loads a still PNG, attaches a Chinese SRT, waits for the subtitle to become
 * visible, then compares screenshot-raw output for flags "video" and
 * "subtitles". With vo=null mpv draws subtitles into the software frame.
 */
#include <mpv/client.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static bool glyph_failure = false;
static bool font_selected = false;
static char selected_font[1024];

static double now_seconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1000000000.0;
}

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

static void handle_log(const char *text)
{
    if (!text)
        return;

    if (strstr(text, "fontselect: (") != NULL) {
        const char *arrow = strstr(text, " -> ");
        if (arrow) {
            const char *path = arrow + 4;
            const char *comma = strchr(path, ',');
            size_t len = comma ? (size_t)(comma - path) : strlen(path);
            while (len > 0 &&
                   (path[len - 1] == '\n' || path[len - 1] == '\r' ||
                    path[len - 1] == ' ')) {
                len--;
            }
            if (len > 0) {
                if (len >= sizeof(selected_font))
                    len = sizeof(selected_font) - 1;
                memcpy(selected_font, path, len);
                selected_font[len] = '\0';
                font_selected = true;
                printf("subtitles: selected font: %s\n", selected_font);
                fflush(stdout);
            }
        }
    }

    /* "selecting one more font" is libass going on to a fallback font, which
     * is not a failure: a glyph no font has is reported separately. */
    if ((strstr(text, "Glyph") != NULL && strstr(text, "not found") != NULL &&
         strstr(text, "selecting one more font") == NULL) ||
        strstr(text, "failed to find any fallback") != NULL ||
        strstr(text, "fontselect: failed") != NULL) {
        glyph_failure = true;
        fprintf(stderr, "FAIL: missing glyph log: %s", text);
    }
}

static void process_event(mpv_event *event)
{
    if (!event)
        return;
    if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
        mpv_event_log_message *msg = event->data;
        handle_log(msg->text);
    }
}

static mpv_event *wait_event(mpv_handle *ctx, double timeout)
{
    mpv_event *event = mpv_wait_event(ctx, timeout);
    process_event(event);
    return event;
}

static void set_option_ok(mpv_handle *ctx, const char *name, const char *value)
{
    int err = mpv_set_option_string(ctx, name, value);
    if (err < 0) {
        fprintf(stderr, "FAIL: option %s=%s: %s\n", name, value,
                mpv_error_string(err));
        exit(1);
    }
}

static void command_ok(mpv_handle *ctx, const char *what, const char **args)
{
    int err = mpv_command(ctx, args);
    if (err < 0)
        fail_cmd(what, err);
}

static void wait_file_loaded(mpv_handle *ctx)
{
    double deadline = now_seconds() + 10.0;
    for (;;) {
        double left = deadline - now_seconds();
        if (left <= 0.0)
            fail("timed out waiting for image to load");
        mpv_event *event = wait_event(ctx, left < 0.1 ? left : 0.1);
        if (event->event_id == MPV_EVENT_FILE_LOADED)
            return;
        if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = event->data;
            fprintf(stderr, "FAIL: image ended before loading (reason %d, error %d)\n",
                    (int)ef->reason, ef->error);
            exit(1);
        }
    }
}

static void wait_vo_configured(mpv_handle *ctx)
{
    double deadline = now_seconds() + 5.0;
    for (;;) {
        int flag = 0;
        if (mpv_get_property(ctx, "vo-configured", MPV_FORMAT_FLAG, &flag) >= 0 &&
            flag) {
            return;
        }
        if (now_seconds() >= deadline)
            fail("timed out waiting for vo-configured");
        wait_event(ctx, 0.05);
    }
}

static const mpv_node *map_get(const mpv_node *map, const char *key)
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

static const char *map_get_string(const mpv_node *map, const char *key)
{
    const mpv_node *node = map_get(map, key);
    if (!node || node->format != MPV_FORMAT_STRING)
        return NULL;
    return node->u.string;
}

static bool has_sub_track(mpv_handle *ctx)
{
    mpv_node node;
    memset(&node, 0, sizeof(node));
    int err = mpv_get_property(ctx, "track-list", MPV_FORMAT_NODE, &node);
    if (err < 0)
        return false;
    bool found = false;
    if (node.format == MPV_FORMAT_NODE_ARRAY) {
        mpv_node_list *list = node.u.list;
        for (int i = 0; i < list->num; i++) {
            const mpv_node *entry = &list->values[i];
            const char *type = map_get_string(entry, "type");
            const char *ext = map_get_string(entry, "external-filename");
            if (type && strcmp(type, "sub") == 0 && ext) {
                found = true;
                break;
            }
        }
    }
    mpv_free_node_contents(&node);
    return found;
}

static void wait_sub_track(mpv_handle *ctx)
{
    double deadline = now_seconds() + 10.0;
    while (!has_sub_track(ctx)) {
        if (now_seconds() >= deadline)
            fail("timed out waiting for subtitle track");
        wait_event(ctx, 0.05);
    }
}

typedef struct shot {
    int64_t width;
    int64_t height;
    int64_t stride;
    const unsigned char *data;
    size_t size;
} shot;

static shot parse_shot(const mpv_node *result, const char *label)
{
    shot out;
    memset(&out, 0, sizeof(out));
    const mpv_node *w = map_get(result, "w");
    const mpv_node *h = map_get(result, "h");
    const mpv_node *stride = map_get(result, "stride");
    const mpv_node *fmt = map_get(result, "format");
    const mpv_node *data = map_get(result, "data");
    if (!w || w->format != MPV_FORMAT_INT64 ||
        !h || h->format != MPV_FORMAT_INT64 ||
        !stride || stride->format != MPV_FORMAT_INT64 ||
        !fmt || fmt->format != MPV_FORMAT_STRING ||
        !data || data->format != MPV_FORMAT_BYTE_ARRAY) {
        fprintf(stderr, "FAIL: %s screenshot result is malformed\n", label);
        exit(1);
    }
    if (strcmp(fmt->u.string, "rgba") != 0) {
        fprintf(stderr, "FAIL: %s screenshot format is %s, expected rgba\n",
                label, fmt->u.string);
        exit(1);
    }
    out.width = w->u.int64;
    out.height = h->u.int64;
    out.stride = stride->u.int64;
    out.data = data->u.ba->data;
    out.size = data->u.ba->size;
    if (out.width <= 0 || out.height <= 0 || out.stride < out.width * 4 ||
        out.size < (size_t)out.stride * (size_t)out.height) {
        fprintf(stderr, "FAIL: %s screenshot geometry is invalid\n", label);
        exit(1);
    }
    return out;
}

static void take_shot(mpv_handle *ctx, const char *flags, mpv_node *result,
                      const char *label)
{
    const char *cmd[] = {"screenshot-raw", flags, "rgba", NULL};
    int err = mpv_command_ret(ctx, cmd, result);
    if (err < 0)
        fail_cmd(label, err);
}

static long long measure_shots(const shot *video, const shot *subs,
                               int64_t *out_min_x, int64_t *out_min_y,
                               int64_t *out_max_x, int64_t *out_max_y)
{
    if (video->width != subs->width || video->height != subs->height) {
        fprintf(stderr, "FAIL: screenshot dimensions differ (%lldx%lld vs %lldx%lld)\n",
                (long long)video->width, (long long)video->height,
                (long long)subs->width, (long long)subs->height);
        exit(1);
    }
    int64_t width = video->width;
    int64_t height = video->height;
    long long diff = 0;
    int64_t min_x = width, min_y = height, max_x = -1, max_y = -1;
    for (int64_t y = 0; y < height; y++) {
        const unsigned char *a = video->data + (size_t)y * (size_t)video->stride;
        const unsigned char *b = subs->data + (size_t)y * (size_t)subs->stride;
        for (int64_t x = 0; x < width; x++) {
            if (memcmp(a + (size_t)x * 4, b + (size_t)x * 4, 4) != 0) {
                diff++;
                if (x < min_x)
                    min_x = x;
                if (x > max_x)
                    max_x = x;
                if (y < min_y)
                    min_y = y;
                if (y > max_y)
                    max_y = y;
            }
        }
    }
    *out_min_x = min_x;
    *out_min_y = min_y;
    *out_max_x = max_x;
    *out_max_y = max_y;
    return diff;
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: %s <still.png> <subtitle.srt>\n", argv[0]);
        return 2;
    }
    const char *image = argv[1];
    const char *subtitle = argv[2];

    mpv_handle *ctx = mpv_create();
    if (!ctx)
        fail("mpv_create returned NULL");
    set_option_ok(ctx, "vo", "null");
    set_option_ok(ctx, "ao", "null");
    set_option_ok(ctx, "idle", "yes");
    set_option_ok(ctx, "config", "no");
    set_option_ok(ctx, "terminal", "no");
    set_option_ok(ctx, "image-display-duration", "inf");
#ifdef _WIN32
    /* libass asks DirectWrite; there is no fontconfig. */
    set_option_ok(ctx, "sub-font-provider", "auto");
#else
    set_option_ok(ctx, "sub-font-provider", "fontconfig");
#endif
    if (mpv_initialize(ctx) < 0)
        fail("mpv_initialize failed");
    if (mpv_request_log_messages(ctx, "v") < 0)
        fail("mpv_request_log_messages failed");

    const char *load[] = {"loadfile", image, NULL};
    command_ok(ctx, "loadfile", load);
    wait_file_loaded(ctx);
    wait_vo_configured(ctx);

    const char *add_sub[] = {"sub-add", subtitle, "select", NULL};
    command_ok(ctx, "sub-add", add_sub);
    wait_sub_track(ctx);

    long long diff = 0;
    int64_t min_x = 0, min_y = 0, max_x = 0, max_y = 0;
    double deadline = now_seconds() + 10.0;
    for (;;) {
        mpv_node video_result;
        mpv_node subs_result;
        memset(&video_result, 0, sizeof(video_result));
        memset(&subs_result, 0, sizeof(subs_result));
        take_shot(ctx, "video", &video_result, "screenshot-raw video");
        take_shot(ctx, "subtitles", &subs_result, "screenshot-raw subtitles");
        shot video = parse_shot(&video_result, "video");
        shot subs = parse_shot(&subs_result, "subtitles");
        diff = measure_shots(&video, &subs, &min_x, &min_y, &max_x, &max_y);
        mpv_free_node_contents(&video_result);
        mpv_free_node_contents(&subs_result);
        if (diff >= 500)
            break;
        if (now_seconds() >= deadline)
            fail("timed out waiting for subtitle pixels");
        wait_event(ctx, 0.1);
    }
    printf("subtitles: differing pixels=%lld\n", diff);
    printf("subtitles: subtitle bbox=(%lld,%lld)-(%lld,%lld)\n",
           (long long)min_x, (long long)min_y, (long long)max_x, (long long)max_y);
    if (max_x - min_x + 1 < 16 || max_y - min_y + 1 < 8)
        fail("subtitle difference box is too small");

    for (;;) {
        mpv_event *event = mpv_wait_event(ctx, 0.0);
        if (event->event_id == MPV_EVENT_NONE)
            break;
        process_event(event);
    }

    if (glyph_failure)
        fail("font selection reported missing glyphs");
    if (!font_selected) {
        fail("no selected font was reported in the mpv log");
    }
    printf("subtitles: selected font file: %s\n", selected_font);

    mpv_terminate_destroy(ctx);
    printf("subtitles: all checks passed\n");
    return 0;
}
