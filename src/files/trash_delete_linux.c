/* Linux descriptor-relative deletion. Caller owns and authenticates root_fd.
 * Never use on an untrusted, concurrently writable directory tree.
 * Returns -1 with errno on failure; deletion may be partial.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/openat2.h>
#include <stdbool.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

typedef bool (*trash_cancel_fn)(void *);

static int contained_open(int parent, const char *name, unsigned flags) {
    struct open_how how = {
        .flags = flags | O_CLOEXEC | O_NOFOLLOW,
        .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV,
    };
    return (int)syscall(SYS_openat2, parent, name, &how, sizeof(how));
}

static int remove_entry(int parent, const char *name, unsigned depth,
                        trash_cancel_fn cancel, void *ctx);

static int remove_contents(int fd, unsigned depth, trash_cancel_fn cancel,
                           void *ctx) {
    int scan = contained_open(fd, ".", O_RDONLY | O_DIRECTORY);
    if (scan < 0) return -1;
    DIR *dir = fdopendir(scan);
    if (!dir) {
        int saved = errno;
        close(scan);
        errno = saved;
        return -1;
    }
    int failure = 0;
    for (;;) {
        if (cancel && cancel(ctx)) { failure = ECANCELED; break; }
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) { failure = errno; break; }
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."))
            continue;
        if (remove_entry(fd, entry->d_name, depth, cancel, ctx) < 0) {
            failure = errno;
            break;
        }
    }
    if (closedir(dir) < 0 && !failure) failure = errno;
    if (failure) { errno = failure; return -1; }
    return 0;
}

static int remove_entry(int parent, const char *name, unsigned depth,
                        trash_cancel_fn cancel, void *ctx) {
    if (cancel && cancel(ctx)) { errno = ECANCELED; return -1; }
    if (depth >= 128) { errno = ELOOP; return -1; }
    int fd = contained_open(parent, name, O_PATH);
    if (fd < 0) return -1;
    struct stat original, current;
    int result = -1;
    if (fstat(fd, &original) < 0) goto done;
    if (S_ISDIR(original.st_mode)) {
        if (remove_contents(fd, depth + 1, cancel, ctx) < 0) goto done;
    }
    if (cancel && cancel(ctx)) { errno = ECANCELED; goto done; }
    if (fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) < 0) goto done;
    if (original.st_dev != current.st_dev || original.st_ino != current.st_ino) {
        errno = ESTALE;
        goto done;
    }
    result = unlinkat(parent, name, S_ISDIR(original.st_mode) ? AT_REMOVEDIR : 0);
done:
    {
        int saved = errno;
        close(fd);
        errno = saved;
    }
    return result;
}

/* Remove exactly one named entry. Never remove the supplied parent. */
int rediwm_trash_remove_entry(int parent, const char *name,
                              trash_cancel_fn cancel, void *ctx) {
    if (!name || !*name || strchr(name, '/') ||
        !strcmp(name, ".") || !strcmp(name, "..")) {
        errno = EINVAL;
        return -1;
    }
    return remove_entry(parent, name, 0, cancel, ctx);
}
