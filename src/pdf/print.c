// Printing for the sandboxed viewer. The parser process may not connect to
// the session bus, so before the sandbox is installed it forks this helper.
// The helper never receives PDF bytes from the parser: it holds the document
// descriptor opened from the user's path, and the viewer's end of a socket
// pair can only ask it to print that document. It hands the document to the
// xdg-desktop-portal Print interface, whose dialog the person confirms.
#define _GNU_SOURCE
#include <fcntl.h>
#include <signal.h>
#include "../platform/process.h"
#include <sys/socket.h>
#include <unistd.h>

// The portal conversation, in print.zig. Returns when the viewer has exited.
extern int rediwm_pdf_print_run(int document, int viewer, const char *path);

static int keep_only(int a, int b) {
    int lower = a < b ? a : b, upper = a < b ? b : a;
    if (lower < 3 || lower == upper) return -1;
    if (lower > 3 && close_range(3, (unsigned)lower - 1, 0) < 0) return -1;
    if (upper > lower + 1 && close_range((unsigned)lower + 1, (unsigned)upper - 1, 0) < 0) return -1;
    return close_range((unsigned)upper + 1, ~0u, 0);
}

static int run(int document, int peer, const char *path) {
    // The viewer's other descriptors (Wayland, the caller's) are not ours.
    if (keep_only(document, peer) < 0) return 1;
    rediwm_process_set_name("rediwm-pdf-prnt");
    signal(SIGCHLD, SIG_DFL);
    int devnull = open("/dev/null", O_RDONLY | O_CLOEXEC);
    if (devnull >= 0) {
        dup2(devnull, STDIN_FILENO);
        close(devnull);
    }

    return rediwm_pdf_print_run(document, peer, path);
}

int rediwm_pdf_print_start(int document, const char *path) {
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair) < 0) return -1;
    // The sandboxed viewer cannot wait(); the kernel reaps the helper.
    signal(SIGCHLD, SIG_IGN);
    pid_t pid = fork();
    if (pid < 0) {
        close(pair[0]);
        close(pair[1]);
        return -1;
    }
    if (pid == 0) {
        close(pair[0]);
        _exit(run(document, pair[1], path));
    }
    close(pair[1]);
    return pair[0];
}
