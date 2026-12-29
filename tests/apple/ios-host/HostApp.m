#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>

#include <mpv/client.h>
#include "layer_capture.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

@interface PlayerView : UIView
@end

@implementation PlayerView
+ (Class)layerClass
{
    return [CAMetalLayer class];
}
@end

static mpv_node *map_get_node(mpv_node *map, const char *key)
{
    if (map->format != MPV_FORMAT_NODE_MAP)
        return NULL;
    mpv_node_list *list = map->u.list;
    for (int i = 0; i < list->num; i++) {
        if (strcmp(list->keys[i], key) == 0)
            return &list->values[i];
    }
    return NULL;
}

static bool save_capture_ppm(id<MTLDevice> device, NSString *path)
{
    struct vlx_capture_shot cap;
    if (!vlx_layer_capture_shot(device, &cap))
        return false;
    FILE *f = fopen(path.fileSystemRepresentation, "wb");
    if (!f) {
        free(cap.data);
        return false;
    }
    fprintf(f, "P6\n%d %d\n255\n", cap.w, cap.h);
    bool ok = true;
    for (int y = 0; y < cap.h && ok; y++) {
        const unsigned char *row = cap.data + (size_t)y * (size_t)cap.stride;
        for (int x = 0; x < cap.w; x++) {
            unsigned char rgb[3] = {row[x * 4], row[x * 4 + 1], row[x * 4 + 2]};
            if (fwrite(rgb, 1, 3, f) != 3)
                ok = false;
        }
    }
    fclose(f);
    free(cap.data);
    return ok;
}

@interface PlayerViewController : UIViewController
@end

@implementation PlayerViewController

- (void)loadView
{
    PlayerView *view = [[PlayerView alloc] initWithFrame:CGRectMake(0, 0, 320, 180)];
    view.autoresizingMask = UIViewAutoresizingNone;
    self.view = view;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    UIView *view = self.view;
    CAMetalLayer *layer = (CAMetalLayer *)view.layer;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = NO;
    layer.contentsScale = UIScreen.mainScreen.scale;
#if TARGET_OS_IPHONE
    vlx_layer_capture_install();
#endif

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self runPlayback:layer];
    });
}

- (void)runPlayback:(CAMetalLayer *)layer
{
    NSArray *documents = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = documents.firstObject;
    NSString *resultPath = [docs stringByAppendingPathComponent:@"host-result.txt"];
    NSString *framePath = [docs stringByAppendingPathComponent:@"host-frame.ppm"];

    NSMutableString *log = [NSMutableString string];
    NSString *videoPath = [[NSBundle mainBundle] pathForResource:@"host-clip" ofType:@"mov"];
    NSString *subPath = [[NSBundle mainBundle] pathForResource:@"host-clip" ofType:@"srt"];

    mpv_handle *ctx = mpv_create();
    if (!ctx || !videoPath || !subPath) {
        [log appendFormat:@"status=fail\nerror=setup\n"];
        [log writeToFile:resultPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        exit(1);
    }

    const char *opts[][2] = {
        {"config", "no"},
        {"terminal", "no"},
        {"idle", "yes"},
        {"vo", "gpu"},
        {"gpu-api", "vulkan"},
        {"gpu-context", "moltenvk"},
        {"ao", "audiounit"},
        {"hwdec", "no"},
        {"keepaspect", "yes"},
        {"background-color", "#000000"},
        {"osd-level", "1"},
        {"input-default-bindings", "no"},
        {"input-vo-keyboard", "no"},
    };
    for (size_t i = 0; i < sizeof(opts) / sizeof(opts[0]); i++) {
        if (mpv_set_option_string(ctx, opts[i][0], opts[i][1]) < 0) {
            [log appendFormat:@"status=fail\nerror=option %s\n", opts[i][0]];
            [log writeToFile:resultPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            exit(1);
        }
    }
    int64_t wid = (int64_t)(intptr_t)(__bridge void *)layer;
    mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &wid);
    if (mpv_initialize(ctx) < 0) {
        [log appendFormat:@"status=fail\nerror=mpv_initialize\n"];
        [log writeToFile:resultPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        exit(1);
    }
    mpv_request_log_messages(ctx, "info");

    const char *load_cmd[] = {"loadfile", videoPath.fileSystemRepresentation, NULL};
    if (mpv_command(ctx, load_cmd) < 0) {
        [log appendFormat:@"status=fail\nerror=loadfile\n"];
        [log writeToFile:resultPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        exit(1);
    }

    bool file_loaded = false;
    bool sub_added = false;
    bool sub_track = false;
    bool audio_track = false;
    bool sub_text_seen = false;
    bool frame_saved = false;
    bool end_eof = false;
    int end_reason = -1;
    NSString *audio_codec = @"";
    NSString *current_ao = @"";
    NSString *sub_text = @"";
    int osd_width = 0, osd_height = 0;

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:45.0];
    double last_time_pos = -1.0;
    while ([deadline timeIntervalSinceNow] > 0) {
        mpv_event *event = mpv_wait_event(ctx, 0.05);
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *msg = event->data;
            if (msg && msg->text) {
                [log appendFormat:@"log[%s/%s]: %s", msg->prefix, msg->level, msg->text];
            }
        } else if (event->event_id == MPV_EVENT_FILE_LOADED) {
            file_loaded = true;
            const char *sub_cmd[] = {"sub-add", subPath.fileSystemRepresentation, "select", NULL};
            if (mpv_command(ctx, sub_cmd) == 0)
                sub_added = true;
        } else if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *ef = event->data;
            end_reason = (int)ef->reason;
            end_eof = ef->reason == MPV_END_FILE_REASON_EOF;
            break;
        }
        if (file_loaded) {
            char *value = mpv_get_property_string(ctx, "audio-codec-name");
            if (value) {
                audio_codec = [NSString stringWithUTF8String:value];
                if (audio_codec.length > 0)
                    audio_track = true;
                mpv_free(value);
            }
            value = mpv_get_property_string(ctx, "current-ao");
            if (value) {
                current_ao = [NSString stringWithUTF8String:value];
                mpv_free(value);
            }
            value = mpv_get_property_string(ctx, "sub-text");
            if (value) {
                sub_text = [NSString stringWithUTF8String:value];
                if ([sub_text containsString:@"VELOX IOS HOST OK"]) {
                    sub_text_seen = true;
                    if (!frame_saved && sub_added) {
                        [NSThread sleepForTimeInterval:0.3];
                        frame_saved = save_capture_ppm(MTLCreateSystemDefaultDevice(), framePath);
                    }
                }
                mpv_free(value);
            }
            double pos = 0.0;
            if (mpv_get_property(ctx, "time-pos", MPV_FORMAT_DOUBLE, &pos) >= 0)
                last_time_pos = pos;
            int64_t w = 0, h = 0;
            if (mpv_get_property(ctx, "osd-width", MPV_FORMAT_INT64, &w) >= 0 &&
                mpv_get_property(ctx, "osd-height", MPV_FORMAT_INT64, &h) >= 0) {
                osd_width = (int)w;
                osd_height = (int)h;
            }
            mpv_node tracks;
            if (mpv_get_property(ctx, "track-list", MPV_FORMAT_NODE, &tracks) >= 0) {
                if (tracks.format == MPV_FORMAT_NODE_ARRAY) {
                    mpv_node_list *list = tracks.u.list;
                    for (int i = 0; i < list->num; i++) {
                        mpv_node *entry = &list->values[i];
                        mpv_node *type = map_get_node(entry, "type");
                        if (type && type->format == MPV_FORMAT_STRING) {
                            if (strcmp(type->u.string, "audio") == 0)
                                audio_track = true;
                            if (strcmp(type->u.string, "sub") == 0)
                                sub_track = true;
                        }
                    }
                }
                mpv_free_node_contents(&tracks);
            }
        }
    }

    bool ok = file_loaded && end_eof && audio_track && sub_track &&
              sub_text_seen && frame_saved &&
              [current_ao containsString:@"audiounit"];
    NSString *status = ok ? @"ok" : @"fail";
    NSString *summary = [NSString stringWithFormat:
        @"status=%@\n"
         "file_loaded=%d\n"
         "end_reason=%d\n"
         "end_eof=%d\n"
         "audio_track=%d\n"
         "audio_codec=%@\n"
         "current_ao=%@\n"
         "sub_track=%d\n"
         "sub_text_seen=%d\n"
         "sub_text=%@\n"
         "frame_saved=%d\n"
         "osd=%dx%d\n"
         "time_pos=%.3f\n",
        status, file_loaded, end_reason, end_eof, audio_track,
        audio_codec, current_ao, sub_track, sub_text_seen, sub_text,
        frame_saved, osd_width, osd_height, last_time_pos];
    NSString *combined = [summary stringByAppendingFormat:@"\n--- mpv log ---\n%@", log];
    [combined writeToFile:resultPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    printf("HOST: %s", summary.UTF8String);
    fflush(stdout);
    // The host is a test harness; skip mpv_terminate_destroy because MoltenVK
    // teardown can stall for tens of seconds on the simulator.
    exit(ok ? 0 : 1);
}

@end

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation SceneDelegate
- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions
{
    if (![scene isKindOfClass:[UIWindowScene class]])
        return;
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    window.rootViewController = [[PlayerViewController alloc] init];
    self.window = window;
    [window makeKeyAndVisible];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
    return YES;
}

- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                                   options:(UISceneConnectionOptions *)options
{
    UISceneConfiguration *config =
        [[UISceneConfiguration alloc] initWithName:@"Default Configuration"
                                      sessionRole:connectingSceneSession.role];
    config.delegateClass = [SceneDelegate class];
    return config;
}
@end

int main(int argc, char *argv[])
{
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
