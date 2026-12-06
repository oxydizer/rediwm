#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_remove_entry(int, const char *, bool (*)(void *), void *);
static bool cancelled(void *ctx) { (void)ctx; return true; }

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
    assert(unlinkat(root, "keep", 0) == 0);
    close(root);
    assert(rmdir(path) == 0);
    return 0;
}
