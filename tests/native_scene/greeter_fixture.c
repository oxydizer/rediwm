// What only the login screen asks for: accounts' published looks, from a
// private directory in place of the system's, and displays that say who they are.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
