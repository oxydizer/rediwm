/* Standalone private-bus integration test. No real UDisks or disks. */
#include "volumes.h"
#include <gio/gio.h>
#include <string.h>
#define UD_NAME "org.freedesktop.UDisks2"
#define UD_ROOT "/org/freedesktop/UDisks2"
#define UD_FILESYSTEM UD_NAME ".Filesystem"
#include <assert.h>
#include <stdio.h>
#include <poll.h>

static const char xml[] =
    "<node><interface name='org.freedesktop.DBus.ObjectManager'>"
    "<method name='GetManagedObjects'><arg type='a{oa{sa{sv}}}' direction='out'/></method>"
    "</interface><interface name='org.freedesktop.UDisks2.Filesystem'>"
    "<method name='Unmount'><arg type='a{sv}' direction='in'/></method>"
    "</interface></node>";
static const char object[] = UD_ROOT "/block_devices/test";
static unsigned calls;
static GDBusMethodInvocation *held;

static void method(GDBusConnection *connection, const gchar *sender,
                   const gchar *path, const gchar *iface, const gchar *name,
                   GVariant *params, GDBusMethodInvocation *inv, gpointer data)
{
    (void)connection; (void)sender; (void)path; (void)iface; (void)data;
    if (!strcmp(name, "GetManagedObjects")) {
        GVariantBuilder objects, interfaces, properties;
        g_variant_builder_init(&objects, G_VARIANT_TYPE("a{oa{sa{sv}}}"));
        g_variant_builder_init(&interfaces, G_VARIANT_TYPE("a{sa{sv}}"));
        g_variant_builder_init(&properties, G_VARIANT_TYPE("a{sv}"));
        g_variant_builder_add(&interfaces, "{sa{sv}}", UD_FILESYSTEM, &properties);
        g_variant_builder_add(&objects, "{oa{sa{sv}}}", object, &interfaces);
        g_dbus_method_invocation_return_value(inv, g_variant_new("(a{oa{sa{sv}}})", &objects));
        return;
    }
    assert(!strcmp(name, "Unmount"));
    GVariant *options = g_variant_get_child_value(params, 0);
    assert(g_variant_n_children(options) == 0);
    g_variant_unref(options);
    switch (++calls) {
    case 1: g_dbus_method_invocation_return_value(inv, g_variant_new("()")); break;
    case 2: g_dbus_method_invocation_return_dbus_error(inv, UD_NAME ".Error.DeviceBusy", "busy"); break;
    case 3: g_dbus_method_invocation_return_dbus_error(inv, UD_NAME ".Error.NotAuthorizedDismissed", "canceled"); break;
    case 4: held = inv; break;
    default: assert(0);
    }
}

static const GDBusInterfaceVTable vtable = { .method_call = method };

static vol_result wait_result(vol_monitor *m)
{
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    vol_result result;
    while (g_get_monotonic_time() < deadline) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        vol_clear_wake(m);
        if (vol_next_result(m, &result)) return result;
        g_usleep(1000);
    }
    fprintf(stderr, "Timed out waiting for result (calls=%u)\n", calls);
    abort();
}

void rediwm_test_volume_operations(void)
{
    GTestDBus *bus = g_test_dbus_new(G_TEST_DBUS_NONE);
    g_test_dbus_up(bus);
    const char *address = g_test_dbus_get_bus_address(bus);
    assert(g_setenv("DBUS_SYSTEM_BUS_ADDRESS", address, TRUE));
    GError *error = NULL;
    GDBusConnection *server = g_dbus_connection_new_for_address_sync(address,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
        NULL, NULL, &error);
    assert(server && !error);
    g_dbus_connection_set_exit_on_close(server, FALSE);
    GDBusNodeInfo *info = g_dbus_node_info_new_for_xml(xml, &error);
    assert(info && !error);
    assert(g_dbus_connection_register_object(server, UD_ROOT, info->interfaces[0], &vtable, NULL, NULL, &error));
    assert(g_dbus_connection_register_object(server, object, info->interfaces[1], &vtable, NULL, NULL, &error));
    GVariant *reply = g_dbus_connection_call_sync(server, "org.freedesktop.DBus",
        "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
        g_variant_new("(su)", UD_NAME, 0u), G_VARIANT_TYPE("(u)"),
        G_DBUS_CALL_FLAGS_NONE, 5000, NULL, &error);
    assert(reply && !error);
    guint32 ownership;
    g_variant_get(reply, "(u)", &ownership);
    assert(ownership == 1);
    g_variant_unref(reply);

    vol_monitor *m = vol_start();
    assert(m);
    const char *codes[] = { "", UD_NAME ".Error.DeviceBusy", UD_NAME ".Error.NotAuthorizedDismissed" };
    for (unsigned i = 0; i < 3; ++i) {
        assert(vol_try_unmount(m, object));
        vol_result result = wait_result(m);
        assert(result.unmount && !strcmp(result.object, object));
        assert(result.ok == (i == 0));
        assert(!strcmp(result.code, codes[i]));
        assert(!vol_next_result(m, &result));
    }
    assert(vol_try_unmount(m, object));
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (!held && g_get_monotonic_time() < deadline) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        g_usleep(1000);
    }
    assert(held);
    assert(g_dbus_connection_close_sync(server, NULL, &error));
    assert(!error);
    vol_result result = wait_result(m);
    assert(result.unmount && !result.ok && !strcmp(result.object, object));
    assert(!vol_next_result(m, &result));
    g_object_unref(held);
    /* Duplicate the eventfd is not a retirement oracle: wait for the original
     * descriptor to close, without touching the released monitor. */
    int fd = vol_wake_fd(m);
    vol_stop(m);
    deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    struct pollfd p = { .fd = fd, .events = POLLIN };
    do {
        while (g_main_context_iteration(NULL, FALSE)) {}
        p.revents = 0;
        poll(&p, 1, 0);
        if (p.revents & POLLNVAL) break;
        g_usleep(1000);
    } while (g_get_monotonic_time() < deadline);
    assert(p.revents & POLLNVAL);
    g_dbus_node_info_unref(info);
    g_object_unref(server);
    g_test_dbus_down(bus);
    g_object_unref(bus);
    puts("PASS: private D-Bus success, busy, authorization cancellation, disconnect, retirement");
}
