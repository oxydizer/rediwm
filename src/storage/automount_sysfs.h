/* Read-only Linux disk sequence correlation. No raw device access. */
#ifndef REDIWM_AUTOMOUNT_SYSFS_H
#define REDIWM_AUTOMOUNT_SYSFS_H
#include <stdint.h>
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/types.h>
#include <sys/sysmacros.h>
#include <sys/stat.h>
#include <string.h>

static inline uint64_t automount_read_number(int dir, const char *name)
{
    char buf[32];
    int fd = openat(dir,name,O_RDONLY|O_CLOEXEC|O_NOFOLLOW);
    if (fd < 0) return 0;
    ssize_t n = read(fd,buf,sizeof buf);
    close(fd);
    if (n < 2 || n >= (ssize_t)sizeof buf || buf[n-1] != '\n') return 0;
    uint64_t v = 0;
    for (ssize_t i=0;i<n-1;i++) {
        unsigned d = (unsigned)(buf[i]-'0');
        if (d > 9 || v > (UINT64_MAX-d)/10) return 0;
        v = v*10+d;
    }
    return v;
}

static inline uint64_t automount_disk_sequence(dev_t device)
{
    char path[96];
    snprintf(path,sizeof path,"/sys/dev/block/%u:%u",major(device),minor(device));
    int dir = open(path,O_RDONLY|O_DIRECTORY|O_CLOEXEC);
    if (dir < 0) return 0;
    int parent = -1;
    struct stat part;
    uint64_t seq = 0;
    if (fstatat(dir,"partition",&part,AT_SYMLINK_NOFOLLOW)==0) {
        if (S_ISREG(part.st_mode))
            parent = openat(dir,"..",O_RDONLY|O_DIRECTORY|O_CLOEXEC);
        if (parent >= 0) seq = automount_read_number(parent,"diskseq");
    } else {
        seq = automount_read_number(dir,"diskseq");
    }
    /* Reject a changed sysfs mapping during correlation. */
    struct stat before, after;
    if (fstat(dir,&before)<0 || stat(path,&after)<0 ||
        before.st_dev!=after.st_dev || before.st_ino!=after.st_ino) seq=0;
    if (parent >= 0) close(parent);
    close(dir);
    return seq;
}
#endif
