/*
 * The asynchronous VideoToolbox decoding of ffmpeg-01, against the static
 * FFmpeg libraries of a macOS build. VideoToolbox is wrapped so that its
 * callbacks can be delayed or lost.
 *
 * - Seeking with frames in flight shows only pictures of the new position and
 *   runs into no time limit.
 * - A session that stopped answering does not shorten the time a later,
 *   working session gets to finish its frames, nor the session that replaces
 *   that one.
 * - Many seeks in a row, also with slow callbacks, hit no time limit.
 *
 * usage: vt_async H264_FILE [FILE...]   (1280x720 or larger, several keyframes)
 * The further files only get the seeks in a row.
 * Exits non-zero on any unexpected result.
 */
#include <VideoToolbox/VideoToolbox.h>
#include <dlfcn.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/hwcontext.h>
#include <libavutil/time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_FRAMES 1024

static atomic_int sessions, pending;
static atomic_int drop_session;  // the callbacks of this session are lost
static atomic_int delay_us;      // delay of every callback
static atomic_int delay_once_us; // delay of the next callback only
static atomic_int timeouts, gave_up;
static atomic_int invalidate;    // the next submission finds the session gone
static atomic_int most_pending;

// When each frame in flight was submitted, and the longest time to a callback
static pthread_mutex_t times_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { void *frame; int64_t at; } submitted[256];
static int64_t longest_frame_us;
static int failures;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    failures += !ok;
}

struct wrap {
    VTDecompressionOutputCallbackRecord record;
    int session;
};

static void note_submit(void *frame)
{
    pthread_mutex_lock(&times_lock);
    for (int i = 0; i < 256; i++) {
        if (!submitted[i].frame) {
            submitted[i].frame = frame;
            submitted[i].at = av_gettime_relative();
            break;
        }
    }
    pthread_mutex_unlock(&times_lock);
}

static void note_callback(void *frame)
{
    pthread_mutex_lock(&times_lock);
    for (int i = 0; i < 256; i++) {
        if (submitted[i].frame == frame) {
            const int64_t took = av_gettime_relative() - submitted[i].at;
            if (took > longest_frame_us)
                longest_frame_us = took;
            submitted[i].frame = NULL;
            break;
        }
    }
    pthread_mutex_unlock(&times_lock);
}

static void on_frame(void *opaque, void *frame, OSStatus status, VTDecodeInfoFlags flags,
                     CVImageBufferRef image, CMTime pts, CMTime duration)
{
    const struct wrap *w = opaque;
    if (w->session == atomic_load(&drop_session))
        return;
    int us = atomic_exchange(&delay_once_us, 0);
    if (!us)
        us = atomic_load(&delay_us);
    if (us)
        usleep(us);
    note_callback(frame);
    w->record.decompressionOutputCallback(w->record.decompressionOutputRefCon, frame,
                                          status, flags, image, pts, duration);
    atomic_fetch_sub(&pending, 1);
}

// These replace the framework's functions for the statically linked FFmpeg.
OSStatus VTDecompressionSessionCreate(CFAllocatorRef allocator,
                                      CMVideoFormatDescriptionRef format,
                                      CFDictionaryRef specification,
                                      CFDictionaryRef attributes,
                                      const VTDecompressionOutputCallbackRecord *record,
                                      VTDecompressionSessionRef *session)
{
    __typeof__(&VTDecompressionSessionCreate) real =
        (__typeof__(&VTDecompressionSessionCreate))
        dlsym(RTLD_NEXT, "VTDecompressionSessionCreate");
    struct wrap *w = malloc(sizeof(*w)); // lives as long as late callbacks may
    if (!w)
        abort();
    w->record = *record;
    w->session = atomic_fetch_add(&sessions, 1) + 1;
    VTDecompressionOutputCallbackRecord wrapped = { on_frame, w };
    return real(allocator, format, specification, attributes, &wrapped, session);
}

OSStatus VTDecompressionSessionDecodeFrame(VTDecompressionSessionRef session,
                                           CMSampleBufferRef sample,
                                           VTDecodeFrameFlags flags, void *frame,
                                           VTDecodeInfoFlags *info)
{
    __typeof__(&VTDecompressionSessionDecodeFrame) real =
        (__typeof__(&VTDecompressionSessionDecodeFrame))
        dlsym(RTLD_NEXT, "VTDecompressionSessionDecodeFrame");
    if (atomic_exchange(&invalidate, 0))
        return kVTInvalidSessionErr;
    const int now = atomic_fetch_add(&pending, 1) + 1;
    int most = atomic_load(&most_pending);
    while (now > most && !atomic_compare_exchange_weak(&most_pending, &most, now));
    note_submit(frame);
    OSStatus status = real(session, sample, flags, frame, info);
    if (status)
        atomic_fetch_sub(&pending, 1);
    return status;
}

static void on_log(void *avcl, int level, const char *format, va_list args)
{
    char line[512];
    (void) avcl;
    (void) level;
    vsnprintf(line, sizeof(line), format, args);
    if (strstr(line, "did not finish a frame in time"))
        atomic_fetch_add(&timeouts, 1);
    if (strstr(line, "not waiting any longer"))
        atomic_fetch_add(&gave_up, 1);
}

struct decoder {
    AVFormatContext *format;
    AVCodecContext *codec;
    AVPacket *packet;
    AVFrame *frame;
    int stream;
};

// Luma checksum of every picture, by timestamp, from one linear decode
static struct { int64_t pts; uint64_t sum; } reference[MAX_FRAMES];
static int num_reference;

static enum AVPixelFormat pick_format(AVCodecContext *codec, const enum AVPixelFormat *formats)
{
    (void) codec;
    for (; *formats != AV_PIX_FMT_NONE; formats++) {
        if (*formats == AV_PIX_FMT_VIDEOTOOLBOX)
            return *formats;
    }
    return AV_PIX_FMT_NONE;
}

static void open_decoder(struct decoder *d, const char *path, int threads)
{
    const AVCodec *codec = NULL;
    memset(d, 0, sizeof(*d));
    if (avformat_open_input(&d->format, path, NULL, NULL) < 0 ||
        avformat_find_stream_info(d->format, NULL) < 0)
        exit(2);
    d->stream = av_find_best_stream(d->format, AVMEDIA_TYPE_VIDEO, -1, -1, &codec, 0);
    if (d->stream < 0)
        exit(2);
    d->codec = avcodec_alloc_context3(codec);
    avcodec_parameters_to_context(d->codec, d->format->streams[d->stream]->codecpar);
    d->codec->thread_count = threads;
    d->codec->thread_type = FF_THREAD_FRAME;
    d->codec->get_format = pick_format;
    if (av_hwdevice_ctx_create(&d->codec->hw_device_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
                               NULL, NULL, 0) < 0 ||
        avcodec_open2(d->codec, codec, NULL) < 0)
        exit(2);
    d->packet = av_packet_alloc();
    d->frame = av_frame_alloc();
}

static void close_decoder(struct decoder *d)
{
    av_frame_free(&d->frame);
    av_packet_free(&d->packet);
    avcodec_free_context(&d->codec);
    avformat_close_input(&d->format);
}

static uint64_t luma_sum(const AVFrame *frame)
{
    CVPixelBufferRef image = (CVPixelBufferRef) frame->data[3];
    CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    const uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(image, 0);
    const size_t stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0);
    uint64_t sum = UINT64_C(14695981039346656037); // FNV-1a
    for (int y = 0; y < frame->height; y++) {
        for (int x = 0; x < frame->width; x++)
            sum = (sum ^ base[y * stride + x]) * UINT64_C(1099511628211);
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    return sum;
}

// Feeds one video packet. Returns 0 at the end of the file.
static int feed(struct decoder *d, int64_t *pts)
{
    while (av_read_frame(d->format, d->packet) >= 0) {
        if (d->packet->stream_index == d->stream) {
            if (pts)
                *pts = d->packet->pts;
            avcodec_send_packet(d->codec, d->packet);
            av_packet_unref(d->packet);
            return 1;
        }
        av_packet_unref(d->packet);
    }
    avcodec_send_packet(d->codec, NULL);
    return 0;
}

static void seek(struct decoder *d, int64_t pts)
{
    av_seek_frame(d->format, d->stream, pts, AVSEEK_FLAG_BACKWARD);
    avcodec_flush_buffers(d->codec);
}

static void make_reference(const char *path)
{
    struct decoder d;
    int more = 1;
    open_decoder(&d, path, 1);
    while (more) {
        more = feed(&d, NULL);
        while (avcodec_receive_frame(d.codec, d.frame) >= 0) {
            if (num_reference < MAX_FRAMES) {
                reference[num_reference].pts = d.frame->pts;
                reference[num_reference++].sum = luma_sum(d.frame);
            }
            av_frame_unref(d.frame);
        }
    }
    close_decoder(&d);
}

static void seek_with_frames_in_flight(const char *path, int threads)
{
    struct decoder d;
    int shown = 0, wrong = 0, in_flight = 0, not_drained = 0;
    char what[200];

    atomic_store(&timeouts, 0);
    atomic_store(&gave_up, 0);
    atomic_store(&delay_us, 20000);
    open_decoder(&d, path, threads);

    // Back and forth over the file
    static const int at[] = { 0, 70, 20, 85, 5, 50, 35 }; // percent
    for (int i = 0; i < (int) (sizeof(at) / sizeof(at[0])); i++) {
        if (i) {
            in_flight += atomic_load(&pending) > 0;
            seek(&d, reference[num_reference * at[i] / 100].pts);
            not_drained += atomic_load(&pending) > 0;
        }
        int64_t first_packet = AV_NOPTS_VALUE;
        for (int fed = 0, got = 0; fed < 60 && got < 6; fed++) {
            int64_t pts = AV_NOPTS_VALUE;
            if (!feed(&d, &pts))
                break;
            if (first_packet == AV_NOPTS_VALUE)
                first_packet = pts;
            while (avcodec_receive_frame(d.codec, d.frame) >= 0) {
                const uint64_t sum = luma_sum(d.frame);
                int r = 0;
                while (r < num_reference && reference[r].pts != d.frame->pts)
                    r++;
                // A picture from before the seek has a smaller timestamp
                wrong += d.frame->pts < first_packet || r == num_reference ||
                         reference[r].sum != sum;
                shown++;
                got++;
                av_frame_unref(d.frame);
            }
        }
    }

    snprintf(what, sizeof(what), "%d thread(s): %d pictures after seeking (%d seeks with "
             "frames in flight), %d wrong", threads, shown, in_flight, wrong);
    check(shown >= 30 && in_flight > 0 && !wrong, what);
    snprintf(what, sizeof(what), "%d thread(s): no time limit hit while seeking "
             "(%d frame, %d drain)", threads, atomic_load(&timeouts), atomic_load(&gave_up));
    check(!atomic_load(&timeouts) && !atomic_load(&gave_up), what);

    // With frame threads FFmpeg does not call the hwaccel's flush, so the old
    // frames finish on their own. Reported, not required.
    printf("     %d thread(s): %d seeks returned with frames still in flight\n",
           threads, not_drained);

    atomic_store(&delay_us, 0);
    close_decoder(&d);
}

static void timed(int64_t start, int64_t *longest)
{
    const int64_t took = av_gettime_relative() - start;
    if (took > *longest)
        *longest = took;
}

// Seeks in a row, each after a few packets and without waiting for pictures
static void seeks_in_a_row(const char *path, int number, int callback_delay_us)
{
    struct decoder d;
    int64_t longest_call = 0, start;
    int pictures = 0;
    char what[300];

    atomic_store(&timeouts, 0);
    atomic_store(&gave_up, 0);
    atomic_store(&pending, 0);
    atomic_store(&most_pending, 0);
    atomic_store(&delay_us, callback_delay_us);
    open_decoder(&d, path, 4);
    memset(submitted, 0, sizeof(submitted));
    longest_frame_us = 0;

    const AVStream *stream = d.format->streams[d.stream];
    const int64_t first = stream->start_time == AV_NOPTS_VALUE ? 0 : stream->start_time;
    const int64_t length = av_rescale_q(d.format->duration, AV_TIME_BASE_Q,
                                        stream->time_base);
    for (int i = 0; i < 30; i++) {
        for (int fed = 0; fed < 12; fed++) {
            start = av_gettime_relative();
            const int more = feed(&d, NULL);
            timed(start, &longest_call);
            if (!more)
                break;
            for (;;) {
                start = av_gettime_relative();
                const int ret = avcodec_receive_frame(d.codec, d.frame);
                timed(start, &longest_call);
                if (ret < 0)
                    break;
                pictures++;
                av_frame_unref(d.frame);
            }
        }
        start = av_gettime_relative();
        seek(&d, first + length * ((i * 37) % 90) / 100);
        timed(start, &longest_call);
    }
    start = av_gettime_relative();
    close_decoder(&d);
    timed(start, &longest_call);
    usleep(500000);

    snprintf(what, sizeof(what), "file %d, 30 seeks, callbacks +%d ms: no time limit "
             "(%d frame, %d drain); %d pictures, at most %d frames in flight, "
             "longest call %.3f s, longest frame %.3f s", number,
             callback_delay_us / 1000, atomic_load(&timeouts), atomic_load(&gave_up),
             pictures, atomic_load(&most_pending), longest_call / 1e6,
             longest_frame_us / 1e6);
    check(!atomic_load(&timeouts) && !atomic_load(&gave_up), what);
    atomic_store(&delay_us, 0);
}

// One thread, so that avcodec_flush_buffers() reaches the decoding session
static void working_session_after_a_stuck_one(const char *path)
{
    struct decoder d;
    char what[200];

    atomic_store(&timeouts, 0);
    atomic_store(&drop_session, atomic_load(&sessions) + 1);
    open_decoder(&d, path, 1);
    for (int i = 0; i < 60 && !atomic_load(&timeouts); i++) {
        feed(&d, NULL);
        while (avcodec_receive_frame(d.codec, d.frame) != AVERROR(EAGAIN))
            av_frame_unref(d.frame);
    }
    check(atomic_load(&timeouts) == 1, "a session that never answers hits the time limit once");

    // Decode again from the start until the replacement session shows pictures
    seek(&d, reference[0].pts);
    int good = 0;
    for (int i = 0; i < 40 && good < 10; i++) {
        feed(&d, NULL);
        int ret;
        while ((ret = avcodec_receive_frame(d.codec, d.frame)) != AVERROR(EAGAIN)) {
            if (ret == AVERROR_EOF)
                break;
            good += ret >= 0;
            av_frame_unref(d.frame);
        }
    }
    check(good >= 10, "the replacement session decodes");

    // Its next frame takes 1.2 s, longer than the retry limit of a drain and
    // shorter than the full one
    usleep(200000);
    atomic_store(&pending, 0);
    const int before = atomic_load(&gave_up);
    atomic_store(&delay_once_us, 1200000);
    feed(&d, NULL);
    const int in_flight = atomic_load(&pending);
    const int64_t start = av_gettime_relative();
    avcodec_flush_buffers(d.codec);
    const double took = (av_gettime_relative() - start) / 1e6;
    snprintf(what, sizeof(what), "the working session gets the full time to drain "
             "(%d in flight, waited %.2f s, gave up %d)", in_flight, took,
             atomic_load(&gave_up) - before);
    check(in_flight > 0 && took > 0.8 && atomic_load(&gave_up) == before, what);

    // The same for a session that has not shown a picture yet: VideoToolbox
    // reports the session as invalid, and the next packet starts a new one
    seek(&d, reference[0].pts);
    atomic_store(&invalidate, 1);
    feed(&d, NULL);
    seek(&d, reference[0].pts);
    usleep(200000);
    atomic_store(&pending, 0);
    const int sessions_before = atomic_load(&sessions);
    const int given_up = atomic_load(&gave_up);
    atomic_store(&delay_once_us, 1200000);
    feed(&d, NULL);
    const int new_in_flight = atomic_load(&pending);
    const int64_t new_start = av_gettime_relative();
    avcodec_flush_buffers(d.codec);
    const double new_took = (av_gettime_relative() - new_start) / 1e6;
    snprintf(what, sizeof(what), "a new session after that gets the full time too "
             "(%d new, %d in flight, waited %.2f s, gave up %d)",
             atomic_load(&sessions) - sessions_before, new_in_flight, new_took,
             atomic_load(&gave_up) - given_up);
    check(atomic_load(&sessions) > sessions_before && new_in_flight > 0 &&
          new_took > 0.8 && atomic_load(&gave_up) == given_up, what);

    usleep(500000);
    close_decoder(&d);
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: vt_async H264_FILE [FILE...]\n");
        return 2;
    }
    av_log_set_callback(on_log);
    make_reference(argv[1]);
    check(num_reference >= 60, "reference decode");
    if (!failures) {
        seek_with_frames_in_flight(argv[1], 1);
        seek_with_frames_in_flight(argv[1], 4); // mpv's default for hwdec
        working_session_after_a_stuck_one(argv[1]);
        for (int i = 1; i < argc; i++) {
            seeks_in_a_row(argv[i], i, 0);
            seeks_in_a_row(argv[i], i, 150000);
        }
    }
    printf("vt_async: %s\n", failures ? "FAILED" : "all checks passed");
    return failures != 0;
}
