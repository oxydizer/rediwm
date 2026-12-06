/* Explicit metadata recovery after user confirmation and worker revalidation.
 * Caller holds staging lock, authenticates Trash descriptors, and establishes
 * payload association. Never overwrite a live publication. No crash replay.
 * Intent and snapshot remain untouched. */
#define _GNU_SOURCE
#include "../platform/safe_fs.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_intent_read(int, char [256]);

int rediwm_trash_metadata_restore(int staging, int destination,
    const char *name, int pin, int *moved) {
    if (!moved) return EINVAL;
    *moved = 0;
    if (!name || !*name || !strcmp(name, ".") || !strcmp(name, "..") ||
        strchr(name, '/')) return EINVAL;
    char intent[256];
    int err = rediwm_trash_intent_read(staging, intent);
    if (err) return err;
    if (strcmp(intent, name)) return ESTALE;
    size_t len = strlen(name);
    if (len > NAME_MAX - sizeof(".trashinfo") + 1) return ENAMETOOLONG;
    char entry[NAME_MAX + 1];
    memcpy(entry, name, len);
    memcpy(entry + len, ".trashinfo", sizeof(".trashinfo"));
    struct stat a, b, dir;
    if (fstat(pin, &a) < 0) return errno;
    if (!S_ISREG(a.st_mode) || a.st_uid != geteuid() ||
        a.st_nlink != 1 || (a.st_mode & 0022)) return ESTALE;
    if (fstat(destination, &dir) < 0) return errno;
    if (!S_ISDIR(dir.st_mode)) return ENOTDIR;
    if (fstatat(staging, "metadata-owned", &b, AT_SYMLINK_NOFOLLOW) < 0)
        return errno;
    if (a.st_dev != b.st_dev || a.st_ino != b.st_ino ||
        a.st_mode != b.st_mode || a.st_uid != b.st_uid ||
        a.st_nlink != b.st_nlink) return ESTALE;
    err = rediwm_fs_rename_noreplace(staging, "metadata-owned", destination, entry);
    if (err) return err;
    *moved = 1;
    if (fsync(destination) < 0) return errno;
    if (fsync(staging) < 0) return errno;
    return 0;
}
