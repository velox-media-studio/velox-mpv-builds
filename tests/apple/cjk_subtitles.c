/*
 * Chinese subtitle rendering test for the Apple slices.
 *
 * Draws subtitles over a black still image and checks that the glyphs are real
 * (two different characters do not look the same), that no fallback failed and
 * that the requested weight reaches the system font. Also prints how long each
 * subtitle takes to draw.
 *
 * usage: cjk_subtitles <black.png> <work dir> [output dir for PPM images]
 */
#include <mpv/client.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static bool fallback_failed = false;
static bool variable_pingfang = false;
static char selected_names[4096];
static const char *work_dir;
static const char *ppm_dir;
static int failures = 0;

static double now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1000000.0;
}

static void die(const char *what, int err)
{
    fprintf(stderr, "FAIL: %s: %s\n", what, err ? mpv_error_string(err) : "error");
    exit(1);
}

static void check(bool ok, const char *font, const char *what)
{
    printf("%s: [%s] %s\n", ok ? "ok" : "FAIL", font, what);
    if (!ok)
        failures++;
}

static void handle_log(const char *text)
{
    if (strstr(text, "fontselect") || strstr(text, "Glyph") ||
        strstr(text, "Error opening"))
        printf("  log: %s", text);
    if (strstr(text, "failed to find any fallback") ||
        (strstr(text, "Glyph") && strstr(text, "not found in font")))
        fallback_failed = true;
    const char *arrow = strstr(text, "fontselect: (");
    if (arrow && strstr(arrow, "PingFangUI.ttc"))
        variable_pingfang = true;
    if (arrow) {
        const char *name = strrchr(text, ' ');
        if (name)
            strncat(selected_names, name,
                    sizeof(selected_names) - strlen(selected_names) - 1);
    }
}

static void drain(mpv_handle *ctx)
{
    for (;;) {
        mpv_event *event = mpv_wait_event(ctx, 0.05);
        if (event->event_id == MPV_EVENT_NONE)
            return;
        if (event->event_id == MPV_EVENT_LOG_MESSAGE)
            handle_log(((mpv_event_log_message *)event->data)->text);
    }
}

static void command(mpv_handle *ctx, const char *what, const char **args)
{
    int err = mpv_command(ctx, args);
    if (err < 0)
        die(what, err);
}

typedef struct {
    int width, height;
    unsigned char *gray;
    long long ink;
} image;

static image shoot_once(mpv_handle *ctx)
{
    mpv_node result;
    const char *cmd[] = {"screenshot-raw", "subtitles", "rgba", NULL};
    int err = mpv_command_ret(ctx, cmd, &result);
    if (err < 0)
        die("screenshot-raw", err);

    image out = {0};
    int stride = 0;
    const unsigned char *data = NULL;
    mpv_node_list *list = result.u.list;
    for (int i = 0; i < list->num; i++) {
        if (!strcmp(list->keys[i], "w"))
            out.width = (int)list->values[i].u.int64;
        else if (!strcmp(list->keys[i], "h"))
            out.height = (int)list->values[i].u.int64;
        else if (!strcmp(list->keys[i], "stride"))
            stride = (int)list->values[i].u.int64;
        else if (!strcmp(list->keys[i], "data"))
            data = list->values[i].u.ba->data;
    }
    if (!data || out.width <= 0 || out.height <= 0)
        die("screenshot geometry", 0);
    out.gray = malloc((size_t)out.width * out.height);
    if (!out.gray)
        die("out of memory", 0);
    for (int y = 0; y < out.height; y++) {
        for (int x = 0; x < out.width; x++) {
            unsigned char v = data[(size_t)y * stride + (size_t)x * 4 + 1];
            out.gray[(size_t)y * out.width + x] = v;
            out.ink += v;
        }
    }
    mpv_free_node_contents(&result);
    return out;
}

/*
 * The track is read and drawn asynchronously: take screenshots until there is
 * text, and until it is not the previous text, for at most five seconds.
 */
static image shoot(mpv_handle *ctx, const char *name, const image *previous)
{
    double deadline = now_ms() + 5000;
    image out = shoot_once(ctx);
    while (now_ms() < deadline &&
           (!out.ink || (previous && previous->gray &&
                         !memcmp(previous->gray, out.gray,
                                 (size_t)out.width * out.height)))) {
        free(out.gray);
        mpv_event *event = mpv_wait_event(ctx, 0.005);
        if (event->event_id == MPV_EVENT_LOG_MESSAGE)
            handle_log(((mpv_event_log_message *)event->data)->text);
        out = shoot_once(ctx);
    }

    if (ppm_dir && name) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s.pgm", ppm_dir, name);
        FILE *f = fopen(path, "wb");
        if (f) {
            fprintf(f, "P5\n%d %d\n255\n", out.width, out.height);
            fwrite(out.gray, 1, (size_t)out.width * out.height, f);
            fclose(f);
        }
    }
    return out;
}

static bool differs(const image *a, const image *b)
{
    return a->width != b->width || a->height != b->height ||
           memcmp(a->gray, b->gray, (size_t)a->width * a->height) != 0;
}

static FILE *open_ass(char *path, size_t size, const char *font)
{
    static int count = 0;
    snprintf(path, size, "%s/case-%d.ass", work_dir, count++);
    FILE *f = fopen(path, "w");
    if (!f)
        die("cannot write subtitle file", 0);
    fprintf(f,
            "[Script Info]\nScriptType: v4.00+\nPlayResX: 1280\nPlayResY: 720\n\n"
            "[V4+ Styles]\n"
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, "
            "OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, "
            "ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, "
            "Alignment, MarginL, MarginR, MarginV, Encoding\n"
            "Style: Default,%s,96,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,"
            "0,0,0,0,100,100,0,0,1,0,0,5,10,10,10,1\n\n"
            "[Events]\n"
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, "
            "Effect, Text\n",
            font);
    return f;
}

static image render(mpv_handle *ctx, const char *font, int weight,
                    const char *text, const char *name)
{
    char path[1024];
    FILE *f = open_ass(path, sizeof(path), font);
    fprintf(f, "Dialogue: 0,0:00:00.00,0:10:00.00,Default,,0,0,0,,{\\b%d}%s\n",
            weight, text);
    fclose(f);
    const char *add[] = {"sub-add", path, "select", NULL};
    command(ctx, "sub-add", add);
    image out = shoot(ctx, name, NULL);
    drain(ctx);
    const char *rm[] = {"sub-remove", NULL};
    command(ctx, "sub-remove", rm);
    return out;
}

/* A plain SRT file uses the player's default font. */
static image render_srt(mpv_handle *ctx, const char *text, const char *name)
{
    char path[1024];
    snprintf(path, sizeof(path), "%s/case.srt", work_dir);
    FILE *f = fopen(path, "w");
    if (!f)
        die("cannot write subtitle file", 0);
    fprintf(f, "1\n00:00:00,000 --> 00:10:00,000\n%s\n", text);
    fclose(f);
    const char *add[] = {"sub-add", path, "select", NULL};
    command(ctx, "sub-add", add);
    image out = shoot(ctx, name, NULL);
    drain(ctx);
    const char *rm[] = {"sub-remove", NULL};
    command(ctx, "sub-remove", rm);
    return out;
}

/* Ten sentences in one track, so that the renderer and its caches are kept. */
static void timing(mpv_handle *ctx, const char *font)
{
    static const char *lines[10] = {
        "今天天气很好我们出去走走", "请把窗户关上外面起风了",
        "这条路一直通向山脚下面", "他昨天读完了那本厚厚的书",
        "火车还有十分钟就要进站", "厨房里传来一阵饭菜香味",
        "孩子们在操场上踢球玩耍", "明年春天这里会开满鲜花",
        "灯光渐渐熄灭演出开始了", "谢谢观看我们下次再见面",
    };
    char path[1024];
    FILE *f = open_ass(path, sizeof(path), font);
    for (int i = 0; i < 10; i++)
        fprintf(f, "Dialogue: 0,0:00:%02d.00,0:00:%02d.90,Default,,0,0,0,,%s\n",
                i + 1, i + 1, lines[i]);
    fclose(f);
    const char *add[] = {"sub-add", path, "select", NULL};
    command(ctx, "sub-add", add);
    printf("timing [%s] ms:", font);
    image previous = {0};
    for (int i = 0; i < 10; i++) {
        double delay = -(i + 1.4);
        int err = mpv_set_property(ctx, "sub-delay", MPV_FORMAT_DOUBLE, &delay);
        if (err < 0)
            die("sub-delay", err);
        double start = now_ms();
        image shot = shoot(ctx, NULL, &previous);
        printf(" %.0f%s", now_ms() - start, shot.ink ? "" : "(empty)");
        free(previous.gray);
        previous = shot;
    }
    free(previous.gray);
    printf("\n");
    drain(ctx);
    double zero = 0;
    mpv_set_property(ctx, "sub-delay", MPV_FORMAT_DOUBLE, &zero);
    const char *rm[] = {"sub-remove", NULL};
    command(ctx, "sub-remove", rm);
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: %s <black.png> <work dir> [image dir]\n", argv[0]);
        return 2;
    }
    work_dir = argv[2];
    ppm_dir = argc > 3 ? argv[3] : NULL;
    setvbuf(stdout, NULL, _IOLBF, 0);

    mpv_handle *ctx = mpv_create();
    if (!ctx)
        die("mpv_create", 0);
    mpv_set_option_string(ctx, "vo", "null");
    mpv_set_option_string(ctx, "ao", "null");
    mpv_set_option_string(ctx, "idle", "yes");
    mpv_set_option_string(ctx, "config", "no");
    mpv_set_option_string(ctx, "terminal", "no");
    mpv_set_option_string(ctx, "image-display-duration", "inf");
    if (mpv_initialize(ctx) < 0)
        die("mpv_initialize", 0);
    mpv_request_log_messages(ctx, "v");

    const char *load[] = {"loadfile", argv[1], NULL};
    command(ctx, "loadfile", load);
    double deadline = now_ms() + 20000;
    for (;;) {
        mpv_event *event = mpv_wait_event(ctx, 0.1);
        if (event->event_id == MPV_EVENT_FILE_LOADED)
            break;
        if (event->event_id == MPV_EVENT_END_FILE || now_ms() > deadline)
            die("image did not load", 0);
    }
    int configured = 0;
    while (!configured && now_ms() < deadline) {
        mpv_get_property(ctx, "vo-configured", MPV_FORMAT_FLAG, &configured);
        drain(ctx);
    }

    /* The first run is the one a viewer waits for. */
    timing(ctx, "PingFang SC");
    if (fallback_failed) {
        /* Each further attempt to open the font only takes more time. */
        check(false, "all", "no font fallback failed");
        if (ppm_dir) /* keep a picture of what the viewer gets */
            render(ctx, "PingFang SC", 400, "汉字测试字幕", "fallback-failed");
        printf("cjk subtitles: stopped after the first failure\n");
        return 1;
    }

    static const char *fonts[] = {
        "PingFang SC", "思源黑体 CN Regular", "Velox No Such Font",
    };
    static const char *tags[] = {"pingfang", "sourcehan", "missing"};
    for (int i = 0; i < 3; i++) {
        const char *font = fonts[i];
        char name[64];
        selected_names[0] = '\0';
        snprintf(name, sizeof(name), "%s-han", tags[i]);
        image han = render(ctx, font, 400, "汉", name);
        image zi = render(ctx, font, 400, "字", NULL);
        snprintf(name, sizeof(name), "%s-regular", tags[i]);
        image regular = render(ctx, font, 400, "汉字测试字幕", name);
        snprintf(name, sizeof(name), "%s-medium", tags[i]);
        image medium = render(ctx, font, 500, "汉字测试字幕", name);
        snprintf(name, sizeof(name), "%s-bold", tags[i]);
        image bold = render(ctx, font, 700, "汉字测试字幕", name);
        printf("ink [%s] regular=%lld medium=%lld bold=%lld\n", font,
               regular.ink, medium.ink, bold.ink);
        check(han.ink > 0 && zi.ink > 0, font, "text is drawn");
        check(differs(&han, &zi), font, "different characters look different");
        check(differs(&regular, &bold), font, "Regular and Bold differ");
        if (i == 0) {
            check(regular.ink < medium.ink && medium.ink < bold.ink, font,
                  "Regular, Medium and Bold get heavier");
            check(strstr(selected_names, "PingFangSC-Regular") &&
                      strstr(selected_names, "PingFangSC-Medium"),
                  font, "Regular and Medium are selected");
            /* Static PingFang files leave Bold to libass, which may embolden
             * Medium. The system's 'hvgl' file must give the Semibold. */
            if (variable_pingfang) {
                check(strstr(selected_names, "PingFangSC-Semibold") != NULL,
                      font, "Bold is the Semibold instance");
                /* Semibold has about 1.1 times the ink of Medium; an
                 * emboldened or wrongly mapped instance has far more. */
                check(bold.ink * 100 < medium.ink * 130, font,
                      "Bold is not much heavier than Medium");
            }
        }
        if (ppm_dir) {
            /* Proportional glyphs, to compare widths with the system's. */
            static const int weights[] = {400, 500, 700};
            static const char *labels[] = {"regular", "medium", "bold"};
            for (int w = 0; w < 3; w++) {
                snprintf(name, sizeof(name), "%s-mix-%s", tags[i], labels[w]);
                image mix = render(ctx, font, weights[w],
                                   "字幕 Weight 0123 gjy", name);
                free(mix.gray);
            }
        }
        free(han.gray);
        free(zi.gray);
        free(regular.gray);
        free(medium.gray);
        free(bold.gray);
        timing(ctx, font);
    }

    image srt_han = render_srt(ctx, "汉", NULL);
    image srt_zi = render_srt(ctx, "字", NULL);
    image srt = render_srt(ctx, "汉字测试字幕", "srt");
    check(srt_han.ink > 0 && srt_zi.ink > 0 && srt.ink > 0, "SRT", "text is drawn");
    check(differs(&srt_han, &srt_zi), "SRT", "different characters look different");
    free(srt_han.gray);
    free(srt_zi.gray);
    free(srt.gray);

    check(!fallback_failed, "all", "no font fallback failed");
    mpv_terminate_destroy(ctx);
    if (failures) {
        printf("cjk subtitles: %d failure(s)\n", failures);
        return 1;
    }
    printf("cjk subtitles: OK\n");
    return 0;
}
