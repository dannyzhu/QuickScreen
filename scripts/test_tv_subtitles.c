// macOS: clang -Wl,-dead_strip -Ilib test_tv_subtitles.c lib/{airplay_video,logger}.c
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include "raop.h"
#include "airplay_video.h"

int main(void) {
    const char *english = "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"English, CC\",LANGUAGE=\"en\",DEFAULT=YES,AUTOSELECT=YES,URI=\"en.m3u8\"\n";
    const char *chinese = "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"中文\",LANGUAGE=\"zh-Hans\",DEFAULT=NO,AUTOSELECT=NO,URI=\"zh.m3u8\"\n";
    char *master = calloc(1024, 1);
    strcpy(master, "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"English\",LANGUAGE=\"en\",URI=\"audio.m3u8\"\n");
    strcat(master, english);
    strcat(master, chinese);
    strcat(master, "#EXT-X-STREAM-INF:BANDWIDTH=1200000,AUDIO=\"a\",SUBTITLES=\"s\"\nvideo.m3u8\n");
    // No network operations are needed by the playlist API.
    int context = 0;
    airplay_video_t *video = airplay_video_init((raop_t *)&context, 7000, "en", "en", "en");
    char *result = select_master_playlist_language(video, master);
    assert(result && strstr(result, english) && strstr(result, chinese));
    assert(strstr(result, "audio.m3u8\",DEFAULT=YES,AUTOSELECT=YES"));
    assert(strstr(result, "SUBTITLES=\"s\"\nvideo.m3u8"));
    free(result);
    airplay_video_destroy(video);
}
