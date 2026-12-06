#define _GNU_SOURCE
#include "safe_fs.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>
#if defined(__linux__)
#include <linux/openat2.h>
#include <linux/stat.h>
#include <sys/syscall.h>
#include <sys/stat.h>
#include <limits.h>
#include <dirent.h>
#include <linux/fs.h>

static int component(const char *name) {
    return name && *name && strcmp(name, ".") && strcmp(name, "..") &&
           !strchr(name, '/');
}

int rediwm_fs_open_root(const char *path, int *out) {
    if (!path || !out || path[0] != '/' || !path[1]) return EINVAL;
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return errno;
    const char *p = path + 1;
    for (;;) {
        const char *end = strchr(p, '/');
        size_t len = end ? (size_t)(end - p) : strlen(p);
        char name[NAME_MAX + 1];
        if (!len || len > NAME_MAX) {
            close(fd);
            return len ? ENAMETOOLONG : EINVAL;
        }
        memcpy(name, p, len);
        name[len] = 0;
        if (!component(name)) {
            close(fd);
            return EINVAL;
        }
        int next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        int err = next < 0 ? errno : 0;
        close(fd);
        if (err) return err;
        fd = next;
        if (!end) break;
        p = end + 1;
    }
    *out = fd;
    return 0;
}

int rediwm_fs_open_child(int parent, const char *name, int *out) {
    if (parent < 0 || !component(name) || !out) return EINVAL;
    struct open_how how = {
        .flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW,
        .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV,
    };
    int fd = (int)syscall(SYS_openat2, parent, name, &how, sizeof how);
    if (fd < 0) return errno;
    *out = fd;
    return 0;
}

static int identity(int fd, const char *name, int flags, struct rediwm_fs_identity *out) {
    if (fd < 0 || !out) return EINVAL;
    struct statx st = {0};
    unsigned mask = STATX_TYPE | STATX_MODE | STATX_INO | STATX_UID | STATX_MNT_ID;
    if (syscall(SYS_statx, fd, name, flags, mask, &st) < 0) return errno;
    if ((st.stx_mask & mask) != mask) return ENOTSUP;
    *out = (struct rediwm_fs_identity){
        .mount_id = st.stx_mnt_id, .inode = st.stx_ino,
        .dev_major = st.stx_dev_major, .dev_minor = st.stx_dev_minor,
        .mode = st.stx_mode, .uid = st.stx_uid,
    };
    return 0;
}

int rediwm_fs_identity_at(int parent, const char *name, struct rediwm_fs_identity *out) {
    if (!component(name)) return EINVAL;
    return identity(parent, name, AT_SYMLINK_NOFOLLOW | AT_NO_AUTOMOUNT, out);
}

int rediwm_fs_identity_fd(int fd, struct rediwm_fs_identity *out) {
    return identity(fd, "", AT_EMPTY_PATH, out);
}
int rediwm_fs_rename_noreplace(int from, const char *source, int to, const char *destination) {
    if (from < 0 || to < 0 || !component(source) || !component(destination)) return EINVAL;
    if (syscall(SYS_renameat2, from, source, to, destination, RENAME_NOREPLACE) < 0)
        return errno;
    return 0;
}

static int same(const struct rediwm_fs_identity *a, const struct rediwm_fs_identity *b) {
    return a->mount_id == b->mount_id && a->inode == b->inode &&
        a->dev_major == b->dev_major && a->dev_minor == b->dev_minor &&
        (a->mode & S_IFMT) == (b->mode & S_IFMT) && a->uid == b->uid;
}

static int check_name(int parent, const char *name, const struct rediwm_fs_identity *expected) {
    struct rediwm_fs_identity current;
    int err = rediwm_fs_identity_at(parent, name, &current);
    return err ? err : same(&current, expected) ? 0 : ESTALE;
}

struct removal {
    rediwm_fs_cancel cancel;
    void *context;
    uint64_t removed;
    uint64_t mount;
};

static int cancelled(struct removal *state) {
    return state->cancel && state->cancel(state->context);
}

static int remove_entry(int parent, const char *name, const struct rediwm_fs_identity *expected,
                        unsigned depth, struct removal *state) {
    if (cancelled(state)) return ECANCELED;
    if (!depth) return EOVERFLOW;
    struct open_how how = {
        .flags = O_PATH | O_NOFOLLOW | O_CLOEXEC,
        .resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS | RESOLVE_NO_XDEV,
    };
    int pin = (int)syscall(SYS_openat2, parent, name, &how, sizeof how);
    if (pin < 0) return errno;
    struct rediwm_fs_identity actual;
    int err = rediwm_fs_identity_fd(pin, &actual);
    if (!err && actual.mount_id != state->mount) err = EXDEV;
    if (!err && !same(&actual, expected)) err = ESTALE;
    if (err) goto done;
    int directory = S_ISDIR(actual.mode);
    if (directory) {
        int fd;
        err = rediwm_fs_open_child(parent, name, &fd);
        if (err) goto done;
        struct rediwm_fs_identity opened;
        err = rediwm_fs_identity_fd(fd, &opened);
        if (!err && !same(&actual, &opened)) err = ESTALE;
        if (err) { close(fd); goto done; }
        DIR *stream = fdopendir(fd);
        if (!stream) { err = errno; close(fd); goto done; }
        for (;;) {
            if (cancelled(state)) { err = ECANCELED; break; }
            errno = 0;
            struct dirent *entry = readdir(stream);
            if (!entry) { err = errno; break; }
            if (!component(entry->d_name)) continue;
            err = check_name(parent, name, &actual);
            if (err) break;
            struct rediwm_fs_identity next;
            err = rediwm_fs_identity_at(fd, entry->d_name, &next);
            if (err) break;
            err = remove_entry(fd, entry->d_name, &next, depth - 1, state);
            if (err) break;
        }
        if (closedir(stream) < 0 && !err) err = errno;
        if (err) goto done;
    }
    if (cancelled(state)) { err = ECANCELED; goto done; }
    err = check_name(parent, name, &actual);
    if (err) goto done;
    if (state->removed == UINT64_MAX) { err = EOVERFLOW; goto done; }
    if (unlinkat(parent, name, directory ? AT_REMOVEDIR : 0) < 0) err = errno;
    else ++state->removed;
done:
    close(pin);
    return err;
}

int rediwm_fs_remove_tree_at(int parent, const char *name,
    const struct rediwm_fs_identity *expected, unsigned depth,
    rediwm_fs_cancel cancel, void *context, uint64_t *removed) {
    if (!removed) return EINVAL;
    *removed = 0;
    if (parent < 0 || !component(name) || !expected || !depth || depth > 64) return EINVAL;
    struct rediwm_fs_identity root;
    int err = rediwm_fs_identity_fd(parent, &root);
    if (err) return err;
    if (!S_ISDIR(root.mode)) return ENOTDIR;
    if (root.mount_id != expected->mount_id) return EXDEV;
    struct removal state = { .cancel = cancel, .context = context, .mount = root.mount_id };
    err = remove_entry(parent, name, expected, depth, &state);
    *removed = state.removed;
    return err;
}
#else
/* Containment is not yet qualified on FreeBSD. Fail closed. */
int rediwm_fs_open_root(const char *path, int *out) {
    (void)path; (void)out; return ENOTSUP;
}
int rediwm_fs_open_child(int parent, const char *name, int *out) {
    (void)parent; (void)name; (void)out; return ENOTSUP;
}
int rediwm_fs_identity_at(int parent, const char *name, struct rediwm_fs_identity *out) {
    (void)parent; (void)name; (void)out; return ENOTSUP;
}
int rediwm_fs_identity_fd(int fd, struct rediwm_fs_identity *out) {
    (void)fd; (void)out; return ENOTSUP;
}
int rediwm_fs_rename_noreplace(int from, const char *source, int to, const char *destination) {
    (void)from; (void)source; (void)to; (void)destination; return ENOTSUP;
}
int rediwm_fs_remove_tree_at(int parent, const char *name,
    const struct rediwm_fs_identity *expected, unsigned depth,
    rediwm_fs_cancel cancel, void *context, uint64_t *removed) {
    (void)parent; (void)name; (void)expected; (void)depth; (void)cancel; (void)context;
    if (removed) *removed = 0;
    return ENOTSUP;
}
#endif
