#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_root_open(const char *, int [3]);
int rediwm_trash_root_validate(int, int, int);

int main(void) {
    char path[] = "/tmp/rediwm-trash-root-XXXXXX";
    assert(mkdtemp(path));
    int root = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(root >= 0);
    int out[3] = {-1, -1, -1};
    assert(rediwm_trash_root_open(path, out) == ENOENT);
    assert(out[0] == -1 && out[1] == -1 && out[2] == -1);
    assert(mkdirat(root, "files", 0700) == 0);
    assert(symlinkat("/tmp", root, "info") == 0);
    assert(rediwm_trash_root_open(path, out) != 0);
    assert(unlinkat(root, "info", 0) == 0);
    assert(mkdirat(root, "info", 0700) == 0);
    assert(fchmodat(root, "info", 0777, 0) == 0);
    assert(rediwm_trash_root_open(path, out) == EACCES);
    assert(fchmodat(root, "info", 0700, 0) == 0);
    assert(fchmod(root, 0777) == 0);
    assert(rediwm_trash_root_open(path, out) == EACCES);
    assert(fchmod(root, 0700) == 0);
    assert(rediwm_trash_root_open(path, out) == 0);
    assert(rediwm_trash_root_validate(out[0], out[1], out[2]) == 0);
    assert(rediwm_trash_root_validate(out[0], out[2], out[1]) == ESTALE);
    assert(renameat(root, "files", root, "oldfiles") == 0);
    assert(mkdirat(root, "files", 0700) == 0);
    assert(rediwm_trash_root_validate(out[0], out[1], out[2]) == ESTALE);
    assert(unlinkat(root, "files", AT_REMOVEDIR) == 0);
    assert(renameat(root, "oldfiles", root, "files") == 0);
    assert(rediwm_trash_root_validate(out[0], out[1], out[2]) == 0);
    for (int i = 0; i < 3; ++i) {
        assert(fcntl(out[i], F_GETFD) & FD_CLOEXEC);
        assert(close(out[i]) == 0);
    }
    assert(unlinkat(root, "files", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    assert(close(root) == 0);
    assert(rmdir(path) == 0);
    puts("PASS: Trash root and child admission");
}
