#include <gio/gio.h>
#include <string.h>
#include <stdbool.h>

extern bool rediflow_allowed(void *guard);

/* Take one NetworkManager snapshot. A missing service is an error, even
 * when the condition asks whether a network is NOT connected. */
int rediflow_wifi_matches(const char *name, size_t length) {
    g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, NULL, NULL);
    if (!bus) return -1;
    g_autoptr(GVariant) result = g_dbus_connection_call_sync(bus,
        "org.freedesktop.NetworkManager", "/org/freedesktop",
        "org.freedesktop.DBus.ObjectManager", "GetManagedObjects", NULL,
        G_VARIANT_TYPE("(a{oa{sa{sv}}})"), G_DBUS_CALL_FLAGS_NONE, 3000, NULL, NULL);
    if (!result) return -1;
    g_autoptr(GVariant) objects = g_variant_get_child_value(result, 0);
    GVariantIter iter;
    g_variant_iter_init(&iter, objects);
    const char *path;
    GVariant *interfaces;
    while (g_variant_iter_next(&iter, "{&o@a{sa{sv}}}", &path, &interfaces)) {
        g_autoptr(GVariant) wireless = g_variant_lookup_value(interfaces,
            "org.freedesktop.NetworkManager.Device.Wireless", NULL);
        g_autoptr(GVariant) device = g_variant_lookup_value(interfaces,
            "org.freedesktop.NetworkManager.Device", NULL);
        g_variant_unref(interfaces);
        const char *active;
        guint32 state;
        if (!wireless || !device || !g_variant_lookup(device, "State", "u", &state) ||
            state != 100 || !g_variant_lookup(wireless, "ActiveAccessPoint", "&o", &active)) continue;
        g_autoptr(GVariant) point = g_variant_lookup_value(objects, active, NULL);
        if (!point) continue;
        g_autoptr(GVariant) props = g_variant_lookup_value(point, "org.freedesktop.NetworkManager.AccessPoint", NULL);
        if (!props) continue;
        g_autoptr(GVariant) ssid = g_variant_lookup_value(props, "Ssid", G_VARIANT_TYPE("ay"));
        if (!ssid) continue;
        gsize size;
        const void *bytes = g_variant_get_fixed_array(ssid, &size, 1);
        if (length == size && !memcmp(name, bytes, size)) return 1;
    }
    return 0;
}

int rediflow_transport(void *guard, const char *method) {
    g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (!bus) return 0;
    g_autoptr(GVariant) result = g_dbus_connection_call_sync(bus,
        "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
        "ListNames", NULL, G_VARIANT_TYPE("(as)"), G_DBUS_CALL_FLAGS_NONE, 3000, NULL, NULL);
    if (!result) return 0;
    g_autoptr(GVariant) list = g_variant_get_child_value(result, 0);
    GVariantIter iter;
    g_variant_iter_init(&iter, list);
    const char *name;
    while (g_variant_iter_next(&iter, "&s", &name)) {
        if (!g_str_has_prefix(name, "org.mpris.MediaPlayer2.")) continue;
        if (!rediflow_allowed(guard)) return 0;
        g_autoptr(GVariant) reply = g_dbus_connection_call_sync(bus, name,
            "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", method,
            NULL, G_VARIANT_TYPE_UNIT, G_DBUS_CALL_FLAGS_NO_AUTO_START, 3000, NULL, NULL);
        return reply != NULL;
    }
    return 0;
}
