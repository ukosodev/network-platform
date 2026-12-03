#ifndef LOOPBACK_SOCKETS_H
#define LOOPBACK_SOCKETS_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

// File descriptors are owned by the caller on success.
int lab_listen(uint16_t *port);
int lab_listen_on(uint16_t requested, uint16_t *port);
int lab_accept(int listener, int timeout_ms);
int lab_connect(uint16_t port, int timeout_ms);
int64_t lab_now_ms(void);
ssize_t lab_receive(int socket, void *buffer, size_t count, int64_t deadline_ms);
int lab_send(int socket, const void *buffer, size_t count, int64_t deadline_ms);
void lab_close(int socket);

#endif
