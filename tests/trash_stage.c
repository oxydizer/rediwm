#define _GNU_SOURCE
#include "../src/platform/safe_fs.h"
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>
#include <string.h>

int rediwm_trash_stage_remove(int, int, const char *,
    const struct rediwm_fs_identity *, rediwm_fs_cancel, void *, int *, uint64_t *);

int rediwm_trash_stage_recover(int, int, const char *,
    const struct rediwm_fs_identity *);

int rediwm_trash_remove_recover(int, int, const char *,
    const struct rediwm_fs_identity *, rediwm_fs_cancel, void *, int *, uint64_t *);

int rediwm_trash_staging_acquire(int, int *);
int rediwm_trash_intent_read(int, char [256]);

int rediwm_trash_remove_admitted(int, int, int, const char *,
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

static void make_info(int info, const char *name) {
    int fd = openat(info, name, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    const char *data = "[Trash Info]\\nPath=/tmp/example\\n";
    assert(write(fd, data, strlen(data)) == (ssize_t)strlen(data));
    assert(close(fd) == 0);
}

/* Replace the .trashinfo during the descriptor-relative payload walk.
 * The new publication has identical bytes but a different inode. */
struct metadata_race { int info; unsigned polls; };
static int replace_metadata_during_delete(void *opaque) {
    struct metadata_race *ctx = opaque;
    if (++ctx->polls == 2) {
        assert(renameat(ctx->info, "racing.trashinfo",
                        ctx->info, "racing-old.trashinfo") == 0);
        make_info(ctx->info, "racing.trashinfo");
    }
    return 0;
}

struct partial_context { int directory; };
static int cancel_after_unlink(void *opaque) {
    struct partial_context *ctx = opaque;
    return faccessat(ctx->directory, "first", F_OK, 0) != 0 ||
           faccessat(ctx->directory, "second", F_OK, 0) != 0;
}

static void partial_test(int files, int staging, int info) {
    assert(mkdirat(files, "partial", 0700) == 0);
    int directory;
    assert(rediwm_fs_open_child(files, "partial", &directory) == 0);
    make_file(directory, "first");
    make_file(directory, "second");
    make_file(info, "partial.trashinfo");
    struct rediwm_fs_identity id, check;
    assert(rediwm_fs_identity_fd(directory, &id) == 0);
    struct partial_context ctx = { .directory = directory };
    int recovery_error;
    uint64_t removed;
    assert(rediwm_trash_remove_recover(files, staging, "partial", &id,
        cancel_after_unlink, &ctx, &recovery_error, &removed) == ECANCELED);
    assert(recovery_error == 0 && removed == 1);
    assert(rediwm_fs_identity_at(files, "partial", &check) == 0);
    assert(check.inode == id.inode);
    assert(rediwm_fs_identity_at(staging, "partial", &check) == ENOENT);
    assert(rediwm_fs_identity_at(info, "partial.trashinfo", &check) == 0);
    int first = faccessat(directory, "first", F_OK, 0) == 0;
    int second = faccessat(directory, "second", F_OK, 0) == 0;
    assert(first + second == 1);
    assert(unlinkat(directory, first ? "first" : "second", 0) == 0);
    close(directory);
    assert(unlinkat(files, "partial", AT_REMOVEDIR) == 0);
    assert(unlinkat(info, "partial.trashinfo", 0) == 0);
    puts("PASS: partial deletion recovery preserves surviving data and metadata");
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
    partial_test(files, staging, info);
    /* The combined entrypoint must reject pre-existing staging data
     * before it can rename a source entry. */
    make_file(files, "admitted");
    make_info(info, "admitted.trashinfo");
    struct rediwm_fs_identity admitted_id;
    assert(rediwm_fs_identity_at(files, "admitted", &admitted_id) == 0);
    int admitted_stage;
    assert(rediwm_trash_staging_acquire(root, &admitted_stage) == 0);
    make_file(admitted_stage, "leftover");
    close(admitted_stage);
    assert(rediwm_trash_remove_admitted(root, files, info, "admitted", &admitted_id,
        NULL, NULL, &recovery_error, &removed) == ENOTEMPTY);
    assert(removed == 0 && recovery_error == 0);
    assert(rediwm_fs_identity_at(files, "admitted", &check) == 0);
    assert(check.inode == admitted_id.inode);
    assert(rediwm_trash_staging_acquire(root, &admitted_stage) == 0);
    assert(unlinkat(admitted_stage, "leftover", 0) == 0);
    close(admitted_stage);
    assert(rediwm_trash_remove_admitted(root, files, info, "admitted", &admitted_id,
        NULL, NULL, &recovery_error, &removed) == 0);
    assert(removed == 1 && recovery_error == 0);
    assert(rediwm_fs_identity_at(files, "admitted", &check) == ENOENT);
    assert(rediwm_trash_staging_acquire(root, &admitted_stage) == 0);
    char intent_name[256];
    assert(rediwm_trash_intent_read(admitted_stage, intent_name) == ENOENT);
    assert(faccessat(admitted_stage, "metadata", F_OK, 0) == -1);
    assert(errno == ENOENT);
    assert(rediwm_fs_identity_at(info, "admitted.trashinfo", &check) == ENOENT);
    close(admitted_stage);
    /* A fully claimed transaction releases the lock and removes only
     * the pinned metadata, so a second transaction may proceed. */
    make_file(files, "second");
    make_info(info, "second.trashinfo");
    assert(rediwm_fs_identity_at(files, "second", &admitted_id) == 0);
    assert(rediwm_trash_remove_admitted(root, files, info, "second", &admitted_id,
        NULL, NULL, &recovery_error, &removed) == 0);
    assert(removed == 1 && recovery_error == 0);
    assert(rediwm_fs_identity_at(info, "second.trashinfo", &check) == ENOENT);
    /* An independent GIO-like publisher can reuse the metadata name
     * during deletion. The original pinned inode must not be confused
     * with an identical-content replacement. */
    make_file(files, "racing");
    make_info(info, "racing.trashinfo");
    assert(rediwm_fs_identity_at(files, "racing", &admitted_id) == 0);
    struct metadata_race race = { .info = info };
    assert(rediwm_trash_remove_admitted(root, files, info, "racing", &admitted_id,
        replace_metadata_during_delete, &race, &recovery_error, &removed) == ESTALE);
    assert(removed == 1 && recovery_error == 0 && race.polls >= 2);
    assert(rediwm_fs_identity_at(files, "racing", &check) == ENOENT);
    assert(rediwm_fs_identity_at(info, "racing.trashinfo", &check) == 0);
    assert(rediwm_fs_identity_at(info, "racing-old.trashinfo", &check) == 0);
    assert(rediwm_trash_staging_acquire(root, &admitted_stage) == 0);
    assert(rediwm_trash_intent_read(admitted_stage, intent_name) == 0);
    assert(!strcmp(intent_name, "racing"));
    assert(faccessat(admitted_stage, "metadata", F_OK, 0) == 0);
    assert(unlinkat(admitted_stage, "metadata", 0) == 0);
    assert(unlinkat(admitted_stage, "intent", 0) == 0);
    close(admitted_stage);
    assert(unlinkat(info, "racing.trashinfo", 0) == 0);
    assert(unlinkat(info, "racing-old.trashinfo", 0) == 0);
    /* Cancellation after durable intent keeps that record, even when
     * payload recovery returned the original object to files/. */
    make_file(files, "cancelled");
    make_info(info, "cancelled.trashinfo");
    assert(rediwm_fs_identity_at(files, "cancelled", &admitted_id) == 0);
    calls = 0;
    assert(rediwm_trash_remove_admitted(root, files, info, "cancelled", &admitted_id,
        cancel_after_stage, &calls, &recovery_error, &removed) == ECANCELED);
    assert(recovery_error == 0 && removed == 0);
    assert(rediwm_fs_identity_at(files, "cancelled", &check) == 0);
    assert(check.inode == admitted_id.inode);
    assert(rediwm_trash_staging_acquire(root, &admitted_stage) == 0);
    assert(rediwm_trash_intent_read(admitted_stage, intent_name) == 0);
    assert(!strcmp(intent_name, "cancelled"));
    close(admitted_stage);
    make_file(files, "blocked");
    make_info(info, "blocked.trashinfo");
    assert(rediwm_fs_identity_at(files, "blocked", &admitted_id) == 0);
    assert(rediwm_trash_remove_admitted(root, files, info, "blocked", &admitted_id,
        NULL, NULL, &recovery_error, &removed) == ENOTEMPTY);
    assert(removed == 0);
    assert(rediwm_fs_identity_at(files, "blocked", &check) == 0);
    assert(rediwm_trash_staging_acquire(root, &admitted_stage) == 0);
    assert(unlinkat(admitted_stage, "payload", AT_REMOVEDIR) == 0);
    assert(unlinkat(admitted_stage, "metadata", 0) == 0);
    assert(unlinkat(admitted_stage, "intent", 0) == 0);
    close(admitted_stage);
    assert(unlinkat(files, "cancelled", 0) == 0);
    assert(unlinkat(files, "blocked", 0) == 0);
    assert(rediwm_fs_identity_at(files, "second", &check) == ENOENT);
    assert(unlinkat(info, "cancelled.trashinfo", 0) == 0);
    assert(unlinkat(info, "blocked.trashinfo", 0) == 0);
    /* A user's own filename may be identical to a control filename. */
    make_file(files, "intent");
    make_info(info, "intent.trashinfo");
    assert(rediwm_fs_identity_at(files, "intent", &admitted_id) == 0);
    assert(rediwm_trash_remove_admitted(root, files, info, "intent", &admitted_id,
        NULL, NULL, &recovery_error, &removed) == 0);
    assert(removed == 1);
    assert(rediwm_fs_identity_at(info, "intent.trashinfo", &check) == ENOENT);
    make_file(files, "payload");
    make_info(info, "payload.trashinfo");
    assert(rediwm_fs_identity_at(files, "payload", &admitted_id) == 0);
    assert(rediwm_trash_remove_admitted(root, files, info, "payload", &admitted_id,
        NULL, NULL, &recovery_error, &removed) == 0);
    assert(removed == 1);
    assert(rediwm_fs_identity_at(info, "payload.trashinfo", &check) == ENOENT);
    close(info);
    close(staging);
    close(files);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "staging", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, ".rediwm-empty-staging", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "files", AT_REMOVEDIR) == 0);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: staging collision, cancellation, recovery and deletion");
    return 0;
}
