/* Opening, indexing, seeking and decoding for velox_frames.h. */
#include "velox_frames.h"

#include <stdlib.h>
#include <string.h>

#include <libavcodec/avcodec.h>
#ifdef __ANDROID__
#include <libavcodec/jni.h>
#endif
#include <libavformat/avformat.h>
#include <libavutil/cpu.h>
#include <libavutil/hwcontext.h>
#include <libavutil/mathematics.h>
#include <libavutil/mem.h>

#include "picture.h"

#define IO_BUFFER (64 * 1024)
#define PROBE_BUF_SIZE (16 * 1024)
#define EXACT_CACHE_SLOTS 12
#define EXACT_CACHE_MAX_ENTRY_BYTES (2u << 20)
#define OPEN_BYTES (64LL << 20)
#define KEY_BYTES (32LL << 20)     /* one grab of a keyframe */
#define KEY_BYTES_MAX (160LL << 20) /* the same in a stream of a high bit rate */
#define MAX_SEEKS 100000           /* of the source, in one operation */
#define MAX_DRY_CALLS 4000000      /* of the callbacks while walking samples */
#define BYTE_PROBES 8              /* looks at times around a byte position */
#define EXACT_BYTES (256LL << 20) /* one exact grab */
#define KEY_PACKETS 4000
#define EXACT_PACKETS 6000
#define EXACT_SKIP_MARGIN_MS 150   /* fallback margin when packet duration is unknown */
#define VF_DEC_MAX_THREADS 8
#define EXACT_CONT_MAX_MS 6000     /* max forward delta to continue without re-seeking */
#define TIMED_SAMPLES 1000000 /* most MP4 samples walked for keyframe times */
#define SENTINEL (INT64_MAX / 4)

enum mode {
    MODE_TABLE, /* our own keyframe table from the index */
    MODE_SEEK,  /* the demuxer seeks by time, no table */
    MODE_BYTES, /* MPEG-TS and PS: estimate the byte position */
};

struct keyframe {
    int64_t ms;
    int64_t pts;   /* stream time base */
    int64_t index; /* timestamp of the index entry */
    int64_t pos;
    int size;
};

/* Bytes FFmpeg is shown in place of the file's own. */
struct patch {
    int64_t at;
    int length;
    uint8_t bytes[9];
};

struct exact_cache_entry {
    int valid;
    int64_t time_ms;
    int64_t next_ms;
    uint64_t seq;
    velox_frames_picture pic;
    uint8_t *bgra;
    size_t cap;
};

struct velox_frames {
    velox_frames_source source;
    int hardware;

    AVIOContext *io;
    AVFormatContext *format;
    AVStream *stream;
    AVCodecContext *decoder;
    AVPacket *packet, *key; /* key: the keyframe found by the last search */
    AVFrame *frame, *held;
    struct vf_converter converter;

    int64_t position; /* of the AVIO read callback */
    int64_t bytes, byte_limit;
    int stop;    /* why reading stopped, 0 while it goes on */
    int dry;     /* reads succeed without touching the source */
    int reopen;  /* the demuxer may be inconsistent after a failed read */
    int calls; /* AVIO callbacks that have to end some time */
    struct patch patches[2]; /* hide Matroska attachments */
    int patch_count;

    /* Short-lived read-ahead window used during open_file to coalesce small
     * container header probes (EBML / MP4 boxes) and initial AVIO reads. */
    uint8_t *probe_buf;
    int64_t probe_pos;
    int64_t probe_len;

    enum mode mode;
    int mov, matroska, avi, fragmented;
    struct keyframe *keys;
    size_t key_count;
    int64_t start;       /* stream time base: what the player calls zero */
    int64_t duration_ms; /* -1 = unknown */

    int using_hw;    /* active decoder is VideoToolbox or Android MediaCodec */
    int hw_failures; /* times a hardware decoder broke */
    int hw_useless;  /* hardware was asked for and software came out */

    /* Last picture and incremental GOP state for fast continuous scrubbing. */
    int cache_valid;
    int cache_exact;
    int64_t cache_key_pts;
    int64_t cache_time_ms;
    int64_t cache_next_ms;
    velox_frames_picture cache_pic;

    /* Small LRU cache of exact-scrubbed thumbnails for fast backward/oscillating scrubs. */
    struct exact_cache_entry exact_lru[EXACT_CACHE_SLOTS];
    uint64_t exact_lru_seq;

    int exact_live;
    int exact_has_held;
    int64_t exact_key_pts;
    int64_t exact_step;
    int64_t exact_next_ts;
    int exact_draining;
};

/* ---- Reading ---------------------------------------------------------- */

static int interrupted(void *opaque) {
    velox_frames *f = opaque;
    if (!f->stop && f->source.cancelled && f->source.cancelled(f->source.opaque))
        f->stop = VELOX_FRAMES_CANCELLED;
    return f->stop != 0;
}

static int io_read(void *opaque, uint8_t *buffer, int length) {
    velox_frames *f = opaque;
    if (length <= 0)
        return AVERROR(EINVAL);
    if (f->dry) {
        /* Ends where the file ends: a damaged table would otherwise be walked
         * for ever. */
        if (f->source.size >= 0 && f->position >= f->source.size)
            return AVERROR_EOF;
        if (++f->calls > MAX_DRY_CALLS) {
            f->stop = VELOX_FRAMES_NO_PICTURE;
            return AVERROR_EXIT;
        }
        f->position += length;
        return length;
    }
    if (interrupted(f))
        return AVERROR_EXIT;
    if (f->source.size >= 0) {
        if (f->position >= f->source.size)
            return AVERROR_EOF;
        if (length > f->source.size - f->position)
            length = (int)(f->source.size - f->position);
    }
    if (f->bytes >= f->byte_limit) {
        f->stop = VELOX_FRAMES_NO_PICTURE;
        return AVERROR_EXIT;
    }
    int64_t got = 0;
    if (f->probe_buf && f->probe_len > 0 && f->position >= f->probe_pos &&
        f->position < f->probe_pos + f->probe_len) {
        int64_t avail = f->probe_pos + f->probe_len - f->position;
        got = avail < length ? avail : length;
        memcpy(buffer, f->probe_buf + (f->position - f->probe_pos), (size_t)got);
    } else {
        got = f->source.read(f->source.opaque, f->position, buffer, length);
        if (interrupted(f))
            return AVERROR_EXIT;
        if (got == 0)
            return AVERROR_EOF;
        if (got < 0 || got > length) {
            f->stop = VELOX_FRAMES_READ_FAILED;
            return AVERROR(EIO);
        }
    }
    for (int i = 0; i < f->patch_count; i++) {
        const struct patch *p = &f->patches[i];
        for (int b = 0; b < p->length; b++) {
            int64_t at = p->at + b - f->position;
            if (at >= 0 && at < got)
                buffer[at] = p->bytes[b];
        }
    }
    f->position += got;
    f->bytes += got;
    return (int)got;
}

static int64_t io_seek(void *opaque, int64_t offset, int whence) {
    velox_frames *f = opaque;
    if (whence & AVSEEK_SIZE)
        return f->source.size >= 0 ? f->source.size : AVERROR(ENOSYS);
    switch (whence & ~AVSEEK_FORCE) {
    case SEEK_SET:
        break;
    case SEEK_CUR:
        offset += f->position;
        break;
    case SEEK_END:
        if (f->source.size < 0)
            return AVERROR(ENOSYS);
        offset += f->source.size;
        break;
    default:
        return AVERROR(EINVAL);
    }
    if (offset < 0)
        return AVERROR(EINVAL);
    /* A damaged index can make the demuxer walk on and on past the end of the
     * file without reading anything. */
    if (f->source.size >= 0 && offset > f->source.size)
        return AVERROR(EINVAL);
    if (++f->calls > (f->dry ? MAX_DRY_CALLS : MAX_SEEKS)) {
        f->stop = VELOX_FRAMES_NO_PICTURE;
        return AVERROR_EXIT;
    }
    f->position = offset;
    return offset;
}

/* Forgets the buffered bytes, which a dry run filled with nothing. */
static void io_drop_buffer(velox_frames *f) {
    f->io->buf_ptr = f->io->buf_end = f->io->buffer;
    f->io->pos = f->position;
    f->io->eof_reached = 0;
    f->io->error = 0;
}

static void probe_drop(velox_frames *f) {
    av_freep(&f->probe_buf);
    f->probe_pos = 0;
    f->probe_len = 0;
}

static void begin(velox_frames *f, int64_t byte_limit) {
    f->stop = 0;
    f->bytes = 0;
    f->calls = 0;
    f->byte_limit = byte_limit;
    if (f->io) {
        f->io->error = 0;
        f->io->eof_reached = 0;
    }
}

/* The reason reading stopped wins over what FFmpeg made of it. */
static int failure(const velox_frames *f, int otherwise) {
    return f->stop ? f->stop : otherwise;
}

/* Reads from the source until length is there or the file ends; the callback
 * may return less than asked. -1 when reading stopped. Uses a small read-ahead
 * window during open to coalesce repeated 12-16 byte container header probes. */
static int64_t read_full(velox_frames *f, int64_t offset, uint8_t *buffer, int64_t length) {
    if (interrupted(f))
        return -1;
    if (f->probe_buf && length > 0 && length <= PROBE_BUF_SIZE) {
        if (offset >= f->probe_pos && offset + length <= f->probe_pos + f->probe_len) {
            memcpy(buffer, f->probe_buf + (offset - f->probe_pos), (size_t)length);
            return length;
        }
        int64_t want = PROBE_BUF_SIZE;
        if (f->source.size >= 0) {
            if (offset >= f->source.size)
                return 0;
            if (want > f->source.size - offset)
                want = f->source.size - offset;
        }
        if (want < length)
            want = length;
        int64_t total = 0;
        while (total < length) {
            if (interrupted(f))
                return -1;
            int64_t got = f->source.read(f->source.opaque, offset + total,
                                         f->probe_buf + total, want - total);
            if (interrupted(f))
                return -1;
            if (got < 0 || got > want - total) {
                f->stop = VELOX_FRAMES_READ_FAILED;
                return -1;
            }
            if (!got)
                break;
            total += got;
        }
        f->probe_pos = offset;
        f->probe_len = total;
        int64_t take = total < length ? total : length;
        if (take > 0)
            memcpy(buffer, f->probe_buf, (size_t)take);
        return take;
    }
    int64_t total = 0;
    while (total < length) {
        if (interrupted(f))
            return -1;
        int64_t got =
            f->source.read(f->source.opaque, offset + total, buffer + total, length - total);
        if (got < 0 || got > length - total) {
            f->stop = VELOX_FRAMES_READ_FAILED;
            return -1;
        }
        if (!got)
            break;
        total += got;
    }
    return total;
}

/* ---- Matroska attachments --------------------------------------------- */

/* FFmpeg reads attached files, often tens of megabytes of fonts, into memory
 * while opening. Nothing here needs them, so the demuxer is shown a filler
 * element of the same length instead. */

#define EBML_HEADER 0x1A45DFA3u
#define MKV_SEGMENT 0x18538067u
#define MKV_SEEKHEAD 0x114D9B74u
#define MKV_SEEK 0x4DBBu
#define MKV_SEEK_ID 0x53ABu
#define MKV_SEEK_POSITION 0x53ACu
#define MKV_CLUSTER 0x1F43B675u
#define MKV_ATTACHMENTS 0x1941A469u

struct element {
    uint32_t id;
    int header; /* bytes of the ID and the size */
    int64_t size; /* -1 = unknown */
};

static int parse_element(const uint8_t *data, int64_t available, struct element *e) {
    int id_length = 1;
    while (id_length <= 4 && available > 0 && !(data[0] & (0x80 >> (id_length - 1))))
        id_length++;
    if (id_length > 4 || id_length >= available)
        return 0;
    e->id = 0;
    for (int i = 0; i < id_length; i++)
        e->id = (e->id << 8) | data[i];
    uint8_t first = data[id_length];
    int size_length = 1;
    while (size_length <= 8 && !(first & (0x80 >> (size_length - 1))))
        size_length++;
    if (size_length > 8 || id_length + size_length > available)
        return 0;
    uint64_t size = first & (0xff >> size_length);
    int unknown = size == (uint64_t)(0xff >> size_length);
    for (int i = 1; i < size_length; i++) {
        size = (size << 8) | data[id_length + i];
        unknown = unknown && data[id_length + i] == 0xff;
    }
    e->header = id_length + size_length;
    e->size = unknown || size > INT64_MAX / 4 ? -1 : (int64_t)size;
    return 1;
}

static int element_at(velox_frames *f, int64_t at, struct element *e) {
    uint8_t head[12];
    int64_t got = read_full(f, at, head, sizeof(head));
    return got > 0 && parse_element(head, got, e);
}

static void hide_attachments(velox_frames *f, int64_t at) {
    struct element e;
    if (f->patch_count >= 2 || (f->patch_count && f->patches[0].at == at) ||
        !element_at(f, at, &e) || e.id != MKV_ATTACHMENTS || e.size < 0)
        return;
    struct patch *p = &f->patches[f->patch_count++];
    p->at = at;
    /* A Void element: its ID, then a size that covers the rest. */
    p->length = e.header < 9 ? e.header : 9;
    int width = p->length - 1;
    uint64_t size = (uint64_t)(e.size + e.header - p->length);
    size |= 1ULL << (7 * width);
    p->bytes[0] = 0xEC;
    for (int i = width; i > 0; i--, size >>= 8)
        p->bytes[i] = (uint8_t)size;
}

/* The positions a SeekHead names, relative to the segment's data. */
static void read_seek_head(velox_frames *f, int64_t segment, int64_t at, int64_t size,
                           int64_t *next_head) {
    uint8_t data[2048];
    if (size < 0 || size > (int64_t)sizeof(data))
        size = sizeof(data);
    int64_t got = read_full(f, at, data, size);
    struct element seek, field;
    for (int64_t i = 0; i < got && parse_element(data + i, got - i, &seek) && seek.size >= 0 &&
                        seek.size <= got - i - seek.header;
         i += seek.header + seek.size) {
        if (seek.id != MKV_SEEK)
            continue;
        const uint8_t *body = data + i + seek.header;
        uint64_t id = 0, position = UINT64_MAX;
        for (int64_t j = 0; j < seek.size && parse_element(body + j, seek.size - j, &field) &&
                            field.size >= 0 && field.size <= seek.size - j - field.header;
             j += field.header + field.size) {
            uint64_t value = 0;
            for (int64_t b = 0; b < field.size && b < 8; b++)
                value = (value << 8) | body[j + field.header + b];
            if (field.id == MKV_SEEK_ID)
                id = value;
            else if (field.id == MKV_SEEK_POSITION)
                position = value;
        }
        if (position > INT64_MAX / 4)
            continue;
        if (id == MKV_ATTACHMENTS)
            hide_attachments(f, segment + (int64_t)position);
        else if (id == MKV_SEEKHEAD && next_head)
            *next_head = segment + (int64_t)position;
    }
}

/* Looks over the elements before the first cluster. */
static void find_attachments(velox_frames *f) {
    f->patch_count = 0;
    struct element e;
    if (!element_at(f, 0, &e) || e.id != EBML_HEADER || e.size < 0 || e.size > 4096)
        return;
    int64_t at = e.header + e.size;
    if (!element_at(f, at, &e) || e.id != MKV_SEGMENT)
        return;
    int64_t segment = at + e.header;
    int64_t next_head = -1;
    at = segment;
    for (int children = 0; children < 64 && element_at(f, at, &e); children++) {
        if (e.id == MKV_CLUSTER)
            break;
        if (e.id == MKV_ATTACHMENTS)
            hide_attachments(f, at);
        else if (e.id == MKV_SEEKHEAD)
            read_seek_head(f, segment, at + e.header, e.size, &next_head);
        if (e.size < 0 || e.size > INT64_MAX / 4 - at)
            break;
        at += e.header + e.size;
    }
    if (next_head >= 0 && element_at(f, next_head, &e) && e.id == MKV_SEEKHEAD)
        read_seek_head(f, segment, next_head + e.header, e.size, NULL);
}

/* ---- Demuxer ---------------------------------------------------------- */

static int refuse_open(AVFormatContext *format, AVIOContext **io, const char *url, int flags,
                       AVDictionary **options) {
    (void)format;
    (void)io;
    (void)url;
    (void)flags;
    (void)options;
    return AVERROR(EPERM);
}

static void invalidate_cache(velox_frames *f) {
    f->cache_valid = 0;
    f->exact_live = 0;
    f->exact_has_held = 0;
    f->exact_draining = 0;
    if (f->held)
        av_frame_unref(f->held);
}

static void close_demuxer(velox_frames *f) {
    invalidate_cache(f);
    avformat_close_input(&f->format);
    if (f->io) {
        av_freep(&f->io->buffer);
        avio_context_free(&f->io);
    }
    f->stream = NULL;
}

static int open_demuxer(velox_frames *f) {
    close_demuxer(f);
    f->position = 0;
    find_attachments(f);
    if (f->stop)
        return f->stop;
    uint8_t *buffer = av_malloc(IO_BUFFER);
    if (!buffer)
        return VELOX_FRAMES_FAILED;
    f->io = avio_alloc_context(buffer, IO_BUFFER, 0, f, io_read, NULL, io_seek);
    if (!f->io) {
        av_free(buffer);
        return VELOX_FRAMES_FAILED;
    }
    f->format = avformat_alloc_context();
    if (!f->format)
        return VELOX_FRAMES_FAILED;
    f->format->pb = f->io;
    f->format->flags |= AVFMT_FLAG_CUSTOM_IO;
    f->format->io_open = refuse_open;
    f->format->interrupt_callback = (AVIOInterruptCB){interrupted, f};
    f->format->probesize = 4 << 20;
    f->format->max_analyze_duration = AV_TIME_BASE;

    AVDictionary *options = NULL;
    av_dict_set(&options, "use_mfra_for", "pts", 0); /* fragmented MP4 */
    int result = avformat_open_input(&f->format, "", NULL, &options);
    av_dict_free(&options);
    if (result < 0)
        return failure(f, VELOX_FRAMES_UNSUPPORTED); /* frees the context */
    f->mov = strstr(f->format->iformat->name, "mov") != NULL;
    f->matroska = strstr(f->format->iformat->name, "matroska") != NULL;
    f->avi = strcmp(f->format->iformat->name, "avi") == 0;
    return f->stop;
}

/* The largest real video stream; everything else is discarded. */
static AVStream *video_stream(AVFormatContext *format) {
    AVStream *best = NULL;
    int64_t best_score = -1;
    for (unsigned i = 0; i < format->nb_streams; i++) {
        AVStream *s = format->streams[i];
        const AVCodecParameters *par = s->codecpar;
        if (par->codec_type != AVMEDIA_TYPE_VIDEO ||
            (s->disposition & (AV_DISPOSITION_ATTACHED_PIC | AV_DISPOSITION_TIMED_THUMBNAILS |
                               AV_DISPOSITION_STILL_IMAGE)))
            continue;
        int64_t score = (int64_t)par->width * par->height * 2 +
                        !!(s->disposition & AV_DISPOSITION_DEFAULT);
        if (score > best_score) {
            best = s;
            best_score = score;
        }
    }
    return best;
}

static void select_streams(velox_frames *f, enum AVDiscard video, enum AVDiscard audio) {
    for (unsigned i = 0; i < f->format->nb_streams; i++) {
        AVStream *s = f->format->streams[i];
        if (s == f->stream)
            s->discard = video;
        else if (s->codecpar->codec_type == AVMEDIA_TYPE_AUDIO)
            s->discard = audio;
        else
            s->discard = AVDISCARD_ALL;
    }
}

/* The next packet of the video stream into f->packet. */
static int next_video(velox_frames *f, int *packets) {
    for (;;) {
        if (interrupted(f))
            return f->stop;
        int result = av_read_frame(f->format, f->packet);
        if (f->stop) {
            av_packet_unref(f->packet);
            return f->stop;
        }
        if (result < 0)
            return VELOX_FRAMES_NO_PICTURE;
        if (--*packets < 0) {
            av_packet_unref(f->packet);
            return VELOX_FRAMES_NO_PICTURE;
        }
        if (f->packet->stream_index == f->stream->index)
            return 0;
        av_packet_unref(f->packet);
    }
}

static int64_t packet_time(const AVPacket *packet) {
    return packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts;
}

static int64_t add(int64_t a, int64_t b) { /* saturating */
    if (b > 0 && a > INT64_MAX - b)
        return INT64_MAX;
    return b < 0 && a < INT64_MIN - b ? INT64_MIN : a + b;
}

static int64_t subtract(int64_t a, int64_t b) { /* saturating */
    if (b < 0 && a > INT64_MAX + b)
        return INT64_MAX;
    return b > 0 && a < INT64_MIN + b ? INT64_MIN : a - b;
}

/* Milliseconds from the start, or -1 for a packet without a time. */
static int64_t to_ms(const velox_frames *f, int64_t ts) {
    if (ts == AV_NOPTS_VALUE)
        return -1;
    int64_t ms = av_rescale_q_rnd(subtract(ts, f->start), f->stream->time_base,
                                  (AVRational){1, 1000},
                                  AV_ROUND_NEAR_INF | AV_ROUND_PASS_MINMAX);
    return ms < 0 ? 0 : ms;
}

/* Rounds up: rounding down would land before the keyframe of that time. */
static int64_t from_ms(const velox_frames *f, int64_t ms) {
    return add(f->start, av_rescale_q_rnd(ms, (AVRational){1, 1000}, f->stream->time_base,
                                          AV_ROUND_UP | AV_ROUND_PASS_MINMAX));
}

/* ---- Index ------------------------------------------------------------ */

/* Does the file end with the trailer of a fragment index ("mfra")? */
static int ends_with_fragment_index(velox_frames *f) {
    uint8_t tail[16];
    if (f->source.size < (int64_t)sizeof(tail))
        return 0;
    int64_t got = read_full(f, f->source.size - (int64_t)sizeof(tail), tail, sizeof(tail));
    return got == (int64_t)sizeof(tail) && memcmp(tail + 4, "mfro", 4) == 0;
}

/* Is there a movie fragment at the top level of this MP4? *indexed tells
 * whether the file also has an index to seek the fragments with. */
static int has_fragments(velox_frames *f, int *indexed) {
    int64_t offset = 0;
    int seen_movie = 0;
    *indexed = 0;
    for (int boxes = 0; boxes < 32 && !interrupted(f); boxes++) {
        uint8_t head[16];
        if (f->source.size >= 0 && offset + 8 > f->source.size)
            break;
        int64_t got = read_full(f, offset, head, sizeof(head));
        if (got < 8)
            break;
        uint64_t size = ((uint64_t)head[0] << 24) | (head[1] << 16) | (head[2] << 8) | head[3];
        if (size == 1 && got >= 16) {
            size = 0;
            for (int i = 8; i < 16; i++)
                size = (size << 8) | head[i];
        }
        if (memcmp(head + 4, "moof", 4) == 0) {
            *indexed = *indexed || ends_with_fragment_index(f);
            return 1;
        }
        if (memcmp(head + 4, "sidx", 4) == 0)
            *indexed = 1;
        else if (memcmp(head + 4, "moov", 4) == 0)
            seen_movie = 1;
        else if (memcmp(head + 4, "mdat", 4) == 0 && seen_movie)
            break;
        if (size < 8 || size > (uint64_t)(INT64_MAX - offset))
            break;
        offset += (int64_t)size;
    }
    return 0;
}

static int compare_keys(const void *a, const void *b) {
    const struct keyframe *x = a, *y = b;
    return x->pts < y->pts ? -1 : x->pts > y->pts;
}

/* Copies the keyframes of the demuxer's index. Their pts still is the index
 * timestamp. */
static int copy_index(velox_frames *f) {
    int entries = avformat_index_get_entries_count(f->stream);
    free(f->keys);
    f->keys = NULL;
    f->key_count = 0;
    if (entries <= 0)
        return 0;
    f->keys = malloc((size_t)entries * sizeof(*f->keys));
    if (!f->keys)
        return VELOX_FRAMES_FAILED;
    for (int i = 0; i < entries; i++) {
        const AVIndexEntry *e = avformat_index_get_entry(f->stream, i);
        if (!e || !(e->flags & AVINDEX_KEYFRAME) || e->timestamp == AV_NOPTS_VALUE ||
            e->timestamp >= SENTINEL)
            continue;
        f->keys[f->key_count++] = (struct keyframe){
            .pts = e->timestamp, .index = e->timestamp, .pos = e->pos, .size = e->size};
    }
    return 0;
}

/* MP4 keeps decode times in its index. Walking the samples without reading
 * their bytes gives the presentation time of each keyframe. (AVDISCARD_NONKEY
 * would be quicker, but the demuxer then loses count of the time offsets.) */
static void time_mov_keys(velox_frames *f) {
    int samples = avformat_index_get_entries_count(f->stream);
    if (!f->key_count || samples > TIMED_SAMPLES)
        return;
    const AVCodecDescriptor *desc = avcodec_descriptor_get(f->stream->codecpar->codec_id);
    int intra_only = desc && (desc->props & AV_CODEC_PROP_INTRA_ONLY);
    int flags = f->format->flags;
    f->format->flags |= AVFMT_FLAG_NOPARSE | AVFMT_FLAG_NOFILLIN;
    if (av_seek_frame(f->format, f->stream->index, f->keys[0].index,
                      AVSEEK_FLAG_BACKWARD) >= 0) {
        f->dry = 1;
        if (intra_only) {
            /* Intra-only codecs have no frame reordering, so any PTS-DTS delta
             * from an edit list is uniform across all keyframes. */
            int packets = 16;
            if (next_video(f, &packets) == 0) {
                if (f->packet->pts != AV_NOPTS_VALUE && f->packet->dts != AV_NOPTS_VALUE) {
                    int64_t delta = subtract(f->packet->pts, f->packet->dts);
                    for (size_t i = 0; i < f->key_count; i++)
                        f->keys[i].pts = add(f->keys[i].index, delta);
                }
                av_packet_unref(f->packet);
            }
        } else {
            size_t at = 0;
            int packets = samples + 16;
            while (at < f->key_count && next_video(f, &packets) == 0) {
                int64_t dts = f->packet->dts;
                while (at < f->key_count && f->keys[at].index < dts)
                    at++;
                if (at < f->key_count && f->keys[at].index == dts &&
                    f->packet->pts != AV_NOPTS_VALUE)
                    f->keys[at++].pts = f->packet->pts;
                av_packet_unref(f->packet);
            }
        }
        f->dry = 0;
        io_drop_buffer(f);
    }
    f->format->flags = flags;
}

/* Times count from the player's zero, which depends on how mpv reads the
 * container. MP4 is not probed there, so its timestamps are used as they are.
 * Matroska and AVI are below. Everything else is probed here as in mpv. */

/* AVI: the earliest first timestamp of picture and sound, as
 * avformat_find_stream_info would report it. */
static void find_start(velox_frames *f) {
    int64_t start = INT64_MAX; /* in AV_TIME_BASE */
    unsigned streams = f->format->nb_streams;
    uint8_t *seen = av_mallocz(streams ? streams : 1);
    if (!seen)
        return;
    unsigned waiting = 0;
    for (unsigned i = 0; i < streams; i++) {
        enum AVMediaType type = f->format->streams[i]->codecpar->codec_type;
        if ((type == AVMEDIA_TYPE_VIDEO && f->format->streams[i] == f->stream) ||
            type == AVMEDIA_TYPE_AUDIO)
            waiting++;
        else
            seen[i] = 1;
    }
    select_streams(f, AVDISCARD_DEFAULT, AVDISCARD_DEFAULT);
    for (int packets = 0; packets < 64 && waiting && !interrupted(f); packets++) {
        if (av_read_frame(f->format, f->packet) < 0)
            break;
        unsigned i = (unsigned)f->packet->stream_index;
        int64_t ts = packet_time(f->packet);
        if (i < streams && !seen[i] && ts != AV_NOPTS_VALUE &&
            !(f->packet->flags & AV_PKT_FLAG_DISCARD)) {
            AVStream *s = f->format->streams[i];
            int64_t us = av_rescale_q(ts, s->time_base, AV_TIME_BASE_Q);
            /* Sound before zero is encoder priming, which is not played. */
            if (us < 0 && s->codecpar->initial_padding > 0 &&
                s->codecpar->codec_type == AVMEDIA_TYPE_AUDIO)
                us = 0;
            if (us < start)
                start = us;
            seen[i] = 1;
            waiting--;
        }
        av_packet_unref(f->packet);
    }
    select_streams(f, AVDISCARD_DEFAULT, AVDISCARD_ALL);
    av_free(seen);
    if (start != INT64_MAX)
        f->start = av_rescale_q(start, AV_TIME_BASE_Q, f->stream->time_base);
}

/* Matroska: mpv reads it itself and calls the time of the first block zero,
 * whichever stream that block is in. FFmpeg takes the encoder delay off sound
 * timestamps, so it is added back to get the time stored in the file. */
static void find_first_block(velox_frames *f) {
    select_streams(f, AVDISCARD_DEFAULT, AVDISCARD_DEFAULT);
    for (int packets = 0, found = 0; packets < 64 && !found && !interrupted(f); packets++) {
        if (av_read_frame(f->format, f->packet) < 0)
            break;
        const AVStream *s = f->format->streams[f->packet->stream_index];
        int64_t ts = packet_time(f->packet);
        if (ts != AV_NOPTS_VALUE && !(s->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
            if (s->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && s->codecpar->sample_rate > 0)
                ts = add(ts, av_rescale_q(s->codecpar->initial_padding,
                                          (AVRational){1, s->codecpar->sample_rate},
                                          s->time_base));
            f->start = av_rescale_q(ts, s->time_base, f->stream->time_base);
            found = 1;
        }
        av_packet_unref(f->packet);
    }
    select_streams(f, AVDISCARD_DEFAULT, AVDISCARD_ALL);
}

static int64_t duration_of(const velox_frames *f) {
    if (f->format->duration != AV_NOPTS_VALUE && f->format->duration > 0)
        return f->format->duration / (AV_TIME_BASE / 1000);
    int64_t longest = -1;
    for (unsigned i = 0; i < f->format->nb_streams; i++) {
        const AVStream *s = f->format->streams[i];
        enum AVMediaType type = s->codecpar->codec_type;
        if ((type != AVMEDIA_TYPE_VIDEO && type != AVMEDIA_TYPE_AUDIO) ||
            (s->disposition & AV_DISPOSITION_ATTACHED_PIC) || s->duration == AV_NOPTS_VALUE ||
            s->duration <= 0)
            continue;
        int64_t ms = av_rescale_q(s->duration, s->time_base, (AVRational){1, 1000});
        if (ms > longest)
            longest = ms;
    }
    return longest;
}

static int incomplete_info(const AVStream *s) {
    const AVCodecParameters *par = s->codecpar;
    return par->codec_id == AV_CODEC_ID_NONE || par->width <= 0 || par->height <= 0;
}

/* A fragmented MP4 is usable when a seek can jump near its end. Such a file
 * may only state the length of its first fragment, so the end is read too. */
static int fragments_seekable(velox_frames *f) {
    if (av_seek_frame(f->format, f->stream->index, from_ms(f, SENTINEL / 1000000),
                      AVSEEK_FLAG_BACKWARD) < 0)
        return 0;
    int packets = KEY_PACKETS;
    if (next_video(f, &packets))
        return 0;
    if (f->duration_ms > 0 && to_ms(f, packet_time(f->packet)) < f->duration_ms / 2) {
        av_packet_unref(f->packet);
        return 0;
    }
    int64_t end = 0;
    do {
        int64_t ts = packet_time(f->packet);
        if (ts != AV_NOPTS_VALUE) {
            int64_t shown = to_ms(f, add(ts, f->packet->duration > 0 ? f->packet->duration : 0));
            end = shown > end ? shown : end;
        }
        av_packet_unref(f->packet);
    } while (!next_video(f, &packets));
    if (end > f->duration_ms)
        f->duration_ms = end;
    return 1;
}

/* Picks the video stream and the way to find keyframes, and builds the table. */
static int index_file(velox_frames *f) {
    int known = f->mov || f->matroska || f->avi;
    f->stream = known ? video_stream(f->format) : NULL;
    f->start = 0;

    if (f->matroska && f->stream) {
        /* Cues are read by the first seek. A marker after them keeps that
         * seek, and a seek past the last cue, from reading through the file.
         * This has to happen before any packet, which would add entries. */
        int64_t end = f->source.size >= 0 ? f->source.size : INT64_MAX / 2;
        if (av_add_index_entry(f->stream, end, SENTINEL, 0, 0, AVINDEX_KEYFRAME) < 0)
            return VELOX_FRAMES_FAILED;
        av_seek_frame(f->format, f->stream->index, 0, AVSEEK_FLAG_BACKWARD);
        if (f->stop)
            return f->stop;
    }
    /* Only what the file's own index holds: probing adds entries for the
     * packets it reads. */
    if (f->stream) {
        int result = copy_index(f);
        if (result)
            return result;
    }

    int probed = !f->stream || incomplete_info(f->stream);
    if (probed) {
        if (avformat_find_stream_info(f->format, NULL) < 0 || f->stop)
            return failure(f, VELOX_FRAMES_UNSUPPORTED);
        if (!f->stream)
            f->stream = video_stream(f->format);
    }
    if (!f->stream || incomplete_info(f->stream))
        return VELOX_FRAMES_UNSUPPORTED;
    if (f->format->start_time != AV_NOPTS_VALUE && probed && !f->mov && !f->matroska)
        f->start = av_rescale_q(f->format->start_time, AV_TIME_BASE_Q, f->stream->time_base);
    f->duration_ms = duration_of(f);
    select_streams(f, AVDISCARD_DEFAULT, AVDISCARD_ALL);

    const char *name = f->format->iformat->name;
    if (strcmp(name, "mpegts") == 0 || strcmp(name, "mpeg") == 0) {
        if (f->source.size <= 0 || f->duration_ms <= 0)
            return VELOX_FRAMES_UNSUPPORTED;
        f->mode = MODE_BYTES;
        f->key_count = 0;
        return 0;
    }

    int fragment_index = 0;
    if (f->mov)
        f->fragmented = has_fragments(f, &fragment_index);
    if (f->stop)
        return f->stop;
    if (f->matroska)
        find_first_block(f);
    else if (!probed && !f->mov)
        find_start(f);
    if (f->stop)
        return f->stop;

    if (f->fragmented) {
        f->mode = MODE_SEEK;
        f->key_count = 0;
        if (!fragment_index || !fragments_seekable(f))
            return failure(f, VELOX_FRAMES_UNSUPPORTED);
        return f->stop;
    }
    /* These seek by time through structures of their own. */
    if (strcmp(name, "mxf") == 0 || strcmp(name, "asf") == 0 || strcmp(name, "ogg") == 0 ||
        strcmp(name, "dv") == 0) {
        f->mode = MODE_SEEK;
        f->key_count = 0;
        return 0;
    }
    if (!f->key_count)
        return VELOX_FRAMES_UNSUPPORTED; /* only a linear search would work */
    f->mode = MODE_TABLE;
    if (f->mov)
        time_mov_keys(f);
    if (f->stop)
        return f->stop;

    qsort(f->keys, f->key_count, sizeof(*f->keys), compare_keys);
    size_t kept = 0;
    for (size_t i = 0; i < f->key_count; i++) {
        f->keys[i].ms = to_ms(f, f->keys[i].pts);
        if (kept && f->keys[kept - 1].ms == f->keys[i].ms)
            kept--; /* the later one wins */
        f->keys[kept++] = f->keys[i];
    }
    f->key_count = kept;
    return 0;
}

/* ---- Decoder ---------------------------------------------------------- */

#ifdef __APPLE__
static enum AVPixelFormat choose_format(AVCodecContext *decoder,
                                        const enum AVPixelFormat *formats) {
    for (const enum AVPixelFormat *p = formats; *p != AV_PIX_FMT_NONE; p++)
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX)
            return *p;
    /* The hardware refused this stream: take the software format. */
    return avcodec_default_get_format(decoder, formats);
}

static int hardware_capable(const AVCodec *codec) {
    for (int i = 0;; i++) {
        const AVCodecHWConfig *config = avcodec_get_hw_config(codec, i);
        if (!config)
            return 0;
        if (config->pix_fmt == AV_PIX_FMT_VIDEOTOOLBOX &&
            (config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX))
            return 1;
    }
}
#endif

#ifdef __ANDROID__
static const char *mediacodec_name(enum AVCodecID id) {
    switch (id) {
    case AV_CODEC_ID_H264: return "h264_mediacodec";
    case AV_CODEC_ID_HEVC: return "hevc_mediacodec";
    case AV_CODEC_ID_VP8: return "vp8_mediacodec";
    case AV_CODEC_ID_VP9: return "vp9_mediacodec";
    case AV_CODEC_ID_AV1: return "av1_mediacodec";
    case AV_CODEC_ID_MPEG2VIDEO: return "mpeg2_mediacodec";
    case AV_CODEC_ID_MPEG4: return "mpeg4_mediacodec";
    default: return NULL;
    }
}
#endif

static const AVCodec *find_decoder(enum AVCodecID id, int try_hw) {
#ifdef __APPLE__
    if (id == AV_CODEC_ID_AV1 && try_hw && vf_apple_av1_hw_supported()) {
        const AVCodec *native = avcodec_find_decoder_by_name("av1");
        if (native && hardware_capable(native))
            return native;
    }
#elif defined(__ANDROID__)
    if (try_hw && av_jni_get_java_vm(NULL)) {
        const char *name = mediacodec_name(id);
        if (name) {
            const AVCodec *mc = avcodec_find_decoder_by_name(name);
            if (mc)
                return mc;
        }
    }
#else
    (void)try_hw;
#endif
    if (id == AV_CODEC_ID_AV1) {
        const AVCodec *dav1d = avcodec_find_decoder_by_name("libdav1d");
        if (dav1d)
            return dav1d;
    }
    return avcodec_find_decoder(id);
}

static int prepare_decoder_mode(velox_frames *f, int try_hw) {
    invalidate_cache(f);
    avcodec_free_context(&f->decoder);
    f->using_hw = 0;
    const AVCodecParameters *par = f->stream->codecpar;
    const AVCodec *codec = find_decoder(par->codec_id, try_hw);
    if (!codec)
        return VELOX_FRAMES_UNSUPPORTED;
    AVCodecContext *d = avcodec_alloc_context3(codec);
    if (!d)
        return VELOX_FRAMES_FAILED;
    f->decoder = d;
    if (avcodec_parameters_to_context(d, par) < 0)
        return VELOX_FRAMES_FAILED;
    d->pkt_timebase = f->stream->time_base;
    d->max_pixels = 9000LL * 9000;
    /* Some H.264 keyframes are not IDR frames; show them anyway. */
    d->flags |= AV_CODEC_FLAG_OUTPUT_CORRUPT;
    d->flags2 |= AV_CODEC_FLAG2_SHOW_ALL;

    int hardware = 0;
#ifdef __APPLE__
    if (try_hw && hardware_capable(codec)) {
        AVBufferRef *device = NULL;
        if (av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) >= 0) {
            d->hw_device_ctx = device;
            d->get_format = choose_format;
            hardware = 1;
        }
    }
#elif defined(__ANDROID__)
    if (try_hw && strstr(codec->name, "_mediacodec") != NULL)
        hardware = 1;
#endif
    if (hardware) {
        d->thread_count = 1;
    } else {
        d->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;
        d->thread_count = 4;
        /* dav1d would otherwise hold frames back. */
        if (par->codec_id == AV_CODEC_ID_AV1)
            d->flags |= AV_CODEC_FLAG_LOW_DELAY;
    }
    if (avcodec_open2(d, codec, NULL) < 0)
        return VELOX_FRAMES_UNSUPPORTED;
    f->using_hw = hardware;
    return 0;
}

static int prepare_decoder(velox_frames *f) {
    const AVCodecParameters *par = f->stream->codecpar;
    int try_hw = f->hardware && !f->hw_useless && f->hw_failures < 2 && !vf_needs_luma_only(par);
    int result = prepare_decoder_mode(f, try_hw);
    if (result && try_hw) {
        /* Hardware rejected this stream at open time: fall back to software. */
        f->hw_failures = 2;
        result = prepare_decoder_mode(f, 0);
    }
    return result;
}

/* f->decoder is an open decoder afterwards, or NULL. */
static int open_decoder(velox_frames *f) {
    int result = prepare_decoder(f);
    if (result) {
        avcodec_free_context(&f->decoder);
        f->using_hw = 0;
    }
    return result;
}

/* A hardware session dies, for example, when an app returns from the
 * background: rebuild once, then stay in software. */
static int recover_hardware(velox_frames *f) {
    if (!f->using_hw)
        return 0;
    f->hw_failures++;
    return open_decoder(f) == 0;
}

static void note_output(velox_frames *f, const AVFrame *frame) {
#ifdef __APPLE__
    if (f->decoder->hw_device_ctx && !frame->hw_frames_ctx)
        f->hw_useless = 1;
#else
    (void)f;
    (void)frame;
#endif
}

/* Decodes f->key alone (plus the next packet for field pictures) into
 * f->frame. */
static int decode_key(velox_frames *f) {
    AVCodecContext *d = f->decoder;
    enum AVFieldOrder order = f->stream->codecpar->field_order;
    int fields = f->mode == MODE_BYTES && order != AV_FIELD_PROGRESSIVE;
    d->skip_frame = AVDISCARD_DEFAULT;
    d->skip_loop_filter = f->using_hw ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    avcodec_flush_buffers(d);
    if (avcodec_send_packet(d, f->key) < 0)
        return VELOX_FRAMES_NO_PICTURE;
    if (fields) {
        int packets = 64;
        if (next_video(f, &packets) == 0) {
            avcodec_send_packet(d, f->packet);
            av_packet_unref(f->packet);
        }
        if (f->stop)
            return f->stop;
    }
    avcodec_send_packet(d, NULL); /* drain: no waiting for reordered frames */

    int result = VELOX_FRAMES_NO_PICTURE;
    int64_t wanted = packet_time(f->key);
    while (avcodec_receive_frame(d, f->held) >= 0) {
        /* The keyframe's own frame, not a leading one of the next packet. */
        if (result || f->held->best_effort_timestamp == wanted) {
            av_frame_unref(f->frame);
            av_frame_move_ref(f->frame, f->held);
            result = 0;
            if (f->frame->best_effort_timestamp == wanted)
                break;
        } else {
            av_frame_unref(f->held);
        }
    }
    av_frame_unref(f->held);
    avcodec_flush_buffers(d);
    return result;
}

/* Decodes forward to the frame shown at ms into f->frame. When continuing is
 * set, resumes from the lookahead frame already in f->held within the same
 * GOP; when keep_live is set, preserves the decoder/demuxer state and next
 * frame in f->held for a subsequent forward scrub in the same GOP. */
static int decode_exact(velox_frames *f, int64_t ms, int continuing, int keep_live) {
    AVCodecContext *d = f->decoder;
    int packets = EXACT_PACKETS;
    int have = 0, draining = 0, errors = 0, have_packet = 0;
    int64_t step = 1, next = AV_NOPTS_VALUE;

    if (continuing) {
        av_frame_unref(f->frame);
        if (f->exact_has_held) {
            av_frame_move_ref(f->frame, f->held);
            f->exact_has_held = 0;
            have = 1;
        }
        step = f->exact_step;
        next = f->exact_next_ts;
        draining = f->exact_draining;
        f->exact_live = 0;
    } else {
        d->skip_frame = AVDISCARD_DEFAULT;
        d->skip_loop_filter = AVDISCARD_DEFAULT;
        avcodec_flush_buffers(d);
        av_frame_unref(f->frame);
        av_frame_unref(f->held);
        if (av_packet_ref(f->packet, f->key) < 0)
            return VELOX_FRAMES_FAILED;
        /* AVI has no presentation times, so count the frames from the keyframe;
         * elsewhere this fills in for a frame that lost its time. */
        step = f->key->duration > 0 ? f->key->duration : 1;
        next = packet_time(f->key);
        have_packet = 1;
    }

    for (;;) {
        if (have_packet) {
            if (!f->avi) {
                int64_t pts = packet_time(f->packet);
                int far_before = 0;
                if (pts != AV_NOPTS_VALUE) {
                    if (f->packet->duration > 0) {
                        /* Packet display interval ends strictly before ms (with 2 ms
                         * guard for timebase rounding): cannot be the target frame,
                         * and non-ref B-frames never affect later frames. */
                        int64_t end_ms = to_ms(f, add(pts, f->packet->duration));
                        far_before = end_ms >= 0 && end_ms + 2 < ms;
                    } else {
                        far_before = to_ms(f, pts) + EXACT_SKIP_MARGIN_MS < ms;
                    }
                }
                d->skip_frame = far_before ? AVDISCARD_NONREF : AVDISCARD_DEFAULT;
                d->skip_loop_filter =
                    (far_before && !f->using_hw) ? AVDISCARD_NONREF : AVDISCARD_DEFAULT;
            } else {
                d->skip_frame = AVDISCARD_DEFAULT;
                d->skip_loop_filter = AVDISCARD_DEFAULT;
            }
            int sent = avcodec_send_packet(d, f->packet);
            av_packet_unref(f->packet);
            have_packet = 0;
            if (sent < 0 && ++errors > 32)
                break;
        }
        while (avcodec_receive_frame(d, f->held) >= 0) {
            int64_t ts = f->held->best_effort_timestamp;
            if (f->avi || ts == AV_NOPTS_VALUE)
                ts = f->held->best_effort_timestamp = next;
            next = ts == AV_NOPTS_VALUE ? ts : ts + step;
            int64_t frame_ms = ts != AV_NOPTS_VALUE ? to_ms(f, ts) : -1;
            int later = frame_ms >= 0 && frame_ms > ms;
            if (later && have) {
                d->skip_frame = AVDISCARD_DEFAULT;
                d->skip_loop_filter = AVDISCARD_DEFAULT;
                if (keep_live) {
                    f->exact_live = 1;
                    f->exact_has_held = 1;
                    f->cache_next_ms = frame_ms;
                    f->exact_step = step;
                    f->exact_next_ts = next;
                    f->exact_draining = draining;
                    return 0;
                }
                goto done;
            }
            av_frame_unref(f->frame);
            av_frame_move_ref(f->frame, f->held);
            have = 1;
            if (later)
                goto done;
        }
        if (draining) {
            if (have && keep_live) {
                d->skip_frame = AVDISCARD_DEFAULT;
                d->skip_loop_filter = AVDISCARD_DEFAULT;
                av_frame_unref(f->held);
                avcodec_flush_buffers(d);
                f->exact_live = 1;
                f->exact_has_held = 0;
                f->cache_next_ms = INT64_MAX;
                f->exact_step = step;
                f->exact_next_ts = next;
                f->exact_draining = 1;
                return 0;
            }
            break;
        }
        int result = next_video(f, &packets);
        if (result) {
            if (f->stop) {
                d->skip_frame = AVDISCARD_DEFAULT;
                d->skip_loop_filter = AVDISCARD_DEFAULT;
                av_frame_unref(f->held);
                avcodec_flush_buffers(d);
                return f->stop;
            }
            if (packets < 0) {
                d->skip_frame = AVDISCARD_DEFAULT;
                d->skip_loop_filter = AVDISCARD_DEFAULT;
                av_frame_unref(f->held);
                avcodec_flush_buffers(d);
                return VELOX_FRAMES_NO_PICTURE;
            }
            draining = 1;
            d->skip_frame = AVDISCARD_DEFAULT;
            d->skip_loop_filter = AVDISCARD_DEFAULT;
            avcodec_send_packet(d, NULL);
        } else {
            have_packet = 1;
        }
    }
done:
    d->skip_frame = AVDISCARD_DEFAULT;
    d->skip_loop_filter = AVDISCARD_DEFAULT;
    av_frame_unref(f->held);
    avcodec_flush_buffers(d);
    return have ? 0 : VELOX_FRAMES_NO_PICTURE;
}

/* ---- Finding the keyframe --------------------------------------------- */

/* Reads on to the next keyframe at or after wanted, into f->key. */
static int read_key(velox_frames *f, int64_t wanted) {
    int packets = KEY_PACKETS;
    int result;
    while ((result = next_video(f, &packets)) == 0) {
        int64_t ts = packet_time(f->packet);
        if ((f->packet->flags & AV_PKT_FLAG_KEY) &&
            (wanted == AV_NOPTS_VALUE || ts == AV_NOPTS_VALUE || ts >= wanted)) {
            av_packet_unref(f->key);
            av_packet_move_ref(f->key, f->packet);
            break;
        }
        av_packet_unref(f->packet);
    }
    return result;
}

static int seek_table(velox_frames *f, const struct keyframe *k) {
    if (f->source.expect && k->size > 0 && k->pos >= 0 && (f->mov || f->avi))
        f->source.expect(f->source.opaque, k->pos, k->size + (f->avi ? 8 : 0));
    /* MP4 takes the time as a presentation time and subtracts a shift of its
     * own, so ask a little late; others take the index time. */
    int64_t first = f->mov && k->pts > k->index ? add(k->pts, subtract(k->pts, k->index))
                    : f->mov                    ? k->pts
                                                : k->index;
    for (int attempt = 0; attempt < 2; attempt++) {
        int64_t ts = attempt ? k->index : first;
        if (av_seek_frame(f->format, f->stream->index, ts, AVSEEK_FLAG_BACKWARD) < 0)
            return failure(f, VELOX_FRAMES_NO_PICTURE);
        int result = read_key(f, k->pts - (f->matroska ? 1 : 0));
        if (result)
            return result;
        if (packet_time(f->key) <= k->pts + (f->matroska ? 1 : 0))
            break;
    }
    return 0;
}

static int seek_once(velox_frames *f, int64_t ms) {
    av_packet_unref(f->key);
    int64_t ts = from_ms(f, ms);
    if (av_seek_frame(f->format, f->stream->index, ts, AVSEEK_FLAG_BACKWARD) < 0 &&
        (f->stop || av_seek_frame(f->format, f->stream->index, f->start, 0) < 0))
        return failure(f, VELOX_FRAMES_NO_PICTURE);
    return read_key(f, AV_NOPTS_VALUE);
}

/* A seek in a fragmented MP4 that does not end up after ms. The demuxer
 * compares decode times, and what is loaded already changes where it lands:
 * while the keyframe is after ms, ask earlier. */
static int seek_not_after(velox_frames *f, int64_t ms) {
    int result = seek_once(f, ms);
    int64_t target = ms;
    for (int64_t back = 200; !result && f->fragmented && target > 0 && back <= 12800; back *= 4) {
        if (to_ms(f, packet_time(f->key)) <= ms)
            break;
        target = target > back ? target - back : 0;
        result = seek_once(f, target);
    }
    return result;
}

/* The keyframe at or before ms through the demuxer's own seeking. With an
 * index of fragments it may land one fragment early, so a result far behind is
 * checked by aiming further on. */
static int seek_time(velox_frames *f, int64_t ms) {
    int result = seek_not_after(f, ms);
    if (result || !f->fragmented)
        return result;
    int64_t got = to_ms(f, packet_time(f->key));
    if (got < 0 || ms - got <= 1000)
        return 0;
    result = seek_once(f, ms < SENTINEL / 1000000 ? ms + (ms - got) / 2 : ms);
    if (f->stop)
        return f->stop;
    if (!result) {
        int64_t next = to_ms(f, packet_time(f->key));
        if (next > got && next <= ms)
            return 0;
    }
    return seek_not_after(f, ms);
}

static int read_key_at(velox_frames *f, int64_t pos) {
    if (av_seek_frame(f->format, -1, pos, AVSEEK_FLAG_BYTE) < 0)
        return failure(f, VELOX_FRAMES_NO_PICTURE);
    return read_key(f, AV_NOPTS_VALUE);
}

/* The time of the first picture from a byte position: one packet is enough to
 * tell on which side of a target it lies. */
static int probe_time(velox_frames *f, double at, int64_t *ms) {
    if (av_seek_frame(f->format, -1, (int64_t)at, AVSEEK_FLAG_BYTE) < 0)
        return failure(f, VELOX_FRAMES_NO_PICTURE);
    int packets = 256;
    int result;
    while ((result = next_video(f, &packets)) == 0) {
        *ms = to_ms(f, packet_time(f->packet));
        av_packet_unref(f->packet);
        if (*ms >= 0)
            break;
    }
    return result;
}

/* A byte position and its time. */
struct point {
    double at;
    int64_t ms;
};

/* The guess for target between two known points, at least margin of their
 * distance away from both. */
static double between(struct point low, struct point high, int64_t target, double margin) {
    double share = high.ms > low.ms ? (double)(target - low.ms) / (double)(high.ms - low.ms) : 0.5;
    share = share < margin ? margin : share > 1 - margin ? 1 - margin : share;
    return low.at + share * (high.at - low.at);
}

/* The keyframe at or before ms in a file without an index: find a byte
 * position a little before ms from the times around it, then read the first
 * keyframe after it. */
static int seek_bytes(velox_frames *f, int64_t ms) {
    struct point low = {0, 0};
    struct point high = {(double)f->source.size, f->duration_ms};
    /* Past the end there is nothing to aim at. */
    int64_t last = ms < f->duration_ms ? ms : f->duration_ms;
    int64_t target = last - 1000;
    int probes = 0;
    int64_t got = -1;

    for (int round = 0; round < 3; round++) {
        while (probes < BYTE_PROBES && target - low.ms > 1000 && high.at - low.at > 256 * 1024) {
            double at = between(low, high, target, 0.02);
            int64_t time = 0;
            probes++;
            if (probe_time(f, at, &time)) {
                if (f->stop)
                    return f->stop;
                high.at = at; /* too near the end to hold a picture */
            } else if (time <= target) {
                low = (struct point){at, time};
            } else {
                high = (struct point){at, time};
            }
        }
        int result = read_key_at(f, (int64_t)low.at);
        if (f->stop || (result && low.at <= 0))
            return result;
        got = result ? INT64_MAX : to_ms(f, packet_time(f->key));
        if (got <= ms)
            break;
        if (low.at <= 0)
            return 0; /* ms lies before the first keyframe */
        /* No keyframe from here to ms, or none at all: start further back. */
        target = result ? low.ms - 4000 * (round + 1) : low.ms - (got - ms) - 2000;
        high = low;
        low = (struct point){0, 0};
    }
    if (got > ms)
        return read_key_at(f, 0);

    /* Far behind: look for a later keyframe, aiming a third of the way on so
     * as not to overshoot. Without the position of this one there is no way
     * back to it, so it is used as it is. */
    for (int step = 0; step < 3; step++) {
        int64_t pos = f->key->pos;
        if (got < 0 || last - got <= 1000 || pos < 0)
            return 0;
        struct point found = {(double)pos + 1, got};
        struct point end = high.ms > ms && high.at > found.at
                               ? high
                               : (struct point){(double)f->source.size, f->duration_ms};
        int result = read_key_at(f, (int64_t)between(found, end, got + (last - got) / 3, 0));
        if (f->stop)
            return f->stop;
        int64_t next = result ? -1 : to_ms(f, packet_time(f->key));
        if (next <= got || next > ms)
            return read_key_at(f, pos);
        got = next;
    }
    return 0;
}

/* The last table entry not after ms, or the first one. */
static const struct keyframe *table_entry(const velox_frames *f, int64_t ms) {
    size_t low = 0, high = f->key_count;
    while (high - low > 1) {
        size_t middle = low + (high - low) / 2;
        if (f->keys[middle].ms <= ms)
            low = middle;
        else
            high = middle;
    }
    return &f->keys[low];
}

/* The most one grab of a keyframe reads. A stream of a high bit rate searched
 * by byte position needs more: ten seconds of it. */
static int64_t key_limit(const velox_frames *f) {
    if (f->mode != MODE_BYTES || f->duration_ms <= 0)
        return KEY_BYTES;
    double ten_seconds = (double)f->source.size / (double)f->duration_ms * 10000.0;
    if (ten_seconds <= KEY_BYTES)
        return KEY_BYTES;
    return ten_seconds < KEY_BYTES_MAX ? (int64_t)ten_seconds : KEY_BYTES_MAX;
}

/* One try at the picture; leaves it in f->frame. */
static int fetch(velox_frames *f, int64_t ms, int exact, int64_t *time_ms, int64_t *key_pts) {
    av_packet_unref(f->key);
    int result;
    int keep_live = 0;
    *key_pts = AV_NOPTS_VALUE;
    if (f->mode == MODE_TABLE) {
        const struct keyframe *k = table_entry(f, ms);
        *key_pts = k->pts;
        result = seek_table(f, k);
        /* A keyframe the edit list cuts off: show what the player shows. */
        if (!exact && k->pts < f->start) {
            exact = 1;
            ms = 0;
        } else if (exact) {
            keep_live = 1;
        }
    } else if (f->mode == MODE_BYTES) {
        result = seek_bytes(f, ms);
        if (exact)
            keep_live = 1;
    } else {
        result = seek_time(f, ms);
        if (exact)
            keep_live = 1;
    }
    if (result)
        return result;
    result = exact ? decode_exact(f, ms, 0, keep_live) : decode_key(f);
    if (result)
        return result;
    if (keep_live && f->exact_live)
        f->exact_key_pts = *key_pts;
    int64_t ts = exact ? f->frame->best_effort_timestamp : packet_time(f->key);
    *time_ms = ts == AV_NOPTS_VALUE ? ms : to_ms(f, ts);
    return 0;
}

static int exact_lru_find(velox_frames *f, int64_t ms, velox_frames_picture *out) {
    for (int i = 0; i < EXACT_CACHE_SLOTS; i++) {
        struct exact_cache_entry *e = &f->exact_lru[i];
        if (e->valid && ms >= e->time_ms && ms < e->next_ms) {
            e->seq = ++f->exact_lru_seq;
            *out = e->pic;
            return 1;
        }
    }
    return 0;
}

static void exact_lru_put(velox_frames *f, int64_t ms, int64_t time_ms, int64_t next_ms,
                          const velox_frames_picture *pic) {
    if (!pic->bgra || pic->width <= 0 || pic->height <= 0 || pic->stride < pic->width * 4)
        return;
    if (next_ms <= time_ms || ms < time_ms || ms >= next_ms)
        return;
    size_t bytes = (size_t)pic->stride * (size_t)pic->height;
    if (bytes == 0 || bytes > EXACT_CACHE_MAX_ENTRY_BYTES)
        return;

    int slot = -1;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < EXACT_CACHE_SLOTS; i++) {
        struct exact_cache_entry *e = &f->exact_lru[i];
        if (e->valid && e->time_ms == time_ms && e->next_ms == next_ms) {
            slot = i;
            break;
        }
        if (!e->valid) {
            slot = i;
            oldest = 0;
        } else if (oldest > 0 && e->seq < oldest) {
            oldest = e->seq;
            slot = i;
        }
    }
    if (slot < 0)
        return;

    struct exact_cache_entry *e = &f->exact_lru[slot];
    if (e->cap < bytes) {
        uint8_t *buf = av_malloc(bytes);
        if (!buf)
            return;
        av_free(e->bgra);
        e->bgra = buf;
        e->cap = bytes;
    }
    memcpy(e->bgra, pic->bgra, bytes);
    e->pic = *pic;
    e->pic.bgra = e->bgra;
    e->time_ms = time_ms;
    e->next_ms = next_ms;
    e->seq = ++f->exact_lru_seq;
    e->valid = 1;
}

static void exact_lru_free(velox_frames *f) {
    for (int i = 0; i < EXACT_CACHE_SLOTS; i++) {
        av_freep(&f->exact_lru[i].bgra);
        f->exact_lru[i].cap = 0;
        f->exact_lru[i].valid = 0;
    }
}

/* ---- Public functions ------------------------------------------------- */

uint32_t velox_frames_version(void) {
    return VELOX_FRAMES_VERSION;
}

static int open_file(velox_frames *f) {
    f->packet = av_packet_alloc();
    f->key = av_packet_alloc();
    f->frame = av_frame_alloc();
    f->held = av_frame_alloc();
    if (!f->packet || !f->key || !f->frame || !f->held)
        return VELOX_FRAMES_FAILED;
    f->probe_buf = av_malloc(PROBE_BUF_SIZE);
    begin(f, OPEN_BYTES);
    if (interrupted(f)) {
        probe_drop(f);
        return f->stop;
    }
    int result = open_demuxer(f);
    if (result) {
        probe_drop(f);
        return result;
    }
    result = index_file(f);
    probe_drop(f);
    if (result)
        return failure(f, result);
    result = open_decoder(f);
    if (result)
        return result;
    return f->stop;
}

int velox_frames_open(const velox_frames_source *source, const velox_frames_options *options,
                      velox_frames **out) {
    if (out)
        *out = NULL;
    if (!source || !source->read || !options || !out || options->longest_side <= 0)
        return VELOX_FRAMES_FAILED;
    velox_frames *f = calloc(1, sizeof(*f));
    if (!f)
        return VELOX_FRAMES_FAILED;
    f->source = *source;
    f->hardware = options->hardware != 0;
    f->converter.longest_side = options->longest_side < 4096 ? options->longest_side : 4096;
    f->duration_ms = -1;
    int result = open_file(f);
    if (result) {
        velox_frames_close(f);
        return result;
    }
    *out = f;
    return VELOX_FRAMES_OK;
}

int64_t velox_frames_duration_ms(velox_frames *f) {
    return f ? f->duration_ms : -1;
}

size_t velox_frames_keyframes(velox_frames *f, int64_t *ms, size_t capacity) {
    if (!f || f->mode != MODE_TABLE)
        return 0;
    for (size_t i = 0; ms && i < f->key_count && i < capacity; i++)
        ms[i] = f->keys[i].ms;
    return f->key_count;
}

int velox_frames_grab(velox_frames *f, int64_t ms, int exact, velox_frames_picture *out) {
    if (!f || !out)
        return VELOX_FRAMES_FAILED;
    memset(out, 0, sizeof(*out));
    if (ms < 0)
        ms = 0;
    if (ms > INT64_MAX / 1000000)
        ms = INT64_MAX / 1000000;
    int want_exact = exact != 0;
    begin(f, want_exact ? EXACT_BYTES : key_limit(f));
    if (interrupted(f))
        return f->stop;
    if (want_exact && exact_lru_find(f, ms, out))
        return VELOX_FRAMES_OK;
    if (f->reopen) {
        /* Fragment headers cut off half way cannot be read again in place. */
        invalidate_cache(f);
        int result = open_demuxer(f);
        if (!result) {
            f->stream = video_stream(f->format);
            if (!f->stream)
                result = VELOX_FRAMES_FAILED;
            else
                select_streams(f, AVDISCARD_DEFAULT, AVDISCARD_ALL);
        }
        if (result)
            return failure(f, result);
        f->reopen = 0;
    }

    /* Fast path: reuse the last picture when scrubbing stays on the same frame
     * or advances incrementally forward without needing a full re-seek. */
    if (f->cache_valid && f->decoder && !f->hw_useless) {
        int can_continue = 0;
        if (f->mode == MODE_TABLE) {
            const struct keyframe *k = table_entry(f, ms);
            if (!want_exact && !f->cache_exact && k->pts == f->cache_key_pts) {
                *out = f->cache_pic;
                return VELOX_FRAMES_OK;
            }
            can_continue = want_exact && f->cache_exact && f->exact_live &&
                           k->pts == f->exact_key_pts && ms >= f->cache_time_ms;
        } else {
            can_continue = want_exact && f->cache_exact && f->exact_live &&
                           ms >= f->cache_time_ms &&
                           (ms < f->cache_next_ms || ms - f->cache_time_ms <= EXACT_CONT_MAX_MS);
        }
        if (can_continue) {
            if (ms < f->cache_next_ms) {
                *out = f->cache_pic;
                return VELOX_FRAMES_OK;
            }
            int cont = decode_exact(f, ms, 1, 1);
            if (!cont) {
                int64_t ts = f->frame->best_effort_timestamp;
                int64_t cont_ms = ts == AV_NOPTS_VALUE ? ms : to_ms(f, ts);
                note_output(f, f->frame);
                AVRational sar = av_guess_sample_aspect_ratio(f->format, f->stream, f->frame);
                cont = vf_convert(&f->converter, f->frame, f->stream->codecpar, sar, out)
                           ? VELOX_FRAMES_NO_PICTURE
                           : 0;
                av_frame_unref(f->frame);
                if (!cont && !f->stop) {
                    out->time_ms = cont_ms;
                    f->cache_time_ms = cont_ms;
                    f->cache_pic = *out;
                    if (f->exact_live)
                        exact_lru_put(f, ms, cont_ms, f->cache_next_ms, out);
                    if (f->hw_useless && f->decoder && f->decoder->hw_device_ctx) {
                        avcodec_free_context(&f->decoder);
                        f->using_hw = 0;
                        f->exact_live = 0;
                        f->exact_has_held = 0;
                        av_frame_unref(f->held);
                    }
                    return VELOX_FRAMES_OK;
                }
            }
            av_frame_unref(f->frame);
            if (f->stop) {
                if (f->fragmented)
                    f->reopen = 1;
                invalidate_cache(f);
                memset(out, 0, sizeof(*out));
                return f->stop;
            }
            /* Incremental continuation failed; fall through to a fresh seek. */
        }
    }

    invalidate_cache(f);
    int64_t time_ms = 0;
    int64_t key_pts = AV_NOPTS_VALUE;
    int result = VELOX_FRAMES_NO_PICTURE;
    for (int attempt = 0; attempt < 3; attempt++) {
        if (!f->decoder && (result = open_decoder(f)))
            break;
        int hardware = f->using_hw;
        result = fetch(f, ms, want_exact, &time_ms, &key_pts);
        if (!result) {
            note_output(f, f->frame);
            AVRational sar = av_guess_sample_aspect_ratio(f->format, f->stream, f->frame);
            if (vf_convert(&f->converter, f->frame, f->stream->codecpar, sar, out))
                result = VELOX_FRAMES_NO_PICTURE;
        }
        av_frame_unref(f->frame);
        if (result != VELOX_FRAMES_NO_PICTURE || f->stop || !hardware || !recover_hardware(f))
            break;
        invalidate_cache(f);
    }
    av_packet_unref(f->key);
    av_packet_unref(f->packet);
    /* Hardware that only works for some streams is rebuilt as software. */
    if (f->hw_useless && f->decoder && f->decoder->hw_device_ctx) {
        avcodec_free_context(&f->decoder);
        f->using_hw = 0;
        f->exact_live = 0;
        f->exact_has_held = 0;
        av_frame_unref(f->held);
    }

    if (f->stop) {
        if (f->fragmented)
            f->reopen = 1;
        result = f->stop;
    }
    if (result) {
        invalidate_cache(f);
        memset(out, 0, sizeof(*out));
    } else {
        out->time_ms = time_ms;
        if (want_exact && f->exact_live)
            exact_lru_put(f, ms, time_ms, f->cache_next_ms, out);
        if ((f->mode == MODE_TABLE && key_pts != AV_NOPTS_VALUE) ||
            (f->mode != MODE_TABLE && want_exact && f->exact_live)) {
            f->cache_valid = 1;
            f->cache_exact = want_exact;
            f->cache_key_pts = key_pts;
            f->cache_time_ms = time_ms;
            f->cache_pic = *out;
        }
    }
    return result;
}

void velox_frames_close(velox_frames *f) {
    if (!f)
        return;
    probe_drop(f);
    exact_lru_free(f);
    avcodec_free_context(&f->decoder);
    close_demuxer(f);
    av_packet_free(&f->packet);
    av_packet_free(&f->key);
    av_frame_free(&f->frame);
    av_frame_free(&f->held);
    vf_converter_free(&f->converter);
    free(f->keys);
    free(f);
}
