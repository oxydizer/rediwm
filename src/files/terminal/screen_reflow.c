/* Compile the pinned screen implementation here so reflow can move native
 * cells, including protected and wide cells, without replaying PTY output. */
#include <screen.c>

#include "engine_internal.h"

#define WIDE_TAIL UINT32_MAX

static int history_limit(int cols) {
    int rows=HISTORY_BYTES/(cols*sizeof(ScreenCell));
    return rows<HISTORY_LINES ? rows : HISTORY_LINES;
}

static ScreenCell *row_cells(const struct ft_history *h, int index, int cols) {
    return (ScreenCell *)h->cells+(size_t)index*cols;
}

static int history_index(const struct ft_history *h, int row) {
    return (h->first+row)%h->capacity;
}

static struct ft_history allocate_rows(VTermScreen *screen, int capacity, int cols) {
    struct ft_history h={.capacity=capacity};
    if (capacity) {
        h.cells=vterm_allocator_malloc(screen->vt,(size_t)capacity*cols*sizeof(ScreenCell));
        h.info=vterm_allocator_malloc(screen->vt,(size_t)capacity*sizeof *h.info);
    }
    return h;
}

static void free_rows(VTermScreen *screen, struct ft_history *h) {
    if (h->cells) vterm_allocator_free(screen->vt,h->cells);
    if (h->info) vterm_allocator_free(screen->vt,h->info);
    *h=(struct ft_history){0};
}

void ft_screen_clear_history(FT *t) {
    free_rows(t->screen,&t->history);
    t->offset=0;
}

size_t ft_history_bytes(const FT *t) {
    return (size_t)t->history.count*t->cols*sizeof(ScreenCell);
}

bool ft_screen_history_cell(FT *t, int row, int col, VTermScreenCell *cell) {
    const struct ft_history *h=&t->history;
    VTermScreen view={
        .buffer=row_cells(h,history_index(h,row),t->cols),
        .rows=1,.cols=t->cols,.global_reverse=t->reverse,
    };
    return vterm_screen_get_cell(&view,(VTermPos){0,col},cell);
}

bool ft_screen_history_continuation(const FT *t, int row) {
    return t->history.info[history_index(&t->history,row)].continuation;
}

static void push_history(VTermScreen *screen, FT *t, const ScreenCell *cells, VTermLineInfo info) {
    struct ft_history *h=&t->history;
    int cols=screen->cols;
    int limit=history_limit(cols);
    if (h->count==h->capacity && h->capacity<limit) {
        int capacity=h->capacity ? 2*h->capacity : 32;
        if (capacity>limit) capacity=limit;
        struct ft_history grown=allocate_rows(screen,capacity,cols);
        for (int row=0;row<h->count;row++) {
            int index=history_index(h,row);
            memcpy(row_cells(&grown,row,cols),row_cells(h,index,cols),(size_t)cols*sizeof(ScreenCell));
            grown.info[row]=h->info[index];
        }
        grown.count=h->count;
        free_rows(screen,h);
        *h=grown;
    }
    if (h->count==h->capacity) {
        h->first=history_index(h,1);
        h->count--;
    }
    int index=history_index(h,h->count++);
    memcpy(row_cells(h,index,cols),cells,(size_t)cols*sizeof(ScreenCell));
    h->info[index]=info;
}

/* state.c calls this before shifting lineinfo, alongside the movement of
 * the cells. A row records its own continuation marker even in a 1-row grid. */
void ft_screen_scroll_history(VTermScreen *screen, VTermRect rect, int down) {
    if (!screen || !screen->cbdata || down<=0 || rect.start_row!=0 || screen->buffer!=screen->buffers[BUFIDX_PRIMARY]) return;
    FT *t=screen->cbdata;
    for (int row=0;row<down;row++)
        push_history(screen,t,getcell(screen,row,0),screen->state->lineinfo[row]);
    t->line+=down;
    ft_graphics_prune(t);
    if (t->offset) {
        t->offset+=down;
        if (t->offset>t->history.count) t->offset=t->history.count;
        t->dirty_all=true;
    }
    t->changed=true;
}

struct reflow {
    VTermScreen *screen;
    struct ft_history packed;
    int rows, cols, used;
    bool double_width;
};

static int flow_index(const struct reflow *flow, int row) {
    return row%flow->packed.capacity;
}

static void finish_row(struct reflow *flow) {
    if (!flow->rows) return;
    ScreenCell *cells=row_cells(&flow->packed,flow_index(flow,flow->rows-1),flow->cols);
    for (int col=flow->used;col<flow->cols;col++) clearcell(flow->screen,&cells[col]);
}

static void start_row(struct reflow *flow, VTermLineInfo info) {
    finish_row(flow);
    flow->packed.info[flow_index(flow,flow->rows++)]=info;
    flow->used=0;
    flow->double_width=info.doublewidth;
}

enum { CURSOR_POINT, SAVED_POINT, COMBINE_POINT, VIEW_POINT, POINT_COUNT };

struct reflow_point {
    VTermPos old, moved;
};

static void map_points(struct reflow_point points[POINT_COUNT], int source_row,
                       int start, int end, const struct reflow *flow) {
    for (int i=0;i<POINT_COUNT;i++) {
        struct reflow_point *point=&points[i];
        if (point->old.row==source_row && point->old.col>=start && point->old.col<=end)
            point->moved=(VTermPos){flow->rows-1,flow->used+point->old.col-start};
    }
}

static void wrap_row(struct reflow *flow, const ScreenCell *cells, VTermLineInfo info,
                     int row, int used, struct reflow_point points[POINT_COUNT]) {
    if (!info.continuation || !flow->rows || info.doublewidth || flow->double_width)
        start_row(flow,(VTermLineInfo){.doublewidth=info.doublewidth,.doubleheight=info.doubleheight});
    if (info.doublewidth && used>flow->cols/2) {
        used=flow->cols/2;
        if (cells[used].chars[0]==WIDE_TAIL) used--;
    }
    int col=0;
    do {
        if (flow->used==flow->cols ||
            (flow->used==flow->cols-1 && col+1<used && cells[col+1].chars[0]==WIDE_TAIL))
            start_row(flow,(VTermLineInfo){.continuation=1});
        int end=col+flow->cols-flow->used;
        if (end>used) end=used;
        if (end<used && cells[end].chars[0]==WIDE_TAIL) end--;
        map_points(points,row,col,end,flow);
        ScreenCell *out=row_cells(&flow->packed,flow_index(flow,flow->rows-1),flow->cols);
        memcpy(out+flow->used,cells+col,(size_t)(end-col)*sizeof *out);
        flow->used+=end-col;
        col=end;
    } while (col<used);
}

static void save_reflowed_history(FT *t, struct reflow *flow, int live_start) {
    const int capacity=flow->packed.capacity;
    int first=flow->rows>capacity ? flow->rows-capacity : 0;
    int count=live_start>first ? live_start-first : 0;
    free_rows(flow->screen,&t->history);
    if (!count) return;
    if (capacity<=history_limit(flow->cols)) {
        t->history=flow->packed;
        t->history.first=flow_index(flow,first);
        t->history.count=count;
        flow->packed=(struct ft_history){0};
        return;
    }
    struct ft_history history=allocate_rows(flow->screen,count,flow->cols);
    history.count=count;
    for (int row=0;row<count;row++) {
        int index=flow_index(flow,first+row);
        memcpy(row_cells(&history,row,flow->cols),row_cells(&flow->packed,index,flow->cols),
               (size_t)flow->cols*sizeof(ScreenCell));
        history.info[row]=flow->packed.info[index];
    }
    t->history=history;
}

static VTermPos screen_point(VTermPos pos, int start, int rows, int cols) {
    pos.row-=start;
    if (pos.row<0) pos.row=0;
    if (pos.row>=rows) pos.row=rows-1;
    if (pos.col<0) pos.col=0;
    if (pos.col>=cols) pos.col=cols-1;
    return pos;
}

static int primary_used_rows(VTermScreen *screen, VTermPos cursor) {
    int rows=screen->rows;
    while (rows>cursor.row+1 && rows>1 &&
           !line_popcount(screen->buffers[BUFIDX_PRIMARY],rows-1,screen->rows,screen->cols))
        rows--;
    return rows;
}

static void replace_primary(VTermScreen *screen, VTermStateFields *fields,
                            ScreenCell *cells, VTermLineInfo *info) {
    vterm_allocator_free(screen->vt,screen->buffers[BUFIDX_PRIMARY]);
    vterm_allocator_free(screen->vt,fields->lineinfos[BUFIDX_PRIMARY]);
    screen->buffers[BUFIDX_PRIMARY]=cells;
    fields->lineinfos[BUFIDX_PRIMARY]=info;
}

static void set_scroll_offset(FT *t, int offset) {
    if (t->offset) {
        if (offset<0) offset=0;
        if (offset>t->history.count) offset=t->history.count;
        t->offset=offset;
    }
}

/* A height-only resize moves rows between the live grid and the tail of
 * scrollback. Existing history needs neither a scan nor a copy. */
static void resize_primary_height(VTermScreen *screen, FT *t, int rows,
                                  bool active, VTermStateFields *fields) {
    VTermState *state=screen->state;
    const int cols=screen->cols;
    const size_t row_bytes=(size_t)cols*sizeof(ScreenCell);
    const ScreenCell *old_cells=screen->buffers[BUFIDX_PRIMARY];
    const VTermLineInfo *old_info=fields->lineinfos[BUFIDX_PRIMARY];
    VTermPos cursor_pos=active ? fields->pos : state->saved.pos;
    int used=primary_used_rows(screen,cursor_pos);
    int overflow=used>rows ? used-rows : 0;
    int backfill=rows>used ? rows-used : 0;
    if (backfill>t->history.count) backfill=t->history.count;

    ScreenCell *cells=alloc_buffer(screen,rows,cols);
    VTermLineInfo *info=vterm_allocator_malloc(screen->vt,(size_t)rows*sizeof *info);
    for (int row=0;row<overflow;row++)
        push_history(screen,t,old_cells+(size_t)row*cols,old_info[row]);
    for (int row=0;row<backfill;row++) {
        int index=history_index(&t->history,t->history.count-backfill+row);
        memcpy(cells+(size_t)row*cols,row_cells(&t->history,index,cols),row_bytes);
        info[row]=t->history.info[index];
    }
    memcpy(cells+(size_t)backfill*cols,old_cells+(size_t)overflow*cols,(size_t)(used-overflow)*row_bytes);
    memcpy(info+backfill,old_info+overflow,(size_t)(used-overflow)*sizeof *info);

    t->history.count-=backfill;
    int shift=backfill-overflow;
    t->line-=shift;
    set_scroll_offset(t,t->offset-shift);
    state->saved.pos=screen_point(state->saved.pos,-shift,rows,cols);
    if (active) {
        if (fields->pos.row+shift<0) state->at_phantom=0;
        fields->pos=screen_point(fields->pos,-shift,rows,cols);
        int combine_row=state->combine_pos.row+shift;
        state->combine_pos.row=state->combine_pos.row>=0 && combine_row>=0 && combine_row<rows ? combine_row : -1;
    }
    replace_primary(screen,fields,cells,info);
}

static void resize_primary_width(VTermScreen *screen, FT *t, int rows, int cols,
                                 bool active, VTermStateFields *fields) {
    VTermState *state=screen->state;
    const int old_cols=screen->cols;
    const int old_history=t->history.count;
    VTermPos cursor_pos=active ? fields->pos : state->saved.pos;
    cursor_pos=screen_point(cursor_pos,0,screen->rows,old_cols);
    int source_rows=old_history+primary_used_rows(screen,cursor_pos);
    /* A hard break can end each source row. Any extra soft wrap consumes
     * at least cols-1 cells, allowing one spare column before a wide glyph. */
    int capacity=source_rows+(source_rows*old_cols)/(cols-1);
    int limit=history_limit(cols)+rows;
    if (capacity>limit) capacity=limit;
    struct reflow flow={.screen=screen,.cols=cols,.packed=allocate_rows(screen,capacity,cols)};
    ScreenCell *old_cells=screen->buffers[BUFIDX_PRIMARY];
    VTermLineInfo *old_info=fields->lineinfos[BUFIDX_PRIMARY];
    bool phantom=active && state->at_phantom;
    if (phantom) {
        const ScreenCell *line=old_cells+(size_t)cursor_pos.row*old_cols;
        cursor_pos.col++;
        if (cursor_pos.col<old_cols && line[cursor_pos.col].chars[0]==WIDE_TAIL) cursor_pos.col++;
    }
    cursor_pos.row+=old_history;
    struct reflow_point points[POINT_COUNT]={
        [CURSOR_POINT]={.old=cursor_pos,.moved={-1,-1}},
        [SAVED_POINT]={.old={state->saved.pos.row+old_history,state->saved.pos.col},.moved={-1,-1}},
        [COMBINE_POINT]={.old={active ? state->combine_pos.row+old_history : -1,state->combine_pos.col},.moved={-1,-1}},
        [VIEW_POINT]={.old={old_history-t->offset,0},.moved={-1,-1}},
    };
    for (int row=0;row<source_rows;row++) {
        ScreenCell *cells;
        VTermLineInfo info;
        if (row<old_history) {
            int index=history_index(&t->history,row);
            cells=row_cells(&t->history,index,old_cols);
            info=t->history.info[index];
        } else {
            int index=row-old_history;
            cells=old_cells+(size_t)index*old_cols;
            info=old_info[index];
        }
        int used=line_popcount(cells,0,1,old_cols);
        if (row==cursor_pos.row && used<cursor_pos.col) used=cursor_pos.col;
        wrap_row(&flow,cells,info,row,used,points);
    }
    finish_row(&flow);

    int live_start=flow.rows>rows ? flow.rows-rows : 0;
    ScreenCell *next=alloc_buffer(screen,rows,cols);
    VTermLineInfo *next_info=vterm_allocator_malloc(screen->vt,(size_t)rows*sizeof *next_info);
    for (int row=live_start;row<flow.rows;row++) {
        int index=flow_index(&flow,row);
        memcpy(next+(size_t)(row-live_start)*cols,row_cells(&flow.packed,index,cols),(size_t)cols*sizeof *next);
        next_info[row-live_start]=flow.packed.info[index];
    }

    save_reflowed_history(t,&flow,live_start);
    t->line+=live_start-old_history;
    set_scroll_offset(t,live_start-points[VIEW_POINT].moved.row);
    if (active) {
        state->at_phantom=state->mode.autowrap && points[CURSOR_POINT].moved.col==cols && points[CURSOR_POINT].moved.row>=live_start;
        fields->pos=screen_point(points[CURSOR_POINT].moved,live_start,rows,cols);
        if (state->at_phantom && next[(size_t)fields->pos.row*cols+fields->pos.col].chars[0]==WIDE_TAIL)
            fields->pos.col--;
        state->combine_pos=points[COMBINE_POINT].moved.row<live_start ? (VTermPos){-1,-1} :
            screen_point(points[COMBINE_POINT].moved,live_start,rows,cols);
    }
    VTermPos saved=active ? points[SAVED_POINT].moved : points[CURSOR_POINT].moved;
    state->saved.pos=screen_point(saved.row<0 ? state->saved.pos :
                                  (VTermPos){saved.row-live_start,saved.col},0,rows,cols);

    free_rows(screen,&flow.packed);
    replace_primary(screen,fields,next,next_info);
}

static int resize_with_history(int rows, int cols, VTermStateFields *fields, void *user) {
    VTermScreen *screen=user;
    bool alternate=screen->buffer==screen->buffers[BUFIDX_ALTSCREEN];
    if (cols==screen->cols)
        resize_primary_height(screen,screen->cbdata,rows,!alternate,fields);
    else
        resize_primary_width(screen,screen->cbdata,rows,cols,!alternate,fields);
    /* Full-screen applications redraw their own grid on SIGWINCH. */
    resize_buffer(screen,BUFIDX_ALTSCREEN,rows,cols,alternate,fields);
    screen->buffer=screen->buffers[alternate ? BUFIDX_ALTSCREEN : BUFIDX_PRIMARY];
    screen->rows=rows;
    screen->cols=cols;
    damagescreen(screen);
    return 1;
}

static int putglyph_with_link(VTermGlyphInfo *info, VTermPos pos, void *user) {
    VTermScreen *screen=user;
    if (!putglyph(info,pos,user)) return 0;
    FT *t=screen->cbdata;
    ScreenCell *cell=getcell(screen,pos.row,pos.col);
    cell->pen.hyperlink=t->active_link;
    cell->pen.underline_color=t->underline.color;
    cell->pen.underline_color_set=t->underline.color_set;
    cell->pen.underline_pattern=t->underline.pattern;
    /* A wide glyph's tail keeps its old pen in libvterm: drop a stale mark. */
    for (int col=0;col<info->width && pos.col+col<screen->cols;col++)
        getcell(screen,pos.row,pos.col+col)->pen.prompt=0;
    if (t->prompt_pending && screen->buffer==screen->buffers[BUFIDX_PRIMARY]) {
        cell->pen.prompt=1;
        t->prompt_pending=false;
    }
    return 1;
}

/* SGR 58/59 from the patched pen.c. NULL follows the text colour again. */
static FT *pen_terminal(VTermState *state) {
    VTermScreen *screen=state->vt->screen;
    return screen ? screen->cbdata : NULL;
}

void ft_pen_underline_color(VTermState *state, const VTermColor *color) {
    FT *t=pen_terminal(state);
    if (!t) return;
    t->underline.color_set=color!=NULL;
    if (color) t->underline.color=*color;
}

void ft_pen_set_underline_pattern(VTermState *state, uint8_t pattern) {
    FT *t=pen_terminal(state);
    if (t) t->underline.pattern=pattern;
}

uint8_t ft_pen_underline_pattern(VTermState *state) {
    const FT *t=pen_terminal(state);
    return t ? t->underline.pattern : 0;
}

/* DECSC/DECRC and the alternate screen save and restore the whole pen. */
void ft_pen_underline_save(VTermState *state, int save) {
    FT *t=pen_terminal(state);
    if (!t) return;
    if (save) t->saved_underline=t->underline;
    else t->underline=t->saved_underline;
}

/* The cells of an absolute buffer line, history or screen. */
static const ScreenCell *line_cells(const FT *t, int64_t line) {
    const int64_t row=line-t->line;
    const struct ft_history *h=&t->history;
    if (row< -h->count || row>=t->rows) return NULL;
    return row<0 ? row_cells(h,history_index(h,h->count+(int)row),t->cols) : getcell(t->screen,(int)row,0);
}

struct ft_underline ft_screen_underline(const FT *t, int64_t line, int col) {
    const ScreenCell *cells=line_cells(t,line);
    if (!cells) return (struct ft_underline){0};
    const ScreenPen *pen=&cells[col].pen;
    return (struct ft_underline){
        .color=pen->underline_color,.color_set=pen->underline_color_set,.pattern=pen->underline_pattern,
    };
}

static bool line_has_prompt(const FT *t, int64_t line) {
    const ScreenCell *cells=line_cells(t,line);
    if (!cells) return false;
    for (int col=0;col<t->cols;col++) if (cells[col].pen.prompt) return true;
    return false;
}

bool ft_scroll_to_prompt(FT *t, bool previous) {
    if (!t->vt || t->alternate) return false;
    const int64_t top=t->line-t->offset;
    int64_t found=t->line;
    if (previous) {
        int64_t line=top-1;
        while (line>=t->line-t->history.count && !line_has_prompt(t,line)) line--;
        if (line<t->line-t->history.count) return false;
        found=line;
    } else {
        /* A prompt on the live screen cannot reach the top row: stop there. */
        for (int64_t line=top+1;line<t->line;line++)
            if (line_has_prompt(t,line)) { found=line; break; }
    }
    const int offset=(int)(t->line-found);
    if (offset==t->offset) return false;
    ft_scroll(t,offset-t->offset);
    return true;
}

const char *ft_link_at(FT *t, int64_t line, int col) {
    if (!t->vt || !t->links || col<0 || col>=t->cols) return NULL;
    const ScreenCell *cells=line_cells(t,line);
    if (!cells) return NULL;
    if (cells[col].chars[0]==WIDE_TAIL && col>0) col--;
    return cells[col].chars[0] && cells[col].chars[0]!=WIDE_TAIL && !cells[col].pen.conceal ?
        t->links[cells[col].pen.hyperlink] : NULL;
}

static void mark_link_ids(const ScreenCell *cells, size_t count, unsigned char used[LINK_SLOTS]) {
    for (size_t i=0;i<count;i++)
        if (cells[i].chars[0] && cells[i].chars[0]!=WIDE_TAIL) used[cells[i].pen.hyperlink]=1;
}

void ft_screen_used_links(FT *t, unsigned char used[LINK_SLOTS]) {
    VTermScreen *screen=t->screen;
    const size_t size=(size_t)screen->cols*screen->rows;
    for (int buffer=0;buffer<2;buffer++)
        if (screen->buffers[buffer]) mark_link_ids(screen->buffers[buffer],size,used);
    const struct ft_history *h=&t->history;
    for (int row=0;row<h->count;row++)
        mark_link_ids(row_cells(h,history_index(h,row),screen->cols),screen->cols,used);
}

bool ft_take_bell(FT *t) {
    const bool pending=t->bell_pending;
    t->bell_pending=false;
    return pending;
}

static int record_bell(void *user) {
    VTermScreen *screen=user;
    FT *t=screen->cbdata;
    if (t) t->bell_pending=true;
    return bell(user);
}

static const VTermStateCallbacks reflow_callbacks={
    .putglyph=putglyph_with_link,.movecursor=movecursor,.scrollrect=scrollrect,.erase=erase,
    .setpenattr=setpenattr,.settermprop=settermprop,.bell=record_bell,
    .resize=resize_with_history,.setlineinfo=setlineinfo,.sb_clear=sb_clear,
};

void ft_screen_enable_reflow(VTermScreen *screen) {
    vterm_state_set_callbacks(screen->state,&reflow_callbacks,screen);
}
