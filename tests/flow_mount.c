/* Give the private UDisks fixture a matching mount table without mounting
 * anything. Files still checks the actual kernel ID on its open descriptors. */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

static int fixture_open(const char *path, int flags, va_list args) {
    const char *table = getenv("FLOW_FIXTURE_MOUNTS");
    if (table && !strcmp(path, "/proc/self/mountinfo")) path = table;
    mode_t mode = 0;
    if (flags & O_CREAT || (flags & O_TMPFILE) == O_TMPFILE) mode = va_arg(args, mode_t);
    return openat(AT_FDCWD, path, flags, mode);
}

#define FIXTURE_OPEN(name) \
    int name(const char *path, int flags, ...) { \
        va_list args; \
        va_start(args, flags); \
        int fd = fixture_open(path, flags, args); \
        va_end(args); \
        return fd; \
    }
FIXTURE_OPEN(open)
FIXTURE_OPEN(open64)
