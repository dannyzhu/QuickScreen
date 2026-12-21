// UxPlay has already built its FCUP request table. Reorder only the master
// presented to AVPlayer, without changing playlist lookup or download order.
#define store_master_playlist upstream_store_master_playlist
#include "airplay_video.c"
#undef store_master_playlist

typedef struct {
    const char *start, *stop; // stream tag and URI, excluding URI line ending
    unsigned rank;
    uint64_t bandwidth, height;
    bool compatible, vp9;
} Variant;

static bool positive(const char *begin, const char *end, uint64_t *result) {
    uint64_t n = 0;
    for (const char *p = begin; p < end; ++p) {
        unsigned digit = (unsigned)(*p - '0');
        if (digit > 9 || n > (UINT64_MAX - digit) / 10) return false;
        n = n * 10 + digit;
    }
    *result = n;
    return n != 0;
}

// Quoted CODECS may list audio first. Compare complete codec identifiers.
static bool compatibleVideo(const char *begin, const char *end, bool *vp9) {
    while (begin < end) {
        while (begin < end && *begin == ' ') ++begin;
        const char *stop = memchr(begin, ',', end - begin);
        if (!stop) stop = end;
        if ((stop - begin == 4 || (stop - begin > 4 && begin[4] == '.')) &&
            !strncasecmp(begin, "vp09", 4)) *vp9 = true;
        if ((stop - begin == 4 || (stop - begin > 4 && begin[4] == '.')) &&
            (!strncasecmp(begin, "avc1", 4) || !strncasecmp(begin, "avc3", 4) ||
             !strncasecmp(begin, "hvc1", 4) || !strncasecmp(begin, "hev1", 4))) return true;
        if (stop == end) break;
        begin = stop + 1;
    }
    return false;
}

static bool score(Variant *v, const char *p, const char *end) {
    bool compatible = false, sawCodecs = false;
    uint64_t width = 0, height = 0;
    if (p >= end || end[-1] == ',') return false;
    hls_attr_t attr;
    while (p < end) {
        if (next_hls_attr(&p,end,&attr) != 1 || !attr.value_len) return false;
        if (hls_attr_is(&attr,"BANDWIDTH")) {
            if (v->bandwidth || !positive(attr.value,attr.stop,&v->bandwidth)) return false;
        } else if (hls_attr_is(&attr,"RESOLUTION")) {
            const char *x = memchr(attr.value,'x',attr.value_len);
            if (width || !x || !positive(attr.value,x,&width) || !positive(x+1,attr.stop,&height)) return false;
        } else if (hls_attr_is(&attr,"CODECS")) {
            if (sawCodecs || attr.value_len < 3 || *attr.value != '"') return false;
            sawCodecs = true;
            compatible = compatibleVideo(attr.value + 1,attr.stop - 1,&v->vp9);
        }
    }
    if (!v->bandwidth) return false;
    const uint64_t shortSide = width < height ? width : height;
    const uint64_t longSide = width < height ? height : width;
    v->height = shortSide;
    v->compatible = compatible;
    if (shortSide == 1080 && longSide <= 1920 && v->bandwidth <= 6000000) v->rank = 2;
    if (shortSide == 720 && longSide <= 1280 && v->bandwidth <= 5000000) v->rank = 1;
    if (v->rank && compatible) v->rank += 2;
    return true;
}

static slice_t nextLine(const char **cursor) {
    slice_t line = {.first=*cursor};
    const char *lf = strchr(*cursor,'\n');
    line.last = lf ? lf : *cursor + strlen(*cursor);
    *cursor = lf ? lf + 1 : line.last;
    return line;
}

// Unknown tags and comments stay in place. An invalid pair anywhere means
// the complete master is left unchanged, even if a candidate was found.
static int nextVariant(const char **cursor, Variant *v) {
    static const char tag[] = "#EXT-X-STREAM-INF";
    while (**cursor) {
        slice_t line = nextLine(cursor);
        const char *end = line_end(&line);
        if (line.first == end) continue;
        if (*line.first != '#') return -1;
        if (strncmp(line.first,tag,sizeof tag - 1)) continue;
        const char *colon = line.first + sizeof tag - 1;
        if (colon >= end || *colon != ':') return -1;
        *v = (Variant){.start=line.first};
        if (!score(v,colon+1,end)) return -1;
        slice_t uri = nextLine(cursor);
        v->stop = line_end(&uri);
        if (uri.first == v->stop || *uri.first == '#') return -1;
        for (const char *p = uri.first; p < v->stop; ++p)
            if ((unsigned char)*p <= ' ' || *p == 127) return -1;
        return 1;
    }
    return 0;
}

// AVPlayer can discard minutes of HD buffer to switch to a thumbnail-sized
// rendition. Keep a low-cost SD fallback. Never prune an SD-only source, a
// master missing that fallback, audio-only entries or unknown resolutions.
static void omitTinyVariants(char *master) {
    const char *scan = master;
    Variant stream;
    bool hd = false, sd = false, tiny = false;
    int status;
    while ((status = nextVariant(&scan, &stream)) == 1) {
        if (stream.height > 0 && stream.height < 480) tiny = true;
        if (!stream.compatible) continue;
        if (stream.rank) hd = true;
        if (stream.height == 480 && stream.bandwidth <= 1800000) sd = true;
    }
    if (status < 0 || !hd || !sd || !tiny) return;

    scan = master;
    char *write = master;
    const char *begin = master;
    while (nextVariant(&scan, &stream) == 1) {
        if (!stream.height || stream.height >= 480) continue;
        size_t count = stream.start - begin;
        memmove(write, begin, count);
        write += count;
        begin = scan;
    }
    memmove(write, begin, strlen(begin) + 1);
}

static void preferStartupVariant(char *master, bool vp9Only) {
    const char *cursor = master;
    slice_t header = nextLine(&cursor);
    if (line_end(&header) - header.first != 7 || memcmp(header.first, "#EXTM3U",7)) return;

    if (vp9Only) omitTinyVariants(master);
    Variant best = {0}, first = {0}, current;
    int status;
    while ((status = nextVariant(&cursor,&current)) > 0) {
        if (vp9Only && !current.vp9) continue;
        if (!first.start) first = current;
        if (current.rank > best.rank ||
            (current.rank == best.rank && current.bandwidth < best.bandwidth)) best = current;
    }
    if (status < 0 || !best.start || best.start == first.start) return;

    // Rotate just the variant pairs. The non-variant lines, slot separators
    // (including CRLF) and final newline remain byte-for-byte intact.
    size_t span = best.stop - first.start;
    char *copy = malloc(span);
    if (!copy) return;
    char *dst = copy;
    Variant source = best;
    cursor = first.start;
    const char *gap = cursor;
    while (nextVariant(&cursor,&current) == 1) {
        size_t separator = current.start - gap;
        memcpy(dst,gap,separator);
        dst += separator;
        size_t length = source.stop - source.start;
        memcpy(dst,source.start,length);
        dst += length;
        if (current.start == best.start) break;
        gap = current.stop;
        source = current;
    }
    memcpy(master + (first.start - master),copy,span);
    free(copy);
}

void store_master_playlist(airplay_video_t *video, char *master) {
    if (master) {
        // AVFoundation may choose a codec family before looking at the first
        // eligible rendition. Keep a suitable HD entry first in both ladders.
        preferStartupVariant(master, true);
        preferStartupVariant(master, false);
    }
    upstream_store_master_playlist(video,master);
}
