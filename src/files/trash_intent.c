/* Persistent intent record for a single locked staging transaction.
 * Records are recovery hints, never authorization to delete an object.
 * No runtime inode or mount identity is persisted.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>

static int valid(const char *name) {
    return name && *name && strlen(name) <= 255 &&
           strcmp(name, ".") && strcmp(name, "..") && !strchr(name, '/');
}

/* Caller holds staging lock and has checked that staging is empty.
 * On any write/sync failure leave the record for explicit inspection. */
int rediwm_trash_intent_write(int staging, const char *name) {
    if (!valid(name)) return EINVAL;
    int fd = openat(staging, "intent", O_WRONLY | O_CREAT | O_EXCL |
                    O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return errno;
    size_t len = strlen(name) + 1, offset = 0;
    int err = 0;
    while (offset < len) {
        ssize_t n = write(fd, name + offset, len - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { err = n < 0 ? errno : EIO; break; }
        offset += (size_t)n;
    }
    if (!err && fsync(fd) < 0) err = errno;
    if (close(fd) < 0 && !err) err = errno;
    if (!err && fsync(staging) < 0) err = errno;
    return err;
}

/* Bounded read. Reject malformed, nonregular, linked or foreign records.
 * Output is unchanged on failure. */
int rediwm_trash_intent_read(int staging, char out[256]) {
    if (!out) return EINVAL;
    int fd = openat(staging, "intent", O_RDONLY | O_NONBLOCK |
                    O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno;
    struct stat st;
    int err = 0;
    char buf[257];
    size_t used = 0;
    if (fstat(fd, &st) < 0) err = errno;
    else if (!S_ISREG(st.st_mode) || st.st_uid != geteuid() ||
             st.st_nlink != 1 || (st.st_mode & 07777) != 0600)
        err = EINVAL;
    while (!err && used < sizeof buf) {
        ssize_t n = read(fd, buf + used, sizeof buf - used);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) { err = errno; break; }
        if (!n) break;
        used += (size_t)n;
    }
    if (close(fd) < 0 && !err) err = errno;
    if (!err && (used < 2 || used > 256 || buf[used-1] != 0 ||
                 memchr(buf, 0, used-1) || !valid(buf))) err = EINVAL;
    if (!err) memcpy(out, buf, used);
    return err;
}

/* Clear only a record that is still the same inode and contains the
 * expected name. This is a success-path operation, never crash replay.
 * The caller must hold the staging lock; unrecognized contents stay. */
int rediwm_trash_intent_clear(int staging, const char *name) {
    if (!valid(name)) return EINVAL;
    int fd = openat(staging, "intent", O_RDONLY | O_NONBLOCK |
                    O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return errno;
    struct stat before, after;
    int err = fstat(fd, &before) < 0 ? errno : 0;
    char current[256];
    if (!err) err = rediwm_trash_intent_read(staging, current);
    if (!err && strcmp(current, name)) err = ESTALE;
    if (!err && fstatat(staging, "intent", &after, AT_SYMLINK_NOFOLLOW) < 0)
        err = errno;
    if (!err && (before.st_dev != after.st_dev ||
                 before.st_ino != after.st_ino ||
                 before.st_mode != after.st_mode)) err = ESTALE;
    if (!err && unlinkat(staging, "intent", 0) < 0) err = errno;
    if (!err && fsync(staging) < 0) err = errno;
    if (close(fd) < 0 && !err) err = errno;
    return err;
}
