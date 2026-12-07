/* The queue: the playable files of the current track's folder, sorted by
 * path. A folder is a dynamic playlist: a GFileMonitor (inotify, no wakeups
 * while nothing changes) reports changes, and the folder is listed again on a
 * worker thread so a slow mount never stalls the bus. An entry keeps its
 * track ID for as long as its file stays in the folder; the current track
 * stays queued even if its file leaves, until playback moves on. */
#include <string.h>

#include "player.h"

/* Bounds memory and the size of the Tracks reply. A larger folder keeps the
 * entries around the track that is playing. */
#define QUEUE_LIMIT 16384

static char *folder;           /* the queue's folder, or NULL */
static GFileMonitor *monitor;  /* on `folder` */
static GHashTable *by_id;      /* track ID -> entry */
static GHashTable *by_path;    /* path -> entry */
static guint64 next_id = 1;
static guint generation;       /* bumped when the folder changes */
static gboolean listing, list_again, changed;

/* Keep in step with formats.zig: miniaudio's built-in decoders. */
static gboolean candidate(const char *name) {
    const char *ext = strrchr(name, '.');
    if (!ext || ext == name || strchr(ext, '/')) return FALSE;
    return !g_ascii_strcasecmp(ext, ".mp3") || !g_ascii_strcasecmp(ext, ".flac") || !g_ascii_strcasecmp(ext, ".wav") ||
           !g_ascii_strcasecmp(ext, ".wave");
}

static gint compare_paths(gconstpointer a, gconstpointer b) {
    return g_strcmp0(*(char *const *)a, *(char *const *)b);
}

static gint compare_entries(gconstpointer a, gconstpointer b) {
    return g_strcmp0((*(pl_entry *const *)a)->path, (*(pl_entry *const *)b)->path);
}

static pl_entry *entry_new(const char *path) {
    pl_entry *e = g_new0(pl_entry, 1);
    e->path = g_strdup(path);
    char *title = g_filename_display_basename(path);
    char *dot = strrchr(title, '.');
    if (dot && dot != title) *dot = 0;
    e->title = title;
    e->uri = g_filename_to_uri(path, NULL, NULL);
    e->id = g_strdup_printf("/org/rediwm/Player/Track/%" G_GUINT64_FORMAT, next_id++);
    return e;
}

static void entry_free(gpointer data) {
    pl_entry *e = data;
    g_free(e->path);
    g_free(e->title);
    g_free(e->uri);
    g_free(e->id);
    g_free(e);
}

static void index_queue(void) {
    if (!by_id) {
        by_id = g_hash_table_new(g_str_hash, g_str_equal);
        by_path = g_hash_table_new(g_str_hash, g_str_equal);
    }
    g_hash_table_remove_all(by_id);
    g_hash_table_remove_all(by_path);
    for (guint i = 0; i < player.queue->len; i++) {
        pl_entry *e = player.queue->pdata[i];
        g_hash_table_insert(by_id, e->id, e);
        g_hash_table_insert(by_path, e->path, e);
    }
    changed = TRUE;
}

/* --- listing, on a worker thread --- */

typedef struct {
    char *folder;
    char *anchor; /* the current track's path, to centre a capped queue on */
} listing_job;

static void listing_job_free(gpointer data) {
    listing_job *job = data;
    g_free(job->folder);
    g_free(job->anchor);
    g_free(job);
}

static void list_folder(GTask *task, gpointer source, gpointer data, GCancellable *cancellable) {
    (void)source;
    (void)cancellable;
    listing_job *job = data;
    GPtrArray *paths = g_ptr_array_new_with_free_func(g_free);
    GDir *dir = g_dir_open(job->folder, 0, NULL);
    if (dir) {
        const char *name;
        while ((name = g_dir_read_name(dir))) {
            if (!candidate(name)) continue;
            char *path = g_build_filename(job->folder, name, NULL);
            if (g_file_test(path, G_FILE_TEST_IS_REGULAR)) g_ptr_array_add(paths, path);
            else g_free(path);
        }
        g_dir_close(dir);
    }
    g_ptr_array_sort(paths, compare_paths);
    if (paths->len > QUEUE_LIMIT) {
        guint at = 0;
        while (at < paths->len && g_strcmp0(paths->pdata[at], job->anchor) < 0) at++;
        guint first = at > QUEUE_LIMIT / 2 ? at - QUEUE_LIMIT / 2 : 0;
        if (first + QUEUE_LIMIT > paths->len) first = paths->len - QUEUE_LIMIT;
        g_ptr_array_remove_range(paths, first + QUEUE_LIMIT, paths->len - first - QUEUE_LIMIT);
        g_ptr_array_remove_range(paths, 0, first);
    }
    g_task_return_pointer(task, paths, (GDestroyNotify)g_ptr_array_unref);
}

static void start_listing(void);

/* Back on the main thread: the new listing replaces the queue, keeping the
 * entries (and so the track IDs) of files that are still there. */
static void listed(GObject *source, GAsyncResult *result, gpointer data) {
    (void)source;
    guint started = GPOINTER_TO_UINT(data);
    GPtrArray *paths = g_task_propagate_pointer(G_TASK(result), NULL);
    listing = FALSE;
    if (started != generation || !paths) {
        if (paths) g_ptr_array_unref(paths);
        if (folder) start_listing(); /* the folder changed meanwhile */
        return;
    }
    gsize old_len = 0;
    pl_entry **old = (pl_entry **)g_ptr_array_steal(player.queue, &old_len);
    g_ptr_array_unref(player.queue);
    GHashTable *kept = g_hash_table_new(g_str_hash, g_str_equal);
    for (guint i = 0; i < old_len; i++) g_hash_table_insert(kept, old[i]->path, old[i]);
    GPtrArray *queue = g_ptr_array_new_full(paths->len + 1, entry_free);
    for (guint i = 0; i < paths->len; i++) {
        pl_entry *e = g_hash_table_lookup(kept, paths->pdata[i]);
        if (e) {
            g_hash_table_remove(kept, e->path);
            e->missing = FALSE;
        } else {
            e = entry_new(paths->pdata[i]);
        }
        g_ptr_array_add(queue, e);
    }
    gboolean same = paths->len == old_len && g_hash_table_size(kept) == 0;
    for (guint i = 0; same && i < old_len; i++) same = old[i] == queue->pdata[i];
    GHashTableIter iter;
    gpointer value;
    g_hash_table_iter_init(&iter, kept);
    while (g_hash_table_iter_next(&iter, NULL, &value)) {
        pl_entry *e = value;
        if (e == player.current) {
            e->missing = TRUE;
            g_ptr_array_add(queue, e);
        } else {
            entry_free(e);
        }
    }
    g_ptr_array_sort(queue, compare_entries);
    g_hash_table_unref(kept);
    g_free(old);
    g_ptr_array_unref(paths);
    player.queue = queue;
    index_queue();
    if (same) changed = FALSE;
    else player_changed();
    if (list_again) start_listing();
}

static void start_listing(void) {
    list_again = FALSE;
    if (listing) {
        list_again = TRUE;
        return;
    }
    listing = TRUE;
    listing_job *job = g_new0(listing_job, 1);
    job->folder = g_strdup(folder);
    job->anchor = g_strdup(player.current ? player.current->path : NULL);
    GTask *task = g_task_new(NULL, NULL, listed, GUINT_TO_POINTER(generation));
    g_task_set_task_data(task, job, listing_job_free);
    g_task_run_in_thread(task, list_folder);
    g_object_unref(task);
}

static void folder_changed(GFileMonitor *m, GFile *file, GFile *other, GFileMonitorEvent event, gpointer data) {
    (void)m;
    (void)data;
    switch (event) {
    case G_FILE_MONITOR_EVENT_CREATED:
    case G_FILE_MONITOR_EVENT_DELETED:
    case G_FILE_MONITOR_EVENT_MOVED_IN:
    case G_FILE_MONITOR_EVENT_MOVED_OUT:
    case G_FILE_MONITOR_EVENT_RENAMED:
        break;
    default:
        return; /* contents and attributes do not change the queue */
    }
    char *name = g_file_get_basename(file);
    char *other_name = other ? g_file_get_basename(other) : NULL;
    gboolean relevant = candidate(name) || (other_name && candidate(other_name));
    g_free(name);
    g_free(other_name);
    if (relevant) start_listing();
}

static void watch(const char *dir) {
    if (monitor) {
        g_file_monitor_cancel(monitor);
        g_clear_object(&monitor);
    }
    GFile *file = g_file_new_for_path(dir);
    monitor = g_file_monitor_directory(file, G_FILE_MONITOR_WATCH_MOVES, NULL, NULL);
    g_object_unref(file);
    if (monitor) g_signal_connect(monitor, "changed", G_CALLBACK(folder_changed), NULL);
}

/* --- queries --- */

pl_entry *queue_enter(const char *path) {
    char *dir = g_path_get_dirname(path);
    if (!player.queue) player.queue = g_ptr_array_new_with_free_func(entry_free);
    if (g_strcmp0(dir, folder) != 0) {
        g_free(folder);
        folder = dir;
        dir = NULL;
        generation++;
        /* The current track is replaced by the caller right after. */
        g_ptr_array_set_size(player.queue, 0);
        player.current = NULL;
        index_queue();
        watch(folder);
        start_listing();
    }
    g_free(dir);
    pl_entry *e = by_path ? g_hash_table_lookup(by_path, path) : NULL;
    if (!e) {
        /* Not listed yet (or just created): queue it now, and let the next
         * listing confirm it. */
        e = entry_new(path);
        g_ptr_array_add(player.queue, e);
        g_ptr_array_sort(player.queue, compare_entries);
        index_queue();
        start_listing();
    }
    return e;
}

pl_entry *queue_find_id(const char *id) {
    return by_id && id ? g_hash_table_lookup(by_id, id) : NULL;
}

pl_entry *queue_neighbour(const pl_entry *from, int step) {
    guint at;
    if (!from || !player.queue || !g_ptr_array_find(player.queue, from, &at)) return NULL;
    if (step < 0) return at > 0 ? player.queue->pdata[at - 1] : NULL;
    return at + 1 < player.queue->len ? player.queue->pdata[at + 1] : NULL;
}

void queue_forget_missing(void) {
    if (!player.queue) return;
    gboolean removed = FALSE;
    for (guint i = player.queue->len; i-- > 0;) {
        pl_entry *e = player.queue->pdata[i];
        if (e->missing && e != player.current) {
            g_ptr_array_remove_index(player.queue, i);
            removed = TRUE;
        }
    }
    if (removed) index_queue();
}

gboolean queue_take_changed(void) {
    gboolean was = changed;
    changed = FALSE;
    return was;
}

void queue_free(void) {
    if (monitor) {
        g_file_monitor_cancel(monitor);
        g_clear_object(&monitor);
    }
    player.current = NULL;
    if (player.queue) g_ptr_array_unref(player.queue);
    player.queue = NULL;
    if (by_id) g_hash_table_unref(by_id);
    if (by_path) g_hash_table_unref(by_path);
    by_id = by_path = NULL;
    g_clear_pointer(&folder, g_free);
    generation++;
}
