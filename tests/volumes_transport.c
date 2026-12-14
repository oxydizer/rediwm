#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
/* Standalone white-box transport test; no system bus or real disks.
 * Build with cc and pkg-config gio-2.0. Never link into production.
 */
#include <stdlib.h>
#include <assert.h>
#include <stdio.h>

static int fail_allocation;
static void *test_calloc(size_t n, size_t size)
{
    return fail_allocation ? NULL : calloc(n, size);
}
#define calloc test_calloc
#include "../src/storage/volumes.c"
#undef calloc

static void init(vol_monitor *m)
{
    memset(m, 0, sizeof *m);
    g_mutex_init(&m->lock);
    g_queue_init(&m->results);
    m->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    assert(m->wake_fd >= 0);
    m->context = g_main_context_new();
    m->loop = g_main_loop_new(m->context, FALSE);
}

static void cleanup(vol_monitor *m)
{
    assert(m->outstanding == 0);
    for (GList *link; (link = g_queue_pop_head_link(&m->results));)
        free(link->data);
    g_main_loop_unref(m->loop);
    g_main_context_unref(m->context);
    g_mutex_clear(&m->lock);
    close(m->wake_fd);
}

static void expect_result(vol_monitor *m, const char *id, int unmount)
{
    vol_result result;
    assert(vol_next_result(m, &result));
    assert(strcmp(result.object, id) == 0);
    assert(result.unmount == unmount);
    assert(!result.ok);
    assert(strcmp(result.code, "rediwm.Error.Gone") == 0);
}

int main(void)
{
    command mode = {0};
    GVariantBuilder options;
    assert(command_options(&mode, &options) == G_DBUS_CALL_FLAGS_ALLOW_INTERACTIVE_AUTHORIZATION);
    GVariant *dict = g_variant_ref_sink(g_variant_builder_end(&options));
    assert(g_variant_n_children(dict) == 0);
    g_variant_unref(dict);
    mode.automatic = TRUE;
    assert(command_options(&mode, &options) == G_DBUS_CALL_FLAGS_NONE);
    dict = g_variant_ref_sink(g_variant_builder_end(&options));
    gboolean no_prompt = FALSE;
    assert(g_variant_lookup(dict, "auth.no_user_interaction", "b", &no_prompt) && no_prompt);
    assert(g_variant_n_children(dict) == 1);
    g_variant_unref(dict);
    vol_monitor m;
    vol_result result;
    init(&m);
    GDBusObject *first = G_DBUS_OBJECT(g_dbus_object_skeleton_new("/a"));
    GDBusObject *replacement = G_DBUS_OBJECT(g_dbus_object_skeleton_new("/a"));
    uint64_t token = incarnation(&m, first);
    assert(token != 0 && incarnation(&m, first) == token);
    assert(incarnation(&m, replacement) != token);
    g_object_unref(first);
    g_object_unref(replacement);
    assert(!vol_try_mount(&m, "invalid"));
    assert(!vol_try_unmount(&m, NULL));
    fail_allocation = 1;
    assert(!vol_try_mount(&m, "/a"));
    assert(!vol_try_unmount(&m, "/b"));
    assert(m.outstanding == 0);
    assert(!g_main_context_pending(m.context));
    assert(!vol_next_result(&m, &result));
    fail_allocation = 0;
    assert(vol_try_mount(&m, "/a"));
    assert(vol_try_unmount(&m, "/b"));
    assert(m.outstanding == 2);
    /* Retirement must not abandon commands that have not dispatched. */
    vol_stop(&m);
    assert(g_main_context_iteration(m.context, FALSE));
    assert(m.retiring);
    assert(m.outstanding == 2);
    /* Completion must not depend on another application allocation. */
    fail_allocation = 1;
    g_main_loop_run(m.loop);
    assert(m.outstanding == 0);
    expect_result(&m, "/a", 0);
    expect_result(&m, "/b", 1);
    assert(!vol_next_result(&m, &result));
    fail_allocation = 0;
    cleanup(&m);

    init(&m);
    assert(!vol_try_auto_mount(&m, "/a", 1, 1, 1));
    vol_set_automatic(&m, 1);
    assert(!vol_try_auto_mount(&m, "/a", 0, 1, 1));
    assert(!vol_try_auto_mount(&m, "/a", 1, 0, 1));
    assert(!vol_try_auto_mount(&m, "/a", 1, 1, 0));
    assert(vol_try_auto_mount(&m, "/a", 1, 1, 1));
    assert(g_main_context_iteration(m.context, FALSE));
    assert(vol_next_result(&m, &result));
    assert(!result.ok && !strcmp(result.code, "rediwm.Error.StaleAutomaticMount"));
    cleanup(&m);

    /* Revocation after admission must complete without dispatch. */
    init(&m);
    vol_set_automatic(&m, 1);
    assert(vol_try_auto_mount(&m, "/a", 1, 1, 1));
    vol_set_automatic(&m, 0);
    assert(g_main_context_iteration(m.context, FALSE));
    assert(vol_next_result(&m, &result));
    assert(!result.ok && !strcmp(result.code, "rediwm.Error.StaleAutomaticMount"));
    assert(!vol_next_result(&m, &result));
    cleanup(&m);

    /* Model an in-flight callback and an unread completion at retirement. */
    init(&m);
    command *cmd = calloc(1, sizeof *cmd);
    assert(cmd);
    cmd->m = &m;
    m.outstanding = 1;
    assert(quit_loop(&m) == G_SOURCE_REMOVE);
    assert(m.retiring && m.outstanding == 1);
    memset(&result, 0, sizeof result);
    result.unmount = 1;
    result.ok = 1;
    copy_path(result.object, sizeof result.object, "/c");
    push_result(cmd, &result);
    assert(m.outstanding == 0);
    assert(g_queue_get_length(&m.results) == 1);
    cleanup(&m);
    puts("PASS: rejection, allocation failure, queued retirement, exactly-once Gone, unread completion cleanup");
    return 0;
}
