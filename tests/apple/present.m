/*
 * Real presentation to a CAMetalLayer that is in no window.
 *
 * present check CONTEXT HWDEC FILE      play, resize, read back the presented
 *                                       drawable and compare it with
 *                                       screenshot-raw window, then open and
 *                                       close 40 times
 * present bench CONTEXT HWDEC FILE W H  play FILE to the end, print timings
 *
 * check exits non-zero on any mismatch or logged error.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>

#include <mpv/client.h>

#include <mach/mach.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>

static atomic_int g_vended, g_presented, g_dead_layers;

@interface CountingLayer : CAMetalLayer
@property(atomic, strong) id<CAMetalDrawable> last;
@end

@implementation CountingLayer
- (void)setFramebufferOnly:(BOOL)value
{
    (void)value;
    [super setFramebufferOnly:NO];
}

- (id<CAMetalDrawable>)nextDrawable
{
    id<CAMetalDrawable> d = [super nextDrawable];
    if (d) {
        atomic_fetch_add(&g_vended, 1);
        __weak CountingLayer *weakSelf = self;
        __weak id<CAMetalDrawable> weakDrawable = d;
        [d addPresentedHandler:^(id<MTLDrawable> done) {
            (void)done;
            atomic_fetch_add(&g_presented, 1);
            weakSelf.last = weakDrawable;
        }];
    }
    return d;
}

- (void)dealloc
{
    atomic_fetch_add(&g_dead_layers, 1);
}
@end

static int g_errors;

static void die(const char *what, const char *detail)
{
    fprintf(stderr, "FAIL: %s: %s\n", what, detail);
    exit(1);
}

static double now(void)
{
    return [NSDate timeIntervalSinceReferenceDate];
}

static void pump(mpv_handle *ctx, double seconds, bool *eof)
{
    double until = now() + seconds;
    do {
        mpv_event *event = mpv_wait_event(ctx, 0.01);
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *msg = event->data;
            fprintf(stderr, "mpv[%s/%s]: %s", msg->prefix, msg->level, msg->text);
            // Known without LittleCMS, with MoltenVK too; see compare.m.
            if (msg->log_level <= MPV_LOG_LEVEL_ERROR &&
                !strstr(msg->text, "compiled without LittleCMS"))
                g_errors++;
        }
        if (event->event_id == MPV_EVENT_END_FILE && eof)
            *eof = true;
    } while (now() < until);
}

static int64_t prop_int(mpv_handle *ctx, const char *name)
{
    int64_t v = -1;
    mpv_get_property(ctx, name, MPV_FORMAT_INT64, &v);
    return v;
}

static void prop_str(mpv_handle *ctx, const char *name, char *out, size_t size)
{
    char *s = mpv_get_property_string(ctx, name);
    snprintf(out, size, "%s", s ? s : "?");
    mpv_free(s);
}

static mpv_handle *open_player(CAMetalLayer *layer, const char *context,
                               const char *hwdec, const char *file)
{
    mpv_handle *ctx = mpv_create();
    if (!ctx)
        die("mpv_create", "NULL");
    const char *opts[][2] = {
        {"config", "no"}, {"terminal", "no"}, {"idle", "yes"},
        {"vo", "gpu-next"}, {"ao", "null"}, {"hwdec", hwdec},
        {"gpu-api", strcmp(context, "metal") ? "vulkan" : "metal"},
        {"gpu-context", context}, {"keep-open", "yes"}, {"osd-level", "0"},
        {"dither-depth", "no"}, {"target-colorspace-hint", "yes"},
    };
    for (size_t i = 0; i < sizeof(opts) / sizeof(opts[0]); i++) {
        if (mpv_set_option_string(ctx, opts[i][0], opts[i][1]) < 0)
            die("option", opts[i][0]);
    }
    int64_t wid = (int64_t)(intptr_t)(__bridge void *)layer;
    mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &wid);
    if (mpv_initialize(ctx) < 0)
        die("mpv_initialize", context);
    mpv_request_log_messages(ctx, "warn");
    const char *cmd[] = {"loadfile", file, NULL};
    if (mpv_command(ctx, cmd) < 0)
        die("loadfile", file);
    return ctx;
}

static CountingLayer *make_layer(int w, int h, double scale)
{
    CountingLayer *layer = [CountingLayer layer];
    layer.bounds = CGRectMake(0, 0, w, h);
    layer.contentsScale = scale;
    return layer;
}

static double cpu_seconds(void)
{
    struct rusage u;
    getrusage(RUSAGE_SELF, &u);
    return u.ru_utime.tv_sec + u.ru_stime.tv_sec +
           (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6;
}

static double footprint_mb(void)
{
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count))
        return -1;
    return info.phys_footprint / 1048576.0;
}

// Compares the drawable presented last with mpv's own window screenshot.
static void readback(mpv_handle *ctx, CountingLayer *layer, bool hdr)
{
    id<MTLTexture> tex = layer.last.texture;
    if (!tex)
        die("readback", "no drawable");
    size_t w = tex.width, h = tex.height, bytes = w * h * 4;
    bool rgb10 = tex.pixelFormat == MTLPixelFormatBGR10A2Unorm ||
                 tex.pixelFormat == MTLPixelFormatRGB10A2Unorm;
    bool bgr_order = tex.pixelFormat != MTLPixelFormatRGB10A2Unorm;
    printf("drawable pixel format %lu (%s)\n", (unsigned long)tex.pixelFormat,
           rgb10 ? "10-bit" : "8-bit");
    id<MTLBuffer> buf = [tex.device newBufferWithLength:bytes
                                                options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cmd = [[tex.device newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                 toBuffer:buf destinationOffset:0 destinationBytesPerRow:w * 4
   destinationBytesPerImage:bytes];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];

    const char *args[] = {"screenshot-raw", "window", "bgra", NULL};
    mpv_node reply = {0};
    if (mpv_command_ret(ctx, args, &reply) < 0)
        die("screenshot-raw", "failed");
    int64_t sw = 0, sh = 0, stride = 0;
    mpv_byte_array *data = NULL;
    for (int i = 0; i < reply.u.list->num; i++) {
        const char *k = reply.u.list->keys[i];
        mpv_node *v = &reply.u.list->values[i];
        if (!strcmp(k, "w"))
            sw = v->u.int64;
        else if (!strcmp(k, "h"))
            sh = v->u.int64;
        else if (!strcmp(k, "stride"))
            stride = v->u.int64;
        else if (!strcmp(k, "data"))
            data = v->u.ba;
    }
    if (sw != (int64_t)w || sh != (int64_t)h) {
        printf("readback: size mismatch drawable %zux%zu screenshot %lldx%lld\n",
               w, h, sw, sh);
        die("readback", "size");
    }
    unsigned char *a = buf.contents;
    if (rgb10) { // unpack to 8-bit BGRA
        for (size_t i = 0; i < w * h; i++) {
            uint32_t v;
            memcpy(&v, a + i * 4, 4);
            unsigned c0 = v & 1023, c1 = (v >> 10) & 1023, c2 = (v >> 20) & 1023;
            unsigned b = bgr_order ? c0 : c2, r = bgr_order ? c2 : c0;
            a[i * 4 + 0] = (b * 255 + 511) / 1023;
            a[i * 4 + 1] = (c1 * 255 + 511) / 1023;
            a[i * 4 + 2] = (r * 255 + 511) / 1023;
        }
    }
    size_t over = 0, lit = 0;
    int max = 0;
    for (size_t y = 0; y < h; y++) {
        const unsigned char *s = (unsigned char *)data->data + (ptrdiff_t)y * stride;
        for (size_t x = 0; x < w; x++) {
            int worst = 0;
            for (int c = 0; c < 3; c++) {
                int d = abs(a[(y * w + x) * 4 + c] - s[x * 4 + c]);
                worst = d > worst ? d : worst;
            }
            max = worst > max ? worst : max;
            over += worst > 2;
            lit += a[(y * w + x) * 4 + 1] > 32;
        }
    }
    printf("readback: drawable %zux%zu vs screenshot max=%d over2=%.4f%% lit=%.1f%%\n",
           w, h, max, 100.0 * over / (w * h), 100.0 * lit / (w * h));
    // With PQ or HLG output screenshot-raw does not return the layer's encoding,
    // so only require a picture there.
    if (hdr)
        printf("readback: HDR output, pixels not compared with the screenshot\n");
    if ((!hdr && max > 2) || !lit)
        die("readback", "the presented picture is not the screenshot");
    mpv_free_node_contents(&reply);
}

static void check(const char *context, const char *hwdec, const char *file)
{
    CountingLayer *layer = make_layer(640, 360, 2.0);
    mpv_handle *ctx = open_player(layer, context, hwdec, file);
    pump(ctx, 1.0, NULL);
    printf("drops in first second: %lld\n", prop_int(ctx, "frame-drop-count"));
    printf("before resize: osd %lldx%lld drawable %.0fx%.0f vended=%d\n",
           prop_int(ctx, "osd-width"), prop_int(ctx, "osd-height"),
           layer.drawableSize.width, layer.drawableSize.height, atomic_load(&g_vended));
    layer.bounds = CGRectMake(0, 0, 800, 450);
    pump(ctx, 0.5, NULL);
    printf("after resize: osd %lldx%lld drawable %.0fx%.0f\n",
           prop_int(ctx, "osd-width"), prop_int(ctx, "osd-height"),
           layer.drawableSize.width, layer.drawableSize.height);
    if (prop_int(ctx, "osd-width") != 1600 || layer.drawableSize.width != 1600 ||
        layer.drawableSize.height != 900)
        die("resize", "the output did not follow the layer");
    // keep-open: wait for the last frame
    for (double until = now() + 30; now() < until;) {
        pump(ctx, 0.2, NULL);
        char eof[8];
        prop_str(ctx, "eof-reached", eof, sizeof(eof));
        if (!strcmp(eof, "yes"))
            break;
    }
    pump(ctx, 0.3, NULL);
    char gpu[32], hw[32];
    prop_str(ctx, "current-gpu-context", gpu, sizeof(gpu));
    prop_str(ctx, "hwdec-current", hw, sizeof(hw));
    printf("played: context=%s hwdec-current=%s vended=%d presented=%d "
           "frame-drop=%lld decoder-drop=%lld delayed=%lld\n",
           gpu, hw, atomic_load(&g_vended), atomic_load(&g_presented),
           prop_int(ctx, "frame-drop-count"),
           prop_int(ctx, "decoder-frame-drop-count"),
           prop_int(ctx, "vo-delayed-frame-count"));
    if (strcmp(gpu, context))
        die("current-gpu-context", gpu);
    if (strcmp(hw, hwdec))
        die("hwdec-current", hw);
    if (!atomic_load(&g_presented))
        die("present", "nothing was presented");
    char target[1024];
    prop_str(ctx, "video-target-params", target, sizeof(target));
    CFStringRef space = layer.colorspace ? CGColorSpaceCopyName(layer.colorspace) : NULL;
    printf("layer colorspace=%s edr=%d\ntarget %s\n",
           space ? [(__bridge NSString *)space UTF8String] : "(none)",
           layer.wantsExtendedDynamicRangeContent, target);
    if (space)
        CFRelease(space);
    readback(ctx, layer, strstr(target, "\"gamma\":\"pq\"") ||
                         strstr(target, "\"gamma\":\"hlg\""));
    mpv_terminate_destroy(ctx);

    for (int i = 1; i <= 40; i++) {
        @autoreleasepool {
            CountingLayer *l = make_layer(640, 360, 2.0);
            mpv_handle *c = open_player(l, context, hwdec, file);
            pump(c, 0.25, NULL);
            char cur[32];
            prop_str(c, "current-gpu-context", cur, sizeof(cur));
            if (strcmp(cur, context))
                die("reopen", cur);
            mpv_terminate_destroy(c);
            l.last = nil;
        }
        // No run loop here: commit the implicit transaction that holds the layer.
        [CATransaction flush];
        if (i % 10 == 0)
            printf("open/close %d: footprint %.1f MB, layers freed %d/%d\n", i,
                   footprint_mb(), atomic_load(&g_dead_layers), i);
    }
    printf("errors=%d\n", g_errors);
    if (g_errors)
        die("log", "mpv logged errors");
    // The last layer can still sit in an autorelease pool.
    if (atomic_load(&g_dead_layers) < 39)
        die("open/close", "layers were not freed");
    printf("present: all checks passed (%s, hwdec=%s)\n", context, hwdec);
}

static void bench(const char *context, const char *hwdec, const char *file,
                  int w, int h)
{
    CountingLayer *layer = make_layer(w, h, 1.0);
    mpv_handle *ctx = open_player(layer, context, hwdec, file);
    pump(ctx, 1.0, NULL);
    double cpu0 = cpu_seconds(), t0 = now();
    int v0 = atomic_load(&g_vended);
    for (;;) {
        pump(ctx, 0.5, NULL);
        char eof[8];
        prop_str(ctx, "eof-reached", eof, sizeof(eof));
        if (!strcmp(eof, "yes") || now() - t0 > 90)
            break;
    }
    double cpu = cpu_seconds() - cpu0, wall = now() - t0;
    char hw[32], passes[8192];
    prop_str(ctx, "hwdec-current", hw, sizeof(hw));

    // vo-passes: {"fresh":[{desc,last,avg,peak,...}], "redraw":[...]} in ns
    mpv_node node = {0};
    double avg_ms = 0;
    int npasses = 0;
    passes[0] = 0;
    if (mpv_get_property(ctx, "vo-passes", MPV_FORMAT_NODE, &node) >= 0) {
        for (int i = 0; i < node.u.list->num; i++) {
            if (strcmp(node.u.list->keys[i], "fresh"))
                continue;
            mpv_node_list *list = node.u.list->values[i].u.list;
            for (int j = 0; j < list->num; j++) {
                mpv_node_list *pass = list->values[j].u.list;
                const char *desc = "?";
                int64_t avg = 0;
                for (int k = 0; k < pass->num; k++) {
                    if (!strcmp(pass->keys[k], "desc"))
                        desc = pass->values[k].u.string;
                    if (!strcmp(pass->keys[k], "avg"))
                        avg = pass->values[k].u.int64;
                }
                avg_ms += avg / 1e6;
                npasses++;
                size_t used = strlen(passes);
                snprintf(passes + used, sizeof(passes) - used, "    %.3f ms  %s\n",
                         avg / 1e6, desc);
            }
        }
        mpv_free_node_contents(&node);
    }
    printf("bench %s hwdec=%s: wall=%.2fs cpu=%.2fs vended=%d drop=%lld "
           "delayed=%lld passes=%d gpu_avg=%.3fms errors=%d\n%s",
           context, hw, wall, cpu, atomic_load(&g_vended) - v0,
           prop_int(ctx, "frame-drop-count"),
           prop_int(ctx, "vo-delayed-frame-count"), npasses, avg_ms, g_errors,
           passes);
    mpv_terminate_destroy(ctx);
}

int main(int argc, char **argv)
{
    setbuf(stdout, NULL);
    @autoreleasepool {
        if (argc == 5 && !strcmp(argv[1], "check"))
            check(argv[2], argv[3], argv[4]);
        else if (argc == 7 && !strcmp(argv[1], "bench"))
            bench(argv[2], argv[3], argv[4], atoi(argv[5]), atoi(argv[6]));
        else
            die("usage", "present check|bench CONTEXT HWDEC FILE [W H]");
    }
    return 0;
}
