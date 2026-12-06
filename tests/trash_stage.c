#define _GNU_SOURCE
#include "../src/platform/safe_fs.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>

int rediwm_trash_stage_remove(int, int, const char *,
    const struct rediwm_fs_identity *, rediwm_fs_cancel, void *, int *, uint64_t *);

int rediwm_trash_stage_recover(int, int, const char *,
    const struct rediwm_fs_identity *);

int rediwm_trash_remove_recover(int, int, const char *,
    const struct rediwm_fs_identity *, rediwm_fs_cancel, void *, int *, uint64_t *);

static int cancel_after_stage(void *ctx) {
    unsigned *calls = ctx;
    return ++*calls >= 2;
}

static void make_file(int fd, const char *name) {
    int file = openat(fd, name, O_CREAT | O_EXCL | O_WRONLY, 0600);
    assert(file >= 0);
    assert(close(file) == 0);
}

int main(void) {
    char path[] = "/tmp/rediwm-trash-stage-XXXXXX";
    assert(mkdtemp(path));
    int root, files, staging, info;
    assert(rediwm_fs_open_root(path, &root) == 0);
    assert(mkdirat(root, "files", 0700) == 0);
    assert(mkdirat(root, "staging", 0700) == 0);
    assert(mkdirat(root, "info", 0700) == 0);
    assert(rediwm_fs_open_child(root, "files", &files) == 0);
    assert(rediwm_fs_open_child(root, "staging", &staging) == 0);
    assert(rediwm_fs_open_child(root, "info", &info) == 0);
    make_file(files, "item");
    make_file(info, "item.trashinfo");
    make_file(staging, "item");
    struct rediwm_fs_identity id, check;
    assert(rediwm_fs_identity_at(files, "item", &id) == 0);
    int staged;
    uint64_t removed;
    assert(rediwm_trash_stage_remove(files, staging, "item", &id,
        NULL, NULL, &staged, &removed) == EEXIST);
    assert(!staged && !removed);
    assert(rediwm_fs_identity_at(files, "item", &check) == 0);
    assert(check.inode == id.inode);
    assert(unlinkat(staging, "item", 0) == 0);
    unsigned calls = 0;
    assert(rediwm_trash_stage_remove(files, staging, "item", &id,
        cancel_after_stage, &calls, &staged, &removed) == ECANCELED);
    assert(staged && !removed);
    assert(rediwm_fs_identity_at(files, "item", &check) == ENOENT);
    assert(rediwm_fs_identity_at(staging, "item", &check) == 0);
    assert(check.inode == id.inode);
    assert(rediwm_fs_identity_at(info, "item.trashinfo", &check) == 0);
    make_file(files, "item");
    assert(rediwm_fs_identity_at(files, "item", &check) == 0);
    assert(rediwm_trash_stage_recover(files, staging, "item", &check) == ESTALE);
    assert(rediwm_trash_stage_recover(files, staging, "item", &id) == EEXIST);
    assert(rediwm_fs_identity_at(staging, "item", &check) == 0);
    assert(check.inode == id.inode);
    assert(unlinkat(files, "item", 0) == 0);
    assert(rediwm_trash_stage_recover(files, staging, "item", &id) == 0);
    assert(rediwm_fs_identity_at(files, "item", &check) == 0);
    assert(check.inode == id.inode);
    int recovery_error;
    calls = 0;
    assert(rediwm_trash_remove_recover(files, staging, "item", &id,
        cancel_after_stage, &calls, &recovery_error, &removed) == ECANCELED);
    assert(!recovery_error && !removed);
    assert(rediwm_fs_identity_at(files, "item", &check) == 0);
    assert(check.inode == id.inode);
    assert(rediwm_fs_identity_at(staging, "item", &check) == ENOENT);
    assert(rediwm_trash_stage_remove(files, staging, "item", &id,
        NULL, NULL, &staged, &removed) == 0);
    assert(staged && removed == 1);
    assert(rediwm_fs_identity_at(staging, "item", &check) == ENOENT);
    assert(rediwm_fs_identity_at(info, "item.trashinfo", &check) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    close(info);
    close(staging);
    close(files);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "staging", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "files", AT_REMOVEDIR) == 0);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: staging collision, cancellation, recovery and deletion");
    return 0;
}
