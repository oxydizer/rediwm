#ifndef REDIWM_FILES_TERMINAL_ENGINE_INTERNAL_H
#define REDIWM_FILES_TERMINAL_ENGINE_INTERNAL_H

#include "engine.h"
#include <setjmp.h>
#include <sys/types.h>
#include <vterm.h>

enum { HISTORY_LINES=4096, HISTORY_BYTES=8*1024*1024, GRID_MAX=512 };
/* One full app-kit clipboard transfer, plus queued keys and replies. */
enum { PASTE_BYTES=1024*1024, PASTE_MARKERS=12, OUTPUT_BYTES=PASTE_BYTES+PASTE_MARKERS+64*1024 };
enum { LINK_SLOTS=4096 };
/* Kitty keyboard flags per screen: a base entry and up to 15 pushed ones. */
enum { KEY_STACK=16 };
/* A percent-encoded Linux path, host name, file scheme and terminator. */
enum { DIRECTORY_URI_BYTES=3*4096+256+8 };
struct ft_history {
    void *cells;
    VTermLineInfo *info;
    int first, count, capacity;
};
struct allocation;

struct ft_terminal {
    FT_Allocator allocator;
    struct allocation *allocations;
    jmp_buf allocation_failure;
    VTerm *vt;
    VTermScreen *screen;
    VTermState *state;
    int master, channel, process;
    pid_t pid;
    dev_t shell_device;
    ino_t shell_inode;
    bool exited, eof, changed, cursor_visible, reverse, alternate;
    int exit_status, rows, cols, mouse, cursor_shape;
    VTermPos cursor;
    struct ft_history history;
    int offset;
    int64_t line;
    char output[OUTPUT_BYTES];
    size_t out_start, out_len;
    struct ft_request request;
    bool request_queued;
    uint64_t serial;
    struct ft_status status;
    const char *error;
    /* OSC 0/2 window title, assembled from fragments; only RediTerm shows it. */
    char title[256], title_next[256];
    size_t title_len;
    char directory_uri[DIRECTORY_URI_BYTES], directory_input[DIRECTORY_URI_BYTES];
    size_t directory_len;
    FT_OscFragment osc52, osc133;
    void *osc52_user;
    void *osc133_user;
    /* The OSC 133 marker letter and separator, and whether the next primary
     * glyph starts a prompt. Prompt jumps work once any prompt was marked. */
    char osc133_head[2];
    size_t osc133_len;
    bool prompt_pending, prompts_seen;
    /* Kitty keyboard protocol: opted in, and each screen's flag stack. */
    bool key_protocol;
    uint8_t key_flags[2][KEY_STACK], key_depth[2];
    FT_Progress progress;
    char progress_input[32];
    size_t progress_len;
    /* Enough for an OSC 4 query containing all 256 palette indices. */
    char color_query[1536];
    size_t color_query_len;
    VTermColor cursor_color;
    /* Extended SGR underline attributes and their DECSC copy. */
    struct ft_underline {
        VTermColor color;
        bool color_set;
        uint8_t pattern; /* SGR 4:4 or 4:5, zero for libvterm's native styles. */
    } underline, saved_underline;
    char **links;
    char link_input[4097];
    size_t link_len, link_bytes;
    unsigned active_link, link_gc_delay;
    /* View rows to repaint since ft_take_damage, or all of them. */
    unsigned char dirty_rows[GRID_MAX];
    bool dirty_all;
    bool bell_pending;
    /* The first unpresented batch sets a fixed mode-2026 deadline. */
    bool sync_enabled, sync_active;
    int64_t sync_until;
    /* Kitty graphics. NULL until the first graphics APC. */
    struct ft_graphics *graphics;
    /* Cell size in device pixels for TIOCSWINSZ. 0 until the host measures. */
    int cell_px_w, cell_px_h;
};

void ft_screen_enable_reflow(VTermScreen *screen);
void ft_screen_clear_history(FT *t);
void ft_screen_scroll_history(VTermScreen *screen, VTermRect rect, int down);
bool ft_screen_history_cell(FT *t, int row, int col, VTermScreenCell *cell);
bool ft_screen_history_continuation(const FT *t, int row);

void ft_screen_used_links(FT *t, unsigned char used[LINK_SLOTS]);
struct ft_underline ft_screen_underline(const FT *t, int64_t line, int col);
int ft_osc_link(FT *t, VTermStringFragment fragment);
void ft_free_links(FT *t);
void ft_vterm_sync_set(VTermState *state, int enabled);
int ft_vterm_sync_status(VTermState *state);

/* xterm-256color's table; the 16 named colors follow the theme's palette. */
static inline VTermColor indexed_color(const FT *t, unsigned index) {
    VTermColor color;
    if (index<16) {
        vterm_state_get_palette_color(t->state,(int)index,&color);
    } else if (index<232) {
        /* libvterm's built-in table differs from xterm-256color. */
        static const uint8_t levels[]={0,95,135,175,215,255};
        index-=16;
        vterm_color_rgb(&color,levels[index/36],levels[index/6%6],levels[index%6]);
    } else {
        uint8_t gray=8+10*(index-232);
        vterm_color_rgb(&color,gray,gray,gray);
    }
    return color;
}

extern const VTermStateFallbacks ft_sequence_fallbacks;
int ft_keyboard_csi(FT *t, char leader, const long args[], int argcount);
void ft_mark_rows(FT *t, int start, int end);
void ft_reply(FT *t, const char *bytes, size_t len);
int ft_graphics_apc(FT *t, VTermStringFragment fragment);
void ft_graphics_free(FT *t);
void ft_graphics_clear_screen(void *terminal);
void ft_graphics_set_alt(FT *t, bool alternate);
void ft_graphics_prune(FT *t);

#endif
