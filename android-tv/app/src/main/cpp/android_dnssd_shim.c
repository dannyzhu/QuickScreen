#include "android_dnssd_shim.h"

#include <android/log.h>
#include <assert.h>
#include <pthread.h>
#include <openssl/sha.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dnssd.h"
#include "dnssdint.h"
#include "utils.h"

#define DNSSD_LOG_TAG "UxPlayDnssdShim"
#define DLOGI(...) __android_log_print(ANDROID_LOG_INFO, DNSSD_LOG_TAG, __VA_ARGS__)
#define DLOGW(...) __android_log_print(ANDROID_LOG_WARN, DNSSD_LOG_TAG, __VA_ARGS__)
#define DLOGE(...) __android_log_print(ANDROID_LOG_ERROR, DNSSD_LOG_TAG, __VA_ARGS__)

#define MAX_TXT_WIRE_LEN 1024
#define MAX_INSTANCE_NAME 256

typedef struct txt_buf_s {
    uint8_t bytes[MAX_TXT_WIRE_LEN];
    int length;
} txt_buf_t;

typedef struct dnssd_private_s {
    txt_buf_t raop_record;
    txt_buf_t airplay_record;

    char raop_instance[MAX_INSTANCE_NAME];
    char airplay_instance[MAX_INSTANCE_NAME];

    unsigned short raop_port;
    unsigned short airplay_port;
    int raop_registered;
    int airplay_registered;
} dnssd_private_t;

static pthread_mutex_t g_cb_mutex = PTHREAD_MUTEX_INITIALIZER;
static android_dnssd_callbacks_t g_callbacks = { NULL, NULL };
static void *g_cb_user_data = NULL;

void android_dnssd_set_callbacks(const android_dnssd_callbacks_t *callbacks, void *user_data) {
    pthread_mutex_lock(&g_cb_mutex);
    if (callbacks) {
        g_callbacks = *callbacks;
        g_cb_user_data = user_data;
    } else {
        g_callbacks.on_register_service = NULL;
        g_callbacks.on_unregister_service = NULL;
        g_cb_user_data = NULL;
    }
    pthread_mutex_unlock(&g_cb_mutex);
}

static int txt_buf_add(txt_buf_t *buf, const char *key, const char *value) {
    if (!buf || !key) return -1;
    if (!value) value = "";

    size_t klen = strlen(key);
    size_t vlen = strlen(value);
    size_t entry_len = klen + 1 + vlen;
    if (entry_len > 255) return -1;
    if (buf->length + 1 + (int)entry_len > MAX_TXT_WIRE_LEN) return -1;

    buf->bytes[buf->length++] = (uint8_t)entry_len;
    memcpy(buf->bytes + buf->length, key, klen);
    buf->length += (int)klen;
    buf->bytes[buf->length++] = '=';
    memcpy(buf->bytes + buf->length, value, vlen);
    buf->length += (int)vlen;
    return 0;
}

static int build_raop_txt(dnssd_t *dnssd_public) {
    assert(dnssd_public && dnssd_public->dnssd_private);
    dnssd_private_t *priv = (dnssd_private_t *)dnssd_public->dnssd_private;

    char features[32] = {0};
    const char *pw = "false";
    const char *sf = RAOP_SF;
    switch (dnssd_public->pin_pw) {
        case 1:
            pw = "true";
            sf = "0x8c";
            break;
        case 2:
        case 3:
            pw = "true";
            sf = "0x84";
            break;
        default:
            break;
    }

    snprintf(features, sizeof(features), "0x%X,0x%X", dnssd_public->features1, dnssd_public->features2);
    priv->raop_record.length = 0;

    int rc = 0;
    rc |= txt_buf_add(&priv->raop_record, "ch", RAOP_CH);
    rc |= txt_buf_add(&priv->raop_record, "cn", RAOP_CN);
    rc |= txt_buf_add(&priv->raop_record, "da", RAOP_DA);
    rc |= txt_buf_add(&priv->raop_record, "et", RAOP_ET);
    rc |= txt_buf_add(&priv->raop_record, "vv", RAOP_VV);
    rc |= txt_buf_add(&priv->raop_record, "ft", features);
    rc |= txt_buf_add(&priv->raop_record, "am", GLOBAL_MODEL);
    rc |= txt_buf_add(&priv->raop_record, "md", RAOP_MD);
    rc |= txt_buf_add(&priv->raop_record, "rhd", RAOP_RHD);
    rc |= txt_buf_add(&priv->raop_record, "pw", pw);
    rc |= txt_buf_add(&priv->raop_record, "sr", RAOP_SR);
    rc |= txt_buf_add(&priv->raop_record, "ss", RAOP_SS);
    rc |= txt_buf_add(&priv->raop_record, "sv", RAOP_SV);
    rc |= txt_buf_add(&priv->raop_record, "tp", RAOP_TP);
    rc |= txt_buf_add(&priv->raop_record, "txtvers", RAOP_TXTVERS);
    rc |= txt_buf_add(&priv->raop_record, "sf", sf);
    rc |= txt_buf_add(&priv->raop_record, "vs", RAOP_VS);
    rc |= txt_buf_add(&priv->raop_record, "vn", RAOP_VN);
    if (dnssd_public->pk && dnssd_public->pk[0] != '\0') {
        rc |= txt_buf_add(&priv->raop_record, "pk", dnssd_public->pk);
    }
    return rc;
}

static int build_airplay_txt(dnssd_t *dnssd_public) {
    assert(dnssd_public && dnssd_public->dnssd_private);
    dnssd_private_t *priv = (dnssd_private_t *)dnssd_public->dnssd_private;

    char device_id[3 * MAX_HWADDR_LEN] = {0};
    char features[32] = {0};

    if (utils_hwaddr_airplay(device_id, sizeof(device_id), dnssd_public->hw_addr, dnssd_public->hw_addr_len) < 0) {
        return -1;
    }

    snprintf(features, sizeof(features), "0x%X,0x%X", dnssd_public->features1, dnssd_public->features2);
    priv->airplay_record.length = 0;

    int rc = 0;
    rc |= txt_buf_add(&priv->airplay_record, "deviceid", device_id);
    rc |= txt_buf_add(&priv->airplay_record, "features", features);
    rc |= txt_buf_add(&priv->airplay_record, "pw", dnssd_public->pin_pw ? "true" : "false");
    rc |= txt_buf_add(&priv->airplay_record, "flags", "0x4");
    rc |= txt_buf_add(&priv->airplay_record, "model", GLOBAL_MODEL);
    if (dnssd_public->pk && dnssd_public->pk[0] != '\0') {
        rc |= txt_buf_add(&priv->airplay_record, "pk", dnssd_public->pk);
    }
    rc |= txt_buf_add(&priv->airplay_record, "pi", dnssd_public->pairing_id);
    rc |= txt_buf_add(&priv->airplay_record, "srcvers", AIRPLAY_SRCVERS);
    rc |= txt_buf_add(&priv->airplay_record, "vv", AIRPLAY_VV);
    return rc;
}

// UUIDv5 over the receiver's existing virtual deviceID. The old shared pi is
// used only as a namespace. Renaming the room must not change the pairing ID.
static int prepare_pairing_id(dnssd_t *receiver) {
    static const unsigned char ns[16] = {
        0x2e, 0x38, 0x80, 0x06, 0x13, 0xba, 0x40, 0x41,
        0x9a, 0x67, 0x25, 0xdd, 0x4a, 0x43, 0xd5, 0x36
    };
    unsigned char input[sizeof(ns) + 3 * MAX_HWADDR_LEN] = {0};
    memcpy(input, ns, sizeof(ns));
    char *name = (char *)input + sizeof(ns);
    if (utils_hwaddr_airplay(name, 3 * MAX_HWADDR_LEN, receiver->hw_addr, receiver->hw_addr_len) < 0) {
        return -1;
    }
    unsigned char id[SHA_DIGEST_LENGTH];
    if (!SHA1(input, sizeof(ns) + strlen(name), id)) return -1;
    id[6] = (id[6] & 0x0f) | 0x50;
    id[8] = (id[8] & 0x3f) | 0x80;
    snprintf(receiver->pairing_id, sizeof(receiver->pairing_id),
             "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
             id[0], id[1], id[2], id[3], id[4], id[5], id[6], id[7],
             id[8], id[9], id[10], id[11], id[12], id[13], id[14], id[15]);
    return 0;
}

static int prepare_names(dnssd_private_t *priv, dnssd_t *dnssd_public) {
    char hwaddr[2 * MAX_HWADDR_LEN + 1] = {0};
    if (utils_hwaddr_raop(hwaddr, sizeof(hwaddr), dnssd_public->hw_addr, dnssd_public->hw_addr_len) < 0) {
        return -1;
    }
    if (snprintf(priv->raop_instance, sizeof(priv->raop_instance), "%s@%s",
                 hwaddr, dnssd_public->name) >= (int)sizeof(priv->raop_instance)) {
        return -1;
    }
    if (snprintf(priv->airplay_instance, sizeof(priv->airplay_instance), "%s",
                 dnssd_public->name) >= (int)sizeof(priv->airplay_instance)) {
        return -1;
    }
    return 0;
}

static int invoke_register_cb(const char *service_type, const char *instance_name, uint16_t port, const txt_buf_t *txt) {
    pthread_mutex_lock(&g_cb_mutex);
    android_dnssd_callbacks_t cbs = g_callbacks;
    void *ud = g_cb_user_data;
    pthread_mutex_unlock(&g_cb_mutex);

    if (!cbs.on_register_service) {
        DLOGW("No Android NsdManager callback registered for %s (%s:%u)", service_type, instance_name, port);
        return -1;
    }
    return cbs.on_register_service(ud, service_type, instance_name, port, txt->bytes, txt->length);
}

static void invoke_unregister_cb(const char *service_type) {
    pthread_mutex_lock(&g_cb_mutex);
    android_dnssd_callbacks_t cbs = g_callbacks;
    void *ud = g_cb_user_data;
    pthread_mutex_unlock(&g_cb_mutex);

    if (cbs.on_unregister_service) {
        cbs.on_unregister_service(ud, service_type);
    }
}

void *dnssd_private_init(dnssd_t *dnssd_public, int *error) {
    if (error) *error = DNSSD_ERROR_NOERROR;
    dnssd_private_t *priv = (dnssd_private_t *)calloc(1, sizeof(dnssd_private_t));
    if (!priv) {
        if (error) *error = DNSSD_ERROR_OUTOFMEM;
        return NULL;
    }
    if (prepare_names(priv, dnssd_public) != 0 || prepare_pairing_id(dnssd_public) != 0) {
        free(priv);
        if (error) *error = DNSSD_ERROR_HWADDRLEN;
        return NULL;
    }
    return priv;
}

void dnssd_private_unregister(void *private_ptr) {
    dnssd_private_t *priv = (dnssd_private_t *)private_ptr;
    if (!priv) return;
    if (priv->airplay_registered) {
        invoke_unregister_cb("_airplay._tcp.");
        priv->airplay_registered = 0;
    }
    if (priv->raop_registered) {
        invoke_unregister_cb("_raop._tcp.");
        priv->raop_registered = 0;
    }
}

void dnssd_private_destroy(void *private_ptr) {
    if (!private_ptr) return;
    dnssd_private_unregister(private_ptr);
    free(private_ptr);
}

int dnssd_register_raop(dnssd_t *dnssd_public, unsigned short port) {
    if (!dnssd_public || !dnssd_public->dnssd_private) return -1;
    dnssd_private_t *priv = (dnssd_private_t *)dnssd_public->dnssd_private;
    if (build_raop_txt(dnssd_public) != 0) return -1;
    priv->raop_port = port;
    int rc = invoke_register_cb("_raop._tcp.", priv->raop_instance, port, &priv->raop_record);
    if (rc == 0) {
        priv->raop_registered = 1;
        DLOGI("Registered _raop._tcp. as '%s' on port %u", priv->raop_instance, port);
    } else {
        DLOGE("Failed to register _raop._tcp. as '%s' on port %u (rc=%d)", priv->raop_instance, port, rc);
    }
    return rc;
}

int dnssd_register_airplay(dnssd_t *dnssd_public, unsigned short port) {
    if (!dnssd_public || !dnssd_public->dnssd_private) return -1;
    dnssd_private_t *priv = (dnssd_private_t *)dnssd_public->dnssd_private;
    if (build_airplay_txt(dnssd_public) != 0) return -1;
    priv->airplay_port = port;
    int rc = invoke_register_cb("_airplay._tcp.", priv->airplay_instance, port, &priv->airplay_record);
    if (rc == 0) {
        priv->airplay_registered = 1;
        DLOGI("Registered _airplay._tcp. as '%s' on port %u", priv->airplay_instance, port);
    } else {
        DLOGE("Failed to register _airplay._tcp. as '%s' on port %u (rc=%d)", priv->airplay_instance, port, rc);
    }
    return rc;
}

void dnssd_unregister_raop(dnssd_t *dnssd_public) {
    if (!dnssd_public || !dnssd_public->dnssd_private) return;
    dnssd_private_t *priv = (dnssd_private_t *)dnssd_public->dnssd_private;
    if (priv->raop_registered) {
        invoke_unregister_cb("_raop._tcp.");
        priv->raop_registered = 0;
    }
}

void dnssd_unregister_airplay(dnssd_t *dnssd_public) {
    if (!dnssd_public || !dnssd_public->dnssd_private) return;
    dnssd_private_t *priv = (dnssd_private_t *)dnssd_public->dnssd_private;
    if (priv->airplay_registered) {
        invoke_unregister_cb("_airplay._tcp.");
        priv->airplay_registered = 0;
    }
}

const char *dnssd_get_raop_txt(dnssd_t *dnssd_public, int *length) {
    assert(dnssd_public && dnssd_public->dnssd_private);
    dnssd_private_t *priv = (dnssd_private_t *)dnssd_public->dnssd_private;
    if (priv->raop_record.length == 0) {
        build_raop_txt(dnssd_public);
    }
    *length = priv->raop_record.length;
    return (const char *)priv->raop_record.bytes;
}

const char *dnssd_get_airplay_txt(dnssd_t *dnssd_public, int *length) {
    assert(dnssd_public && dnssd_public->dnssd_private);
    dnssd_private_t *priv = (dnssd_private_t *)dnssd_public->dnssd_private;
    if (priv->airplay_record.length == 0) {
        build_airplay_txt(dnssd_public);
    }
    *length = priv->airplay_record.length;
    return (const char *)priv->airplay_record.bytes;
}

int dnssd_get_service_fd(dnssd_t *dnssd_public, int service) {
    (void)dnssd_public;
    (void)service;
    return -1;
}

int dnssd_process_service(dnssd_t *dnssd_public, int service) {
    (void)dnssd_public;
    (void)service;
    return 0;
}

void dnssd_error_text(int *error, const char *appname) {
    DLOGE("%s DNS-SD error %d", appname ? appname : "UxPlay", error ? *error : -1);
}
