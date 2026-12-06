/* Conservative live metadata ownership check.
 * A snapshot match is evidence, not permission to unlink: another
 * process may replace the pathname after this check. No cooperating
 * RediWM lock can exclude independent GIO Trash publishers.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int same_stat(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino &&
           a->st_size == b->st_size && a->st_mode == b->st_mode &&
           a->st_uid == b->st_uid && a->st_nlink == b->st_nlink &&
           a->st_mtim.tv_sec == b->st_mtim.tv_sec &&
           a->st_mtim.tv_nsec == b->st_mtim.tv_nsec &&
           a->st_ctim.tv_sec == b->st_ctim.tv_sec &&
           a->st_ctim.tv_nsec == b->st_ctim.tv_nsec;
}

/* Read exactly the requested bytes, preserving the first read error. */
static int read_exact(int fd, char *buf, size_t count, off_t pos) {
    size_t done = 0;
    while (done < count) {
        ssize_t n = pread(fd, buf + done, count - done, pos + (off_t)done);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return errno;
        if (!n) return ESTALE;
        done += (size_t)n;
    }
    return 0;
}

/* Never deletes or mutates a live metadata file. */
int rediwm_trash_metadata_matches(int info, int staging, const char *name) {
    if (!name || !*name || !strcmp(name, ".") || !strcmp(name, "..") ||
        strchr(name, '/')) return EINVAL;
    size_t len = strlen(name);
    if (len > NAME_MAX - sizeof(".trashinfo") + 1) return ENAMETOOLONG;
    char entry[NAME_MAX + 1];
    memcpy(entry, name, len);
    memcpy(entry + len, ".trashinfo", sizeof(".trashinfo"));
    int live = openat(info, entry, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
    if (live < 0) return errno;
    int snapshot = openat(staging, "metadata", O_RDONLY | O_NONBLOCK |
                          O_NOFOLLOW | O_CLOEXEC);
    if (snapshot < 0) { int err = errno; close(live); return err; }
    struct stat before, after, named, saved;
    int err = fstat(live, &before) < 0 ? errno : 0;
    if (!err && fstat(snapshot, &saved) < 0) err = errno;
    if (!err && (!S_ISREG(before.st_mode) || !S_ISREG(saved.st_mode) ||
                 before.st_uid != geteuid() || saved.st_uid != geteuid() ||
                 before.st_nlink != 1 || saved.st_nlink != 1 ||
                 (before.st_mode & 0022) || (saved.st_mode & 07777) != 0600 ||
                 before.st_size < 1 || before.st_size > 16384 ||
                 saved.st_size != before.st_size)) err = ESTALE;
    char left[4096], right[4096];
    off_t pos = 0;
    while (!err && pos < before.st_size) {
        size_t count = (size_t)(before.st_size - pos);
        if (count > sizeof left) count = sizeof left;
        err = read_exact(live, left, count, pos);
        if (!err) err = read_exact(snapshot, right, count, pos);
        if (!err && memcmp(left, right, count)) err = ESTALE;
        pos += (off_t)count;
    }
    if (!err && fstat(live, &after) < 0) err = errno;
    if (!err && !same_stat(&before, &after)) err = ESTALE;
    if (!err && fstatat(info, entry, &named, AT_SYMLINK_NOFOLLOW) < 0)
        err = errno;
    if (!err && !same_stat(&before, &named)) err = ESTALE;
    if (!err && fstat(snapshot, &after) < 0) err = errno;
    if (!err && !same_stat(&saved, &after)) err = ESTALE;
    if (!err && fstatat(staging, "metadata", &named, AT_SYMLINK_NOFOLLOW) < 0)
        err = errno;
    if (!err && !same_stat(&saved, &named)) err = ESTALE;
    if (close(snapshot) < 0 && !err) err = errno;
    if (close(live) < 0 && !err) err = errno;
    return err;
}
