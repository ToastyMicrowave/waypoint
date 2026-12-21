// C interface to waypoint-core. Mirrors crates/waypoint-ffi/src/lib.rs; keep in sync.
//
// Every function BLOCKS until the device answers (seconds for wp_session_open).
// Never call them on the main thread.
//
// Strings returned through *_out parameters are owned by the caller: free them with
// wp_string_free. Return codes: WP_OK (0) or one of the negative WP_ERR_* values.
#ifndef WAYPOINT_H
#define WAYPOINT_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WP_OK 0
#define WP_ERR -1
#define WP_ERR_ARG -2
#define WP_ERR_PANIC -3
#define WP_ERR_CLOSED -4
#define WP_ERR_DEV_MODE_OFF -5
#define WP_ERR_DDI_MISSING -6
#define WP_ERR_TIMEOUT -7

typedef struct WpCoordinate {
    double latitude;
    double longitude;
} WpCoordinate;

typedef struct WpSession WpSession;

// level: 1 error, 2 warn, 3 info, 4 debug, 5 trace
typedef void (*WpLogCallback)(int32_t level, const char *message);

int32_t wp_set_log_callback(WpLogCallback cb, int32_t max_level);

// host: an IP string, e.g. "10.7.0.1" for the loopback VPN.
// pairing_file: path to the .mobiledevicepairing / plist pair record.
int32_t wp_probe(const char *host, const char *pairing_file,
                 char **json_out, char **err_out);

// ddi_dir: directory with the DDI files, or NULL to only check.
// Returns 0 already mounted, 1 mounted now, or a negative code.
int32_t wp_ensure_ddi(const char *host, const char *pairing_file,
                      const char *ddi_dir, char **err_out);

WpSession *wp_session_open(const char *host, const char *pairing_file,
                           int32_t *code_out, char **err_out);
int32_t wp_session_set(const WpSession *session, WpCoordinate coordinate, char **err_out);
int32_t wp_session_clear(const WpSession *session, char **err_out);
bool wp_session_is_closed(const WpSession *session);
void wp_session_free(WpSession *session);

// In-app WireGuard loopback reflector (see loopback.rs). Keys are raw 32-byte X25519.
// Returns the bound UDP port on 127.0.0.1, or a negative code.
int32_t wp_loopback_start(uint16_t port, const uint8_t *server_private_key,
                          const uint8_t *client_public_key);
void wp_loopback_stop(void);
bool wp_loopback_is_running(void);
// 1 if the WireGuard tunnel delivers 10.7.0.1 traffic to the reflector, else 0.
int32_t wp_loopback_tunnel_up(uint32_t timeout_ms);
typedef struct WpLoopbackStats {
    uint64_t datagrams;   // UDP datagrams received from WireGuard
    uint64_t handshakes;  // handshake/cookie replies sent
    uint64_t reflected;   // IP packets bounced back
    uint64_t errors;      // decrypt/protocol errors (wrong keys show up here)
} WpLoopbackStats;
WpLoopbackStats wp_loopback_stats(void);

// RemotePairing (iOS 27 on-device; no lockdown). rp_file: identity from `waypoint-rp pair`.
int32_t wp_rp_probe(const char *host, const char *rp_file, char **json_out, char **err_out);
int32_t wp_rp_ensure_ddi(const char *host, const char *rp_file, const char *ddi_dir, char **err_out);
WpSession *wp_rp_session_open(const char *host, const char *rp_file,
                              int32_t *code_out, char **err_out);

// RemotePairing port memory (0 = unknown; the phone may pick a new port at boot).
uint16_t wp_rp_get_port(void);
void wp_rp_set_port(uint16_t port);

void wp_string_free(char *s);
const char *wp_version(void);

#ifdef __cplusplus
}
#endif

#endif
