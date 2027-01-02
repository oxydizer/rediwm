#ifndef REDIWM_FILES_TERMINAL_ENGINE_H
#define REDIWM_FILES_TERMINAL_ENGINE_H
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include "protocol.h"
typedef struct ft_terminal FT;
typedef struct {
    uint32_t chars[6];
    /* ul is the SGR 58 underline color, set with FT_UNDERLINE_COLOR. */
    uint8_t fg[3], bg[3], ul[3], width;
    uint16_t attrs;
} FT_Cell;
/* FT_UNDERLINE marks every underline. Style flags distinguish SGR 4:2
 * (also SGR 21), 4:3, 4:4 and 4:5 from a single underline. */
enum { FT_BOLD=1, FT_ITALIC=2, FT_UNDERLINE=4, FT_STRIKE=8, FT_REVERSE=16, FT_CONCEAL=32, FT_BG_DEFAULT=64,
       FT_UNDERLINE_DOUBLE=128, FT_UNDERLINE_CURLY=256, FT_UNDERLINE_COLOR=512,
       FT_UNDERLINE_DOTTED=1024, FT_UNDERLINE_DASHED=2048 };
FT *ft_new(int rows, int cols);
/* Optional allocator for the engine and libvterm, with max_align_t alignment.
 * Library allocation failure tears down the emulator and reports a failed
 * session instead of letting libvterm dereference NULL in the Files process. */
typedef struct {
    void *owner;
    void *(*alloc)(void *owner, size_t bytes);
    void (*free)(void *owner, void *pointer);
} FT_Allocator;
FT *ft_new_alloc(int rows, int cols, const FT_Allocator *allocator);
void ft_free(FT *t);
int ft_start(FT *t, const char *helper, const char *plugin, const char *directory, bool scope);
/* RediTerm PTY. Run argv (NULL-terminated, searched in PATH) or the user's shell if NULL.
 * `integration` (NULL for none) holds the Bash and zsh scripts the shell starts with. */
int ft_start_rediterm(FT *t, const char *helper, const char *directory, const char *integration, char *const argv[]);
void ft_resize(FT *t, int rows, int cols);
void ft_feed(FT *t, const char *bytes, size_t len);
int ft_pty(const FT *t);
int ft_channel(const FT *t);
int ft_exit_fd(const FT *t);
bool ft_wants_write(const FT *t);
bool ft_wants_request(const FT *t);
void ft_io(FT *t, bool read_pty, bool write_pty, bool channel, bool exited);
bool ft_changed(FT *t);
/* Consume the bell signal. Several BELs read together become one request. */
bool ft_take_bell(FT *t);
/* The host retains its last frame until mode 2026 ends or reaches its deadline.
 * Deadlines are monotonic milliseconds, zero outside a hold. */
void ft_sync_enable(FT *t);
int64_t ft_sync_deadline(const FT *t);
void ft_sync_expire(FT *t, int64_t now_ms);
void ft_sync_presented(FT *t);
/* The kitty keyboard protocol, opt-in per session: once enabled, programs can
 * query and push flags (CSI ? u, > u, < u, = u). */
enum { FT_KEY_SHIFT=1, FT_KEY_ALT=2, FT_KEY_CTRL=4, FT_KEY_SUPER=8, FT_KEY_HYPER=16, FT_KEY_META=32,
       FT_KEY_CAPS_LOCK=64, FT_KEY_NUM_LOCK=128 };
enum { FT_KEY_PRESS=1, FT_KEY_REPEAT=2, FT_KEY_RELEASE=3 };
typedef struct {
    uint32_t sym;         /* the keysym typed (Ctrl may have mapped it to Latin) */
    uint32_t base;        /* the key's unshifted keysym in the active layout */
    uint32_t shifted;     /* the key's keysym with Shift in the active layout */
    uint32_t base_layout; /* the key's keysym in the US layout, 0 when unknown */
    const char *text;     /* what a press or repeat types (UTF-8), may be empty */
    size_t len;
    int mods;             /* FT_KEY_* held when the key changed */
    int kind;             /* FT_KEY_PRESS, FT_KEY_REPEAT or FT_KEY_RELEASE */
} FT_KeyEvent;
void ft_keyboard_protocol_enable(FT *t);
/* The flags the program set on the current screen; 0 is the legacy encoding. */
int ft_keyboard_flags(const FT *t);
/* Sends `ev` under the current flags. False when the key keeps its legacy
 * form: then the caller sends a press or repeat with ft_key. */
bool ft_key_event(FT *t, const FT_KeyEvent *ev);
/* View rows changed since the last call (cells, colors, cursor): sets
 * rows[row] to 1 for each of the first `count` rows, 0 for the rest. Returns
 * true when the whole view must be repainted instead (scrolling through
 * history, resizing, reverse video, the alternate screen). Clears the record;
 * independent of ft_changed. */
bool ft_take_damage(FT *t, unsigned char *rows, int count);
bool ft_running(const FT *t);
bool ft_active(const FT *t);
/* Foreground PTY process group, or 0 when there is none. */
int ft_foreground_group(const FT *t);
/* Whether the program reads echoed lines (not raw, not a hidden entry). */
bool ft_line_input(const FT *t);
/* Identify whether a lone session leader is still the shell we launched. */
int ft_leader_pid(const FT *t);
bool ft_matches_shell(const FT *t, const char *executable);
bool ft_exited(const FT *t);
int ft_exit_status(const FT *t);
const char *ft_error(const FT *t);
/* Latest complete OSC 7 URI, or NULL. Borrowed until the next OSC 7. */
const char *ft_directory_uri(const FT *t);
typedef void (*FT_OscFragment)(FT *t, void *user, const char *bytes, size_t len, bool initial, bool final);
/* Optional receiver for raw OSC 52 fragments. No clipboard reads or replies. */
void ft_set_osc52(FT *t, FT_OscFragment receiver, void *user);
/* Optional receiver for OSC 133 shell-integration markers. */
void ft_set_osc133(FT *t, FT_OscFragment receiver, void *user);
/* OSC 133 prompt starts mark the prompt's first glyph, so marks follow
 * reflow and scrollback. Jumps need a marked prompt and the normal screen. */
bool ft_prompt_jumps(const FT *t);
/* Scrolls so the previous or next marked prompt is the top view row; past
 * the last one, back to the live screen. False when the view did not move. */
bool ft_scroll_to_prompt(FT *t, bool previous);
void ft_close(FT *t, bool force);
int ft_follow(FT *t, const char *directory);
const struct ft_status *ft_status(const FT *t);
bool ft_pending(const FT *t);
enum { FT_DEFAULT_FG=-1, FT_DEFAULT_BG=-2, FT_CURSOR_COLOR=-3 };
void ft_palette(FT *t, int index, uint8_t r, uint8_t g, uint8_t b);
bool ft_cell(FT *t, int row, int col, FT_Cell *cell);
int64_t ft_line(const FT *t);
bool ft_cell_at(FT *t, int64_t line, int col, FT_Cell *cell);
bool ft_wrapped_at(FT *t, int64_t line);
/* The OSC 8 destination at an absolute buffer point, if any. */
const char *ft_link_at(FT *t, int64_t line, int col);
bool ft_wrapped(FT *t, int row);
int ft_history(const FT *t);
/* Absolute history rows are immutable between revisions until evicted. */
uint64_t ft_history_revision(const FT *t);
size_t ft_history_bytes(const FT *t);
int ft_offset(const FT *t);
void ft_scroll(FT *t, int lines);
void ft_key(FT *t, uint32_t sym, const char *text, size_t len, int modifiers);
bool ft_paste(FT *t, const char *bytes, size_t len);
void ft_mouse(FT *t, int row, int col, int button, bool pressed, int modifiers);
int ft_mouse_mode(const FT *t);
void ft_focus(FT *t, bool focused);
bool ft_cursor(const FT *t, int *row, int *col, int *shape);
/* Last complete OSC 0/2 title, control bytes replaced; "" until one arrives. */
const char *ft_title(const FT *t);
/* OSC 9;4 state (0 hides), and its percentage (-1 when omitted). */
typedef struct { int state, percent; } FT_Progress;
FT_Progress ft_progress(const FT *t);
/* Whether the alternate screen (full-screen programs) is shown. */
bool ft_alternate(const FT *t);
int ft_rows(const FT *t);
int ft_cols(const FT *t);
/* Cell size in pixels, reported through TIOCSWINSZ and CSI 14/16 t. */
void ft_cell_pixels(FT *t, int width, int height);
/* A placement and the current cell's position within it. */
typedef struct {
    const uint32_t *pixels;
    int width, height;
    int src_x, src_y, src_w, src_h;
    int tile_col, tile_row, columns, rows;
    int offset_x, offset_y;
    bool fit, above;
} FT_ImageCell;
/* Placeholder inheritance carried from the cell to the left. */
typedef struct {
    int valid;
    int row, col;
    uint32_t low, msb;
} FT_PlaceholderPrev;
bool ft_image_cell(FT *t, int row, int col, const FT_PlaceholderPrev *prev, FT_PlaceholderPrev *next, FT_ImageCell *out);
#ifdef FT_TEST
/* Noninstalled unit fixture access to queued encoder output. */
size_t ft_take_output(FT *t, char *bytes, size_t capacity);
size_t ft_graphics_bytes(const FT *t);
void ft_graphics_set_budget(FT *t, size_t bytes);
#endif
#endif
