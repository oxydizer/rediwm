#define _GNU_SOURCE
#include "engine_internal.h"
#include <xkbcommon/xkbcommon.h>
#include <xkbcommon/xkbcommon-keysyms.h>
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#ifdef __linux__
#include <pty.h>
#else
#include <libutil.h>
#endif
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#ifdef __linux__
#include "../../platform/child.h"
#else
/* Not ported (docs/plans/freebsd.md): ft_start refuses to run on this system,
 * so there is never a terminal process to open, signal or close. */
static inline int rediwm_child_open(pid_t pid) { (void)pid; return -1; }
static inline int rediwm_child_signal(int handle, int sig) { (void)handle; (void)sig; return -1; }
static inline void rediwm_child_close(int handle) { (void)handle; }
#endif

#if VTERM_VERSION_MAJOR != 0 || VTERM_VERSION_MINOR != 3 || VTERM_VERSION_PATCH < 3
#error Files requires libvterm 0.3.3 (0.3 ABI)
#endif

extern char **environ;
enum { READ_BUDGET=64*1024 };
struct allocation {
    struct allocation *next, *previous;
    union { long double value; void *pointer; } alignment;
};

static void mark_all(FT *t) { t->dirty_all=true; t->changed=true; }
/* Screen rows [start, end). Scrolled back into history, the screen sits
 * lower in the view, so any change repaints all of it. */
static void mark_rows(FT *t, int start, int end) {
    t->changed=true;
    if (t->offset) { t->dirty_all=true; return; }
    if (start<0) start=0;
    if (end>t->rows) end=t->rows;
    for (int row=start;row<end;row++) t->dirty_rows[row]=1;
}
void ft_mark_rows(FT *t, int start, int end) { mark_rows(t, start, end); }
static int damage(VTermRect rect, void *user) { mark_rows(user,rect.start_row,rect.end_row); return 1; }
static int cursor(VTermPos pos, VTermPos old, int visible, void *user) {
    FT *t=user; t->cursor=pos; t->cursor_visible=visible;
    mark_rows(t,old.row,old.row+1); mark_rows(t,pos.row,pos.row+1); return 1;
}
static int property(VTermProp prop, VTermValue *val, void *user) {
    FT *t=user;
    switch (prop) {
    case VTERM_PROP_CURSORVISIBLE: t->cursor_visible=val->boolean; mark_rows(t,t->cursor.row,t->cursor.row+1); break;
    case VTERM_PROP_CURSORSHAPE: t->cursor_shape=val->number; mark_rows(t,t->cursor.row,t->cursor.row+1); break;
    case VTERM_PROP_REVERSE: t->reverse=val->boolean; mark_all(t); break;
    case VTERM_PROP_ALTSCREEN:
        t->alternate=val->boolean; t->offset=0;
        ft_graphics_set_alt(t, t->alternate);
        mark_all(t);
        break;
    case VTERM_PROP_MOUSE: t->mouse=val->number; break;
    case VTERM_PROP_TITLE: {
        /* Stored only; the host decides whether to show it. Control bytes
         * become spaces and the text is cut at a fixed bound. */
        VTermStringFragment frag=val->string;
        if (frag.initial) t->title_len=0;
        for (size_t i=0;i<frag.len && t->title_len<sizeof t->title_next-1;i++) {
            unsigned char ch=(unsigned char)frag.str[i];
            t->title_next[t->title_len++]=(char)(ch<32 || ch==127 ? ' ' : ch);
        }
        if (frag.final) { memcpy(t->title,t->title_next,t->title_len); t->title[t->title_len]=0; }
        break;
    }
    default: break; /* Icon names and other properties have no desktop side effects. */
    }
    t->changed=true; return 1;
}
static int clear_history(void *user) {
    FT *t=user;
    ft_screen_clear_history(t);
    ft_graphics_prune(t);
    mark_all(t);
    return 1;
}
static const VTermScreenCallbacks callbacks={
    .damage=damage, .movecursor=cursor, .settermprop=property, .sb_clear=clear_history,
};
static void *system_alloc(void *owner, size_t bytes) { (void)owner; return malloc(bytes); }
static void system_free(void *owner, void *pointer) { (void)owner; free(pointer); }
static void *terminal_alloc(size_t bytes, void *owner) {
    FT *t=owner;
    if (bytes>SIZE_MAX-sizeof(struct allocation)) longjmp(t->allocation_failure,1);
    struct allocation *allocation=t->allocator.alloc(t->allocator.owner,sizeof *allocation+bytes);
    if (!allocation) longjmp(t->allocation_failure,1);
    allocation->previous=NULL; allocation->next=t->allocations;
    if (allocation->next) allocation->next->previous=allocation;
    t->allocations=allocation;
    memset(allocation+1,0,bytes);
    return allocation+1;
}
static void terminal_free(void *pointer, void *owner) {
    if (!pointer) return;
    FT *t=owner;
    struct allocation *allocation=(struct allocation *)pointer-1;
    if (allocation->previous) allocation->previous->next=allocation->next;
    else t->allocations=allocation->next;
    if (allocation->next) allocation->next->previous=allocation->previous;
    t->allocator.free(t->allocator.owner,allocation);
}
static const VTermAllocatorFunctions terminal_allocator={terminal_alloc,terminal_free};
static void allocation_failed(FT *t) {
    /* An interrupted libvterm mutation is no longer safe to inspect or free
     * through its own object graph. Our allocation ledger owns every block. */
    while (t->allocations) terminal_free(t->allocations+1,t);
    t->vt=NULL; t->state=NULL; t->screen=NULL;
    t->history=(struct ft_history){0}; t->offset=0;
    t->sync_active=false;
    t->error="Terminal ran out of memory"; mark_all(t);
    ft_close(t,true);
}
void ft_reply(FT *t, const char *bytes, size_t len);
static bool enqueue(FT *t, const char *bytes, size_t len) {
    if (len>OUTPUT_BYTES-t->out_len) { t->error="Terminal input queue is full"; return false; }
    if (t->out_start+t->out_len+len>OUTPUT_BYTES) {
        memmove(t->output,t->output+t->out_start,t->out_len); t->out_start=0;
    }
    memcpy(t->output+t->out_start+t->out_len,bytes,len); t->out_len+=len; return true;
}
static void output(const char *bytes, size_t len, void *user) { (void)enqueue(user,bytes,len); }
void ft_reply(FT *t, const char *bytes, size_t len) { if (t && bytes && len) (void)enqueue(t, bytes, len); }

static VTermColor indexed_color(const FT *t, unsigned index) {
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

static void color_reply(FT *t, int command, int index, VTermColor color) {
    char prefix[16], reply[48];
    if (index>=0) snprintf(prefix,sizeof prefix,"4;%d",index);
    else snprintf(prefix,sizeof prefix,"%d",command);
    int len=snprintf(reply,sizeof reply,"\033]%s;rgb:%04x/%04x/%04x\033\\",prefix,
        color.rgb.red*257u,color.rgb.green*257u,color.rgb.blue*257u);
    if (len>0 && (size_t)len<sizeof reply) (void)enqueue(t,reply,(size_t)len);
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
    if (command!='t' || leader || (intermed && *intermed) || argcount<1) return 0;
    FT *t=user;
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
static const VTermStateFallbacks fallbacks={.osc=osc_fallback,.apc=apc_fallback,.csi=csi_fallback};

FT *ft_new(int rows, int cols) {
    return ft_new_alloc(rows,cols,NULL);
}
FT *ft_new_alloc(int rows, int cols, const FT_Allocator *allocator) {
    if (rows<1 || rows>GRID_MAX || cols<2 || cols>GRID_MAX) return NULL;
    FT_Allocator a=allocator ? *allocator : (FT_Allocator){NULL,system_alloc,system_free};
    if (!a.alloc || !a.free) return NULL;
    FT *t=a.alloc(a.owner,sizeof *t);
    if (!t) return NULL;
    memset(t,0,sizeof *t); t->allocator=a; t->dirty_all=true;
    t->master=t->channel=t->process=-1;
    t->rows=rows; t->cols=cols; t->cursor_visible=true; t->cursor_shape=1;
    vterm_color_rgb(&t->cursor_color,255,255,255);
    if (setjmp(t->allocation_failure)) { allocation_failed(t); ft_free(t); return NULL; }
    t->vt=vterm_new_with_allocator(rows,cols,(VTermAllocatorFunctions *)&terminal_allocator,t);
    vterm_set_utf8(t->vt,1);
    t->state=vterm_obtain_state(t->vt);
    t->screen=vterm_obtain_screen(t->vt);
    vterm_output_set_callback(t->vt,output,t);
    vterm_screen_set_callbacks(t->screen,&callbacks,t);
    vterm_screen_set_unrecognised_fallbacks(t->screen,&fallbacks,t);
    vterm_screen_enable_altscreen(t->screen,1);
    ft_screen_enable_reflow(t->screen);
    /* One rect per row, so a status line and the prompt stay apart. */
    vterm_screen_set_damage_merge(t->screen,VTERM_DAMAGE_ROW);
    vterm_screen_reset(t->screen,1);
    return t;
}

static bool valid_shell(const char *path) {
    struct stat st;
    return path && path[0]=='/' && !stat(path,&st) && S_ISREG(st.st_mode) && !access(path,X_OK);
}
static struct winsize terminal_winsize(const FT *t) {
    struct winsize size={.ws_row=(unsigned short)t->rows,.ws_col=(unsigned short)t->cols};
    if (t->cell_px_w>0 && t->cell_px_h>0) {
        int w=t->cols*t->cell_px_w, h=t->rows*t->cell_px_h;
        if (w>65535) w=65535;
        if (h>65535) h=65535;
        size.ws_xpixel=(unsigned short)w;
        size.ws_ypixel=(unsigned short)h;
    }
    return size;
}
static void apply_winsize(FT *t) {
    if (t->master<0) return;
    struct winsize size=terminal_winsize(t);
    (void)ioctl(t->master,TIOCSWINSZ,&size);
}
/* Spawns the helper on a new PTY and integration channel. args[0] is the
 * helper; the rest is its command line (see child.c). */
static int spawn(FT *t, const char *helper, char *const args[]) {
    int master=-1, slave=-1, pair[2]={-1,-1};
    struct winsize size=terminal_winsize(t);
    if (openpty(&master,&slave,NULL,NULL,&size)) goto failed;
    if (fcntl(master,F_SETFD,FD_CLOEXEC) || fcntl(slave,F_SETFD,FD_CLOEXEC) ||
        fcntl(master,F_SETFL,O_NONBLOCK) || socketpair(AF_UNIX,SOCK_SEQPACKET|SOCK_CLOEXEC|SOCK_NONBLOCK,0,pair)) goto failed;
#ifdef __linux__
    int one=1;
    if (setsockopt(pair[0],SOL_SOCKET,SO_PASSCRED,&one,sizeof one)) goto failed;
#endif
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions)) goto failed;
    int rc=0;
    for (int fd=0;fd<3;fd++) if (posix_spawn_file_actions_adddup2(&actions,slave,fd)) rc=1;
    if (posix_spawn_file_actions_adddup2(&actions,pair[1],3) ||
        posix_spawn_file_actions_addclosefrom_np(&actions,4)) rc=1;
    if (!rc) rc=posix_spawn(&t->pid,helper,&actions,NULL,args,environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc) { errno=rc; goto failed; }
    close(slave); close(pair[1]); t->master=master; t->channel=pair[0];
    t->process=rediwm_child_open(t->pid);
    if (t->process<0) { ft_close(t,true); t->error="Could not watch terminal process"; return -1; }
    t->changed=true; return 0;
failed:
    if (master>=0) close(master);
    if (slave>=0) close(slave);
    if (pair[0]>=0) close(pair[0]);
    if (pair[1]>=0) close(pair[1]);
    t->pid=0; t->error="Could not launch terminal"; return -1;
}
static int start_shell(FT *t, const char *helper, const char *plugin, const char *directory, const char *launch_mode) {
    if (t->pid) return -1;
#ifndef __linux__
    /* The shell channel authenticates each message with SCM_CREDENTIALS and
     * teardown walks /proc; neither exists here yet, and a terminal without
     * them would be one the Files process cannot vouch for. */
    (void)helper; (void)plugin; (void)directory; (void)launch_mode;
    t->error="The terminal is not available on this system yet";
    return -1;
#endif
    const char *shell=getenv("SHELL");
    char account_buf[16384]; struct passwd account, *found=NULL;
    if (!valid_shell(shell)) {
        if (!getpwuid_r(getuid(),&account,account_buf,sizeof account_buf,&found) && found && valid_shell(found->pw_shell)) shell=found->pw_shell;
        else shell="/bin/sh";
    }
    struct stat st;
    if (!stat(shell,&st)) {
        t->shell_device=st.st_dev;
        t->shell_inode=st.st_ino;
    }
    char *const args[] = {(char *)helper, (char *)launch_mode, (char *)directory, (char *)shell, (char *)plugin, NULL};
    return spawn(t,helper,args);
}
int ft_start(FT *t, const char *helper, const char *plugin, const char *directory, bool scope) {
    return start_shell(t, helper, plugin, directory, scope ? "1" : "0");
}
int ft_start_rediterm(FT *t, const char *helper, const char *directory, char *const argv[]) {
    if (!argv) return start_shell(t, helper, "", directory, "--rediterm");
    if (t->pid) return -1;
#ifndef __linux__
    (void)helper; (void)directory; (void)argv;
    t->error="The terminal is not available on this system yet";
    return -1;
#endif
    size_t count=0;
    while (argv[count]) count++;
    if (!count || count>4096) { t->error="No command to run"; return -1; }
    char **args=calloc(count+5,sizeof *args);
    if (!args) { t->error="Could not launch terminal"; return -1; }
    args[0]=(char *)helper; args[1]="--rediterm"; args[2]=(char *)directory; args[3]="--command";
    memcpy(args+4,argv,count*sizeof *args);
    int rc=spawn(t,helper,args);
    free(args);
    return rc;
}
void ft_resize(FT *t, int rows, int cols) {
    if (!t->vt) return;
    if (rows<1 || rows>GRID_MAX || cols<2 || cols>GRID_MAX || (rows==t->rows && cols==t->cols)) return;
    if (setjmp(t->allocation_failure)) { allocation_failed(t); return; }
    t->rows=rows; t->cols=cols;
    vterm_set_size(t->vt,rows,cols); vterm_screen_flush_damage(t->screen);
    apply_winsize(t);
    mark_all(t);
}
void ft_cell_pixels(FT *t, int width, int height) {
    if (!t || width<1 || height<1 || width>512 || height>512) return;
    if (t->cell_px_w==width && t->cell_px_h==height) return;
    t->cell_px_w=width; t->cell_px_h=height;
    apply_winsize(t);
}
void ft_feed(FT *t, const char *bytes, size_t len) {
    if (!t->vt) return;
    if (setjmp(t->allocation_failure)) { allocation_failed(t); return; }
    vterm_input_write(t->vt,bytes,len); vterm_screen_flush_damage(t->screen);
}
int ft_pty(const FT *t) { return t->master; }
int ft_channel(const FT *t) { return t->channel; }
int ft_exit_fd(const FT *t) { return t->exited ? -1 : t->process; }
bool ft_wants_write(const FT *t) { return t->out_len>0 && !t->eof; }
bool ft_wants_request(const FT *t) { return t->channel>=0 && t->request_queued; }

static void flush_output(FT *t) {
    if (t->master<0 || !t->out_len) return;
    size_t n=t->out_len<READ_BUDGET ? t->out_len : READ_BUDGET;
    ssize_t written=write(t->master,t->output+t->out_start,n);
    if (written>0) { t->out_start+=(size_t)written; t->out_len-=(size_t)written; if (!t->out_len) t->out_start=0; }
    else if (written<0 && errno!=EINTR && errno!=EAGAIN) t->out_len=0;
}
#ifdef __linux__
static void integration(FT *t) {
    for (int i=0;i<32 && t->channel>=0;i++) {
        struct ft_status status;
        struct iovec iov={&status,sizeof status};
        char control[CMSG_SPACE(sizeof(struct ucred))];
        struct msghdr msg={.msg_iov=&iov,.msg_iovlen=1,.msg_control=control,.msg_controllen=sizeof control};
        ssize_t n=recvmsg(t->channel,&msg,MSG_DONTWAIT|MSG_TRUNC);
        if (n<0 && (errno==EAGAIN || errno==EINTR)) break;
        if (n<=0) { close(t->channel); t->channel=-1; t->status.flags=0; t->changed=true; break; }
        bool authenticated=false;
        for (struct cmsghdr *cm=CMSG_FIRSTHDR(&msg);cm;cm=CMSG_NXTHDR(&msg,cm)) {
            if (cm->cmsg_level==SOL_SOCKET && cm->cmsg_type==SCM_CREDENTIALS && cm->cmsg_len>=CMSG_LEN(sizeof(struct ucred))) {
                struct ucred peer; memcpy(&peer,CMSG_DATA(cm),sizeof peer);
                authenticated=peer.uid==getuid() && peer.pid==t->pid;
            }
        }
        if (authenticated && n==sizeof status && !(msg.msg_flags&(MSG_TRUNC|MSG_CTRUNC)) &&
            status.magic==FT_MAGIC && status.serial<=t->serial && memchr(status.path,0,sizeof status.path)) {
            t->status=status; t->changed=true;
        }
    }
    if (t->request_queued && t->channel>=0 &&
        send(t->channel,&t->request,sizeof t->request,MSG_DONTWAIT|MSG_NOSIGNAL)==sizeof t->request) t->request_queued=false;
}
#else
static void integration(FT *t) { (void)t; } /* no channel is ever opened (see ft_start) */
#endif
/* A still-owned (possibly zombie) session leader reserves the session id, so
 * these signals cannot hit a reused pid. Detached setsid jobs are independent.
 * Runs only during session teardown, never on an idle or output path. */
static void signal_session(FT *t, int sig) {
    if (t->pid<=0 || t->exited || getsid(t->pid)!=t->pid) return;
    DIR *proc=opendir("/proc");
    if (!proc) return;
    struct dirent *entry;
    while ((entry=readdir(proc))) {
        char *end; long value=strtol(entry->d_name,&end,10);
        if (!*entry->d_name || *end || value<=0 || value>INT_MAX || value==t->pid) continue;
        pid_t pid=(pid_t)value;
        int member=rediwm_child_open(pid);
        if (member<0) continue;
        if (getsid(pid)==t->pid) (void)rediwm_child_signal(member,sig);
        rediwm_child_close(member);
    }
    closedir(proc);
}
void ft_io(FT *t, bool read_pty, bool write_pty, bool channel, bool exited) {
    if (read_pty && t->master>=0) {
        char bytes[8192];
        for (size_t used=0;used<READ_BUDGET;) {
            ssize_t n=read(t->master,bytes,sizeof bytes);
            if (n<0 && errno==EINTR) continue;
            if (n<0 && errno==EAGAIN) break;
            if (n<=0) { close(t->master); t->master=-1; t->eof=true; t->out_len=0; t->changed=true; t->sync_active=false; break; }
            used+=(size_t)n; ft_feed(t,bytes,(size_t)n);
        }
    }
    if (write_pty) flush_output(t);
    if (channel) integration(t);
    if (exited && t->pid>0 && !t->exited) {
        int status=0;
        /* Readiness of the exit descriptor proves exit; retain the zombie until all remaining
         * members of this terminal's session have received their final signal. */
        signal_session(t,SIGKILL);
        pid_t rc=waitpid(t->pid,&status,WNOHANG);
        if (rc==t->pid || (rc<0 && errno==ECHILD)) {
            t->exited=true; t->exit_status=WIFEXITED(status) ? WEXITSTATUS(status) : 128+WTERMSIG(status);
            if (t->process>=0) rediwm_child_close(t->process);
            t->process=-1;
            t->changed=true;
            t->sync_active=false;
        }
    }
}
bool ft_changed(FT *t) {
    if (t->sync_active) return false;
    bool changed=t->changed;
    t->changed=false;
    return changed;
}
bool ft_take_damage(FT *t, unsigned char *rows, int count) {
    bool all=t->dirty_all;
    for (int row=0;row<count;row++) rows[row]=row<t->rows && row<GRID_MAX && t->dirty_rows[row];
    memset(t->dirty_rows,0,sizeof t->dirty_rows); t->dirty_all=false;
    return all;
}
bool ft_running(const FT *t) { return t->pid>0 && !t->exited; }
int ft_foreground_group(const FT *t) {
    if (!ft_running(t) || t->master<0) return 0;
    pid_t group=tcgetpgrp(t->master);
    return group>0 ? group : 0;
}
/* Whether closing would end work: a foreground job on the PTY, or any other
 * process of the session (background jobs, nested shells, ssh). An idle shell
 * at its prompt is not work. Read from the kernel at the moment of asking, so
 * it cannot be stale, and anything that cannot be established counts as
 * active. Runs only when the window is asked to close. */
bool ft_active(const FT *t) {
    if (!ft_running(t)) return false;
    if (t->master<0 || tcgetpgrp(t->master)!=t->pid || getsid(t->pid)!=t->pid) return true;
    DIR *proc=opendir("/proc");
    if (!proc) return true;
    bool active=false;
    struct dirent *entry;
    while (!active && (entry=readdir(proc))) {
        char *end; long value=strtol(entry->d_name,&end,10);
        if (!*entry->d_name || *end || value<=0 || value>INT_MAX || value==t->pid) continue;
        active=getsid((pid_t)value)==t->pid;
    }
    closedir(proc);
    return active;
}
int ft_leader_pid(const FT *t) { return t->pid; }
bool ft_matches_shell(const FT *t, const char *executable) {
    struct stat st;
    return t->shell_inode && !stat(executable,&st) &&
        st.st_dev==t->shell_device && st.st_ino==t->shell_inode;
}
bool ft_exited(const FT *t) { return t->exited; }
int ft_exit_status(const FT *t) { return t->exit_status; }
const char *ft_error(const FT *t) { return t->error; }
const char *ft_directory_uri(const FT *t) { return t->directory_uri[0] ? t->directory_uri : NULL; }
void ft_set_osc52(FT *t, FT_OscFragment receiver, void *user) {
    t->osc52=receiver;
    t->osc52_user=user;
}
void ft_set_osc133(FT *t, FT_OscFragment receiver, void *user) {
    t->osc133=receiver;
    t->osc133_user=user;
}
void ft_close(FT *t, bool force) {
    if (t->pid>0 && !t->exited) {
        int signal=force ? SIGKILL : SIGHUP;
        signal_session(t,signal);
        if (t->process>=0) (void)rediwm_child_signal(t->process,signal);
        else (void)kill(t->pid,signal);
    }
}
void ft_free(FT *t) {
    if (!t) return;
    ft_close(t,true);
    if (t->pid>0 && !t->exited) (void)waitpid(t->pid,NULL,WNOHANG);
    if (t->master>=0) close(t->master);
    if (t->channel>=0) close(t->channel);
    if (t->process>=0) rediwm_child_close(t->process);
    if (t->vt) vterm_free(t->vt);
    while (t->allocations) terminal_free(t->allocations+1,t);
    ft_free_links(t);
    ft_graphics_free(t);
    t->allocator.free(t->allocator.owner,t);
}
int ft_follow(FT *t, const char *directory) {
    if (!directory || directory[0]!='/' || strlen(directory)>=FT_PATH || t->channel<0) return -1;
    t->request=(struct ft_request){.magic=FT_MAGIC,.serial=++t->serial};
    strcpy(t->request.path,directory); t->request_queued=true;
    integration(t); t->changed=true; return 0;
}
const struct ft_status *ft_status(const FT *t) { return &t->status; }
bool ft_pending(const FT *t) { return t->serial>t->status.serial; }
void ft_palette(FT *t, int index, uint8_t r, uint8_t g, uint8_t b) {
    if (!t->vt) return;
    VTermColor color; vterm_color_rgb(&color,r,g,b);
    if (index>=0 && index<16) vterm_state_set_palette_color(t->state,index,&color);
    else if (index==FT_DEFAULT_FG) vterm_state_set_default_colors(t->state,&color,NULL);
    else if (index==FT_DEFAULT_BG) vterm_state_set_default_colors(t->state,NULL,&color);
    else if (index==FT_CURSOR_COLOR) t->cursor_color=color;
}
bool ft_cell(FT *t, int row, int col, FT_Cell *cell) {
    if (row<0 || row>=t->rows || col<0 || col>=t->cols) return false;
    return ft_cell_at(t,t->line-t->offset+row,col,cell);
}
int64_t ft_line(const FT *t) { return t->line; }
bool ft_cell_at(FT *t, int64_t line_number, int col, FT_Cell *cell) {
    if (!t->vt) return false;
    int count=t->history.count;
    if (line_number<t->line-count || line_number>=t->line+t->rows || col<0 || col>=t->cols) return false;
    VTermScreenCell source={0};
    int pos=count+(int)(line_number-t->line);
    if (pos<count) {
        if (!ft_screen_history_cell(t,pos,col,&source)) return false;
    } else if (!vterm_screen_get_cell(t->screen,(VTermPos){pos-count,col},&source)) return false;
    memset(cell,0,sizeof *cell);
    memcpy(cell->chars,source.chars,sizeof cell->chars);
    cell->width=source.width;
    if (source.chars[0]==UINT32_MAX) cell->width=0;
    cell->attrs=(source.attrs.bold ? FT_BOLD : 0) | (source.attrs.italic ? FT_ITALIC : 0) |
        (source.attrs.underline ? FT_UNDERLINE : 0) | (source.attrs.strike ? FT_STRIKE : 0) |
        (source.attrs.reverse ? FT_REVERSE : 0) | (source.attrs.conceal ? FT_CONCEAL : 0);
    if (source.attrs.underline==VTERM_UNDERLINE_DOUBLE) cell->attrs|=FT_UNDERLINE_DOUBLE;
    else if (source.attrs.underline==VTERM_UNDERLINE_CURLY) cell->attrs|=FT_UNDERLINE_CURLY;
    if (source.attrs.underline) {
        struct ft_underline underline=ft_screen_underline(t,line_number,col);
        if (underline.pattern==4) cell->attrs|=FT_UNDERLINE_DOTTED;
        else if (underline.pattern==5) cell->attrs|=FT_UNDERLINE_DASHED;
        if (underline.color_set) {
            VTermColor color=underline.color;
            if (VTERM_COLOR_IS_INDEXED(&color)) color=indexed_color(t,color.indexed.idx);
            cell->attrs|=FT_UNDERLINE_COLOR;
            cell->ul[0]=color.rgb.red; cell->ul[1]=color.rgb.green; cell->ul[2]=color.rgb.blue;
        }
    }
    VTermColor default_fg,default_bg;
    vterm_state_get_default_colors(t->state,&default_fg,&default_bg);
    if (VTERM_COLOR_IS_DEFAULT_FG(&source.fg)) source.fg=default_fg;
    if (VTERM_COLOR_IS_DEFAULT_BG(&source.bg)) {
        cell->attrs|=FT_BG_DEFAULT;
        source.bg=default_bg;
    }
    if (VTERM_COLOR_IS_INDEXED(&source.fg)) source.fg=indexed_color(t,source.fg.indexed.idx);
    if (VTERM_COLOR_IS_INDEXED(&source.bg)) source.bg=indexed_color(t,source.bg.indexed.idx);
    cell->fg[0]=source.fg.rgb.red; cell->fg[1]=source.fg.rgb.green; cell->fg[2]=source.fg.rgb.blue;
    cell->bg[0]=source.bg.rgb.red; cell->bg[1]=source.bg.rgb.green; cell->bg[2]=source.bg.rgb.blue;
    return true;
}
bool ft_wrapped(FT *t, int row) {
    return ft_wrapped_at(t,t->line-t->offset+row);
}
bool ft_wrapped_at(FT *t, int64_t line_number) {
    if (!t->vt) return false;
    int count=t->history.count;
    if (line_number<t->line-count || line_number>=t->line+t->rows) return false;
    int next=count+(int)(line_number-t->line)+1;
    if (next<count) return ft_screen_history_continuation(t,next);
    const VTermLineInfo *info=next-count<t->rows ? vterm_state_get_lineinfo(t->state,next-count) : NULL;
    return info && info->continuation;
}
int ft_history(const FT *t) { return t->history.count; }
int ft_offset(const FT *t) { return t->offset; }
void ft_scroll(FT *t, int lines) {
    if (t->alternate) return;
    int offset=t->offset+lines;
    if (offset<0) offset=0;
    if (offset>t->history.count) offset=t->history.count;
    if (offset!=t->offset) { t->offset=offset; mark_all(t); }
}
static int control_byte(uint32_t ch) {
    if ((ch>='a' && ch<='z') || (ch>='A' && ch<='Z')) return ch&0x1f;
    switch (ch) {
    case ' ': case '@': return 0;
    case '[': return 0x1b;
    case '\\': return 0x1c;
    case ']': return 0x1d;
    case '^': return 0x1e;
    case '/': case '_': return 0x1f;
    case '?': return 0x7f;
    default: return -1;
    }
}

void ft_key(FT *t, uint32_t sym, const char *text, size_t len, int modifiers) {
    if (!t->vt) return;
    if (t->offset) { t->offset=0; mark_all(t); }
    uint32_t ch=0;
    if (modifiers&(VTERM_MOD_CTRL|VTERM_MOD_ALT)) ch=xkb_keysym_to_utf32(sym);
    if (modifiers&VTERM_MOD_CTRL) {
        if (sym==XKB_KEY_BackSpace) {
            /* Readline binds Meta-Backspace to backward-kill-word. */
            (void)enqueue(t,"\x1b\x7f",2);
            return;
        }
        int byte=control_byte(ch);
        if (byte>=0) {
            /* Send legacy C0 and DEL bytes where libvterm can use CSI u. */
            char bytes[]={0x1b,(char)byte};
            bool alt=modifiers&VTERM_MOD_ALT;
            (void)enqueue(t,bytes+!alt,alt ? 2 : 1);
            return;
        }
    }
    VTermKey key=VTERM_KEY_NONE;
    switch (sym) {
    case XKB_KEY_Return: case XKB_KEY_KP_Enter: key=VTERM_KEY_ENTER; break;
    case XKB_KEY_Tab: case XKB_KEY_ISO_Left_Tab: key=VTERM_KEY_TAB; break;
    case XKB_KEY_BackSpace: key=VTERM_KEY_BACKSPACE; break;
    case XKB_KEY_Escape: key=VTERM_KEY_ESCAPE; break;
    case XKB_KEY_Up: case XKB_KEY_KP_Up: key=VTERM_KEY_UP; break;
    case XKB_KEY_Down: case XKB_KEY_KP_Down: key=VTERM_KEY_DOWN; break;
    case XKB_KEY_Left: case XKB_KEY_KP_Left: key=VTERM_KEY_LEFT; break;
    case XKB_KEY_Right: case XKB_KEY_KP_Right: key=VTERM_KEY_RIGHT; break;
    case XKB_KEY_Insert: case XKB_KEY_KP_Insert: key=VTERM_KEY_INS; break;
    case XKB_KEY_Delete: case XKB_KEY_KP_Delete: key=VTERM_KEY_DEL; break;
    case XKB_KEY_Home: case XKB_KEY_KP_Home: key=VTERM_KEY_HOME; break;
    case XKB_KEY_End: case XKB_KEY_KP_End: key=VTERM_KEY_END; break;
    case XKB_KEY_Page_Up: case XKB_KEY_KP_Page_Up: key=VTERM_KEY_PAGEUP; break;
    case XKB_KEY_Page_Down: case XKB_KEY_KP_Page_Down: key=VTERM_KEY_PAGEDOWN; break;
    default:
        if (sym>=XKB_KEY_F1 && sym<=XKB_KEY_F35) key=VTERM_KEY_FUNCTION(sym-XKB_KEY_F1+1);
        break;
    }
    if (key!=VTERM_KEY_NONE) vterm_keyboard_key(t->vt,key,modifiers);
    else if (modifiers&(VTERM_MOD_CTRL|VTERM_MOD_ALT)) {
        if (ch) vterm_keyboard_unichar(t->vt,ch,modifiers);
    } else {
        /* XKB/compose and IME commits are valid UTF-8. Decode with an explicit
         * bound; malformed input is replaced, never read beyond the slice. */
        for (size_t i=0;i<len;) {
            unsigned char ch=(unsigned char)text[i++]; uint32_t cp=ch; int more=0;
            if (ch>=0xc2 && ch<=0xdf) { cp=ch&31; more=1; }
            else if (ch>=0xe0 && ch<=0xef) { cp=ch&15; more=2; }
            else if (ch>=0xf0 && ch<=0xf4) { cp=ch&7; more=3; }
            else if (ch>=0x80) cp=0xfffd;
            if (i+(size_t)more>len) { cp=0xfffd; more=0; }
            for (int j=0;j<more;j++) {
                unsigned char c=(unsigned char)text[i];
                if ((c&0xc0)!=0x80) { cp=0xfffd; break; }
                cp=(cp<<6)|(c&63); i++;
            }
            if (cp>0x10ffff || (cp>=0xd800 && cp<=0xdfff)) cp=0xfffd;
            vterm_keyboard_unichar(t->vt,cp,0);
        }
    }
}
bool ft_paste(FT *t, const char *bytes, size_t len) {
    if (!t->vt) return false;
    if (len>OUTPUT_BYTES-t->out_len-((OUTPUT_BYTES-t->out_len)>=16 ? 16 : 0) || OUTPUT_BYTES-t->out_len<16) return false;
    if (t->offset) mark_all(t);
    t->offset=0; t->changed=true;
    vterm_keyboard_start_paste(t->vt);
    /* Drop ESC and other control bytes so pasted text cannot close bracketed
     * paste or inject terminal replies. Keep tabs and convert LF to CR. */
    for (size_t i=0;i<len;i++) {
        unsigned char ch=(unsigned char)bytes[i];
        if (ch=='\n') ch='\r';
        if ((ch>=32 && ch!=127) || ch=='\r' || ch=='\t') (void)enqueue(t,(char *)&ch,1);
    }
    vterm_keyboard_end_paste(t->vt); return true;
}
void ft_mouse(FT *t, int row, int col, int button, bool pressed, int modifiers) {
    if (!t->vt) return;
    if (row<0) row=0;
    if (row>=t->rows) row=t->rows-1;
    if (col<0) col=0;
    if (col>=t->cols) col=t->cols-1;
    vterm_mouse_move(t->vt,row,col,modifiers);
    if (button) vterm_mouse_button(t->vt,button,pressed,modifiers);
}
int ft_mouse_mode(const FT *t) { return t->mouse; }
void ft_focus(FT *t, bool focused) {
    if (!t->vt) return;
    if (focused) vterm_state_focus_in(t->state); else vterm_state_focus_out(t->state);
    t->changed=true;
}
bool ft_cursor(const FT *t, int *row, int *col, int *shape) {
    *row=t->cursor.row; *col=t->cursor.col; *shape=t->cursor_shape;
    return !t->exited && t->cursor_visible && !t->offset;
}
const char *ft_title(const FT *t) { return t->title; }
FT_Progress ft_progress(const FT *t) {
    return t->eof || t->exited || !t->progress.state ? (FT_Progress){0,-1} : t->progress;
}
bool ft_alternate(const FT *t) { return t->alternate; }
int ft_rows(const FT *t) { return t->rows; }
int ft_cols(const FT *t) { return t->cols; }
#ifdef FT_TEST
size_t ft_take_output(FT *t, char *bytes, size_t capacity) {
    size_t n=capacity<t->out_len ? capacity : t->out_len;
    memcpy(bytes,t->output+t->out_start,n); t->out_start+=n; t->out_len-=n;
    if (!t->out_len) t->out_start=0;
    return n;
}
#endif
