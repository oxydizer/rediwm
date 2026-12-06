#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_intent_write(int, const char *);
int rediwm_trash_metadata_restore(int, int, const char *, int, int *);

static int make(int dir, const char *name) {
    int fd = openat(dir, name, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    assert(fd >= 0);
    assert(write(fd, "record", 6) == 6);
    return fd;
}

int main(void) {
    char path[] = "/tmp/rediwm-trash-restore-XXXXXX";
    assert(mkdtemp(path));
    int root = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(root >= 0);
    assert(mkdirat(root, "stage", 0700) == 0);
    assert(mkdirat(root, "info", 0700) == 0);
    int stage = openat(root, "stage", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    int info = openat(root, "info", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(stage >= 0 && info >= 0);
    assert(rediwm_trash_intent_write(stage, "item") == 0);
    int pin = make(stage, "metadata-owned");
    int snapshot = make(stage, "metadata");
    assert(close(snapshot) == 0);
    int live = make(info, "item.trashinfo");
    int moved = 99;
    assert(rediwm_trash_metadata_restore(stage, info, "item", pin, &moved) == EEXIST);
    assert(!moved);
    struct stat a, b;
    assert(fstat(live, &a) == 0);
    assert(fstatat(info, "item.trashinfo", &b, 0) == 0);
    assert(a.st_ino == b.st_ino);
    assert(fstat(pin, &a) == 0);
    assert(fstatat(stage, "metadata-owned", &b, 0) == 0);
    assert(a.st_ino == b.st_ino);
    assert(rediwm_trash_metadata_restore(stage, info, "wrong", pin, &moved) == ESTALE);
    assert(!moved);
    assert(close(live) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    assert(rediwm_trash_metadata_restore(stage, info, "item", pin, &moved) == 0);
    assert(moved);
    assert(fstatat(info, "item.trashinfo", &b, 0) == 0);
    assert(a.st_ino == b.st_ino);
    assert(faccessat(stage, "intent", F_OK, 0) == 0);
    assert(faccessat(stage, "metadata", F_OK, 0) == 0);
    assert(close(pin) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    assert(unlinkat(stage, "intent", 0) == 0);
    assert(unlinkat(stage, "metadata", 0) == 0);
    assert(close(stage) == 0);
    assert(close(info) == 0);
    assert(unlinkat(root, "stage", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    assert(close(root) == 0);
    assert(rmdir(path) == 0);
    puts("PASS: retained metadata restore, collision exclusion and evidence retention");
    return 0;
}
