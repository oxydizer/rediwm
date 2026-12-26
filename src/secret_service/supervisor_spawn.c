/* Dedicated provider endpoint custody. No command or FD comes from D-Bus. */
#define _GNU_SOURCE
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/types.h>
#include <unistd.h>

/* Parent retains ownership of receiver; this helper never closes it. The
 * caller closes the parent copy immediately on return. Child inherits only
 * stdio and fd 3. Separate process group allows bounded descendant cleanup
 * while the supervisor still owns the unreaped leader. */
int rediwm_secret_supervisor_spawn(const char *path, char *const argv[],
                                    char *const envp[], int receiver, pid_t *pid) {
    if (path[0] != '/' || receiver < 3 || !argv || !envp || !pid)
        return -1;
    int copy = fcntl(receiver, F_DUPFD_CLOEXEC, 4);
    if (copy < 0) return -1;
    posix_spawn_file_actions_t actions;
    int error = posix_spawn_file_actions_init(&actions);
    if (error) { close(copy); return -1; }
    if (!error) error = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    /* The supervisor owns stdout for its synthetic control receipts. A
     * child must never inherit that channel; send its output to the log. */
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, STDERR_FILENO, STDOUT_FILENO);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, copy, 3);
    if (!error) error = posix_spawn_file_actions_addclosefrom_np(&actions, 4);
    posix_spawnattr_t attrs;
    int ar = posix_spawnattr_init(&attrs);
    if (!ar) {
        sigset_t mask, defaults;
        sigemptyset(&mask);
        sigemptyset(&defaults);
        sigaddset(&defaults, SIGPIPE);
        ar = posix_spawnattr_setsigmask(&attrs, &mask);
        if (!ar) ar = posix_spawnattr_setsigdefault(&attrs, &defaults);
        if (!ar) ar = posix_spawnattr_setpgroup(&attrs, 0);
        if (!ar) ar = posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETSIGMASK |
                                             POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP);
        if (!error && !ar) error = posix_spawn(pid, path, &actions, &attrs, argv, envp);
        posix_spawnattr_destroy(&attrs);
    }
    if (!error) error = ar;
    posix_spawn_file_actions_destroy(&actions);
    close(copy);
    return error ? -1 : 0;
}
