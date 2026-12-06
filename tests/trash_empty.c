#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#include "../src/platform/safe_fs.h"

int rediwm_trash_empty(const char *, rediwm_fs_cancel, void *);
static int cancel(void *context) { (void)context; return 1; }
static void make(int fd, const char *name) {
    int f = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(f >= 0);
    assert(close(f) == 0);
}
struct race { int info; int files; int fired; };
static int replace_metadata(void *context) {
    struct race *race = context;
    if (race->fired) return 0;
    struct stat st;
    if (fstatat(race->files, "victim", &st, AT_SYMLINK_NOFOLLOW) == 0)
        return 0;
    assert(errno == ENOENT);
    if (fstatat(race->info, "victim.trashinfo", &st, AT_SYMLINK_NOFOLLOW) < 0) {
        assert(errno == ENOENT);
        return 0;
    }
    race->fired = 1;
    assert(renameat(race->info, "victim.trashinfo",
                    race->info, "retained.trashinfo") == 0);
    make(race->info, "victim.trashinfo");
    return 0;
}
struct stop_state { int files; int count; };
static int stop_second(void *context) {
    struct stop_state *state = context;
    ++state->count;
    struct stat first, second;
    int first_exists = fstatat(state->files, "first", &first, AT_SYMLINK_NOFOLLOW) == 0;
    int second_exists = fstatat(state->files, "second", &second, AT_SYMLINK_NOFOLLOW) == 0;
    return first_exists != second_exists;
}
int main(void) {
    char path[] = "/tmp/rediwm-empty-XXXXXX";
    assert(mkdtemp(path));
    int root = open(path, O_RDONLY | O_DIRECTORY);
    assert(root >= 0);
    assert(mkdirat(root, "files", 0700) == 0);
    assert(mkdirat(root, "info", 0700) == 0);
    int files = openat(root, "files", O_RDONLY | O_DIRECTORY);
    int info = openat(root, "info", O_RDONLY | O_DIRECTORY);
    assert(files >= 0 && info >= 0);
    make(root, "outside");
    make(files, "item");
    make(info, "item.trashinfo");
    make(info, "unrelated.trashinfo");
    assert(symlinkat("../outside", files, "link") == 0);
    make(info, "link.trashinfo");
    assert(rediwm_trash_empty(path, cancel, NULL) == ECANCELED);
    assert(faccessat(files, "item", F_OK, 0) == 0);
    assert(faccessat(info, "item.trashinfo", F_OK, 0) == 0);
    assert(rediwm_trash_empty(path, NULL, NULL) == 0);
    assert(faccessat(files, "item", F_OK, 0) < 0 && errno == ENOENT);
    assert(faccessat(info, "item.trashinfo", F_OK, 0) < 0 && errno == ENOENT);
    struct stat st;
    assert(fstatat(files, "link", &st, AT_SYMLINK_NOFOLLOW) < 0 && errno == ENOENT);
    assert(faccessat(info, "link.trashinfo", F_OK, 0) < 0 && errno == ENOENT);
    assert(faccessat(root, "outside", F_OK, 0) == 0);
    assert(faccessat(info, "unrelated.trashinfo", F_OK, 0) == 0);
    assert(rediwm_trash_empty(path, NULL, NULL) == 0);
    /* A new same-name metadata publication must survive payload deletion. */
    make(files, "victim");
    make(info, "victim.trashinfo");
    struct race race = { .info = info, .files = files };
    assert(rediwm_trash_empty(path, replace_metadata, &race) == ESTALE);
    assert(race.fired >= 1);
    assert(faccessat(info, "victim.trashinfo", F_OK, 0) == 0);
    assert(faccessat(info, "retained.trashinfo", F_OK, 0) == 0);
    assert(faccessat(files, "victim", F_OK, 0) < 0 && errno == ENOENT);
    assert(unlinkat(info, "victim.trashinfo", 0) == 0);
    assert(unlinkat(info, "retained.trashinfo", 0) == 0);

    /* Cancellation after one entry preserves the remaining payload and info. */
    make(files, "first");
    make(files, "second");
    make(info, "first.trashinfo");
    make(info, "second.trashinfo");
    struct stop_state stop = { .files = files };
    assert(rediwm_trash_empty(path, stop_second, &stop) == ECANCELED);
    assert(stop.count >= 2);
    int first_left = faccessat(files, "first", F_OK, 0) == 0;
    int second_left = faccessat(files, "second", F_OK, 0) == 0;
    assert(first_left != second_left);
    assert((faccessat(info, "first.trashinfo", F_OK, 0) == 0) == first_left);
    assert((faccessat(info, "second.trashinfo", F_OK, 0) == 0) == second_left);
    assert(rediwm_trash_empty(path, NULL, NULL) == 0);

    assert(unlinkat(info, "unrelated.trashinfo", 0) == 0);
    assert(unlinkat(root, "outside", 0) == 0);
    close(files); close(info);
    assert(unlinkat(root, "files", AT_REMOVEDIR) == 0);
    assert(unlinkat(root, "info", AT_REMOVEDIR) == 0);
    close(root);
    assert(rmdir(path) == 0);
    puts("PASS: native Empty Trash, cancellation, metadata replacement, symlink containment and repeated emptying");
    return 0;
}
