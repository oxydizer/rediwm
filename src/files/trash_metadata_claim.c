/* Claim metadata by atomic rename into private staging. Never unlink
 * by its public info/ pathname: independent GIO producers do not honor
 * RediWM's staging lock. The original fd remains pinned across deletion.
 *
 * Caller owns staging, holds its lock, and retains a durable metadata
 * snapshot. This path never recovers a foreign object automatically.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_metadata_matches(int info, int staging, const char *name);
int rediwm_fs_rename_noreplace(int, const char *, int, const char *);

/* rename updates ctime on Linux, even if the inode is unchanged.
 * Compare pinned inode identity and stable attributes; check contents
 * against the durable snapshot before the claim. */
static int equal(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino &&
           a->st_mode == b->st_mode && a->st_uid == b->st_uid &&
           a->st_nlink == b->st_nlink &&
           a->st_size == b->st_size &&
           a->st_mtim.tv_sec == b->st_mtim.tv_sec &&
           a->st_mtim.tv_nsec == b->st_mtim.tv_nsec;
}

static int name_for(const char *name, char target[NAME_MAX + 1]) {
    if (!name || !*name || !strcmp(name, ".") || !strcmp(name, "..") ||
        strchr(name, '/')) return EINVAL;
    size_t n = strlen(name);
    if (n > NAME_MAX - sizeof(".trashinfo") + 1) return ENAMETOOLONG;
    memcpy(target, name, n);
    memcpy(target + n, ".trashinfo", sizeof(".trashinfo"));
    return 0;
}

/* Claim result: claimed=1 means rename succeeded, including on a later
 * error. On an error with claimed=1, preserve the moved object in staging
 * for explicit review. Never clean it up by guessing. */
/* Test hook runs after preflight and before the public-name rename.
 * It must not be used by production callers. */
int rediwm_trash_metadata_claim_with_hook(int info, int staging,
    const char *name, int pinned, int *claimed,
    void (*before_rename)(void *), void *context) {
    if (!claimed) return EINVAL;
    *claimed = 0;
    char entry[NAME_MAX + 1];
    int err = name_for(name, entry);
    if (err) return err;
    struct stat original, named, after;
    if (fstat(pinned, &original) < 0) return errno;
    if (!S_ISREG(original.st_mode) || original.st_uid != geteuid() ||
        original.st_nlink != 1 || (original.st_mode & 0022))
        return ESTALE;
    if (fstatat(info, entry, &named, AT_SYMLINK_NOFOLLOW) < 0)
        return errno;
    if (!equal(&original, &named)) return ESTALE;
    err = rediwm_trash_metadata_matches(info, staging, name);
    if (err) return err;

    if (before_rename) before_rename(context);
    err = rediwm_fs_rename_noreplace(info, entry, staging, "metadata-owned");
    if (err) return err;
    *claimed = 1;
    if (fsync(info) < 0) return errno;
    if (fsync(staging) < 0) return errno;
    if (fstatat(staging, "metadata-owned", &after, AT_SYMLINK_NOFOLLOW) < 0)
        return errno;
    /* The moved object must be exactly the original pinned inode, not a
     * replacement with identical contents published during the race. */
    if (!equal(&original, &after)) return ESTALE;
    if (fstat(pinned, &after) < 0) return errno;
    if (!equal(&original, &after)) return ESTALE;
    return 0;
}

int rediwm_trash_metadata_claim(int info, int staging, const char *name,
    int pinned, int *claimed) {
    return rediwm_trash_metadata_claim_with_hook(info, staging, name,
                                                 pinned, claimed, NULL, NULL);
}

/* Only the already-claimed private object may be removed. */
int rediwm_trash_metadata_dispose(int staging, int pinned) {
    struct stat original, named;
    if (fstat(pinned, &original) < 0) return errno;
    if (fstatat(staging, "metadata-owned", &named, AT_SYMLINK_NOFOLLOW) < 0)
        return errno;
    if (!equal(&original, &named)) return ESTALE;
    if (unlinkat(staging, "metadata-owned", 0) < 0) return errno;
    if (fsync(staging) < 0) return errno;
    return 0;
}
