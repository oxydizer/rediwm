#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

// Hold only the test workspace staging file, with a bounded wait in case
// the test runner exits. Removing the marker releases this and future saves.
int fsync(int fd) {
    int (*real_sync)(int) = dlsym(RTLD_NEXT, "fsync");
    const char *path = getenv("REDIWM_TEST_WORKSPACE_STAGING");
    const char *gate = getenv("REDIWM_TEST_WORKSPACE_GATE");
    struct stat file, target;
    if (path && gate && fstat(fd, &file) == 0 && stat(path, &target) == 0 &&
            file.st_dev == target.st_dev && file.st_ino == target.st_ino) {
        static int held;
        if (held) return real_sync(fd);
        held = 1;
        int marker = open(gate, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
        if (marker >= 0) {
            close(marker);
            for (int i = 0; i < 1000 && access(gate, F_OK) == 0; i++) usleep(10000);
        }
    }
    return real_sync(fd);
}
