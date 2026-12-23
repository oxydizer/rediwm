// Stand-in for Xwayland in the descriptor/authority fixture. Inspect our own
// inherited descriptors directly, before any shell or helper can open more.
// Test-only; never installed or connected to a real display.
#define _POSIX_C_SOURCE 200809L
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int report_signals(void) {
    FILE *status = fopen("/proc/self/status", "r");
    if (!status) return 1;
    char line[512];
    unsigned found = 0;
    while (fgets(line, sizeof(line), status)) {
        const char *label = NULL;
        if (strncmp(line, "SigBlk:", 7) == 0) label = "blocked";
        if (strncmp(line, "SigIgn:", 7) == 0) label = "ignored";
        if (!label) continue;
        char *mask = line + 7;
        mask += strspn(mask, " \t");
        mask[strcspn(mask, "\r\n")] = '\0';
        if (dprintf(3, "%s %s\n", label, mask) < 0) {
            fclose(status);
            return 1;
        }
        found++;
    }
    return fclose(status) != 0 || found != 2;
}

static int report_fds(void) {
    DIR *dir = opendir("/proc/self/fd");
    if (!dir) return 1;
    const int enumeration_fd = dirfd(dir);
    for (int fd = 3; fd <= 5; fd++) {
        struct stat info;
        if (fstat(fd, &info) != 0) {
            closedir(dir);
            return 1;
        }
        const char *kind = S_ISSOCK(info.st_mode) ? "socket" :
                           S_ISFIFO(info.st_mode) ? "pipe" : "other";
        if (dprintf(3, "open %d %s\n", fd, kind) < 0) {
            closedir(dir);
            return 1;
        }
    }
    int status = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) {
            if (errno != 0) status = 1;
            break;
        }
        char *end = NULL;
        long fd = strtol(entry->d_name, &end, 10);
        if (end == entry->d_name || *end || fd < 6 || fd == enumeration_fd) continue;
        if (dprintf(3, "leaked %ld\n", fd) < 0) {
            status = 1;
            break;
        }
    }
    return closedir(dir) != 0 || status != 0;
}

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++)
        if (dprintf(3, "%s\n", argv[i]) < 0) return 1;
    const char *env = getenv("FIXTURE");
    if (dprintf(3, "environment %s\n", env ? env : "") < 0) return 1;
    if (report_signals() || report_fds()) return 1;
    return write(4, "wm", 2) != 2 || write(5, "42\n", 3) != 3;
}
