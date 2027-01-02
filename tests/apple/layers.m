/*
 * Read back what each gpu-context leaves on the CAMetalLayer and what mpv
 * renders for, then compare MoltenVK with Metal. On macOS the layer sits in a
 * window far off screen which is never activated.
 *
 * usage: layers SDR709 SDR2020 PQ HLG
 *   VELOX_CONTEXTS=moltenvk  only report that context, compare nothing
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#endif

#include <mpv/client.h>

#include <objc/runtime.h>

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;

// CAEDRMetadata cannot be read back beyond its nits, so record how it was made.
static NSString *last_metadata = @"none";

static void record_metadata_calls(void)
{
    if (@available(iOS 16.0, *)) {
        Class meta = object_getClass([CAEDRMetadata class]);
        Method info = class_getClassMethod([CAEDRMetadata class],
            @selector(HDR10MetadataWithDisplayInfo:contentInfo:opticalOutputScale:));
        Method luma = class_getClassMethod([CAEDRMetadata class],
            @selector(HDR10MetadataWithMinLuminance:maxLuminance:opticalOutputScale:));
        Method hlg = class_getClassMethod([CAEDRMetadata class], @selector(HLGMetadata));
        typedef id (*info_fn)(id, SEL, NSData *, NSData *, float);
        typedef id (*luma_fn)(id, SEL, float, float, float);
        typedef id (*hlg_fn)(id, SEL);
        info_fn old_info = (info_fn)method_getImplementation(info);
        luma_fn old_luma = (luma_fn)method_getImplementation(luma);
        hlg_fn old_hlg = (hlg_fn)method_getImplementation(hlg);
        class_replaceMethod(meta, method_getName(info), imp_implementationWithBlock(
            ^id(id self, NSData *display, NSData *content, float scale) {
                last_metadata = [NSString stringWithFormat:@"HDR10 display=%@ content=%@ scale=%g",
                                 display.description, content.description, scale];
                return old_info(self, method_getName(info), display, content, scale);
            }), method_getTypeEncoding(info));
        class_replaceMethod(meta, method_getName(luma), imp_implementationWithBlock(
            ^id(id self, float min, float max, float scale) {
                last_metadata = [NSString stringWithFormat:@"HDR10 min=%g max=%g scale=%g",
                                 min, max, scale];
                return old_luma(self, method_getName(luma), min, max, scale);
            }), method_getTypeEncoding(luma));
        class_replaceMethod(meta, method_getName(hlg), imp_implementationWithBlock(^id(id self) {
            last_metadata = @"HLG";
            return old_hlg(self, method_getName(hlg));
        }), method_getTypeEncoding(hlg));
    }
}

struct state {
    NSString *format, *space, *metadata, *target, *context;
    bool edr, shown_edr;
};

static void die(const char *what, const char *detail)
{
    fprintf(stderr, "FAIL: %s: %s\n", what, detail);
    exit(1);
}

static void check(bool ok, NSString *what)
{
    if (!ok) {
        failures++;
        printf("FAIL: %s\n", what.UTF8String);
    }
}

// Run the main run loop while draining mpv events. Waits for a playback restart
// first if asked to.
static void pump(mpv_handle *ctx, double seconds, bool restart)
{
    double start = CFAbsoluteTimeGetCurrent(), until = start + seconds;
    while (restart || CFAbsoluteTimeGetCurrent() < until) {
        mpv_event *event = mpv_wait_event(ctx, 0.02);
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *msg = event->data;
            fprintf(stderr, "mpv[%s]: %s", msg->prefix, msg->text);
        }
        if (restart && event->event_id == MPV_EVENT_PLAYBACK_RESTART) {
            restart = false;
            until = CFAbsoluteTimeGetCurrent() + seconds;
        }
        if (restart && CFAbsoluteTimeGetCurrent() > start + 30)
            die("playback", "did not restart");
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
}

static CAMetalLayer *new_layer(void)
{
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.bounds = CGRectMake(0, 0, 640, 360);
    layer.contentsScale = 1.0;
#if TARGET_OS_OSX
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(-20000, -20000, 640, 360)
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 360)];
    view.layer = layer;
    view.wantsLayer = YES;
    window.contentView = view;
    [window orderBack:nil];
    static NSMutableArray *windows;
    if (!windows)
        windows = [NSMutableArray array];
    [windows addObject:window];
    [CATransaction flush];
#endif
    return layer;
}

static struct state read_state(mpv_handle *ctx, CAMetalLayer *layer)
{
    struct state s = {0};
    s.format = layer.pixelFormat == MTLPixelFormatBGRA8Unorm ? @"BGRA8"
             : layer.pixelFormat == MTLPixelFormatBGR10A2Unorm ? @"BGR10A2"
             : layer.pixelFormat == MTLPixelFormatRGBA16Float ? @"RGBA16F"
             : [NSString stringWithFormat:@"%lu", (unsigned long)layer.pixelFormat];
    s.space = @"nil";
    if (layer.colorspace) {
        CFStringRef name = CGColorSpaceCopyName(layer.colorspace);
        s.space = name ? CFBridgingRelease(name) : @"unnamed";
    }
    s.metadata = @"nil";
    if (@available(iOS 16.0, *)) {
        s.edr = layer.wantsExtendedDynamicRangeContent;
        if (layer.EDRMetadata) {
            NSString *d = [layer.EDRMetadata description];
            NSRegularExpression *address =
                [NSRegularExpression regularExpressionWithPattern:@"0x[0-9a-f]+" options:0 error:nil];
            d = [address stringByReplacingMatchesInString:d options:0
                                                    range:NSMakeRange(0, d.length)
                                             withTemplate:@"*"];
            d = [d stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            s.metadata = [NSString stringWithFormat:@"%@ [%@]", d, last_metadata];
        }
#if TARGET_OS_OSX
        // What the last committed transaction put on screen. Only CALayer
        // accessors and this one are safe on a CAMetalLayer presentation copy.
        CAMetalLayer *shown = layer.presentationLayer;
        s.shown_edr = shown ? shown.wantsExtendedDynamicRangeContent : s.edr;
#else
        s.shown_edr = s.edr;
#endif
    }
    const char *names[] = {"primaries", "gamma", "max-luma", "min-luma", "max-cll", "max-fall"};
    NSMutableArray *parts = [NSMutableArray array];
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        char key[64];
        snprintf(key, sizeof(key), "video-target-params/%s", names[i]);
        char *value = mpv_get_property_string(ctx, key);
        if (value)
            [parts addObject:[NSString stringWithFormat:@"%s=%s", names[i], value]];
        mpv_free(value);
    }
    s.target = [parts componentsJoinedByString:@" "];
    char *context = mpv_get_property_string(ctx, "current-gpu-context");
    s.context = context ? @(context) : @"none";
    mpv_free(context);
    return s;
}

static void print_state(NSString *label, struct state s)
{
    printf("%-30s context=%s format=%s space=%s edr=%d shown-edr=%d metadata=%s\n"
           "%-30s target: %s\n",
           label.UTF8String, s.context.UTF8String, s.format.UTF8String,
           s.space.UTF8String, s.edr, s.shown_edr, s.metadata.UTF8String,
           "", s.target.UTF8String);
}

static mpv_handle *start(const char *context, const char *mode, CAMetalLayer *layer)
{
    mpv_handle *ctx = mpv_create();
    if (!ctx)
        die("mpv_create", "NULL");
    const char *options[][2] = {
        {"config", "no"}, {"terminal", "no"}, {"idle", "yes"},
        {"vo", "gpu-next"}, {"gpu-api", "auto"}, {"gpu-context", context},
        {"ao", "null"}, {"hwdec", "no"}, {"osd-level", "0"},
        {"keep-open", "yes"}, {"loop-file", "inf"}, {"force-window", "yes"},
        {"target-colorspace-hint", "yes"}, {"target-colorspace-hint-mode", mode},
    };
    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++) {
        if (mpv_set_option_string(ctx, options[i][0], options[i][1]) < 0)
            die("option", options[i][0]);
    }
    int64_t wid = (int64_t)(intptr_t)(__bridge void *)layer;
    mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &wid);
    if (mpv_initialize(ctx) < 0)
        die("mpv_initialize", context);
    last_metadata = @"none";
    mpv_request_log_messages(ctx, getenv("VELOX_LOG") ? getenv("VELOX_LOG") : "error");
    return ctx;
}

static void load(mpv_handle *ctx, const char *file)
{
    const char *command[] = {"loadfile", file, NULL};
    if (mpv_command(ctx, command) < 0)
        die("loadfile", file);
    pump(ctx, 1.0, true);
}

static void compare(NSString *label, struct state a, struct state b, bool hdr)
{
    check([a.format isEqual:b.format], [label stringByAppendingString:@": pixelFormat differs"]);
    check([a.space isEqual:b.space], [label stringByAppendingString:@": colorspace differs"]);
    check([a.metadata isEqual:b.metadata], [label stringByAppendingString:@": EDRMetadata differs"]);
    check([a.target isEqual:b.target], [label stringByAppendingString:@": render target differs"]);
#if TARGET_OS_OSX
    check(a.edr == b.edr, [label stringByAppendingString:@": EDR flag differs"]);
#endif
    check(b.edr == hdr, [label stringByAppendingString:@": Metal EDR flag does not follow HDR"]);
    check(b.shown_edr == b.edr, [label stringByAppendingString:@": Metal change was not committed"]);
}

int main(int argc, char **argv)
{
    if (argc != 5) {
        fprintf(stderr, "usage: layers SDR709 SDR2020 PQ HLG\n");
        return 2;
    }
    const char *only = getenv("VELOX_CONTEXTS");
    static const char *names[] = {"sdr-bt709", "sdr-bt2020", "pq", "hlg"};
    static const char *modes[] = {"target", "source"};
    @autoreleasepool {
        record_metadata_calls();
#if TARGET_OS_OSX
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
#endif
        for (int m = 0; m < 2; m++) {
            for (int f = 0; f < 4; f++) {
                struct state states[2];
                for (int c = 0; c < 2; c++) {
                    const char *context = c ? "metal" : "moltenvk";
                    if (only && strcmp(only, context))
                        continue;
                    CAMetalLayer *layer = new_layer();
                    mpv_handle *ctx = start(context, modes[m], layer);
                    load(ctx, argv[1 + f]);
                    states[c] = read_state(ctx, layer);
                    print_state([NSString stringWithFormat:@"%s hint-mode=%s", names[f], modes[m]],
                                states[c]);
                    check([states[c].context isEqual:@(context)],
                          [NSString stringWithFormat:@"asked for %s", context]);
                    mpv_terminate_destroy(ctx);
                }
                if (!only) {
                    bool hdr = [states[1].space containsString:@"PQ"] ||
                               [states[1].space containsString:@"HLG"];
                    check(f < 2 || hdr, @"an HDR source did not get an HDR layer");
                    compare([NSString stringWithFormat:@"%s/%s", names[f], modes[m]],
                            states[0], states[1], hdr);
                }
            }
        }

        // One instance going PQ -> SDR -> HLG -> PQ -> SDR -> PQ, then leaving Metal.
        if (!only) {
            CAMetalLayer *layer = new_layer();
            mpv_handle *ctx = start("metal", "source", layer);
            static const int sequence[] = {2, 0, 3, 2, 0, 2};
            for (int i = 0; i < 6; i++) {
                load(ctx, argv[1 + sequence[i]]);
                struct state s = read_state(ctx, layer);
                print_state([NSString stringWithFormat:@"switch %d: %s", i, names[sequence[i]]], s);
                bool hdr = sequence[i] >= 2;
                check(s.edr == hdr && s.shown_edr == hdr, @"EDR flag did not follow the source");
                bool pq = [s.space containsString:@"PQ"], hlg = [s.space containsString:@"HLG"];
                check(pq == (sequence[i] == 2) && hlg == (sequence[i] == 3),
                      @"colorspace did not follow the source");
                check(hdr || [s.metadata isEqual:@"nil"], @"EDR metadata left after HDR");
            }
            if (mpv_set_property_string(ctx, "gpu-context", "moltenvk") < 0)
                die("set gpu-context", "moltenvk");
            load(ctx, argv[1]);
            struct state s = read_state(ctx, layer);
            print_state(@"after switching to moltenvk", s);
            check([s.context isEqual:@"moltenvk"], @"did not switch to moltenvk");
            check(!s.edr && !s.shown_edr && [s.metadata isEqual:@"nil"],
                  @"Metal left EDR settings on the layer");
            mpv_terminate_destroy(ctx);
        }
    }
    if (failures) {
        printf("layers: %d failure(s)\n", failures);
        return 1;
    }
    printf("layers: OK\n");
    return 0;
}
