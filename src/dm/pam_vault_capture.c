/* Optional Linux-PAM capture adapter for the RediWM DM worker.
 * Never changes the result of authentication or session opening.
 * No installed PAM stack refers to this module until the relay is qualified.
 */
#define _GNU_SOURCE
#include <security/pam_appl.h>
#include <security/pam_modules.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define CAPTURE_KEY "rediwm.vault.login.token.v1"
#define CHANNEL_KEY "REDIWM_VAULT_PAM_FD"
#define MAX_TOKEN 1024u
#define MAX_USER 256u
#define MAX_SECONDS 30

struct capture {
    unsigned char packet[2 + MAX_TOKEN];
    size_t len;
    char user[MAX_USER];
    struct timespec when;
    int fd;
    dev_t dev;
    ino_t ino;
};

static void discard(pam_handle_t *pamh, void *ptr, int status) {
    (void)pamh; (void)status;
    if (!ptr) return;
    explicit_bzero(ptr, sizeof(struct capture));
    (void)munlock(ptr, sizeof(struct capture));
    (void)munmap(ptr, sizeof(struct capture));
}

static int normal_service(pam_handle_t *pamh) {
    const void *service = NULL;
    return pam_get_item(pamh, PAM_SERVICE, &service) == PAM_SUCCESS &&
        service && strcmp(service, "rediwm-dm") == 0;
}

/* The DM creates a close-on-exec nonblocking local seqpacket pair in this
 * PAM worker, with both endpoints still owned by that process. Nothing here
 * opens an ambient path, and the session will not inherit this endpoint.
 */
static int channel(pam_handle_t *pamh, struct stat *st) {
    const char *number = pam_getenv(pamh, CHANNEL_KEY);
    if (!number || !number[0]) return -1;
    unsigned long value = 0;
    for (const char *p = number; *p; ++p) {
        if (*p < '0' || *p > '9' || value > (INT_MAX - (unsigned)(*p - '0')) / 10u)
            return -1;
        value = value * 10u + (unsigned)(*p - '0');
    }
    if (value < 3) return -1;
    int fd = (int)value;
    int flags = fcntl(fd, F_GETFL);
    int desc = fcntl(fd, F_GETFD);
    if (flags < 0 || desc < 0 || !(flags & O_NONBLOCK) ||
        !(desc & FD_CLOEXEC) || fstat(fd, st) < 0 || !S_ISSOCK(st->st_mode))
        return -1;
    int type = 0, domain = 0;
    socklen_t n = sizeof type;
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &n) < 0 || type != SOCK_SEQPACKET)
        return -1;
    n = sizeof domain;
    if (getsockopt(fd, SOL_SOCKET, SO_DOMAIN, &domain, &n) < 0 || domain != AF_UNIX)
        return -1;
    struct ucred peer;
    n = sizeof peer;
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &n) < 0 ||
        n != sizeof peer || peer.pid != getpid() || peer.uid != geteuid() ||
        peer.gid != getegid()) return -1;
    return fd;
}

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)flags; (void)argc; (void)argv;
    /* Disarm old data even if PAM refuses to replace it. */
    const void *previous = NULL;
    if (pam_get_data(pamh, CAPTURE_KEY, &previous) == PAM_SUCCESS && previous) {
        struct capture *old = (struct capture *)previous;
        explicit_bzero(old->packet, sizeof old->packet);
        old->len = 0;
    }
    if (previous) (void)pam_set_data(pamh, CAPTURE_KEY, NULL, NULL);
    if (!normal_service(pamh)) return PAM_IGNORE;
    struct stat st;
    int fd = channel(pamh, &st);
    const void *token = NULL, *user = NULL;
    if (fd < 0 || pam_get_item(pamh, PAM_AUTHTOK, &token) != PAM_SUCCESS ||
        !token || pam_get_item(pamh, PAM_USER, &user) != PAM_SUCCESS || !user)
        return PAM_IGNORE;
    size_t len = strnlen(token, MAX_TOKEN + 1);
    size_t user_len = strnlen(user, MAX_USER);
    if (!len || len > MAX_TOKEN || !user_len || user_len >= MAX_USER)
        return PAM_IGNORE;
    struct capture *c = mmap(NULL, sizeof *c, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (c == MAP_FAILED) return PAM_IGNORE;
    if (mlock(c, sizeof *c) != 0) {
        (void)munmap(c, sizeof *c);
        return PAM_IGNORE;
    }
    if (madvise(c, sizeof *c, MADV_DONTDUMP) != 0 ||
        clock_gettime(CLOCK_MONOTONIC, &c->when) != 0) {
        discard(pamh, c, 0);
        return PAM_IGNORE;
    }
    c->packet[0] = (unsigned char)len;
    c->packet[1] = (unsigned char)(len >> 8);
    memcpy(c->packet + 2, token, len);
    c->len = len + 2;
    memcpy(c->user, user, user_len + 1);
    c->fd = fd;
    c->dev = st.st_dev;
    c->ino = st.st_ino;
    if (pam_set_data(pamh, CAPTURE_KEY, c, discard) != PAM_SUCCESS)
        discard(pamh, c, 0);
    return PAM_IGNORE;
}
PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}
PAM_EXTERN int pam_sm_open_session(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)flags; (void)argc; (void)argv;
    const void *data = NULL;
    if (pam_get_data(pamh, CAPTURE_KEY, &data) != PAM_SUCCESS || !data)
        return PAM_IGNORE;
    /* Retire the captured token even if session eligibility changed. */
    struct capture *c = (struct capture *)data;
    struct stat st;
    struct timespec now;
    const void *user = NULL;
    if (c->len > 2 && c->len <= sizeof c->packet &&
        normal_service(pamh) && channel(pamh, &st) == c->fd &&
        st.st_dev == c->dev && st.st_ino == c->ino &&
        pam_get_item(pamh, PAM_USER, &user) == PAM_SUCCESS && user &&
        strcmp(user, c->user) == 0 &&
        clock_gettime(CLOCK_MONOTONIC, &now) == 0 &&
        now.tv_sec >= c->when.tv_sec &&
        (now.tv_sec - c->when.tv_sec < MAX_SECONDS ||
            (now.tv_sec - c->when.tv_sec == MAX_SECONDS && now.tv_nsec <= c->when.tv_nsec))) {
        /* A bounded packet, nonblocking, no SIGPIPE and no retries.
         * A closed or full channel must never affect login. */
        (void)send(c->fd, c->packet, c->len, MSG_DONTWAIT | MSG_NOSIGNAL);
    }
    explicit_bzero(c->packet, sizeof c->packet);
    c->len = 0;
    (void)pam_set_data(pamh, CAPTURE_KEY, NULL, NULL);
    return PAM_IGNORE;
}
PAM_EXTERN int pam_sm_close_session(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)flags; (void)argc; (void)argv;
    const void *data = NULL;
    if (pam_get_data(pamh, CAPTURE_KEY, &data) == PAM_SUCCESS && data) {
        struct capture *c = (struct capture *)data;
        explicit_bzero(c->packet, sizeof c->packet);
        c->len = 0;
        (void)pam_set_data(pamh, CAPTURE_KEY, NULL, NULL);
    }
    return PAM_IGNORE;
}
