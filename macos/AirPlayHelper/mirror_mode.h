// Shared by both desktop helpers. Included after stateLock and raop.h.
static struct mirror_mode { int width, height, fps; } mirrorMode = {1920,1080,60};

static bool setMirrorMode(const char *value) {
    int w, h, fps;
    char extra;
    if (!value || sscanf(value, "%4d %4d %2d %c", &w, &h, &fps, &extra) != 3 ||
        w < 240 || h < 240 || w > 5120 || h > 5120 || (w > 2880 && h > 2880) ||
        (w | h) & 1 || (fps != 30 && fps != 60)) return false;
    pthread_mutex_lock(&stateLock);
    mirrorMode = (struct mirror_mode){w,h,fps};
    pthread_mutex_unlock(&stateLock);
    return true;
}

// Only the HTTP thread mutates the live RAOP plist, before serializing /info.
void qs_apply_mirror_mode(void *ctx) {
    pthread_mutex_lock(&stateLock);
    struct mirror_mode mode = mirrorMode;
    pthread_mutex_unlock(&stateLock);
    raop_set_plist(ctx,"width",mode.width);
    raop_set_plist(ctx,"height",mode.height);
    raop_set_plist(ctx,"refreshRate",mode.fps);
    raop_set_plist(ctx,"maxFPS",mode.fps);
}
