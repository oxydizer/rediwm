/* Exercise the production storage monitor on a private D-Bus. */
#include "volumes.h"
#include <fcntl.h>
#include <gio/gio.h>
#include <stdlib.h>
#include <string.h>

#define ROOT "/org/freedesktop/UDisks2"
#define OBJECT ROOT "/block_devices/test1"
#define BLOCK "org.freedesktop.UDisks2.Block"
#define FILESYSTEM "org.freedesktop.UDisks2.Filesystem"
#define MOUNT_POINT "/media/User Disk"

static GVariant *mount_points(gboolean mounted)
{
    const char *const mount[] = { MOUNT_POINT, NULL };
    return g_variant_new_bytestring_array(mount, mounted ? 1 : 0);
}

static void get_objects(GDBusConnection *bus, const char *sender, const char *path,
                        const char *interface, const char *method, GVariant *parameters,
                        GDBusMethodInvocation *call, gpointer data)
{
    (void)bus; (void)sender; (void)path; (void)interface; (void)method; (void)parameters; (void)data;
    GVariantBuilder objects, interfaces, block, filesystem;
    g_variant_builder_init(&objects, G_VARIANT_TYPE("a{oa{sa{sv}}}"));
    g_variant_builder_init(&interfaces, G_VARIANT_TYPE("a{sa{sv}}"));
    g_variant_builder_init(&block, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_init(&filesystem, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_add(&block, "{sv}", "Device", g_variant_new_bytestring("/dev/test1"));
    g_variant_builder_add(&block, "{sv}", "PreferredDevice", g_variant_new_bytestring("/dev/disk/by-id/test"));
    g_variant_builder_add(&block, "{sv}", "IdUUID", g_variant_new_string("fixture-uuid"));
    g_variant_builder_add(&block, "{sv}", "IdLabel", g_variant_new_string("Fixture"));
    g_variant_builder_add(&block, "{sv}", "IdType", g_variant_new_string("ext4"));
    g_variant_builder_add(&filesystem, "{sv}", "MountPoints", mount_points(FALSE));
    g_variant_builder_add(&interfaces, "{sa{sv}}", BLOCK, &block);
    g_variant_builder_add(&interfaces, "{sa{sv}}", FILESYSTEM, &filesystem);
    g_variant_builder_add(&objects, "{oa{sa{sv}}}", OBJECT, &interfaces);
    g_dbus_method_invocation_return_value(call, g_variant_new("(a{oa{sa{sv}}})", &objects));
}

static void changed_mount(GDBusConnection *bus, gboolean mounted)
{
    GVariantBuilder props, invalidated;
    g_variant_builder_init(&props, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_init(&invalidated, G_VARIANT_TYPE("as"));
    g_variant_builder_add(&props, "{sv}", "MountPoints", mount_points(mounted));
    g_assert_true(g_dbus_connection_emit_signal(bus, NULL, OBJECT, "org.freedesktop.DBus.Properties",
        "PropertiesChanged", g_variant_new("(sa{sv}as)", FILESYSTEM, &props, &invalidated), NULL));
}

static void wait_record(vol_monitor *monitor, const char *mount)
{
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    while (g_get_monotonic_time() < deadline) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        vol_clear_wake(monitor);
        vol_record *records = NULL;
        size_t count = 0;
        if (vol_take(monitor, &records, &count)) {
            if (mount == NULL) {
                g_assert_cmpuint(count, ==, 0);
            } else {
                g_assert_cmpuint(count, ==, 1);
                g_assert_cmpstr(records[0].object, ==, OBJECT);
                g_assert_cmpstr(records[0].uuid, ==, "fixture-uuid");
                g_assert_cmpstr(records[0].label, ==, "Fixture");
                g_assert_cmpstr(records[0].preferred_device, ==, "/dev/disk/by-id/test");
                g_assert_cmpstr(records[0].mount, ==, mount);
            }
            free(records);
            return;
        }
        g_usleep(1000);
    }
    g_error("Storage monitor did not publish the expected state");
}

static void stop_monitor(vol_monitor *monitor)
{
    int fd = vol_wake_fd(monitor);
    gint64 deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
    vol_stop(monitor);
    while (g_get_monotonic_time() < deadline) {
        while (g_main_context_iteration(NULL, FALSE)) {}
        if (fcntl(fd, F_GETFD) < 0)
            return;
        g_usleep(1000);
    }
    g_error("Storage monitor did not close its wake descriptor");
}

void rediwm_test_volume_monitor(void)
{
    GTestDBus *fixture = g_test_dbus_new(G_TEST_DBUS_NONE);
    g_test_dbus_up(fixture);
    g_setenv("DBUS_SYSTEM_BUS_ADDRESS", g_test_dbus_get_bus_address(fixture), TRUE);
    GError *error = NULL;
    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &error);
    g_assert_no_error(error);
    g_dbus_connection_set_exit_on_close(bus, FALSE);
    GVariant *reply = g_dbus_connection_call_sync(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "RequestName", g_variant_new("(su)", "org.freedesktop.UDisks2", 0u),
        G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, 3000, NULL, &error);
    g_assert_no_error(error);
    g_variant_unref(reply);

    const char *xml = "<node><interface name='org.freedesktop.DBus.ObjectManager'>"
        "<method name='GetManagedObjects'><arg direction='out' type='a{oa{sa{sv}}}'/></method></interface></node>";
    GDBusNodeInfo *node = g_dbus_node_info_new_for_xml(xml, &error);
    g_assert_no_error(error);
    const GDBusInterfaceVTable vtable = { .method_call = get_objects };
    guint registration = g_dbus_connection_register_object(bus, ROOT, node->interfaces[0], &vtable, NULL, NULL, &error);
    g_assert_no_error(error);
    g_assert_cmpuint(registration, !=, 0);

    vol_monitor *monitor = vol_start();
    g_assert_nonnull(monitor);
    wait_record(monitor, "");
    changed_mount(bus, TRUE);
    wait_record(monitor, MOUNT_POINT);
    changed_mount(bus, FALSE);
    wait_record(monitor, "");
    const char *const interfaces[] = { BLOCK, FILESYSTEM, NULL };
    g_assert_true(g_dbus_connection_emit_signal(bus, NULL, ROOT, "org.freedesktop.DBus.ObjectManager",
        "InterfacesRemoved", g_variant_new("(o^as)", OBJECT, interfaces), NULL));
    wait_record(monitor, NULL);
    stop_monitor(monitor);
    monitor = vol_start();
    g_assert_nonnull(monitor);
    stop_monitor(monitor);

    g_dbus_connection_unregister_object(bus, registration);
    g_dbus_node_info_unref(node);
    g_dbus_connection_close_sync(bus, NULL, NULL);
    g_object_unref(bus);
    g_test_dbus_down(fixture);
    g_object_unref(fixture);
    g_print("Desktop storage monitor: mount updates, removal and prompt retirement passed\n");
}
