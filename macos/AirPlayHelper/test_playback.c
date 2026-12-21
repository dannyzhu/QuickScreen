// Offline test: drive the helper's playback callbacks without a listening socket.
#define main unusedReceiver
#include "receiver.c"
#undef main
#include "http_session.c"

static int failures;
#define CHECK(expression) do { if (!(expression)) { \
    fprintf(stderr, "line %d failed: %s\n", __LINE__, #expression); failures++; } } while (0)

static void checkPlaybackFlags(void) {
    playback_info_t report;
    play(NULL, "http://localhost:12345/master.m3u8", 23);
    playbackInfo(NULL,&report);
    CHECK(report.position == 23 && report.rate == 1 && report.playback_buffer_empty);
    command("P 23 52 1.5 0 1");
    playbackInfo(NULL,&report);
    CHECK(report.rate == 1.5 && !report.ready_to_play && report.playback_buffer_empty);
    command("P 24 52 1.5 1 1");
    playbackInfo(NULL,&report);
    CHECK(report.rate == 1.5 && report.ready_to_play && !report.playback_likely_to_keep_up);
    rate(NULL,0);
    playbackInfo(NULL,&report);
    CHECK(report.rate == 0);
    command("P 25 52 0 1 1");
    playbackInfo(NULL,&report);
    CHECK(report.rate == 0);
    rate(NULL,1);
    scrub(NULL,40);
    playbackInfo(NULL,&report);
    CHECK(report.rate == 1 && report.position == 40);
    end(NULL);
    playbackInfo(NULL,&report);
    CHECK(report.rate == 0);
}

static void checkFCUPHeartbeat(void) {
    http_connection_t eventConnection = {0};
    reverse = &eventConnection;
    strcpy(controllerID, "original-event-id");
    requestSession = "rotated-play-id";
    qs_watch_controller(true);
    CHECK(ownsPlayback);
    CHECK(sameSession());
    requestSession = "original-event-id";
    CHECK(sameSession());
    requestSession = "other-phone";
    CHECK(!sameSession());
    qs_watch_controller(false);
    CHECK(!ownsPlayback);
    requestSession = "rotated-play-id";
    CHECK(!sameSession());
    reverse = NULL;
    requestSession = NULL;
}

int main(void) {
    output = fopen("/dev/null", "wb");
    if (!output) return 2;
    checkPlaybackFlags();
    checkFCUPHeartbeat();
    fclose(output);
    return failures ? 1 : 0;
}
