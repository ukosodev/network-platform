#ifndef PROXY_TRANSPORT_H
#define PROXY_TRANSPORT_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <CoreFoundation/CoreFoundation.h>

typedef struct proxy_identity proxy_identity;
typedef struct proxy_tls proxy_tls;

proxy_identity *proxy_import_identity(const void *data, size_t count, const char *password);
CFDataRef proxy_identity_copy_certificate(proxy_identity *identity) CF_RETURNS_RETAINED;
void proxy_free_identity(proxy_identity *identity);
proxy_tls *proxy_tls_accept(int socket, int64_t deadline, proxy_identity *identity);
void proxy_tls_set_deadline(proxy_tls *tls, int64_t deadline);
ssize_t proxy_tls_receive(proxy_tls *tls, void *buffer, size_t count);
int proxy_tls_send(proxy_tls *tls, const void *buffer, size_t count);
void proxy_tls_close(proxy_tls *tls);

typedef enum {
    PROXY_DESTINATION_CONFIGURED,
    PROXY_DESTINATION_PUBLIC,
    PROXY_DESTINATION_LOCAL,
} proxy_destination_policy;

typedef int (*proxy_collect)(const void *bytes, size_t count, void *context);
int proxy_upstream(const char *url, const char *method, const char *const *headers,
                   size_t header_count, const void *body, size_t body_count,
                   const char *ca_file, proxy_destination_policy destination, uint16_t warp_port, proxy_collect collect_header,
                   proxy_collect collect_body, void *context);

typedef struct proxy_tunnel proxy_tunnel;
typedef int (*proxy_keep_open)(void *context);
proxy_tunnel *proxy_tunnel_open(const char *url, proxy_destination_policy destination, uint16_t warp_port);
void proxy_tunnel_relay(proxy_tunnel *tunnel, int client, proxy_keep_open keep_open, void *context);
void proxy_tunnel_close(proxy_tunnel *tunnel);

#endif
