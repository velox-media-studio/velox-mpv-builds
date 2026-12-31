/* Damaged and cut-off files against velox_frames, for AddressSanitizer and
 * UBSan builds (see fuzz.sh).
 *
 * usage: fuzz SECONDS_PER_FILE FILE...
 *
 * The case being run is printed when it crashes or takes longer than 30 s. */
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <libavutil/log.h>

#include "velox_frames.h"

struct input {
    uint8_t *data;
    int64_t size;
    uint32_t seed;
    int64_t reads;
};

static char current[1024];

static void report(int signal_number) {
    if (write(2, current, strlen(current)) < 0)
        _exit(2);
    _exit(signal_number == SIGALRM ? 3 : 4);
}

/* xorshift32: the same cases on every run. */
static uint32_t next(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return *state = x;
}

static int64_t read_input(void *opaque, int64_t offset, uint8_t *buffer, int64_t length) {
    struct input *in = opaque;
    if (offset < 0 || offset >= in->size || length <= 0)
        return 0;
    int64_t left = in->size - offset;
    int64_t count = length < left ? length : left;
    if (++in->reads % 7 == 0 && count > 1)
        count = 1 + next(&in->seed) % count; /* a short read */
    memcpy(buffer, in->data + offset, (size_t)count);
    return count;
}

static void damage(uint8_t *data, int64_t *size, uint32_t *seed) {
    int64_t length = *size;
    uint32_t kind = next(seed) % 8;
    if (kind == 0) { /* cut off */
        *size = next(seed) % (length + 1);
        return;
    }
    if (kind == 1) { /* noise from some point on */
        int64_t from = next(seed) % length;
        if (next(seed) % 4 == 0)
            from = next(seed) % 16;
        for (int64_t i = from; i < length; i++)
            data[i] = (uint8_t)next(seed);
        return;
    }
    int changes = 1 + next(seed) % (kind < 5 ? 8 : 200);
    for (int i = 0; i < changes; i++) {
        /* Headers and indexes sit at the two ends. */
        int64_t window = length < 16384 ? length : 16384;
        uint32_t place = next(seed) % 3;
        int64_t at = place == 0   ? next(seed) % window
                     : place == 1 ? length - 1 - next(seed) % window
                                  : next(seed) % length;
        if (next(seed) % 3 == 0 && at + 4 <= length) { /* a large or zero number */
            uint8_t value = next(seed) % 2 ? 0xff : 0;
            memset(data + at, value, 4);
        } else {
            data[at] ^= (uint8_t)(1 + next(seed) % 255);
        }
    }
}

static void run_case(struct input *in, int hardware, int64_t *opened, int64_t *pictures) {
    velox_frames_source source = {.opaque = in, .size = in->size, .read = read_input};
    if (next(&in->seed) % 16 == 0)
        source.size = -1;
    velox_frames_options options = {.longest_side = 320, .hardware = hardware};
    velox_frames *frames = NULL;
    if (velox_frames_open(&source, &options, &frames))
        return;
    ++*opened;
    int64_t duration = velox_frames_duration_ms(frames);
    int64_t keys[64];
    velox_frames_keyframes(frames, keys, 64);
    if (duration <= 0 || duration > 1000000000)
        duration = 60000;
    for (int i = 0; i < 4; i++) {
        velox_frames_picture picture;
        if (velox_frames_grab(frames, next(&in->seed) % (duration + 1000), i == 3, &picture))
            continue;
        ++*pictures;
        /* Every byte of the picture has to be there. */
        volatile unsigned sum = 0;
        for (int y = 0; y < picture.height; y++)
            for (int x = 0; x < picture.width * 4; x++)
                sum += picture.bgra[(size_t)y * picture.stride + x];
    }
    velox_frames_close(frames);
}

static double now(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return time.tv_sec + time.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: fuzz SECONDS_PER_FILE FILE...\n");
        return 2;
    }
    signal(SIGALRM, report);
    /* A damaged file can make FFmpeg log for every few bytes of it. */
    av_log_set_level(AV_LOG_QUIET);
    double seconds = atof(argv[1]);
    int64_t total = 0;
    for (int f = 2; f < argc; f++) {
        FILE *file = fopen(argv[f], "rb");
        if (!file) {
            perror(argv[f]);
            return 2;
        }
        fseek(file, 0, SEEK_END);
        long length = ftell(file);
        fseek(file, 0, SEEK_SET);
        uint8_t *original = malloc((size_t)length);
        if (length <= 0 || !original || fread(original, 1, (size_t)length, file) != (size_t)length)
            return 2;
        fclose(file);

        int64_t cases = 0, opened = 0, pictures = 0;
        double end = now() + seconds;
        for (uint32_t number = 1; number <= 12 || now() < end; number++) {
            struct input in = {.size = length, .seed = number * 2654435761u + (uint32_t)length};
            snprintf(current, sizeof(current), "\ncrashed or hung: %s case %u\n", argv[f], number);
            in.data = malloc((size_t)length);
            if (!in.data)
                return 2;
            memcpy(in.data, original, (size_t)length);
            damage(in.data, &in.size, &in.seed);
            /* An allocation of the exact size, so that overruns are seen. */
            uint8_t *fitted = malloc(in.size ? (size_t)in.size : 1);
            if (!fitted)
                return 2;
            memcpy(fitted, in.data, (size_t)in.size);
            free(in.data);
            in.data = fitted;
            alarm(30);
            run_case(&in, number % 2, &opened, &pictures);
            alarm(0);
            free(in.data);
            cases++;
        }
        free(original);
        total += cases;
        printf("%s: %lld cases, %lld opened, %lld pictures\n", argv[f], (long long)cases,
               (long long)opened, (long long)pictures);
        fflush(stdout);
    }
    printf("fuzz: %lld cases, no crash\n", (long long)total);
    return 0;
}
