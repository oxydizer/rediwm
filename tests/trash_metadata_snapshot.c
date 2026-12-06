#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_metadata_snapshot(int, int, const char *);
int rediwm_trash_metadata_matches(int, int, const char *);

static void write_file(int dir, const char *name, const char *value) {
    int fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    assert(write(fd, value, strlen(value)) == (ssize_t)strlen(value));
    assert(close(fd) == 0);
}
int main(void) {
    char path[] = "/tmp/rediwm-trash-metadata-XXXXXX";
    assert(mkdtemp(path));
    int root = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(root >= 0);
    assert(mkdirat(root, "info", 0700) == 0);
    assert(mkdirat(root, "stage", 0700) == 0);
    int info = openat(root, "info", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    int stage = openat(root, "stage", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(info >= 0 && stage >= 0);
    assert(rediwm_trash_metadata_snapshot(info, stage, "../escape") == EINVAL);
    assert(rediwm_trash_metadata_snapshot(info, stage, "missing") == ENOENT);
    const char *data = "[Trash Info]\nPath=/tmp/example\n";
    write_file(info, "item.trashinfo", data);
    assert(rediwm_trash_metadata_snapshot(info, stage, "item") == 0);
    char buf[128] = {0};
    int fd = openat(stage, "metadata", O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    assert(fd >= 0);
    assert(read(fd, buf, sizeof buf) == (ssize_t)strlen(data));
    assert(!strcmp(buf, data));
    assert(close(fd) == 0);
    assert(faccessat(info, "item.trashinfo", F_OK, 0) == 0);
    assert(rediwm_trash_metadata_matches(info, stage, "item") == 0);
    assert(rediwm_trash_metadata_matches(info, stage, "../bad") == EINVAL);
    assert(rediwm_trash_metadata_snapshot(info, stage, "item") == EEXIST);
    /* Identical bytes alone do not prove the live file is the same inode.
     * The current comparator only checks content and live-file stability. */
    assert(renameat(info, "item.trashinfo", info, "old.trashinfo") == 0);
    write_file(info, "item.trashinfo", data);
    assert(rediwm_trash_metadata_matches(info, stage, "item") == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    assert(renameat(info, "old.trashinfo", info, "item.trashinfo") == 0);
    assert(rediwm_trash_metadata_matches(info, stage, "item") == 0);
    assert(unlinkat(stage, "metadata", 0) == 0);
    assert(linkat(info, "item.trashinfo", info, "alias", 0) == 0);
    assert(rediwm_trash_metadata_snapshot(info, stage, "item") == EINVAL);
    assert(unlinkat(info, "alias", 0) == 0);
    assert(fchmodat(info, "item.trashinfo", 0666, 0) == 0);
    assert(rediwm_trash_metadata_snapshot(info, stage, "item") == EINVAL);
    assert(fchmodat(info, "item.trashinfo", 0600, 0) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    assert(symlinkat("/tmp", info, "item.trashinfo") == 0);
    assert(rediwm_trash_metadata_snapshot(info, stage, "item") == ELOOP);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    assert(mkfifoat(info, "item.trashinfo", 0600) == 0);
    assert(rediwm_trash_metadata_snapshot(info, stage, "item") == EINVAL);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    write_file(info, "item.trashinfo", data);
    assert(rediwm_trash_metadata_snapshot(info, stage, "item") == 0);
    assert(rediwm_trash_metadata_matches(info, stage, "item") == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    write_file(info, "item.trashinfo", "changed");
    assert(rediwm_trash_metadata_matches(info, stage, "item") == ESTALE);
    assert(unlinkat(stage, "metadata", 0) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    assert(close(info) == 0);
    assert(close(stage) == 0);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "stage", AT_REMOVEDIR) == 0);
    assert(close(root) == 0);
    assert(rmdir(path) == 0);
    puts("PASS: durable metadata snapshot, conflicts and unsafe source rejection");
}
