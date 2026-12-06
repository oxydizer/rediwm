/* Read-only inspection of a retained Trash transaction.
 * Never treats a record as authority to replay, recover, or destroy.
 * Caller holds the staging lock and authenticates root/files/info.
 */
#define _GNU_SOURCE
#include "../platform/safe_fs.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_intent_read(int, char [256]);
int rediwm_trash_metadata_matches(int, int, const char *);

struct rediwm_trash_recovery_status {
    char name[256];
    int has_payload;
    int has_source;
    int has_snapshot;
    int metadata_match; /* 1: bytes match; 0: different/missing */
    int has_claimed_metadata; /* may be a foreign raced replacement */
};

/* A retained transaction requires explicit operator action.
 * The result is observational, not an authorization decision. */
int rediwm_trash_recovery_inspect(int staging, int files, int info,
    struct rediwm_trash_recovery_status *out) {
    if (!out) return EINVAL;
    struct rediwm_trash_recovery_status result = {0};
    int err = rediwm_trash_intent_read(staging, result.name);
    if (err) return err;
    int payload;
    err = rediwm_fs_open_child(staging, "payload", &payload);
    if (err && err != ENOENT) return err;
    if (!err) {
        struct rediwm_fs_identity id;
        int check = rediwm_fs_identity_at(payload, result.name, &id);
        if (check && check != ENOENT) { close(payload); return check; }
        result.has_payload = !check;
        close(payload);
    }
    struct rediwm_fs_identity id;
    err = rediwm_fs_identity_at(files, result.name, &id);
    if (err && err != ENOENT) return err;
    result.has_source = !err;
    int fd = openat(staging, "metadata", O_RDONLY | O_NOFOLLOW |
                    O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) < 0) { err = errno; close(fd); return err; }
        if (!S_ISREG(st.st_mode) || st.st_uid != geteuid() ||
            st.st_nlink != 1 || (st.st_mode & 07777) != 0600) {
            close(fd); return EINVAL;
        }
        result.has_snapshot = 1;
        close(fd);
        err = rediwm_trash_metadata_matches(info, staging, result.name);
        if (!err) result.metadata_match = 1;
        else if (err == ESTALE || err == ENOENT || err == ELOOP)
            result.metadata_match = 0;
        else return err;
    } else if (errno != ENOENT) return errno;
    fd = openat(staging, "metadata-owned", O_RDONLY | O_NOFOLLOW |
                O_NONBLOCK | O_CLOEXEC);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) < 0) { err = errno; close(fd); return err; }
        if (!S_ISREG(st.st_mode)) { close(fd); return EINVAL; }
        result.has_claimed_metadata = 1;
        close(fd);
    } else if (errno != ENOENT) return errno;
    *out = result;
    return 0;
}
