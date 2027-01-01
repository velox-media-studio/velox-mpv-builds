/*
 * Play one sample with libmpv and report what happened. The picture goes into an
 * offscreen CAMetalLayer (no window) with the options the player uses; the
 * sound is written to a WAV file and measured. With FORMAT_VO=null nothing is
 * drawn and the decoded frame is checked instead.
 *
 * usage: probe <file> <audio-tracks> <check> <wav-scratch> [thumbnail.ppm]
 */
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#include <mpv/client.h>

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WIDTH 320
#define HEIGHT 180
#define SECONDS 6.0

static char gError[512];
static const char *gName;
static const char *gThumb;
static bool gHeadless;

static void report(const char *reason)
{
    printf("FAIL\t%s\t%s%s%s\n", gName, reason, gError[0] ? " | " : "", gError);
    exit(1);
}

static mpv_handle *create(const char *const (*options)[2], int count, CAMetalLayer *layer)
{
    mpv_handle *ctx = mpv_create();
    if (!ctx)
        report("mpv_create");
    for (int i = 0; i < count; i++) {
        if (mpv_set_option_string(ctx, options[i][0], options[i][1]) < 0)
            report(options[i][0]);
    }
    if (layer) {
        int64_t wid = (int64_t)(intptr_t)(__bridge void *)layer;
        if (mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &wid) < 0)
            report("wid");
    }
    if (mpv_initialize(ctx) < 0)
        report("mpv_initialize");
    mpv_request_log_messages(ctx, "error");
    return ctx;
}

/* Wait for one event id; errors logged on the way are kept for the report. */
static void wait_event(mpv_handle *ctx, mpv_event_id want, const char *what)
{
    double deadline = [NSDate timeIntervalSinceReferenceDate] + 20.0;
    while ([NSDate timeIntervalSinceReferenceDate] < deadline) {
        mpv_event *event = mpv_wait_event(ctx, 0.1);
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *m = event->data;
            size_t used = strlen(gError);
            /* gpu-next logs this on every start; the build has no ICC support. */
            if (!strstr(m->text, "LittleCMS") && used + 1 < sizeof(gError)) {
                snprintf(gError + used, sizeof(gError) - used, "%s: %s", m->prefix, m->text);
                for (char *p = gError; *p; p++) {
                    if (*p == '\n' || *p == '\t')
                        *p = ' ';
                }
            }
        }
        if (event->event_id == want)
            return;
        if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *end = event->data;
            static char reason[200];
            snprintf(reason, sizeof(reason), "%s: playback ended (%s)", what,
                     mpv_error_string(end->error));
            report(reason);
        }
    }
    static char reason[200];
    snprintf(reason, sizeof(reason), "%s: timed out", what);
    report(reason);
}

static double number(mpv_handle *ctx, const char *name)
{
    double value = -1.0;
    mpv_get_property(ctx, name, MPV_FORMAT_DOUBLE, &value);
    return value;
}

static void text(mpv_handle *ctx, const char *name, char *out, size_t size)
{
    char *value = mpv_get_property_string(ctx, name);
    snprintf(out, size, "%s", value ? value : "-");
    mpv_free(value);
}

/* Read back the picture and require that it is not flat. */
static void check_picture(mpv_handle *ctx, const char *when, bool rotated, bool save)
{
    const char *cmd[] = {"screenshot-raw", gHeadless ? "video" : "window", "rgba", NULL};
    mpv_node result = {0};
    static char reason[200];
    if (mpv_command_ret(ctx, cmd, &result) < 0 || result.format != MPV_FORMAT_NODE_MAP) {
        snprintf(reason, sizeof(reason), "%s: no screenshot", when);
        report(reason);
    }
    int64_t w = 0, h = 0, stride = 0;
    const uint8_t *data = NULL;
    for (int i = 0; i < result.u.list->num; i++) {
        const char *key = result.u.list->keys[i];
        mpv_node *node = &result.u.list->values[i];
        if (!strcmp(key, "w"))
            w = node->u.int64;
        else if (!strcmp(key, "h"))
            h = node->u.int64;
        else if (!strcmp(key, "stride"))
            stride = node->u.int64;
        else if (!strcmp(key, "data"))
            data = node->u.ba->data;
    }
    if (!data || w < 16 || h < 16)
        report("bad screenshot");
    double sum = 0, squares = 0;
    int64_t count = 0;
    for (int64_t y = 0; y < h; y += 2) {
        for (int64_t x = 0; x < w; x += 2) {
            const uint8_t *p = data + y * stride + x * 4;
            double luma = 0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2];
            sum += luma;
            squares += luma * luma;
            count++;
        }
    }
    double mean = sum / (double)count;
    double spread = sqrt(fmax(0, squares / (double)count - mean * mean));
    if (mean < 20 || spread < 20) {
        snprintf(reason, sizeof(reason), "%s: picture is black or flat (mean %.0f spread %.0f)",
                 when, mean, spread);
        report(reason);
    }
    if (rotated && !gHeadless) {
        /* A turned landscape clip is pillarboxed: black left edge. */
        const uint8_t *edge = data + (h / 2) * stride + 8 * 4;
        if (edge[0] > 16 || edge[1] > 16 || edge[2] > 16)
            report("picture is not rotated");
    }
    if (save && gThumb) {
        FILE *f = fopen(gThumb, "wb");
        if (f) {
            fprintf(f, "P6\n%lld %lld\n255\n", (long long)w, (long long)h);
            for (int64_t y = 0; y < h; y++)
                for (int64_t x = 0; x < w; x++)
                    fwrite(data + y * stride + x * 4, 1, 3, f);
            fclose(f);
        }
    }
    mpv_free_node_contents(&result);
}

static void check_video(const char *path, const char *check, char *info, size_t info_size)
{
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = MTLCreateSystemDefaultDevice();
    layer.frame = CGRectMake(0, 0, WIDTH, HEIGHT);
    layer.drawableSize = CGSizeMake(WIDTH, HEIGHT);
    const char *context = getenv("VELOX_GPU_CONTEXT");
    if (!context || !*context)
        context = "moltenvk";
    const char *const options[][2] = {
        {"config", "no"}, {"terminal", "no"}, {"idle", "yes"},
        {"vo", gHeadless ? "null" : "gpu-next"},
        {"gpu-api", strcmp(context, "metal") ? "vulkan" : "metal"},
        {"gpu-context", context}, {"hwdec", gHeadless ? "no" : "videotoolbox"},
        /* Without the GPU mpv would need a filter that is not in the build. */
        {"video-rotate", gHeadless ? "no" : "0"}, {"ao", "null"}, {"pause", "yes"},
        {"osd-level", "0"}, {"hr-seek", "yes"}, {"keep-open", "yes"},
    };
    mpv_handle *ctx = create(options, (int)(sizeof(options) / sizeof(options[0])),
                             gHeadless ? nil : layer);
    const char *load[] = {"loadfile", path, NULL};
    if (mpv_command(ctx, load) < 0)
        report("loadfile");
    wait_event(ctx, MPV_EVENT_PLAYBACK_RESTART, "open");
    if (!gHeadless) {
        char *used = mpv_get_property_string(ctx, "current-gpu-context");
        if (!used || strcmp(used, context))
            report("not drawn by the requested gpu-context");
        mpv_free(used);
    }
    double duration = number(ctx, "duration");
    static char reason[200];
    if (fabs(duration - SECONDS) > 0.5) {
        snprintf(reason, sizeof(reason), "duration %.2f", duration);
        report(reason);
    }
    bool rotated = !strcmp(check, "rotated");
    check_picture(ctx, "first frame", rotated, false);
    if (!strcmp(check, "chapters") && number(ctx, "chapter-list/count") != 3)
        report("chapter count");

    const char *seek[] = {"seek", "3", "absolute+exact", NULL};
    if (mpv_command(ctx, seek) < 0)
        report("seek command");
    wait_event(ctx, MPV_EVENT_PLAYBACK_RESTART, "seek");
    double position = number(ctx, "time-pos");
    if (fabs(position - 3.0) > 0.5) {
        snprintf(reason, sizeof(reason), "seek landed at %.2f", position);
        report(reason);
    }
    check_picture(ctx, "after seek", rotated, true);
    mpv_set_property_string(ctx, "pause", "no");
    double deadline = [NSDate timeIntervalSinceReferenceDate] + 10.0;
    while (number(ctx, "time-pos") < position + 0.5) {
        if ([NSDate timeIntervalSinceReferenceDate] > deadline)
            report("does not play after seek");
        mpv_wait_event(ctx, 0.05);
    }
    char codec[64], pixels[64], hwdec[64];
    text(ctx, "current-tracks/video/codec", codec, sizeof(codec));
    text(ctx, "video-params/pixelformat", pixels, sizeof(pixels));
    text(ctx, "hwdec-current", hwdec, sizeof(hwdec));
    snprintf(info, info_size, "%s %s hw=%s", codec, pixels, hwdec);
    mpv_terminate_destroy(ctx);
}

static uint32_t le32(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

/* Decode one audio track to WAV and require its full length and a signal. */
static void check_audio(const char *path, int track, const char *wav, char *info, size_t info_size)
{
    char aid[16];
    snprintf(aid, sizeof(aid), "%d", track);
    const char *const options[][2] = {
        {"config", "no"}, {"terminal", "no"}, {"idle", "yes"}, {"vid", "no"},
        {"aid", aid}, {"ao", "pcm"}, {"ao-pcm-file", wav}, {"audio-format", "s16"},
    };
    mpv_handle *ctx = create(options, (int)(sizeof(options) / sizeof(options[0])), nil);
    const char *load[] = {"loadfile", path, NULL};
    if (mpv_command(ctx, load) < 0)
        report("loadfile");
    wait_event(ctx, MPV_EVENT_FILE_LOADED, "audio open");
    char codec[64];
    text(ctx, "current-tracks/audio/codec", codec, sizeof(codec));
    wait_event(ctx, MPV_EVENT_END_FILE, "audio end");
    mpv_terminate_destroy(ctx);

    NSData *file = [NSData dataWithContentsOfFile:@(wav)];
    const uint8_t *bytes = file.bytes;
    size_t length = file.length, offset = 12;
    uint32_t rate = 0, channels = 0;
    static char reason[200];
    while (offset + 8 <= length) {
        uint32_t size = le32(bytes + offset + 4);
        if (!memcmp(bytes + offset, "fmt ", 4)) {
            channels = bytes[offset + 10];
            rate = le32(bytes + offset + 12);
        } else if (!memcmp(bytes + offset, "data", 4)) {
            if (size > length - offset - 8 || size == 0)
                size = (uint32_t)(length - offset - 8);
            const int16_t *samples = (const int16_t *)(bytes + offset + 8);
            size_t count = size / 2;
            double squares = 0;
            for (size_t i = 0; i < count; i++)
                squares += (double)samples[i] * samples[i];
            double rms = count ? sqrt(squares / (double)count) : 0;
            double seconds = rate && channels ? (double)count / rate / channels : 0;
            if (fabs(seconds - SECONDS) > 0.6 || rms < 500) {
                snprintf(reason, sizeof(reason), "audio track %d: %.2fs rms %.0f",
                         track, seconds, rms);
                report(reason);
            }
            snprintf(info, info_size, "%s", codec);
            return;
        }
        offset += 8 + size + (size & 1);
    }
    snprintf(reason, sizeof(reason), "audio track %d: nothing decoded", track);
    report(reason);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 5) {
            fprintf(stderr, "usage: probe <file> <audio-tracks> <check> <wav> [thumb]\n");
            return 2;
        }
        const char *slash = strrchr(argv[1], '/');
        gName = slash ? slash + 1 : argv[1];
        gThumb = argc > 5 ? argv[5] : NULL;
        const char *vo = getenv("FORMAT_VO");
        gHeadless = vo && !strcmp(vo, "null");
        char video[220] = "", audio[64] = "";
        check_video(argv[1], argv[3], video, sizeof(video));
        for (int track = 1; track <= atoi(argv[2]); track++)
            check_audio(argv[1], track, argv[4], audio, sizeof(audio));
        /* An error in the log is a failure even when playback looked fine. */
        if (gError[0])
            report("errors in the log");
        printf("ok\t%s\t%s + %s\n", gName, video, audio);
    }
    return 0;
}
