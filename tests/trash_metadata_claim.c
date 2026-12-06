#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_metadata_snapshot_pinned(int, int, const char *, int *);
int rediwm_trash_metadata_claim(int, int, const char *, int, int *);
int rediwm_trash_metadata_claim_with_hook(int, int, const char *, int, int *,
    void (*)(void *), void *);
int rediwm_trash_metadata_dispose(int, int);

static const char *record = "[Trash Info]\nPath=/tmp/example\n";

static void make(int parent, const char *name, const char *text) {
    int fd = openat(parent, name, O_WRONLY | O_EXCL | O_CREAT | O_CLOEXEC, 0600);
    assert(fd >= 0);
    assert(write(fd, text, strlen(text)) == (ssize_t)strlen(text));
    assert(close(fd) == 0);
}

static void reset_stage(int stage) {
    assert(unlinkat(stage, "metadata", 0) == 0);
}

struct injection { int info; };
static void replace_during_claim(void *opaque) {
    struct injection *i = opaque;
    assert(renameat(i->info, "item.trashinfo", i->info, "old.trashinfo") == 0);
    make(i->info, "item.trashinfo", record);
}

int main(void) {
    char path[] = "/tmp/rediwm-trash-claim-XXXXXX";
    assert(mkdtemp(path));
    int root = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(root >= 0);
    assert(mkdirat(root, "info", 0700) == 0);
    assert(mkdirat(root, "stage", 0700) == 0);
    int info = openat(root, "info", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    int stage = openat(root, "stage", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(info >= 0 && stage >= 0);
    int pin, claimed;

    /* The public pathname is removed by rename, never by unlink.
     * A new GIO publication under the old name survives disposal. */
    make(info, "item.trashinfo", record);
    assert(rediwm_trash_metadata_snapshot_pinned(info, stage, "item", &pin) == 0);
    assert(rediwm_trash_metadata_claim(info, stage, "item", pin, &claimed) == 0);
    assert(claimed);
    assert(faccessat(info, "item.trashinfo", F_OK, AT_SYMLINK_NOFOLLOW) == -1);
    assert(errno == ENOENT);
    make(info, "item.trashinfo", "new publisher");
    assert(rediwm_trash_metadata_dispose(stage, pin) == 0);
    assert(faccessat(info, "item.trashinfo", F_OK, 0) == 0);
    assert(close(pin) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    reset_stage(stage);

    /* A same-content replacement before the claim is not the pinned inode. */
    make(info, "item.trashinfo", record);
    assert(rediwm_trash_metadata_snapshot_pinned(info, stage, "item", &pin) == 0);
    assert(renameat(info, "item.trashinfo", info, "old.trashinfo") == 0);
    make(info, "item.trashinfo", record);
    claimed = 99;
    assert(rediwm_trash_metadata_claim(info, stage, "item", pin, &claimed) == ESTALE);
    assert(!claimed);
    assert(faccessat(info, "item.trashinfo", F_OK, 0) == 0);
    assert(faccessat(stage, "metadata-owned", F_OK, 0) == -1);
    assert(errno == ENOENT);
    assert(close(pin) == 0);
    assert(unlinkat(info, "old.trashinfo", 0) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    reset_stage(stage);

    /* Changes to the original inode must not be erased because its
     * pathname and inode number still match the initial snapshot. */
    make(info, "item.trashinfo", record);
    assert(rediwm_trash_metadata_snapshot_pinned(info, stage, "item", &pin) == 0);
    int writer = openat(info, "item.trashinfo", O_WRONLY | O_TRUNC | O_CLOEXEC);
    assert(writer >= 0);
    assert(write(writer, "changed", 7) == 7);
    assert(close(writer) == 0);
    claimed = 99;
    assert(rediwm_trash_metadata_claim(info, stage, "item", pin, &claimed) == ESTALE);
    assert(!claimed);
    assert(faccessat(info, "item.trashinfo", F_OK, 0) == 0);
    assert(close(pin) == 0);
    assert(unlinkat(info, "item.trashinfo", 0) == 0);
    reset_stage(stage);

    /* A publisher racing between preflight and rename is detected after
     * the rename. The foreign metadata is retained for explicit recovery. */
    make(info, "item.trashinfo", record);
    assert(rediwm_trash_metadata_snapshot_pinned(info, stage, "item", &pin) == 0);
    struct injection injection = { .info = info };
    claimed = 0;
    assert(rediwm_trash_metadata_claim_with_hook(info, stage, "item",
        pin, &claimed, replace_during_claim, &injection) == ESTALE);
    assert(claimed);
    assert(faccessat(stage, "metadata-owned", F_OK, 0) == 0);
    assert(faccessat(info, "old.trashinfo", F_OK, 0) == 0);
    assert(rediwm_trash_metadata_dispose(stage, pin) == ESTALE);
    assert(faccessat(stage, "metadata-owned", F_OK, 0) == 0);
    assert(close(pin) == 0);
    assert(unlinkat(stage, "metadata-owned", 0) == 0);
    assert(unlinkat(info, "old.trashinfo", 0) == 0);
    reset_stage(stage);

    assert(close(info) == 0);
    assert(close(stage) == 0);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "stage", AT_REMOVEDIR) == 0);
    assert(close(root) == 0);
    assert(rmdir(path) == 0);
    puts("PASS: pinned metadata claim and concurrent publisher replacement fencing");
    return 0;
}
