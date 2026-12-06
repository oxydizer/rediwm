#define _GNU_SOURCE
#include "../src/platform/safe_fs.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>

static int stop(void *context) {
    (void)context;
    return 1;
}

static void removal_tests(int root) {
    assert(mkdirat(root, "tree", 0700) == 0);
    assert(mkdirat(root, "outside", 0700) == 0);
    int tree, outside;
    assert(rediwm_fs_open_child(root, "tree", &tree) == 0);
    assert(rediwm_fs_open_child(root, "outside", &outside) == 0);
    int file = openat(outside, "keep", O_CREAT | O_EXCL | O_WRONLY, 0600);
    assert(file >= 0);
    close(file);
    assert(symlinkat("../outside", tree, "link") == 0);
    assert(mkdirat(tree, "nested", 0700) == 0);
    struct rediwm_fs_identity id, other;
    assert(rediwm_fs_identity_fd(tree, &id) == 0);
    assert(rediwm_fs_identity_fd(outside, &other) == 0);
    assert(rediwm_fs_rename_noreplace(root, "tree", root, "outside") == EEXIST);
    assert(rediwm_fs_rename_noreplace(root, "tree", root, "renamed") == 0);
    uint64_t count;
    assert(rediwm_fs_remove_tree_at(root, "renamed", &other, 64, NULL, NULL, &count) == ESTALE);
    assert(count == 0);
    assert(rediwm_fs_remove_tree_at(root, "renamed", &id, 64, stop, NULL, &count) == ECANCELED);
    assert(count == 0);
    assert(rediwm_fs_remove_tree_at(root, "renamed", &id, 1, NULL, NULL, &count) == EOVERFLOW);
    assert(count == 0);
    assert(rediwm_fs_remove_tree_at(root, "renamed", &id, 64, NULL, NULL, &count) == 0);
    assert(count == 3);
    assert(rediwm_fs_identity_at(root, "renamed", &id) == ENOENT);
    assert(rediwm_fs_identity_at(outside, "keep", &id) == 0);
    close(tree);
    assert(unlinkat(outside, "keep", 0) == 0);
    close(outside);
    assert(unlinkat(root, "outside", AT_REMOVEDIR) == 0);
    puts("PASS: atomic rename, identity fencing, cancellation, depth limit and removal");
}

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
    removal_tests(root);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: shared filesystem acquisition and identity");
    return 0;
}
