/* Use the cached kernel table without opening a mounted filesystem. */
#include <sys/param.h>
#include <sys/mount.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

uint64_t rediwm_mounted_root_freebsd(const char *path, const char *device,
                                    const char *preferred, const char *fstype)
{
    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    if (count <= 0 || count > 4096)
        return 0;
    size_t capacity = (size_t)count + 1;
    struct statfs *table = calloc(capacity, sizeof *table);
    if (!table)
        return 0;
    count = getfsstat(table, (long)(capacity * sizeof *table), MNT_NOWAIT);
    uint64_t id = 0;
    if (count > 0 && (size_t)count < capacity) {
        for (int i = 0; i < count; i++) {
            const struct statfs *mount = &table[i];
            if (strcmp(mount->f_mntonname, path) != 0)
                continue;
            int same_source = strcmp(mount->f_mntfromname, device) == 0 ||
                (preferred[0] && strcmp(mount->f_mntfromname, preferred) == 0);
            int same_type = strcmp(mount->f_fstypename, fstype) == 0 ||
                (strcmp(mount->f_fstypename, "msdosfs") == 0 && strcmp(fstype, "vfat") == 0);
            if (id || !same_source || !same_type) {
                id = 0;
                break;
            }
            _Static_assert(sizeof mount->f_fsid == sizeof id, "unexpected fsid ABI");
            memcpy(&id, &mount->f_fsid, sizeof id);
        }
    }
    free(table);
    return id;
}
