/* Shared by the kitty graphics parts. Not a public header. */
#ifndef REDIWM_FILES_TERMINAL_GRAPHICS_INTERNAL_H
#define REDIWM_FILES_TERMINAL_GRAPHICS_INTERNAL_H

#include "engine_internal.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    BUDGET_DEFAULT = 32 * 1024 * 1024,
    MAX_EDGE = 4096,
    MAX_PLACES = 1024,
    MAX_IMAGES = 256,
    CONTROL_MAX = 2048,
    ERR_OK = 0,
    ERR_INVAL = 1,
    ERR_NOENT = 2,
    ERR_NOMEM = 3,
    ERR_NOTSUP = 4
};

struct image {
    struct image *next;
    uint32_t *pixels;
    size_t bytes;
    uint32_t id;
    uint64_t seq;
    int w, h;
};

struct place {
    struct place *next;
    struct image *image;
    int64_t anchor_line;
    int anchor_col, columns, rows;
    int sx, sy, sw, sh;
    int ox, oy, z;
    uint32_t pid;
    bool virtual, alternate, fit;
};

struct cmd {
    bool has_a, has_f, has_t, has_s, has_v, has_i, has_p, has_m, has_o, has_q;
    bool has_c, has_r, has_C, has_U, has_x, has_y, has_w, has_h, has_X, has_Y, has_z, has_d, has_e;
    bool has_I, has_P, has_Q;
    char action, medium, compression, del, feature;
    int quiet, more, format, cursor_policy, unicode;
    int columns, rows, src_x, src_y, ox, oy, z;
    uint32_t src_w, src_h;
    uint32_t id, pid;
    int64_t width, height;
};

struct buf {
    uint8_t *data;
    size_t len, cap;
};

struct ft_graphics {
    size_t used, budget;
    uint64_t seq;
    int nimages, nplaces;
    struct image *images, *keep;
    struct place *places;
    struct {
        bool open;
        struct cmd cmd;
        struct buf data;
    } xfer;
    struct {
        int phase;
        char control[CONTROL_MAX];
        size_t control_len;
        struct buf data;
        char quad[4];
        int quad_len;
        bool padded;
    } apc;
};

static inline int cell_px_w(const FT *t) { return t->cell_px_w > 0 ? t->cell_px_w : 8; }
static inline int cell_px_h(const FT *t) { return t->cell_px_h > 0 ? t->cell_px_h : 16; }

static inline bool hits_cell(const struct place *p, int64_t line, int col) {
    if (p->virtual) return false;
    return line >= p->anchor_line && line < p->anchor_line + p->rows &&
        col >= p->anchor_col && col < p->anchor_col + p->columns;
}

bool gfx_fits(const struct ft_graphics *g, size_t extra);
void gfx_release_bytes(struct ft_graphics *g, size_t n);
int gfx_reserve(struct ft_graphics *g, struct buf *b, size_t need);
void gfx_make_room(struct ft_graphics *g, size_t extra);
/* Decode a finished payload into an image that is not on the list yet. */
int gfx_decode(struct ft_graphics *g, const struct cmd *c, const uint8_t *src, size_t n, struct image **out);
int gfx_b64_append(struct ft_graphics *g, const char *s, size_t n, bool final);

#endif
