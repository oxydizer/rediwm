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
#endif
