#include <gio/gio.h>
#include <stdbool.h>

extern bool rediflow_allowed(void *guard);

/* Use the desktop's PowerProfiles API. The service owns authorization and
 * hardware policy. Unavailable and refused requests stop the workflow. */
bool rediflow_set_profile(void *guard, const char *name) {
    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, NULL, NULL);
    if (!bus) return false;
    if (!rediflow_allowed(guard)) {
        g_object_unref(bus);
        return false;
    }
    const char *service = "org.freedesktop.UPower.PowerProfiles";
    GVariant *result = g_dbus_connection_call_sync(bus, service,
        "/org/freedesktop/UPower/PowerProfiles", "org.freedesktop.DBus.Properties",
        "Set", g_variant_new("(ssv)", service, "ActiveProfile", g_variant_new_string(name)),
        G_VARIANT_TYPE_UNIT, G_DBUS_CALL_FLAGS_NONE, 5000, NULL, NULL);
    g_object_unref(bus);
    if (!result) return false;
    g_variant_unref(result);
    return true;
}
