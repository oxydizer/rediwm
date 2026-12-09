/* Sequences libvterm leaves to the embedder: colour queries, progress,
 * working directory, hyperlinks, clipboard, prompt marks, graphics,
 * keyboard-protocol flags (engine_keys.c) and window-size reports
 * (engine.c installs `ft_sequence_fallbacks`). */
#define _GNU_SOURCE
#include "engine_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void color_reply(FT *t, int command, int index, VTermColor color) {
    char prefix[16], reply[48];
    if (index>=0) snprintf(prefix,sizeof prefix,"4;%d",index);
    else snprintf(prefix,sizeof prefix,"%d",command);
    int len=snprintf(reply,sizeof reply,"\033]%s;rgb:%04x/%04x/%04x\033\\",prefix,
        color.rgb.red*257u,color.rgb.green*257u,color.rgb.blue*257u);
    if (len>0 && (size_t)len<sizeof reply) ft_reply(t,reply,(size_t)len);
}

static int osc_progress(FT *t, VTermStringFragment fragment) {
    if (fragment.initial) t->progress_len=0;
    if (fragment.len>sizeof t->progress_input-t->progress_len) {
        t->progress_len=sizeof t->progress_input;
        return 1;
    }
    if (fragment.len) memcpy(t->progress_input+t->progress_len,fragment.str,fragment.len);
    t->progress_len+=fragment.len;
    if (!fragment.final || t->progress_len<3 || t->progress_len==sizeof t->progress_input) return 1;

    const char *s=t->progress_input;
    if (s[0]!='4' || s[1]!=';' || s[2]<'0' || s[2]>'4') return 1;
    int state=s[2]-'0', percent=-1;
    if (t->progress_len>3) {
        if (s[3]!=';') return 1;
        for (size_t i=4;i<t->progress_len;i++) {
            if (s[i]<'0' || s[i]>'9') return 1;
            percent=(percent<0 ? 0 : percent)*10+s[i]-'0';
            if (percent>100) percent=100;
        }
    }
    t->progress=(FT_Progress){state, state==0 || state==3 ? -1 : percent};
    return 1;
}

static int osc_directory(FT *t, VTermStringFragment fragment) {
    if (fragment.initial) t->directory_len=0;
    if (fragment.len>=sizeof t->directory_input-t->directory_len) {
        t->directory_len=sizeof t->directory_input;
    } else if (fragment.len) {
        memcpy(t->directory_input+t->directory_len,fragment.str,fragment.len);
        t->directory_len+=fragment.len;
    }
    if (!fragment.final) return 1;
    t->directory_uri[0]=0;
    if (t->directory_len==sizeof t->directory_input || memchr(t->directory_input,0,t->directory_len)) return 1;
    memcpy(t->directory_uri,t->directory_input,t->directory_len);
    t->directory_uri[t->directory_len]=0;
    return 1;
}

bool ft_prompt_jumps(const FT *t) { return t->vt && t->prompts_seen && !t->alternate; }

/* OSC 133;A starts a prompt: its first glyph gets a cell mark that travels
 * with reflow and scrollback. A command (C) or its end (D) cancels a start
 * that drew nothing. Other parameters, which may hold the command, are not kept. */
static void osc_prompt_marker(FT *t, VTermStringFragment fragment) {
    if (fragment.initial) t->osc133_len=0;
    for (size_t i=0;i<fragment.len && t->osc133_len<sizeof t->osc133_head;i++)
        t->osc133_head[t->osc133_len++]=fragment.str[i];
    if (!fragment.final || !t->osc133_len || (t->osc133_len>1 && t->osc133_head[1]!=';')) return;
    switch (t->osc133_head[0]) {
    case 'A': t->prompt_pending=true; t->prompts_seen=true; break;
    case 'C': case 'D': t->prompt_pending=false; break;
    default: break;
    }
}

static int osc_fallback(int command, VTermStringFragment fragment, void *user) {
    FT *t=user;
    if (command==7) return osc_directory(user,fragment);
    if (command==8) return ft_osc_link(user,fragment);
    if (command==9) return osc_progress(user,fragment);
    if (command==52) {
        if (t->osc52) t->osc52(t,t->osc52_user,fragment.str,fragment.len,fragment.initial,fragment.final);
        return 1;
    }
    if (command==133) {
        osc_prompt_marker(t,fragment);
        if (t->osc133) t->osc133(t,t->osc133_user,fragment.str,fragment.len,fragment.initial,fragment.final);
        return 1;
    }
    if (command!=4 && (command<10 || command>12)) return 0;
    if (fragment.initial) t->color_query_len=0;
    if (t->color_query_len>=sizeof t->color_query ||
        fragment.len>=sizeof t->color_query-t->color_query_len) {
        t->color_query_len=sizeof t->color_query;
        return 1;
    }
    if (fragment.len) memcpy(t->color_query+t->color_query_len,fragment.str,fragment.len);
    t->color_query_len+=fragment.len;
    if (!fragment.final) return 1;

    /* Report the theme's colors. OSC color setters do not change the theme. */
    t->color_query[t->color_query_len]=0;
    char *rest=t->color_query;
    if (command==4) {
        char *slot, *spec;
        while ((slot=strsep(&rest,";")) && (spec=strsep(&rest,";"))) {
            if (!*slot || strspn(slot,"0123456789")!=strlen(slot) || strcmp(spec,"?")) continue;
            unsigned long index=strtoul(slot,NULL,10);
            if (index<256) color_reply(t,4,(int)index,indexed_color(t,(unsigned)index));
        }
    } else {
        VTermColor colors[3];
        vterm_state_get_default_colors(t->state,&colors[0],&colors[1]);
        colors[2]=t->cursor_color;
        for (int slot=command; slot<=12 && rest; slot++) {
            if (!strcmp(strsep(&rest,";"),"?")) color_reply(t,slot,-1,colors[slot-10]);
        }
    }
    return 1;
}
static int apc_fallback(VTermStringFragment fragment, void *user) {
    return ft_graphics_apc(user, fragment);
}
static int csi_fallback(const char *leader, const long args[], int argcount, const char *intermed, char command, void *user) {
    FT *t=user;
    if (command=='u' && leader && leader[0] && !leader[1] && !(intermed && *intermed))
        return ft_keyboard_csi(t,leader[0],args,argcount);
    if (command!='t' || leader || (intermed && *intermed) || argcount<1) return 0;
    if (!t->cell_px_w || !t->cell_px_h) return 0;
    long op=CSI_ARG(args[0]);
    char buf[64];
    int n=0, w=t->cols*t->cell_px_w, h=t->rows*t->cell_px_h;
    if (w>65535) w=65535;
    if (h>65535) h=65535;
    if (op==14) n=snprintf(buf,sizeof buf,"\033[4;%d;%dt",h,w);
    else if (op==16) n=snprintf(buf,sizeof buf,"\033[6;%d;%dt",t->cell_px_h,t->cell_px_w);
    else return 0;
    if (n>0 && (size_t)n<sizeof buf) ft_reply(t,buf,(size_t)n);
    return 1;
}
const VTermStateFallbacks ft_sequence_fallbacks={.osc=osc_fallback,.apc=apc_fallback,.csi=csi_fallback};
