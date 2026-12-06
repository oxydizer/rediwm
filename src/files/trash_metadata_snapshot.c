/* Private metadata snapshot for an admitted Trash transaction.
 * Snapshotting never modifies the live .trashinfo. It does not grant
 * authority to clean up live metadata or replay a staged payload.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int equal_stat(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino &&
           a->st_size == b->st_size && a->st_mode == b->st_mode &&
           a->st_uid == b->st_uid && a->st_nlink == b->st_nlink &&
           a->st_mtim.tv_sec == b->st_mtim.tv_sec &&
           a->st_mtim.tv_nsec == b->st_mtim.tv_nsec &&
           a->st_ctim.tv_sec == b->st_ctim.tv_sec &&
           a->st_ctim.tv_nsec == b->st_ctim.tv_nsec;
}

/* Successful result transfers ownership of the original, still-open
 * metadata descriptor. Holding it prevents inode reuse until claim. */
int rediwm_trash_metadata_snapshot_pinned(int info, int staging,
    const char *name, int *out_pin) {
    if (!out_pin) return EINVAL;
    if (!name || !*name || !strcmp(name, ".") || !strcmp(name, "..") ||
        strchr(name, '/')) return EINVAL;
    size_t len = strlen(name);
    if (len > NAME_MAX - sizeof(".trashinfo") + 1) return ENAMETOOLONG;
    char entry[NAME_MAX + 1];
    memcpy(entry, name, len);
    memcpy(entry + len, ".trashinfo", sizeof(".trashinfo"));

    int input = openat(info, entry, O_RDONLY | O_NONBLOCK |
                        O_NOFOLLOW | O_CLOEXEC);
    if (input < 0) return errno;
    struct stat before, after, named;
    int err = fstat(input, &before) < 0 ? errno : 0;
    if (!err && (!S_ISREG(before.st_mode) || before.st_uid != geteuid() ||
                 before.st_nlink != 1 || (before.st_mode & 0022) ||
                 before.st_size < 1 || before.st_size > 16384))
        err = EINVAL;
    if (!err && fstatat(info, entry, &named, AT_SYMLINK_NOFOLLOW) < 0)
        err = errno;
    if (!err && !equal_stat(&before, &named)) err = ESTALE;
    int output = -1;
    if (!err) {
        output = openat(staging, "metadata", O_WRONLY | O_CREAT | O_EXCL |
                        O_NOFOLLOW | O_CLOEXEC, 0600);
        if (output < 0) err = errno;
    }
    char buf[4096];
    off_t done = 0;
    while (!err && done < before.st_size) {
        size_t want = (size_t)(before.st_size - done);
        if (want > sizeof buf) want = sizeof buf;
        ssize_t got = read(input, buf, want);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) { err = got < 0 ? errno : ESTALE; break; }
        ssize_t offset = 0;
        while (offset < got) {
            ssize_t written = write(output, buf + offset, (size_t)(got - offset));
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) { err = written < 0 ? errno : EIO; break; }
            offset += written;
        }
        done += got;
    }
    if (!err && fstat(input, &after) < 0) err = errno;
    if (!err && !equal_stat(&before, &after)) err = ESTALE;
    if (!err && fstatat(info, entry, &named, AT_SYMLINK_NOFOLLOW) < 0)
        err = errno;
    if (!err && !equal_stat(&before, &named)) err = ESTALE;
    if (!err && fsync(output) < 0) err = errno;
    if (output >= 0 && close(output) < 0 && !err) err = errno;
    if (!err && fsync(staging) < 0) err = errno;
    if (err) {
        close(input);
        return err;
    }
    *out_pin = input;
    return 0;
}

/* Standalone snapshot callers do not need to retain the descriptor. */
int rediwm_trash_metadata_snapshot(int info, int staging, const char *name) {
    int pin;
    int err = rediwm_trash_metadata_snapshot_pinned(info, staging, name, &pin);
    if (err) return err;
    if (close(pin) < 0) return errno;
    return 0;
}
