/* Disposable PAM fixture: no real accounts, password stack or /etc/pam.d. */
#define _GNU_SOURCE
#include <security/pam_appl.h>
#include <security/pam_modules.h>
#include <sys/socket.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <assert.h>

static const char token[] = "synthetic PAM login credential";

#ifdef FIXTURE_MODULE
PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)flags;
    const char *mode = argc ? argv[0] : "token";
    if (strcmp(mode, "none") == 0) return PAM_SUCCESS;
    if (pam_set_item(pamh, PAM_AUTHTOK, token) != PAM_SUCCESS) return PAM_SYSTEM_ERR;
    return strcmp(mode, "fail") == 0 ? PAM_AUTH_ERR : PAM_SUCCESS;
}
PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}
PAM_EXTERN int pam_sm_acct_mgmt(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags;
    return argc && strcmp(argv[0], "fail") == 0 ? PAM_PERM_DENIED : PAM_SUCCESS;
}
PAM_EXTERN int pam_sm_open_session(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}
PAM_EXTERN int pam_sm_close_session(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}
#else
static int no_conversation(int n, const struct pam_message **msg, struct pam_response **resp, void *data) {
    (void)n; (void)msg; (void)resp; (void)data;
    return PAM_CONV_ERR;
}
static void pair(int fds[2]) {
    assert(socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, fds) == 0);
}
static void no_packet(int fd) {
    unsigned char b[1026];
    assert(recv(fd, b, sizeof b, MSG_DONTWAIT) < 0 &&
           (errno == EAGAIN || errno == EWOULDBLOCK));
}
static void set_channel(pam_handle_t *pamh, int fd) {
    char env[80];
    assert(snprintf(env, sizeof env, "REDIWM_VAULT_PAM_FD=%d", fd) > 0);
    assert(pam_putenv(pamh, env) == PAM_SUCCESS);
}
static void test(const char *dir, const char *service, const char *mode) {
    const struct pam_conv conv = {no_conversation, NULL};
    pam_handle_t *pamh = NULL;
    assert(pam_start_confdir(service, "synthetic-user", &conv, dir, &pamh) == PAM_SUCCESS);
    int fds[2], alternate[2];
    pair(fds);
    pair(alternate);
    if (strcmp(mode, "no-fd")) set_channel(pamh, fds[1]);
    int rc = pam_authenticate(pamh, 0);
    no_packet(fds[0]); /* nothing before account and session */
    if (!strcmp(mode, "auth-fail")) {
        assert(rc != PAM_SUCCESS);
        assert(pam_end(pamh, rc) == PAM_SUCCESS);
        no_packet(fds[0]);
        goto done;
    }
    assert(rc == PAM_SUCCESS);
    rc = pam_acct_mgmt(pamh, 0);
    if (!strcmp(mode, "account-fail")) {
        assert(rc != PAM_SUCCESS);
        assert(pam_end(pamh, rc) == PAM_SUCCESS);
        no_packet(fds[0]);
        goto done;
    }
    assert(rc == PAM_SUCCESS);
    if (!strcmp(mode, "cancel")) {
        assert(pam_end(pamh, PAM_ABORT) == PAM_SUCCESS);
        no_packet(fds[0]);
        goto done;
    }
    if (!strcmp(mode, "wrong-user"))
        assert(pam_set_item(pamh, PAM_USER, "changed-user") == PAM_SUCCESS);
    if (!strcmp(mode, "wrong-channel")) set_channel(pamh, alternate[1]);
    if (!strcmp(mode, "closed-peer")) { close(fds[0]); fds[0] = -1; }
    assert(pam_open_session(pamh, 0) == PAM_SUCCESS);
    if (!strcmp(mode, "matching")) {
        unsigned char buf[1026];
        ssize_t got = recv(fds[0], buf, sizeof buf, MSG_DONTWAIT);
        assert(got == (ssize_t)(2 + strlen(token)));
        assert((size_t)(buf[0] | (buf[1] << 8)) == strlen(token));
        assert(memcmp(buf + 2, token, strlen(token)) == 0);
        explicit_bzero(buf, sizeof buf);
    }
    if (fds[0] >= 0) no_packet(fds[0]);
    no_packet(alternate[0]);
    assert(pam_open_session(pamh, 0) == PAM_SUCCESS);
    if (fds[0] >= 0) no_packet(fds[0]); /* no replay */
    no_packet(alternate[0]);
    assert(pam_close_session(pamh, 0) == PAM_SUCCESS);
    assert(pam_end(pamh, PAM_SUCCESS) == PAM_SUCCESS);
done:
    if (fds[0] >= 0) close(fds[0]);
    close(fds[1]);
    close(alternate[0]);
    close(alternate[1]);
    printf("PASS: %s\n", mode);
}
int main(int argc, char **argv) {
    assert(argc == 4);
    test(argv[1], argv[2], argv[3]);
    return 0;
}
#endif
