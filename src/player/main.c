/* rediwm-player [--scope] [--] FILE
 *
 * Plays FILE in the session's player. If a player is already running, FILE is
 * handed to it with MPRIS OpenUri and this process exits at once. */
#include <glib-unix.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "player.h"

Player player = {0};
static char *initial_path;
static gboolean use_scope;
static int exit_code;

const char *player_status_name(void) {
    switch (player.status) {
    case PL_PLAYING: return "Playing";
    case PL_PAUSED: return "Paused";
    default: return "Stopped";
    }
}

void player_changed(void) {
    mpris_changed();
}

const char *player_loop_name(void) {
    switch (player.repeat) {
    case PL_LOOP_TRACK: return "Track";
    case PL_LOOP_PLAYLIST: return "Playlist";
    default: return "None";
    }
}

gboolean player_loop_from_name(const char *name, pl_loop *out) {
    if (!g_strcmp0(name, "None")) *out = PL_LOOP_NONE;
    else if (!g_strcmp0(name, "Track")) *out = PL_LOOP_TRACK;
    else if (!g_strcmp0(name, "Playlist")) *out = PL_LOOP_PLAYLIST;
    else return FALSE;
    return TRUE;
}

void player_quit(void) {
    player.status = PL_STOPPED;
    /* Clients see Stopped before the name goes away. */
    if (player.bus) {
        mpris_changed();
        g_dbus_connection_flush_sync(player.bus, NULL, NULL);
    }
    if (player.loop) g_main_loop_quit(player.loop);
}

/* Opens `path` in the engine. On a decoding failure the current track plays
 * on; when no output device opens there is nothing left to play. */
static gboolean load(const char *path, gboolean start) {
    int result = rp_engine_open(player.engine, path, start);
    if (result == 0) return TRUE;
    g_printerr("rediwm-player: cannot play %s\n", path);
    if (result == -2 || !player.current) {
        player.current = NULL;
        exit_code = 1;
        player_quit();
    }
    return FALSE;
}

/* Makes `e` current after the engine took its file. */
static void become_current(pl_entry *e, gboolean playing) {
    player.current = e;
    player.status = playing ? PL_PLAYING : PL_PAUSED;
    queue_forget_missing();
    player_changed();
}

gboolean player_open(const char *path) {
    char *absolute = g_canonicalize_filename(path, NULL);
    gboolean ok = load(absolute, TRUE);
    if (ok) become_current(queue_enter(absolute), TRUE);
    g_free(absolute);
    return ok;
}

gboolean player_go_to(const char *id) {
    pl_entry *e = queue_find_id(id);
    if (!e) return FALSE;
    if (load(e->path, TRUE)) become_current(e, TRUE);
    return TRUE;
}

/* The entry Next (`direction` 1) or Previous (-1) moves to from `from`:
 * with LoopStatus Playlist the queue wraps round. NULL when there is none. */
static pl_entry *neighbour(const pl_entry *from, int direction) {
    pl_entry *e = queue_neighbour(from, direction);
    if (e || player.repeat != PL_LOOP_PLAYLIST || !player.queue || player.queue->len < 2) return e;
    e = player.queue->pdata[direction > 0 ? 0 : player.queue->len - 1];
    return e == from ? NULL : e;
}

/* Next and Previous keep the playback state (MPRIS): a paused player shows
 * the new track paused at its start. Entries that cannot be played are
 * passed over, once round the queue at most. */
static gboolean step(int direction) {
    gboolean playing = player.status == PL_PLAYING;
    pl_entry *e = neighbour(player.current, direction);
    for (guint tries = player.queue ? player.queue->len : 0; e && tries > 0; tries--, e = neighbour(e, direction)) {
        if (e == player.current) break;
        if (e->missing) continue;
        if (load(e->path, playing)) {
            become_current(e, playing);
            return TRUE;
        }
        if (!player.current) return FALSE; /* the device is gone */
    }
    return FALSE;
}

gboolean player_can_go_next(void) {
    return neighbour(player.current, 1) != NULL;
}

gboolean player_can_go_previous(void) {
    return neighbour(player.current, -1) != NULL;
}

void player_next(void) {
    if (player_can_go_next()) step(1);
}

void player_previous(void) {
    if (player_can_go_previous()) step(-1);
}

void player_play(void) {
    if (player.status == PL_STOPPED || !player.current) return;
    if (rp_engine_resume(player.engine) == 0) player.status = PL_PLAYING;
    player_changed();
}

void player_pause(void) {
    if (player.status != PL_PLAYING) return;
    rp_engine_pause(player.engine);
    player.status = PL_PAUSED;
    player_changed();
}

void player_toggle(void) {
    if (player.status == PL_PLAYING) player_pause(); else player_play();
}

/* The end of a track, by LoopStatus: the same track again, the next one
 * (round the queue for Playlist), or, after the last, playback stops and the
 * player exits. */
static void finish_track(void) {
    if (player.repeat == PL_LOOP_TRACK) {
        rp_engine_seek_us(player.engine, 0);
        return;
    }
    if (player_can_go_next()) {
        player.status = PL_PLAYING;
        if (step(1)) return;
    }
    player_quit();
}

void player_seek(gint64 offset_us) {
    if (!player.current) return;
    gint64 target = rp_engine_position_us(player.engine) + offset_us;
    gint64 length = rp_engine_length_us(player.engine);
    if (length > 0 && target >= length) {
        /* Past the end acts like Next: with no next track, playback stops. */
        if (!player_can_go_next() || !step(1)) player_quit();
        return;
    }
    rp_engine_seek_us(player.engine, target < 0 ? 0 : target);
    mpris_seeked();
}

void player_set_position(const char *id, gint64 position_us) {
    if (!player.current || g_strcmp0(id, player.current->id) != 0 || position_us < 0) return;
    gint64 length = rp_engine_length_us(player.engine);
    if (length > 0 && position_us > length) return;
    rp_engine_seek_us(player.engine, position_us);
    mpris_seeked();
}

void player_set_volume(double volume) {
    rp_engine_set_volume(player.engine, volume);
    mpris_changed();
}

/* LoopStatus is remembered between runs in $XDG_STATE_HOME/rediwm/player.ini. */
static char *settings_file(void) {
    return g_build_filename(g_get_user_state_dir(), "rediwm", "player.ini", NULL);
}

static void load_settings(void) {
    char *file = settings_file();
    GKeyFile *keys = g_key_file_new();
    if (g_key_file_load_from_file(keys, file, G_KEY_FILE_NONE, NULL)) {
        char *loop = g_key_file_get_string(keys, "player", "loop", NULL);
        if (loop) player_loop_from_name(loop, &player.repeat);
        g_free(loop);
    }
    g_key_file_unref(keys);
    g_free(file);
}

void player_set_loop(pl_loop loop) {
    if (loop == player.repeat) return;
    player.repeat = loop;
    char *file = settings_file();
    char *dir = g_path_get_dirname(file);
    g_mkdir_with_parents(dir, 0700);
    GKeyFile *keys = g_key_file_new();
    g_key_file_load_from_file(keys, file, G_KEY_FILE_KEEP_COMMENTS, NULL);
    g_key_file_set_string(keys, "player", "loop", player_loop_name());
    GError *error = NULL;
    if (!g_key_file_save_to_file(keys, file, &error)) {
        g_printerr("rediwm-player: cannot save %s: %s\n", file, error->message);
        g_clear_error(&error);
    }
    g_key_file_unref(keys);
    g_free(dir);
    g_free(file);
    player_changed();
}

/* The same transient scope contract as session/app_scope.zig: the player gets
 * its own cgroup in app.slice, since systemd-oomd kills whole cgroups. */
void player_place_scope(void) {
    GVariantBuilder props, pids, aux;
    g_variant_builder_init(&props, G_VARIANT_TYPE("a(sv)"));
    g_variant_builder_init(&pids, G_VARIANT_TYPE("au"));
    g_variant_builder_add(&pids, "u", (guint32)getpid());
    g_variant_builder_add(&props, "(sv)", "PIDs", g_variant_builder_end(&pids));
    g_variant_builder_add(&props, "(sv)", "Slice", g_variant_new_string("app.slice"));
    g_variant_builder_add(&props, "(sv)", "CollectMode", g_variant_new_string("inactive-or-failed"));
    g_variant_builder_init(&aux, G_VARIANT_TYPE("a(sa(sv))"));
    char *name = g_strdup_printf("app-rediwm-player-%d.scope", (int)getpid());
    g_dbus_connection_call(player.bus, "org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager",
                           "StartTransientUnit", g_variant_new("(ssa(sv)a(sa(sv)))", name, "fail", &props, &aux), NULL,
                           G_DBUS_CALL_FLAGS_NO_AUTO_START, 1500, NULL, NULL, NULL);
    g_free(name);
}

/* The audio thread's end-of-track report, moved to the main loop. */
static gboolean track_ended(gpointer data) {
    (void)data;
    finish_track();
    return G_SOURCE_REMOVE;
}

static void ended(void *user) {
    (void)user;
    g_main_context_invoke(NULL, track_ended, NULL);
}

static gboolean on_signal(gpointer data) {
    (void)data;
    player_quit();
    return G_SOURCE_REMOVE;
}

/* Asks the running player to play `path`. TRUE when it accepted. */
static gboolean forward(const char *path) {
    char *absolute = g_canonicalize_filename(path, NULL);
    char *uri = g_filename_to_uri(absolute, NULL, NULL);
    g_free(absolute);
    if (!uri) return FALSE;
    GError *error = NULL;
    GVariant *reply = g_dbus_connection_call_sync(player.bus, MPRIS_NAME, MPRIS_PATH, "org.mpris.MediaPlayer2.Player", "OpenUri",
                                                  g_variant_new("(s)", uri), NULL, G_DBUS_CALL_FLAGS_NO_AUTO_START, 3000, NULL, &error);
    g_free(uri);
    g_clear_error(&error);
    if (reply) g_variant_unref(reply);
    return reply != NULL;
}

static void name_acquired(GDBusConnection *connection, const gchar *name, gpointer data) {
    (void)connection;
    (void)name;
    (void)data;
    if (use_scope) player_place_scope();
    if (initial_path) player_open(initial_path);
}

static void name_lost(GDBusConnection *connection, const gchar *name, gpointer data) {
    (void)connection;
    (void)name;
    (void)data;
    /* Another player won the race for the name: give it the file. */
    if (player.status == PL_STOPPED && initial_path && forward(initial_path)) {
        player_quit();
        return;
    }
    exit_code = 1;
    player_quit();
}

int main(int argc, char **argv) {
    int i = 1;
    for (; i < argc; i++) {
        if (!strcmp(argv[i], "--scope")) use_scope = TRUE;
        else if (!strcmp(argv[i], "--no-scope")) use_scope = FALSE;
        else if (!strcmp(argv[i], "--")) { i++; break; }
        else break;
    }
    if (i < argc) initial_path = argv[i];
    GError *error = NULL;
    player.bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, &error);
    if (!player.bus) {
        g_printerr("rediwm-player: no session bus: %s\n", error->message);
        return 1;
    }
    if (initial_path && forward(initial_path)) return 0;
    if (!initial_path) {
        g_printerr("usage: rediwm-player [--scope] [--] FILE\n");
        return 2;
    }
    player.engine = rp_engine_new(ended, NULL);
    if (!player.engine) {
        g_printerr("rediwm-player: no audio output available\n");
        return 1;
    }
    player.loop = g_main_loop_new(NULL, FALSE);
    load_settings();
    g_unix_signal_add(SIGTERM, on_signal, NULL);
    g_unix_signal_add(SIGINT, on_signal, NULL);
    mpris_register();
    g_bus_own_name_on_connection(player.bus, MPRIS_NAME, G_BUS_NAME_OWNER_FLAGS_DO_NOT_QUEUE, name_acquired, name_lost, NULL, NULL);
    g_main_loop_run(player.loop);
    rp_engine_free(player.engine);
    queue_free();
    g_main_loop_unref(player.loop);
    g_object_unref(player.bus);
    return exit_code;
}
