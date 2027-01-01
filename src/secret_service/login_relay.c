/* One-use login credential relay. Linux only. The rendezvous name is public
 * metadata; the credential is sent only on a fresh authenticated connection
 * from the actual installed worker in the DM's child process tree.
 */
#define _GNU_SOURCE
#include <sys/types.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __linux__
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/syscall.h>
#include <sys/prctl.h>
#include <poll.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CAP 1026u
#define LIFETIME_MS 30000
#define NAME_PREFIX "rediwm-vault-"
#define NAME_LEN (sizeof(NAME_PREFIX) - 1 + 32)
#define REQUEST 0x56

struct rediwm_login_relay {
    unsigned char packet[CAP];
    size_t length;
    char name[NAME_LEN + 1];
    int listener;
    int executable;
    struct stat trusted;
    int64_t deadline;
};

static int64_t now_ms(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) return -1;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}
static int address(const char *name, struct sockaddr_un *addr, socklen_t *len) {
    if (!name || strnlen(name, NAME_LEN + 1) != NAME_LEN || strncmp(name, NAME_PREFIX, sizeof NAME_PREFIX - 1))
        return -1;
    for (const char *p = name + sizeof NAME_PREFIX - 1; *p; ++p)
        if (!((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'f'))) return -1;
    memset(addr, 0, sizeof *addr);
    addr->sun_family = AF_UNIX;
    memcpy(addr->sun_path + 1, name, NAME_LEN);
    *len = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + NAME_LEN);
    return 0;
}
static pid_t parent_of(pid_t pid) {
    char path[64], buf[4096], state;
    long parent = 0;
    if (pid < 2 || snprintf(path, sizeof path, "/proc/%ld/stat", (long)pid) <= 0) return -1;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return -1;
    ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0 || n == (ssize_t)sizeof buf - 1) return -1;
    buf[n] = 0;
    char *end = strrchr(buf, ')');
    if (!end || end[1] != ' ' || sscanf(end + 2, "%c %ld", &state, &parent) != 2 ||
        parent < 1 || parent == pid || (pid_t)parent != parent) return -1;
    return (pid_t)parent;
}
static int descended(pid_t leaf, pid_t ancestor) {
    if (leaf <= 1 || ancestor <= 1 || leaf == ancestor) return 0;
    for (int depth = 0; depth < 64; ++depth) {
        leaf = parent_of(leaf);
        if (leaf == ancestor) return 1;
        if (leaf <= 1) break;
    }
    return 0;
}
static int live(int pidfd) {
    struct pollfd p = { .fd = pidfd, .events = POLLIN };
    return pidfd >= 0 && poll(&p, 1, 0) == 0;
}
static int wait_for(int fd, short events, int ms) {
    struct pollfd p = { .fd = fd, .events = events };
    return poll(&p, 1, ms) == 1 && (p.revents & events) != 0;
}
static int peer(int fd, struct ucred *u) {
    socklen_t n = sizeof *u;
    return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, u, &n) == 0 && n == sizeof *u;
}
static uid_t trusted_owner(void) {
#ifdef REDIWM_LOGIN_RELAY_FIXTURE
    return geteuid(); /* noninstalled synthetic test only */
#else
    return 0;
#endif
}
void rediwm_login_relay_retire(struct rediwm_login_relay *r) {
    if (!r) return;
    if (r->listener >= 0) close(r->listener);
    if (r->executable >= 0) close(r->executable);
    r->listener = r->executable = -1;
    explicit_bzero(r->packet, sizeof r->packet);
    r->length = 0;
    r->deadline = 0;
}
void rediwm_login_relay_free(struct rediwm_login_relay *r) {
    if (!r) return;
    rediwm_login_relay_retire(r);
    explicit_bzero(r, sizeof *r);
    (void)munlock(r, sizeof *r);
    (void)munmap(r, sizeof *r);
}

/* Consume the root-only PAM capture packet. The caller closes capture_fd.
 * There is no retry or startup dependency when the adapter supplied nothing.
 */
struct rediwm_login_relay *rediwm_login_relay_start(int capture_fd, const char *worker) {
    if (geteuid() != trusted_owner() || !worker || worker[0] != '/') return NULL;
    struct rediwm_login_relay *r = mmap(NULL, sizeof *r, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (r == MAP_FAILED) return NULL;
    r->listener = r->executable = -1;
    if (mlock(r, sizeof *r) || madvise(r, sizeof *r, MADV_DONTDUMP) ||
        madvise(r, sizeof *r, MADV_DONTFORK)) goto fail;
    ssize_t got = recv(capture_fd, r->packet, sizeof r->packet, MSG_DONTWAIT | MSG_TRUNC);
    if (got <= 2 || got > (ssize_t)sizeof r->packet ||
        (size_t)(r->packet[0] | (r->packet[1] << 8)) != (size_t)got - 2 ||
        memchr(r->packet + 2, 0, (size_t)got - 2)) goto fail;
    r->length = (size_t)got;
    r->executable = open(worker, O_PATH | O_CLOEXEC | O_NOFOLLOW);
    if (r->executable < 0 || fstat(r->executable, &r->trusted) ||
        !S_ISREG(r->trusted.st_mode) || r->trusted.st_uid != trusted_owner() ||
        (r->trusted.st_mode & 0022) || !(r->trusted.st_mode & 0111)) goto fail;
    unsigned char nonce[16];
    if (getrandom(nonce, sizeof nonce, GRND_NONBLOCK) != (ssize_t)sizeof nonce) goto fail;
    memcpy(r->name, NAME_PREFIX, sizeof NAME_PREFIX - 1);
    for (size_t i = 0; i < sizeof nonce; ++i) {
        static const char hex[] = "0123456789abcdef";
        size_t p = sizeof NAME_PREFIX - 1 + i * 2;
        r->name[p] = hex[nonce[i] >> 4];
        r->name[p + 1] = hex[nonce[i] & 15];
    }
    struct sockaddr_un addr;
    socklen_t n;
    if (address(r->name, &addr, &n)) goto fail;
    r->listener = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (r->listener < 0) goto fail;
    int yes = 1;
    if (setsockopt(r->listener, SOL_SOCKET, SO_PASSCRED, &yes, sizeof yes) ||
        bind(r->listener, (struct sockaddr *)&addr, n) || listen(r->listener, 4)) goto fail;
    int64_t now = now_ms();
    if (now < 0) goto fail;
    r->deadline = now + LIFETIME_MS;
    return r;
fail:
    rediwm_login_relay_free(r);
    return NULL;
}
/* Root DM workers derive the installed sibling from their own executable,
 * never from the login user's environment or desktop Exec string. */
struct rediwm_login_relay *rediwm_login_relay_start_installed(int capture_fd) {
    char path[4096];
    ssize_t n = readlink("/proc/self/exe", path, sizeof path - 1);
    if (n <= 0 || n >= (ssize_t)sizeof path - 1) return NULL;
    path[n] = 0;
    char *end = strrchr(path, '/');
    if (!end || sizeof path - (size_t)(end + 1 - path) < sizeof "rediwm-secret-service")
        return NULL;
    memcpy(end + 1, "rediwm-secret-service", sizeof "rediwm-secret-service");
    return rediwm_login_relay_start(capture_fd, path);
}
int rediwm_login_capture_pair(int *fds) {
    return socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, fds);
}
const char *rediwm_login_relay_name(const struct rediwm_login_relay *r) {
    return r && r->length ? r->name : NULL;
}
int rediwm_login_relay_fd(const struct rediwm_login_relay *r) {
    return r ? r->listener : -1;
}
/* Include this deadline in the DM worker poll even if no peer connects. */
int rediwm_login_relay_remaining(struct rediwm_login_relay *r) {
    if (!r || !r->length) return -1;
    int64_t now = now_ms();
    if (now < 0 || now >= r->deadline) {
        rediwm_login_relay_retire(r);
        return -1;
    }
    return (int)(r->deadline - now);
}

static int request_from(int fd, const struct ucred *expected) {
    if (!wait_for(fd, POLLIN, 100)) return 0;
    unsigned char byte = 0;
    struct iovec iov = { &byte, sizeof byte };
    union { struct cmsghdr align; unsigned char buf[CMSG_SPACE(sizeof(struct ucred)) + CMSG_SPACE(sizeof(int) * 4)]; } control;
    memset(&control, 0, sizeof control);
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1,
        .msg_control = control.buf, .msg_controllen = sizeof control.buf };
    ssize_t n = recvmsg(fd, &msg, MSG_DONTWAIT | MSG_CMSG_CLOEXEC);
    if (n < 0) return 0;
    int credentials = 0, invalid = 0;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg, c)) {
        if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS) {
            size_t bytes = c->cmsg_len >= CMSG_LEN(0) ? c->cmsg_len - CMSG_LEN(0) : 0;
            for (size_t i = 0; i + sizeof(int) <= bytes; i += sizeof(int)) {
                int extra;
                memcpy(&extra, CMSG_DATA(c) + i, sizeof extra);
                close(extra);
            }
            invalid = 1;
        } else if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_CREDENTIALS &&
                   c->cmsg_len == CMSG_LEN(sizeof(struct ucred))) {
            struct ucred actual;
            memcpy(&actual, CMSG_DATA(c), sizeof actual);
            if (actual.pid == expected->pid && actual.uid == expected->uid && actual.gid == expected->gid)
                ++credentials;
            else invalid = 1;
        } else invalid = 1;
    }
    return n == 1 && byte == REQUEST && credentials == 1 && !invalid &&
        !(msg.msg_flags & (MSG_TRUNC | MSG_CTRUNC));
}

/* session_pid is the still-unreaped DM-owned child; uid is its verified
 * account. Invalid clients cannot receive or consume a password.
 */
int rediwm_login_relay_dispatch(struct rediwm_login_relay *r, pid_t session_pid, uid_t uid) {
    if (rediwm_login_relay_remaining(r) < 0) return 0;
    int fd = accept4(r->listener, NULL, NULL, SOCK_CLOEXEC | SOCK_NONBLOCK);
    if (fd < 0) return 0;
    struct ucred u;
    int pidfd = -1, sent = 0;
    struct stat actual;
    char path[64];
    int yes = 1;
    if (!peer(fd, &u) || u.uid != uid || u.pid <= 1 ||
        setsockopt(fd, SOL_SOCKET, SO_PASSCRED, &yes, sizeof yes)) goto done;
    pidfd = (int)syscall(SYS_pidfd_open, u.pid, 0);
    if (!live(pidfd) || !descended(u.pid, session_pid) ||
        snprintf(path, sizeof path, "/proc/%ld/exe", (long)u.pid) <= 0 ||
        stat(path, &actual) || actual.st_dev != r->trusted.st_dev ||
        actual.st_ino != r->trusted.st_ino || !request_from(fd, &u) ||
        !live(pidfd) || !descended(u.pid, session_pid) ||
        stat(path, &actual) || actual.st_dev != r->trusted.st_dev ||
        actual.st_ino != r->trusted.st_ino || rediwm_login_relay_remaining(r) < 0) goto done;
    /* One eligible attempt, even if the receiving process went away. */
    sent = send(fd, r->packet, r->length, MSG_NOSIGNAL | MSG_DONTWAIT) == (ssize_t)r->length;
    rediwm_login_relay_retire(r);
done:
    if (pidfd >= 0) close(pidfd);
    close(fd);
    return sent;
}

/* Called only by the unprivileged worker after normal provider admission.
 * The caller supplies locked mutable storage for the full bounded packet.
 * The rendezvous name and connection never contain the password.
 */
int rediwm_login_relay_receive(const char *name, unsigned char *buf, size_t cap) {
    if (!buf || cap < CAP) return -1;
    explicit_bzero(buf, cap);
    #ifndef REDIWM_LOGIN_RELAY_FIXTURE
    if (prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)) return -1;
    #endif
    struct sockaddr_un addr;
    socklen_t n;
    if (address(name, &addr, &n)) return -1;
    int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int result = -1;
    if (connect(fd, (struct sockaddr *)&addr, n)) goto done;
    struct ucred u;
    if (!peer(fd, &u) || u.uid != trusted_owner() || !descended(getpid(), u.pid))
        goto done;
    unsigned char request = REQUEST;
    if (send(fd, &request, 1, MSG_NOSIGNAL | MSG_DONTWAIT) != 1 ||
        !wait_for(fd, POLLIN, 500)) goto done;
    ssize_t got = recv(fd, buf, cap, MSG_TRUNC | MSG_DONTWAIT);
    if (got <= 2 || got > (ssize_t)CAP ||
        (size_t)(buf[0] | (buf[1] << 8)) != (size_t)got - 2 ||
        memchr(buf + 2, 0, (size_t)got - 2)) goto done;
    result = (int)got - 2;
    memmove(buf, buf + 2, (size_t)result);
    explicit_bzero(buf + result, cap - (size_t)result);
done:
    close(fd);
    if (result < 0) explicit_bzero(buf, cap);
    return result;
}
#else
/* Other platforms keep ordinary manual unlock; no Linux PAM relay. */
struct rediwm_login_relay;
int rediwm_login_relay_receive(const char *name, unsigned char *buf, size_t cap) {
    (void)name; (void)buf; (void)cap; return -1;
}
#endif
