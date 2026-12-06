#define _GNU_SOURCE
#include "../platform/safe_fs.h"
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

/* Only accept directories owned by the effective user, with no group
 * or other write access. Inputs are trusted configured Trash paths.
 * This does not authenticate arbitrary per-volume Trash candidates. */
static int owned(int fd, struct rediwm_fs_identity *id) {
    int err = rediwm_fs_identity_fd(fd, id);
    if (err) return err;
    if (!S_ISDIR(id->mode)) return ENOTDIR;
    if (id->uid != geteuid() || (id->mode & 0022)) return EACCES;
    return 0;
}

int rediwm_trash_root_open(const char *path, int out[3]) {
    if (!out) return EINVAL;
    int root = -1, files = -1, info = -1;
    struct rediwm_fs_identity a, b, c;
    int err = rediwm_fs_open_root(path, &root);
    if (!err) err = owned(root, &a);
    if (!err) err = rediwm_fs_open_child(root, "files", &files);
    if (!err) err = owned(files, &b);
    if (!err) err = rediwm_fs_open_child(root, "info", &info);
    if (!err) err = owned(info, &c);
    if (!err && (a.mount_id != b.mount_id || a.mount_id != c.mount_id))
        err = EXDEV;
    if (!err && (a.inode == b.inode || a.inode == c.inode || b.inode == c.inode))
        err = EINVAL;
    if (err) {
        if (info >= 0) close(info);
        if (files >= 0) close(files);
        if (root >= 0) close(root);
        return err;
    }
    out[0] = root;
    out[1] = files;
    out[2] = info;
    return 0;
}

/* Validate an existing descriptor triplet against names under its root.
 * A caller cannot authorize deletion using unrelated or replaced child
 * directories. Descriptors remain borrowed. */
static int same(const struct rediwm_fs_identity *a,
                const struct rediwm_fs_identity *b) {
    return a->mount_id == b->mount_id && a->inode == b->inode &&
           a->dev_major == b->dev_major && a->dev_minor == b->dev_minor &&
           a->uid == b->uid && (a->mode & S_IFMT) == (b->mode & S_IFMT);
}
int rediwm_trash_root_validate(int root, int files, int info) {
    struct rediwm_fs_identity a, b, c, named;
    int err = owned(root, &a);
    if (!err) err = owned(files, &b);
    if (!err) err = owned(info, &c);
    if (!err && (a.mount_id != b.mount_id || a.mount_id != c.mount_id ||
                 same(&a, &b) || same(&a, &c) || same(&b, &c)))
        err = EXDEV;
    if (!err) err = rediwm_fs_identity_at(root, "files", &named);
    if (!err && !same(&named, &b)) err = ESTALE;
    if (!err) err = rediwm_fs_identity_at(root, "info", &named);
    if (!err && !same(&named, &c)) err = ESTALE;
    return err;
}
