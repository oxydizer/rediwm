/* Noninstalled synthetic prompt fixture only. No command chosen by D-Bus. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <spawn.h>
#include <stdint.h>
#include <signal.h>
#include <stdio.h>
#include <sys/types.h>
#include <unistd.h>

extern char **environ;

/* Leave stdio and only two explicitly selected pipe ends in the child.
 * Moving low descriptors first makes dup2 ordering independent of the parent.
 */
static int above_stdio(int *fd) {
    if (*fd >= 5) return 0;
    int next = fcntl(*fd, F_DUPFD_CLOEXEC, 5);
    if (next < 0) return -1;
    close(*fd);
    *fd = next;
    return 0;
}

int rediwm_prompt_fixture_spawn(const char *path, uint64_t generation,
                               pid_t *pid, int *input, int *status) {
    int up[2] = {-1,-1}, down[2] = {-1,-1};
    int rc = -1;
    if (generation == 0 || path[0] != '/') return -1;
    if (pipe2(up, O_CLOEXEC | O_NONBLOCK) || pipe2(down, O_CLOEXEC | O_NONBLOCK))
        goto finish;
    for (int i = 0; i < 2; i++)
        if (above_stdio(&up[i]) || above_stdio(&down[i])) goto finish;
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions)) goto finish;
    char request[32];
    snprintf(request, sizeof request, "%" PRIu64, generation);
    char *argv[] = {(char *)path, "--synthetic-prompt-pipe", "3", "--unlock",
                    "--status-fd", "4", "--managed-generation", request, NULL};
    int error = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, up[1], 3);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, down[0], 4);
    if (!error) error = posix_spawn_file_actions_addclosefrom_np(&actions, 5);
    posix_spawnattr_t attr;
    int ar = posix_spawnattr_init(&attr);
    if (!ar) {
        sigset_t clear;
        sigemptyset(&clear);
        ar = posix_spawnattr_setsigmask(&attr, &clear);
        if (!ar) ar = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK);
        if (!error && !ar) error = posix_spawn(pid, path, &actions, &attr, argv, environ);
        posix_spawnattr_destroy(&attr);
    }
    if (!error) error = ar;
    posix_spawn_file_actions_destroy(&actions);
    if (error) goto finish;
    *input = up[0];
    *status = down[1];
    up[0] = down[1] = -1;
    rc = 0;
finish:
    for (int i = 0; i < 2; i++) {
        if (up[i] >= 0) close(up[i]);
        if (down[i] >= 0) close(down[i]);
    }
    return rc;
}
