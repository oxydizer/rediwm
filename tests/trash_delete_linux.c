#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>
#include <sys/mount.h>
#include <sched.h>
#include <sys/wait.h>

int rediwm_trash_remove_entry(int, const char *, bool (*)(void *), void *);
static bool cancelled(void *ctx) { (void)ctx; return true; }

struct replacement { int root; unsigned calls; };
static bool replace_entry(void *opaque) {
    struct replacement *r = opaque;
    if (++r->calls == 2) {
        assert(renameat(r->root, "victim", r->root, "original") == 0);
        int fd = openat(r->root, "victim", O_CREAT | O_EXCL | O_WRONLY, 0600);
        assert(fd >= 0);
        close(fd);
    }
    return false;
}

static void mount_test(int root) {
    /* Run in a private mount namespace; never modify host mounts. */
    pid_t child = fork();
    assert(child >= 0);
    if (!child) {
        if (unshare(CLONE_NEWUSER | CLONE_NEWNS) < 0)
            _exit(77);
        if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) < 0)
            _exit(77);
        if (fchdir(root) < 0) _exit(1);
        if (mount("keep", "mountpoint", NULL, MS_BIND, NULL) < 0)
            _exit(77);
        assert(rediwm_trash_remove_entry(root, "mountpoint", NULL, NULL) == -1);
        assert(errno == EXDEV);
        assert(umount("mountpoint") == 0);
        _exit(0);
    }
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status));
    if (WEXITSTATUS(status) == 77)
        puts("SKIP: private mount namespace unavailable");
    else
        assert(WEXITSTATUS(status) == 0);
}

int main(void) {
    char path[] = "/tmp/rediwm-trash-delete-XXXXXX";
    assert(mkdtemp(path));
    int root = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(root >= 0);
    assert(mkdirat(root, "tree", 0700) == 0);
    int tree = openat(root, "tree", O_RDONLY | O_DIRECTORY);
    assert(tree >= 0);
    int file = openat(root, "keep", O_CREAT | O_EXCL | O_WRONLY, 0600);
    assert(file >= 0);
    close(file);
    file = openat(tree, ".hidden", O_CREAT | O_EXCL | O_WRONLY, 0600);
    assert(file >= 0);
    close(file);
    assert(mkdirat(tree, "nested", 0700) == 0);
    assert(symlinkat("../keep", tree, "link") == 0);
    assert(symlinkat("missing", tree, "dangling") == 0);
    assert(rediwm_trash_remove_entry(root, "..", NULL, NULL) == -1);
    assert(errno == EINVAL);
    assert(rediwm_trash_remove_entry(root, "tree/.hidden", NULL, NULL) == -1);
    assert(errno == EINVAL);
    assert(rediwm_trash_remove_entry(root, "tree", cancelled, NULL) == -1);
    assert(errno == ECANCELED);
    assert(faccessat(tree, ".hidden", F_OK, 0) == 0);
    close(tree);
    assert(rediwm_trash_remove_entry(root, "tree", NULL, NULL) == 0);
    assert(faccessat(root, "tree", F_OK, 0) == -1 && errno == ENOENT);
    assert(faccessat(root, "keep", F_OK, 0) == 0);
    assert(rediwm_trash_remove_entry(root, "missing", NULL, NULL) == -1);
    assert(errno == ENOENT);
    file = openat(root, "victim", O_CREAT | O_EXCL | O_WRONLY, 0600);
    assert(file >= 0);
    close(file);
    struct replacement replacement = { .root = root };
    assert(rediwm_trash_remove_entry(root, "victim", replace_entry, &replacement) == -1);
    assert(errno == ESTALE);
    assert(faccessat(root, "victim", F_OK, 0) == 0);
    assert(faccessat(root, "original", F_OK, 0) == 0);
    assert(unlinkat(root, "victim", 0) == 0);
    assert(unlinkat(root, "original", 0) == 0);
    file = openat(root, "mountpoint", O_CREAT | O_EXCL | O_WRONLY, 0600);
    assert(file >= 0);
    close(file);
    mount_test(root);
    assert(unlinkat(root, "mountpoint", 0) == 0);
    assert(unlinkat(root, "keep", 0) == 0);
    close(root);
    assert(rmdir(path) == 0);
    return 0;
}
