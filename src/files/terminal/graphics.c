/* Kitty graphics protocol (APC), a bounded subset.
 *
 * Images are stored by id. A placement borrows an image; the pixels stay
 * while any placement still points at them, including one scrolled into
 * history or a virtual placement behind U+10EEEE. An uppercase delete frees
 * the pixels only when nothing else still references them. A lowercase delete
 * keeps them, so a later a=p can show the same upload again.
 *
 * The byte budget counts decoded pixels, an in-progress payload and any
 * decompression buffer at the same time. A transfer that would pass the
 * budget, or a PNG whose header asks for too many pixels, is rejected and
 * every buffer from that transfer is released.
 */
#include "engine_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void ft_vterm_image_cursor(VTermState *state, int right, int down);

#include "graphics_internal.h"

bool gfx_fits(const struct ft_graphics *g, size_t extra) {
    return extra <= g->budget && g->used <= g->budget - extra;
}

void gfx_release_bytes(struct ft_graphics *g, size_t n) {
    g->used = n > g->used ? 0 : g->used - n;
}

static void free_buf(struct ft_graphics *g, struct buf *b) {
    free(b->data);
    b->data = NULL;
    gfx_release_bytes(g, b->cap);
    b->len = 0;
    b->cap = 0;
}

static bool referenced(const struct ft_graphics *g, const struct image *img) {
    for (const struct place *p = g->places; p; p = p->next)
        if (p->image == img) return true;
    return false;
}

static void release_image(struct ft_graphics *g, struct image *img) {
    gfx_release_bytes(g, img->bytes);
    free(img->pixels);
    free(img);
}

static void destroy_image(struct ft_graphics *g, struct image *img) {
    struct image **link = &g->images;
    while (*link && *link != img) link = &(*link)->next;
    if (*link) {
        *link = img->next;
        g->nimages--;
    }
    release_image(g, img);
}

static struct image *oldest_unreferenced(struct ft_graphics *g) {
    struct image *best = NULL;
    for (struct image *img = g->images; img; img = img->next) {
        if (img == g->keep || referenced(g, img)) continue;
        if (!best || img->seq < best->seq) best = img;
    }
    return best;
}

void gfx_make_room(struct ft_graphics *g, size_t extra) {
    while (!gfx_fits(g, extra)) {
        struct image *victim = oldest_unreferenced(g);
        if (!victim) return;
        destroy_image(g, victim);
    }
}

int gfx_reserve(struct ft_graphics *g, struct buf *b, size_t need) {
    if (need <= b->cap) return ERR_OK;
    size_t ncap = b->cap ? b->cap * 2 : 64;
    if (ncap < b->cap || ncap < need) ncap = need;
    size_t extra = ncap - b->cap;
    if (!gfx_fits(g, extra)) {
        gfx_make_room(g, extra);
        if (!gfx_fits(g, extra)) {
            ncap = need;
            extra = ncap - b->cap;
            gfx_make_room(g, extra);
            if (!gfx_fits(g, extra)) return ERR_NOMEM;
        }
    }
    uint8_t *next = realloc(b->data, ncap);
    if (!next) return ERR_NOMEM;
    g->used += extra;
    b->data = next;
    b->cap = ncap;
    return ERR_OK;
}

static struct ft_graphics *ensure(FT *t) {
    if (t->graphics) return t->graphics;
    struct ft_graphics *g = calloc(1, sizeof *g);
    if (!g) return NULL;
    g->budget = BUDGET_DEFAULT;
    t->graphics = g;
    return g;
}

static void drop_place(struct ft_graphics *g, struct place *target, bool free_data) {
    struct place **link = &g->places;
    while (*link && *link != target) link = &(*link)->next;
    if (!*link) return;
    struct image *img = target->image;
    *link = target->next;
    free(target);
    g->nplaces--;
    if (!referenced(g, img) && (free_data || img->id == 0)) destroy_image(g, img);
}

static void abort_xfer(struct ft_graphics *g) {
    free_buf(g, &g->xfer.data);
    g->xfer.open = false;
}

static void abort_command(struct ft_graphics *g) {
    abort_xfer(g);
    free_buf(g, &g->apc.data);
    g->apc.quad_len = 0;
    g->apc.padded = false;
    g->apc.control_len = 0;
    g->apc.phase = 0;
}

void ft_graphics_prune(FT *t) {
    struct ft_graphics *g = t ? t->graphics : NULL;
    if (!g) return;
    int64_t oldest = t->line - t->history.count;
    struct place *p = g->places;
    while (p) {
        struct place *next = p->next;
        if (!p->virtual && p->anchor_line + p->rows <= oldest) drop_place(g, p, false);
        p = next;
    }
}

void ft_graphics_clear_screen(void *terminal) {
    FT *t = terminal;
    struct ft_graphics *g = t ? t->graphics : NULL;
    if (!g) return;
    int64_t first = t->line, last = t->line + t->rows;
    struct place *p = g->places;
    while (p) {
        struct place *next = p->next;
        bool visible = !p->virtual && p->alternate == t->alternate &&
            p->anchor_line < last && p->anchor_line + p->rows > first;
        if (visible) drop_place(g, p, true);
        p = next;
    }
}

void ft_graphics_set_alt(FT *t, bool alternate) {
    (void)alternate;
    struct ft_graphics *g = t ? t->graphics : NULL;
    if (!g) return;
    struct place *p = g->places;
    while (p) {
        struct place *next = p->next;
        if (p->alternate && !p->virtual) drop_place(g, p, true);
        p = next;
    }
}

void ft_graphics_free(FT *t) {
    struct ft_graphics *g = t ? t->graphics : NULL;
    if (!g) return;
    while (g->places) drop_place(g, g->places, true);
    while (g->images) destroy_image(g, g->images);
    free_buf(g, &g->xfer.data);
    free_buf(g, &g->apc.data);
    free(g);
    t->graphics = NULL;
}

static const char *err_text(int err) {
    if (err == ERR_OK) return "OK";
    if (err == ERR_NOENT) return "ENOENT";
    if (err == ERR_NOMEM) return "ENOMEM";
    if (err == ERR_NOTSUP) return "ENOTSUP";
    return "EINVAL";
}

static void reply(FT *t, const struct cmd *c, int err, const char *extra) {
    if (c->quiet >= 2) return;
    if (c->quiet == 1 && err == ERR_OK) return;
    char buf[192];
    int n = snprintf(buf, sizeof buf, "\033_Gi=%u%s;%s\033\\", c->id, extra ? extra : "", err_text(err));
    if (n > 0 && (size_t)n < sizeof buf) ft_reply(t, buf, (size_t)n);
}

static int parse_i64(const char *s, size_t n, int64_t *out) {
    if (!n || n > 20) return -1;
    size_t i = 0;
    int neg = 0;
    if (s[0] == '-') {
        neg = 1;
        i++;
        if (i == n) return -1;
    }
    int64_t v = 0;
    for (; i < n; i++) {
        if (s[i] < '0' || s[i] > '9') return -1;
        if (v > (INT64_MAX - (s[i] - '0')) / 10) return -1;
        v = v * 10 + (s[i] - '0');
    }
    *out = neg ? -v : v;
    return 0;
}

static int set_key(struct cmd *c, char key, const char *val, size_t n) {
    int64_t num = 0;
    switch (key) {
    case 'a':
        if (n != 1) return -1;
        c->has_a = true;
        c->action = val[0];
        return 0;
    case 't':
        if (n != 1) return -1;
        c->has_t = true;
        c->medium = val[0];
        return 0;
    case 'o':
        if (n != 1) return -1;
        c->has_o = true;
        c->compression = val[0];
        return 0;
    case 'd':
        if (n != 1) return -1;
        c->has_d = true;
        c->del = val[0];
        return 0;
    case 'e':
        if (n != 1) return -1;
        c->has_e = true;
        c->feature = val[0];
        return 0;
    case 'q':
    case 'm':
    case 'f':
    case 's':
    case 'v':
    case 'c':
    case 'r':
    case 'C':
    case 'U':
    case 'x':
    case 'y':
    case 'w':
    case 'h':
    case 'X':
    case 'Y':
    case 'z':
    case 'i':
    case 'p':
    case 'I':
    case 'P':
    case 'Q':
        if (parse_i64(val, n, &num)) return -1;
        break;
    default:
        return 0;
    }
    switch (key) {
    case 'q':
        if (num < 0 || num > 2) return -1;
        c->has_q = true;
        c->quiet = (int)num;
        break;
    case 'm':
        if (num < 0 || num > 1) return -1;
        c->has_m = true;
        c->more = (int)num;
        break;
    case 'f':
        if (num < 0 || num > INT32_MAX) return -1;
        c->has_f = true;
        c->format = (int)num;
        break;
    case 's':
        c->has_s = true;
        c->width = num;
        break;
    case 'v':
        c->has_v = true;
        c->height = num;
        break;
    case 'c':
        if (num < 1 || num > 4096) return -1;
        c->has_c = true;
        c->columns = (int)num;
        break;
    case 'r':
        if (num < 1 || num > 4096) return -1;
        c->has_r = true;
        c->rows = (int)num;
        break;
    case 'C':
        if (num < 0 || num > 1) return -1;
        c->has_C = true;
        c->cursor_policy = (int)num;
        break;
    case 'U':
        if (num < 0 || num > 1) return -1;
        c->has_U = true;
        c->unicode = (int)num;
        break;
    case 'x':
        if (num < 0 || num > INT32_MAX) return -1;
        c->has_x = true;
        c->src_x = (int)num;
        break;
    case 'y':
        if (num < 0 || num > INT32_MAX) return -1;
        c->has_y = true;
        c->src_y = (int)num;
        break;
    case 'w':
        if (num < 1 || num > UINT32_MAX) return -1;
        c->has_w = true;
        c->src_w = (uint32_t)num;
        break;
    case 'h':
        if (num < 1 || num > UINT32_MAX) return -1;
        c->has_h = true;
        c->src_h = (uint32_t)num;
        break;
    case 'X':
        if (num < 0 || num > INT32_MAX) return -1;
        c->has_X = true;
        c->ox = (int)num;
        break;
    case 'Y':
        if (num < 0 || num > INT32_MAX) return -1;
        c->has_Y = true;
        c->oy = (int)num;
        break;
    case 'z':
        if (num < INT32_MIN || num > INT32_MAX) return -1;
        c->has_z = true;
        c->z = (int)num;
        break;
    case 'i':
        if (num < 0 || num > UINT32_MAX) return -1;
        c->has_i = true;
        c->id = (uint32_t)num;
        break;
    case 'p':
        if (num < 0 || num > UINT32_MAX) return -1;
        c->has_p = true;
        c->pid = (uint32_t)num;
        break;
    case 'I':
        c->has_I = true;
        break;
    case 'P':
        c->has_P = true;
        break;
    case 'Q':
        c->has_Q = true;
        break;
    default:
        break;
    }
    return 0;
}

static int parse_control(const char *s, size_t n, struct cmd *c) {
    memset(c, 0, sizeof *c);
    c->format = -1;
    size_t i = 0;
    if (!n || s[0] != 'G') return ERR_INVAL;
    i = 1;
    while (i < n) {
        if (s[i] == ',') {
            i++;
            continue;
        }
        if (i + 1 >= n || s[i + 1] != '=') return ERR_INVAL;
        char key = s[i];
        i += 2;
        size_t start = i;
        while (i < n && s[i] != ',') i++;
        if (set_key(c, key, s + start, i - start)) return ERR_INVAL;
    }
    return ERR_OK;
}

static bool continuation(const struct ft_graphics *g, const struct cmd *c) {
    if (!g->xfer.open || c->has_a || c->has_f || c->has_t || c->has_s || c->has_v || c->has_i || c->has_p)
        return false;
    if (c->has_o || c->has_c || c->has_r || c->has_U || c->has_d || c->has_e || c->has_C) return false;
    if (c->has_x || c->has_y || c->has_w || c->has_h || c->has_X || c->has_Y || c->has_z) return false;
    if (c->has_I || c->has_P || c->has_Q) return false;
    return true;
}

static struct image *find_image(struct ft_graphics *g, uint32_t id) {
    if (!id) return NULL;
    for (struct image *img = g->images; img; img = img->next)
        if (img->id == id) return img;
    return NULL;
}

static int adopt(struct ft_graphics *g, struct image *img) {
    while (g->nimages >= MAX_IMAGES) {
        struct image *victim = oldest_unreferenced(g);
        if (!victim) {
            release_image(g, img);
            return ERR_NOMEM;
        }
        destroy_image(g, victim);
    }
    img->next = g->images;
    g->images = img;
    g->nimages++;
    g->keep = img;
    return ERR_OK;
}

static int load_image(struct ft_graphics *g, const struct cmd *c, const uint8_t *src, size_t n, bool store, struct image **out) {
    int err = gfx_decode(g, c, src, n, out);
    if (err) return err;
    (*out)->id = c->id;
    if (!store) return ERR_OK;
    err = adopt(g, *out);
    if (err) *out = NULL;
    return err;
}

static int create_place(FT *t, struct ft_graphics *g, struct image *img, const struct cmd *c, bool virtual_place) {
    if (g->nplaces >= MAX_PLACES) return ERR_NOMEM;
    int sx = c->has_x ? c->src_x : 0;
    int sy = c->has_y ? c->src_y : 0;
    if (sx >= img->w || sy >= img->h) return ERR_INVAL;
    int sw = img->w - sx, sh = img->h - sy;
    if (c->has_w && c->src_w < (uint32_t)sw) sw = (int)c->src_w;
    if (c->has_h && c->src_h < (uint32_t)sh) sh = (int)c->src_h;
    int cw = cell_px_w(t), ch = cell_px_h(t);
    int ox = c->ox < cw ? c->ox : cw - 1;
    int oy = c->oy < ch ? c->oy : ch - 1;
    int64_t columns, rows;
    bool fit = c->has_c || c->has_r;
    int remain = t->cols - t->cursor.col;
    if (remain < 1) remain = 1;
    if (c->has_c && c->has_r) {
        columns = c->columns;
        rows = c->rows;
    } else if (c->has_c) {
        columns = c->columns;
        rows = (sh * columns * cw + (int64_t)sw * ch - 1) / ((int64_t)sw * ch);
    } else if (c->has_r) {
        rows = c->rows;
        columns = (sw * rows * ch + (int64_t)sh * cw - 1) / ((int64_t)sh * cw);
    } else {
        columns = (sw + ox + cw - 1) / cw;
        rows = (sh + oy + ch - 1) / ch;
        if (columns > remain) columns = remain;
    }
    if (columns > 4096 || rows > 4096) return ERR_INVAL;
    struct place *p = calloc(1, sizeof *p);
    if (!p) return ERR_NOMEM;
    if (img->id && c->pid) {
        struct place *old = g->places;
        while (old) {
            struct place *next = old->next;
            if (old->image == img && old->pid == c->pid) drop_place(g, old, false);
            old = next;
        }
    }
    p->image = img;
    p->virtual = virtual_place;
    p->alternate = t->alternate;
    p->anchor_line = t->line + t->cursor.row;
    p->anchor_col = t->cursor.col;
    p->columns = (int)columns;
    p->rows = (int)rows;
    p->sx = sx;
    p->sy = sy;
    p->sw = sw;
    p->sh = sh;
    p->fit = fit;
    p->z = c->has_z ? c->z : 0;
    p->pid = c->pid;
    p->ox = ox;
    p->oy = oy;
    p->next = g->places;
    g->places = p;
    g->nplaces++;
    if (!virtual_place) {
        if (!c->cursor_policy && t->state) ft_vterm_image_cursor(t->state, p->columns, p->rows);
        ft_mark_rows(t, 0, t->rows);
    }
    return ERR_OK;
}

static bool on_screen(const FT *t, const struct place *p) {
    if (p->virtual || p->alternate != t->alternate) return false;
    int64_t first = t->line, last = t->line + t->rows;
    return p->anchor_line < last && p->anchor_line + p->rows > first;
}


static int delete_cmd(FT *t, struct ft_graphics *g, const struct cmd *c) {
    /* The current APC payload is still owned by the caller. Drop only the
     * upload that this delete supersedes. */
    abort_xfer(g);
    char which = c->has_d ? c->del : 'a';
    bool upper = which >= 'A' && which <= 'Z';
    char kind = (char)(which | 32);
    if (kind == 'f' || kind == 'n') return ERR_NOTSUP;
    if (kind != 'a' && kind != 'i' && kind != 'c' && kind != 'p' && kind != 'x' && kind != 'y' && kind != 'z' && kind != 'q' && kind != 'r')
        return ERR_INVAL;
    if (kind == 'i' && !c->has_i) return ERR_INVAL;
    if ((kind == 'p' || kind == 'q' || kind == 'r') && (!c->has_x || !c->has_y || c->src_x < 1 || c->src_y < 1)) return ERR_INVAL;
    if (kind == 'q' && !c->has_z) return ERR_INVAL;
    if (kind == 'x' && (!c->has_x || c->src_x < 1)) return ERR_INVAL;
    if (kind == 'y' && (!c->has_y || c->src_y < 1)) return ERR_INVAL;
    struct place *p = g->places;
    while (p) {
        struct place *next = p->next;
        bool drop = false;
        switch (kind) {
        case 'a':
            drop = on_screen(t, p);
            break;
        case 'i':
            drop = p->image->id == c->id && (!c->has_p || p->pid == c->pid);
            break;
        case 'c':
            drop = hits_cell(p, t->line + t->cursor.row, t->cursor.col);
            break;
        case 'p':
            drop = hits_cell(p, t->line + (c->src_y - 1), c->src_x - 1);
            break;
        case 'x':
            drop = !p->virtual && c->src_x - 1 >= p->anchor_col && c->src_x - 1 < p->anchor_col + p->columns;
            break;
        case 'y':
            drop = !p->virtual && t->line + (c->src_y - 1) >= p->anchor_line &&
                t->line + (c->src_y - 1) < p->anchor_line + p->rows;
            break;
        case 'z':
            drop = !p->virtual && c->has_z && p->z == c->z;
            break;
        case 'q':
            drop = hits_cell(p, t->line + (c->src_y - 1), c->src_x - 1) && p->z == c->z;
            break;
        case 'r':
            drop = p->image->id >= (uint32_t)c->src_x && p->image->id <= (uint32_t)c->src_y;
            break;
        default:
            break;
        }
        if (drop) drop_place(g, p, upper);
        p = next;
    }
    ft_mark_rows(t, 0, t->rows);
    return ERR_OK;
}

static void feature_extra(const struct cmd *c, char *out, size_t cap) {
    size_t n = 0;
    out[0] = 0;
    if (c->has_p && c->pid && n + 16 < cap) n += (size_t)snprintf(out + n, cap - n, ",p=%u", c->pid);
    bool action_ok = c->feature == 't' || c->feature == 'T' || c->feature == 'p' || c->feature == 'd' || c->feature == 'q';
    if (!c->has_e || !action_ok) return;
    if (n + 8 < cap) n += (size_t)snprintf(out + n, cap - n, ",e=%c", c->feature);
    if (c->has_C && c->cursor_policy == 1 && n + 8 < cap) n += (size_t)snprintf(out + n, cap - n, ",C=1");
    if (c->has_U && c->unicode == 1 && n + 8 < cap) n += (size_t)snprintf(out + n, cap - n, ",U=1");
    if (c->has_o && c->compression == 'z' && n + 8 < cap) n += (size_t)snprintf(out + n, cap - n, ",o=z");
    if (c->has_f && (c->format == 24 || c->format == 32 || c->format == 100) && n + 12 < cap)
        n += (size_t)snprintf(out + n, cap - n, ",f=%d", c->format);
    if (c->has_t && c->medium == 'd' && n + 8 < cap) n += (size_t)snprintf(out + n, cap - n, ",t=d");
}

static int execute(FT *t, struct ft_graphics *g, const struct cmd *c, const uint8_t *data, size_t len, bool more) {
    if (c->has_i && c->has_I) return ERR_INVAL;
    if (c->has_I || c->has_P || c->has_Q) return ERR_NOTSUP;
    char action = c->has_a ? c->action : 't';
    if (action == 'q') {
        char extra[80];
        feature_extra(c, extra, sizeof extra);
        if (c->has_e) {
            reply(t, c, ERR_OK, extra);
            return ERR_OK;
        }
        struct image *probe = NULL;
        int err = ERR_OK;
        if (len || c->has_s || c->has_f) {
            g->keep = NULL;
            err = load_image(g, c, data, len, false, &probe);
            /* A query reports whether the payload would load. It is not stored. */
            if (probe) release_image(g, probe);
        }
        reply(t, c, err, extra);
        return err;
    }
    if (action == 'd') {
        int err = delete_cmd(t, g, c);
        reply(t, c, err, NULL);
        return err;
    }
    if (action == 'p') {
        struct image *img = find_image(g, c->id);
        if (!img) {
            reply(t, c, ERR_NOENT, NULL);
            return ERR_NOENT;
        }
        int err = create_place(t, g, img, c, c->unicode == 1);
        reply(t, c, err, NULL);
        return err;
    }
    if (action != 't' && action != 'T') {
        reply(t, c, ERR_NOTSUP, NULL);
        return ERR_NOTSUP;
    }
    if (more) {
        g->xfer.open = true;
        g->xfer.cmd = *c;
        return ERR_OK;
    }
    struct image *img = NULL;
    g->keep = NULL;
    int err = load_image(g, c, data, len, true, &img);
    if (err) {
        reply(t, c, err, NULL);
        return err;
    }
    if (c->id) {
        struct image *old = g->images;
        while (old) {
            struct image *next = old->next;
            if (old != img && old->id == c->id) {
                struct place *p = g->places;
                while (p) {
                    struct place *step = p->next;
                    if (p->image == old) drop_place(g, p, false);
                    p = step;
                }
                destroy_image(g, old);
            }
            old = next;
        }
    }
    if (action == 'T') err = create_place(t, g, img, c, c->unicode == 1);
    if (!referenced(g, img) && img->id == 0) destroy_image(g, img);
    g->keep = NULL;
    reply(t, c, err, NULL);
    return err;
}

static int finish_apc(FT *t, struct ft_graphics *g) {
    struct cmd cmd;
    int err = parse_control(g->apc.control, g->apc.control_len, &cmd);
    if (err) {
        abort_command(g);
        reply(t, &cmd, err, NULL);
        return err;
    }
    if (continuation(g, &cmd)) {
        if (g->apc.data.len) {
            err = gfx_reserve(g, &g->xfer.data, g->xfer.data.len + g->apc.data.len);
            if (!err) {
                memcpy(g->xfer.data.data + g->xfer.data.len, g->apc.data.data, g->apc.data.len);
                g->xfer.data.len += g->apc.data.len;
            }
        }
        free_buf(g, &g->apc.data);
        if (err) {
            struct cmd saved = g->xfer.cmd;
            abort_command(g);
            reply(t, &saved, err, NULL);
            return err;
        }
        if (cmd.has_m && cmd.more) return ERR_OK;
        struct cmd saved = g->xfer.cmd;
        struct buf payload = g->xfer.data;
        g->xfer.data = (struct buf){0};
        g->xfer.open = false;
        err = execute(t, g, &saved, payload.data, payload.len, false);
        free_buf(g, &payload);
        return err;
    }
    if (g->xfer.open) abort_xfer(g);
    bool more = cmd.has_m && cmd.more && (cmd.action == 't' || cmd.action == 'T' || !cmd.has_a);
    if (more) {
        g->xfer.data = g->apc.data;
        g->apc.data = (struct buf){0};
        g->xfer.open = true;
        g->xfer.cmd = cmd;
        if (!g->xfer.cmd.has_a) g->xfer.cmd.action = 't';
        return ERR_OK;
    }
    err = execute(t, g, &cmd, g->apc.data.data, g->apc.data.len, false);
    free_buf(g, &g->apc.data);
    return err;
}

int ft_graphics_apc(FT *t, VTermStringFragment frag) {
    struct ft_graphics *g = ensure(t);
    if (!g) return 1;
    if (frag.initial) {
        free_buf(g, &g->apc.data);
        g->apc.control_len = 0;
        g->apc.quad_len = 0;
        g->apc.padded = false;
        g->apc.phase = 0;
    }
    if (g->apc.phase == 3) return 0;
    const char *s = frag.str ? frag.str : "";
    size_t n = frag.len, i = 0;
    if (g->apc.phase == 0) {
        if (!n && !frag.final) return 1;
        if (!n || s[0] != 'G') {
            g->apc.phase = 3;
            return 0;
        }
        g->apc.phase = 1;
    }
    if (g->apc.phase == 1) {
        while (i < n && s[i] != ';') {
            if (g->apc.control_len + 1 >= CONTROL_MAX) {
                g->apc.phase = 3;
                abort_command(g);
                return 1;
            }
            g->apc.control[g->apc.control_len++] = s[i++];
        }
        if (i < n && s[i] == ';') {
            g->apc.phase = 2;
            i++;
        } else if (!frag.final) {
            return 1;
        }
    }
    if (g->apc.phase == 2 || frag.final) {
        int err = gfx_b64_append(g, s + i, n - i, frag.final);
        if (err) {
            struct cmd cmd = {0};
            parse_control(g->apc.control, g->apc.control_len, &cmd);
            abort_command(g);
            g->apc.phase = 3;
            reply(t, &cmd, err, NULL);
            return 1;
        }
    }
    if (frag.final && g->apc.phase != 3) {
        finish_apc(t, g);
        g->apc.phase = 0;
        g->apc.control_len = 0;
    }
    return 1;
}


#ifdef FT_TEST
size_t ft_graphics_bytes(const FT *t) { return t && t->graphics ? t->graphics->used : 0; }
void ft_graphics_set_budget(FT *t, size_t bytes) {
    struct ft_graphics *g = ensure(t);
    if (g) g->budget = bytes ? bytes : 1;
}
#endif
