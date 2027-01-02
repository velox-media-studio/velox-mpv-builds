/*
 * Video output test: plays colour bars through vo=gpu-next on Direct3D 11 in
 * composition mode, on the WARP software device, and reads back the swapchain
 * that the display-swapchain property hands to the application.
 *
 * usage: video <bars.mkv> <chinese.srt> <output-dir>
 *
 * Checks that the requested output is in use, that the eight bars have their
 * colours within TOLERANCE per channel, and that a Chinese subtitle is drawn
 * with a Chinese font and no missing glyphs.
 */
#include <mpv/client.h>

#include <d3d11.h>
#include <d3d11_4.h>
#include <dxgi1_2.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxguid.lib")

/* Largest accepted difference of one 8-bit channel from the source colour:
 * room for dithering and rounding in the render pass. */
#define TOLERANCE 6
#define WIDTH 640
#define HEIGHT 360

static const uint8_t BARS[8][3] = {
    {191, 191, 191}, {191, 191, 0}, {0, 191, 191}, {0, 191, 0},
    {191, 0, 191},   {191, 0, 0},   {0, 0, 191},   {0, 0, 0},
};

static bool glyph_failure = false;
static bool chinese_font = false;
static bool restarted = false;

static void fail(const char *message)
{
    fprintf(stderr, "FAIL: %s\n", message);
    exit(1);
}

static void check(int err, const char *what)
{
    if (err < 0) {
        fprintf(stderr, "FAIL: %s: %s\n", what, mpv_error_string(err));
        exit(1);
    }
}

/* Handle events for the given time. */
static void pump(mpv_handle *ctx, double seconds)
{
    ULONGLONG end = GetTickCount64() + (ULONGLONG)(seconds * 1000);
    do {
        mpv_event *event = mpv_wait_event(ctx, 0.05);
        if (event->event_id == MPV_EVENT_PLAYBACK_RESTART)
            restarted = true;
        if (event->event_id == MPV_EVENT_END_FILE)
            fail("playback ended early");
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *msg = event->data;
            const char *text = msg->text;
            if (msg->log_level <= MPV_LOG_LEVEL_WARN)
                fprintf(stderr, "[%s] %s: %s", msg->level, msg->prefix, text);
            if (strstr(text, "fontselect: (")) {
                printf("video: %s", text);
                if (strstr(text, "YaHei") || strstr(text, "msyh") || strstr(text, "CJK") ||
                    strstr(text, "SimSun") || strstr(text, "simsun"))
                    chinese_font = true;
            }
            /* "selecting one more font" is an ordinary fallback. */
            if ((strstr(text, "Glyph") && strstr(text, "not found") &&
                 !strstr(text, "selecting one more font")) ||
                strstr(text, "failed to find any fallback") ||
                strstr(text, "fontselect: failed")) {
                fprintf(stderr, "missing glyph: %s", text);
                glyph_failure = true;
            }
        }
    } while (GetTickCount64() < end);
}

static void expect_string(mpv_handle *ctx, const char *property, const char *expected)
{
    char *value = mpv_get_property_string(ctx, property);
    printf("video: %s = %s\n", property, value ? value : "(unset)");
    if (!value || strcmp(value, expected) != 0)
        fail("unexpected video output");
    mpv_free(value);
}

/* Draw the (unchanging) picture a few more times, so that every buffer of the
 * flip swapchain holds it. */
static void redraw(mpv_handle *ctx)
{
    for (int i = 0; i < 6; i++) {
        const char *step[] = {"frame-step", NULL};
        check(mpv_command(ctx, step), "frame-step");
        pump(ctx, 0.4);
    }
}

/* The back buffer as tightly packed RGB, written to <dir>/<name>.ppm too. */
static uint8_t *shot(IDXGISwapChain *swapchain, const char *dir, const char *name)
{
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *context = NULL;
    ID3D11Texture2D *buffer = NULL, *staging = NULL;
    D3D11_TEXTURE2D_DESC desc;
    D3D11_MAPPED_SUBRESOURCE map;

    if (FAILED(IDXGISwapChain_GetDevice(swapchain, &IID_ID3D11Device, (void **)&device)) ||
        FAILED(IDXGISwapChain_GetBuffer(swapchain, 0, &IID_ID3D11Texture2D, (void **)&buffer)))
        fail("cannot reach the swapchain");
    ID3D11Device_GetImmediateContext(device, &context);
    ID3D11Texture2D_GetDesc(buffer, &desc);
    printf("video: %s: %ux%u, DXGI format %d\n", name, desc.Width, desc.Height, (int)desc.Format);
    if (desc.Width != WIDTH || desc.Height != HEIGHT)
        fail("the swapchain has the wrong size");
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.MiscFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(ID3D11Device_CreateTexture2D(device, &desc, NULL, &staging)))
        fail("cannot create the staging texture");
    ID3D11DeviceContext_CopyResource(context, (ID3D11Resource *)staging, (ID3D11Resource *)buffer);
    if (FAILED(ID3D11DeviceContext_Map(context, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0,
                                       &map)))
        fail("cannot map the staging texture");

    uint8_t *rgb = malloc((size_t)WIDTH * HEIGHT * 3);
    if (!rgb)
        fail("out of memory");
    for (int y = 0; y < HEIGHT; y++) {
        const uint8_t *row = (const uint8_t *)map.pData + (size_t)y * map.RowPitch;
        for (int x = 0; x < WIDTH; x++) {
            uint8_t *out = rgb + (y * WIDTH + x) * 3;
            const uint8_t *in = row + x * 4;
            if (desc.Format == DXGI_FORMAT_R8G8B8A8_UNORM) {
                memcpy(out, in, 3);
            } else if (desc.Format == DXGI_FORMAT_B8G8R8A8_UNORM) {
                out[0] = in[2], out[1] = in[1], out[2] = in[0];
            } else if (desc.Format == DXGI_FORMAT_R10G10B10A2_UNORM) {
                uint32_t value;
                memcpy(&value, in, 4);
                for (int c = 0; c < 3; c++)
                    out[c] = (uint8_t)((((value >> (10 * c)) & 1023) * 255 + 511) / 1023);
            } else {
                fail("unexpected swapchain format");
            }
        }
    }
    ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)staging, 0);
    ID3D11Texture2D_Release(staging);
    ID3D11Texture2D_Release(buffer);
    ID3D11DeviceContext_Release(context);
    ID3D11Device_Release(device);

    char path[2048];
    snprintf(path, sizeof(path), "%s/%s.ppm", dir, name);
    FILE *file = fopen(path, "wb");
    if (!file)
        fail("cannot write the screenshot");
    fprintf(file, "P6\n%d %d\n255\n", WIDTH, HEIGHT);
    fwrite(rgb, 3, (size_t)WIDTH * HEIGHT, file);
    fclose(file);
    return rgb;
}

/* The test reads from another thread than the one mpv renders on, and it must
 * be the software device. */
static void prepare_device(IDXGISwapChain *swapchain)
{
    ID3D11Device *device = NULL;
    ID3D11Multithread *threading = NULL;
    IDXGIDevice *dxgi = NULL;
    IDXGIAdapter *adapter = NULL;
    DXGI_ADAPTER_DESC desc;
    if (FAILED(IDXGISwapChain_GetDevice(swapchain, &IID_ID3D11Device, (void **)&device)) ||
        FAILED(ID3D11Device_QueryInterface(device, &IID_ID3D11Multithread, (void **)&threading)) ||
        FAILED(ID3D11Device_QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi)) ||
        FAILED(IDXGIDevice_GetAdapter(dxgi, &adapter)) ||
        FAILED(IDXGIAdapter_GetDesc(adapter, &desc)))
        fail("cannot inspect the device");
    ID3D11Multithread_SetMultithreadProtected(threading, TRUE);
    printf("video: adapter %ls (vendor %04x)\n", desc.Description, desc.VendorId);
    if (desc.VendorId != 0x1414)
        fail("not the WARP device");
    IDXGIAdapter_Release(adapter);
    IDXGIDevice_Release(dxgi);
    ID3D11Multithread_Release(threading);
    ID3D11Device_Release(device);
}

static void check_bars(const uint8_t *rgb)
{
    int worst = 0;
    for (int bar = 0; bar < 8; bar++) {
        int x = bar * WIDTH / 8 + WIDTH / 16;
        const uint8_t *p = rgb + (HEIGHT / 4 * WIDTH + x) * 3;
        printf("video: bar %d: got %d,%d,%d expected %d,%d,%d\n", bar, p[0], p[1], p[2],
               BARS[bar][0], BARS[bar][1], BARS[bar][2]);
        for (int c = 0; c < 3; c++) {
            int d = abs((int)p[c] - (int)BARS[bar][c]);
            worst = d > worst ? d : worst;
        }
    }
    printf("video: largest channel difference %d (tolerance %d)\n", worst, TOLERANCE);
    if (worst > TOLERANCE)
        fail("colour bars are wrong");
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc != 4) {
        fprintf(stderr, "usage: %s <bars.mkv> <chinese.srt> <output-dir>\n", argv[0]);
        return 2;
    }
    mpv_handle *ctx = mpv_create();
    if (!ctx)
        fail("mpv_create");
    /* What the application sets, plus the software device. */
    const char *options[][2] = {
        {"config", "no"},
        {"terminal", "no"},
        {"idle", "yes"},
        {"pause", "yes"},
        {"ao", "wasapi,null"},
        {"hwdec", "d3d11va"},
        {"vo", "gpu-next"},
        {"gpu-api", "d3d11"},
        {"gpu-context", "d3d11"},
        {"d3d11-output-mode", "composition"},
        {"d3d11-composition-size", "640x360"},
        {"d3d11-warp", "yes"},
        {"sub-font", "Microsoft YaHei UI"},
        {"osd-level", "0"},
        {"sub-visibility", "no"},
    };
    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++)
        check(mpv_set_option_string(ctx, options[i][0], options[i][1]), options[i][0]);
    check(mpv_initialize(ctx), "mpv_initialize");
    check(mpv_request_log_messages(ctx, "v"), "request log messages");

    const char *load[] = {"loadfile", argv[1], NULL};
    check(mpv_command(ctx, load), "loadfile");
    for (int i = 0; i < 300 && !restarted; i++)
        pump(ctx, 0.1);
    if (!restarted)
        fail("playback did not start");
    const char *add[] = {"sub-add", argv[2], NULL};
    check(mpv_command(ctx, add), "sub-add");
    pump(ctx, 2.0);

    expect_string(ctx, "current-vo", "gpu-next");
    expect_string(ctx, "current-gpu-context", "d3d11");

    int64_t pointer = 0;
    check(mpv_get_property(ctx, "display-swapchain", MPV_FORMAT_INT64, &pointer),
          "display-swapchain");
    if (!pointer)
        fail("display-swapchain is null");
    IDXGISwapChain *swapchain = (IDXGISwapChain *)(intptr_t)pointer;
    IDXGISwapChain_AddRef(swapchain);
    prepare_device(swapchain);

    redraw(ctx);
    uint8_t *plain = shot(swapchain, argv[3], "plain");
    check_bars(plain);

    check(mpv_set_property_string(ctx, "sub-visibility", "yes"), "sub-visibility");
    redraw(ctx);
    uint8_t *subbed = shot(swapchain, argv[3], "subtitled");

    long changed = 0;
    for (size_t i = (size_t)WIDTH * (HEIGHT * 2 / 3) * 3; i < (size_t)WIDTH * HEIGHT * 3; i += 3)
        if (abs(subbed[i] - plain[i]) + abs(subbed[i + 1] - plain[i + 1]) +
                abs(subbed[i + 2] - plain[i + 2]) > 60)
            changed++;
    printf("video: %ld pixels changed by the subtitle\n", changed);
    if (changed < 200)
        fail("the subtitle was not drawn");
    if (!chinese_font)
        fail("no Chinese font was selected for the subtitle");
    if (glyph_failure)
        fail("the subtitle has missing glyphs");

    free(plain);
    free(subbed);
    IDXGISwapChain_Release(swapchain);
    mpv_terminate_destroy(ctx);
    printf("video: PASS\n");
    return 0;
}
