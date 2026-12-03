#define _POSIX_C_SOURCE 200809L
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#include "LoopbackSockets.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static struct sockaddr_in loopback(uint16_t port) {
    struct sockaddr_in address = {0};
#if defined(__APPLE__)
    address.sin_len = sizeof(address);
#endif
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = htons(port);
    return address;
}

void lab_close(int fd) {
    close(fd);
}

int64_t lab_now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static int prepare_socket(int fd) {
    if (fd < 0) {
        return -1;
    }
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 ||
        fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 ||
        fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
        close(fd);
        return -1;
    }
#if defined(__APPLE__)
    int enabled = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled)) < 0) {
        close(fd);
        return -1;
    }
#endif
    return fd;
}

static int wait_for_socket(int fd, short events, int64_t deadline_ms) {
    struct pollfd item = {.fd = fd, .events = events};
    while (1) {
        int64_t remaining = deadline_ms - lab_now_ms();
        if (remaining <= 0) {
            return -1;
        }
        int result = poll(&item, 1, (int)remaining);
        if (result < 0 && errno == EINTR) {
            continue;
        }
        return result > 0 ? 0 : -1;
    }
}

int lab_listen(uint16_t *port) {
    return lab_listen_on(0, port);
}

int lab_listen_on(uint16_t requested, uint16_t *port) {
    int fd = prepare_socket(socket(AF_INET, SOCK_STREAM, 0));
    if (fd < 0) {
        return -1;
    }
    if (requested != 0) {
        int enabled = 1;
        if (setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, sizeof(enabled)) < 0) {
            close(fd);
            return -1;
        }
    }
    struct sockaddr_in address = loopback(requested);
    socklen_t length = sizeof(address);
    if (bind(fd, (struct sockaddr *)&address, length) < 0 ||
        listen(fd, 8) < 0 ||
        getsockname(fd, (struct sockaddr *)&address, &length) < 0) {
        close(fd);
        return -1;
    }
    *port = ntohs(address.sin_port);
    return fd;
}

int lab_accept(int listener, int timeout_ms) {
    if (wait_for_socket(listener, POLLIN, lab_now_ms() + timeout_ms) < 0) {
        return -1;
    }
    return prepare_socket(accept(listener, NULL, NULL));
}

int lab_connect(uint16_t port, int timeout_ms) {
    int fd = prepare_socket(socket(AF_INET, SOCK_STREAM, 0));
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_in address = loopback(port);
    int result = connect(fd, (struct sockaddr *)&address, sizeof(address));
    if (result == 0) {
        return fd;
    }
    int error = 0;
    socklen_t length = sizeof(error);
    if (errno == EINPROGRESS &&
        wait_for_socket(fd, POLLOUT, lab_now_ms() + timeout_ms) == 0 &&
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 &&
        error == 0) {
        return fd;
    }
    close(fd);
    return -1;
}

ssize_t lab_receive(int fd, void *buffer, size_t count, int64_t deadline_ms) {
    while (wait_for_socket(fd, POLLIN, deadline_ms) == 0) {
        ssize_t received = recv(fd, buffer, count, 0);
        if (received >= 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
            return received;
        }
    }
    return -1;
}

int lab_send(int fd, const void *buffer, size_t count, int64_t deadline_ms) {
    const char *bytes = buffer;
#if defined(__APPLE__)
    const int flags = 0;
#else
    const int flags = MSG_NOSIGNAL;
#endif
    while (count > 0 && wait_for_socket(fd, POLLOUT, deadline_ms) == 0) {
        ssize_t sent = send(fd, bytes, count, flags);
        if (sent > 0) {
            bytes += sent;
            count -= (size_t)sent;
        } else if (sent == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
            return -1;
        }
    }
    return count == 0 ? 0 : -1;
}
