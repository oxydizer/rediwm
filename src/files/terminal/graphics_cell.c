/* Which image, if any, a single cell shows. */
#include "graphics_internal.h"
#include "graphics_diacritics.h"

#include <string.h>

static int diacritic_index(uint32_t cp) {
    int lo = 0, hi = FT_ROW_DIACRITICS - 1;
    while (lo <= hi) {
        int mid = lo + (hi - lo) / 2;
        uint32_t v = ft_row_diacritics[mid];
        if (v == cp) return mid;
        if (v < cp) lo = mid + 1;
        else hi = mid - 1;
    }
    return -1;
}

static uint32_t color_low(const VTermColor *c) {
    if (VTERM_COLOR_IS_DEFAULT_FG(c)) return 0;
    if (VTERM_COLOR_IS_INDEXED(c)) return c->indexed.idx;
    if (VTERM_COLOR_IS_RGB(c)) return ((uint32_t)c->rgb.red << 16) | ((uint32_t)c->rgb.green << 8) | c->rgb.blue;
    return 0;
}

static bool cell_at(FT *t, int64_t line, int col, VTermScreenCell *cell) {
    if (!t->vt || col < 0 || col >= t->cols) return false;
    int count = t->history.count;
    if (line < t->line - count || line >= t->line + t->rows) return false;
    int pos = count + (int)(line - t->line);
    if (pos < count) return ft_screen_history_cell(t, pos, col, cell);
    return vterm_screen_get_cell(t->screen, (VTermPos){pos - count, col}, cell);
}

/* Omitted diacritics continue the placeholder to the left when the colour matches. */
static void placeholder_of(const VTermScreenCell *cell, const FT_PlaceholderPrev *prev, FT_PlaceholderPrev *next) {
    memset(next, 0, sizeof *next);
    if (!cell || cell->chars[0] != 0x10EEEEu) return;
    int idx[3], n = 0;
    for (int i = 1; i < VTERM_MAX_CHARS_PER_CELL && n < 3; i++) {
        if (!cell->chars[i]) break;
        int d = diacritic_index(cell->chars[i]);
        if (d < 0) break;
        idx[n++] = d;
    }
    uint32_t low = color_low(&cell->fg);
    bool same = prev && prev->valid && prev->low == low;
    int row = 0, col = 0;
    uint32_t msb = 0;
    if (n == 0) {
        if (same) {
            row = prev->row;
            col = prev->col + 1;
            msb = prev->msb;
        }
    } else if (n == 1) {
        row = idx[0];
        if (same && prev->row == row) {
            col = prev->col + 1;
            msb = prev->msb;
        }
    } else if (n == 2) {
        row = idx[0];
        col = idx[1];
        if (same && prev->row == row && prev->col + 1 == col) msb = prev->msb;
    } else {
        row = idx[0];
        col = idx[1];
        msb = (uint32_t)idx[2];
    }
    next->valid = 1;
    next->row = row;
    next->col = col;
    next->low = low;
    next->msb = msb;
}

static bool fill_cell(const struct place *p, int tile_col, int tile_row, bool above, FT_ImageCell *out) {
    if (tile_col < 0 || tile_row < 0 || tile_col >= p->columns || tile_row >= p->rows) return false;
    *out = (FT_ImageCell){
        .pixels = p->image->pixels,
        .width = p->image->w,
        .height = p->image->h,
        .src_x = p->sx,
        .src_y = p->sy,
        .src_w = p->sw,
        .src_h = p->sh,
        .tile_col = tile_col,
        .tile_row = tile_row,
        .columns = p->columns,
        .rows = p->rows,
        .offset_x = p->ox,
        .offset_y = p->oy,
        .fit = p->fit,
        .above = above,
    };
    return true;
}

bool ft_image_cell(FT *t, int row, int col, const FT_PlaceholderPrev *prev, FT_PlaceholderPrev *next, FT_ImageCell *out) {
    if (next) memset(next, 0, sizeof *next);
    struct ft_graphics *g = t ? t->graphics : NULL;
    if (!g || !g->nplaces || !out) return false;
    ft_graphics_prune(t);
    int64_t line = t->line - t->offset + row;
    VTermScreenCell cell;
    bool have = cell_at(t, line, col, &cell);
    if (next && have) placeholder_of(&cell, prev, next);
    if (have && cell.chars[0] == 0x10EEEEu && next && next->valid) {
        uint32_t id = (next->msb << 24) | next->low;
        for (struct place *p = g->places; p; p = p->next) {
            if (!p->virtual || p->image->id != id) continue;
            return fill_cell(p, next->col, next->row, true, out);
        }
    }
    struct place *best = NULL;
    for (struct place *p = g->places; p; p = p->next) {
        if (!hits_cell(p, line, col) || p->alternate != t->alternate) continue;
        if (!best || p->z > best->z || (p->z == best->z && p->image->id >= best->image->id)) best = p;
    }
    if (!best) return false;
    return fill_cell(best, col - best->anchor_col, (int)(line - best->anchor_line), best->z >= 0, out);
}
