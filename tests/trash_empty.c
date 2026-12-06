#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include "../src/platform/safe_fs.h"

int rediwm_trash_empty(const char *, rediwm_fs_cancel, void *);
static int cancel(void *context) { (void)context; return 1; }
static void make(int fd, const char *name) {
    int f = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(f >= 0);
    assert(close(f) == 0);
}
int main(void) {
    char path[] = "/tmp/rediwm-empty-XXXXXX";
    assert(mkdtemp(path));
    int root = open(path, O_RDONLY | O_DIRECTORY);
    assert(root >= 0);
    assert(mkdirat(root, "files", 0700) == 0);
    assert(mkdirat(root, "info", 0700) == 0);
    int files = openat(root, "files", O_RDONLY | O_DIRECTORY);
    int info = openat(root, "info", O_RDONLY | O_DIRECTORY);
    assert(files >= 0 && info >= 0);
    make(root, "outside");
    make(files, "item");
    make(info, "item.trashinfo");
    make(info, "unrelated.trashinfo");
    assert(symlinkat("../outside", files, "link") == 0);
    make(info, "link.trashinfo");
    assert(rediwm_trash_empty(path, cancel, NULL) == ECANCELED);
    assert(faccessat(files, "item", F_OK, 0) == 0);
    assert(faccessat(info, "item.trashinfo", F_OK, 0) == 0);
    assert(rediwm_trash_empty(path, NULL, NULL) == 0);
    assert(faccessat(files, "item", F_OK, 0) < 0 && errno == ENOENT);
    assert(faccessat(info, "item.trashinfo", F_OK, 0) < 0 && errno == ENOENT);
    struct stat st;
    assert(fstatat(files, "link", &st, AT_SYMLINK_NOFOLLOW) < 0 && errno == ENOENT);
    assert(faccessat(info, "link.trashinfo", F_OK, 0) < 0 && errno == ENOENT);
    assert(faccessat(root, "outside", F_OK, 0) == 0);
    assert(faccessat(info, "unrelated.trashinfo", F_OK, 0) == 0);
    assert(rediwm_trash_empty(path, NULL, NULL) == 0);
    assert(unlinkat(info, "unrelated.trashinfo", 0) == 0);
    assert(unlinkat(root, "outside", 0) == 0);
    close(files); close(info);
    assert(unlinkat(root, "files", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: native Empty Trash, cancellation, symlink containment and repeated emptying");
    return 0;
}
