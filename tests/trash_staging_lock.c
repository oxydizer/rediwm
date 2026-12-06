#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include "../src/platform/safe_fs.h"

int rediwm_trash_staging_acquire(int root, int *out);
int rediwm_trash_staging_require_empty(int staging);

int main(void) {
    char path[] = "/tmp/rediwm-trash-lock-XXXXXX";
    assert(mkdtemp(path));
    int root, stage, other = -1;
    assert(rediwm_fs_open_root(path, &root) == 0);
    assert(rediwm_trash_staging_acquire(root, &stage) == 0);
    assert(rediwm_trash_staging_require_empty(stage) == 0);
    int err = rediwm_trash_staging_acquire(root, &other);
    assert(err == EWOULDBLOCK || err == EAGAIN);
    assert(other == -1);
    close(stage);
    pid_t child = fork();
    assert(child >= 0);
    if (!child) {
        int fd;
        if (rediwm_trash_staging_acquire(root, &fd)) _exit(1);
        int item = openat(fd, "retained", O_CREAT | O_EXCL | O_WRONLY, 0600);
        _exit(item < 0 ? 2 : 0);
    }
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert(rediwm_trash_staging_acquire(root, &stage) == 0);
    assert(faccessat(stage, "retained", F_OK, 0) == 0);
    assert(rediwm_trash_staging_require_empty(stage) == ENOTEMPTY);
    assert(rediwm_trash_staging_require_empty(stage) == ENOTEMPTY);
    assert(unlinkat(stage, "retained", 0) == 0);
    assert(rediwm_trash_staging_require_empty(stage) == 0);
    assert(symlinkat("/nonexistent", stage, ".hidden") == 0);
    assert(rediwm_trash_staging_require_empty(stage) == ENOTEMPTY);
    assert(unlinkat(stage, ".hidden", 0) == 0);
    assert(rediwm_trash_staging_require_empty(stage) == 0);
    assert(rediwm_trash_staging_require_empty(-1) == EBADF);
    assert(fchmod(stage, 0755) == 0);
    close(stage);
    assert(rediwm_trash_staging_acquire(root, &other) == EACCES);
    assert(unlinkat(root, ".rediwm-empty-staging", AT_REMOVEDIR) == 0);
    assert(symlinkat("/tmp", root, ".rediwm-empty-staging") == 0);
    assert(rediwm_trash_staging_acquire(root, &other) != 0);
    assert(unlinkat(root, ".rediwm-empty-staging", 0) == 0);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: staging exclusion, process-exit retention and unsafe directory rejection");
}
