// Run with a Dolby Digital Plus JOC fixture. No window is created and audio stays muted.
#import <Foundation/Foundation.h>
#include <mpv/client.h>
#include <string.h>

static void check(bool passed, const char *description)
{
    if (!passed) {
        fprintf(stderr, "FAIL: %s\n", description);
        exit(1);
    }
}

static bool property_is(mpv_handle *player, const char *name, const char *value)
{
    char *result = mpv_get_property_string(player, name);
    bool equal = result && strcmp(result, value) == 0;
    mpv_free(result);
    return equal;
}

static void wait_for_audio(mpv_handle *player, bool compressed, double minimumTime)
{
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while (deadline.timeIntervalSinceNow > 0) {
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
            double position = 0;
            if (mpv_get_property(player, "time-pos", MPV_FORMAT_DOUBLE, &position) < 0 ||
                position < minimumTime || !property_is(player, "current-ao", "avfoundation"))
                continue;
            char *format = mpv_get_property_string(player, "audio-out-params/format");
            bool matches = format && ((strcmp(format, "spdif-eac3") == 0) == compressed);
            mpv_free(format);
            if (matches) return;
        }
    }
    char *position = mpv_get_property_string(player, "time-pos");
    char *format = mpv_get_property_string(player, "audio-out-params/format");
    fprintf(stderr, "Expected %.2fs, observed %s (%s)\n", minimumTime,
            position ? position : "unavailable", format ? format : "unavailable");
    mpv_free(position);
    mpv_free(format);
    check(false, compressed ? "native E-AC-3 playback" : "PCM playback");
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        check(argc == 2 || argc == 3, "expected an Atmos movie and an optional plain E-AC-3 track ID");
        mpv_handle *player = mpv_create();
        check(player, "create player");
        mpv_set_option_string(player, "config", "no");
        mpv_set_option_string(player, "load-scripts", "no");
        mpv_set_option_string(player, "ao", "avfoundation");
        mpv_set_option_string(player, "vo", "null");
        mpv_set_option_string(player, "volume", "0");
        mpv_set_option_string(player, "mute", "yes");
        mpv_set_option_string(player, "msg-level", "ao/avfoundation=v");
        mpv_set_option_string(player, "terminal", "yes");
        check(mpv_initialize(player) >= 0, "initialize player");
        int nativeEnabled = 0;
        check(mpv_get_property(player, "options/ao-avfoundation-native-atmos", MPV_FORMAT_FLAG,
                               &nativeEnabled) >= 0 && nativeEnabled, "native Atmos capability");
        const char *load[] = {"loadfile", argv[1], NULL};
        check(mpv_command(player, load) >= 0, "load fixture");
        wait_for_audio(player, false, 0.15);
        char *profile = mpv_get_property_string(player, "current-tracks/audio/codec-profile");
        check(profile && strstr(profile, "Atmos"), "source profile reports Atmos");
        mpv_free(profile);
        check(mpv_set_property_string(player, "audio-spdif", "eac3") >= 0, "enable Atmos");
        wait_for_audio(player, true, 2.0);
        check(mpv_set_property_string(player, "pause", "yes") >= 0, "pause");
        const char *seek[] = {"seek", "9", "absolute+exact", NULL};
        check(mpv_command(player, seek) >= 0, "seek while paused");
        check(mpv_set_property_string(player, "pause", "no") >= 0, "resume");
        wait_for_audio(player, true, 11.0);
        check(mpv_set_property_string(player, "audio-spdif", "") >= 0, "disable Atmos");
        wait_for_audio(player, false, 12.0);
        if (argc == 3) {
            check(mpv_set_property_string(player, "aid", argv[2]) >= 0, "select plain E-AC-3 track");
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
            bool plain = false;
            while (!plain && deadline.timeIntervalSinceNow > 0) {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
                char *selectedProfile = mpv_get_property_string(player, "current-tracks/audio/codec-profile");
                plain = property_is(player, "aid", argv[2]) &&
                    property_is(player, "current-tracks/audio/codec", "eac3") &&
                    (!selectedProfile || !strstr(selectedProfile, "Atmos"));
                mpv_free(selectedProfile);
            }
            check(plain, "ordinary E-AC-3 must not qualify as Atmos");
        }
        mpv_terminate_destroy(player);
        puts("PASS: E-AC-3 JOC profile, native playback, paused seek, resume and PCM fallback");
    }
}
