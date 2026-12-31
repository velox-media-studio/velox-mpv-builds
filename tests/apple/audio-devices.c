// Ask CoreAudio for device names, both ways mpv does it, without making sound:
// read audio-device-list, then open a device that does not exist.
// usage: audio-devices SILENT_WAV

#include <mpv/client.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int fail(const char *what) {
    fprintf(stderr, "audio devices: %s\n", what);
    return 1;
}

int main(int argc, char **argv) {
    if (argc != 2)
        return fail("usage: audio-devices SILENT_WAV");
    alarm(60);

    mpv_handle *mpv = mpv_create();
    if (!mpv)
        return fail("mpv_create failed");
    mpv_set_option_string(mpv, "vo", "null");
    mpv_set_option_string(mpv, "idle", "yes");
    mpv_set_option_string(mpv, "volume", "0");
    mpv_set_option_string(mpv, "audio-fallback-to-null", "no");
    if (mpv_initialize(mpv) < 0)
        return fail("mpv_initialize failed");

    char *list = mpv_get_property_string(mpv, "audio-device-list");
    if (!list || !strstr(list, "\"auto\""))
        return fail("no audio-device-list");
    printf("audio-device-list: %zu bytes\n", strlen(list));
    mpv_free(list);

    // Selecting by name converts the name the other way.
    mpv_set_property_string(mpv, "ao", "coreaudio");
    mpv_set_property_string(mpv, "audio-device", "coreaudio/velox-no-such-device");
    const char *load[] = {"loadfile", argv[1], NULL};
    if (mpv_command(mpv, load) < 0)
        return fail("loadfile failed");
    for (;;) {
        mpv_event *event = mpv_wait_event(mpv, 30);
        if (event->event_id == MPV_EVENT_END_FILE)
            break;
        if (event->event_id == MPV_EVENT_NONE || event->event_id == MPV_EVENT_SHUTDOWN)
            return fail("the file did not end");
    }

    mpv_terminate_destroy(mpv);
    puts("audio devices: all checks passed");
    return 0;
}
