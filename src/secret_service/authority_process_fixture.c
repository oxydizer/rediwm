/* Linked only to the noninstalled observer fixture. */
#define _GNU_SOURCE
#include <poll.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

#ifdef __linux__
/* SO_PEERCRED on this pre-spawn socketpair describes the creator. Only
 * SCM_CREDENTIALS identifies the writer of this particular record. */
static int enable(int fd) {
    int one = 1;
    return setsockopt(fd, SOL_SOCKET, SO_PASSCRED, &one, sizeof one);
}

static int read_from(int fd, pid_t child, unsigned char out[64]) {
    union {
        struct cmsghdr align;
        unsigned char bytes[CMSG_SPACE(sizeof(struct ucred))];
    } control;
    struct iovec io = {out, 64};
    struct msghdr msg = {.msg_iov = &io, .msg_iovlen = 1,
                          .msg_control = control.bytes, .msg_controllen = sizeof control.bytes};
    ssize_t n = recvmsg(fd, &msg, MSG_DONTWAIT | MSG_CMSG_CLOEXEC);
    if (n < 0) return -1;
    int valid = 0;
    for (struct cmsghdr *h = CMSG_FIRSTHDR(&msg); h; h = CMSG_NXTHDR(&msg, h)) {
        if (h->cmsg_level == SOL_SOCKET && h->cmsg_type == SCM_RIGHTS) {
            size_t count = (h->cmsg_len - CMSG_LEN(0)) / sizeof(int);
            for (size_t i = 0; i < count; ++i) close(((int *)CMSG_DATA(h))[i]);
        }
        if (h->cmsg_level != SOL_SOCKET || h->cmsg_type != SCM_CREDENTIALS ||
            h->cmsg_len != CMSG_LEN(sizeof(struct ucred)) || valid != 0) {
            valid = -1;
            continue;
        }
        struct ucred cred;
        memcpy(&cred, CMSG_DATA(h), sizeof cred);
        valid = cred.pid == child && cred.uid == getuid() && cred.gid == getgid() ? 1 : -1;
    }
    if (n != 64 || (msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC))) return -1;
    return valid == 1 ? 0 : -2;
}

int rediwm_fixture_exchange(int fd, pid_t child, const unsigned char request[48], unsigned char out[64]) {
    if (getuid() == 0 || child <= 0 || child == getpid() || enable(fd)) return -1;
    if (send(fd, request, 48, MSG_NOSIGNAL) != 48) return -1;
    struct pollfd p = {.fd = fd, .events = POLLIN};
    if (poll(&p, 1, 1500) != 1 || p.revents != POLLIN || read_from(fd, child, out)) return -1;

    /* The unrelated writer is the supervisor itself, same uid and exact
     * response bytes, on a second pair. Require credential rejection. */
    int other[2];
    unsigned char copy[64];
    if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, other)) return -1;
    int ok = !enable(other[0]) && send(other[1], out, 64, MSG_NOSIGNAL) == 64 &&
             read_from(other[0], child, copy) == -2 && !memcmp(out, copy, 64);
    close(other[0]);
    close(other[1]);
    return ok ? 0 : -1;
}
#endif
