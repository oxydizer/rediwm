// Two windows; prints their serials and DRI3's layout lists on request.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <xcb/composite.h>
#include <xcb/dri3.h>
#include <xcb/xcb.h>
static xcb_connection_t *c;
static void list(const char *name, xcb_window_t w) {
    xcb_generic_error_t *e = NULL;
    xcb_dri3_get_supported_modifiers_reply_t *r = xcb_dri3_get_supported_modifiers_reply(c, xcb_dri3_get_supported_modifiers(c, w, 24, 32), &e);
    if (!r) { printf("%s error %d\n", name, e ? e->error_code : -1); return; }
    printf("%s window", name);
    uint64_t *m = xcb_dri3_get_supported_modifiers_window_modifiers(r);
    for (uint32_t i = 0; i < r->num_window_modifiers; i++) printf(" %016lx", m[i]);
    printf(" screen");
    m = xcb_dri3_get_supported_modifiers_screen_modifiers(r);
    for (uint32_t i = 0; i < r->num_screen_modifiers; i++) printf(" %016lx", m[i]);
    printf("\n");
}
int main(void) {
    c = xcb_connect(NULL, NULL);
    if (xcb_connection_has_error(c)) { puts("no connection"); return 1; }
    xcb_screen_t *s = xcb_setup_roots_iterator(xcb_get_setup(c)).data;
    free(xcb_composite_query_version_reply(c, xcb_composite_query_version(c, 0, 4), NULL));
    xcb_composite_redirect_subwindows(c, s->root, XCB_COMPOSITE_REDIRECT_MANUAL);
    uint32_t mask = XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY | XCB_EVENT_MASK_SUBSTRUCTURE_REDIRECT;
    xcb_change_window_attributes(c, s->root, XCB_CW_EVENT_MASK, &mask);
    xcb_dri3_query_version_reply_t *v = xcb_dri3_query_version_reply(c, xcb_dri3_query_version(c, 1, 2), NULL);
    printf("dri3 %d.%d depth %d\n", v ? (int)v->major_version : -1, v ? (int)v->minor_version : -1, s->root_depth); fflush(stdout);
    if (!v) return 1;
    xcb_window_t w[3];
    for (int i = 0; i < 3; i++) {
        w[i] = xcb_generate_id(c);
        // The third is a child over the whole first, like Wine's client window.
        xcb_create_window(c, 24, w[i], i == 2 ? w[0] : s->root, 0, 0, i == 1 ? 200 : 640, i == 1 ? 100 : 480, 0, XCB_WINDOW_CLASS_INPUT_OUTPUT, s->root_visual, 0, NULL);
        xcb_map_window(c, w[i]);
    }
    xcb_flush(c);
    xcb_intern_atom_reply_t *a = xcb_intern_atom_reply(c, xcb_intern_atom(c, 0, 17, "WL_SURFACE_SERIAL"), NULL);
    char line[64];
    usleep(500000);
    while (fgets(line, sizeof line, stdin)) {
        xcb_generic_event_t *e;
        while ((e = xcb_poll_for_event(c))) {
            if ((e->response_type & 0x7f) == XCB_CLIENT_MESSAGE) {
                xcb_client_message_event_t *m = (void *)e;
                if (m->type == a->atom) printf("serial %s %u\n", m->window == w[0] ? "game" : m->window == w[1] ? "other" : "?", m->data.data32[0]);
            }
            free(e);
        }
        list("game", w[0]); list("other", w[1]); list("child", w[2]); puts("done"); fflush(stdout);
    }
    return 0;
}
