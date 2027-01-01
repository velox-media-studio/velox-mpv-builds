/* VideoToolbox scaling and colour conversion of hardware frames. */
#ifdef __APPLE__

#include "picture.h"

#include <string.h>

#include <VideoToolbox/VideoToolbox.h>
#include <libavutil/mem.h>

/* One session and its target: to BGRA in BT.709, or a plain shrink. */
struct vf_transfer {
    VTPixelTransferSessionRef session;
    CVPixelBufferRef target;
    int width, height;
    OSType format;
};

struct vf_apple {
    struct vf_transfer convert, shrink;
    CVPixelBufferRef mapped;
};

static int prepare(struct vf_transfer *t, int width, int height, OSType format) {
    if (!t->session) {
        if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &t->session) != noErr)
            return -1;
        int to_sdr = format == kCVPixelFormatType_32BGRA;
        VTSessionSetProperty(t->session, kVTPixelTransferPropertyKey_ScalingMode,
                             kVTScalingMode_CropSourceToCleanAperture);
        VTSessionSetProperty(t->session, kVTPixelTransferPropertyKey_DestinationColorPrimaries,
                             to_sdr ? kCVImageBufferColorPrimaries_ITU_R_709_2
                                    : kCVImageBufferColorPrimaries_ITU_R_2020);
        VTSessionSetProperty(t->session, kVTPixelTransferPropertyKey_DestinationTransferFunction,
                             to_sdr ? kCVImageBufferTransferFunction_ITU_R_709_2
                                    : kCVImageBufferTransferFunction_ITU_R_2100_HLG);
        if (!to_sdr)
            VTSessionSetProperty(t->session, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                 kCVImageBufferYCbCrMatrix_ITU_R_2020);
    }
    if (t->target && t->width == width && t->height == height && t->format == format)
        return 0;
    CVPixelBufferRelease(t->target);
    t->target = NULL;
    CFDictionaryRef surface =
        CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                           &kCFTypeDictionaryValueCallBacks);
    const void *key = kCVPixelBufferIOSurfacePropertiesKey;
    const void *value = surface;
    CFDictionaryRef attributes =
        CFDictionaryCreate(kCFAllocatorDefault, &key, &value, 1, &kCFTypeDictionaryKeyCallBacks,
                           &kCFTypeDictionaryValueCallBacks);
    CVReturn made = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attributes,
                                        &t->target);
    CFRelease(attributes);
    CFRelease(surface);
    if (made != kCVReturnSuccess) {
        t->target = NULL;
        return -1;
    }
    t->width = width;
    t->height = height;
    t->format = format;
    return 0;
}

/* Says what the source is, so that untagged video is read like the player does. */
static void tag(CVPixelBufferRef buffer, const struct vf_color *color) {
    CFStringRef matrix = color->matrix == AVCOL_SPC_BT709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2
                         : color->matrix == AVCOL_SPC_BT2020_NCL ||
                                 color->matrix == AVCOL_SPC_BT2020_CL
                             ? kCVImageBufferYCbCrMatrix_ITU_R_2020
                             : kCVImageBufferYCbCrMatrix_ITU_R_601_4;
    CFStringRef primaries = kCVImageBufferColorPrimaries_ITU_R_709_2;
    CFStringRef transfer = kCVImageBufferTransferFunction_ITU_R_709_2;
    if (color->hdr != VF_SDR) {
        primaries = kCVImageBufferColorPrimaries_ITU_R_2020;
        transfer = color->hdr == VF_PQ ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
                                       : kCVImageBufferTransferFunction_ITU_R_2100_HLG;
    }
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer,
                          kCVAttachmentMode_ShouldPropagate);
    /* A colour space or gamma attachment would win over the three above. */
    CVBufferRemoveAttachment(buffer, kCVImageBufferCGColorSpaceKey);
    CVBufferRemoveAttachment(buffer, kCVImageBufferICCProfileKey);
}

int vf_apple_av1_hw_supported(void) {
    /* 'av01' == kCMVideoCodecType_AV1 (named symbol requires macOS 14 / iOS 17 SDK). */
    return VTIsHardwareDecodeSupported((CMVideoCodecType)0x61763031u) ? 1 : 0;
}

int vf_apple_transfer(struct vf_converter *c, const AVFrame *frame, const struct vf_color *color,
                      int width, int height, AVFrame *small) {
    if (!c->apple && !(c->apple = av_mallocz(sizeof(*c->apple))))
        return -1;
    struct vf_apple *a = c->apple;
    struct vf_transfer *t = small ? &a->shrink : &a->convert;
    OSType format = !small ? kCVPixelFormatType_32BGRA
                    : color->full_range ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                                        : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    CVPixelBufferRef source = (CVPixelBufferRef)(void *)frame->data[3];
    /* 4:2:0 wants even sides. */
    if (!source || prepare(t, small ? (width + 1) & ~1 : width,
                           small ? (height + 1) & ~1 : height, format))
        return -1;
    tag(source, color);
    if (VTPixelTransferSessionTransferImage(t->session, source, t->target) != noErr)
        return -1;
    if (CVPixelBufferLockBaseAddress(t->target, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
        return -1;
    a->mapped = t->target;
    if (small) {
        small->format = AV_PIX_FMT_P010;
        small->width = t->width;
        small->height = t->height;
        for (int plane = 0; plane < 2; plane++) {
            small->data[plane] = CVPixelBufferGetBaseAddressOfPlane(t->target, plane);
            small->linesize[plane] = (int)CVPixelBufferGetBytesPerRowOfPlane(t->target, plane);
        }
        return 0;
    }
    const uint8_t *from = CVPixelBufferGetBaseAddress(t->target);
    size_t stride = CVPixelBufferGetBytesPerRow(t->target);
    for (int y = 0; y < height; y++) {
        const uint8_t *src = from + (size_t)y * stride;
        uint8_t *dst = c->scaled + (size_t)y * width * 4;
        memcpy(dst, src, (size_t)width * 4);
        for (int x = 0; x < width; x++)
            dst[(size_t)x * 4 + 3] = 255;
    }
    vf_apple_unmap(a);
    return 0;
}

void vf_apple_unmap(struct vf_apple *a) {
    if (a->mapped)
        CVPixelBufferUnlockBaseAddress(a->mapped, kCVPixelBufferLock_ReadOnly);
    a->mapped = NULL;
}

static void release(struct vf_transfer *t) {
    CVPixelBufferRelease(t->target);
    if (t->session) {
        VTPixelTransferSessionInvalidate(t->session);
        CFRelease(t->session);
    }
}

void vf_apple_free(struct vf_apple *a) {
    if (!a)
        return;
    release(&a->convert);
    release(&a->shrink);
    av_free(a);
}

#else
typedef int vf_picture_apple_is_empty;
#endif
