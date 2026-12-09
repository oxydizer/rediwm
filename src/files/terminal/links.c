#include "engine_internal.h"
#include <stdlib.h>
#include <string.h>

enum { LINK_BYTES=1024*1024 };

static void collect_links(FT *t) {
    unsigned char used[LINK_SLOTS]={0};
    ft_screen_used_links(t,used);
    for (unsigned id=1;id<LINK_SLOTS;id++) {
        if (!used[id] && t->links[id]) {
            t->link_bytes-=strlen(t->links[id])+1;
            free(t->links[id]);
            t->links[id]=NULL;
        }
    }
}

static unsigned add_link(FT *t, const char *uri) {
    size_t len=strlen(uri)+1;
    if (len==1) return 0;
    for (size_t i=0;i<len-1;i++)
        if ((unsigned char)uri[i]<=32 || uri[i]==127) return 0;
    if (!t->links) {
        t->links=calloc(LINK_SLOTS,sizeof *t->links);
        if (!t->links) return 0;
    }
    unsigned free_id=0;
    for (unsigned id=1;id<LINK_SLOTS;id++) {
        if (!t->links[id]) {
            if (!free_id) free_id=id;
        } else if (!strcmp(t->links[id],uri)) return id;
    }
    if (!free_id || t->link_bytes+len>LINK_BYTES) {
        // At capacity, amortize scanning the grid over new OSC requests.
        if (t->link_gc_delay) { t->link_gc_delay--; return 0; }
        t->link_gc_delay=127;
        collect_links(t);
        if (t->link_bytes+len>LINK_BYTES) return 0;
        for (unsigned id=1;id<LINK_SLOTS;id++) if (!t->links[id]) { free_id=id; break; }
        if (!free_id) return 0;
    }
    char *copy=malloc(len);
    if (!copy) return 0;
    memcpy(copy,uri,len);
    t->links[free_id]=copy;
    t->link_bytes+=len;
    return free_id;
}

int ft_osc_link(FT *t, VTermStringFragment fragment) {
    if (fragment.initial) t->link_len=0;
    if (fragment.len>=sizeof t->link_input-t->link_len) {
        t->link_len=sizeof t->link_input;
    } else if (fragment.len) {
        memcpy(t->link_input+t->link_len,fragment.str,fragment.len);
        t->link_len+=fragment.len;
    }
    if (!fragment.final) return 1;
    t->active_link=0;
    if (t->link_len==sizeof t->link_input || memchr(t->link_input,0,t->link_len)) return 1;
    t->link_input[t->link_len]=0;
    const char *separator=strchr(t->link_input,';');
    if (separator) t->active_link=add_link(t,separator+1);
    return 1;
}

void ft_free_links(FT *t) {
    if (t->links) for (unsigned id=1;id<LINK_SLOTS;id++) free(t->links[id]);
    free(t->links);
}
