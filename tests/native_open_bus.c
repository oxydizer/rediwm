// A private D-Bus application service checks native Open URI delivery and
// the safe executable fallback. No real application or user bus is touched.
#include <gio/gio.h>
#include <stdio.h>
#include <string.h>

enum behavior { ACCEPT, REFUSE, HOLD };
struct fixture {
    GMainLoop *loop;
    GSubprocess *child;
    GDBusMethodInvocation *held;
    enum behavior behavior;
    const char *uri, *path, *marker;
    unsigned calls;
    gboolean exited, success;
};
static const char xml[] =
    "<node><interface name='org.freedesktop.Application'>"
    "<method name='Open'><arg type='as' direction='in'/>"
    "<arg type='a{sv}' direction='in'/></method></interface></node>";

static void called(GDBusConnection *conn, const gchar *sender, const gchar *path,
        const gchar *iface, const gchar *method, GVariant *params,
        GDBusMethodInvocation *inv, gpointer owner) {
    (void)conn; (void)sender; (void)path; (void)iface;
    struct fixture *f = owner;
    g_assert_cmpstr(method, ==, "Open");
    g_assert_cmpuint(++f->calls, ==, 1);
    GVariant *uris, *platform;
    g_variant_get(params, "(@as@a{sv})", &uris, &platform);
    g_assert_cmpuint(g_variant_n_children(uris), ==, 1);
    const gchar *uri;
    g_variant_get_child(uris, 0, "&s", &uri);
    g_assert_cmpstr(uri, ==, f->uri);
    g_assert_cmpuint(g_variant_n_children(platform), ==, 0);
    g_variant_unref(uris);
    g_variant_unref(platform);
    if (f->behavior == ACCEPT) g_dbus_method_invocation_return_value(inv, g_variant_new("()"));
    else if (f->behavior == REFUSE)
        g_dbus_method_invocation_return_dbus_error(inv, "org.freedesktop.DBus.Error.UnknownMethod", "test refusal");
    else f->held = inv;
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
static void run(struct fixture *f, const char *probe, enum behavior behavior) {
    if (g_file_test(f->marker, G_FILE_TEST_EXISTS)) g_assert_cmpint(remove(f->marker), ==, 0);
    f->calls = 0;
    f->exited = f->success = FALSE;
    f->behavior = behavior;
    GError *error = NULL;
    f->child = g_subprocess_new(G_SUBPROCESS_FLAGS_NONE, &error, probe, "default", f->path, NULL);
    g_assert_no_error(error);
    g_assert_nonnull(f->child);
    g_subprocess_wait_check_async(f->child, NULL, exited, f);
    guint timer = g_timeout_add_seconds(9, timeout, f);
    g_main_loop_run(f->loop);
    g_assert_true(f->exited);
    g_source_remove(timer);
    g_assert_cmpuint(f->calls, ==, 1);
    g_assert_true(f->success == (behavior != HOLD));
    if (behavior == REFUSE) {
        gchar *value = NULL;
        g_assert_true(g_file_get_contents(f->marker, &value, NULL, &error));
        g_assert_no_error(error);
        g_assert_cmpstr(value, ==, f->path);
        g_free(value);
    } else g_assert_false(g_file_test(f->marker, G_FILE_TEST_EXISTS));
    if (behavior == HOLD) {
        g_assert_nonnull(f->held);
        g_dbus_method_invocation_return_value(f->held, g_variant_new("()"));
        f->held = NULL;
    }
    g_clear_object(&f->child);
}

int main(int argc, char **argv) {
    if (argc == 4 && g_str_equal(argv[1], "--child"))
        return g_file_set_contents(argv[2], argv[3], -1, NULL) ? 0 : 1;
    g_assert_cmpint(argc, ==, 2);
    GError *error = NULL;
    gchar *dir = g_dir_make_tmp("rediwm-native-open-XXXXXX", &error);
    g_assert_no_error(error);
    gchar *apps = g_build_filename(dir, "applications", NULL);
    gchar *desktop = g_build_filename(apps, "org.example.App.desktop", NULL);
    gchar *config = g_build_filename(dir, "mimeapps.list", NULL);
    gchar *path = g_build_filename(dir, "test # % file.unknown-native-open", NULL);
    gchar *marker = g_build_filename(dir, "opened", NULL);
    gchar *uri = g_filename_to_uri(path, NULL, &error);
    g_assert_no_error(error);
    g_assert_cmpint(g_mkdir_with_parents(apps, 0700), ==, 0);
    gchar *self = g_canonicalize_filename(argv[0], NULL);
    gchar *entry = g_strdup_printf("[Desktop Entry]\nType=Application\nName=Fixture\n"
        "Exec=\"%s\" --child \"%s\" %%F\nDBusActivatable=true\nMimeType=application/octet-stream;\n", self, marker);
    g_assert_true(g_file_set_contents(desktop, entry, -1, &error));
    g_assert_no_error(error);
    g_assert_true(g_file_set_contents(config,
        "[Default Applications]\napplication/octet-stream=org.example.App.desktop;\n", -1, &error));
    g_assert_no_error(error);
    g_assert_true(g_file_set_contents(path, "", 0, &error));
    g_assert_no_error(error);
    gchar *empty = g_build_filename(dir, "missing", NULL);
    g_setenv("XDG_CONFIG_HOME", dir, TRUE);
    g_setenv("XDG_DATA_HOME", dir, TRUE);
    g_setenv("XDG_CONFIG_DIRS", empty, TRUE);
    g_setenv("XDG_DATA_DIRS", empty, TRUE);
    g_setenv("HOME", dir, TRUE);
    GTestDBus *bus = g_test_dbus_new(G_TEST_DBUS_NONE);
    g_test_dbus_up(bus);
    GDBusConnection *conn = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &error);
    g_assert_no_error(error);
    g_assert_nonnull(conn);
    GVariant *reply = g_dbus_connection_call_sync(conn, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "RequestName", g_variant_new("(su)", "org.example.App", 0),
        G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 3000, NULL, &error);
    g_assert_no_error(error);
    g_assert_nonnull(reply);
    g_variant_unref(reply);
    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(xml, &error);
    g_assert_no_error(error);
    struct fixture f = {.loop = g_main_loop_new(NULL, FALSE), .uri = uri, .path = path, .marker = marker};
    guint registration = g_dbus_connection_register_object(conn, "/org/example/App",
        node->interfaces[0], &methods, &f, NULL, &error);
    g_assert_no_error(error);
    g_assert_cmpuint(registration, >, 0);
    gchar *probe = g_canonicalize_filename(argv[1], NULL);
    run(&f, probe, ACCEPT);
    run(&f, probe, REFUSE);
    run(&f, probe, HOLD);
    g_dbus_connection_unregister_object(conn, registration);
    g_dbus_node_info_unref(node);
    g_main_loop_unref(f.loop);
    g_object_unref(conn);
    g_test_dbus_down(bus);
    g_object_unref(bus);
    g_assert_cmpint(remove(desktop), ==, 0);
    g_assert_cmpint(remove(config), ==, 0);
    g_assert_cmpint(remove(path), ==, 0);
    g_assert_cmpint(remove(apps), ==, 0);
    g_assert_cmpint(remove(dir), ==, 0);
    g_free(probe); g_free(self); g_free(entry); g_free(uri);
    g_free(path); g_free(marker); g_free(empty); g_free(desktop); g_free(config); g_free(apps); g_free(dir);
    g_print("PASS: native application Open, explicit rejection fallback, and no duplicate launch on uncertain timeout\n");
}
