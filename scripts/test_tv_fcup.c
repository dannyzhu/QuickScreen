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
    free(master);
    airplay_video_destroy(v);
}
