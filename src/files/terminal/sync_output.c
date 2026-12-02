#define _POSIX_C_SOURCE 200809L
#include "engine_internal.h"
#include "vterm_internal.h"
#include <time.h>

enum { SYNC_TIMEOUT_MS=200 };

static FT *terminal(VTermState *state) {
    VTermScreen *screen=state->vt->screen;
    return screen ? vterm_screen_get_cbdata(screen) : NULL;
}

static int64_t now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC,&ts)!=0) return -1;
    return (int64_t)ts.tv_sec*1000+ts.tv_nsec/1000000;
}

void ft_sync_enable(FT *t) { t->sync_enabled=true; }
int64_t ft_sync_deadline(const FT *t) { return t->sync_active ? t->sync_until : 0; }

void ft_sync_expire(FT *t, int64_t now) {
    if (t->sync_active && now>=t->sync_until) t->sync_active=false;
}

void ft_sync_presented(FT *t) {
    if (!t->sync_active) t->sync_until=0;
}

void ft_vterm_sync_set(VTermState *state, int enabled) {
    FT *t=terminal(state);
    if (!t || !t->sync_enabled) return;
    if (!enabled) {
        t->sync_active=false;
        return;
    }
    const int64_t now=now_ms();
    if (now<0) return;
    /* Repeated sets and adjacent batches cannot renew the hold before the
     * host has had a chance to present. */
    if (!t->sync_until) t->sync_until=now+SYNC_TIMEOUT_MS;
    t->sync_active=now<t->sync_until;
}

int ft_vterm_sync_status(VTermState *state) {
    FT *t=terminal(state);
    if (!t || !t->sync_enabled) return 0;
    ft_sync_expire(t,now_ms());
    return t->sync_active ? 1 : 2;
}
