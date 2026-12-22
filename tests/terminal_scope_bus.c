// Isolated fake systemd user manager. No host bus or real units are touched.
#include <gio/gio.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

enum behavior { ACCEPT, REFUSE, HOLD };
struct fixture {
    GMainLoop *loop;
    GSubprocess *child;
    GDBusMethodInvocation *held;
    enum behavior behavior;
    const char *dir;
    guint32 pid;
    unsigned calls;
    gboolean exited, success;
};

static const char xml[] =
    "<node><interface name='org.freedesktop.systemd1.Manager'>"
    "<method name='StartTransientUnit'><arg type='s' direction='in'/>"
    "<arg type='s' direction='in'/><arg type='a(sv)' direction='in'/>"
    "<arg type='a(sa(sv))' direction='in'/><arg type='o' direction='out'/>"
    "</method></interface></node>";

static void called(GDBusConnection *conn, const gchar *sender, const gchar *path,
        const gchar *iface, const gchar *method, GVariant *params,
        GDBusMethodInvocation *inv, gpointer owner) {
    (void)conn; (void)sender; (void)path; (void)iface;
    struct fixture *f = owner;
    g_assert_cmpstr(method, ==, "StartTransientUnit");
    g_assert_cmpuint(++f->calls, ==, 1);
    g_assert_true(g_dbus_message_get_flags(g_dbus_method_invocation_get_message(inv)) &
        G_DBUS_MESSAGE_FLAGS_NO_AUTO_START);
    const gchar *name, *mode;
    GVariant *props, *aux;
    g_variant_get(params, "(&s&s@a(sv)@a(sa(sv)))", &name, &mode, &props, &aux);
    gchar *expected = g_strdup_printf("app-rediwm-files-terminal-%u.scope", f->pid);
    g_assert_cmpstr(name, ==, expected);
    g_free(expected);
    g_assert_cmpstr(mode, ==, "fail");
    g_assert_cmpuint(g_variant_n_children(aux), ==, 0);
    g_assert_cmpuint(g_variant_n_children(props), ==, 3);
    GVariantIter iter;
    g_variant_iter_init(&iter, props);
    const gchar *key;
    GVariant *value;
    unsigned seen = 0;
    while (g_variant_iter_next(&iter, "(&sv)", &key, &value)) {
        if (g_str_equal(key, "PIDs")) {
            g_assert_true(g_variant_is_of_type(value, G_VARIANT_TYPE("au")));
            g_assert_cmpuint(g_variant_n_children(value), ==, 1);
            guint32 pid;
            g_variant_get_child(value, 0, "u", &pid);
            g_assert_cmpuint(pid, ==, f->pid);
            seen |= 1;
        } else if (g_str_equal(key, "Slice")) {
            g_assert_cmpstr(g_variant_get_string(value, NULL), ==, "app.slice");
            seen |= 2;
        } else if (g_str_equal(key, "CollectMode")) {
            g_assert_cmpstr(g_variant_get_string(value, NULL), ==, "inactive-or-failed");
            seen |= 4;
        } else g_assert_not_reached();
        g_variant_unref(value);
    }
    g_assert_cmpuint(seen, ==, 7);
    g_variant_unref(props);
    g_variant_unref(aux);
    if (f->behavior == HOLD) {
        f->held = inv;
    } else if (f->behavior == REFUSE) {
        g_dbus_method_invocation_return_dbus_error(inv, "org.freedesktop.systemd1.Error.Failed", "test refusal");
    } else {
        gchar *marker = g_build_filename(f->dir, "placed", NULL);
        g_assert_true(g_file_set_contents(marker, "", 0, NULL));
        g_free(marker);
        g_dbus_method_invocation_return_value(inv, g_variant_new("(o)", "/org/freedesktop/systemd1/job/1"));
    }
}
static const GDBusInterfaceVTable methods = {.method_call = called};

static void exited(GObject *obj, GAsyncResult *result, gpointer owner) {
    struct fixture *f = owner;
    GError *error = NULL;
    f->success = g_subprocess_wait_check_finish(G_SUBPROCESS(obj), result, &error);
    g_clear_error(&error);
    f->exited = TRUE;
    g_main_loop_quit(f->loop);
}
static gboolean timeout(gpointer owner) {
    struct fixture *f = owner;
    g_subprocess_force_exit(f->child);
    g_main_loop_quit(f->loop);
    return G_SOURCE_REMOVE;
}

static void run(struct fixture *f, const char *helper, const char *self, enum behavior behavior,
        gboolean expect_call, const char *mode) {
    GError *error = NULL;
    gchar *marker = g_build_filename(f->dir, "placed", NULL);
    if (g_file_test(marker, G_FILE_TEST_EXISTS)) g_assert_cmpint(remove(marker), ==, 0);
    g_free(marker);
    f->calls = 0;
    f->exited = f->success = FALSE;
    f->behavior = behavior;
    gint64 started = g_get_monotonic_time();
    f->child = g_subprocess_new(G_SUBPROCESS_FLAGS_NONE, &error, helper, mode, f->dir,
        "--external", self, behavior == ACCEPT && expect_call ? "--check-placed" : "--check-unplaced", NULL);
    g_assert_no_error(error);
    g_assert_nonnull(f->child);
    if (expect_call) {
        const char *identifier = g_subprocess_get_identifier(f->child);
        g_assert_nonnull(identifier);
        f->pid = (guint32)g_ascii_strtoull(identifier, NULL, 10);
        g_assert_cmpuint(f->pid, >, 0);
    }
    g_subprocess_wait_check_async(f->child, NULL, exited, f);
    guint timer = g_timeout_add_seconds(5, timeout, f);
    g_main_loop_run(f->loop);
    g_assert_true(f->exited && f->success);
    g_source_remove(timer);
    g_assert_cmpuint(f->calls, ==, expect_call ? 1 : 0);
    if (behavior == HOLD) {
        g_assert_cmpint(g_get_monotonic_time() - started, >=, G_TIME_SPAN_SECOND);
        g_assert_nonnull(f->held);
        g_dbus_method_invocation_return_dbus_error(f->held, "org.freedesktop.systemd1.Error.Failed", "late reply");
        f->held = NULL;
    }
    g_clear_object(&f->child);
}

int main(int argc, char **argv) {
    if (argc == 2 && g_str_has_prefix(argv[1], "--check-"))
        return g_file_test("placed", G_FILE_TEST_EXISTS) == g_str_equal(argv[1], "--check-placed") ? 0 : 1;
    g_assert_cmpint(argc, ==, 2);
    GTestDBus *bus = g_test_dbus_new(G_TEST_DBUS_NONE);
    g_test_dbus_up(bus);
    GError *error = NULL;
    GDBusConnection *conn = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &error);
    g_assert_no_error(error);
    g_assert_nonnull(conn);
    GVariant *reply = g_dbus_connection_call_sync(conn, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "RequestName", g_variant_new("(su)", "org.freedesktop.systemd1", 0),
        G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 3000, NULL, &error);
    g_assert_no_error(error);
    g_assert_nonnull(reply);
    g_variant_unref(reply);
    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(xml, &error);
    g_assert_no_error(error);
    struct fixture f = {.loop = g_main_loop_new(NULL, FALSE), .dir = g_dir_make_tmp("rediwm-terminal-scope-XXXXXX", &error)};
    g_assert_no_error(error);
    guint registration = g_dbus_connection_register_object(conn, "/org/freedesktop/systemd1",
        node->interfaces[0], &methods, &f, NULL, &error);
    g_assert_no_error(error);
    g_assert_cmpuint(registration, >, 0);
    gchar *self = g_canonicalize_filename(argv[0], NULL);
    gchar *helper = g_canonicalize_filename(argv[1], NULL);
    run(&f, helper, self, ACCEPT, TRUE, "1");
    run(&f, helper, self, REFUSE, TRUE, "1");
    run(&f, helper, self, HOLD, TRUE, "1");
    run(&f, helper, self, ACCEPT, FALSE, "0");
    g_free(self);
    g_free(helper);
    g_assert_cmpint(remove(f.dir), ==, 0);
    g_free((gpointer)f.dir);
    g_main_loop_unref(f.loop);
    g_dbus_connection_unregister_object(conn, registration);
    g_dbus_node_info_unref(node);
    g_object_unref(conn);
    g_test_dbus_down(bus);
    g_object_unref(bus);
    g_print("PASS: terminal scope placement, refusal, timeout and disabled mode on private bus\n");
}
