// What only the login screen asks for: accounts' published looks, from a
// private directory in place of the system's, and displays that say who they are.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <xf86drmMode.h>

#define PUBLISHED "/var/lib/rediwm-appearance"

static int redirected(const char *name, const char *path, int flags, mode_t mode) {
  char private[4096];
  const char *root = getenv("REDIWM_TEST_APPEARANCE");
  if (!strncmp(path, PUBLISHED, strlen(PUBLISHED))) {
    // Never the host's, not even without a directory for this run.
    snprintf(private, sizeof private, "%s%s", root ? root : "/nonexistent", path + strlen(PUBLISHED));
    path = private;
  }
  int (*next)(const char *, int, ...) = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, name);
  return next(path, flags, mode);
}

#define OPEN(name) \
  int name(const char *path, int flags, ...) { \
    mode_t mode = 0; \
    if (__OPEN_NEEDS_MODE(flags)) { va_list args; va_start(args, flags); mode = va_arg(args, mode_t); va_end(args); } \
    return redirected(#name, path, flags, mode); \
  }
OPEN(open)
OPEN(open64)

// "Dell Inc.", "Fixture 1" or "Fixture 2", and no serial number.
drmModePropertyBlobRes *drmModeGetPropertyBlob(int fd, uint32_t id) {
  (void)fd;
  drmModePropertyBlobRes *blob = calloc(1, sizeof *blob);
  uint8_t *edid = blob->data = calloc(1, blob->length = 128);
  memcpy(edid, (uint8_t[]){0, 255, 255, 255, 255, 255, 255, 0, 0x10, 0xac}, 10);
  edid[18] = 1;
  edid[19] = 4;
  memcpy(edid + 54, (uint8_t[]){0, 0, 0, 0xfc, 0}, 5);
  snprintf((char *)edid + 59, 14, "Fixture %u\n", id);
  for (int i = 0; i < 127; i++) edid[127] -= edid[i];
  return blob;
}

// Memory that cannot be locked: "all", or requests of one size.
static int locked;
int mlock(const void *address, size_t size) {
  const char *refused = getenv("REDIWM_TEST_NO_MLOCK");
  if (refused && (!strcmp(refused, "all") ? size > 512 : size == (size_t)atoi(refused))) {
    errno = ENOMEM;
    return -1;
  }
  return ((int (*)(const void *, size_t))dlsym(RTLD_NEXT, "mlock"))(address, size) ? -1 : (locked = 1, 0);
}

// Accounts that exist nowhere: "name:uid name:uid".
static const char *accounts;
void setpwent(void) {
  accounts = getenv("REDIWM_TEST_ACCOUNTS");
  if (!accounts) ((void (*)(void))dlsym(RTLD_NEXT, "setpwent"))();
}
struct passwd *getpwent(void) {
  static char name[32];
  static struct passwd entry = {.pw_name = name, .pw_passwd = "x", .pw_gecos = "", .pw_dir = "/nonexistent", .pw_shell = "/bin/sh"};
  int used = 0;
  if (!accounts) return ((struct passwd *(*)(void))dlsym(RTLD_NEXT, "getpwent"))();
  if (sscanf(accounts, " %31[^:]:%u%n", name, &entry.pw_uid, &used) != 2) return NULL;
  accounts += used;
  return &entry;
}

// Memory that is not there: anonymous pages of one size, once something was
// locked. (Zig asks for these by this name; `mmap` is the simulated card's.)
void *mmap64(void *at, size_t size, int protection, int flags, int fd, off64_t offset) {
  const char *refused = getenv("REDIWM_TEST_NO_PAGES");
  if (locked && refused && flags & MAP_ANONYMOUS && size == (size_t)atoi(refused)) {
    errno = ENOMEM;
    return MAP_FAILED;
  }
  return ((void *(*)(void *, size_t, int, int, int, off64_t))dlsym(RTLD_NEXT, "mmap64"))(at, size, protection, flags, fd, offset);
}
