#pragma once
#include <stdbool.h>
#include <stdint.h>

struct seat;
enum { TOKEN_BYTES = 16, TOKEN_SLOTS = 32 };
struct activation {
  struct {
    char name[TOKEN_BYTES * 2 + 1];
    uint64_t expires;
  } tokens[TOKEN_SLOTS];
  unsigned next;
};

bool activation_init(struct seat *);
