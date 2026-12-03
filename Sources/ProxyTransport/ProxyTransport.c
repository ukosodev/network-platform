#include "ProxyTransport.h"
#include "LoopbackSockets.h"
#include <Security/Security.h>
#include <Security/SecureTransport.h>
#include <curl/curl.h>
#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <stdio.h>
#include <poll.h>
#include <pthread.h>
#include <unistd.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

struct proxy_identity {
    CFArrayRef certificates;
};

__attribute__((availability(macos, introduced=15.0)))
static proxy_identity *import_identity(const void *bytes, size_t count, const char *password) {
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, bytes, count, kCFAllocatorNull);
    CFStringRef phrase = CFStringCreateWithCString(NULL, password, kCFStringEncodingUTF8);
    if (!data || !phrase) {
        if (data) CFRelease(data);
        if (phrase) CFRelease(phrase);
        return NULL;
    }
    const void *keys[] = {kSecImportExportPassphrase, kSecImportToMemoryOnly};
    const void *values[] = {phrase, kCFBooleanTrue};
    CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFArrayRef imported = NULL;
    OSStatus status = options ? SecPKCS12Import(data, options, &imported) : errSecAllocate;
    if (options) CFRelease(options);
    CFRelease(phrase);
    CFRelease(data);
    proxy_identity *identity = NULL;
    if (status == errSecSuccess && imported && CFArrayGetCount(imported) == 1) {
        CFDictionaryRef item = CFArrayGetValueAtIndex(imported, 0);
        SecIdentityRef leaf = (SecIdentityRef)CFDictionaryGetValue(item, kSecImportItemIdentity);
        SecCertificateRef certificate = NULL;
        if (leaf && SecIdentityCopyCertificate(leaf, &certificate) == errSecSuccess) {
            // Require a leaf identity. Never load a CA signing key into the proxy.
            const void *oid = kSecOIDBasicConstraints;
            CFArrayRef oids = CFArrayCreate(NULL, &oid, 1, &kCFTypeArrayCallBacks);
            CFDictionaryRef extensions = oids ? SecCertificateCopyValues(certificate, oids, NULL) : NULL;
            if (oids) CFRelease(oids);
            if (extensions && !CFDictionaryContainsKey(extensions, kSecOIDBasicConstraints)) {
                const void *certificates[] = {leaf};
                identity = calloc(1, sizeof(*identity));
                if (identity) {
                    identity->certificates = CFArrayCreate(NULL, certificates, 1, &kCFTypeArrayCallBacks);
                    if (!identity->certificates) { free(identity); identity = NULL; }
                }
            }
            if (extensions) CFRelease(extensions);
            CFRelease(certificate);
        }
    }
    if (imported) CFRelease(imported);
    return identity;
}

proxy_identity *proxy_import_identity(const void *bytes, size_t count, const char *password) {
    if (__builtin_available(macOS 15.0, *)) {
        return import_identity(bytes, count, password);
    }
    return NULL;
}

CFDataRef proxy_identity_copy_certificate(proxy_identity *identity) {
    SecIdentityRef leaf = (SecIdentityRef)CFArrayGetValueAtIndex(identity->certificates, 0);
    SecCertificateRef certificate = NULL;
    if (SecIdentityCopyCertificate(leaf, &certificate) != errSecSuccess) return NULL;
    CFDataRef der = SecCertificateCopyData(certificate);
    CFRelease(certificate);
    return der;
}

void proxy_free_identity(proxy_identity *identity) {
    if (!identity) return;
    CFRelease(identity->certificates);
    free(identity);
}

struct proxy_tls {
    SSLContextRef context;
    int socket;
    int64_t deadline;
};

static OSStatus tls_read(SSLConnectionRef connection, void *bytes, size_t *count) {
    const proxy_tls *tls = connection;
    size_t requested = *count;
    ssize_t received = lab_receive(tls->socket, bytes, requested, tls->deadline);
    *count = received > 0 ? (size_t)received : 0;
    if (received < 0) return errSSLClosedAbort;
    if (received == 0) return errSSLClosedNoNotify;
    return *count == requested ? noErr : errSSLWouldBlock;
}

static OSStatus tls_write(SSLConnectionRef connection, const void *bytes, size_t *count) {
    const proxy_tls *tls = connection;
    if (lab_send(tls->socket, bytes, *count, tls->deadline) == 0) return noErr;
    *count = 0;
    return errSSLClosedAbort;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
proxy_tls *proxy_tls_accept(int socket, int64_t deadline, proxy_identity *identity) {
    proxy_tls *tls = calloc(1, sizeof(*tls));
    if (!tls) return NULL;
    tls->socket = socket;
    tls->deadline = deadline;
    tls->context = SSLCreateContext(NULL, kSSLServerSide, kSSLStreamType);
    if (!tls->context || SSLSetIOFuncs(tls->context, tls_read, tls_write) != noErr ||
        SSLSetConnection(tls->context, tls) != noErr ||
        SSLSetProtocolVersionMin(tls->context, kTLSProtocol12) != noErr ||
        SSLSetCertificate(tls->context, identity->certificates) != noErr) {
        proxy_tls_close(tls);
        return NULL;
    }
    OSStatus status;
    do { status = SSLHandshake(tls->context); }
    while (status == errSSLWouldBlock && lab_now_ms() < deadline);
    if (status != noErr) { proxy_tls_close(tls); return NULL; }
    return tls;
}

void proxy_tls_set_deadline(proxy_tls *tls, int64_t deadline) {
    tls->deadline = deadline;
}

ssize_t proxy_tls_receive(proxy_tls *tls, void *bytes, size_t count) {
    while (lab_now_ms() < tls->deadline) {
        size_t buffered = 0;
        if (SSLGetBufferedReadSize(tls->context, &buffered) != noErr) return -1;
        // Don't wait for a second TLS record when only one HTTP fragment is available.
        size_t length = buffered ? (buffered < count ? buffered : count) : 1;
        size_t received = 0;
        OSStatus status = SSLRead(tls->context, bytes, length, &received);
        if (received) return (ssize_t)received;
        if (status == errSSLClosedGraceful || status == errSSLClosedNoNotify) return 0;
        if (status != errSSLWouldBlock) return -1;
    }
    return -1;
}

int proxy_tls_send(proxy_tls *tls, const void *bytes, size_t count) {
    size_t sent = 0;
    return SSLWrite(tls->context, bytes, count, &sent) == noErr && sent == count ? 0 : -1;
}

void proxy_tls_close(proxy_tls *tls) {
    if (!tls) return;
    if (tls->context) {
        SSLClose(tls->context);
        CFRelease(tls->context);
    }
    free(tls);
}
#pragma clang diagnostic pop

struct collector {
    proxy_collect receive;
    void *context;
};

static size_t collect(char *bytes, size_t size, size_t count, void *context) {
    struct collector *collector = context;
    size_t length = size * count;
    return collector->receive(bytes, length, collector->context) ? length : 0;
}

static pthread_once_t curl_once = PTHREAD_ONCE_INIT;
static CURLcode curl_status;
static void init_curl(void) { curl_status = curl_global_init(CURL_GLOBAL_DEFAULT); }

static bool public_address(const struct sockaddr *address, socklen_t length) {
    if (address->sa_family == AF_INET && length >= sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *v4 = (const struct sockaddr_in *)address;
        uint32_t ip = ntohl(v4->sin_addr.s_addr);
        return (ip >> 24) != 0 && (ip >> 24) != 10 && (ip >> 24) != 127 &&
            (ip >> 24) < 224 && (ip >> 22) != 0x191 && // 100.64.0.0/10
            (ip >> 16) != 0xa9fe && (ip >> 20) != 0xac1 && (ip >> 16) != 0xc0a8 &&
            (ip >> 8) != 0xc00000 && (ip >> 8) != 0xc00002 &&
            (ip >> 17) != 0x6309 && (ip >> 8) != 0xc63364 && (ip >> 8) != 0xcb0071;
    }
    if (address->sa_family == AF_INET6 && length >= sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)address;
        const uint8_t *ip = v6->sin6_addr.s6_addr;
        return (ip[0] & 0xe0) == 0x20 && v6->sin6_scope_id == 0 &&
            !(ip[0] == 0x20 && ip[1] == 0x02) && // 6to4
            !(ip[0] == 0x20 && ip[1] == 0x01 && (ip[2] < 2 || (ip[2] == 0x0d && ip[3] == 0xb8)));
    }
    return false;
}

static bool local_address(const struct curl_sockaddr *address) {
    if (address->family == AF_INET && address->addrlen >= sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *v4 = (const struct sockaddr_in *)&address->addr;
        uint32_t ip = ntohl(v4->sin_addr.s_addr);
        return (ip >> 24) == 10 || (ip >> 24) == 127 || (ip >> 20) == 0xac1 || (ip >> 16) == 0xc0a8;
    }
    if (address->family == AF_INET6 && address->addrlen >= sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)&address->addr;
        return IN6_IS_ADDR_LOOPBACK(&v6->sin6_addr) || (v6->sin6_addr.s6_addr[0] & 0xfe) == 0xfc;
    }
    return false;
}

static curl_socket_t open_destination_socket(void *context, curlsocktype purpose, struct curl_sockaddr *address) {
    proxy_destination_policy policy = *(const proxy_destination_policy *)context;
    bool allowed = policy == PROXY_DESTINATION_LOCAL ? local_address(address) : public_address(&address->addr, address->addrlen);
    if (purpose != CURLSOCKTYPE_IPCXN || !allowed) return CURL_SOCKET_BAD;
    int fd = socket(address->family, address->socktype, address->protocol);
    if (fd < 0) return CURL_SOCKET_BAD;
    int enabled = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) < 0) {
        close(fd);
        return CURL_SOCKET_BAD;
    }
    return fd;
}

// The local proxy connects only to a numeric address checked here. CONNECT_TO
// keeps the original hostname for HTTPS certificate verification and HTTP Host.
static struct curl_slist *public_connect_target(const char *url) {
    CURLU *parsed = curl_url();
    char *host = NULL, *port = NULL;
    struct addrinfo *addresses = NULL;
    struct curl_slist *target = NULL;
    if (!parsed || curl_url_set(parsed, CURLUPART_URL, url, 0) != CURLUE_OK ||
        curl_url_get(parsed, CURLUPART_HOST, &host, 0) != CURLUE_OK ||
        curl_url_get(parsed, CURLUPART_PORT, &port, CURLU_DEFAULT_PORT) != CURLUE_OK) goto cleanup;

    char *name = host;
    if (host[0] == '[') {
        size_t length = strlen(host);
        host[length - 1] = '\0';
        name = host + 1;
    }

    struct addrinfo hints = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM, .ai_flags = AI_NUMERICSERV};
    if (getaddrinfo(name, port, &hints, &addresses) != 0) goto cleanup;
    for (struct addrinfo *address = addresses; address; address = address->ai_next) {
        char numeric[INET6_ADDRSTRLEN], rule[INET6_ADDRSTRLEN + 16];
        if (!public_address(address->ai_addr, address->ai_addrlen) ||
            getnameinfo(address->ai_addr, address->ai_addrlen, numeric, sizeof(numeric), NULL, 0, NI_NUMERICHOST) != 0) {
            continue;
        }
        snprintf(rule, sizeof(rule), address->ai_family == AF_INET6 ? "::[%s]:%s" : "::%s:%s", numeric, port);
        target = curl_slist_append(NULL, rule);
        break;
    }
cleanup:
    if (addresses) freeaddrinfo(addresses);
    curl_free(host);
    curl_free(port);
    if (parsed) curl_url_cleanup(parsed);
    return target;
}

static bool configure_upstream(CURL *curl, const char *url, proxy_destination_policy *policy,
                               uint16_t warp_port, struct curl_slist **target) {
    if (*policy == PROXY_DESTINATION_PUBLIC && warp_port) {
        char proxy[32];
        snprintf(proxy, sizeof(proxy), "socks5h://127.0.0.1:%u", (unsigned)warp_port);
        *target = public_connect_target(url);
        return *target && curl_easy_setopt(curl, CURLOPT_CONNECT_TO, *target) == CURLE_OK &&
            curl_easy_setopt(curl, CURLOPT_PROXY, proxy) == CURLE_OK &&
            curl_easy_setopt(curl, CURLOPT_NOPROXY, "") == CURLE_OK;
    }
    return curl_easy_setopt(curl, CURLOPT_PROXY, "") == CURLE_OK &&
        (*policy == PROXY_DESTINATION_CONFIGURED ||
         (curl_easy_setopt(curl, CURLOPT_OPENSOCKETFUNCTION, open_destination_socket) == CURLE_OK &&
          curl_easy_setopt(curl, CURLOPT_OPENSOCKETDATA, policy) == CURLE_OK));
}

int proxy_upstream(const char *url, const char *method, const char *const *headers,
                   size_t header_count, const void *body, size_t body_count,
                   const char *ca_file, proxy_destination_policy destination, uint16_t warp_port, proxy_collect collect_header,
                   proxy_collect collect_body, void *context) {
    pthread_once(&curl_once, init_curl);
    if (curl_status != CURLE_OK) return 0;
    CURL *curl = curl_easy_init();
    if (!curl) return 0;
    struct curl_slist *list = NULL, *target = NULL;
    struct collector header_collector = {collect_header, context};
    struct collector body_collector = {collect_body, context};
    int success = 0;
#define SET(option, value) if (curl_easy_setopt(curl, option, value) != CURLE_OK) goto cleanup
    for (size_t i = 0; i < header_count; ++i) {
        struct curl_slist *next = curl_slist_append(list, headers[i]);
        if (!next) goto cleanup;
        list = next;
    }
    SET(CURLOPT_URL, url);
    SET(CURLOPT_PROTOCOLS_STR, "http,https");
    if (!configure_upstream(curl, url, &destination, warp_port, &target)) goto cleanup;
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_PATH_AS_IS, 1L);
    SET(CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_CONNECTTIMEOUT_MS, 2000L);
    SET(CURLOPT_TIMEOUT_MS, destination != PROXY_DESTINATION_CONFIGURED && strncmp(url, "http://", 7) == 0 ? 30000L : 4000L);
    SET(CURLOPT_SSL_VERIFYPEER, 1L);
    SET(CURLOPT_SSL_VERIFYHOST, 2L);
    SET(CURLOPT_SSLVERSION, (long)CURL_SSLVERSION_TLSv1_2);
    SET(CURLOPT_NETRC, (long)CURL_NETRC_IGNORED);
    SET(CURLOPT_HTTPHEADER, list);
    SET(CURLOPT_HEADERFUNCTION, collect);
    SET(CURLOPT_HEADERDATA, &header_collector);
    SET(CURLOPT_WRITEFUNCTION, collect);
    SET(CURLOPT_WRITEDATA, &body_collector);
    if (ca_file) { SET(CURLOPT_CAINFO, ca_file); }
    if (strcmp(method, "HEAD") == 0) { SET(CURLOPT_NOBODY, 1L); }
    if (body_count || strcmp(method, "POST") == 0 || strcmp(method, "PUT") == 0 || strcmp(method, "PATCH") == 0) {
        SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_count);
        SET(CURLOPT_POSTFIELDS, body_count ? body : "");
    }
    SET(CURLOPT_CUSTOMREQUEST, method);
    success = curl_easy_perform(curl) == CURLE_OK;
cleanup:
    curl_easy_cleanup(curl);
    curl_slist_free_all(list);
    curl_slist_free_all(target);
    return success;
#undef SET
}

struct proxy_tunnel {
    CURL *curl;
    curl_socket_t socket;
    struct curl_slist *target;
    proxy_destination_policy destination;
};

proxy_tunnel *proxy_tunnel_open(const char *url, proxy_destination_policy destination, uint16_t warp_port) {
    pthread_once(&curl_once, init_curl);
    if (curl_status != CURLE_OK) return NULL;
    proxy_tunnel *tunnel = calloc(1, sizeof(*tunnel));
    if (!tunnel) return NULL;
    tunnel->curl = curl_easy_init();
    if (!tunnel->curl) {
        free(tunnel);
        return NULL;
    }
    CURL *curl = tunnel->curl;
    tunnel->destination = destination;
    if (curl_easy_setopt(curl, CURLOPT_URL, url) != CURLE_OK ||
        !configure_upstream(curl, url, &tunnel->destination, warp_port, &tunnel->target) ||
        curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, "http") != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_CONNECT_ONLY, 1L) != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L) != CURLE_OK ||
        curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, 4000L) != CURLE_OK ||
        curl_easy_perform(curl) != CURLE_OK ||
        curl_easy_getinfo(curl, CURLINFO_ACTIVESOCKET, &tunnel->socket) != CURLE_OK ||
        tunnel->socket == CURL_SOCKET_BAD) {
        proxy_tunnel_close(tunnel);
        return NULL;
    }
    return tunnel;
}

void proxy_tunnel_close(proxy_tunnel *tunnel) {
    curl_easy_cleanup(tunnel->curl);
    curl_slist_free_all(tunnel->target);
    free(tunnel);
}

struct relay_buffer {
    char bytes[16384];
    size_t start;
    size_t end;
    bool eof;
};

void proxy_tunnel_relay(proxy_tunnel *tunnel, int client, proxy_keep_open keep_open, void *context) {
    struct pollfd sockets[] = {{.fd = client}, {.fd = tunnel->socket}};
    struct relay_buffer buffers[2] = {0};
    int64_t last_activity = lab_now_ms();
    while (keep_open(context) && lab_now_ms() - last_activity < 60000) {
        for (int i = 0; i < 2; ++i) {
            struct relay_buffer *out = &buffers[i];
            struct relay_buffer *in = &buffers[1 - i];
            sockets[i].events = !out->eof && out->end == 0 ? POLLIN : 0;
            if (in->start < in->end) sockets[i].events |= POLLOUT;
        }
        if (!sockets[0].events && !sockets[1].events) return;
        int ready = poll(sockets, 2, 250);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0) return;
        if (ready == 0) continue;
        for (int i = 0; i < 2; ++i) {
            struct pollfd *src = &sockets[i];
            struct relay_buffer *out = &buffers[i];
            struct relay_buffer *in = &buffers[1 - i];
            if (src->revents & (POLLERR | POLLNVAL)) return;
            if ((src->events & POLLIN) && (src->revents & (POLLIN | POLLHUP))) {
                ssize_t count = recv(src->fd, out->bytes, sizeof(out->bytes), MSG_DONTWAIT);
                if (count > 0) {
                    out->end = (size_t)count;
                    last_activity = lab_now_ms();
                } else if (count == 0) {
                    out->eof = true;
                    shutdown(sockets[1 - i].fd, SHUT_WR);
                } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    return;
                }
            }
            if ((src->revents & (POLLOUT | POLLHUP)) && in->start < in->end) {
                ssize_t count = send(src->fd, in->bytes + in->start, in->end - in->start, MSG_DONTWAIT);
                if (count > 0) {
                    in->start += (size_t)count;
                    last_activity = lab_now_ms();
                    if (in->start == in->end) in->start = in->end = 0;
                } else if (count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                    return;
                }
            }
        }
    }
}
