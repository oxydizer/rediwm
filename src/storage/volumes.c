/* Kernel attachment and disk identity evidence for the UDisks worker. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "volumes.h"
#ifdef __linux__
#include "automount_sysfs.h"
#include "automount_uevent.h"
#endif

uint64_t vol_disk_sequence(uint64_t number)
{
#ifdef __linux__
    dev_t dev = (dev_t)number;
    return number && (uint64_t)dev == number ? automount_disk_sequence(dev) : 0;
#else
    (void)number;
    return 0;
#endif
}

/* Bind before sampling the baseline, so events during setup are queued. */
int vol_attachment_open(uint64_t *baseline)
{
    *baseline = 0;
#ifdef __linux__
    int fd = automount_uevent_open();
    if (fd < 0) return -1;
    int dir = open("/sys/kernel", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir >= 0) {
        *baseline = automount_read_number(dir, "uevent_seqnum");
        close(dir);
    }
    if (!*baseline) { close(fd); return -1; }
    return fd;
#else
    return -1;
#endif
}

int vol_attachment_next(int fd, uint64_t *sequence, uint64_t *disk, int *added)
{
#ifdef __linux__
    automount_event event = {0};
    int status = automount_uevent_next(fd, &event);
    if (status == 1) {
        *sequence = event.sequence;
        *disk = event.disk_sequence;
        *added = event.added;
    }
    return status;
#else
    (void)fd;
    (void)sequence;
    (void)disk;
    (void)added;
    return -1;
#endif
}
