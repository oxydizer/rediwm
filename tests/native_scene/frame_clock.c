// The compositor's own monotonic clock, held by a test: with REDIWM_TEST_CLOCK
// it reads the nanoseconds in that file while they are not 0. Only the program
// itself sees it. libwayland's and libinput's timers run on as ever.
#define _GNU_SOURCE
#include <assert.h>
#include <dlfcn.h>
#include <elf.h>
#include <fcntl.h>
#include <link.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static const _Atomic int64_t *held;
static uintptr_t first, last;
static int (*real)(clockid_t, struct timespec *);

static int program(struct dl_phdr_info *info, size_t size, void *data) {
  (void)size, (void)data;
  for (unsigned i = 0; i < info->dlpi_phnum; i++) {
    const ElfW(Phdr) *part = &info->dlpi_phdr[i];
    if (part->p_type != PT_LOAD || !(part->p_flags & PF_X)) continue;
    first = info->dlpi_addr + part->p_vaddr;
    last = first + part->p_memsz;
  }
  return 1; // the first one is the program
}

__attribute__((constructor)) static void start(void) {
  const char *path = getenv("REDIWM_TEST_CLOCK");
  real = dlsym(RTLD_NEXT, "clock_gettime");
  assert(real);
  if (!path) return;
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return; // a helper program that may not read it
  void *page = mmap(NULL, sizeof *held, PROT_READ, MAP_SHARED, fd, 0);
  close(fd);
  assert(page != MAP_FAILED);
  dl_iterate_phdr(program, NULL);
  held = page;
}

int clock_gettime(clockid_t clock, struct timespec *out) {
  uintptr_t caller = (uintptr_t)__builtin_return_address(0);
  int64_t now = held && clock == CLOCK_MONOTONIC && caller >= first && caller < last ? *held : 0;
  if (!now) return (real ? real : (int (*)(clockid_t, struct timespec *))dlsym(RTLD_NEXT, "clock_gettime"))(clock, out);
  *out = (struct timespec){now / 1000000000, now % 1000000000};
  return 0;
}
