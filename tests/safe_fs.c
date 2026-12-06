#define _GNU_SOURCE
#include "../src/platform/safe_fs.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>

int main(void) {
    char path[] = "/tmp/rediwm-safe-fs-XXXXXX";
    assert(mkdtemp(path));
    int root = -1, child = -1;
    assert(rediwm_fs_open_root(path, &root) == 0);
    assert(fcntl(root, F_GETFD) & FD_CLOEXEC);
    assert(mkdirat(root, "child", 0700) == 0);
    assert(symlinkat("child", root, "link") == 0);
    assert(rediwm_fs_open_child(root, "child", &child) == 0);
    assert(fcntl(child, F_GETFD) & FD_CLOEXEC);
    struct rediwm_fs_identity a, b, link;
    assert(rediwm_fs_identity_at(root, "child", &a) == 0);
    assert(rediwm_fs_identity_fd(child, &b) == 0);
    assert(a.inode == b.inode && a.mount_id == b.mount_id);
    assert(rediwm_fs_identity_at(root, "link", &link) == 0);
    assert(S_ISLNK(link.mode));
    int untouched = -123;
    assert(rediwm_fs_open_child(root, "link", &untouched) != 0);
    assert(rediwm_fs_open_child(root, "..", &untouched) == EINVAL);
    assert(rediwm_fs_open_child(root, "child/.", &untouched) == EINVAL);
    assert(rediwm_fs_open_child(root, "missing", &untouched) == ENOENT);
    assert(untouched == -123);
    assert(rediwm_fs_identity_at(root, "missing", &a) == ENOENT);
    assert(a.inode == b.inode && a.mount_id == b.mount_id);
    assert(rediwm_fs_open_root("/", &untouched) == EINVAL);
    assert(rediwm_fs_open_root("relative", &untouched) == EINVAL);
    close(child);
    assert(unlinkat(root, "link", 0) == 0);
    assert(unlinkat(root, "child", AT_REMOVEDIR) == 0);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: shared filesystem acquisition and identity");
    return 0;
}
