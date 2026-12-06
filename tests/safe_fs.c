#define _GNU_SOURCE
#include "../src/platform/safe_fs.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>
#include <dirent.h>
#include <sys/mount.h>
#include <sched.h>
#include <sys/wait.h>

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

static unsigned fd_count(void) {
    DIR *dir = opendir("/proc/self/fd");
    assert(dir);
    unsigned count = 0;
    while (readdir(dir)) ++count;
    assert(closedir(dir) == 0);
    return count;
}

struct cancel_after {
    int parent;
    unsigned initial;
};
static int after_removal(void *context) {
    struct cancel_after *state = context;
    DIR *dir = fdopendir(openat(state->parent, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC));
    assert(dir);
    unsigned count = 0;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (entry->d_name[0] != '.') ++count;
    }
    assert(closedir(dir) == 0);
    return count < state->initial;
}

static void partial_tests(int root) {
    unsigned before = fd_count();
    assert(mkdirat(root, "partial", 0700) == 0);
    int fd;
    assert(rediwm_fs_open_child(root, "partial", &fd) == 0);
    for (unsigned i = 0; i < 32; ++i) {
        char name[16];
        snprintf(name, sizeof name, "file%u", i);
        int file = openat(fd, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
        assert(file >= 0);
        close(file);
    }
    struct rediwm_fs_identity id;
    assert(rediwm_fs_identity_fd(fd, &id) == 0);
    struct cancel_after state = {fd, 32};
    uint64_t count;
    assert(rediwm_fs_remove_tree_at(root, "partial", &id, 64, after_removal, &state, &count) == ECANCELED);
    assert(count == 1);
    assert(fd_count() == before + 1);
    assert(rediwm_fs_remove_tree_at(root, "partial", &id, 64, NULL, NULL, &count) == 0);
    assert(count == 32);
    close(fd);
    assert(fd_count() == before);
    puts("PASS: partial cancellation and descriptor ownership");
}

static void mount_tests(int root, const char *path) {
    /* Child-only mount namespace. Never mount over user data. */
    fflush(stdout);
    pid_t pid = fork();
    assert(pid >= 0);
    if (pid == 0) {
        if (unshare(CLONE_NEWNS) < 0) {
            if (errno == EPERM || errno == ENOSYS || errno == EINVAL) _exit(77);
            _exit(1);
        }
        assert(mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) == 0);
        char source[256], target[256];
        snprintf(source, sizeof source, "%s/mount-source", path);
        snprintf(target, sizeof target, "%s/mount-target", path);
        assert(mount(source, target, NULL, MS_BIND, NULL) == 0);
        struct rediwm_fs_identity a, b;
        assert(rediwm_fs_identity_at(root, "mount-source", &a) == 0);
        assert(rediwm_fs_identity_at(root, "mount-target", &b) == 0);
        assert(a.dev_major == b.dev_major && a.dev_minor == b.dev_minor);
        assert(a.mount_id != b.mount_id);
        int fd = -1;
        assert(rediwm_fs_open_child(root, "mount-target", &fd) == EXDEV);
        uint64_t count;
        assert(rediwm_fs_remove_tree_at(root, "mount-target", &b, 64, NULL, NULL, &count) == EXDEV);
        assert(count == 0);
        assert(umount(target) == 0);
        _exit(0);
    }
    int status;
    assert(waitpid(pid, &status, 0) == pid);
    assert(WIFEXITED(status));
    if (WEXITSTATUS(status) == 77) puts("SKIP: mount namespace unavailable");
    else {
        assert(WEXITSTATUS(status) == 0);
        puts("PASS: same-device bind mount containment");
    }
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
    partial_tests(root);
    assert(mkdirat(root, "mount-source", 0700) == 0);
    assert(mkdirat(root, "mount-target", 0700) == 0);
    mount_tests(root, path);
    assert(unlinkat(root, "mount-source", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "mount-target", AT_REMOVEDIR) == 0);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: shared filesystem acquisition and identity");
    return 0;
}
