/* Test-only interposer: hold or fail the final rename of output settings. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int renameat(int from_fd, const char *from, int to_fd, const char *to) {
    const char *entered = getenv("REDIWM_TEST_DISPLAY_SAVE_ENTERED");
    const char *release = getenv("REDIWM_TEST_DISPLAY_SAVE_RELEASE");
    const char *fail = getenv("REDIWM_TEST_DISPLAY_SAVE_FAIL");
    const char suffix[] = ".display-save.tmp";
    size_t len = strlen(from);
    if (entered && release && len >= sizeof(suffix) - 1 &&
        strcmp(from + len - (sizeof(suffix) - 1), suffix) == 0) {
        int marker = open(entered, O_WRONLY | O_CREAT | O_CLOEXEC, 0600);
        if (marker >= 0) close(marker);
        while (access(release, F_OK) != 0) usleep(1000);
        if (fail && access(fail, F_OK) == 0) {
            errno = EIO;
            return -1;
        }
    }
    int (*real_renameat)(int, const char *, int, const char *) = dlsym(RTLD_NEXT, "renameat");
    return real_renameat(from_fd, from, to_fd, to);
}
