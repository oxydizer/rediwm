#pragma once
#include <stdbool.h>
#include <stdint.h>

struct seat;
enum { TOKEN_BYTES = 16, TOKEN_SLOTS = 32 };
struct activation_ring {
  struct {
    char name[TOKEN_BYTES * 2 + 1];
    uint64_t expires;
  } tokens[TOKEN_SLOTS];
  unsigned next;
};
struct activation {
  struct activation_ring granted, asking; /* those that may only ask for attention */
};

bool activation_init(struct seat *);
