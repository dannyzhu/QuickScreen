// Test the Android implementation without the desktop master ordering wrapper.
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include "raop.h"
#include "airplay_video.h"

#define PREFIX "mlhls://fixture.invalid"
#define SEGMENT "#EXTM3U\n#EXTINF:6.0,\nhttps://segments.invalid/1\n"
#define VARIANT(SIZE, PATH) "#EXT-X-STREAM-INF:RESOLUTION=" SIZE ",AUDIO=\"main\",BANDWIDTH=1000000\n" PREFIX PATH "\n"

int main(void) {
    char source[] = "#EXTM3U\n"
        "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"cc\",URI=\"" PREFIX "/en.m3u8\"\n"
        "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"main\",DEFAULT=YES,URI=\"" PREFIX "/default.m3u8\"\n"
        "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"main\",URI=\"" PREFIX "/alternate.m3u8\"\n"
        VARIANT("3840x2160", "/4k.m3u8")
        VARIANT("1920x1080", "/1080.m3u8")
        VARIANT("1280x720", "/720.m3u8");
    int context = 0, count = 0;
    airplay_video_t *v = airplay_video_init((raop_t *)&context, 7000, "en", "en", "en");
    set_uri_prefix(v, PREFIX, strlen(PREFIX));
    begin_fcup(v);
    char **uris = NULL;
    assert(!create_media_uri_table(PREFIX, source, strlen(source), &uris, &count));
    store_master_playlist(v, adjust_master_playlist(source, strlen(source), PREFIX, get_uri_local_prefix(v)));
    create_media_data_store(v, uris, count);
    free(uris);
    int a = fcup_next_request(v), hd = fcup_next_request(v);
    assert(!strcmp(get_media_uri_by_num(v, a), PREFIX "/default.m3u8"));
    assert(!strcmp(get_media_uri_by_num(v, hd), PREFIX "/1080.m3u8"));
    assert(fcup_next_request(v) == -1);
    fcup_complete(v, a, NULL);
    int backup = fcup_next_request(v);
    assert(!strcmp(get_media_uri_by_num(v, backup), PREFIX "/alternate.m3u8"));
    fcup_complete(v, hd, strdup(SEGMENT));
    assert(!fcup_start_ready(v));
    fcup_complete(v, backup, strdup(SEGMENT));
    assert(fcup_start_ready(v) && !fcup_start_ready(v));
    assert(fcup_pending(v, "/4k.m3u8") && !fcup_pending(v, "/default.m3u8"));
    char *master = fcup_copy_master(v);
    assert(!strstr(master, "default.m3u8") && strstr(master, "alternate.m3u8") &&
           strstr(master, "4k.m3u8") && strstr(master, "en.m3u8"));
    assert(strstr(master, "1080.m3u8") && strstr(master, "720.m3u8"));
    assert(strstr(master, "1080.m3u8") < strstr(master, "4k.m3u8"));
    assert(strstr(master, "4k.m3u8") < strstr(master, "720.m3u8"));
    while ((hd = fcup_next_request(v)) >= 0) fcup_complete(v, hd, strdup(SEGMENT));
    char *fixed = fcup_copy_master_at_height(v, 2160);
    assert(fixed && strstr(fixed, "/4k.m3u8") && !strstr(fixed, "/1080.m3u8") && !strstr(fixed, "/720.m3u8"));
    assert(strstr(fixed, "/alternate.m3u8") && strstr(fixed, "/en.m3u8") && !strstr(fixed, "/default.m3u8"));
    free(fixed);
    assert(!fcup_copy_master_at_height(v, 1440));
    char *again = fcup_copy_master(v);
    assert(!strcmp(again, master));
    free(again);
    free(master);
    airplay_video_destroy(v);

    // No external audio, CRLF separators, and no newline after the ready URI.
    char last[] = "#EXTM3U\r\n"
        "#EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=640x360\r\n" PREFIX "/low.m3u8\r\n"
        "#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720\r\n" PREFIX "/hd.m3u8";
    v = airplay_video_init((raop_t *)&context, 7000, "en", "en", "en");
    set_uri_prefix(v, PREFIX, strlen(PREFIX));
    begin_fcup(v);
    assert(!create_media_uri_table(PREFIX, last, strlen(last), &uris, &count));
    store_master_playlist(v, adjust_master_playlist(last, strlen(last), PREFIX, get_uri_local_prefix(v)));
    create_media_data_store(v, uris, count);
    free(uris);
    hd = fcup_next_request(v);
    assert(!strcmp(get_media_uri_by_num(v, hd), PREFIX "/hd.m3u8"));
    fcup_complete(v, hd, strdup(SEGMENT));
    assert(fcup_start_ready(v));
    master = fcup_copy_master(v);
    assert(strstr(master, "/hd.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=300000,"));
    assert(strstr(master, "/low.m3u8\r\n"));
    fixed = fcup_copy_master_at_height(v, 720);
    assert(fixed && strstr(fixed, "/hd.m3u8") && !strstr(fixed, "/low.m3u8"));
    free(fixed);
    free(master);
    airplay_video_destroy(v);
}
