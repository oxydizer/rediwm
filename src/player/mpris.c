/* The MPRIS interface (https://specifications.freedesktop.org/mpris-spec/):
 * how Files, playerctl, the volume popup, media keys and any other client
 * start, observe and control the player, with the TrackList interface for
 * the queue. There is no polling: PropertiesChanged carries every signalled
 * property that changed, Seeked follows a jump, TrackListReplaced a new queue;
 * clients read Position when they need it.
 *
 * One setting that MPRIS has no word for, playing the next track when one
 * ends, is the Continuous property of org.rediwm.Player1 on the same object.
 * The MPRIS interfaces themselves carry nothing nonstandard. */
#include <math.h>
#include <string.h>

#include "player.h"

#define ROOT_IFACE "org.mpris.MediaPlayer2"
#define PLAYER_IFACE "org.mpris.MediaPlayer2.Player"
#define TRACKLIST_IFACE "org.mpris.MediaPlayer2.TrackList"
#define REDIWM_IFACE "org.rediwm.Player1"
#define PROPERTIES_IFACE "org.freedesktop.DBus.Properties"

static const char root_xml[] =
    "<node><interface name='" ROOT_IFACE "'>"
    "<method name='Raise'/><method name='Quit'/>"
    "<property name='CanQuit' type='b' access='read'/>"
    "<property name='CanRaise' type='b' access='read'/>"
    "<property name='HasTrackList' type='b' access='read'/>"
    "<property name='Identity' type='s' access='read'/>"
    "<property name='DesktopEntry' type='s' access='read'/>"
    "<property name='SupportedUriSchemes' type='as' access='read'/>"
    "<property name='SupportedMimeTypes' type='as' access='read'/>"
    "</interface></node>";

static const char player_xml[] =
    "<node><interface name='" PLAYER_IFACE "'>"
    "<method name='Next'/><method name='Previous'/><method name='Pause'/>"
    "<method name='PlayPause'/><method name='Stop'/><method name='Play'/>"
    "<method name='Seek'><arg name='Offset' type='x' direction='in'/></method>"
    "<method name='SetPosition'><arg name='TrackId' type='o' direction='in'/><arg name='Position' type='x' direction='in'/></method>"
    "<method name='OpenUri'><arg name='Uri' type='s' direction='in'/></method>"
    "<signal name='Seeked'><arg name='Position' type='x'/></signal>"
    "<property name='PlaybackStatus' type='s' access='read'/>"
    "<property name='Rate' type='d' access='readwrite'/>"
    "<property name='MinimumRate' type='d' access='read'/>"
    "<property name='MaximumRate' type='d' access='read'/>"
    "<property name='Volume' type='d' access='readwrite'/>"
    "<property name='Position' type='x' access='read'>"
    "<annotation name='org.freedesktop.DBus.Property.EmitsChangedSignal' value='false'/></property>"
    "<property name='Metadata' type='a{sv}' access='read'/>"
    "<property name='CanGoNext' type='b' access='read'/>"
    "<property name='CanGoPrevious' type='b' access='read'/>"
    "<property name='CanPlay' type='b' access='read'/>"
    "<property name='CanPause' type='b' access='read'/>"
    "<property name='CanSeek' type='b' access='read'/>"
    "<property name='CanControl' type='b' access='read'>"
    "<annotation name='org.freedesktop.DBus.Property.EmitsChangedSignal' value='false'/></property>"
    "</interface></node>";

static const char tracklist_xml[] =
    "<node><interface name='" TRACKLIST_IFACE "'>"
    "<method name='GetTracksMetadata'><arg name='TrackIds' type='ao' direction='in'/>"
    "<arg name='Metadata' type='aa{sv}' direction='out'/></method>"
    "<method name='AddTrack'><arg name='Uri' type='s' direction='in'/><arg name='AfterTrack' type='o' direction='in'/>"
    "<arg name='SetAsCurrent' type='b' direction='in'/></method>"
    "<method name='RemoveTrack'><arg name='TrackId' type='o' direction='in'/></method>"
    "<method name='GoTo'><arg name='TrackId' type='o' direction='in'/></method>"
    "<signal name='TrackListReplaced'><arg name='Tracks' type='ao'/><arg name='CurrentTrack' type='o'/></signal>"
    "<signal name='TrackAdded'><arg name='Metadata' type='a{sv}'/><arg name='AfterTrack' type='o'/></signal>"
    "<signal name='TrackRemoved'><arg name='TrackId' type='o'/></signal>"
    "<signal name='TrackMetadataChanged'><arg name='TrackId' type='o'/><arg name='Metadata' type='a{sv}'/></signal>"
    "<property name='Tracks' type='ao' access='read'>"
    "<annotation name='org.freedesktop.DBus.Property.EmitsChangedSignal' value='invalidates'/></property>"
    "<property name='CanEditTracks' type='b' access='read'/>"
    "</interface></node>";

static const char rediwm_xml[] =
    "<node><interface name='" REDIWM_IFACE "'>"
    "<property name='Continuous' type='b' access='readwrite'/>"
    "</interface></node>";

/* --- values --- */

static GVariant *entry_metadata(const pl_entry *e) {
    GVariantBuilder b;
    g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_add(&b, "{sv}", "mpris:trackid", g_variant_new_object_path(e->id));
    if (e == player.current) {
        gint64 length = rp_engine_length_us(player.engine);
        if (length > 0) g_variant_builder_add(&b, "{sv}", "mpris:length", g_variant_new_int64(length));
    }
    g_variant_builder_add(&b, "{sv}", "xesam:title", g_variant_new_string(e->title));
    if (e->uri) g_variant_builder_add(&b, "{sv}", "xesam:url", g_variant_new_string(e->uri));
    return g_variant_builder_end(&b);
}

static GVariant *metadata(void) {
    if (player.current) return entry_metadata(player.current);
    GVariantBuilder b;
    g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));
    g_variant_builder_add(&b, "{sv}", "mpris:trackid", g_variant_new_object_path(NO_TRACK));
    return g_variant_builder_end(&b);
}

static GVariant *tracks(void) {
    GVariantBuilder b;
    g_variant_builder_init(&b, G_VARIANT_TYPE("ao"));
    for (guint i = 0; player.queue && i < player.queue->len; i++)
        g_variant_builder_add(&b, "o", ((pl_entry *)player.queue->pdata[i])->id);
    return g_variant_builder_end(&b);
}

static const char *current_id(void) {
    return player.current ? player.current->id : NO_TRACK;
}

static gboolean has_track(void) {
    return player.current != NULL && player.status != PL_STOPPED;
}

/* --- the root interface --- */

static GVariant *mime_types(void) {
    static const char *const types[] = {"audio/mpeg", "audio/flac", "audio/x-flac", "audio/wav", "audio/x-wav", "audio/vnd.wave", NULL};
    return g_variant_new_strv(types, -1);
}

static GVariant *root_get(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *name, GError **e, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)e; (void)d;
    if (!strcmp(name, "CanQuit") || !strcmp(name, "HasTrackList")) return g_variant_new_boolean(TRUE);
    if (!strcmp(name, "CanRaise")) return g_variant_new_boolean(FALSE);
    if (!strcmp(name, "Identity")) return g_variant_new_string("Audio Player");
    if (!strcmp(name, "DesktopEntry")) return g_variant_new_string("rediwm-player");
    if (!strcmp(name, "SupportedUriSchemes")) {
        static const char *const schemes[] = {"file", NULL};
        return g_variant_new_strv(schemes, -1);
    }
    if (!strcmp(name, "SupportedMimeTypes")) return mime_types();
    return NULL;
}

static void root_call(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *method, GVariant *p, GDBusMethodInvocation *inv, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)p; (void)d;
    g_dbus_method_invocation_return_value(inv, NULL);
    if (!strcmp(method, "Quit")) player_quit();
}

/* --- the player interface --- */

static GVariant *player_get(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *name, GError **e, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)e; (void)d;
    if (!strcmp(name, "PlaybackStatus")) return g_variant_new_string(player_status_name());
    if (!strcmp(name, "Rate") || !strcmp(name, "MinimumRate") || !strcmp(name, "MaximumRate")) return g_variant_new_double(1.0);
    if (!strcmp(name, "Volume")) return g_variant_new_double(rp_engine_volume(player.engine));
    if (!strcmp(name, "Position")) return g_variant_new_int64(player.current ? rp_engine_position_us(player.engine) : 0);
    if (!strcmp(name, "Metadata")) return metadata();
    if (!strcmp(name, "CanGoNext")) return g_variant_new_boolean(has_track() && player_can_go_next());
    if (!strcmp(name, "CanGoPrevious")) return g_variant_new_boolean(has_track() && player_can_go_previous());
    if (!strcmp(name, "CanPlay") || !strcmp(name, "CanPause") || !strcmp(name, "CanSeek")) return g_variant_new_boolean(has_track());
    if (!strcmp(name, "CanControl")) return g_variant_new_boolean(TRUE);
    return NULL;
}

static gboolean player_set(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *name, GVariant *value, GError **error, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)d; (void)error;
    double v = g_variant_get_double(value);
    if (!strcmp(name, "Volume")) {
        if (isfinite(v)) player_set_volume(v < 0 ? 0 : v);
    } else if (!strcmp(name, "Rate")) {
        /* A fixed-rate player: 0.0 means Pause, other rates are ignored. */
        if (v == 0.0) player_pause();
    }
    return TRUE;
}

static gboolean open_uri(const char *uri) {
    char *path = g_filename_from_uri(uri, NULL, NULL);
    if (!path && g_path_is_absolute(uri)) path = g_strdup(uri);
    if (!path) return FALSE;
    gboolean ok = player_open(path);
    g_free(path);
    return ok;
}

static void player_call(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *method, GVariant *p, GDBusMethodInvocation *inv, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)d;
    if (!strcmp(method, "OpenUri")) {
        const char *uri;
        g_variant_get(p, "(&s)", &uri);
        if (!open_uri(uri)) {
            g_dbus_method_invocation_return_error(inv, G_DBUS_ERROR, G_DBUS_ERROR_NOT_SUPPORTED, "cannot play %s", uri);
            return;
        }
    } else if (!strcmp(method, "Play")) player_play();
    else if (!strcmp(method, "Pause")) player_pause();
    else if (!strcmp(method, "PlayPause")) player_toggle();
    else if (!strcmp(method, "Stop")) player_quit();
    else if (!strcmp(method, "Next")) player_next();
    else if (!strcmp(method, "Previous")) player_previous();
    else if (!strcmp(method, "Seek")) {
        gint64 offset;
        g_variant_get(p, "(x)", &offset);
        player_seek(offset);
    } else if (!strcmp(method, "SetPosition")) {
        const char *track;
        gint64 position;
        g_variant_get(p, "(&ox)", &track, &position);
        player_set_position(track, position);
    }
    g_dbus_method_invocation_return_value(inv, NULL);
}

/* --- the track list --- */

static GVariant *tracklist_get(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *name, GError **e, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)e; (void)d;
    if (!strcmp(name, "Tracks")) return tracks();
    if (!strcmp(name, "CanEditTracks")) return g_variant_new_boolean(FALSE);
    return NULL;
}

static void tracklist_call(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *method, GVariant *p, GDBusMethodInvocation *inv, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)d;
    if (!strcmp(method, "GetTracksMetadata")) {
        GVariantIter *ids;
        const char *id;
        GVariantBuilder out;
        g_variant_builder_init(&out, G_VARIANT_TYPE("aa{sv}"));
        g_variant_get(p, "(ao)", &ids);
        while (g_variant_iter_loop(ids, "&o", &id)) {
            pl_entry *e = queue_find_id(id);
            if (e) g_variant_builder_add_value(&out, entry_metadata(e)); /* unknown IDs are left out */
        }
        g_variant_iter_free(ids);
        g_dbus_method_invocation_return_value(inv, g_variant_new("(aa{sv})", &out));
        return;
    }
    if (!strcmp(method, "GoTo")) {
        const char *id;
        g_variant_get(p, "(&o)", &id);
        player_go_to(id); /* not in the list: no effect */
        g_dbus_method_invocation_return_value(inv, NULL);
        return;
    }
    /* AddTrack, RemoveTrack: the queue is the folder (CanEditTracks is false). */
    g_dbus_method_invocation_return_error(inv, G_DBUS_ERROR, G_DBUS_ERROR_NOT_SUPPORTED, "the track list follows the folder and cannot be edited");
}

/* --- org.rediwm.Player1 --- */

static GVariant *rediwm_get(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *name, GError **e, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)e; (void)d;
    if (!strcmp(name, "Continuous")) return g_variant_new_boolean(player.continuous);
    return NULL;
}

static gboolean rediwm_set(GDBusConnection *c, const gchar *s, const gchar *o, const gchar *i, const gchar *name, GVariant *value, GError **error, gpointer d) {
    (void)c; (void)s; (void)o; (void)i; (void)d; (void)error;
    if (!strcmp(name, "Continuous")) player_set_continuous(g_variant_get_boolean(value));
    return TRUE;
}

/* --- registration and signals --- */

static void register_one(const char *xml, const char *iface, const GDBusInterfaceVTable *vtable) {
    GDBusNodeInfo *info = g_dbus_node_info_new_for_xml(xml, NULL);
    g_dbus_connection_register_object(player.bus, MPRIS_PATH, g_dbus_node_info_lookup_interface(info, iface), vtable, NULL, NULL, NULL);
    g_dbus_node_info_unref(info);
}

void mpris_register(void) {
    static const GDBusInterfaceVTable root_vtable = {root_call, root_get, NULL, {0}};
    static const GDBusInterfaceVTable player_vtable = {player_call, player_get, player_set, {0}};
    static const GDBusInterfaceVTable tracklist_vtable = {tracklist_call, tracklist_get, NULL, {0}};
    static const GDBusInterfaceVTable rediwm_vtable = {NULL, rediwm_get, rediwm_set, {0}};
    register_one(root_xml, ROOT_IFACE, &root_vtable);
    register_one(player_xml, PLAYER_IFACE, &player_vtable);
    register_one(tracklist_xml, TRACKLIST_IFACE, &tracklist_vtable);
    register_one(rediwm_xml, REDIWM_IFACE, &rediwm_vtable);
}

/* The values last announced, so each signal carries only what changed. */
static const char *const signalled[] = {"PlaybackStatus", "Metadata", "Volume", "CanGoNext", "CanGoPrevious", "CanPlay", "CanPause", "CanSeek"};
static GVariant *announced[G_N_ELEMENTS(signalled)];
static gboolean announced_continuous;

static void emit_properties(const char *iface, GVariantBuilder *props, const char *invalidated) {
    const char *names[] = {invalidated, NULL};
    g_dbus_connection_emit_signal(player.bus, NULL, MPRIS_PATH, PROPERTIES_IFACE, "PropertiesChanged",
                                  g_variant_new("(sa{sv}^as)", iface, props, names), NULL);
}

void mpris_changed(void) {
    if (!player.bus) return;
    /* A new queue first, so clients have its IDs when Metadata names one. */
    if (queue_take_changed()) {
        g_dbus_connection_emit_signal(player.bus, NULL, MPRIS_PATH, TRACKLIST_IFACE, "TrackListReplaced",
                                      g_variant_new("(@aoo)", tracks(), current_id()), NULL);
        GVariantBuilder none;
        g_variant_builder_init(&none, G_VARIANT_TYPE("a{sv}"));
        emit_properties(TRACKLIST_IFACE, &none, "Tracks");
    }
    GVariantBuilder props;
    g_variant_builder_init(&props, G_VARIANT_TYPE("a{sv}"));
    gboolean any = FALSE;
    for (size_t k = 0; k < G_N_ELEMENTS(signalled); k++) {
        GVariant *value = g_variant_ref_sink(player_get(NULL, NULL, NULL, NULL, signalled[k], NULL, NULL));
        if (announced[k] && g_variant_equal(announced[k], value)) {
            g_variant_unref(value);
            continue;
        }
        if (announced[k]) g_variant_unref(announced[k]);
        announced[k] = value;
        g_variant_builder_add(&props, "{sv}", signalled[k], value);
        any = TRUE;
    }
    if (any) emit_properties(PLAYER_IFACE, &props, NULL);
    else g_variant_builder_clear(&props);
    if (announced_continuous != player.continuous) {
        announced_continuous = player.continuous;
        GVariantBuilder mine;
        g_variant_builder_init(&mine, G_VARIANT_TYPE("a{sv}"));
        g_variant_builder_add(&mine, "{sv}", "Continuous", g_variant_new_boolean(player.continuous));
        emit_properties(REDIWM_IFACE, &mine, NULL);
    }
}

void mpris_seeked(void) {
    g_dbus_connection_emit_signal(player.bus, NULL, MPRIS_PATH, PLAYER_IFACE, "Seeked",
                                  g_variant_new("(x)", rp_engine_position_us(player.engine)), NULL);
}
