/* Test-only Linux lifecycle probe for the candidate private transport.
 * All descriptors belong to this fixture. No compositor or Files process
 * is launched. The exec child is a second instance of this executable.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <wayland-server-core.h>

extern char **environ;

enum {
    NONCE_SIZE = 12, EPOCH_SIZE = 16, FRAME_SIZE = 64,
    DISPATCH_CAPACITY = 16, READABLE_PREFIX = 2 * DISPATCH_CAPACITY + 3,
    WATCHDOG_MS = 20, WAIT_MS = 500,
};

struct issuer {
    uint8_t incarnation[NONCE_SIZE];
    uint32_t counter;
};

static void init_issuer(struct issuer *issuer) {
    uint8_t zero_nonce[NONCE_SIZE] = { 0 };
    assert(getentropy(issuer->incarnation, sizeof issuer->incarnation) == 0);
    assert(memcmp(issuer->incarnation, zero_nonce, sizeof zero_nonce) != 0);
    issuer->counter = 0;
}

static bool issue_epoch(struct issuer *issuer, uint8_t *epoch) {
    if (issuer->counter == UINT32_MAX)
        return false;
    uint32_t counter = ++issuer->counter;
    memcpy(epoch, issuer->incarnation, sizeof issuer->incarnation);
    for (unsigned i = 0; i < sizeof counter; ++i) {
        epoch[EPOCH_SIZE - 1 - i] = (uint8_t)counter;
        counter >>= 8;
    }
    return true;
}

static void open_pair(int *pair) {
    assert(socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC | SOCK_NONBLOCK,
        0, pair) == 0);
}

static void write_packet(int fd, const void *bytes, size_t size) {
#ifdef __FreeBSD__
    const int flags = MSG_NOSIGNAL | MSG_DONTWAIT | MSG_EOR;
#else
    const int flags = MSG_NOSIGNAL | MSG_DONTWAIT;
#endif
    assert(send(fd, bytes, size, flags) == (ssize_t)size);
}

static void readable(int fd) {
    struct pollfd pending = { .fd = fd, .events = POLLIN };
    assert(poll(&pending, 1, WAIT_MS) == 1);
    assert((pending.revents & (POLLIN | POLLHUP)) != 0);
}

static void expect_closed(int fd) {
    errno = 0;
    assert(fcntl(fd, F_GETFD) == -1 && errno == EBADF);
}

static int fd_arg(const char *text) {
    char *end;
    const long number = strtol(text, &end, 10);
    assert(*end == '\0' && number >= 0 && number <= INT32_MAX);
    return (int)number;
}

static void exec_child(const char *const *argv) {
    const int fd = fd_arg(argv[2]);
    const int unrelated = fd_arg(argv[3]);
    const int old_peer = fd_arg(argv[4]);
    const int keeper = fd_arg(argv[5]);
    const int descriptor_flags = fcntl(fd, F_GETFD);
    const int status_flags = fcntl(fd, F_GETFL);
    assert(descriptor_flags >= 0 && (descriptor_flags & FD_CLOEXEC) == 0);
    assert(status_flags >= 0 && (status_flags & O_NONBLOCK) != 0);
    expect_closed(unrelated);
    expect_closed(old_peer);
    if (keeper != fd)
        expect_closed(keeper);

    int type = 0;
    socklen_t size = sizeof type;
    assert(getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) == 0);
    assert(type == SOCK_SEQPACKET);
    assert(fcntl(fd, F_SETFD, descriptor_flags | FD_CLOEXEC) == 0);
    assert((fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0);

    uint8_t answer[2 * EPOCH_SIZE];
    readable(fd);
    assert(recv(fd, answer, EPOCH_SIZE, MSG_DONTWAIT) == EPOCH_SIZE);
    struct issuer own;
    init_issuer(&own);
    assert(issue_epoch(&own, answer + EPOCH_SIZE));
    write_packet(fd, answer, sizeof answer);
    assert(close(fd) == 0);
}

static void exec_ownership(const char *program, bool peer_collision, bool fail_spawn) {
    int pair[2];
    open_pair(pair);
    const int transmitted = peer_collision ? pair[1] : pair[0];
    const int witness = open("/dev/null", O_RDONLY | O_CLOEXEC);
    assert(witness >= 0);
    int peer = pair[1];
    if (peer == transmitted) {
        peer = fcntl(pair[1], F_DUPFD_CLOEXEC, transmitted + 1);
        assert(peer >= 0);
        assert(close(pair[1]) == 0);
    }
    assert((fcntl(peer, F_GETFD) & FD_CLOEXEC) != 0);

    posix_spawn_file_actions_t actions;
    assert(posix_spawn_file_actions_init(&actions) == 0);
    assert(posix_spawn_file_actions_adddup2(&actions, peer, transmitted) == 0);
    assert(posix_spawn_file_actions_addclose(&actions, peer) == 0);
    if (pair[0] != transmitted)
        assert(posix_spawn_file_actions_addclose(&actions, pair[0]) == 0);

    char target_arg[16], witness_arg[16], peer_arg[16], keeper_arg[16];
    assert(snprintf(target_arg, sizeof target_arg, "%d", transmitted) > 0);
    assert(snprintf(witness_arg, sizeof witness_arg, "%d", witness) > 0);
    assert(snprintf(peer_arg, sizeof peer_arg, "%d", peer) > 0);
    assert(snprintf(keeper_arg, sizeof keeper_arg, "%d", pair[0]) > 0);
    char *const child_argv[] = {
        (char *)program, "--bootstrap-child", target_arg, witness_arg,
        peer_arg, keeper_arg, NULL,
    };
    pid_t child;
    const int error = posix_spawn(&child, fail_spawn ? "/dev/null" : program,
        &actions, NULL, child_argv, environ);
    assert(posix_spawn_file_actions_destroy(&actions) == 0);

    /* The parent never allows a duplicate peer to hide endpoint death. */
    assert(close(peer) == 0);
    assert(close(witness) == 0);
    if (fail_spawn) {
        assert(error != 0);
        readable(pair[0]);
        uint8_t byte;
        assert(recv(pair[0], &byte, sizeof byte, MSG_DONTWAIT) == 0);
        assert(close(pair[0]) == 0);
        return;
    }

    assert(error == 0);
    struct issuer issuer;
    init_issuer(&issuer);
    uint8_t epoch[EPOCH_SIZE];
    assert(issue_epoch(&issuer, epoch));
    write_packet(pair[0], epoch, sizeof epoch);
    readable(pair[0]);
    uint8_t response[2 * EPOCH_SIZE];
    assert(recv(pair[0], response, sizeof response, MSG_DONTWAIT) == (ssize_t)sizeof response);
    assert(memcmp(epoch, response, EPOCH_SIZE) == 0);
    assert(memcmp(epoch, response + EPOCH_SIZE, NONCE_SIZE) != 0);

    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    uint8_t byte;
    assert(recv(pair[0], &byte, sizeof byte, MSG_DONTWAIT) == 0);
    assert(close(pair[0]) == 0);
}

enum { WAYLAND_PEER, SERVICE_PEER, BOOTSTRAP_PEERS };

static void exec_bootstrap_child(const char *const *argv) {
    const int types[] = { SOCK_STREAM, SOCK_SEQPACKET };
    const bool exit_early = strcmp(argv[8], "exit-early") == 0;
    for (unsigned index = 0; index < BOOTSTRAP_PEERS; ++index) {
        const int fd = fd_arg(argv[2 + index]);
        expect_closed(fd_arg(argv[4 + index]));
        expect_closed(fd_arg(argv[6 + index]));
        assert(fcntl(fd, F_GETFD) == 0);
        assert(fcntl(fd, F_SETFD, FD_CLOEXEC) == 0);
        int type;
        socklen_t size = sizeof type;
        assert(getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) == 0 && type == types[index]);
        if (!exit_early) {
            const uint8_t tag = (uint8_t)(index + 1);
            if (index == SERVICE_PEER) write_packet(fd, &tag, sizeof tag);
            else assert(send(fd, &tag, sizeof tag, MSG_DONTWAIT) == sizeof tag);
        }
    }
    /* Process exit closes both descriptors, including the no-bootstrap case. */
}

static void exec_dual_bootstrap(const char *program, bool fail_spawn, bool exit_early) {
    int pairs[BOOTSTRAP_PEERS][2], targets[BOOTSTRAP_PEERS];
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, pairs[WAYLAND_PEER]) == 0);
    open_pair(pairs[SERVICE_PEER]);
    posix_spawn_file_actions_t actions;
    assert(posix_spawn_file_actions_init(&actions) == 0);
    char names[3 * BOOTSTRAP_PEERS][16];
    for (unsigned index = 0; index < BOOTSTRAP_PEERS; ++index) {
        targets[index] = open("/dev/null", O_RDONLY | O_CLOEXEC);
        assert(targets[index] >= 0);
        assert(posix_spawn_file_actions_adddup2(&actions, pairs[index][1], targets[index]) == 0);
        assert(snprintf(names[index], sizeof names[index], "%d", targets[index]) > 0);
        assert(snprintf(names[BOOTSTRAP_PEERS + index], sizeof names[index], "%d", pairs[index][1]) > 0);
        assert(snprintf(names[2 * BOOTSTRAP_PEERS + index], sizeof names[index], "%d", pairs[index][0]) > 0);
    }
    char *const child_argv[] = {
        (char *)program, "--dual-bootstrap-child", names[0], names[1],
        names[2], names[3], names[4], names[5], exit_early ? "exit-early" : "bootstrap", NULL,
    };
    pid_t child;
    const int error = posix_spawn(&child, fail_spawn ? "/dev/null" : program, &actions, NULL, child_argv, environ);
    assert(posix_spawn_file_actions_destroy(&actions) == 0);
    for (unsigned index = 0; index < BOOTSTRAP_PEERS; ++index) {
        assert(close(pairs[index][1]) == 0);
        assert(close(targets[index]) == 0);
    }
    if (fail_spawn) assert(error != 0);
    else {
        int status;
        assert(error == 0 && waitpid(child, &status, 0) == child);
        assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    for (unsigned index = 0; index < BOOTSTRAP_PEERS; ++index) {
        readable(pairs[index][0]);
        uint8_t tag;
        if (!fail_spawn && !exit_early) {
            assert(recv(pairs[index][0], &tag, sizeof tag, MSG_DONTWAIT) == sizeof tag);
            assert(tag == index + 1);
        }
        assert(recv(pairs[index][0], &tag, sizeof tag, MSG_DONTWAIT) == 0);
        assert(close(pairs[index][0]) == 0);
    }
}

enum terminal { OPEN, PEER_CLOSED, MALFORMED, EXPIRED };

struct event_probe {
    int fd;
    struct wl_event_source *watch;
    struct wl_event_source *timer;
    enum terminal outcome;
    unsigned records;
    unsigned calls;
    unsigned max_turn;
    bool readable_and_hangup;
};

static void retire_watch(struct event_probe *probe, enum terminal outcome) {
    assert(probe->outcome == OPEN);
    probe->outcome = outcome;
    assert(wl_event_source_remove(probe->watch) == 0);
    if (probe->timer != NULL)
        assert(wl_event_source_remove(probe->timer) == 0);
    assert(close(probe->fd) == 0);
}

static int input_ready(int fd, uint32_t mask, void *data) {
    struct event_probe *probe = data;
    probe->calls++;
    probe->readable_and_hangup |=
        (mask & (WL_EVENT_READABLE | WL_EVENT_HANGUP)) ==
        (WL_EVENT_READABLE | WL_EVENT_HANGUP);

    unsigned dispatched = 0;
    for (; dispatched < DISPATCH_CAPACITY; ++dispatched) {
        uint8_t bytes[FRAME_SIZE];
        struct iovec vector = { .iov_base = bytes, .iov_len = sizeof bytes };
        struct msghdr header = { .msg_iov = &vector, .msg_iovlen = 1 };
        const ssize_t count = recvmsg(fd, &header, MSG_DONTWAIT);
        if (count < 0) {
            assert(errno == EAGAIN || errno == EWOULDBLOCK);
            break;
        }
        if (count == 0) {
            retire_watch(probe, PEER_CLOSED);
            break;
        }
        if (count != FRAME_SIZE || (header.msg_flags & (MSG_TRUNC | MSG_CTRUNC)) != 0) {
            retire_watch(probe, MALFORMED);
            break;
        }
        assert(bytes[0] == probe->records);
        probe->records++;
    }
    if (dispatched > probe->max_turn)
        probe->max_turn = dispatched;

    /* Keep the level-triggered read watch armed on a budget yield or EAGAIN.
     * There is no idle callback that can drain the remaining work this turn. */
    return 0;
}

static void watch_input(struct wl_event_loop *loop, struct event_probe *probe, int fd) {
    *probe = (struct event_probe){ .fd = fd };
    probe->watch = wl_event_loop_add_fd(loop, fd, WL_EVENT_READABLE, input_ready, probe);
    assert(probe->watch != NULL);
}

static void send_records(int fd, unsigned first, unsigned end) {
    uint8_t packet[FRAME_SIZE] = { 0 };
    for (unsigned sequence = first; sequence < end; ++sequence) {
        packet[0] = (uint8_t)sequence;
        write_packet(fd, packet, sizeof packet);
    }
}

static void dispatch(struct wl_event_loop *loop, int timeout_ms) {
    assert(wl_event_loop_dispatch(loop, timeout_ms) == 0);
}

static void drain_through_hangup(void) {
    int pair[2];
    open_pair(pair);
    struct wl_event_loop *loop = wl_event_loop_create();
    assert(loop != NULL);
    struct event_probe probe;
    watch_input(loop, &probe, pair[1]);
    send_records(pair[0], 0, READABLE_PREFIX);
    assert(close(pair[0]) == 0);

    for (unsigned turn = 1; turn <= 3; ++turn) {
        dispatch(loop, WAIT_MS);
        assert(probe.calls == turn);
        const unsigned records = turn < 3 ? turn * DISPATCH_CAPACITY : READABLE_PREFIX;
        assert(probe.records == records);
        assert(probe.outcome == (turn < 3 ? OPEN : PEER_CLOSED));
    }
#if defined(__linux__)
    assert(probe.readable_and_hangup);
#endif
    assert(probe.max_turn == DISPATCH_CAPACITY);
    dispatch(loop, 0);
    assert(probe.calls == 3);
    wl_event_loop_destroy(loop);
}

static void rearm_after_idle_and_stop_at_malformation(void) {
    int pair[2];
    open_pair(pair);
    struct wl_event_loop *loop = wl_event_loop_create();
    assert(loop != NULL);
    struct event_probe probe;
    watch_input(loop, &probe, pair[1]);
    send_records(pair[0], 0, DISPATCH_CAPACITY + 1);
    dispatch(loop, WAIT_MS);
    assert(probe.calls == 1 && probe.records == DISPATCH_CAPACITY);
    dispatch(loop, WAIT_MS);
    assert(probe.calls == 2 && probe.records == DISPATCH_CAPACITY + 1 && probe.outcome == OPEN);
    dispatch(loop, 0);
    assert(probe.calls == 2);

    send_records(pair[0], DISPATCH_CAPACITY + 1, DISPATCH_CAPACITY + 2);
    const uint8_t short_packet[FRAME_SIZE - 1] = { 0 };
    write_packet(pair[0], short_packet, sizeof short_packet);
    send_records(pair[0], DISPATCH_CAPACITY + 2, DISPATCH_CAPACITY + 3);
    dispatch(loop, WAIT_MS);
    assert(probe.outcome == MALFORMED);
    assert(probe.calls == 3 && probe.records == DISPATCH_CAPACITY + 2);
    dispatch(loop, 0);
    assert(probe.calls == 3);
    assert(close(pair[0]) == 0);
    wl_event_loop_destroy(loop);
}

static int watchdog(void *data) {
    retire_watch(data, EXPIRED);
    return 0;
}

static void watchdog_teardown(void) {
    int pair[2];
    open_pair(pair);
    struct wl_event_loop *loop = wl_event_loop_create();
    assert(loop != NULL);
    struct event_probe probe;
    watch_input(loop, &probe, pair[1]);
    probe.timer = wl_event_loop_add_timer(loop, watchdog, &probe);
    assert(probe.timer != NULL);
    assert(wl_event_source_timer_update(probe.timer, WATCHDOG_MS) == 0);

    dispatch(loop, WAIT_MS);
    assert(probe.outcome == EXPIRED && probe.calls == 0);
    dispatch(loop, 0);
    assert(probe.calls == 0);
    assert(close(pair[0]) == 0);
    wl_event_loop_destroy(loop);
}

int main(int argc, char **argv) {
    alarm(5);
    if (argc == 6 && strcmp(argv[1], "--bootstrap-child") == 0) {
        exec_child((const char *const *)argv);
        return 0;
    }
    if (argc == 9 && strcmp(argv[1], "--dual-bootstrap-child") == 0) {
        exec_bootstrap_child((const char *const *)argv);
        return 0;
    }
    assert(argc == 1);

    struct issuer issuer;
    init_issuer(&issuer);
    uint8_t first[EPOCH_SIZE], second[EPOCH_SIZE];
    assert(issue_epoch(&issuer, first) && issue_epoch(&issuer, second));
    assert(memcmp(first, second, NONCE_SIZE) == 0);
    assert(first[EPOCH_SIZE - 1] == 1 && second[EPOCH_SIZE - 1] == 2);
    issuer.counter = UINT32_MAX;
    assert(!issue_epoch(&issuer, second));

    exec_ownership(argv[0], false, false);
    exec_ownership(argv[0], true, false);
    exec_ownership(argv[0], false, true);
    exec_dual_bootstrap(argv[0], false, false);
    exec_dual_bootstrap(argv[0], false, true);
    exec_dual_bootstrap(argv[0], true, false);
    drain_through_hangup();
    rearm_after_idle_and_stop_at_malformation();
    watchdog_teardown();
    puts("PASS native protected transport lifecycle probe");
    return 0;
}
