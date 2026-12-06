/* Experimental staging transaction. Not a production Empty Trash caller.
 * Caller must provide an exclusive, private staging directory on the same
 * mount, and serialize changes to the source and metadata directories.
 * On failure the staged entry is retained; never discard its metadata.
 */
#define _GNU_SOURCE
#include "../platform/safe_fs.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int same(const struct rediwm_fs_identity *a,
                const struct rediwm_fs_identity *b) {
    return a->mount_id == b->mount_id && a->inode == b->inode &&
           a->dev_major == b->dev_major && a->dev_minor == b->dev_minor &&
           a->uid == b->uid && (a->mode & S_IFMT) == (b->mode & S_IFMT);
}

/* staged is set once ownership transfers, even if later deletion fails.
 * Metadata is deliberately outside this primitive's responsibility. */
int rediwm_trash_stage_remove(int files, int staging, const char *name,
    const struct rediwm_fs_identity *expected, rediwm_fs_cancel cancel,
    void *context, int *staged, uint64_t *removed) {
    if (!staged || !removed) return EINVAL;
    *staged = 0;
    *removed = 0;
    if (!expected) return EINVAL;
    struct rediwm_fs_identity source, dest, actual;
    int err = rediwm_fs_identity_fd(files, &source);
    if (err) return err;
    err = rediwm_fs_identity_fd(staging, &dest);
    if (err) return err;
    if (!S_ISDIR(source.mode) || !S_ISDIR(dest.mode)) return ENOTDIR;
    if (same(&source, &dest)) return EINVAL;
    if (source.mount_id != dest.mount_id ||
        source.mount_id != expected->mount_id) return EXDEV;
    if (dest.uid != geteuid() || (dest.mode & 0777) != 0700) return EACCES;
    if (cancel && cancel(context)) return ECANCELED;
    err = rediwm_fs_identity_at(files, name, &actual);
    if (err) return err;
    if (!same(&actual, expected)) return ESTALE;
    err = rediwm_fs_rename_noreplace(files, name, staging, name);
    if (err) return err;
    *staged = 1;
    err = rediwm_fs_identity_at(staging, name, &actual);
    if (err) return err;
    if (!same(&actual, expected)) return ESTALE;
    /* Commit the move into private staging before destructive traversal.
     * A crash must not make an already-unlinked source reappear under an
     * old, uncommitted directory entry. */
    if (fsync(files) < 0) return errno;
    if (fsync(staging) < 0) return errno;
    return rediwm_fs_remove_tree_at(staging, name, expected, 64,
                                   cancel, context, removed);
}

/* Recover a retained entry only when its identity still matches.
 * A collision leaves the staged entry intact for explicit recovery.
 * Caller must retain metadata and serialize both directories. */
int rediwm_trash_stage_recover(int files, int staging, const char *name,
    const struct rediwm_fs_identity *expected) {
    if (!expected) return EINVAL;
    struct rediwm_fs_identity actual;
    int err = rediwm_fs_identity_at(staging, name, &actual);
    if (err) return err;
    if (!same(&actual, expected)) return ESTALE;
    return rediwm_fs_rename_noreplace(staging, name, files, name);
}

/* Attempt recovery on failure, including partial deletion. The original
 * deletion error remains authoritative. A nonzero recovery_error means
 * the caller must retain staging and metadata for explicit recovery.
 * Requires the same exclusive-access contract as stage_remove. */
int rediwm_trash_remove_recover(int files, int staging, const char *name,
    const struct rediwm_fs_identity *expected, rediwm_fs_cancel cancel,
    void *context, int *recovery_error, uint64_t *removed) {
    if (!recovery_error || !removed) return EINVAL;
    *recovery_error = 0;
    int staged = 0;
    int err = rediwm_trash_stage_remove(files, staging, name, expected,
                                       cancel, context, &staged, removed);
    if (err && staged)
        *recovery_error = rediwm_trash_stage_recover(files, staging, name, expected);
    return err;
}

/* Obtain staging under Trash root, snapshot and pin the original
 * metadata, then delete the payload. Claim the pinned metadata by atomic
 * rename into private staging before disposal, never by unlinking its
 * public name. A failed claim retains recovery evidence. This assumes
 * the private staging namespace excludes untrusted concurrent writers.
 * Closing the staging descriptor releases the process's lock. */
int rediwm_trash_staging_acquire(int root, int *out);
int rediwm_trash_staging_require_empty(int staging);
int rediwm_trash_intent_write(int staging, const char *name);
int rediwm_trash_intent_clear(int staging, const char *name);
int rediwm_trash_metadata_snapshot_pinned(int info, int staging,
    const char *name, int *out_pin);
int rediwm_trash_metadata_claim(int info, int staging, const char *name,
    int pinned, int *claimed);
int rediwm_trash_metadata_dispose(int staging, int pinned);
int rediwm_trash_root_validate(int root, int files, int info);

int rediwm_trash_remove_admitted(int root, int files, int info, const char *name,
    const struct rediwm_fs_identity *expected, rediwm_fs_cancel cancel,
    void *context, int *recovery_error, uint64_t *removed) {
    if (!recovery_error || !removed) return EINVAL;
    *recovery_error = 0;
    *removed = 0;
    if (!expected) return EINVAL;
    int err = rediwm_trash_root_validate(root, files, info);
    if (err) return err;
    int staging;
    err = rediwm_trash_staging_acquire(root, &staging);
    if (err) return err;
    err = rediwm_trash_staging_require_empty(staging);
    if (!err) err = rediwm_trash_intent_write(staging, name);
    int metadata_pin = -1;
    if (!err)
        err = rediwm_trash_metadata_snapshot_pinned(info, staging, name,
                                                     &metadata_pin);
    if (!err) {
        /* Separate transaction controls from user-controlled filenames.
         * Retain the directory and intent on any ambiguous outcome. */
        if (mkdirat(staging, "payload", 0700) < 0) err = errno;
        int payload = -1;
        if (!err) err = rediwm_fs_open_child(staging, "payload", &payload);
        if (!err) {
            struct rediwm_fs_identity id;
            err = rediwm_fs_identity_fd(payload, &id);
            if (!err && (id.uid != geteuid() || (id.mode & 07777) != 0700))
                err = EACCES;
        }
        if (!err && fsync(staging) < 0) err = errno;
        if (!err) {
            err = rediwm_trash_remove_recover(files, payload, name, expected,
                                              cancel, context, recovery_error, removed);
            if (!err && fsync(payload) < 0) err = errno;
            if (!err && fsync(files) < 0) err = errno;
        }
        if (payload >= 0 && close(payload) < 0 && !err) err = errno;
        if (!err && unlinkat(staging, "payload", AT_REMOVEDIR) < 0) err = errno;
        if (!err && fsync(staging) < 0) err = errno;
        /* Claim exactly the original pinned metadata inode by moving it
         * away from the public name. A GIO replacement cannot be unlinked
         * through that name. If the move raced with another publisher,
         * leave any displaced file for explicit recovery. */
        int claimed = 0;
        if (!err)
            err = rediwm_trash_metadata_claim(info, staging, name,
                                               metadata_pin, &claimed);
        if (!err && !claimed) err = EIO;
        if (!err) err = rediwm_trash_metadata_dispose(staging, metadata_pin);
        if (!err && unlinkat(staging, "metadata", 0) < 0) err = errno;
        if (!err && fsync(staging) < 0) err = errno;
        if (!err) err = rediwm_trash_intent_clear(staging, name);
    }
    if (metadata_pin >= 0 && close(metadata_pin) < 0 && !err) err = errno;
    if (close(staging) < 0 && !err) err = errno;
    return err;
}
