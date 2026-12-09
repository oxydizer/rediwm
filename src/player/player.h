/* rediwm-player: a small background audio player.
 *
 * One instance per session owns the audio device, the track it plays and the
 * queue around it: the playable files of the track's folder, kept in step
 * with the folder (queue.c). It is driven over D-Bus through MPRIS (mpris.c),
 * which is also how Files and the volume popup start, observe and control it.
 * It has no window, makes no wakeups while paused, and exits when playback
 * stops. */
#ifndef REDIWM_PLAYER_H
#define REDIWM_PLAYER_H

#include <gio/gio.h>

#include "engine.h"

#define MPRIS_NAME "org.mpris.MediaPlayer2.rediwm"
#define MPRIS_PATH "/org/mpris/MediaPlayer2"
#define NO_TRACK "/org/mpris/MediaPlayer2/TrackList/NoTrack"

typedef enum { PL_STOPPED, PL_PLAYING, PL_PAUSED } pl_status;
/* MPRIS LoopStatus: at a track's end, stop after the last track (None),
 * play the track again (Track), or go round the queue (Playlist). */
typedef enum { PL_LOOP_NONE, PL_LOOP_TRACK, PL_LOOP_PLAYLIST } pl_loop;

/* One file of the queue. `id` is its MPRIS track ID, an object path that is
 * never reused within the process: a request naming an entry that has gone
 * cannot reach another one. */
typedef struct {
    char *path;  /* absolute file name, valid UTF-8 */
    char *title; /* the file name without its extension */
    char *uri;   /* file:// URI */
    char *id;
    gboolean missing; /* the current track's file left the folder */
} pl_entry;

typedef struct {
    GDBusConnection *bus;
    GMainLoop *loop;
    rp_engine *engine;
    /* The queue, sorted by path; owned entries. */
    GPtrArray *queue;
    /* The current track (an element of `queue`), or NULL before the first
     * track plays. */
    pl_entry *current;
    pl_status status;
    pl_loop repeat; /* LoopStatus */
} Player;

extern Player player;

/* Opens `path` and plays it, replacing the current track. A path in the
 * queue's folder moves within the queue; another folder replaces the queue.
 * FALSE when it cannot be played: the current track, if any, plays on. */
gboolean player_open(const char *path);
/* Moves to the entry with track ID `id` and plays it. FALSE when no entry
 * has that ID. */
gboolean player_go_to(const char *id);
void player_next(void);
void player_previous(void);
gboolean player_can_go_next(void);
gboolean player_can_go_previous(void);
void player_play(void);
void player_pause(void);
void player_toggle(void);
/* Stops playback and ends the program, telling clients first. */
void player_quit(void);
void player_seek(gint64 offset_us);
/* Ignored unless `id` names the current track and the position is within it. */
void player_set_position(const char *id, gint64 position_us);
void player_set_volume(double volume);
void player_set_loop(pl_loop loop);
const char *player_status_name(void);
const char *player_loop_name(void);
/* FALSE for a name that is not a LoopStatus value. */
gboolean player_loop_from_name(const char *name, pl_loop *out);

/* The track, status or capabilities changed: tell MPRIS clients. */
void player_changed(void);

/* queue.c */
/* Points the queue at `path`'s folder (replacing it for another folder) and
 * returns the entry for `path`, added at once if the folder's listing has not
 * caught up with it. */
pl_entry *queue_enter(const char *path);
pl_entry *queue_find_id(const char *id);
/* The entry `step` (1 or -1) places from `from` in queue order; NULL past
 * either end. */
pl_entry *queue_neighbour(const pl_entry *from, int step);
/* Drops an entry whose file left the folder once it is no longer current. */
void queue_forget_missing(void);
/* TRUE once after the queue's order or members changed. */
gboolean queue_take_changed(void);
void queue_free(void);

void mpris_register(void);
void mpris_changed(void);
void mpris_seeked(void);

/* Places the process in its own app scope (see session/app_scope.zig). */
void player_place_scope(void);

#endif
