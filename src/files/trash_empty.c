#define _GNU_SOURCE
#include "../platform/safe_fs.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_root_open(const char *, int [3]);
int rediwm_trash_root_validate(int, int, int);

/* Sequential deletion, not a multi-object transaction. The Trash namespace
 * must be private to the user. Independent same-user writers can still race
 * the final identity check and unlink. Never sweep unrelated metadata. */
static int same(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino &&
           a->st_mode == b->st_mode && a->st_size == b->st_size &&
           a->st_uid == b->st_uid && a->st_nlink == b->st_nlink &&
           a->st_mtim.tv_sec == b->st_mtim.tv_sec &&
           a->st_mtim.tv_nsec == b->st_mtim.tv_nsec &&
           a->st_ctim.tv_sec == b->st_ctim.tv_sec &&
           a->st_ctim.tv_nsec == b->st_ctim.tv_nsec;
}

#ifdef REDIWM_TRASH_TEST_HOOK
typedef void (*rediwm_trash_empty_before_metadata)(void *);
static rediwm_trash_empty_before_metadata metadata_test_hook;
static void *metadata_test_context;

/* Available only in the standalone test build. */
void rediwm_trash_empty_test_hook(rediwm_trash_empty_before_metadata hook,
                                  void *context) {
    metadata_test_hook = hook;
    metadata_test_context = context;
}
#endif

static int remove_entry(int *fd, const char *name, rediwm_fs_cancel cancel,
                        void *context) {
    int err = rediwm_trash_root_validate(fd[0], fd[1], fd[2]);
    if (err) return err;
    struct rediwm_fs_identity expected;
    err = rediwm_fs_identity_at(fd[1], name, &expected);
    if (err) return err;
    char meta[NAME_MAX + 1];
    size_t len = strlen(name);
    int pin = -1;
    struct stat before, after;
    if (len <= NAME_MAX - sizeof(".trashinfo") + 1) {
        memcpy(meta, name, len);
        memcpy(meta + len, ".trashinfo", sizeof(".trashinfo"));
        pin = openat(fd[2], meta, O_PATH | O_NOFOLLOW | O_CLOEXEC);
        if (pin < 0 && errno != ENOENT) return errno;
        if (pin >= 0) {
            if (fstat(pin, &before) < 0) { err = errno; goto done; }
            if (!S_ISREG(before.st_mode) || before.st_uid != geteuid() ||
                before.st_nlink != 1 || (before.st_mode & 0022)) {
                err = ESTALE; goto done;
            }
        }
    }
    uint64_t removed = 0;
    err = rediwm_fs_remove_tree_at(fd[1], name, &expected, 64,
                                   cancel, context, &removed);
    if (err) goto done;
    if (pin >= 0) {
#ifdef REDIWM_TRASH_TEST_HOOK
        if (metadata_test_hook) metadata_test_hook(metadata_test_context);
#endif
        err = rediwm_trash_root_validate(fd[0], fd[1], fd[2]);
        if (err) goto done;
        if (fstatat(fd[1], name, &after, AT_SYMLINK_NOFOLLOW) == 0) {
            err = ESTALE; goto done;
        }
        if (errno != ENOENT) { err = errno; goto done; }
        if (fstatat(fd[2], meta, &after, AT_SYMLINK_NOFOLLOW) < 0) {
            err = errno == ENOENT ? ESTALE : errno; goto done;
        }
        if (!same(&before, &after)) { err = ESTALE; goto done; }
        if (unlinkat(fd[2], meta, 0) < 0) err = errno;
    }
done:
    if (pin >= 0) close(pin);
    return err;
}

int rediwm_trash_empty(const char *root, rediwm_fs_cancel cancel, void *context) {
    int fd[3];
    int err = rediwm_trash_root_open(root, fd);
    if (err) return err;
    int scan = openat(fd[1], ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    DIR *dir = scan < 0 ? NULL : fdopendir(scan);
    if (!dir) {
        err = errno;
        if (scan >= 0) close(scan);
    } else {
        for (;;) {
            if (cancel && cancel(context)) { err = ECANCELED; break; }
            errno = 0;
            struct dirent *entry = readdir(dir);
            if (!entry) { if (errno) err = errno; break; }
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."))
                continue;
            err = remove_entry(fd, entry->d_name, cancel, context);
            if (err) break;
        }
        closedir(dir);
    }
    /* Invalidate the disposable size cache only after the complete pass.
     * On a partial result, leave it untouched for separate reconciliation. */
    if (!err && unlinkat(fd[0], "directorysizes", 0) < 0 &&
        errno != ENOENT) err = errno;
    for (int i = 0; i < 3; ++i) close(fd[i]);
    return err;
}
