#include "../../src/scene_sector.h"

/* The replay uses the exact predicate called by the production node.c
 * wrapper, without linking the scene exports that the fixture records. */
bool rediwm_sector_validate(const struct rediwm_sector *s) {
  return rediwm_sector_valid(s);
}
