#ifndef REDIWM_SAFE_FS_H
#define REDIWM_SAFE_FS_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Return zero or a positive errno. Outputs are unchanged on failure.
 * Input descriptors are borrowed; successful opens return owned CLOEXEC fds.
 * Identity is runtime-only. Never persist mount_id across boots. */
struct rediwm_fs_identity {
    uint64_t mount_id, inode;
    uint32_t dev_major, dev_minor, mode, uid;
};
int rediwm_fs_open_root(const char *path, int *out);
int rediwm_fs_open_child(int parent, const char *name, int *out);
int rediwm_fs_identity_at(int parent, const char *name, struct rediwm_fs_identity *out);
int rediwm_fs_identity_fd(int fd, struct rediwm_fs_identity *out);
/* Atomic destination exclusion; no cross-device fallback. */
int rediwm_fs_rename_noreplace(int from, const char *source, int to, const char *destination);
/* Stop at first failure. removed counts successful unlink/rmdir calls even
 * on error. Depth 1 permits a leaf or empty directory; maximum 64.
 * Caller must isolate the tree from concurrent writers. Identity checks
 * are not atomic with unlink. Callback returns nonzero to cancel. */
typedef int (*rediwm_fs_cancel)(void *context);
int rediwm_fs_remove_tree_at(int parent, const char *name,
    const struct rediwm_fs_identity *expected, unsigned depth,
    rediwm_fs_cancel cancel, void *context, uint64_t *removed);
#ifdef __cplusplus
}
#endif
#endif
