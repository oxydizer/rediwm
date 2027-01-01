/* Unprivileged isolated test of the private relay, never installed. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

struct rediwm_login_relay;
extern struct rediwm_login_relay *rediwm_login_relay_start(int, const char *);
extern const char *rediwm_login_relay_name(const struct rediwm_login_relay *);
extern int rediwm_login_relay_fd(const struct rediwm_login_relay *);
extern int rediwm_login_relay_dispatch(struct rediwm_login_relay *, pid_t, uid_t);
extern int rediwm_login_relay_receive(const char *, unsigned char *, size_t);
extern void rediwm_login_relay_free(struct rediwm_login_relay *);
extern void rediwm_login_relay_retire(struct rediwm_login_relay *);
extern int rediwm_login_relay_remaining(struct rediwm_login_relay *);

static const char value[] = "synthetic login relay password";

static void waiter(pid_t pid) {
    int status = 0;
    assert(waitpid(pid, &status, 0) == pid);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

static struct rediwm_login_relay *relay(const char *worker, int valid) {
    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, pair) == 0);
    unsigned char packet[2 + sizeof value - 1];
    packet[0] = valid ? sizeof value - 1 : 1;
    packet[1] = 0;
    memcpy(packet + 2, value, sizeof value - 1);
    assert(send(pair[1], packet, sizeof packet, 0) == sizeof packet);
    explicit_bzero(packet, sizeof packet);
    struct rediwm_login_relay *r = rediwm_login_relay_start(pair[0], worker);
    close(pair[0]);
    close(pair[1]);
    return r;
}
static int dispatch(struct rediwm_login_relay *r, pid_t session) {
    struct pollfd p = { .fd = rediwm_login_relay_fd(r), .events = POLLIN };
    assert(poll(&p, 1, 2000) == 1 && (p.revents & POLLIN));
    return rediwm_login_relay_dispatch(r, session, getuid());
}
int main(int argc, char **argv) {
    if (argc == 4 && !strcmp(argv[1], "--peer")) {
        unsigned char result[1026];
        int len = rediwm_login_relay_receive(argv[2], result, sizeof result);
        if (!strcmp(argv[3], "accept")) {
            assert(len == sizeof value - 1 && !memcmp(result, value, sizeof value - 1));
        } else {
            assert(len < 0);
            for (size_t i = 0; i < sizeof result; ++i) assert(!result[i]);
        }
        explicit_bzero(result, sizeof result);
        return 0;
    }
    char *worker = realpath(argv[0], NULL);
    assert(worker);
    assert(!relay(worker, 0));
    struct rediwm_login_relay *r = relay(worker, 1);
    assert(r);
    char name[64];
    assert(strlen(rediwm_login_relay_name(r)) < sizeof name);
    strcpy(name, rediwm_login_relay_name(r));
    int go[2];
    assert(pipe(go) == 0);
    pid_t session = fork();
    assert(session >= 0);
    if (session == 0) {
        close(go[1]);
        char signal;
        assert(read(go[0], &signal, 1) == 1);
        close(go[0]);
        pid_t worker_pid = fork();
        assert(worker_pid >= 0);
        if (worker_pid == 0) {
            execl(worker, worker, "--peer", name, "accept", (char *)NULL);
            _exit(127);
        }
        waiter(worker_pid);
        _exit(0);
    }
    close(go[0]);
    /* The same executable from the same uid is insufficient: it must be
     * in this exact session's process tree. */
    pid_t wrong = fork();
    assert(wrong >= 0);
    if (wrong == 0) {
        close(go[1]);
        execl(worker, worker, "--peer", name, "reject", (char *)NULL);
        _exit(127);
    }
    assert(dispatch(r, session) == 0);
    waiter(wrong);
    assert(rediwm_login_relay_remaining(r) > 0);
    assert(write(go[1], "G", 1) == 1);
    close(go[1]);
    assert(dispatch(r, session) == 1);
    waiter(session);
    assert(rediwm_login_relay_fd(r) < 0 && rediwm_login_relay_remaining(r) < 0);
    assert(rediwm_login_relay_dispatch(r, session, getuid()) == 0);
    rediwm_login_relay_free(r);
    r = relay(worker, 1);
    assert(r);
    rediwm_login_relay_retire(r);
    assert(rediwm_login_relay_fd(r) < 0 && rediwm_login_relay_remaining(r) < 0);
    rediwm_login_relay_free(r);
    free(worker);
    puts("PASS: malformed packet, wrong session, authenticated recipient, one shot, retirement");
    return 0;
}
