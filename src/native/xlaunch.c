// Optional rootless Xwayland owned by the native desktop. Xwayland
// allocates a free display and listens only on local transports.
#define _GNU_SOURCE
#include <X11/Xauth.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "desktop.h"

enum { XWM_FD = XSERVER_WAYLAND_FD + 1, DISPLAY_FD, FIRST_SPARE };

void desktop_close_authority(struct xserver_launch *launch) {
  if (!launch->authority) return;
  unlink(launch->authority);
  free(launch->authority);
  launch->authority = NULL;
}

static bool write_authority(struct xserver_launch *launch, const unsigned char *cookie) {
  char hostname[256];
  if (gethostname(hostname, sizeof hostname) < 0) return false;
  hostname[sizeof hostname - 1] = 0;
  // run_server verified ownership and mode and set a private umask.
  char *path = NULL;
  if (asprintf(&path, "%s/native-xauth-XXXXXX", getenv("XDG_RUNTIME_DIR")) < 0) return false;
  int fd = mkostemp(path, O_CLOEXEC);
  if (fd < 0) { free(path); return false; }
  launch->authority = path;
  FILE *file = fdopen(fd, "wb");
  if (!file) { close(fd); return false; }
  setbuf(file, NULL);
  char protocol[] = "MIT-MAGIC-COOKIE-1";
  Xauth record = {.family = FamilyLocal, .address_length = strlen(hostname), .address = hostname,
      .name_length = sizeof protocol - 1, .name = protocol, .data_length = XSERVER_COOKIE_SIZE,
      .data = (char *)cookie};
  bool written = XauWriteAuth(file, &record);
  return fclose(file) == 0 && written;
}

// Limit matching to the allocated local display before publishing the path.
bool desktop_scope_authority(struct xserver_launch *launch, const char *number) {
  int fd = open(launch->authority, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) return false;
  FILE *file = fdopen(fd, "r+b");
  if (!file) { close(fd); return false; }
  setbuf(file, NULL);
  Xauth *record = XauReadAuth(file);
  bool ok = false;
  if (record) {
    if (!record->number_length && record->data_length == XSERVER_COOKIE_SIZE && fseek(file, 0, SEEK_SET) == 0) {
      Xauth scoped = *record;
      scoped.number = (char *)number;
      scoped.number_length = strlen(number);
      ok = XauWriteAuth(file, &scoped);
    }
    XauDisposeAuth(record);
  }
  return fclose(file) == 0 && ok;
}

static int inherit(posix_spawn_file_actions_t *actions, int *fd, int destination) {
  if (*fd < FIRST_SPARE) {
    int replacement = fcntl(*fd, F_DUPFD_CLOEXEC, FIRST_SPARE);
    if (replacement < 0) return errno;
    close(*fd);
    *fd = replacement;
  }
  return posix_spawn_file_actions_adddup2(actions, *fd, destination);
}

int desktop_spawn_xserver(struct xserver_launch *launch, const unsigned char *cookie, char *const envp[]) {
  int wayland[2] = {-1, -1}, wm[2] = {-1, -1}, ready[2] = {-1, -1};
  posix_spawn_file_actions_t actions;
  posix_spawnattr_t attributes;
  pid_t pid = -1;
  if (!write_authority(launch, cookie) ||
      socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, wayland) ||
      socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, wm) || pipe2(ready, O_CLOEXEC) ||
      posix_spawn_file_actions_init(&actions)) goto done;
  if (inherit(&actions, &wayland[1], XSERVER_WAYLAND_FD) || inherit(&actions, &wm[1], XWM_FD) ||
      inherit(&actions, &ready[1], DISPLAY_FD) || posix_spawnattr_init(&attributes)) goto actions_done;
  sigset_t mask, defaults;
  sigemptyset(&mask);
  sigemptyset(&defaults);
  sigaddset(&defaults, SIGPIPE);
  if (posix_spawnattr_setsigmask(&attributes, &mask) || posix_spawnattr_setsigdefault(&attributes, &defaults) ||
      posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)) goto attributes_done;
  char wm_fd[16], display_fd[16];
  snprintf(wm_fd, sizeof wm_fd, "%d", XWM_FD);
  snprintf(display_fd, sizeof display_fd, "%d", DISPLAY_FD);
  // Keep indirect contexts disabled even when enabling direct rendering.
  char *argv[] = {"Xwayland", "-rootless", launch->glamor ? "-glamor" : "-shm",
                  launch->glamor ? "gl" : "-extension", launch->glamor ? "-iglx" : "GLX",
                  "-nolisten", "tcp", "-noreset",
                  "-auth", launch->authority, "-wm", wm_fd, "-displayfd", display_fd, NULL};
  int error = posix_spawnp(&pid, argv[0], &actions, &attributes, argv, envp);
  if (error) {
    fprintf(stderr, "cannot start Xwayland: %s\n", strerror(error));
    pid = -1;
  }
attributes_done:
  posix_spawnattr_destroy(&attributes);
actions_done:
  posix_spawn_file_actions_destroy(&actions);
done:
  if (wayland[1] >= 0) close(wayland[1]);
  if (wm[1] >= 0) close(wm[1]);
  if (ready[1] >= 0) close(ready[1]);
  if (pid < 0) {
    if (wayland[0] >= 0) close(wayland[0]);
    if (wm[0] >= 0) close(wm[0]);
    if (ready[0] >= 0) close(ready[0]);
    desktop_close_authority(launch);
    return -1;
  }
  launch->wayland = wayland[0];
  launch->wm = wm[0];
  launch->ready = ready[0];
  return pid;
}
