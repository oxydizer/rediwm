#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int rediwm_trash_intent_write(int, const char *);
int rediwm_trash_intent_read(int, char [256]);
int rediwm_trash_intent_clear(int, const char *);

static void malformed(int dir, const char *bytes, size_t len) {
    int fd = openat(dir, "intent", O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    assert(write(fd, bytes, len) == (ssize_t)len);
    assert(close(fd) == 0);
    char out[256] = "unchanged";
    assert(rediwm_trash_intent_read(dir, out) == EINVAL);
    assert(!strcmp(out, "unchanged"));
    assert(unlinkat(dir, "intent", 0) == 0);
}

int main(void) {
    char path[] = "/tmp/rediwm-trash-intent-XXXXXX";
    assert(mkdtemp(path));
    int dir = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    assert(dir >= 0);
    char out[256];
    assert(rediwm_trash_intent_write(dir, "../outside") == EINVAL);
    assert(rediwm_trash_intent_write(dir, ".") == EINVAL);
    assert(rediwm_trash_intent_write(dir, "item\nname") == 0);
    assert(rediwm_trash_intent_write(dir, "replacement") == EEXIST);
    assert(rediwm_trash_intent_read(dir, out) == 0);
    assert(!strcmp(out, "item\nname"));
    assert(rediwm_trash_intent_clear(dir, "replacement") == ESTALE);
    assert(rediwm_trash_intent_read(dir, out) == 0);
    assert(linkat(dir, "intent", dir, "alias", 0) == 0);
    assert(rediwm_trash_intent_read(dir, out) == EINVAL);
    assert(rediwm_trash_intent_clear(dir, "item\nname") == EINVAL);
    assert(unlinkat(dir, "alias", 0) == 0);
    assert(fchmodat(dir, "intent", 0644, 0) == 0);
    assert(rediwm_trash_intent_read(dir, out) == EINVAL);
    assert(unlinkat(dir, "intent", 0) == 0);
    assert(rediwm_trash_intent_write(dir, "finished") == 0);
    assert(rediwm_trash_intent_clear(dir, "finished") == 0);
    assert(rediwm_trash_intent_read(dir, out) == ENOENT);
    malformed(dir, "missing terminator", 18);
    malformed(dir, "a\0b", 4);
    malformed(dir, "../escape", sizeof "../escape");
    char long_name[257];
    memset(long_name, 'a', sizeof long_name);
    long_name[256] = 0;
    malformed(dir, long_name, sizeof long_name);
    assert(symlinkat("/nonexistent", dir, "intent") == 0);
    assert(rediwm_trash_intent_read(dir, out) == ELOOP);
    assert(unlinkat(dir, "intent", 0) == 0);
    assert(mkfifoat(dir, "intent", 0600) == 0);
    assert(rediwm_trash_intent_read(dir, out) == EINVAL);
    assert(unlinkat(dir, "intent", 0) == 0);
    assert(close(dir) == 0);
    assert(rmdir(path) == 0);
    puts("PASS: persistent intent validation and exclusive creation");
}
