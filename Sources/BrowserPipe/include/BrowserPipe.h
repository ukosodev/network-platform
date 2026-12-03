#ifndef BROWSER_PIPE_H
#define BROWSER_PIPE_H

#include <sys/types.h>

// Returns a POSIX error number, or transfers ownership of both descriptors and the child.
int browser_spawn(const char *executable, const char *profile_argument,
                  pid_t *child, int *incoming, int *outgoing);

#endif
