/* Geometry and the portable colour conversion (swscale plus tables). */
#include "picture.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <process.h>
#include <windows.h>
#else
#include <pthread.h>
#endif

#if defined(__x86_64__) || defined(_M_X64) || defined(__SSE2__)
#include <immintrin.h>
#elif defined(__aarch64__) || defined(_M_ARM64)
#include <arm_neon.h>
#endif

#include <libavutil/cpu.h>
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
#define VF_MAX_THREADS 8
#define VF_SWS_THREAD_PIXELS (1280 * 720)
#define VF_TONEMAP_THREAD_PIXELS (512 * 512)

static int vf_worker_count(void) {
    int n = av_cpu_count();
    if (n < 1)
        return 1;
    return n > VF_MAX_THREADS ? VF_MAX_THREADS : n;
}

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
    int threads = (int64_t)src_w * src_h >= VF_SWS_THREAD_PIXELS ? vf_worker_count() : 1;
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

static int scale_planes(struct vf_converter *c, const AVFrame *frame, const struct vf_color *color,
                        int width, int height, enum AVPixelFormat target, uint8_t *const planes[4],
                        const int strides[4]) {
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
    return sws_scale(c->sws, (const uint8_t *const *)frame->data, frame->linesize, 0,
                     frame->height, planes, strides) == height
               ? 0
               : -1;
}

static int scale(struct vf_converter *c, const AVFrame *frame, const struct vf_color *color,
                 int width, int height, enum AVPixelFormat target, uint8_t *to, int to_stride) {
    uint8_t *planes[4] = {to, NULL, NULL, NULL};
    int strides[4] = {to_stride, 0, 0, 0};
    return scale_planes(c, frame, color, width, height, target, planes, strides);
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

static inline void tone_map_pixel_scalar(const struct vf_tables *t, float r, float g, float b,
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

static inline void tone_map_tail(const struct vf_tables *t, int is_hlg, float inv_xp2,
                                 const uint16_t *gp, const uint16_t *bp, const uint16_t *rp,
                                 uint8_t *out, int x, int width) {
    if (is_hlg) {
        for (; x < width; x++) {
            float r = t->eotf[rp[x] >> 4];
            float g = t->eotf[gp[x] >> 4];
            float b = t->eotf[bp[x] >> 4];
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
            tone_map_pixel_scalar(t, r, g, b, inv_xp2, out + (size_t)x * 4);
        }
    } else {
        for (; x < width; x++) {
            float r = t->eotf[rp[x] >> 4];
            float g = t->eotf[gp[x] >> 4];
            float b = t->eotf[bp[x] >> 4];
            tone_map_pixel_scalar(t, r, g, b, inv_xp2, out + (size_t)x * 4);
        }
    }
}

#if (defined(__x86_64__) || defined(_M_X64)) && (defined(__GNUC__) || defined(__clang__))
__attribute__((target("avx2,fma"))) static inline __m256 vf_rcp_nr_avx2(__m256 x) {
    __m256 r = _mm256_rcp_ps(x);
    return _mm256_mul_ps(r, _mm256_fnmadd_ps(x, r, _mm256_set1_ps(2.0f)));
}

/* Degree-4 minimax log2(x) for x > 0 in AVX2 (max error < 5e-5). */
__attribute__((target("avx2,fma"))) static inline __m256 vf_log2_avx2(__m256 x) {
    __m256i xi = _mm256_castps_si256(x);
    __m256 e = _mm256_cvtepi32_ps(
        _mm256_sub_epi32(_mm256_srli_epi32(xi, 23), _mm256_set1_epi32(127)));
    __m256 m = _mm256_castsi256_ps(_mm256_or_si256(
        _mm256_and_si256(xi, _mm256_set1_epi32(0x007FFFFF)),
        _mm256_set1_epi32(0x3F800000)));
    __m256 p = _mm256_set1_ps(-0.081615807f);
    p = _mm256_fmadd_ps(p, m, _mm256_set1_ps(0.64514225f));
    p = _mm256_fmadd_ps(p, m, _mm256_set1_ps(-2.1206749f));
    p = _mm256_fmadd_ps(p, m, _mm256_set1_ps(4.0700908f));
    p = _mm256_fmadd_ps(p, m, _mm256_set1_ps(-2.5128546f));
    return _mm256_add_ps(e, p);
}

/* Degree-3 minimax 2^y in AVX2. */
__attribute__((target("avx2,fma"))) static inline __m256 vf_exp2_avx2(__m256 y) {
    __m256 fl = _mm256_floor_ps(y);
    __m256 f = _mm256_sub_ps(y, fl);
    __m256i fli = _mm256_cvtps_epi32(fl);
    __m256 pow2_e = _mm256_castsi256_ps(
        _mm256_slli_epi32(_mm256_add_epi32(fli, _mm256_set1_epi32(127)), 23));
    __m256 q = _mm256_set1_ps(0.07944154f);
    q = _mm256_fmadd_ps(q, f, _mm256_set1_ps(0.22741128f));
    q = _mm256_fmadd_ps(q, f, _mm256_set1_ps(0.69314718f));
    q = _mm256_fmadd_ps(q, f, _mm256_set1_ps(1.0f));
    return _mm256_mul_ps(pow2_e, q);
}

/* Pure-SIMD OETF: clamp x to [0, 1], compute round(255 * x^(1/2.4)) with zero LUT loads. */
__attribute__((target("avx2,fma"))) static inline __m256i vf_oetf_avx2(__m256 x) {
    const __m256 v_zero = _mm256_setzero_ps();
    const __m256 v_one = _mm256_set1_ps(1.0f);
    const __m256 v_min = _mm256_set1_ps(1e-10f);
    __m256 pos = _mm256_cmp_ps(x, v_zero, _CMP_GT_OQ);
    x = _mm256_min_ps(_mm256_max_ps(x, v_min), v_one);
    __m256 res = vf_exp2_avx2(_mm256_mul_ps(vf_log2_avx2(x), _mm256_set1_ps(1.0f / 2.4f)));
    res = _mm256_min_ps(_mm256_max_ps(_mm256_and_ps(res, pos), v_zero), v_one);
    return _mm256_cvtps_epi32(_mm256_mul_ps(res, _mm256_set1_ps(255.0f)));
}

__attribute__((target("avx2,fma"))) static void
tone_map_rows_avx2(const struct vf_tables *t, int is_hlg, float inv_xp2, const uint8_t *g_plane,
                   const uint8_t *b_plane, const uint8_t *r_plane, int plane_stride,
                   uint8_t *dst_bgra, int width, int y0, int y1) {
    const float *eotf = t->eotf;

    const __m256 v_zero = _mm256_setzero_ps();
    const __m256 v_one = _mm256_set1_ps(1.0f);
    const __m256 v_min = _mm256_set1_ps(1e-10f);
    const __m256 v_knee = _mm256_set1_ps(0.55f);
    const __m256 v_span = _mm256_set1_ps(1.0f - 0.55f);
    const __m256 v_inv_span = _mm256_set1_ps(1.0f / (1.0f - 0.55f));
    const __m256 v_inv_xp2 = _mm256_set1_ps(inv_xp2);
    const __m256 v_eps = _mm256_set1_ps(1e-20f);
    const __m256 v_hlg_scale = _mm256_set1_ps(1000.0f / VF_WHITE_NITS);
    const __m256 v_hlg_exp = _mm256_set1_ps(0.2f);
    const __m256i v_alpha = _mm256_set1_epi32((int)0xFF000000u);

    const __m256 m_rr = _mm256_set1_ps(1.6605f), m_rg = _mm256_set1_ps(-0.5876f),
                 m_rb = _mm256_set1_ps(-0.0728f);
    const __m256 m_gr = _mm256_set1_ps(-0.1246f), m_gg = _mm256_set1_ps(1.1329f),
                 m_gb = _mm256_set1_ps(-0.0083f);
    const __m256 m_br = _mm256_set1_ps(-0.0182f), m_bg = _mm256_set1_ps(-0.1006f),
                 m_bb = _mm256_set1_ps(1.1187f);

    const __m256 l_r = _mm256_set1_ps(0.2126f), l_g = _mm256_set1_ps(0.7152f),
                 l_b = _mm256_set1_ps(0.0722f);
    const __m256 h_r = _mm256_set1_ps(0.2627f), h_g = _mm256_set1_ps(0.6780f),
                 h_b = _mm256_set1_ps(0.0593f);

    for (int y = y0; y < y1; y++) {
        const uint16_t *gp = (const uint16_t *)(g_plane + (size_t)y * plane_stride);
        const uint16_t *bp = (const uint16_t *)(b_plane + (size_t)y * plane_stride);
        const uint16_t *rp = (const uint16_t *)(r_plane + (size_t)y * plane_stride);
        uint8_t *out = dst_bgra + (size_t)y * width * 4;
        uint32_t *out32 = (uint32_t *)out;

        int x = 0;
        for (; x + 8 <= width; x += 8) {
            /* Scalar L1 loads avoid microcoded vgatherdps stalls on Intel Xeons. */
            __m256 r = _mm256_set_ps(eotf[rp[x + 7] >> 4], eotf[rp[x + 6] >> 4],
                                     eotf[rp[x + 5] >> 4], eotf[rp[x + 4] >> 4],
                                     eotf[rp[x + 3] >> 4], eotf[rp[x + 2] >> 4],
                                     eotf[rp[x + 1] >> 4], eotf[rp[x] >> 4]);
            __m256 g = _mm256_set_ps(eotf[gp[x + 7] >> 4], eotf[gp[x + 6] >> 4],
                                     eotf[gp[x + 5] >> 4], eotf[gp[x + 4] >> 4],
                                     eotf[gp[x + 3] >> 4], eotf[gp[x + 2] >> 4],
                                     eotf[gp[x + 1] >> 4], eotf[gp[x] >> 4]);
            __m256 b = _mm256_set_ps(eotf[bp[x + 7] >> 4], eotf[bp[x + 6] >> 4],
                                     eotf[bp[x + 5] >> 4], eotf[bp[x + 4] >> 4],
                                     eotf[bp[x + 3] >> 4], eotf[bp[x + 2] >> 4],
                                     eotf[bp[x + 1] >> 4], eotf[bp[x] >> 4]);

            if (is_hlg) {
                __m256 luma =
                    _mm256_fmadd_ps(h_r, r, _mm256_fmadd_ps(h_g, g, _mm256_mul_ps(h_b, b)));
                __m256 pos = _mm256_cmp_ps(luma, v_zero, _CMP_GT_OQ);
                luma = _mm256_min_ps(_mm256_max_ps(luma, v_min), v_one);
                __m256 hgain = _mm256_and_ps(
                    _mm256_mul_ps(vf_exp2_avx2(_mm256_mul_ps(vf_log2_avx2(luma), v_hlg_exp)),
                                  v_hlg_scale),
                    pos);
                r = _mm256_mul_ps(r, hgain);
                g = _mm256_mul_ps(g, hgain);
                b = _mm256_mul_ps(b, hgain);
            }

            /* BT.2020 -> BT.709 primaries + clamp >= 0 */
            __m256 r7 = _mm256_max_ps(
                _mm256_fmadd_ps(m_rr, r, _mm256_fmadd_ps(m_rg, g, _mm256_mul_ps(m_rb, b))), v_zero);
            __m256 g7 = _mm256_max_ps(
                _mm256_fmadd_ps(m_gr, r, _mm256_fmadd_ps(m_gg, g, _mm256_mul_ps(m_gb, b))), v_zero);
            __m256 b7 = _mm256_max_ps(
                _mm256_fmadd_ps(m_br, r, _mm256_fmadd_ps(m_bg, g, _mm256_mul_ps(m_bb, b))), v_zero);

            /* Branchless luminance compression: when light <= knee, safe_light = knee => gain = 1. */
            __m256 light =
                _mm256_fmadd_ps(l_r, r7, _mm256_fmadd_ps(l_g, g7, _mm256_mul_ps(l_b, b7)));
            __m256 safe_light = _mm256_max_ps(light, v_knee);
            __m256 xv = _mm256_mul_ps(_mm256_sub_ps(safe_light, v_knee), v_inv_span);
            __m256 yv = _mm256_mul_ps(_mm256_mul_ps(xv, _mm256_fmadd_ps(xv, v_inv_xp2, v_one)),
                                      vf_rcp_nr_avx2(_mm256_add_ps(v_one, xv)));
            __m256 comp = _mm256_fmadd_ps(v_span, _mm256_min_ps(yv, v_one), v_knee);
            __m256 gain = _mm256_mul_ps(comp, vf_rcp_nr_avx2(safe_light));

            r7 = _mm256_mul_ps(r7, gain);
            g7 = _mm256_mul_ps(g7, gain);
            b7 = _mm256_mul_ps(b7, gain);
            light = _mm256_mul_ps(light, gain);

            /* Branchless desaturation toward grey for channels > 1.0 */
            __m256 top = _mm256_max_ps(_mm256_max_ps(r7, g7), b7);
            __m256 over = _mm256_cmp_ps(top, v_one, _CMP_GT_OQ);
            __m256 denom = _mm256_max_ps(_mm256_sub_ps(top, light), v_eps);
            __m256 keep = _mm256_blendv_ps(
                v_one, _mm256_mul_ps(_mm256_sub_ps(v_one, light), vf_rcp_nr_avx2(denom)), over);

            r7 = _mm256_fmadd_ps(_mm256_sub_ps(r7, light), keep, light);
            g7 = _mm256_fmadd_ps(_mm256_sub_ps(g7, light), keep, light);
            b7 = _mm256_fmadd_ps(_mm256_sub_ps(b7, light), keep, light);

            __m256i ri = vf_oetf_avx2(r7);
            __m256i gi = vf_oetf_avx2(g7);
            __m256i bi = vf_oetf_avx2(b7);
            __m256i px = _mm256_or_si256(
                v_alpha, _mm256_or_si256(_mm256_slli_epi32(ri, 16),
                                         _mm256_or_si256(_mm256_slli_epi32(gi, 8), bi)));
            _mm256_storeu_si256((__m256i *)(out32 + x), px);
        }
        tone_map_tail(t, is_hlg, inv_xp2, gp, bp, rp, out, x, width);
    }
}
#endif

#if defined(__x86_64__) || defined(_M_X64) || defined(__SSE2__)
static void tone_map_rows_sse2(const struct vf_tables *t, int is_hlg, float inv_xp2,
                               const uint8_t *g_plane, const uint8_t *b_plane,
                               const uint8_t *r_plane, int plane_stride, uint8_t *dst_bgra,
                               int width, int y0, int y1) {
    const float *eotf = t->eotf;
    const float *hlg_gain = t->hlg_gain;
    const uint8_t *oetf = t->oetf;

    const __m128 v_zero = _mm_setzero_ps();
    const __m128 v_one = _mm_set1_ps(1.0f);
    const __m128 v_half = _mm_set1_ps(0.5f);
    const __m128 v_knee = _mm_set1_ps(0.55f);
    const __m128 v_span = _mm_set1_ps(1.0f - 0.55f);
    const __m128 v_inv_span = _mm_set1_ps(1.0f / (1.0f - 0.55f));
    const __m128 v_inv_xp2 = _mm_set1_ps(inv_xp2);
    const __m128 v_eps = _mm_set1_ps(1e-20f);
    const __m128 v_lut_max = _mm_set1_ps((float)(VF_OETF_SIZE - 1));

    const __m128 m_rr = _mm_set1_ps(1.6605f), m_rg = _mm_set1_ps(-0.5876f),
                 m_rb = _mm_set1_ps(-0.0728f);
    const __m128 m_gr = _mm_set1_ps(-0.1246f), m_gg = _mm_set1_ps(1.1329f),
                 m_gb = _mm_set1_ps(-0.0083f);
    const __m128 m_br = _mm_set1_ps(-0.0182f), m_bg = _mm_set1_ps(-0.1006f),
                 m_bb = _mm_set1_ps(1.1187f);

    const __m128 l_r = _mm_set1_ps(0.2126f), l_g = _mm_set1_ps(0.7152f),
                 l_b = _mm_set1_ps(0.0722f);
    const __m128 h_r = _mm_set1_ps(0.2627f), h_g = _mm_set1_ps(0.6780f),
                 h_b = _mm_set1_ps(0.0593f);

    for (int y = y0; y < y1; y++) {
        const uint16_t *gp = (const uint16_t *)(g_plane + (size_t)y * plane_stride);
        const uint16_t *bp = (const uint16_t *)(b_plane + (size_t)y * plane_stride);
        const uint16_t *rp = (const uint16_t *)(r_plane + (size_t)y * plane_stride);
        uint8_t *out = dst_bgra + (size_t)y * width * 4;
        uint32_t *out32 = (uint32_t *)out;

        int x = 0;
        for (; x + 4 <= width; x += 4) {
            __m128 r = _mm_set_ps(eotf[rp[x + 3] >> 4], eotf[rp[x + 2] >> 4],
                                  eotf[rp[x + 1] >> 4], eotf[rp[x] >> 4]);
            __m128 g = _mm_set_ps(eotf[gp[x + 3] >> 4], eotf[gp[x + 2] >> 4],
                                  eotf[gp[x + 1] >> 4], eotf[gp[x] >> 4]);
            __m128 b = _mm_set_ps(eotf[bp[x + 3] >> 4], eotf[bp[x + 2] >> 4],
                                  eotf[bp[x + 1] >> 4], eotf[bp[x] >> 4]);

            if (is_hlg) {
                __m128 luma = _mm_add_ps(
                    _mm_mul_ps(h_r, r),
                    _mm_add_ps(_mm_mul_ps(h_g, g), _mm_mul_ps(h_b, b)));
                luma = _mm_min_ps(_mm_max_ps(luma, v_zero), v_one);
                __m128i hi =
                    _mm_cvttps_epi32(_mm_add_ps(_mm_mul_ps(_mm_sqrt_ps(luma), v_lut_max), v_half));
                int32_t idx[4];
                _mm_storeu_si128((__m128i *)idx, hi);
                __m128 hgain = _mm_set_ps(hlg_gain[idx[3]], hlg_gain[idx[2]],
                                          hlg_gain[idx[1]], hlg_gain[idx[0]]);
                r = _mm_mul_ps(r, hgain);
                g = _mm_mul_ps(g, hgain);
                b = _mm_mul_ps(b, hgain);
            }

            __m128 r7 = _mm_max_ps(
                _mm_add_ps(_mm_mul_ps(m_rr, r), _mm_add_ps(_mm_mul_ps(m_rg, g), _mm_mul_ps(m_rb, b))),
                v_zero);
            __m128 g7 = _mm_max_ps(
                _mm_add_ps(_mm_mul_ps(m_gr, r), _mm_add_ps(_mm_mul_ps(m_gg, g), _mm_mul_ps(m_gb, b))),
                v_zero);
            __m128 b7 = _mm_max_ps(
                _mm_add_ps(_mm_mul_ps(m_br, r), _mm_add_ps(_mm_mul_ps(m_bg, g), _mm_mul_ps(m_bb, b))),
                v_zero);

            __m128 light = _mm_add_ps(_mm_mul_ps(l_r, r7),
                                      _mm_add_ps(_mm_mul_ps(l_g, g7), _mm_mul_ps(l_b, b7)));
            __m128 safe_light = _mm_max_ps(light, v_knee);
            __m128 xv = _mm_mul_ps(_mm_sub_ps(safe_light, v_knee), v_inv_span);
            __m128 yv = _mm_div_ps(
                _mm_mul_ps(xv, _mm_add_ps(v_one, _mm_mul_ps(xv, v_inv_xp2))),
                _mm_add_ps(v_one, xv));
            __m128 comp = _mm_add_ps(v_knee, _mm_mul_ps(v_span, _mm_min_ps(yv, v_one)));
            __m128 gain = _mm_div_ps(comp, safe_light);

            r7 = _mm_mul_ps(r7, gain);
            g7 = _mm_mul_ps(g7, gain);
            b7 = _mm_mul_ps(b7, gain);
            light = _mm_mul_ps(light, gain);

            __m128 top = _mm_max_ps(_mm_max_ps(r7, g7), b7);
            __m128 over = _mm_cmpgt_ps(top, v_one);
            __m128 denom = _mm_max_ps(_mm_sub_ps(top, light), v_eps);
            __m128 k_sat = _mm_div_ps(_mm_sub_ps(v_one, light), denom);
            __m128 keep = _mm_or_ps(_mm_and_ps(over, k_sat), _mm_andnot_ps(over, v_one));

            r7 = _mm_add_ps(light, _mm_mul_ps(_mm_sub_ps(r7, light), keep));
            g7 = _mm_add_ps(light, _mm_mul_ps(_mm_sub_ps(g7, light), keep));
            b7 = _mm_add_ps(light, _mm_mul_ps(_mm_sub_ps(b7, light), keep));

            r7 = _mm_min_ps(_mm_max_ps(r7, v_zero), v_one);
            g7 = _mm_min_ps(_mm_max_ps(g7, v_zero), v_one);
            b7 = _mm_min_ps(_mm_max_ps(b7, v_zero), v_one);

            __m128i ro =
                _mm_cvttps_epi32(_mm_add_ps(_mm_mul_ps(_mm_sqrt_ps(r7), v_lut_max), v_half));
            __m128i go =
                _mm_cvttps_epi32(_mm_add_ps(_mm_mul_ps(_mm_sqrt_ps(g7), v_lut_max), v_half));
            __m128i bo =
                _mm_cvttps_epi32(_mm_add_ps(_mm_mul_ps(_mm_sqrt_ps(b7), v_lut_max), v_half));

            int32_t ri[4], gi[4], bi[4];
            _mm_storeu_si128((__m128i *)ri, ro);
            _mm_storeu_si128((__m128i *)gi, go);
            _mm_storeu_si128((__m128i *)bi, bo);

            for (int k = 0; k < 4; k++) {
                out32[x + k] = 0xFF000000u | ((uint32_t)oetf[ri[k]] << 16) |
                               ((uint32_t)oetf[gi[k]] << 8) | (uint32_t)oetf[bi[k]];
            }
        }
        tone_map_tail(t, is_hlg, inv_xp2, gp, bp, rp, out, x, width);
    }
}
#elif defined(__aarch64__) || defined(_M_ARM64)
static inline float32x4_t vf_log2_neon(float32x4_t x) {
    int32x4_t xi = vreinterpretq_s32_f32(x);
    float32x4_t e = vcvtq_f32_s32(vsubq_s32(vshrq_n_s32(xi, 23), vdupq_n_s32(127)));
    float32x4_t m = vreinterpretq_f32_s32(
        vorrq_s32(vandq_s32(xi, vdupq_n_s32(0x007FFFFF)), vdupq_n_s32(0x3F800000)));
    float32x4_t p = vdupq_n_f32(-0.081615807f);
    p = vfmaq_f32(vdupq_n_f32(0.64514225f), p, m);
    p = vfmaq_f32(vdupq_n_f32(-2.1206749f), p, m);
    p = vfmaq_f32(vdupq_n_f32(4.0700908f), p, m);
    p = vfmaq_f32(vdupq_n_f32(-2.5128546f), p, m);
    return vaddq_f32(e, p);
}

static inline float32x4_t vf_exp2_neon(float32x4_t y) {
    float32x4_t fl = vrndmq_f32(y);
    float32x4_t f = vsubq_f32(y, fl);
    int32x4_t fli = vcvtq_s32_f32(fl);
    float32x4_t pow2_e =
        vreinterpretq_f32_s32(vshlq_n_s32(vaddq_s32(fli, vdupq_n_s32(127)), 23));
    float32x4_t q = vdupq_n_f32(0.07944154f);
    q = vfmaq_f32(vdupq_n_f32(0.22741128f), q, f);
    q = vfmaq_f32(vdupq_n_f32(0.69314718f), q, f);
    q = vfmaq_f32(vdupq_n_f32(1.0f), q, f);
    return vmulq_f32(pow2_e, q);
}

static inline uint32x4_t vf_oetf_neon(float32x4_t x) {
    const float32x4_t v_zero = vdupq_n_f32(0.0f);
    const float32x4_t v_one = vdupq_n_f32(1.0f);
    const float32x4_t v_min = vdupq_n_f32(1e-10f);
    uint32x4_t pos = vcgtq_f32(x, v_zero);
    x = vminq_f32(vmaxq_f32(x, v_min), v_one);
    float32x4_t res = vf_exp2_neon(vmulq_f32(vf_log2_neon(x), vdupq_n_f32(1.0f / 2.4f)));
    res = vminq_f32(vmaxq_f32(vbslq_f32(pos, res, v_zero), v_zero), v_one);
    return vcvtnq_u32_f32(vmulq_f32(res, vdupq_n_f32(255.0f)));
}

static void tone_map_rows_neon(const struct vf_tables *t, int is_hlg, float inv_xp2,
                               const uint8_t *g_plane, const uint8_t *b_plane,
                               const uint8_t *r_plane, int plane_stride, uint8_t *dst_bgra,
                               int width, int y0, int y1) {
    const float *eotf = t->eotf;

    const float32x4_t v_zero = vdupq_n_f32(0.0f);
    const float32x4_t v_one = vdupq_n_f32(1.0f);
    const float32x4_t v_min = vdupq_n_f32(1e-10f);
    const float32x4_t v_knee = vdupq_n_f32(0.55f);
    const float32x4_t v_span = vdupq_n_f32(1.0f - 0.55f);
    const float32x4_t v_inv_span = vdupq_n_f32(1.0f / (1.0f - 0.55f));
    const float32x4_t v_inv_xp2 = vdupq_n_f32(inv_xp2);
    const float32x4_t v_eps = vdupq_n_f32(1e-20f);
    const float32x4_t v_hlg_scale = vdupq_n_f32(1000.0f / VF_WHITE_NITS);
    const float32x4_t v_hlg_exp = vdupq_n_f32(0.2f);
    const uint32x4_t v_alpha = vdupq_n_u32(0xFF000000u);

    const float32x4_t m_rr = vdupq_n_f32(1.6605f), m_rg = vdupq_n_f32(-0.5876f),
                      m_rb = vdupq_n_f32(-0.0728f);
    const float32x4_t m_gr = vdupq_n_f32(-0.1246f), m_gg = vdupq_n_f32(1.1329f),
                      m_gb = vdupq_n_f32(-0.0083f);
    const float32x4_t m_br = vdupq_n_f32(-0.0182f), m_bg = vdupq_n_f32(-0.1006f),
                      m_bb = vdupq_n_f32(1.1187f);

    const float32x4_t l_r = vdupq_n_f32(0.2126f), l_g = vdupq_n_f32(0.7152f),
                      l_b = vdupq_n_f32(0.0722f);
    const float32x4_t h_r = vdupq_n_f32(0.2627f), h_g = vdupq_n_f32(0.6780f),
                      h_b = vdupq_n_f32(0.0593f);

    for (int y = y0; y < y1; y++) {
        const uint16_t *gp = (const uint16_t *)(g_plane + (size_t)y * plane_stride);
        const uint16_t *bp = (const uint16_t *)(b_plane + (size_t)y * plane_stride);
        const uint16_t *rp = (const uint16_t *)(r_plane + (size_t)y * plane_stride);
        uint8_t *out = dst_bgra + (size_t)y * width * 4;
        uint32_t *out32 = (uint32_t *)out;

        int x = 0;
        for (; x + 4 <= width; x += 4) {
            float ra[4] = {eotf[rp[x] >> 4], eotf[rp[x + 1] >> 4], eotf[rp[x + 2] >> 4],
                           eotf[rp[x + 3] >> 4]};
            float ga[4] = {eotf[gp[x] >> 4], eotf[gp[x + 1] >> 4], eotf[gp[x + 2] >> 4],
                           eotf[gp[x + 3] >> 4]};
            float ba[4] = {eotf[bp[x] >> 4], eotf[bp[x + 1] >> 4], eotf[bp[x + 2] >> 4],
                           eotf[bp[x + 3] >> 4]};
            float32x4_t r = vld1q_f32(ra);
            float32x4_t g = vld1q_f32(ga);
            float32x4_t b = vld1q_f32(ba);

            if (is_hlg) {
                float32x4_t luma = vfmaq_f32(vfmaq_f32(vmulq_f32(h_b, b), h_g, g), h_r, r);
                uint32x4_t pos = vcgtq_f32(luma, v_zero);
                luma = vminq_f32(vmaxq_f32(luma, v_min), v_one);
                float32x4_t hgain = vbslq_f32(
                    pos, vmulq_f32(vf_exp2_neon(vmulq_f32(vf_log2_neon(luma), v_hlg_exp)), v_hlg_scale),
                    v_zero);
                r = vmulq_f32(r, hgain);
                g = vmulq_f32(g, hgain);
                b = vmulq_f32(b, hgain);
            }

            float32x4_t r7 = vmaxq_f32(vfmaq_f32(vfmaq_f32(vmulq_f32(m_rb, b), m_rg, g), m_rr, r),
                                       v_zero);
            float32x4_t g7 = vmaxq_f32(vfmaq_f32(vfmaq_f32(vmulq_f32(m_gb, b), m_gg, g), m_gr, r),
                                       v_zero);
            float32x4_t b7 = vmaxq_f32(vfmaq_f32(vfmaq_f32(vmulq_f32(m_bb, b), m_bg, g), m_br, r),
                                       v_zero);

            float32x4_t light = vfmaq_f32(vfmaq_f32(vmulq_f32(l_b, b7), l_g, g7), l_r, r7);
            float32x4_t safe_light = vmaxq_f32(light, v_knee);
            float32x4_t xv = vmulq_f32(vsubq_f32(safe_light, v_knee), v_inv_span);
            float32x4_t yv = vdivq_f32(vmulq_f32(xv, vfmaq_f32(v_one, xv, v_inv_xp2)),
                                       vaddq_f32(v_one, xv));
            float32x4_t comp = vfmaq_f32(v_knee, v_span, vminq_f32(yv, v_one));
            float32x4_t gain = vdivq_f32(comp, safe_light);

            r7 = vmulq_f32(r7, gain);
            g7 = vmulq_f32(g7, gain);
            b7 = vmulq_f32(b7, gain);
            light = vmulq_f32(light, gain);

            float32x4_t top = vmaxq_f32(vmaxq_f32(r7, g7), b7);
            uint32x4_t over = vcgtq_f32(top, v_one);
            float32x4_t denom = vmaxq_f32(vsubq_f32(top, light), v_eps);
            float32x4_t keep = vbslq_f32(over, vdivq_f32(vsubq_f32(v_one, light), denom), v_one);

            r7 = vfmaq_f32(light, vsubq_f32(r7, light), keep);
            g7 = vfmaq_f32(light, vsubq_f32(g7, light), keep);
            b7 = vfmaq_f32(light, vsubq_f32(b7, light), keep);

            uint32x4_t ri = vf_oetf_neon(r7);
            uint32x4_t gi = vf_oetf_neon(g7);
            uint32x4_t bi = vf_oetf_neon(b7);
            uint32x4_t px = vorrq_u32(
                v_alpha, vorrq_u32(vshlq_n_u32(ri, 16), vorrq_u32(vshlq_n_u32(gi, 8), bi)));
            vst1q_u32(out32 + x, px);
        }
        tone_map_tail(t, is_hlg, inv_xp2, gp, bp, rp, out, x, width);
    }
}
#endif

static void tone_map_rows_dispatch(const struct vf_tables *t, int is_hlg, float inv_xp2,
                                   const uint8_t *g_plane, const uint8_t *b_plane,
                                   const uint8_t *r_plane, int plane_stride, uint8_t *dst_bgra,
                                   int width, int y0, int y1) {
#if (defined(__x86_64__) || defined(_M_X64)) && (defined(__GNUC__) || defined(__clang__))
    int flags = av_get_cpu_flags();
    if ((flags & (AV_CPU_FLAG_AVX2 | AV_CPU_FLAG_FMA3)) ==
        (AV_CPU_FLAG_AVX2 | AV_CPU_FLAG_FMA3)) {
        tone_map_rows_avx2(t, is_hlg, inv_xp2, g_plane, b_plane, r_plane, plane_stride, dst_bgra,
                           width, y0, y1);
        return;
    }
#endif
#if defined(__x86_64__) || defined(_M_X64) || defined(__SSE2__)
    tone_map_rows_sse2(t, is_hlg, inv_xp2, g_plane, b_plane, r_plane, plane_stride, dst_bgra, width,
                       y0, y1);
#elif defined(__aarch64__) || defined(_M_ARM64)
    tone_map_rows_neon(t, is_hlg, inv_xp2, g_plane, b_plane, r_plane, plane_stride, dst_bgra, width,
                       y0, y1);
#else
    for (int y = y0; y < y1; y++) {
        const uint16_t *gp = (const uint16_t *)(g_plane + (size_t)y * plane_stride);
        const uint16_t *bp = (const uint16_t *)(b_plane + (size_t)y * plane_stride);
        const uint16_t *rp = (const uint16_t *)(r_plane + (size_t)y * plane_stride);
        uint8_t *out = dst_bgra + (size_t)y * width * 4;
        tone_map_tail(t, is_hlg, inv_xp2, gp, bp, rp, out, 0, width);
    }
#endif
}

struct vf_parallel_slice {
    void (*fn)(void *ctx, int y0, int y1);
    void *ctx;
    int y0, y1;
};

#if defined(_WIN32)
static unsigned __stdcall vf_parallel_worker(void *arg) {
    const struct vf_parallel_slice *s = arg;
    s->fn(s->ctx, s->y0, s->y1);
    return 0;
}
#else
static void *vf_parallel_worker(void *arg) {
    const struct vf_parallel_slice *s = arg;
    s->fn(s->ctx, s->y0, s->y1);
    return NULL;
}
#endif

static void vf_parallel_rows(int height, int min_rows_per_worker, int total_pixels, int threshold,
                             void (*fn)(void *ctx, int y0, int y1), void *ctx) {
    int workers = total_pixels >= threshold ? vf_worker_count() : 1;
    if (workers > height / min_rows_per_worker)
        workers = height / min_rows_per_worker;
    if (workers <= 1) {
        fn(ctx, 0, height);
        return;
    }

    struct vf_parallel_slice slices[VF_MAX_THREADS];
#if defined(_WIN32)
    HANDLE handles[VF_MAX_THREADS];
#else
    pthread_t handles[VF_MAX_THREADS];
#endif
    int launched[VF_MAX_THREADS] = {0};

    for (int i = 0; i < workers; i++) {
        slices[i] = (struct vf_parallel_slice){
            .fn = fn,
            .ctx = ctx,
            .y0 = (int)((int64_t)height * i / workers),
            .y1 = (int)((int64_t)height * (i + 1) / workers),
        };
    }
    for (int i = 1; i < workers; i++) {
#if defined(_WIN32)
        uintptr_t h = _beginthreadex(NULL, 0, vf_parallel_worker, &slices[i], 0, NULL);
        if (h != 0) {
            handles[i] = (HANDLE)h;
            launched[i] = 1;
        }
#else
        if (pthread_create(&handles[i], NULL, vf_parallel_worker, &slices[i]) == 0)
            launched[i] = 1;
#endif
    }
    fn(ctx, slices[0].y0, slices[0].y1);
    for (int i = 1; i < workers; i++) {
        if (launched[i]) {
#if defined(_WIN32)
            WaitForSingleObject(handles[i], INFINITE);
            CloseHandle(handles[i]);
#else
            pthread_join(handles[i], NULL);
#endif
        } else {
            fn(ctx, slices[i].y0, slices[i].y1);
        }
    }
}

struct tone_map_ctx {
    const struct vf_tables *tables;
    int is_hlg;
    float inv_xp2;
    const uint8_t *g_plane, *b_plane, *r_plane;
    int plane_stride;
    uint8_t *dst_bgra;
    int width;
};

static void tone_map_slice(void *arg, int y0, int y1) {
    const struct tone_map_ctx *ctx = arg;
    tone_map_rows_dispatch(ctx->tables, ctx->is_hlg, ctx->inv_xp2, ctx->g_plane, ctx->b_plane,
                           ctx->r_plane, ctx->plane_stride, ctx->dst_bgra, ctx->width, y0, y1);
}

static void tone_map(const struct vf_converter *c, const struct vf_color *color, int width,
                     int height, const uint8_t *g_plane, const uint8_t *b_plane,
                     const uint8_t *r_plane, int plane_stride) {
    float peak = (color->hdr == VF_PQ ? color->peak_nits : 1000.0f) / VF_WHITE_NITS;
    struct tone_map_ctx ctx = {
        .tables = c->tables,
        .is_hlg = color->hdr == VF_HLG,
        .inv_xp2 = compress_inv_xp2(peak),
        .g_plane = g_plane,
        .b_plane = b_plane,
        .r_plane = r_plane,
        .plane_stride = plane_stride,
        .dst_bgra = c->scaled,
        .width = width,
    };
    vf_parallel_rows(height, 16, width * height, VF_TONEMAP_THREAD_PIXELS, tone_map_slice, &ctx);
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

struct yuv10_tm_ctx {
    const struct vf_tables *tables;
    int is_hlg;
    int is_p010;
    int full_range;
    float inv_xp2;
    const uint8_t *y_plane, *u_plane, *v_plane;
    int y_stride, u_stride, v_stride;
    uint8_t *dst_bgra;
    int width, height;
};

#if (defined(__x86_64__) || defined(_M_X64)) && (defined(__GNUC__) || defined(__clang__))
__attribute__((target("avx2,fma"))) static void
yuv10_tone_map_rows_avx2(const struct yuv10_tm_ctx *ctx, int y0, int y1) {
    const float *eotf = ctx->tables->eotf;
    const int width = ctx->width;
    const int is_hlg = ctx->is_hlg;
    const int is_p010 = ctx->is_p010;
    const int shift = is_p010 ? 6 : 0;

    const float y_off = ctx->full_range ? 0.0f : 64.0f;
    const float y_scale = ctx->full_range ? (1.0f / 1023.0f) : (1.0f / 876.0f);
    const float c_scale = ctx->full_range ? (1.0f / 1023.0f) : (1.0f / 896.0f);

    const __m256 v_y_off = _mm256_set1_ps(y_off);
    const __m256 v_y_scale = _mm256_set1_ps(y_scale);
    const __m256 v_c_off = _mm256_set1_ps(512.0f);
    const __m256 v_c_scale = _mm256_set1_ps(c_scale);
    const __m256 v_cr_r = _mm256_set1_ps(1.4746f);
    const __m256 v_cb_g = _mm256_set1_ps(-0.1645531268f);
    const __m256 v_cr_g = _mm256_set1_ps(-0.5713531268f);
    const __m256 v_cb_b = _mm256_set1_ps(1.8814f);
    const __m256 v_4095 = _mm256_set1_ps((float)(VF_EOTF_SIZE - 1));

    const __m256 v_zero = _mm256_setzero_ps();
    const __m256 v_one = _mm256_set1_ps(1.0f);
    const __m256 v_min = _mm256_set1_ps(1e-10f);
    const __m256 v_knee = _mm256_set1_ps(0.55f);
    const __m256 v_span = _mm256_set1_ps(1.0f - 0.55f);
    const __m256 v_inv_span = _mm256_set1_ps(1.0f / (1.0f - 0.55f));
    const __m256 v_inv_xp2 = _mm256_set1_ps(ctx->inv_xp2);
    const __m256 v_eps = _mm256_set1_ps(1e-20f);
    const __m256 v_hlg_scale = _mm256_set1_ps(1000.0f / VF_WHITE_NITS);
    const __m256 v_hlg_exp = _mm256_set1_ps(0.2f);
    const __m256i v_alpha = _mm256_set1_epi32((int)0xFF000000u);

    const __m256 m_rr = _mm256_set1_ps(1.6605f), m_rg = _mm256_set1_ps(-0.5876f),
                 m_rb = _mm256_set1_ps(-0.0728f);
    const __m256 m_gr = _mm256_set1_ps(-0.1246f), m_gg = _mm256_set1_ps(1.1329f),
                 m_gb = _mm256_set1_ps(-0.0083f);
    const __m256 m_br = _mm256_set1_ps(-0.0182f), m_bg = _mm256_set1_ps(-0.1006f),
                 m_bb = _mm256_set1_ps(1.1187f);
    const __m256 l_r = _mm256_set1_ps(0.2126f), l_g = _mm256_set1_ps(0.7152f),
                 l_b = _mm256_set1_ps(0.0722f);
    const __m256 h_r = _mm256_set1_ps(0.2627f), h_g = _mm256_set1_ps(0.6780f),
                 h_b = _mm256_set1_ps(0.0593f);

    const __m256 v_w34 = _mm256_set1_ps(0.75f);
    const __m256 v_w14 = _mm256_set1_ps(0.25f);
    const __m256 v_half = _mm256_set1_ps(0.5f);
    const __m256i v_even_idx = _mm256_setr_epi32(0, 0, 1, 1, 2, 2, 3, 3);
    const __m256i v_next_idx = _mm256_setr_epi32(0, 1, 1, 2, 2, 3, 3, 4);
    const __m256i v_p010_u0 = _mm256_setr_epi32(0, 0, 2, 2, 4, 4, 6, 6);
    const __m256i v_p010_v0 = _mm256_setr_epi32(1, 1, 3, 3, 5, 5, 7, 7);
    const int cw = (width + 1) >> 1;
    const int ch = (ctx->height + 1) >> 1;

    for (int y = y0; y < y1; y++) {
        const uint16_t *yp = (const uint16_t *)(ctx->y_plane + (size_t)y * ctx->y_stride);
        const int cy0 = y >> 1;
        const int cy1 = (y & 1) ? (cy0 + 1 < ch ? cy0 + 1 : ch - 1) : (cy0 > 0 ? cy0 - 1 : 0);
        const uint16_t *up0 = (const uint16_t *)(ctx->u_plane + (size_t)cy0 * ctx->u_stride);
        const uint16_t *up1 = (const uint16_t *)(ctx->u_plane + (size_t)cy1 * ctx->u_stride);
        const uint16_t *vp0 =
            is_p010 ? NULL : (const uint16_t *)(ctx->v_plane + (size_t)cy0 * ctx->v_stride);
        const uint16_t *vp1 =
            is_p010 ? NULL : (const uint16_t *)(ctx->v_plane + (size_t)cy1 * ctx->v_stride);
        uint32_t *out32 = (uint32_t *)(ctx->dst_bgra + (size_t)y * width * 4);

        int x = 0;
        /* Ensure 16-byte chroma loads (8 uint16s = 8 samples for YUV420P10,
         * or 4 UV pairs for P010) stay strictly within the chroma row. */
        int simd_end = is_p010 ? (cw >= 4 ? (cw - 4) * 2 + 8 : 0)
                               : (cw >= 8 ? (cw - 8) * 2 + 8 : 0);
        if (simd_end > width)
            simd_end = width;
        for (; x + 8 <= simd_end; x += 8) {
            __m128i y16 = _mm_loadu_si128((const __m128i *)(yp + x));
            __m256i yi = _mm256_cvtepu16_epi32(y16);
            if (is_p010)
                yi = _mm256_srli_epi32(yi, 6);
            __m256 yf = _mm256_mul_ps(_mm256_sub_ps(_mm256_cvtepi32_ps(yi), v_y_off), v_y_scale);

            int cx = x >> 1;
            __m256 uf, vf;
            if (is_p010) {
                /* P010: interleaved U, V uint16 pairs in plane 1, top 10 bits. */
                __m256i uv0 = _mm256_cvtepu16_epi32(_mm_loadu_si128((const __m128i *)(up0 + cx * 2)));
                __m256i uv1 = _mm256_cvtepu16_epi32(_mm_loadu_si128((const __m128i *)(up1 + cx * 2)));
                __m256 u0 = _mm256_cvtepi32_ps(
                    _mm256_srli_epi32(_mm256_permutevar8x32_epi32(uv0, v_p010_u0), 6));
                __m256 u1 = _mm256_cvtepi32_ps(
                    _mm256_srli_epi32(_mm256_permutevar8x32_epi32(uv1, v_p010_u0), 6));
                __m256 v0 = _mm256_cvtepi32_ps(
                    _mm256_srli_epi32(_mm256_permutevar8x32_epi32(uv0, v_p010_v0), 6));
                __m256 v1 = _mm256_cvtepi32_ps(
                    _mm256_srli_epi32(_mm256_permutevar8x32_epi32(uv1, v_p010_v0), 6));
                uf = _mm256_fmadd_ps(v_w34, u0, _mm256_mul_ps(v_w14, u1));
                vf = _mm256_fmadd_ps(v_w34, v0, _mm256_mul_ps(v_w14, v1));
            } else {
                /* Load 5 chroma samples (cx..cx+4) from both rows for full 2D bilinear upsampling. */
                __m128i u0_16 = _mm_loadu_si128((const __m128i *)(up0 + cx));
                __m128i u1_16 = _mm_loadu_si128((const __m128i *)(up1 + cx));
                __m128i v0_16 = _mm_loadu_si128((const __m128i *)(vp0 + cx));
                __m128i v1_16 = _mm_loadu_si128((const __m128i *)(vp1 + cx));
                __m256 u0_f = _mm256_cvtepi32_ps(_mm256_cvtepu16_epi32(u0_16));
                __m256 u1_f = _mm256_cvtepi32_ps(_mm256_cvtepu16_epi32(u1_16));
                __m256 v0_f = _mm256_cvtepi32_ps(_mm256_cvtepu16_epi32(v0_16));
                __m256 v1_f = _mm256_cvtepi32_ps(_mm256_cvtepu16_epi32(v1_16));
                __m256 uv_vert = _mm256_fmadd_ps(v_w34, u0_f, _mm256_mul_ps(v_w14, u1_f));
                __m256 vv_vert = _mm256_fmadd_ps(v_w34, v0_f, _mm256_mul_ps(v_w14, v1_f));
                /* Horizontal: even pixels = c[i], odd pixels = 0.5*(c[i] + c[i+1]). */
                __m256 ua = _mm256_permutevar8x32_ps(uv_vert, v_even_idx);
                __m256 ub = _mm256_permutevar8x32_ps(uv_vert, v_next_idx);
                __m256 va = _mm256_permutevar8x32_ps(vv_vert, v_even_idx);
                __m256 vb = _mm256_permutevar8x32_ps(vv_vert, v_next_idx);
                uf = _mm256_mul_ps(_mm256_add_ps(ua, ub), v_half);
                vf = _mm256_mul_ps(_mm256_add_ps(va, vb), v_half);
            }
            __m256 cb = _mm256_mul_ps(_mm256_sub_ps(uf, v_c_off), v_c_scale);
            __m256 cr = _mm256_mul_ps(_mm256_sub_ps(vf, v_c_off), v_c_scale);

            __m256 rp = _mm256_min_ps(_mm256_max_ps(_mm256_fmadd_ps(v_cr_r, cr, yf), v_zero), v_one);
            __m256 gp = _mm256_min_ps(
                _mm256_max_ps(_mm256_fmadd_ps(v_cr_g, cr, _mm256_fmadd_ps(v_cb_g, cb, yf)), v_zero),
                v_one);
            __m256 bp = _mm256_min_ps(_mm256_max_ps(_mm256_fmadd_ps(v_cb_b, cb, yf), v_zero), v_one);

            int32_t ri[8], gi[8], bi[8];
            _mm256_storeu_si256((__m256i *)ri, _mm256_cvtps_epi32(_mm256_mul_ps(rp, v_4095)));
            _mm256_storeu_si256((__m256i *)gi, _mm256_cvtps_epi32(_mm256_mul_ps(gp, v_4095)));
            _mm256_storeu_si256((__m256i *)bi, _mm256_cvtps_epi32(_mm256_mul_ps(bp, v_4095)));

            __m256 r = _mm256_set_ps(eotf[ri[7]], eotf[ri[6]], eotf[ri[5]], eotf[ri[4]],
                                     eotf[ri[3]], eotf[ri[2]], eotf[ri[1]], eotf[ri[0]]);
            __m256 g = _mm256_set_ps(eotf[gi[7]], eotf[gi[6]], eotf[gi[5]], eotf[gi[4]],
                                     eotf[gi[3]], eotf[gi[2]], eotf[gi[1]], eotf[gi[0]]);
            __m256 b = _mm256_set_ps(eotf[bi[7]], eotf[bi[6]], eotf[bi[5]], eotf[bi[4]],
                                     eotf[bi[3]], eotf[bi[2]], eotf[bi[1]], eotf[bi[0]]);

            if (is_hlg) {
                __m256 luma =
                    _mm256_fmadd_ps(h_r, r, _mm256_fmadd_ps(h_g, g, _mm256_mul_ps(h_b, b)));
                __m256 pos = _mm256_cmp_ps(luma, v_zero, _CMP_GT_OQ);
                luma = _mm256_min_ps(_mm256_max_ps(luma, v_min), v_one);
                __m256 hgain = _mm256_and_ps(
                    _mm256_mul_ps(vf_exp2_avx2(_mm256_mul_ps(vf_log2_avx2(luma), v_hlg_exp)),
                                  v_hlg_scale),
                    pos);
                r = _mm256_mul_ps(r, hgain);
                g = _mm256_mul_ps(g, hgain);
                b = _mm256_mul_ps(b, hgain);
            }

            __m256 r7 = _mm256_max_ps(
                _mm256_fmadd_ps(m_rr, r, _mm256_fmadd_ps(m_rg, g, _mm256_mul_ps(m_rb, b))), v_zero);
            __m256 g7 = _mm256_max_ps(
                _mm256_fmadd_ps(m_gr, r, _mm256_fmadd_ps(m_gg, g, _mm256_mul_ps(m_gb, b))), v_zero);
            __m256 b7 = _mm256_max_ps(
                _mm256_fmadd_ps(m_br, r, _mm256_fmadd_ps(m_bg, g, _mm256_mul_ps(m_bb, b))), v_zero);

            __m256 light =
                _mm256_fmadd_ps(l_r, r7, _mm256_fmadd_ps(l_g, g7, _mm256_mul_ps(l_b, b7)));
            __m256 safe_light = _mm256_max_ps(light, v_knee);
            __m256 xv = _mm256_mul_ps(_mm256_sub_ps(safe_light, v_knee), v_inv_span);
            __m256 yv = _mm256_mul_ps(_mm256_mul_ps(xv, _mm256_fmadd_ps(xv, v_inv_xp2, v_one)),
                                      vf_rcp_nr_avx2(_mm256_add_ps(v_one, xv)));
            __m256 comp = _mm256_fmadd_ps(v_span, _mm256_min_ps(yv, v_one), v_knee);
            __m256 gain = _mm256_mul_ps(comp, vf_rcp_nr_avx2(safe_light));

            r7 = _mm256_mul_ps(r7, gain);
            g7 = _mm256_mul_ps(g7, gain);
            b7 = _mm256_mul_ps(b7, gain);
            light = _mm256_mul_ps(light, gain);

            __m256 top = _mm256_max_ps(_mm256_max_ps(r7, g7), b7);
            __m256 over = _mm256_cmp_ps(top, v_one, _CMP_GT_OQ);
            __m256 denom = _mm256_max_ps(_mm256_sub_ps(top, light), v_eps);
            __m256 keep = _mm256_blendv_ps(
                v_one,
                _mm256_mul_ps(_mm256_max_ps(_mm256_sub_ps(v_one, light), v_zero),
                              vf_rcp_nr_avx2(denom)),
                over);

            r7 = _mm256_fmadd_ps(_mm256_sub_ps(r7, light), keep, light);
            g7 = _mm256_fmadd_ps(_mm256_sub_ps(g7, light), keep, light);
            b7 = _mm256_fmadd_ps(_mm256_sub_ps(b7, light), keep, light);

            __m256i ro = vf_oetf_avx2(r7);
            __m256i go = vf_oetf_avx2(g7);
            __m256i bo = vf_oetf_avx2(b7);
            __m256i px = _mm256_or_si256(
                v_alpha, _mm256_or_si256(_mm256_slli_epi32(ro, 16),
                                         _mm256_or_si256(_mm256_slli_epi32(go, 8), bo)));
            _mm256_storeu_si256((__m256i *)(out32 + x), px);
        }
        /* Scalar tail */
        for (; x < width; x++) {
            int cx0 = (x >> 1) < cw ? (x >> 1) : cw - 1;
            int cx1 = (x & 1) && (cx0 + 1 < cw) ? cx0 + 1 : cx0;
            float yf = ((float)(yp[x] >> shift) - y_off) * y_scale;
            float u00 = (float)((is_p010 ? up0[cx0 * 2] : up0[cx0]) >> shift);
            float u01 = (float)((is_p010 ? up0[cx1 * 2] : up0[cx1]) >> shift);
            float u10 = (float)((is_p010 ? up1[cx0 * 2] : up1[cx0]) >> shift);
            float u11 = (float)((is_p010 ? up1[cx1 * 2] : up1[cx1]) >> shift);
            float v00 = (float)((is_p010 ? up0[cx0 * 2 + 1] : vp0[cx0]) >> shift);
            float v01 = (float)((is_p010 ? up0[cx1 * 2 + 1] : vp0[cx1]) >> shift);
            float v10 = (float)((is_p010 ? up1[cx0 * 2 + 1] : vp1[cx0]) >> shift);
            float v11 = (float)((is_p010 ? up1[cx1 * 2 + 1] : vp1[cx1]) >> shift);
            float u = 0.375f * (u00 + u01) + 0.125f * (u10 + u11);
            float v = 0.375f * (v00 + v01) + 0.125f * (v10 + v11);
            float cb = (u - 512.0f) * c_scale;
            float cr = (v - 512.0f) * c_scale;
            float rp = yf + 1.4746f * cr;
            float gp = yf - 0.1645531268f * cb - 0.5713531268f * cr;
            float bp = yf + 1.8814f * cb;
            rp = rp < 0.0f ? 0.0f : (rp > 1.0f ? 1.0f : rp);
            gp = gp < 0.0f ? 0.0f : (gp > 1.0f ? 1.0f : gp);
            bp = bp < 0.0f ? 0.0f : (bp > 1.0f ? 1.0f : bp);
            float r = eotf[(int)(rp * (VF_EOTF_SIZE - 1) + 0.5f)];
            float g = eotf[(int)(gp * (VF_EOTF_SIZE - 1) + 0.5f)];
            float b = eotf[(int)(bp * (VF_EOTF_SIZE - 1) + 0.5f)];
            if (is_hlg) {
                float luma = 0.2627f * r + 0.6780f * g + 0.0593f * b;
                if (luma > 0.0f) {
                    if (luma > 1.0f)
                        luma = 1.0f;
                    float hgain = ctx->tables->hlg_gain[(int)(sqrtf(luma) * (VF_EOTF_SIZE - 1) + 0.5f)];
                    r *= hgain;
                    g *= hgain;
                    b *= hgain;
                } else {
                    r = g = b = 0.0f;
                }
            }
            tone_map_pixel_scalar(ctx->tables, r, g, b, ctx->inv_xp2,
                                  (uint8_t *)(out32 + x));
        }
    }
}

static void yuv10_tone_map_slice(void *arg, int y0, int y1) {
    yuv10_tone_map_rows_avx2((const struct yuv10_tm_ctx *)arg, y0, y1);
}
#endif

static int try_fused_yuv10_hdr(struct vf_converter *c, const AVFrame *frame,
                               const struct vf_color *color, int width, int height) {
#if (defined(__x86_64__) || defined(_M_X64)) && (defined(__GNUC__) || defined(__clang__))
    if (frame->width != width || frame->height != height)
        return 0;
    if (frame->format != AV_PIX_FMT_YUV420P10LE && frame->format != AV_PIX_FMT_P010LE)
        return 0;
    if (color->matrix != AVCOL_SPC_BT2020_NCL && color->matrix != AVCOL_SPC_BT2020_CL)
        return 0;
    int flags = av_get_cpu_flags();
    if ((flags & (AV_CPU_FLAG_AVX2 | AV_CPU_FLAG_FMA3)) !=
        (AV_CPU_FLAG_AVX2 | AV_CPU_FLAG_FMA3))
        return 0;
    if (prepare_tables(c, color->hdr))
        return -1;
    float peak = (color->hdr == VF_PQ ? color->peak_nits : 1000.0f) / VF_WHITE_NITS;
    struct yuv10_tm_ctx ctx = {
        .tables = c->tables,
        .is_hlg = color->hdr == VF_HLG,
        .is_p010 = frame->format == AV_PIX_FMT_P010LE,
        .full_range = color->full_range,
        .inv_xp2 = compress_inv_xp2(peak),
        .y_plane = frame->data[0],
        .u_plane = frame->data[1],
        .v_plane = frame->data[2],
        .y_stride = frame->linesize[0],
        .u_stride = frame->linesize[1],
        .v_stride = frame->linesize[2],
        .dst_bgra = c->scaled,
        .width = width,
        .height = height,
    };
    vf_parallel_rows(height, 16, width * height, VF_TONEMAP_THREAD_PIXELS, yuv10_tone_map_slice,
                     &ctx);
    return 1;
#else
    (void)c;
    (void)frame;
    (void)color;
    (void)width;
    (void)height;
    return 0;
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
    if (color->luma_only) {
        int stride = (width * 2 + 63) & ~63;
        if (reserve(&c->wide, &c->wide_size, (size_t)stride * height + 64) ||
            prepare_tables(c, color->hdr) ||
            scale(c, frame, color, width, height, AV_PIX_FMT_GRAY16, c->wide, stride))
            return -1;
        tone_map_luma(c, color, width, height, stride);
        return 0;
    }
    int fused = try_fused_yuv10_hdr(c, frame, color, width, height);
    if (fused != 0)
        return fused > 0 ? 0 : -1;
    /* Planar GBRP16: faster in swscale than packed RGB48 and feeds SIMD directly. */
    int plane_stride = (width * 2 + 63) & ~63;
    size_t plane_bytes = (size_t)plane_stride * height;
    if (reserve(&c->wide, &c->wide_size, plane_bytes * 3 + 64) ||
        prepare_tables(c, color->hdr))
        return -1;
    uint8_t *g_plane = c->wide;
    uint8_t *b_plane = g_plane + plane_bytes;
    uint8_t *r_plane = b_plane + plane_bytes;
    uint8_t *planes[4] = {g_plane, b_plane, r_plane, NULL};
    int strides[4] = {plane_stride, plane_stride, plane_stride, 0};
    if (scale_planes(c, frame, color, width, height, AV_PIX_FMT_GBRP16, planes, strides))
        return -1;
    tone_map(c, color, width, height, g_plane, b_plane, r_plane, plane_stride);
    return 0;
}

static inline void copy_row_reverse(uint32_t *dst, const uint32_t *src, int width) {
    int x = 0;
#if defined(__x86_64__) || defined(_M_X64) || defined(__SSE2__)
    for (; x + 4 <= width; x += 4) {
        __m128i v = _mm_loadu_si128((const __m128i *)(src + width - 4 - x));
        v = _mm_shuffle_epi32(v, _MM_SHUFFLE(0, 1, 2, 3));
        _mm_storeu_si128((__m128i *)(dst + x), v);
    }
#elif defined(__aarch64__) || defined(_M_ARM64)
    for (; x + 4 <= width; x += 4) {
        uint32x4_t v = vld1q_u32(src + width - 4 - x);
        v = vrev64q_u32(v);
        v = vextq_u32(v, v, 2);
        vst1q_u32(dst + x, v);
    }
#endif
    for (; x < width; x++)
        dst[x] = src[width - 1 - x];
}

struct turn_ctx {
    const uint32_t *in;
    uint32_t *out;
    struct vf_geometry g;
    int out_width, out_height;
};

static void turn_slice(void *arg, int y0, int y1) {
    const struct turn_ctx *ctx = arg;
    const uint32_t *in = ctx->in;
    uint32_t *out = ctx->out;
    const struct vf_geometry *g = &ctx->g;
    const int out_width = ctx->out_width;

    if (g->transpose) {
        /* 32x32 cache-tiled transpose with 4x4 SIMD blocks keeps both source and
         * destination tiles inside L1d instead of thrashing on column strides. */
        const int tile = 32;
        const int sw = g->width, sh = g->height;
        for (int ty = y0; ty < y1; ty += tile) {
            int y_end = ty + tile < y1 ? ty + tile : y1;
            for (int tx = 0; tx < out_width; tx += tile) {
                int x_end = tx + tile < out_width ? tx + tile : out_width;
                int y = ty;
#if defined(__x86_64__) || defined(_M_X64) || defined(__SSE2__)
                for (; y + 4 <= y_end; y += 4) {
                    int x = tx;
                    for (; x + 4 <= x_end; x += 4) {
                        int u0 = g->flip_y ? sw - 4 - y : y;
                        int v0 = g->flip_x ? sh - 4 - x : x;
                        __m128 r0 = _mm_loadu_ps((const float *)(in + (size_t)v0 * sw + u0));
                        __m128 r1 = _mm_loadu_ps((const float *)(in + (size_t)(v0 + 1) * sw + u0));
                        __m128 r2 = _mm_loadu_ps((const float *)(in + (size_t)(v0 + 2) * sw + u0));
                        __m128 r3 = _mm_loadu_ps((const float *)(in + (size_t)(v0 + 3) * sw + u0));
                        _MM_TRANSPOSE4_PS(r0, r1, r2, r3);
                        if (g->flip_x) {
                            r0 = _mm_shuffle_ps(r0, r0, _MM_SHUFFLE(0, 1, 2, 3));
                            r1 = _mm_shuffle_ps(r1, r1, _MM_SHUFFLE(0, 1, 2, 3));
                            r2 = _mm_shuffle_ps(r2, r2, _MM_SHUFFLE(0, 1, 2, 3));
                            r3 = _mm_shuffle_ps(r3, r3, _MM_SHUFFLE(0, 1, 2, 3));
                        }
                        if (g->flip_y) {
                            _mm_storeu_ps((float *)(out + (size_t)y * out_width + x), r3);
                            _mm_storeu_ps((float *)(out + (size_t)(y + 1) * out_width + x), r2);
                            _mm_storeu_ps((float *)(out + (size_t)(y + 2) * out_width + x), r1);
                            _mm_storeu_ps((float *)(out + (size_t)(y + 3) * out_width + x), r0);
                        } else {
                            _mm_storeu_ps((float *)(out + (size_t)y * out_width + x), r0);
                            _mm_storeu_ps((float *)(out + (size_t)(y + 1) * out_width + x), r1);
                            _mm_storeu_ps((float *)(out + (size_t)(y + 2) * out_width + x), r2);
                            _mm_storeu_ps((float *)(out + (size_t)(y + 3) * out_width + x), r3);
                        }
                    }
                    for (; x < x_end; x++) {
                        int v = g->flip_x ? sh - 1 - x : x;
                        for (int dy = 0; dy < 4; dy++) {
                            int u = g->flip_y ? sw - 1 - (y + dy) : (y + dy);
                            out[(size_t)(y + dy) * out_width + x] = in[(size_t)v * sw + u];
                        }
                    }
                }
#elif defined(__aarch64__) || defined(_M_ARM64)
                for (; y + 4 <= y_end; y += 4) {
                    int x = tx;
                    for (; x + 4 <= x_end; x += 4) {
                        int u0 = g->flip_y ? sw - 4 - y : y;
                        int v0 = g->flip_x ? sh - 4 - x : x;
                        uint32x4_t r0 = vld1q_u32(in + (size_t)v0 * sw + u0);
                        uint32x4_t r1 = vld1q_u32(in + (size_t)(v0 + 1) * sw + u0);
                        uint32x4_t r2 = vld1q_u32(in + (size_t)(v0 + 2) * sw + u0);
                        uint32x4_t r3 = vld1q_u32(in + (size_t)(v0 + 3) * sw + u0);
                        uint32x4_t t0 = vtrn1q_u32(r0, r1);
                        uint32x4_t t1 = vtrn2q_u32(r0, r1);
                        uint32x4_t t2 = vtrn1q_u32(r2, r3);
                        uint32x4_t t3 = vtrn2q_u32(r2, r3);
                        uint32x4_t c0 = vcombine_u32(vget_low_u32(t0), vget_low_u32(t2));
                        uint32x4_t c1 = vcombine_u32(vget_low_u32(t1), vget_low_u32(t3));
                        uint32x4_t c2 = vcombine_u32(vget_high_u32(t0), vget_high_u32(t2));
                        uint32x4_t c3 = vcombine_u32(vget_high_u32(t1), vget_high_u32(t3));
                        if (g->flip_x) {
                            c0 = vextq_u32(vrev64q_u32(c0), vrev64q_u32(c0), 2);
                            c1 = vextq_u32(vrev64q_u32(c1), vrev64q_u32(c1), 2);
                            c2 = vextq_u32(vrev64q_u32(c2), vrev64q_u32(c2), 2);
                            c3 = vextq_u32(vrev64q_u32(c3), vrev64q_u32(c3), 2);
                        }
                        if (g->flip_y) {
                            vst1q_u32(out + (size_t)y * out_width + x, c3);
                            vst1q_u32(out + (size_t)(y + 1) * out_width + x, c2);
                            vst1q_u32(out + (size_t)(y + 2) * out_width + x, c1);
                            vst1q_u32(out + (size_t)(y + 3) * out_width + x, c0);
                        } else {
                            vst1q_u32(out + (size_t)y * out_width + x, c0);
                            vst1q_u32(out + (size_t)(y + 1) * out_width + x, c1);
                            vst1q_u32(out + (size_t)(y + 2) * out_width + x, c2);
                            vst1q_u32(out + (size_t)(y + 3) * out_width + x, c3);
                        }
                    }
                    for (; x < x_end; x++) {
                        int v = g->flip_x ? sh - 1 - x : x;
                        for (int dy = 0; dy < 4; dy++) {
                            int u = g->flip_y ? sw - 1 - (y + dy) : (y + dy);
                            out[(size_t)(y + dy) * out_width + x] = in[(size_t)v * sw + u];
                        }
                    }
                }
#endif
                for (; y < y_end; y++) {
                    int u = g->flip_y ? sw - 1 - y : y;
                    uint32_t *dst = out + (size_t)y * out_width;
                    if (g->flip_x) {
                        for (int x = tx; x < x_end; x++)
                            dst[x] = in[(size_t)(sh - 1 - x) * sw + u];
                    } else {
                        for (int x = tx; x < x_end; x++)
                            dst[x] = in[(size_t)x * sw + u];
                    }
                }
            }
        }
    } else {
        for (int y = y0; y < y1; y++) {
            int v = g->flip_y ? g->height - 1 - y : y;
            const uint32_t *src = in + (size_t)v * g->width;
            uint32_t *dst = out + (size_t)y * out_width;
            if (g->flip_x)
                copy_row_reverse(dst, src, out_width);
            else
                memcpy(dst, src, (size_t)out_width * 4);
        }
    }
}

/* Copies c->scaled into c->out, turned the way the stream asks. */
static void turn(const struct vf_converter *c, const struct vf_geometry *g, int out_width,
                 int out_height) {
    struct turn_ctx ctx = {
        .in = (const uint32_t *)c->scaled,
        .out = (uint32_t *)c->out,
        .g = *g,
        .out_width = out_width,
        .out_height = out_height,
    };
    vf_parallel_rows(out_height, 32, out_width * out_height, VF_TONEMAP_THREAD_PIXELS, turn_slice,
                     &ctx);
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
