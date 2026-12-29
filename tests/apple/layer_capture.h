#ifndef VELOX_LAYER_CAPTURE_H
#define VELOX_LAYER_CAPTURE_H

#include <TargetConditionals.h>

#if TARGET_OS_IPHONE
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdint.h>

struct vlx_capture_shot {
    int w;
    int h;
    int stride;
    unsigned char *data;
};

static pthread_mutex_t vlx_capture_lock = PTHREAD_MUTEX_INITIALIZER;
static id vlx_presented_drawable = nil;
static id<MTLCommandQueue> vlx_capture_queue = nil;
static id<MTLBuffer> vlx_capture_buffer = nil;
static size_t vlx_capture_buffer_size = 0;

typedef void (*vlx_present_imp)(id, SEL);
typedef void (*vlx_present_time_imp)(id, SEL, CFTimeInterval);
static vlx_present_imp vlx_orig_present = NULL;
static vlx_present_time_imp vlx_orig_present_time = NULL;

/* MoltenVK's screenshot path allocates a host-visible buffer with
 * newBufferWithBytesNoCopy, which aborts in MTLSimDevice on current
 * simulators. Read back the actually presented CAMetalLayer drawable instead. */
static void vlx_record_drawable(id self)
{
    pthread_mutex_lock(&vlx_capture_lock);
    vlx_presented_drawable = self;
    pthread_mutex_unlock(&vlx_capture_lock);
}

static void vlx_hook_present(id self, SEL _cmd)
{
    vlx_record_drawable(self);
    if (vlx_orig_present)
        vlx_orig_present(self, _cmd);
}

static void vlx_hook_present_at_time(id self, SEL _cmd, CFTimeInterval time)
{
    vlx_record_drawable(self);
    if (vlx_orig_present_time)
        vlx_orig_present_time(self, _cmd, time);
}

static void vlx_layer_capture_install(void)
{
    Class cls = NSClassFromString(@"CAMetalDrawable");
    if (!cls)
        cls = objc_getClass("CAMetalDrawable");
    if (!cls)
        return;
    Method present = class_getInstanceMethod(cls, sel_registerName("present"));
    if (present)
        vlx_orig_present = (vlx_present_imp)method_setImplementation(
            present, (IMP)vlx_hook_present);
    Method present_at = class_getInstanceMethod(
        cls, sel_registerName("presentAtTime:"));
    if (present_at)
        vlx_orig_present_time = (vlx_present_time_imp)method_setImplementation(
            present_at, (IMP)vlx_hook_present_at_time);
}

static bool vlx_layer_capture_shot(id<MTLDevice> device,
                                   struct vlx_capture_shot *out)
{
    memset(out, 0, sizeof(*out));
    id drawable = nil;
    pthread_mutex_lock(&vlx_capture_lock);
    drawable = vlx_presented_drawable;
    pthread_mutex_unlock(&vlx_capture_lock);
    if (!drawable)
        return false;
    id<CAMetalDrawable> metal_drawable = (id<CAMetalDrawable>)drawable;
    id<MTLTexture> texture = metal_drawable.texture;
    if (!texture)
        return false;
    static NSUInteger logged_format = 0;
    if (logged_format != (NSUInteger)texture.pixelFormat) {
        logged_format = (NSUInteger)texture.pixelFormat;
        fprintf(stderr, "layer capture: texture pixelFormat=%lu %lux%lu\n",
                (unsigned long)texture.pixelFormat, (unsigned long)texture.width,
                (unsigned long)texture.height);
    }
    int width = (int)texture.width;
    int height = (int)texture.height;
    if (width <= 0 || height <= 0 || width > 8192 || height > 8192)
        return false;
    size_t row_bytes = (size_t)width * 4;
    size_t bytes = row_bytes * (size_t)height;
    if (!vlx_capture_queue)
        vlx_capture_queue = [device newCommandQueue];
    if (!vlx_capture_queue)
        return false;
    if (vlx_capture_buffer_size < bytes) {
        vlx_capture_buffer = [device newBufferWithLength:bytes
                                                 options:MTLResourceStorageModeShared];
        if (!vlx_capture_buffer)
            return false;
        vlx_capture_buffer_size = bytes;
    }
    id<MTLCommandBuffer> cb = [vlx_capture_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:texture
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake((NSUInteger)width, (NSUInteger)height, 1)
                 toBuffer:vlx_capture_buffer
        destinationOffset:0
   destinationBytesPerRow:row_bytes
 destinationBytesPerImage:bytes];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted)
        return false;
    unsigned char *data = malloc(bytes);
    if (!data)
        return false;
    const unsigned char *src = (const unsigned char *)vlx_capture_buffer.contents;
    NSUInteger format = (NSUInteger)texture.pixelFormat;
    if (format == 94) {  /* MTLPixelFormatBGR10A2Unorm */
        const uint32_t *words = (const uint32_t *)src;
        for (size_t i = 0; i < (size_t)width * (size_t)height; i++) {
            uint32_t v = words[i];
            unsigned b = v & 0x3ffu;
            unsigned g = (v >> 10) & 0x3ffu;
            unsigned r = (v >> 20) & 0x3ffu;
            unsigned a = (v >> 30) & 0x3u;
            data[i * 4 + 0] = (unsigned char)((r * 255u + 511u) / 1023u);
            data[i * 4 + 1] = (unsigned char)((g * 255u + 511u) / 1023u);
            data[i * 4 + 2] = (unsigned char)((b * 255u + 511u) / 1023u);
            data[i * 4 + 3] = (unsigned char)((a * 255u + 1u) / 3u);
        }
    } else if (format == 80 || format == 81) {  /* BGRA8Unorm / sRGB */
        for (size_t i = 0; i < (size_t)width * (size_t)height; i++) {
            data[i * 4 + 0] = src[i * 4 + 2];
            data[i * 4 + 1] = src[i * 4 + 1];
            data[i * 4 + 2] = src[i * 4 + 0];
            data[i * 4 + 3] = src[i * 4 + 3];
        }
    } else {
        free(data);
        return false;
    }
    out->w = width;
    out->h = height;
    out->stride = (int)row_bytes;
    out->data = data;
    return true;
}
#endif

#endif
