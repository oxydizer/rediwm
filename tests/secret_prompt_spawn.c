/* Exercise the synthetic fixture's process/descriptor boundary, not input data. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

extern int rediwm_prompt_fixture_spawn(const char *, uint64_t, pid_t *, int *, int *);

static void ready(int fd) {
    struct pollfd p = {.fd = fd, .events = POLLIN};
    assert(poll(&p, 1, 2000) == 1);
    assert(p.revents & POLLIN);
}

int main(int argc, char **argv) {
    alarm(8);
    if (argc == 8) {
        assert(!strcmp(argv[1], "--synthetic-prompt-pipe"));
        assert(!strcmp(argv[2], "3") && !strcmp(argv[3], "--unlock"));
        assert(!strcmp(argv[4], "--status-fd") && !strcmp(argv[5], "4"));
        assert(!strcmp(argv[6], "--managed-generation") && !strcmp(argv[7], "42"));
        assert((fcntl(3, F_GETFL) & (O_ACCMODE | O_NONBLOCK)) == (O_WRONLY | O_NONBLOCK));
        assert((fcntl(4, F_GETFL) & (O_ACCMODE | O_NONBLOCK)) == (O_RDONLY | O_NONBLOCK));
        for (int fd = 5; fd < 32; fd++) assert(fcntl(fd, F_GETFD) == -1 && errno == EBADF);
        assert(write(3, "ready", 5) == 5);
        close(3);
        ready(4);
        char result[2];
        assert(read(4, result, sizeof result) == 2 && !memcmp(result, "ok", 2));
        close(4);
        return 0;
    }
    assert(argc == 1);
    char *path = realpath(argv[0], NULL);
    assert(path);
    int unrelated = open("/dev/null", O_RDONLY);
    assert(unrelated >= 0);
    pid_t pid;
    int input = -1, status = -1;
    assert(rediwm_prompt_fixture_spawn(path, 42, &pid, &input, &status) == 0);
    assert(input >= 5 && status >= 5);
    assert(fcntl(input, F_GETFD) & FD_CLOEXEC);
    assert(fcntl(status, F_GETFD) & FD_CLOEXEC);
    ready(input);
    char message[5];
    assert(read(input, message, sizeof message) == 5 && !memcmp(message, "ready", 5));
    close(input);
    assert(write(status, "ok", 2) == 2);
    close(status);
    int exit_status;
    assert(waitpid(pid, &exit_status, 0) == pid);
    assert(WIFEXITED(exit_status) && WEXITSTATUS(exit_status) == 0);
    close(unrelated);
    free(path);
    puts("PASS: synthetic prompt process inherits only its own pipes and generation");
    return 0;
}
