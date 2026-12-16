#ifndef ANDROID_DNSSD_SHIM_H
#define ANDROID_DNSSD_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct android_dnssd_callbacks_s {
    /**
     * Called when UxPlay registers _airplay._tcp. or _raop._tcp.
     * service_type: "_airplay._tcp." or "_raop._tcp."
     * instance_name: e.g. "RoomName" or "AABBCCDDEEFF@RoomName"
     * port: actual bound TCP port
     * txt_wire: RFC 6763 length-prefixed TXT bytes (<len>key=value...)
     * txt_len: byte length of txt_wire
     * Returns 0 on success, non-zero on failure.
     */
    int (*on_register_service)(
        void *user_data,
        const char *service_type,
        const char *instance_name,
        uint16_t port,
        const uint8_t *txt_wire,
        int txt_len
    );

    /**
     * Called when UxPlay unregisters _airplay._tcp. or _raop._tcp.
     */
    void (*on_unregister_service)(
        void *user_data,
        const char *service_type
    );
} android_dnssd_callbacks_t;

void android_dnssd_set_callbacks(const android_dnssd_callbacks_t *callbacks, void *user_data);

#ifdef __cplusplus
}
#endif

#endif /* ANDROID_DNSSD_SHIM_H */
