/* Linux kernel uevent source. Nonblocking; caller owns fd and event ordering. */
#ifndef REDIWM_AUTOMOUNT_UEVENT_H
#define REDIWM_AUTOMOUNT_UEVENT_H
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <errno.h>
#include <sys/socket.h>
#include <linux/netlink.h>
#include <unistd.h>

typedef struct {
    uint64_t sequence, disk_sequence;
    int added;
} automount_event;

static inline int automount_number(const char *s, uint64_t *out)
{
    uint64_t n = 0;
    if (!*s) return 0;
    for (; *s; ++s) {
        if (*s < '0' || *s > '9' || n > (UINT64_MAX - (unsigned)(*s-'0'))/10) return 0;
        n = n*10 + (unsigned)(*s-'0');
    }
    *out = n;
    return n != 0;
}

/* 1 disk event, 0 irrelevant, -1 malformed evidence. */
static inline int automount_parse(const char *buf, size_t len, automount_event *out)
{
    const char *action = NULL, *subsystem = NULL, *type = NULL, *seq = NULL, *disk = NULL;
    size_t pos = 0;
    while (pos < len) {
        const char *s = buf + pos;
        const char *end = memchr(s, 0, len-pos);
        if (!end) return -1;
        pos += (size_t)(end-s)+1;
#define FIELD(prefix, target) if (!strncmp(s, prefix, sizeof(prefix)-1)) { if (target) return -1; target = s+sizeof(prefix)-1; }
        FIELD("ACTION=", action)
        else FIELD("SUBSYSTEM=", subsystem)
        else FIELD("DEVTYPE=", type)
        else FIELD("SEQNUM=", seq)
        else FIELD("DISKSEQ=", disk)
#undef FIELD
    }
    if (!subsystem || strcmp(subsystem,"block") || !type || strcmp(type,"disk")) return 0;
    if (!action || (strcmp(action,"add") && strcmp(action,"remove"))) return 0;
    if (!seq || !disk || !automount_number(seq,&out->sequence) || !automount_number(disk,&out->disk_sequence)) return -1;
    out->added = !strcmp(action,"add");
    return 1;
}

static inline int automount_uevent_open(void)
{
    int fd = socket(AF_NETLINK, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, NETLINK_KOBJECT_UEVENT);
    if (fd < 0) return -1;
    struct sockaddr_nl addr = { .nl_family = AF_NETLINK, .nl_groups = 1 };
    if (bind(fd,(struct sockaddr *)&addr,sizeof addr) < 0) {
        int saved = errno; close(fd); errno = saved; return -1;
    }
    return fd;
}

/* 1 event, 0 ignored packet, -1 loss/error (invalidate), -2 drained. */
static inline int automount_uevent_next(int fd, automount_event *out)
{
    char buf[8192];
    struct sockaddr_nl sender = {0};
    struct iovec iov = { .iov_base = buf, .iov_len = sizeof buf };
    struct msghdr msg = { .msg_name = &sender, .msg_namelen = sizeof sender, .msg_iov = &iov, .msg_iovlen = 1 };
    ssize_t n;
    do { n = recvmsg(fd,&msg,MSG_DONTWAIT); } while (n < 0 && errno == EINTR);
    if (n < 0) return errno == EAGAIN || errno == EWOULDBLOCK ? -2 : -1;
    if (msg.msg_namelen != sizeof sender || sender.nl_family != AF_NETLINK || sender.nl_pid != 0 || sender.nl_groups != 1) return 0;
    if (msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC)) return -1;
    return automount_parse(buf,(size_t)n,out);
}
#endif
