/* Drives the exported velox_frames functions; run.py checks what it prints.
 *
 *   frames_test [options] grab FILE REQUEST...  (MS, x:MS = exact, sweep, inject:MS)
 *   frames_test [options] loop FILE COUNT
 *   frames_test [options] mpv FILE
 *   frames_test [options] cpu FILE COUNT
 *
 * options: --hw 0|1, --side N, --barcode FRACTION, --dump DIR
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach/mach.h>
#endif

#include "mpv/client.h"
#include "velox_frames.h"

struct input {
    int fd;
    int64_t size;
    long long bytes, requests, expects;
    /* Injection, counted from the start of the current call. */
    long long after; /* -1 = off */
    int fail;        /* 0: turn into cancelled, 1: fail the read */
    int cancel;
};

static int hardware = 1, side = 480;
static double barcode;
static const char *dump;

static int64_t read_input(void *opaque, int64_t offset, uint8_t *buffer, int64_t length) {
    struct input *in = opaque;
    in->requests++;
    if (in->after >= 0 && in->bytes >= in->after) {
        if (in->fail)
            return -1;
        in->cancel = 1;
    }
    ssize_t got = pread(in->fd, buffer, (size_t)length, offset);
    if (got > 0)
        in->bytes += got;
    return got;
}

static void expect_input(void *opaque, int64_t offset, int64_t length) {
    struct input *in = opaque;
    if (offset >= 0 && length > 0)
        in->expects++;
}

static int cancelled_input(void *opaque) {
    return ((struct input *)opaque)->cancel;
}

static void reset(struct input *in, long long after, int fail) {
    in->bytes = in->requests = in->expects = 0;
    in->after = after;
    in->fail = fail;
    in->cancel = 0;
}

static int open_input(struct input *in, const char *path) {
    struct stat info;
    memset(in, 0, sizeof(*in));
    in->fd = open(path, O_RDONLY);
    if (in->fd < 0 || fstat(in->fd, &info) != 0) {
        fprintf(stderr, "cannot open %s: %s\n", path, strerror(errno));
        return -1;
    }
    in->size = info.st_size;
    in->after = -1;
    return 0;
}

static int open_frames(struct input *in, velox_frames **frames) {
    velox_frames_source source = {in, in->size, read_input, expect_input, cancelled_input};
    velox_frames_options options = {side, hardware};
    return velox_frames_open(&source, &options, frames);
}

static long long cpu_us(void) {
    struct rusage u;
    getrusage(RUSAGE_SELF, &u);
    return (u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1000000LL + u.ru_utime.tv_usec +
           u.ru_stime.tv_usec;
}

static double footprint_mb(void) {
#ifdef __APPLE__
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
        return -1;
    return (double)info.phys_footprint / 1048576.0;
#elif defined(_WIN32)
    PROCESS_MEMORY_COUNTERS counters;
    if (!GetProcessMemoryInfo(GetCurrentProcess(), &counters, sizeof(counters)))
        return -1;
    return (double)counters.WorkingSetSize / 1048576.0;
#else
    /* Resident pages, the second number of /proc/self/statm. */
    long size = 0, resident = 0;
    FILE *file = fopen("/proc/self/statm", "r");
    if (!file)
        return -1;
    int read = fscanf(file, "%ld %ld", &size, &resident);
    fclose(file);
    return read == 2 ? (double)resident * (double)sysconf(_SC_PAGESIZE) / 1048576.0 : -1;
#endif
}

/* The frame number in the boxes along the top, or -1. */
static long read_barcode(const velox_frames_picture *p) {
    if (barcode <= 0)
        return -1;
    double box = barcode * p->width;
    long value = 0;
    for (int bit = 0; bit < 17; bit++) {
        int x = (int)((bit + 0.5) * box), y = (int)(box * 0.5);
        if (x >= p->width || y >= p->height)
            break;
        const uint8_t *pixel = p->bgra + (size_t)y * p->stride + x * 4;
        if (pixel[0] + pixel[1] + pixel[2] > 384)
            value |= 1L << bit;
    }
    return value;
}

static void save(const velox_frames_picture *p, int number) {
    char path[2048];
    snprintf(path, sizeof(path), "%s/%d.bgra", dump, number);
    FILE *file = fopen(path, "wb");
    if (!file)
        return;
    for (int y = 0; y < p->height; y++)
        fwrite(p->bgra + (size_t)y * p->stride, 4, (size_t)p->width, file);
    fclose(file);
}

static int grab_one(struct input *in, velox_frames *frames, long long ms, int exact) {
    static int number;
    velox_frames_picture p;
    reset(in, -1, 0);
    long long start = cpu_us();
    int code = velox_frames_grab(frames, ms, exact, &p);
    long long used = cpu_us() - start;
    int alpha = 1;
    if (code == 0)
        for (int y = 0; y < p.height; y++)
            for (int x = 0; x < p.width; x++)
                alpha &= p.bgra[(size_t)y * p.stride + x * 4 + 3] == 255;
    printf("grab %lld %d %d %lld %d %d %ld %lld %lld %lld %d %d %lld\n", ms, exact, code,
           code ? -1LL : (long long)p.time_ms, code ? 0 : p.width, code ? 0 : p.height,
           code ? -1 : read_barcode(&p), in->bytes, in->requests, used, alpha, number, in->expects);
    if (code == 0 && dump)
        save(&p, number);
    number++;
    return code;
}

/* Cancels or fails the reads part way, then grabs again on the same handle. */
static void inject(struct input *in, velox_frames *frames, long long ms) {
    static const long long points[] = {0, 1, 1000, 40000, 200000};
    velox_frames_picture p;
    for (int fail = 0; fail < 2; fail++) {
        for (size_t i = 0; i < sizeof(points) / sizeof(points[0]); i++) {
            /* Somewhere else first, so that nothing is left in the buffer. */
            reset(in, -1, 0);
            velox_frames_grab(frames, 0, 0, &p);
            reset(in, points[i], fail);
            int code = velox_frames_grab(frames, ms, 0, &p);
            int hit = in->cancel || (fail && in->requests && code != 0);
            reset(in, -1, 0);
            int next = velox_frames_grab(frames, ms, 0, &p);
            printf("inject %d %lld %d %d %d %lld %ld\n", fail, points[i], hit, code, next,
                   next ? -1LL : (long long)p.time_ms, next ? -1 : read_barcode(&p));
        }
    }
}

static int run_grab(const char *path, char **requests, int count) {
    struct input in;
    velox_frames *frames = NULL;
    if (open_input(&in, path))
        return 2;
    long long start = cpu_us();
    int code = open_frames(&in, &frames);
    size_t keys = velox_frames_keyframes(frames, NULL, 0);
    printf("open %d %lld %zu %lld %lld %lld\n", code, (long long)velox_frames_duration_ms(frames),
           keys, in.bytes, in.requests, cpu_us() - start);
    if (code)
        return 0;
    int64_t *table = malloc((keys + 1) * sizeof(*table));
    velox_frames_keyframes(frames, table, keys);
    printf("table");
    for (size_t i = 0; i < keys; i++)
        printf(" %lld", (long long)table[i]);
    printf("\n");
    for (int i = 0; i < count; i++) {
        if (strcmp(requests[i], "sweep") == 0) {
            for (size_t k = 0; k < keys; k++)
                grab_one(&in, frames, table[k], 0);
        } else if (strncmp(requests[i], "x:", 2) == 0) {
            grab_one(&in, frames, atoll(requests[i] + 2), 1);
        } else if (strncmp(requests[i], "inject:", 7) == 0) {
            inject(&in, frames, atoll(requests[i] + 7));
        } else {
            grab_one(&in, frames, atoll(requests[i]), 0);
        }
        fflush(stdout);
    }
    free(table);
    velox_frames_close(frames);

    /* Cancelled before and during open. */
    for (long long after = 0; after <= 40000; after += 40000) {
        reset(&in, after, 0);
        in.cancel = after == 0;
        frames = NULL;
        int cancelled = open_frames(&in, &frames);
        printf("open_cancel %lld %d %d %d\n", after, in.cancel, cancelled, frames != NULL);
        velox_frames_close(frames);
    }
    velox_frames_close(NULL);
    close(in.fd);
    return 0;
}

static int cycle(struct input *in, int round) {
    velox_frames *frames = NULL;
    velox_frames_picture p;
    reset(in, -1, 0);
    if (open_frames(in, &frames))
        return 1;
    long long duration = velox_frames_duration_ms(frames);
    long long ms = duration > 0 ? (long long)(round % 7) * duration / 7 : 0;
    int code = velox_frames_grab(frames, ms, round % 5 == 0, &p);
    velox_frames_close(frames);
    return code != 0;
}

static int run_loop(const char *path, int rounds) {
    struct input in;
    if (open_input(&in, path))
        return 2;
    int failed = 0;
    for (int i = 0; i < 20; i++)
        failed += cycle(&in, i);
    double before = footprint_mb();
    double peak = before;
    for (int i = 0; i < rounds; i++) {
        failed += cycle(&in, i);
        double now = footprint_mb();
        if (now > peak)
            peak = now;
    }
    printf("loop %d %d %.1f %.1f %.1f\n", rounds, failed, before, footprint_mb(), peak);
    close(in.fd);
    return 0;
}

/* mpv plays the same file with no output while pictures are taken. */
static int run_mpv(const char *path) {
    struct input in;
    velox_frames *frames = NULL;
    if (open_input(&in, path))
        return 2;
    mpv_handle *mpv = mpv_create();
    if (!mpv)
        return 2;
    mpv_set_option_string(mpv, "vo", "null");
    mpv_set_option_string(mpv, "ao", "null");
    mpv_set_option_string(mpv, "loop-file", "inf");
    mpv_set_option_string(mpv, "hwdec", "videotoolbox-copy");
    const char *load[] = {"loadfile", path, NULL};
    if (mpv_initialize(mpv) < 0 || mpv_command(mpv, load) < 0)
        return 2;
    int errors = 0, grabs = 0, failed = 0, playing = 0;
    double first = -1, last = -1;
    if (open_frames(&in, &frames))
        return 2;
    long long duration = velox_frames_duration_ms(frames);
    for (int i = 0; i < 60; i++) {
        for (;;) {
            mpv_event *event = mpv_wait_event(mpv, i ? 0 : 1);
            if (event->event_id == MPV_EVENT_NONE)
                break;
            if (event->event_id == MPV_EVENT_PLAYBACK_RESTART)
                playing = 1;
            if (event->event_id == MPV_EVENT_END_FILE &&
                ((mpv_event_end_file *)event->data)->reason == MPV_END_FILE_REASON_ERROR)
                errors++;
        }
        velox_frames_picture p;
        reset(&in, -1, 0);
        grabs++;
        failed += velox_frames_grab(frames, duration > 0 ? (i * 977) % duration : 0, 0, &p) != 0;
        double position = 0;
        if (playing && mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &position) >= 0) {
            if (first < 0)
                first = position;
            last = position;
        }
        usleep(50000);
    }
    int64_t decoded = 0;
    mpv_get_property(mpv, "estimated-frame-number", MPV_FORMAT_INT64, &decoded);
    printf("mpv %d %d %d %d %.2f %.2f %lld\n", grabs, failed, errors, playing, first, last,
           (long long)decoded);
    velox_frames_close(frames);
    mpv_terminate_destroy(mpv);
    close(in.fd);
    return 0;
}

/* The time the player gives the first picture of a file, and its duration. */
static int run_zero(const char *path) {
    mpv_handle *mpv = mpv_create();
    if (!mpv)
        return 2;
    mpv_set_option_string(mpv, "vo", "null");
    mpv_set_option_string(mpv, "ao", "null");
    mpv_set_option_string(mpv, "pause", "yes");
    const char *load[] = {"loadfile", path, NULL};
    if (mpv_initialize(mpv) < 0 || mpv_command(mpv, load) < 0)
        return 2;
    for (;;) {
        mpv_event *event = mpv_wait_event(mpv, 30);
        if (event->event_id == MPV_EVENT_PLAYBACK_RESTART)
            break;
        if (event->event_id == MPV_EVENT_NONE || event->event_id == MPV_EVENT_END_FILE)
            return 1;
    }
    double position = 0;
    if (mpv_get_property(mpv, "time-pos", MPV_FORMAT_DOUBLE, &position) < 0)
        return 1;
    double duration = 0;
    mpv_get_property(mpv, "duration", MPV_FORMAT_DOUBLE, &duration);
    printf("zero %.6f %.6f\n", position, duration);
    mpv_terminate_destroy(mpv);
    return 0;
}

static int run_cpu(const char *path, int count) {
    struct input in;
    velox_frames *frames = NULL;
    if (open_input(&in, path))
        return 2;
    double base = footprint_mb();
    if (open_frames(&in, &frames))
        return 2;
    long long duration = velox_frames_duration_ms(frames);
    velox_frames_picture p;
    velox_frames_grab(frames, 0, 0, &p);
    long long cpu = 0, bytes = 0, requests = 0;
    double peak = footprint_mb();
    int failed = 0;
    for (int i = 0; i < count; i++) {
        reset(&in, -1, 0);
        long long start = cpu_us();
        failed += velox_frames_grab(frames, duration > 0 ? (i * 7919LL) % duration : 0, 0, &p) != 0;
        cpu += cpu_us() - start;
        bytes += in.bytes;
        requests += in.requests;
        double now = footprint_mb();
        if (now > peak)
            peak = now;
    }
    printf("cpu %d %d %.2f %lld %.1f %.1f\n", count, failed, cpu / 1000.0 / count, bytes / count,
           (double)requests / count, peak - base);
    velox_frames_close(frames);
    close(in.fd);
    return 0;
}

int main(int argc, char **argv) {
    int i = 1;
    for (; i + 1 < argc && argv[i][0] == '-'; i += 2) {
        if (strcmp(argv[i], "--hw") == 0)
            hardware = atoi(argv[i + 1]);
        else if (strcmp(argv[i], "--side") == 0)
            side = atoi(argv[i + 1]);
        else if (strcmp(argv[i], "--barcode") == 0)
            barcode = atof(argv[i + 1]);
        else if (strcmp(argv[i], "--dump") == 0)
            dump = argv[i + 1];
    }
    if (velox_frames_version() != 1 || i + 1 >= argc) {
        fprintf(stderr, "usage: see frames_test.c\n");
        return 2;
    }
    const char *command = argv[i], *path = argv[i + 1];
    char **rest = argv + i + 2;
    int count = argc - i - 2;
    if (strcmp(command, "grab") == 0)
        return run_grab(path, rest, count);
    if (strcmp(command, "loop") == 0 && count == 1)
        return run_loop(path, atoi(rest[0]));
    if (strcmp(command, "zero") == 0)
        return run_zero(path);
    if (strcmp(command, "mpv") == 0)
        return run_mpv(path);
    if (strcmp(command, "cpu") == 0 && count == 1)
        return run_cpu(path, atoi(rest[0]));
    fprintf(stderr, "unknown command\n");
    return 2;
}
