#pragma once
#include <xcb/xcb.h>
#include <wayland-server-core.h>

struct server;
xcb_atom_t xwm_atom(xcb_connection_t *, const char *);
struct xselections;
struct xselections *xselections_start(struct server *, xcb_connection_t *, xcb_window_t, xcb_window_t);
void xselections_event(struct xselections *, xcb_generic_event_t *);
void xselections_finish(struct xselections *);
