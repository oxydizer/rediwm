/* Linux staging admission. A persistent directory is never removed by
 * this primitive. All RediWM users must hold its flock until finished.
 * Existing contents are not authorization to delete or restore anything.
 */
#define _GNU_SOURCE
#include "../platform/safe_fs.h"
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_staging_acquire(int root, int *out) {
    if (!out) return EINVAL;
    const char *name = ".rediwm-empty-staging";
    if (mkdirat(root, name, 0700) < 0 && errno != EEXIST) return errno;
    int fd;
    int err = rediwm_fs_open_child(root, name, &fd);
    if (err) return err;
    struct rediwm_fs_identity id;
    err = rediwm_fs_identity_fd(fd, &id);
    if (!err && (id.uid != geteuid() || (id.mode & 07777) != 0700))
        err = EACCES;
    if (!err && flock(fd, LOCK_EX | LOCK_NB) < 0) err = errno;
    if (err) { close(fd); return err; }
    *out = fd;
    return 0;
}

/* Caller holds the staging lock. Use a fresh directory description so
 * repeated checks never inherit a previous enumeration offset. */
int rediwm_trash_staging_require_empty(int staging) {
    int fd = openat(staging, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return errno;
    DIR *stream = fdopendir(fd);
    if (!stream) { int err = errno; close(fd); return err; }
    int err = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(stream);
        if (!entry) { err = errno; break; }
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."))
            continue;
        err = ENOTEMPTY;
        break;
    }
    if (closedir(stream) < 0 && !err) err = errno;
    return err;
}
