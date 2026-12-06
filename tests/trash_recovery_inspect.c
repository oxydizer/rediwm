#define _GNU_SOURCE
#include "../src/platform/safe_fs.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_intent_write(int, const char *);
int rediwm_trash_metadata_snapshot(int, int, const char *);
struct rediwm_trash_recovery_status {
    char name[256];
    int has_payload, has_source, has_snapshot, metadata_match;
    int has_claimed_metadata;
};
int rediwm_trash_recovery_inspect(int, int, int,
    struct rediwm_trash_recovery_status *);

static void write_file(int parent, const char *name, const char *text) {
    int fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    assert(write(fd, text, strlen(text)) == (ssize_t)strlen(text));
    assert(close(fd) == 0);
}
int main(void) {
    char path[] = "/tmp/rediwm-trash-recovery-XXXXXX";
    assert(mkdtemp(path));
    int root, staging, files, info, payload;
    assert(rediwm_fs_open_root(path, &root) == 0);
    assert(mkdirat(root, "staging", 0700) == 0);
    assert(mkdirat(root, "files", 0700) == 0);
    assert(mkdirat(root, "info", 0700) == 0);
    assert(rediwm_fs_open_child(root, "staging", &staging) == 0);
    assert(rediwm_fs_open_child(root, "files", &files) == 0);
    assert(rediwm_fs_open_child(root, "info", &info) == 0);
    struct rediwm_trash_recovery_status status;
    assert(rediwm_trash_recovery_inspect(staging, files, info, &status) == ENOENT);
    write_file(files, "item", "payload");
    write_file(info, "item.trashinfo", "[Trash Info]\nPath=/tmp/item\n");
    assert(rediwm_trash_intent_write(staging, "item") == 0);
    assert(rediwm_trash_metadata_snapshot(info, staging, "item") == 0);
    assert(rediwm_trash_recovery_inspect(staging, files, info, &status) == 0);
    assert(!strcmp(status.name, "item"));
    assert(status.has_source && !status.has_payload);
    assert(status.has_snapshot && status.metadata_match);
    assert(mkdirat(staging, "payload", 0700) == 0);
    assert(rediwm_fs_open_child(staging, "payload", &payload) == 0);
    assert(rediwm_fs_rename_noreplace(files, "item", payload, "item") == 0);
    assert(rediwm_trash_recovery_inspect(staging, files, info, &status) == 0);
    assert(status.has_payload && !status.has_source && status.metadata_match);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    write_file(info, "item.trashinfo", "replacement");
    assert(rediwm_trash_recovery_inspect(staging, files, info, &status) == 0);
    assert(status.has_payload && !status.metadata_match);
    write_file(staging, "metadata-owned", "publisher caught in race");
    assert(rediwm_trash_recovery_inspect(staging, files, info, &status) == 0);
    assert(status.has_claimed_metadata && status.has_payload);
    assert(unlinkat(staging, "metadata-owned", 0) == 0);
    assert(unlinkat(payload, "item", 0) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    assert(unlinkat(staging, "metadata", 0) == 0);
    assert(unlinkat(staging, "intent", 0) == 0);
    close(payload);
    assert(unlinkat(staging, "payload", AT_REMOVEDIR) == 0);
    close(staging); close(files); close(info);
    assert(unlinkat(root, "staging", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "files", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: retained transaction inspection never mutates recovery data");
}
