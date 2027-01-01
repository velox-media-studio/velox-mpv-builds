/* Geometry and the portable colour conversion (swscale plus tables). */
#include "picture.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include <libavutil/display.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/mem.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>

#define VF_WHITE_NITS 203.0f /* HDR level shown as SDR white */
#define VF_EOTF_SIZE 4096
#define VF_OETF_SIZE 4096
#define VF_SWS_THREADS 4
#define VF_SWS_THREAD_PIXELS (1280 * 720)

struct vf_tables {
    enum vf_hdr hdr;
    float eotf[VF_EOTF_SIZE];     /* code value -> linear (PQ: 1.0 = SDR white) */
    float hlg_gain[VF_EOTF_SIZE]; /* indexed by sqrt(luma): luma^0.2 * 1000/white */
    uint8_t oetf[VF_OETF_SIZE];   /* indexed by the square root of linear */
};

static const AVPacketSideData *stream_side_data(const AVCodecParameters *par,
                                                enum AVPacketSideDataType type) {
    return av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, type);
}

int vf_needs_luma_only(const AVCodecParameters *par) {
    const AVPacketSideData *data = stream_side_data(par, AV_PKT_DATA_DOVI_CONF);
    if (!data || data->size < sizeof(AVDOVIDecoderConfigurationRecord))
        return 0;
    const AVDOVIDecoderConfigurationRecord *dovi =
        (const AVDOVIDecoderConfigurationRecord *)data->data;
    return dovi->dv_profile == 5 || dovi->dv_bl_signal_compatibility_id == 0;
}

static float peak_nits(const AVFrame *frame) {
    float peak = 0;
    const AVFrameSideData *side =
        av_frame_get_side_data(frame, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL);
    if (side)
        peak = (float)((const AVContentLightMetadata *)side->data)->MaxCLL;
    if (peak <= 0) {
        side = av_frame_get_side_data(frame, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA);
        if (side) {
            const AVMasteringDisplayMetadata *m = (const AVMasteringDisplayMetadata *)side->data;
            if (m->has_luminance && m->max_luminance.den)
                peak = (float)av_q2d(m->max_luminance);
        }
    }
    if (!(peak >= VF_WHITE_NITS))
        return 1000.0f;
    return peak > 10000.0f ? 10000.0f : peak;
}

static struct vf_color describe(const AVFrame *frame, const AVCodecParameters *par) {
    struct vf_color color = {.matrix = frame->colorspace};
    enum AVColorTransferCharacteristic trc = frame->color_trc;
    if (trc == AVCOL_TRC_UNSPECIFIED)
        trc = par->color_trc;
    if (color.matrix == AVCOL_SPC_UNSPECIFIED)
        color.matrix = par->color_space;
    color.hdr = trc == AVCOL_TRC_SMPTE2084      ? VF_PQ
                : trc == AVCOL_TRC_ARIB_STD_B67 ? VF_HLG
                                                : VF_SDR;
    if (color.matrix == AVCOL_SPC_UNSPECIFIED || color.matrix == AVCOL_SPC_RESERVED) {
        if (color.hdr != VF_SDR)
            color.matrix = AVCOL_SPC_BT2020_NCL;
        else
            color.matrix = frame->width >= 1280 || frame->height > 576 ? AVCOL_SPC_BT709
                                                                       : AVCOL_SPC_SMPTE170M;
    }
    color.full_range = frame->color_range == AVCOL_RANGE_JPEG;
    color.luma_only = vf_needs_luma_only(par);
    if (color.luma_only) {
        color.hdr = VF_PQ;
        color.full_range = 1;
    }
    color.peak_nits = peak_nits(frame);
    return color;
}

static struct vf_geometry geometry(const struct vf_converter *c, const AVFrame *frame,
                                   const AVCodecParameters *par, AVRational sar) {
    struct vf_geometry g = {0};

    const int32_t *matrix = NULL;
    const AVFrameSideData *side = av_frame_get_side_data(frame, AV_FRAME_DATA_DISPLAYMATRIX);
    if (side && side->size >= 9 * sizeof(int32_t)) {
        matrix = (const int32_t *)side->data;
    } else {
        const AVPacketSideData *data = stream_side_data(par, AV_PKT_DATA_DISPLAYMATRIX);
        if (data && data->size >= 9 * sizeof(int32_t))
            matrix = (const int32_t *)data->data;
    }
    if (matrix) {
        /* (p, q) -> (a p + c q, b p + d q): keep the nearest quarter turn. */
        int64_t a = matrix[0], b = matrix[1], cc = matrix[3], d = matrix[4];
        if (llabs(a) >= llabs(b)) {
            g.flip_x = a < 0;
            g.flip_y = d < 0;
        } else {
            g.transpose = 1;
            g.flip_x = cc < 0;
            g.flip_y = b < 0;
        }
    }

    /* Square pixels: shrink one side, so nothing is upscaled. */
    double width = frame->width, height = frame->height;
    if (sar.num > 0 && sar.den > 0 && sar.num != sar.den) {
        double ratio = av_q2d(sar);
        if (ratio > 16.0)
            ratio = 16.0;
        if (ratio < 1.0 / 16.0)
            ratio = 1.0 / 16.0;
        if (ratio > 1.0)
            height /= ratio;
        else
            width *= ratio;
    }
    double longest = width > height ? width : height;
    double scale = longest > c->longest_side ? c->longest_side / longest : 1.0;
    g.width = (int)lround(width * scale);
    g.height = (int)lround(height * scale);
    if (g.width < 2)
        g.width = 2;
    if (g.height < 2)
        g.height = 2;
    return g;
}

static int reserve(uint8_t **buffer, size_t *size, size_t wanted) {
    if (*size >= wanted)
        return 0;
    av_free(*buffer);
    *buffer = av_malloc(wanted);
    *size = *buffer ? wanted : 0;
    return *buffer ? 0 : -1;
}

/* The deprecated "J" formats are the plain ones with full range. */
static enum AVPixelFormat plain_format(enum AVPixelFormat format, int *full_range) {
    switch (format) {
    case AV_PIX_FMT_YUVJ420P: *full_range = 1; return AV_PIX_FMT_YUV420P;
    case AV_PIX_FMT_YUVJ422P: *full_range = 1; return AV_PIX_FMT_YUV422P;
    case AV_PIX_FMT_YUVJ444P: *full_range = 1; return AV_PIX_FMT_YUV444P;
    case AV_PIX_FMT_YUVJ440P: *full_range = 1; return AV_PIX_FMT_YUV440P;
    case AV_PIX_FMT_YUVJ411P: *full_range = 1; return AV_PIX_FMT_YUV411P;
    default: return format;
    }
}

static struct SwsContext *ensure_sws(struct vf_converter *c, int src_w, int src_h,
                                     enum AVPixelFormat src_fmt, int dst_w, int dst_h,
                                     enum AVPixelFormat dst_fmt) {
    if (c->sws && c->sws_src_w == src_w && c->sws_src_h == src_h &&
        c->sws_src_fmt == src_fmt && c->sws_dst_w == dst_w && c->sws_dst_h == dst_h &&
        c->sws_dst_fmt == dst_fmt)
        return c->sws;
    sws_freeContext(c->sws);
    c->sws = NULL;
    c->sws_configured = NULL;

    struct SwsContext *sws = sws_alloc_context();
    if (!sws)
        return NULL;
    int threads = (int64_t)src_w * src_h >= VF_SWS_THREAD_PIXELS ? VF_SWS_THREADS : 1;
    if (av_opt_set_int(sws, "srcw", src_w, 0) < 0 ||
        av_opt_set_int(sws, "srch", src_h, 0) < 0 ||
        av_opt_set_int(sws, "src_format", src_fmt, 0) < 0 ||
        av_opt_set_int(sws, "dstw", dst_w, 0) < 0 ||
        av_opt_set_int(sws, "dsth", dst_h, 0) < 0 ||
        av_opt_set_int(sws, "dst_format", dst_fmt, 0) < 0 ||
        av_opt_set_int(sws, "sws_flags", SWS_AREA, 0) < 0 ||
        av_opt_set_int(sws, "threads", threads, 0) < 0 ||
        sws_init_context(sws, NULL, NULL) < 0) {
        sws_freeContext(sws);
        return NULL;
    }
    c->sws = sws;
    c->sws_src_w = src_w;
    c->sws_src_h = src_h;
    c->sws_src_fmt = src_fmt;
    c->sws_dst_w = dst_w;
    c->sws_dst_h = dst_h;
    c->sws_dst_fmt = dst_fmt;
    return sws;
}

static int scale(struct vf_converter *c, const AVFrame *frame, const struct vf_color *color,
                 int width, int height, enum AVPixelFormat target, uint8_t *to, int to_stride) {
    int full_range = color->full_range;
    enum AVPixelFormat format = plain_format(frame->format, &full_range);
    if (!ensure_sws(c, frame->width, frame->height, format, width, height, target))
        return -1;
    int space = SWS_CS_ITU601;
    if (color->matrix == AVCOL_SPC_BT709)
        space = SWS_CS_ITU709;
    else if (color->matrix == AVCOL_SPC_BT2020_NCL || color->matrix == AVCOL_SPC_BT2020_CL)
        space = SWS_CS_BT2020;
    else if (color->matrix == AVCOL_SPC_SMPTE240M)
        space = SWS_CS_SMPTE240M;
    /* sws_setColorspaceDetails rebuilds YUV->RGB tables on every call; only
     * run it when the context, matrix, or range actually changes. */
    if (c->sws != c->sws_configured || space != c->sws_space || full_range != c->sws_full_range) {
        /* Fails harmlessly for RGB and grey input. */
        sws_setColorspaceDetails(c->sws, sws_getCoefficients(space), full_range,
                                 sws_getCoefficients(SWS_CS_DEFAULT), 1, 0, 1 << 16, 1 << 16);
        c->sws_configured = c->sws;
        c->sws_space = space;
        c->sws_full_range = full_range;
    }
    uint8_t *planes[4] = {to};
    int strides[4] = {to_stride};
    return sws_scale(c->sws, (const uint8_t *const *)frame->data, frame->linesize, 0,
                     frame->height, planes, strides) == height
               ? 0
               : -1;
}

static float pq_to_linear(float e) {
    const float m1 = 0.1593017578125f, m2 = 78.84375f;
    const float c1 = 0.8359375f, c2 = 18.8515625f, c3 = 18.6875f;
    float p = powf(e, 1.0f / m2);
    float n = p - c1;
    if (n < 0)
        n = 0;
    return powf(n / (c2 - c3 * p), 1.0f / m1) * 10000.0f / VF_WHITE_NITS;
}

static float hlg_to_scene(float e) {
    const float a = 0.17883277f, b = 0.28466892f, k = 0.55991073f;
    return e <= 0.5f ? e * e / 3.0f : (expf((e - k) / a) + b) / 12.0f;
}

static int prepare_tables(struct vf_converter *c, enum vf_hdr hdr) {
    if (c->tables && c->tables->hdr == hdr)
        return 0;
    if (!c->tables && !(c->tables = av_malloc(sizeof(*c->tables))))
        return -1;
    c->tables->hdr = hdr;
    for (int i = 0; i < VF_EOTF_SIZE; i++) {
        float e = (float)i / (VF_EOTF_SIZE - 1);
        c->tables->eotf[i] = hdr == VF_PQ ? pq_to_linear(e) : hlg_to_scene(e);
    }
    if (hdr == VF_HLG) {
        c->tables->hlg_gain[0] = 0.0f;
        for (int i = 1; i < VF_EOTF_SIZE; i++) {
            float root = (float)i / (VF_EOTF_SIZE - 1);
            /* luma = root * root => powf(luma, 0.2f) = powf(root, 0.4f). */
            c->tables->hlg_gain[i] = powf(root, 0.4f) * (1000.0f / VF_WHITE_NITS);
        }
    }
    for (int i = 0; i < VF_OETF_SIZE; i++) {
        float root = (float)i / (VF_OETF_SIZE - 1);
        c->tables->oetf[i] = (uint8_t)lroundf(255.0f * powf(root * root, 1.0f / 2.4f));
    }
    return 0;
}

static inline uint8_t encode(const struct vf_tables *t, float linear) {
    if (!(linear > 0))
        return 0;
    if (linear >= 1.0f)
        return 255;
    return t->oetf[(int)(sqrtf(linear) * (VF_OETF_SIZE - 1) + 0.5f)];
}

/* Identity up to the knee, then a soft shoulder that reaches 1 at peak. */
static inline float compress_inv_xp2(float peak) {
    const float knee = 0.55f;
    float xp = (peak - knee) / (1.0f - knee);
    return 1.0f / (xp * xp);
}

static inline float compress(float level, float inv_xp2) {
    const float knee = 0.55f;
    if (level <= knee)
        return level;
    float x = (level - knee) * (1.0f / (1.0f - knee));
    float y = x * (1.0f + x * inv_xp2) / (1.0f + x);
    return y >= 1.0f ? 1.0f : knee + (1.0f - knee) * y;
}

static inline void tone_map_pixel(const struct vf_tables *t, float r, float g, float b,
                                  float inv_xp2, uint8_t *out) {
    /* BT.2020 to BT.709 primaries. */
    float r7 = 1.6605f * r - 0.5876f * g - 0.0728f * b;
    float g7 = -0.1246f * r + 1.1329f * g - 0.0083f * b;
    float b7 = -0.0182f * r - 0.1006f * g + 1.1187f * b;
    r = r7 > 0 ? r7 : 0;
    g = g7 > 0 ? g7 : 0;
    b = b7 > 0 ? b7 : 0;
    /* Compress by brightness, so that saturated colours keep their
     * strength; what then leaves the range is pulled towards grey. */
    float light = 0.2126f * r + 0.7152f * g + 0.0722f * b;
    if (light > 0) {
        float gain = compress(light, inv_xp2) / light;
        r *= gain;
        g *= gain;
        b *= gain;
        light *= gain;
        float top = r > g ? r : g;
        top = b > top ? b : top;
        if (top > 1.0f) {
            float keep = (1.0f - light) / (top - light);
            r = light + (r - light) * keep;
            g = light + (g - light) * keep;
            b = light + (b - light) * keep;
        }
    }
    out[0] = encode(t, b);
    out[1] = encode(t, g);
    out[2] = encode(t, r);
    out[3] = 255;
}

static void tone_map(const struct vf_converter *c, const struct vf_color *color, int width,
                     int height, int wide_stride) {
    const struct vf_tables *t = c->tables;
    float peak = (color->hdr == VF_PQ ? color->peak_nits : 1000.0f) / VF_WHITE_NITS;
    float inv_xp2 = compress_inv_xp2(peak);
    if (color->hdr == VF_HLG) {
        for (int y = 0; y < height; y++) {
            const uint16_t *in = (const uint16_t *)(c->wide + (size_t)y * wide_stride);
            uint8_t *out = c->scaled + (size_t)y * width * 4;
            for (int x = 0; x < width; x++, in += 3, out += 4) {
                float r = t->eotf[in[0] >> 4], g = t->eotf[in[1] >> 4], b = t->eotf[in[2] >> 4];
                float luma = 0.2627f * r + 0.6780f * g + 0.0593f * b;
                if (luma > 0.0f) {
                    if (luma > 1.0f)
                        luma = 1.0f;
                    float gain = t->hlg_gain[(int)(sqrtf(luma) * (VF_EOTF_SIZE - 1) + 0.5f)];
                    r *= gain;
                    g *= gain;
                    b *= gain;
                } else {
                    r = g = b = 0.0f;
                }
                tone_map_pixel(t, r, g, b, inv_xp2, out);
            }
        }
    } else {
        for (int y = 0; y < height; y++) {
            const uint16_t *in = (const uint16_t *)(c->wide + (size_t)y * wide_stride);
            uint8_t *out = c->scaled + (size_t)y * width * 4;
            for (int x = 0; x < width; x++, in += 3, out += 4) {
                float r = t->eotf[in[0] >> 4], g = t->eotf[in[1] >> 4], b = t->eotf[in[2] >> 4];
                tone_map_pixel(t, r, g, b, inv_xp2, out);
            }
        }
    }
}

static void tone_map_luma(const struct vf_converter *c, const struct vf_color *color, int width,
                          int height, int wide_stride) {
    float inv_xp2 = compress_inv_xp2(color->peak_nits / VF_WHITE_NITS);
    uint8_t lut[VF_EOTF_SIZE];
    for (int i = 0; i < VF_EOTF_SIZE; i++)
        lut[i] = encode(c->tables, compress(c->tables->eotf[i], inv_xp2));
    for (int y = 0; y < height; y++) {
        const uint16_t *in = (const uint16_t *)(c->wide + (size_t)y * wide_stride);
        uint32_t *out = (uint32_t *)(c->scaled + (size_t)y * width * 4);
        for (int x = 0; x < width; x++) {
            uint32_t v = lut[in[x] >> 4];
            out[x] = 0xFF000000u | (v << 16) | (v << 8) | v;
        }
    }
}

static void set_opaque(uint8_t *bgra, size_t pixels) {
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    uint32_t *p = (uint32_t *)bgra;
    for (size_t i = 0; i < pixels; i++)
        p[i] |= 0xFF000000u;
#else
    for (size_t i = 0; i < pixels; i++)
        bgra[i * 4 + 3] = 255;
#endif
}

/* Fills c->scaled with opaque BGRA of width x height. */
static int convert_software(struct vf_converter *c, const AVFrame *frame,
                            const struct vf_color *color, int width, int height) {
    if (color->hdr == VF_SDR) {
        if (scale(c, frame, color, width, height, AV_PIX_FMT_BGRA, c->scaled, width * 4))
            return -1;
        const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(frame->format);
        if (!desc || (desc->flags & (AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_ALPHA |
                                     AV_PIX_FMT_FLAG_PAL)))
            set_opaque(c->scaled, (size_t)width * height);
        return 0;
    }
    enum AVPixelFormat target = color->luma_only ? AV_PIX_FMT_GRAY16 : AV_PIX_FMT_RGB48;
    int stride = width * (color->luma_only ? 2 : 6);
    stride = (stride + 63) & ~63;
    if (reserve(&c->wide, &c->wide_size, (size_t)stride * height + 64) ||
        prepare_tables(c, color->hdr) ||
        scale(c, frame, color, width, height, target, c->wide, stride))
        return -1;
    if (color->luma_only)
        tone_map_luma(c, color, width, height, stride);
    else
        tone_map(c, color, width, height, stride);
    return 0;
}

/* Copies c->scaled into c->out, turned the way the stream asks. */
static void turn(const struct vf_converter *c, const struct vf_geometry *g, int out_width,
                 int out_height) {
    const uint32_t *in = (const uint32_t *)c->scaled;
    uint32_t *out = (uint32_t *)c->out;
    if (g->transpose) {
        for (int y = 0; y < out_height; y++) {
            int u = g->flip_y ? g->width - 1 - y : y;
            uint32_t *dst = out + (size_t)y * out_width;
            if (g->flip_x) {
                for (int x = 0; x < out_width; x++) {
                    int v = g->height - 1 - x;
                    dst[x] = in[(size_t)v * g->width + u];
                }
            } else {
                for (int x = 0; x < out_width; x++)
                    dst[x] = in[(size_t)x * g->width + u];
            }
        }
    } else {
        for (int y = 0; y < out_height; y++) {
            int v = g->flip_y ? g->height - 1 - y : y;
            const uint32_t *src = in + (size_t)v * g->width;
            uint32_t *dst = out + (size_t)y * out_width;
            if (g->flip_x) {
                for (int x = 0; x < out_width; x++)
                    dst[x] = src[g->width - 1 - x];
            } else {
                memcpy(dst, src, (size_t)out_width * 4);
            }
        }
    }
}

int vf_convert(struct vf_converter *c, const AVFrame *frame, const AVCodecParameters *par,
               AVRational sar, velox_frames_picture *out) {
    if (frame->width < 1 || frame->height < 1)
        return -1;
    struct vf_color color = describe(frame, par);
    struct vf_geometry g = geometry(c, frame, par, sar);
    int needs_turn = g.transpose || g.flip_x || g.flip_y;
    size_t bytes = (size_t)g.width * g.height * 4;
    /* swscale may write a little past a row. */
    if (reserve(&c->scaled, &c->scaled_size, bytes + 256) ||
        (needs_turn && reserve(&c->out, &c->out_size, bytes)))
        return -1;

    int done = 0;
    if (frame->hw_frames_ctx) {
#ifdef __APPLE__
        if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX && !color.luma_only) {
            AVFrame *small = color.hdr == VF_HLG ? av_frame_alloc() : NULL;
            if (color.hdr != VF_HLG || small)
                done = vf_apple_transfer(c, frame, &color, g.width, g.height, small) == 0;
            if (small) {
                /* Only shrunk so far: converted like a software frame. */
                if (done) {
                    done = convert_software(c, small, &color, g.width, g.height) == 0;
                    vf_apple_unmap(c->apple);
                }
                av_frame_free(&small);
            }
        }
#endif
        if (!done) {
            AVFrame *copy = av_frame_alloc();
            int failed = !copy || av_hwframe_transfer_data(copy, frame, 0) < 0 ||
                         av_frame_copy_props(copy, frame) < 0 ||
                         convert_software(c, copy, &color, g.width, g.height);
            av_frame_free(&copy);
            if (failed)
                return -1;
        }
    } else if (convert_software(c, frame, &color, g.width, g.height)) {
        return -1;
    }

    out->width = g.transpose ? g.height : g.width;
    out->height = g.transpose ? g.width : g.height;
    out->stride = out->width * 4;
    if (needs_turn) {
        turn(c, &g, out->width, out->height);
        out->bgra = c->out;
    } else {
        out->bgra = c->scaled;
    }
    return 0;
}

void vf_converter_free(struct vf_converter *c) {
    sws_freeContext(c->sws);
    av_freep(&c->scaled);
    av_freep(&c->wide);
    av_freep(&c->out);
    av_freep(&c->tables);
#ifdef __APPLE__
    vf_apple_free(c->apple);
#endif
    memset(c, 0, sizeof(*c));
}
