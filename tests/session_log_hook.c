/* Hold the first write to the real log inode until the test releases it. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

ssize_t write(int fd, const void *buf, size_t size) {
    ssize_t (*real_write)(int, const void *, size_t) = dlsym(RTLD_NEXT, "write");
    static atomic_bool held;
    const char *sink = getenv("TEST_LOG_SINK");
    const char *entered = getenv("TEST_LOG_ENTERED");
    const char *release = getenv("TEST_LOG_RELEASE");
    struct stat actual, expected;
    if (sink && entered && release && !atomic_load(&held)
        && fstat(fd, &actual) == 0 && S_ISREG(actual.st_mode)
        && stat(sink, &expected) == 0 && actual.st_dev == expected.st_dev
        && actual.st_ino == expected.st_ino && !atomic_exchange(&held, 1)) {
        int marker = open(entered, O_WRONLY | O_CREAT, 0600);
        if (marker >= 0) close(marker);
        while (access(release, F_OK) != 0) usleep(1000);
    }
    return real_write(fd, buf, size);
}
