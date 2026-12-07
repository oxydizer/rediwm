/* Read-only FreeBSD filesystem observations; no production safety claims. */
#ifndef __FreeBSD__
#error "This probe requires FreeBSD"
#endif
#include <sys/types.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/event.h>
#include <sys/utsname.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define MAX_FIXTURES 8
#define MAX_COMPONENTS 64
static void failure(unsigned i, const char *step, int err)
{
    printf("fixture=%u step=%s status=error errno=%d\n", i, step, err);
}
static const char *kind(mode_t mode)
{
    if (S_ISDIR(mode)) return "directory";
    if (S_ISREG(mode)) return "regular";
    if (S_ISLNK(mode)) return "symlink";
    return "special";
}
static int same(const struct stat *a, const struct stat *b)
{
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino &&
        (a->st_mode & S_IFMT) == (b->st_mode & S_IFMT);
}
/* Only emit a restricted alphabet from kernel strings. */
static void token(const char *s, size_t n)
{
    for (size_t j = 0; j < n && s[j]; ++j) {
        unsigned char ch = (unsigned char)s[j];
        putchar((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' ||
            ch == '.' ? ch : '_');
    }
}
static void evidence(unsigned i, const char *step, const struct stat *s)
{
    printf("fixture=%u step=%s status=ok kind=%s inode_nonzero=%d "
        "generation_nonzero=%d birthtime_nonzero=%d birth_nsec=%ld ctime_nsec=%ld\n",
        i, step, kind(s->st_mode), s->st_ino != 0, s->st_gen != 0,
        s->st_birthtim.tv_sec != 0 || s->st_birthtim.tv_nsec != 0,
        s->st_birthtim.tv_nsec, s->st_ctim.tv_nsec);
}
/* Walk absolute paths one component at a time; never follow symlinks.
 * No directory enumeration. O_DIRECTORY prevents opening special leaves.
 * O_PATH, when available, permits metadata-only acquisition of other leaves. */
static void probe(unsigned i, const char *path)
{
    char buf[MAXPATHLEN];
    size_t len = strnlen(path, sizeof(buf));
    if (len < 2 || len >= sizeof(buf) || path[0] != '/' ||
        path[len - 1] == '/') {
        failure(i, "input", EINVAL);
        return;
    }
    memcpy(buf, path, len + 1);
    unsigned count = 0;
    for (char *p = buf + 1; p;) {
        char *end = strchr(p, '/');
        size_t n = end ? (size_t)(end - p) : strlen(p);
        if (!n || n > NAME_MAX || (n == 1 && p[0] == '.') ||
            (n == 2 && p[0] == '.' && p[1] == '.') ||
            ++count > MAX_COMPONENTS) {
            failure(i, "input", EINVAL);
            return;
        }
        p = end ? end + 1 : NULL;
    }
    int parent = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (parent < 0) { failure(i, "root", errno); return; }
    char *leaf = buf + 1;
    char *slash;
    while ((slash = strchr(leaf, '/')) != NULL) {
        *slash = 0;
        int next = openat(parent, leaf,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (next < 0) { failure(i, "ancestor", errno); close(parent); return; }
        close(parent);
        parent = next;
        leaf = slash + 1;
    }
    struct stat before, acquired, after;
    if (fstatat(parent, leaf, &before, AT_SYMLINK_NOFOLLOW) < 0) {
        failure(i, "path_before", errno); close(parent); return;
    }
    evidence(i, "path_before", &before);
    int flags = O_CLOEXEC | O_NOFOLLOW;
#ifdef O_PATH
    flags |= O_PATH;
#else
    if (!S_ISDIR(before.st_mode)) {
        printf("fixture=%u step=acquire status=not_attempted reason=no_metadata_only_flag\n", i);
        close(parent); return;
    }
    flags |= O_RDONLY | O_DIRECTORY;
#endif
    int fd = openat(parent, leaf, flags);
    if (fd < 0) { failure(i, "acquire", errno); close(parent); return; }
    if (fstat(fd, &acquired) < 0) {
        failure(i, "descriptor_stat", errno); goto done;
    }
    evidence(i, "descriptor_stat", &acquired);
    printf("fixture=%u step=compare_before same_object_fields=%d\n", i, same(&before, &acquired));
    if (fstatat(parent, leaf, &after, AT_SYMLINK_NOFOLLOW) < 0)
        failure(i, "path_after", errno);
    else
        printf("fixture=%u step=compare_after same_object_fields=%d\n", i, same(&after, &acquired));
    struct statfs fs, pfs;
    if (fstatfs(fd, &fs) < 0) failure(i, "descriptor_statfs", errno);
    else {
        printf("fixture=%u step=descriptor_statfs status=ok type=", i);
        token(fs.f_fstypename, sizeof(fs.f_fstypename));
        putchar('\n');
        if (fstatfs(parent, &pfs) < 0) failure(i, "parent_statfs", errno);
        else printf("fixture=%u step=mount_compare fsid_equal=%d\n", i,
            memcmp(&fs.f_fsid, &pfs.f_fsid, sizeof(fs.f_fsid)) == 0);
    }
    /* Registration only: no waiting, no induced changes, no data access. */
    if (S_ISDIR(acquired.st_mode) || S_ISREG(acquired.st_mode)) {
        int kq = kqueue();
        if (kq < 0) failure(i, "kqueue", errno);
        else {
            struct kevent change;
            EV_SET(&change, (uintptr_t)fd, EVFILT_VNODE, EV_ADD | EV_ENABLE,
                NOTE_DELETE | NOTE_WRITE | NOTE_RENAME | NOTE_ATTRIB, 0, NULL);
            if (kevent(kq, &change, 1, NULL, 0, NULL) < 0)
                failure(i, "vnode_register", errno);
            else printf("fixture=%u step=vnode_register status=ok\n", i);
            close(kq);
        }
    }
done:
    close(fd);
    close(parent);
}
int main(int argc, char **argv)
{
    if (argc < 2 || argc > MAX_FIXTURES + 1) {
        fputs("usage: freebsd_fs_probe ABSOLUTE_FIXTURE [ABSOLUTE_FIXTURE ...]\n", stderr);
        return 2;
    }
    struct utsname u;
    printf("schema=rediwm_freebsd_fs_probe_v1 compile_osreldate=%d pointer_bits=%zu\n",
        __FreeBSD_version, sizeof(void *) * 8);
    if (uname(&u) == 0) {
        fputs("os_release=", stdout); token(u.release, sizeof(u.release));
        fputs(" machine=", stdout); token(u.machine, sizeof(u.machine)); putchar('\n');
    } else failure(0, "uname", errno);
#ifdef O_PATH
    puts("compile_O_PATH=1");
#else
    puts("compile_O_PATH=0");
#endif
#ifdef O_RESOLVE_BENEATH
    puts("compile_O_RESOLVE_BENEATH=1");
#else
    puts("compile_O_RESOLVE_BENEATH=0");
#endif
#ifdef O_BENEATH
    puts("compile_O_BENEATH=1");
#else
    puts("compile_O_BENEATH=0");
#endif
    puts("compile_O_NOFOLLOW=1 compile_AT_SYMLINK_NOFOLLOW=1 compile_EVFILT_VNODE=1");
    for (int j = 1; j < argc; ++j) probe((unsigned)j, argv[j]);
    puts("end=1");
    return ferror(stdout) ? 1 : 0;
}
