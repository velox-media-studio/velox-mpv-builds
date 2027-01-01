/*
 * velox_frames: one small picture of a video at a given time, for the preview
 * shown while the seek bar is dragged.
 *
 * Threads: except for velox_frames_source.cancelled, every function and every
 * callback of one handle runs on the caller's thread, one call at a time.
 * Callbacks must not call back into the handle. Handles are independent.
 *
 * The library changes no global setting and keeps no thread after close.
 * It reads only through the source and never opens a file or URL.
 */
#ifndef VELOX_FRAMES_H
#define VELOX_FRAMES_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__)
#define VELOX_FRAMES_API __attribute__((visibility("default")))
#else
#define VELOX_FRAMES_API
#endif

#define VELOX_FRAMES_VERSION 1u

/* Results of velox_frames_open and velox_frames_grab. */
#define VELOX_FRAMES_OK 0
#define VELOX_FRAMES_CANCELLED (-1)   /* cancelled() returned non-zero */
#define VELOX_FRAMES_READ_FAILED (-2) /* read() failed */
#define VELOX_FRAMES_UNSUPPORTED (-3) /* this file cannot give pictures */
#define VELOX_FRAMES_NO_PICTURE (-4)  /* no picture at this time */
#define VELOX_FRAMES_FAILED (-5)      /* anything else */

typedef struct velox_frames velox_frames;

typedef struct {
    void *opaque;
    int64_t size; /* file size in bytes, -1 = unknown */
    /* Reads up to length bytes at offset into buffer. Returns the number read
     * (may be fewer than asked), 0 = end of file, negative = failure. */
    int64_t (*read)(void *opaque, int64_t offset, uint8_t *buffer, int64_t length);
    /* May be NULL. Announces a range that is about to be read, for example a
     * keyframe whose position and size the MP4 index knows. */
    void (*expect)(void *opaque, int64_t offset, int64_t length);
    /* May be NULL. Non-zero = stop as soon as possible. It may turn non-zero
     * on any thread and may return to zero later; the handle stays usable. */
    int (*cancelled)(void *opaque);
} velox_frames_source;

typedef struct {
    int32_t longest_side; /* longest side of the picture in pixels, 1..4096 */
    /* Non-zero = hardware decoding may be used. Apple platforms use
     * VideoToolbox; Android uses MediaCodec when a Java VM was registered via
     * av_jni_set_java_vm, and falls back to software otherwise. */
    int32_t hardware;
} velox_frames_options;

typedef struct {
    int64_t time_ms;        /* time of the frame, counted like the player does */
    int32_t width, height;  /* square pixels, upright, never upscaled */
    int32_t stride;         /* bytes per row */
    const uint8_t *bgra;    /* BGRA, alpha 255; valid until the next call or close */
} velox_frames_picture;

VELOX_FRAMES_API uint32_t velox_frames_version(void);

/* Copies *source and *options. On failure *out is NULL. opaque has to stay
 * usable until close. */
VELOX_FRAMES_API int velox_frames_open(const velox_frames_source *source,
                                       const velox_frames_options *options,
                                       velox_frames **out);

/* -1 = unknown. */
VELOX_FRAMES_API int64_t velox_frames_duration_ms(velox_frames *frames);

/* Writes up to capacity keyframe times in ascending order and returns how many
 * there are in total; 0 when the file has no usable index. ms may be NULL when
 * capacity is 0. grab(t, 0) gives the frame of time t for every t listed. */
VELOX_FRAMES_API size_t velox_frames_keyframes(velox_frames *frames, int64_t *ms,
                                               size_t capacity);

/* exact == 0: the keyframe at or before ms (the first one if ms is earlier).
 * exact != 0: the frame shown at ms, decoded forward from that keyframe.
 * One call reads a bounded amount and never scans the file up to ms. */
VELOX_FRAMES_API int velox_frames_grab(velox_frames *frames, int64_t ms, int exact,
                                       velox_frames_picture *out);

/* NULL is allowed. */
VELOX_FRAMES_API void velox_frames_close(velox_frames *frames);

#ifdef __cplusplus
}
#endif

#endif /* VELOX_FRAMES_H */
