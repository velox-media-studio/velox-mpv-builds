/* Turns a decoded frame into the small BGRA picture. */
#ifndef VELOX_FRAMES_PICTURE_H
#define VELOX_FRAMES_PICTURE_H

#include <stdint.h>

#include <libavcodec/codec_par.h>
#include <libavutil/frame.h>
#include <libswscale/swscale.h>

#include "velox_frames.h"

enum vf_hdr { VF_SDR, VF_PQ, VF_HLG };

struct vf_color {
    enum AVColorSpace matrix;
    int full_range;
    enum vf_hdr hdr;
    int luma_only; /* Dolby Vision without an HDR10 or SDR base layer */
    float peak_nits;
};

struct vf_geometry {
    int width, height;          /* scaled size before turning */
    int transpose, flip_x, flip_y; /* flips are in output coordinates */
};

struct vf_apple; /* VideoToolbox scaling state */

/* Zero-initialised by the caller; released with vf_converter_free. */
struct vf_converter {
    int longest_side;
    struct SwsContext *sws;
    struct SwsContext *sws_configured;
    int sws_src_w, sws_src_h;
    int sws_dst_w, sws_dst_h;
    enum AVPixelFormat sws_src_fmt, sws_dst_fmt;
    int sws_space;
    int sws_full_range;
    uint8_t *scaled; /* before turning */
    size_t scaled_size;
    uint8_t *wide; /* 16-bit intermediate for HDR */
    size_t wide_size;
    uint8_t *out;
    size_t out_size;
    struct vf_tables *tables;
    struct vf_apple *apple;
};

/* 0 on success. par and sar describe the stream the frame came from. */
int vf_convert(struct vf_converter *c, const AVFrame *frame, const AVCodecParameters *par,
               AVRational sar, velox_frames_picture *out);
void vf_converter_free(struct vf_converter *c);

/* True when the stream is Dolby Vision that only its own decoder can colour. */
int vf_needs_luma_only(const AVCodecParameters *par);

#ifdef __APPLE__
/* True when the current Apple device has a hardware AV1 decoder. */
int vf_apple_av1_hw_supported(void);
/* Scales and converts a VideoToolbox frame into c->scaled. With small set it
 * only scales, keeping the colours, and maps the result into that frame until
 * vf_apple_unmap. 0 on success. */
int vf_apple_transfer(struct vf_converter *c, const AVFrame *frame, const struct vf_color *color,
                      int width, int height, AVFrame *small);
void vf_apple_unmap(struct vf_apple *apple);
void vf_apple_free(struct vf_apple *apple);
#endif

#endif
