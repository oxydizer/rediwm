// Linked reference for src/switcher_sector_authority_test.zig. No wlroots,
// display server, GPU or captured pixels: use the actual scene distance.
#include "../src/scene_sector.h"
double switcher_sector_reference(double x, double y, const struct rediwm_sector *sector) {
    return rediwm_sd_sector(x, y, sector);
}
