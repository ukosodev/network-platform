#include "BrowserPipe.h"

#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <unistd.h>

extern char **environ;

int browser_spawn(const char *executable, const char *profile_argument,
                  pid_t *child, int *incoming, int *outgoing) {
    int descriptors[4] = {-1, -1, -1, -1};
    int copies[4] = {-1, -1, -1, -1};
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    int actions_ready = 0, attributes_ready = 0;
    int error = 0;

    // Duplicate above Chrome's protocol descriptors to make the remapping collision-free.
    if (pipe(descriptors) || pipe(descriptors + 2)) { error = errno; goto cleanup; }
    for (int i = 0; i < 4; ++i) {
        copies[i] = fcntl(descriptors[i], F_DUPFD_CLOEXEC, 5);
        if (copies[i] < 0) { error = errno; goto cleanup; }
    }
    if (fcntl(copies[1], F_SETNOSIGPIPE, 1) < 0 ||
        fcntl(copies[1], F_SETFL, O_NONBLOCK) < 0) { error = errno; goto cleanup; }

    error = posix_spawn_file_actions_init(&actions);
    if (error) goto cleanup;
    actions_ready = 1;
    error = posix_spawnattr_init(&attributes);
    if (error) goto cleanup;
    attributes_ready = 1;

    if ((error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT)) ||
        (error = posix_spawn_file_actions_adddup2(&actions, copies[0], 3)) ||
        (error = posix_spawn_file_actions_adddup2(&actions, copies[3], 4)) ||
        (error = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)) ||
        (error = posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)) ||
        (error = posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0))) goto cleanup;

    const char *arguments[] = {executable, profile_argument, "--remote-debugging-pipe",
        "--no-first-run", "--no-default-browser-check", "about:blank", NULL};
    error = posix_spawn(child, executable, &actions, &attributes, (char *const *)arguments, environ);
    if (!error) {
        *incoming = copies[2];
        *outgoing = copies[1];
        copies[2] = copies[1] = -1;
    }

cleanup:
    if (attributes_ready) posix_spawnattr_destroy(&attributes);
    if (actions_ready) posix_spawn_file_actions_destroy(&actions);
    for (int i = 0; i < 4; ++i) {
        if (descriptors[i] >= 0) close(descriptors[i]);
        if (copies[i] >= 0) close(copies[i]);
    }
    return error;
}
