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
#ifdef __cplusplus
}
#endif
#endif
