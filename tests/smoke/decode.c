/*
 * Platform-neutral libmpv smoke test: decoder availability, local and HTTP
 * playback through EOF, and external SRT/ASS subtitle rendering.
 */
#include <mpv/client.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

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

static void command_ok(mpv_handle *ctx, const char *what, const char **args)
{
    int err = mpv_command(ctx, args);
    if (err < 0)
        fail_cmd(what, err);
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

static const char *map_get_string(mpv_node *map, const char *key)
{
    mpv_node *node = map_get(map, key);
    if (!node || node->format != MPV_FORMAT_STRING)
        return NULL;
    return node->u.string;
}

/* mpv reports Windows paths with backslashes. */
static const char *base_name(const char *path)
{
    const char *base = path;
    for (; *path; path++) {
        if (*path == '/' || *path == '\\')
            base = path + 1;
    }
    return base;
}

static bool has_sub_track(mpv_handle *ctx, const char *filename, int64_t *track_id)
{
    mpv_node node = {0};
    int err = mpv_get_property(ctx, "track-list", MPV_FORMAT_NODE, &node);
    if (err < 0)
        return false;
    bool found = false;
    if (node.format == MPV_FORMAT_NODE_ARRAY) {
        mpv_node_list *list = node.u.list;
        for (int i = 0; i < list->num; i++) {
            mpv_node *entry = &list->values[i];
            const char *type = map_get_string(entry, "type");
            const char *ext = map_get_string(entry, "external-filename");
            if (!type || strcmp(type, "sub") != 0 || !ext)
                continue;
            if (strcmp(base_name(ext), base_name(filename)) == 0) {
                mpv_node *id = map_get(entry, "id");
                if (track_id && id && id->format == MPV_FORMAT_INT64)
                    *track_id = id->u.int64;
                found = true;
                break;
            }
        }
    }
    mpv_free_node_contents(&node);
    return found;
}

static void check_decoders(mpv_handle *ctx)
{
    static const char *required[] = {
        "h264", "hevc", "av1", "vp9", "mpeg2video", "vc1",
        "aac", "ac3", "eac3", "truehd", "dts", "flac", "opus",
    };
    const int required_count = (int)(sizeof(required) / sizeof(required[0]));
    bool found[sizeof(required) / sizeof(required[0])];
    memset(found, 0, sizeof(found));

    mpv_node node = {0};
    int err = mpv_get_property(ctx, "decoder-list", MPV_FORMAT_NODE, &node);
    if (err < 0)
        fail_cmd("get decoder-list", err);
    if (node.format != MPV_FORMAT_NODE_ARRAY)
        fail("decoder-list is not an array");

    mpv_node_list *list = node.u.list;
    for (int i = 0; i < list->num; i++) {
        const char *codec = map_get_string(&list->values[i], "codec");
        if (!codec)
            continue;
        for (int j = 0; j < required_count; j++) {
            if (strcmp(codec, required[j]) == 0)
                found[j] = true;
        }
    }
    mpv_free_node_contents(&node);

    for (int j = 0; j < required_count; j++) {
        if (!found[j]) {
            fprintf(stderr, "FAIL: decoder-list missing codec '%s'\n", required[j]);
            exit(1);
        }
    }
    printf("smoke: decoder-list OK (%d required codecs)\n", required_count);
}

static void load_file(mpv_handle *ctx, const char *url)
{
    const char *cmd[] = {"loadfile", url, NULL};
    command_ok(ctx, "loadfile", cmd);

    double deadline = now_seconds() + 10.0;
    for (;;) {
        double left = deadline - now_seconds();
        if (left <= 0.0)
            fail("timed out waiting for file loaded");
        mpv_event *event = mpv_wait_event(ctx, left < 0.1 ? left : 0.1);
        if (event->event_id == MPV_EVENT_FILE_LOADED)
            return;
        if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = event->data;
            fprintf(stderr, "FAIL: file ended before loading (reason %d, error %d)\n",
                    (int)ef->reason, ef->error);
            exit(1);
        }
    }
}

static void wait_end_eof(mpv_handle *ctx, const char *label, double timeout)
{
    double deadline = now_seconds() + timeout;
    for (;;) {
        double left = deadline - now_seconds();
        if (left <= 0.0) {
            fprintf(stderr, "FAIL: %s timed out before EOF\n", label);
            exit(1);
        }
        mpv_event *event = mpv_wait_event(ctx, left < 0.05 ? left : 0.05);
        if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = event->data;
            if (ef->reason != MPV_END_FILE_REASON_EOF) {
                fprintf(stderr,
                        "FAIL: %s ended with reason %d (error %d), expected EOF\n",
                        label, (int)ef->reason, ef->error);
                exit(1);
            }
            return;
        }
    }
}

static void play_simple(mpv_handle *ctx, const char *url, const char *label)
{
    load_file(ctx, url);
    wait_end_eof(ctx, label, 15.0);
    printf("smoke: %s -> EOF\n", label);
}

static void play_with_sub(mpv_handle *ctx, const char *wav, const char *sub,
                          const char *expected_text, const char *label)
{
    load_file(ctx, wav);
    const char *add[] = {"sub-add", sub, "select", NULL};
    command_ok(ctx, "sub-add", add);

    double deadline = now_seconds() + 5.0;
    int64_t track_id = -1;
    while (!has_sub_track(ctx, sub, &track_id)) {
        if (now_seconds() >= deadline)
            fail("subtitle track did not appear in track-list");
        mpv_wait_event(ctx, 0.05);
    }
    if (track_id < 0)
        fail("subtitle track has no numeric id");
    printf("smoke: %s: track-list has subtitle track %lld\n", label,
           (long long)track_id);

    const char *seek[] = {"seek", "0", "absolute+exact", NULL};
    command_ok(ctx, "seek", seek);

    bool saw_text = false;
    double end_deadline = now_seconds() + 15.0;
    for (;;) {
        double left = end_deadline - now_seconds();
        if (left <= 0.0) {
            fprintf(stderr, "FAIL: %s timed out before EOF\n", label);
            exit(1);
        }
        mpv_event *event = mpv_wait_event(ctx, left < 0.02 ? left : 0.02);
        if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = event->data;
            if (ef->reason != MPV_END_FILE_REASON_EOF) {
                fprintf(stderr, "FAIL: %s ended with reason %d (error %d)\n",
                        label, (int)ef->reason, ef->error);
                exit(1);
            }
            break;
        }
        char *text = mpv_get_property_string(ctx, "sub-text");
        if (text) {
            if (strstr(text, expected_text))
                saw_text = true;
            mpv_free(text);
        }
    }
    if (!saw_text) {
        fprintf(stderr, "FAIL: %s never produced sub-text '%s'\n", label,
                expected_text);
        exit(1);
    }
    printf("smoke: %s -> EOF with sub-text '%s'\n", label, expected_text);
}

int main(int argc, char **argv)
{
    if (argc != 5) {
        fprintf(stderr,
                "usage: %s <wav> <srt> <ass> <http-url>\n", argv[0]);
        return 2;
    }
    const char *wav = argv[1];
    const char *srt = argv[2];
    const char *ass = argv[3];
    const char *url = argv[4];

    mpv_handle *ctx = mpv_create();
    if (!ctx)
        fail("mpv_create returned NULL");
    set_option_ok(ctx, "vo", "null");
    set_option_ok(ctx, "ao", "null");
    set_option_ok(ctx, "idle", "yes");
    set_option_ok(ctx, "config", "no");
    set_option_ok(ctx, "terminal", "no");
    if (mpv_initialize(ctx) < 0)
        fail("mpv_initialize failed");
    mpv_request_log_messages(ctx, "warn");

    check_decoders(ctx);
    play_simple(ctx, wav, "local wav");
    play_simple(ctx, url, "http wav");
    play_with_sub(ctx, wav, srt, "SMOKE SRT OK", "external srt");
    play_with_sub(ctx, wav, ass, "SMOKE ASS OK", "external ass");

    mpv_terminate_destroy(ctx);
    printf("smoke: all checks passed\n");
    return 0;
}
