// Single helper process, single UxPlay HTTP thread. The public RAOP callbacks
// identify no socket. Decorate the HTTP callbacks, where the connection role
// and original request are both available, without changing the vendor files.
#define httpd_init upstream_httpd_init
#include "httpd.c"
#undef httpd_init
#include <netinet/tcp.h>

static httpd_t *server;
static httpd_callbacks_t upstream;
static http_connection_t *reverse;
static const char *requestSession;
static char controllerID[1025]; // Same header bound as UxPlay.
static char playbackID[sizeof controllerID];
static bool ownsPlayback;
void qs_controller_changed(bool connected);
void qs_apply_mirror_mode(void *ctx);

static bool sameSession(void) {
    return requestSession && ((controllerID[0] && !strcmp(requestSession, controllerID)) ||
                              (ownsPlayback && playbackID[0] && !strcmp(requestSession, playbackID)));
}

// Called synchronously by the renderer callback inside upstream.conn_request.
// FCUP /action can carry a rotated session ID. The local master playlist always
// belongs to the current reverse channel. Direct HTTP without /reverse does not.
void qs_watch_controller(bool localPlaylist) {
    // UxPlay validates /action against the active /play session. Its identifier
    // can differ from /reverse, e.g. when resuming after an ad. Only the
    // accepted renderer callback can associate the alternate heartbeat ID.
    playbackID[0] = 0;
    ownsPlayback = reverse && (localPlaylist || sameSession());
    if (ownsPlayback && localPlaylist && requestSession)
        snprintf(playbackID, sizeof playbackID, "%s", requestSession);
}

static void trackRequest(void *client, http_request_t *request, http_response_t **response) {
    const char *url = http_request_get_url(request);
    if (url && !strncmp(url, "/info", 5)) qs_apply_mirror_mode(upstream.opaque);
    requestSession = http_request_get_header(request, "X-Apple-Session-ID");
    upstream.conn_request(client, request, response);
    if (httpd_get_connection_by_type(server, CONNECTION_TYPE_EVENT, 1) == client) {
        for (int i = 0; i < server->max_connections; ++i) {
            http_connection_t *connection = &server->connections[i];
            if (connection->user_data != client) continue;
            if (reverse != connection) {
                // A fresh /reverse can supersede a socket before its destructor.
                if (ownsPlayback && sameSession()) qs_controller_changed(true);
                reverse = connection;
                snprintf(controllerID, sizeof controllerID, "%s", requestSession ? requestSession : "");
                int fd = connection->socket_fd;
                int on = 1, idle = 10, interval = 3, count = 3;
                setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on);
                setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof idle);
                setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, sizeof interval);
                setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &count, sizeof count);
            }
            break;
        }
    } else if (reverse && sameSession()) {
        // UxPlay expires sockets after 60s of silence. A long VOD may have
        // /playback-info traffic but no more FCUP transfers on the event socket.
        reverse->last_active = time(NULL);
    }
    requestSession = NULL;
}

static void trackClose(void *client) {
    if (reverse && reverse->user_data == client) {
        reverse = NULL;
        if (ownsPlayback) qs_controller_changed(false);
    }
    upstream.conn_destroy(client);
}

httpd_t *httpd_init(logger_t *logger, httpd_callbacks_t *callbacks, int nohold) {
    upstream = *callbacks;
    httpd_callbacks_t tracked = *callbacks;
    tracked.conn_request = trackRequest;
    tracked.conn_destroy = trackClose;
    server = upstream_httpd_init(logger, &tracked, nohold);
    return server;
}
