/* Link to rediwm-player; see player_link.h. */
#define _GNU_SOURCE
#include "player_link.h"

#include <gio/gio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>

#define MPRIS_NAME "org.mpris.MediaPlayer2.rediwm"
#define MPRIS_PATH "/org/mpris/MediaPlayer2"
#define PLAYER_IFACE "org.mpris.MediaPlayer2.Player"
#define TRACKLIST_IFACE "org.mpris.MediaPlayer2.TrackList"

struct pl_link {
    GMainContext *context;
    GMainLoop *loop;
    GDBusConnection *bus; /* link thread only */
    gboolean owned;       /* the player's name has an owner; link thread only */
    unsigned tracks_generation; /* link thread only: a newer track list request supersedes older replies */
    int wake_fd;
    GMutex lock;
    pl_state state; /* the newest */
    int dirty;
    GPtrArray *playlist; /* of pl_track; immutable, published under lock */
};

/* One entry of the player's queue. */
typedef struct {
    char *path;
    char *id; /* its MPRIS track ID */
} pl_track;

typedef enum { CMD_OPEN, CMD_PLAY_PAUSE, CMD_STOP, CMD_SEEK, CMD_NEXT, CMD_PREVIOUS, CMD_GO_TO, CMD_LOOP } command_kind;

typedef struct {
    pl_link *link;
    command_kind kind;
    char *path;       /* CMD_OPEN: the file; CMD_GO_TO: the track ID */
    char *executable; /* CMD_OPEN */
    int scope;        /* CMD_OPEN */
    int64_t value;    /* CMD_SEEK: the offset; CMD_LOOP: a PL_LOOP_* */
} command;

/* A reply in the track list chain, tagged with the request it answers. */
typedef struct {
    pl_link *link;
    unsigned generation;
} tracks_request;

static int64_t now_ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void track_free(gpointer data)
{
    pl_track *t = data;
    g_free(t->path);
    g_free(t->id);
    g_free(t);
}

pl_playlist *pl_get_playlist(pl_link *l)
{
    g_mutex_lock(&l->lock);
    GPtrArray *list = l->playlist ? g_ptr_array_ref(l->playlist) : NULL;
    g_mutex_unlock(&l->lock);
    return (pl_playlist *)list;
}

unsigned pl_playlist_count(const pl_playlist *list) { return ((const GPtrArray *)list)->len; }

static const pl_track *track_at(const pl_playlist *list, unsigned index)
{
    const GPtrArray *tracks = (const GPtrArray *)list;
    return index < tracks->len ? tracks->pdata[index] : NULL;
}

const char *pl_playlist_path(const pl_playlist *list, unsigned index)
{
    const pl_track *t = track_at(list, index);
    return t ? t->path : "";
}

const char *pl_playlist_id(const pl_playlist *list, unsigned index)
{
    const pl_track *t = track_at(list, index);
    return t ? t->id : "";
}

void pl_playlist_free(pl_playlist *list) { if (list) g_ptr_array_unref((GPtrArray *)list); }

static void wake(pl_link *l)
{
    uint64_t one = 1;
    ssize_t written = write(l->wake_fd, &one, sizeof one);
    (void)written; /* A full counter means a wake is already pending. */
}

static void publish(pl_link *l, const pl_state *state)
{
    g_mutex_lock(&l->lock);
    l->state = *state;
    l->dirty = 1;
    g_mutex_unlock(&l->lock);
    wake(l);
}

/* `tracks` (owned, or NULL for none) becomes the playlist. */
static void publish_playlist(pl_link *l, GPtrArray *tracks)
{
    g_mutex_lock(&l->lock);
    if (l->playlist) g_ptr_array_unref(l->playlist);
    l->playlist = tracks;
    l->dirty = 1;
    g_mutex_unlock(&l->lock);
    wake(l);
}

/* --- the player's queue: Tracks, then their metadata, which names the files --- */

static void got_tracks_metadata(GObject *source, GAsyncResult *result, gpointer data)
{
    tracks_request *request = data;
    pl_link *l = request->link;
    gboolean current = request->generation == l->tracks_generation;
    g_free(request);
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, NULL);
    if (!reply) return;
    if (!current) {
        g_variant_unref(reply);
        return;
    }
    GPtrArray *tracks = g_ptr_array_new_with_free_func(track_free);
    GVariant *list = g_variant_get_child_value(reply, 0);
    GVariantIter iter;
    GVariant *metadata;
    g_variant_iter_init(&iter, list);
    while ((metadata = g_variant_iter_next_value(&iter))) {
        const char *id, *url;
        if (g_variant_lookup(metadata, "mpris:trackid", "&o", &id) && g_variant_lookup(metadata, "xesam:url", "&s", &url)) {
            char *path = g_filename_from_uri(url, NULL, NULL);
            if (path && strlen(path) < sizeof l->state.path && strlen(id) < sizeof l->state.track_id) {
                pl_track *t = g_new0(pl_track, 1);
                t->path = path;
                t->id = g_strdup(id);
                g_ptr_array_add(tracks, t);
            } else {
                g_free(path);
            }
        }
        g_variant_unref(metadata);
    }
    g_variant_unref(list);
    g_variant_unref(reply);
    publish_playlist(l, tracks);
}

static void got_tracks(GObject *source, GAsyncResult *result, gpointer data)
{
    tracks_request *request = data;
    pl_link *l = request->link;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, NULL);
    if (!reply || request->generation != l->tracks_generation) {
        if (reply) g_variant_unref(reply);
        g_free(request);
        return;
    }
    GVariant *boxed = g_variant_get_child_value(reply, 0);
    GVariant *ids = g_variant_get_variant(boxed);
    g_dbus_connection_call(l->bus, MPRIS_NAME, MPRIS_PATH, TRACKLIST_IFACE, "GetTracksMetadata", g_variant_new("(@ao)", ids),
                           G_VARIANT_TYPE("(aa{sv})"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 3000, NULL, got_tracks_metadata, request);
    g_variant_unref(boxed);
    g_variant_unref(reply);
}

static void refresh_tracks(pl_link *l)
{
    if (!l->owned)
        return;
    tracks_request *request = g_new0(tracks_request, 1);
    request->link = l;
    request->generation = ++l->tracks_generation;
    g_dbus_connection_call(l->bus, MPRIS_NAME, MPRIS_PATH, "org.freedesktop.DBus.Properties", "Get", g_variant_new("(ss)", TRACKLIST_IFACE, "Tracks"),
                           G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 3000, NULL, got_tracks, request);
}

/* --- the player's state --- */

static void got_properties(GObject *source, GAsyncResult *result, gpointer data)
{
    pl_link *l = data;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, NULL);
    if (!reply)
        return; /* the name vanished; its watcher reports that */
    pl_state state = {0};
    state.stamp_ms = now_ms();
    GVariant *all = g_variant_get_child_value(reply, 0);
    GVariantIter iter;
    const char *key;
    GVariant *value;
    g_variant_iter_init(&iter, all);
    while (g_variant_iter_next(&iter, "{&sv}", &key, &value)) {
        if (!strcmp(key, "PlaybackStatus")) {
            const char *status = g_variant_get_string(value, NULL);
            state.status = !strcmp(status, "Playing") ? 1 : !strcmp(status, "Paused") ? 2 : 0;
        } else if (!strcmp(key, "LoopStatus") && g_variant_is_of_type(value, G_VARIANT_TYPE_STRING)) {
            const char *loop = g_variant_get_string(value, NULL);
            state.loop = !strcmp(loop, "Track") ? PL_LOOP_TRACK : !strcmp(loop, "Playlist") ? PL_LOOP_PLAYLIST : PL_LOOP_NONE;
        } else if (!strcmp(key, "CanGoNext") && g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN)) {
            state.can_next = g_variant_get_boolean(value);
        } else if (!strcmp(key, "CanGoPrevious") && g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN)) {
            state.can_previous = g_variant_get_boolean(value);
        } else if (!strcmp(key, "Position") && g_variant_is_of_type(value, G_VARIANT_TYPE_INT64)) {
            state.position_us = g_variant_get_int64(value);
        } else if (!strcmp(key, "Metadata")) {
            const char *url, *id;
            gint64 length;
            if (g_variant_lookup(value, "xesam:url", "&s", &url)) {
                char *path = g_filename_from_uri(url, NULL, NULL);
                if (path && strlen(path) < sizeof state.path)
                    memcpy(state.path, path, strlen(path) + 1);
                g_free(path);
            }
            if (g_variant_lookup(value, "mpris:trackid", "&o", &id) && strlen(id) < sizeof state.track_id)
                memcpy(state.track_id, id, strlen(id) + 1);
            if (g_variant_lookup(value, "mpris:length", "x", &length))
                state.length_us = length;
        }
        g_variant_unref(value);
    }
    g_variant_unref(all);
    g_variant_unref(reply);
    publish(l, &state);
}

static void refresh(pl_link *l)
{
    if (!l->owned)
        return;
    g_dbus_connection_call(l->bus, MPRIS_NAME, MPRIS_PATH, "org.freedesktop.DBus.Properties", "GetAll", g_variant_new("(s)", PLAYER_IFACE),
                           G_VARIANT_TYPE("(a{sv})"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 3000, NULL, got_properties, l);
}

static void on_signal(GDBusConnection *c, const gchar *sender, const gchar *path, const gchar *iface, const gchar *name, GVariant *p, gpointer data)
{
    (void)c; (void)sender; (void)path; (void)iface; (void)name; (void)p;
    refresh(data);
}

static void on_tracks_replaced(GDBusConnection *c, const gchar *sender, const gchar *path, const gchar *iface, const gchar *name, GVariant *p, gpointer data)
{
    (void)c; (void)sender; (void)path; (void)iface; (void)name; (void)p;
    refresh_tracks(data);
}

static void name_appeared(GDBusConnection *c, const gchar *name, const gchar *owner, gpointer data)
{
    (void)c; (void)name; (void)owner;
    pl_link *l = data;
    l->owned = TRUE;
    refresh(l);
    refresh_tracks(l);
}

static void name_vanished(GDBusConnection *c, const gchar *name, gpointer data)
{
    (void)c; (void)name;
    pl_link *l = data;
    l->owned = FALSE;
    l->tracks_generation++;
    pl_state none = {0};
    publish(l, &none);
    publish_playlist(l, NULL);
}

static gpointer thread_main(gpointer data)
{
    pl_link *l = data;
    g_main_context_push_thread_default(l->context);
    l->bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    if (l->bus) {
        g_dbus_connection_signal_subscribe(l->bus, MPRIS_NAME, "org.freedesktop.DBus.Properties", "PropertiesChanged", MPRIS_PATH, PLAYER_IFACE,
                                           G_DBUS_SIGNAL_FLAGS_NONE, on_signal, l, NULL);
        g_dbus_connection_signal_subscribe(l->bus, MPRIS_NAME, PLAYER_IFACE, "Seeked", MPRIS_PATH, NULL, G_DBUS_SIGNAL_FLAGS_NONE, on_signal, l, NULL);
        g_dbus_connection_signal_subscribe(l->bus, MPRIS_NAME, TRACKLIST_IFACE, "TrackListReplaced", MPRIS_PATH, NULL, G_DBUS_SIGNAL_FLAGS_NONE,
                                           on_tracks_replaced, l, NULL);
        g_bus_watch_name_on_connection(l->bus, MPRIS_NAME, G_BUS_NAME_WATCHER_FLAGS_NONE, name_appeared, name_vanished, l, NULL);
        g_main_loop_run(l->loop);
    }
    g_main_context_pop_thread_default(l->context);
    return NULL;
}

pl_link *pl_start(void)
{
    pl_link *l = g_new0(pl_link, 1);
    l->wake_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (l->wake_fd < 0) {
        g_free(l);
        return NULL;
    }
    g_mutex_init(&l->lock);
    l->context = g_main_context_new();
    l->loop = g_main_loop_new(l->context, FALSE);
    GThread *thread = g_thread_try_new("player-link", thread_main, l, NULL);
    if (!thread) {
        close(l->wake_fd);
        g_free(l);
        return NULL;
    }
    g_thread_unref(thread);
    return l;
}

void pl_stop_link(pl_link *l)
{
    /* The thread owns the memory from here on and ends with the process. */
    g_main_loop_quit(l->loop);
}

int pl_wake_fd(const pl_link *l)
{
    return l->wake_fd;
}

void pl_clear_wake(pl_link *l)
{
    uint64_t value;
    ssize_t n = read(l->wake_fd, &value, sizeof value);
    (void)n;
}

int pl_take(pl_link *l, pl_state *out)
{
    g_mutex_lock(&l->lock);
    *out = l->state;
    int changed = l->dirty;
    l->dirty = 0;
    g_mutex_unlock(&l->lock);
    return changed;
}

/* --- commands --- */

static void command_free(command *cmd)
{
    g_free(cmd->path);
    g_free(cmd->executable);
    g_free(cmd);
}

static void spawn_player(command *cmd)
{
    /* GLib reaps the child itself, so the player outlives Files. */
    char *argv[] = {cmd->executable, cmd->scope ? "--scope" : "--no-scope", "--", cmd->path, NULL};
    GError *error = NULL;
    g_spawn_async(NULL, argv, NULL, G_SPAWN_SEARCH_PATH, NULL, NULL, NULL, &error);
    g_clear_error(&error);
}

/* The player may have been on its way out (its last track just ended): then
 * the request is answered by a new one instead of being lost. */
static void open_uri_done(GObject *source, GAsyncResult *result, gpointer data)
{
    command *cmd = data;
    GError *error = NULL;
    GVariant *reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
    if (reply)
        g_variant_unref(reply);
    else if (!g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_NOT_SUPPORTED))
        spawn_player(cmd); /* NotSupported: the player is there and cannot play the file */
    g_clear_error(&error);
    command_free(cmd);
}

static void call_player(pl_link *l, const char *iface, const char *method, GVariant *args)
{
    g_dbus_connection_call(l->bus, MPRIS_NAME, MPRIS_PATH, iface, method, args, NULL, G_DBUS_CALL_FLAGS_NO_AUTO_START, 3000, NULL, NULL, NULL);
}

static gboolean run_command(gpointer data)
{
    command *cmd = data;
    pl_link *l = cmd->link;
    static const char *const loops[] = {"None", "Track", "Playlist"};
    if (!l->bus) {
        /* No session bus: the player could not work either. */
    } else if (cmd->kind == CMD_OPEN) {
        char *uri = l->owned ? g_filename_to_uri(cmd->path, NULL, NULL) : NULL;
        if (uri) {
            g_dbus_connection_call(l->bus, MPRIS_NAME, MPRIS_PATH, PLAYER_IFACE, "OpenUri", g_variant_new("(s)", uri), NULL,
                                   G_DBUS_CALL_FLAGS_NO_AUTO_START, 3000, NULL, open_uri_done, cmd);
            g_free(uri);
            return G_SOURCE_REMOVE; /* open_uri_done owns the command */
        }
        if (!l->owned) spawn_player(cmd);
    } else if (l->owned) {
        switch (cmd->kind) {
        case CMD_PLAY_PAUSE: call_player(l, PLAYER_IFACE, "PlayPause", NULL); break;
        case CMD_STOP: call_player(l, PLAYER_IFACE, "Stop", NULL); break;
        case CMD_SEEK: call_player(l, PLAYER_IFACE, "Seek", g_variant_new("(x)", cmd->value)); break;
        case CMD_NEXT: call_player(l, PLAYER_IFACE, "Next", NULL); break;
        case CMD_PREVIOUS: call_player(l, PLAYER_IFACE, "Previous", NULL); break;
        case CMD_GO_TO:
            if (g_variant_is_object_path(cmd->path)) call_player(l, TRACKLIST_IFACE, "GoTo", g_variant_new("(o)", cmd->path));
            break;
        case CMD_LOOP:
            if (cmd->value >= 0 && cmd->value < 3)
                call_player(l, "org.freedesktop.DBus.Properties", "Set",
                            g_variant_new("(ssv)", PLAYER_IFACE, "LoopStatus", g_variant_new_string(loops[cmd->value])));
            break;
        case CMD_OPEN: break;
        }
    }
    command_free(cmd);
    return G_SOURCE_REMOVE;
}

static void send_command(pl_link *l, command_kind kind, const char *path, int64_t value)
{
    command *cmd = g_new0(command, 1);
    cmd->link = l;
    cmd->kind = kind;
    cmd->path = g_strdup(path);
    cmd->value = value;
    g_main_context_invoke(l->context, run_command, cmd);
}

void pl_play(pl_link *l, const char *path, const char *executable, int scope)
{
    command *cmd = g_new0(command, 1);
    cmd->link = l;
    cmd->kind = CMD_OPEN;
    cmd->path = g_strdup(path);
    cmd->executable = g_strdup(executable);
    cmd->scope = scope;
    g_main_context_invoke(l->context, run_command, cmd);
}

void pl_play_pause(pl_link *l) { send_command(l, CMD_PLAY_PAUSE, NULL, 0); }
void pl_stop_playback(pl_link *l) { send_command(l, CMD_STOP, NULL, 0); }
void pl_seek(pl_link *l, int64_t offset) { send_command(l, CMD_SEEK, NULL, offset); }
void pl_next(pl_link *l) { send_command(l, CMD_NEXT, NULL, 0); }
void pl_previous(pl_link *l) { send_command(l, CMD_PREVIOUS, NULL, 0); }
void pl_go_to(pl_link *l, const char *track_id) { send_command(l, CMD_GO_TO, track_id, 0); }
void pl_set_loop(pl_link *l, int loop) { send_command(l, CMD_LOOP, NULL, loop); }
