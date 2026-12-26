/* libtorrent for Zig: the only part of the torrent helper that knows libtorrent.
 * It decides nothing and touches no file of ours except reading a .torrent.
 *
 * - No C++ exception leaves it. A function that can fail returns 0, or -1 with
 *   the reason in `error` (which may be NULL).
 * - Every object is opaque and freed with its own function; NULL is fine there.
 * - Text is copied out. A function that returns a length returns the full one,
 *   like snprintf: when it is not below `size`, the copy was cut. Copies end in a
 *   zero byte, and names and paths are raw bytes, not always UTF-8.
 * - Use it from one thread. */
#ifndef REDIWM_TORRENT_BRIDGE_H
#define REDIWM_TORRENT_BRIDGE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct TorrentSession TorrentSession;
/* A torrent in a session. Outlives both; it is then no longer valid. */
typedef struct TorrentHandle TorrentHandle;
/* What a .torrent file says: names and sizes. Never changes. */
typedef struct TorrentInfo TorrentInfo;
/* A torrent about to be added. */
typedef struct TorrentParams TorrentParams;

/* Long enough for libtorrent's messages; a longer one is cut at a whole character. */
typedef struct {
  char text[512];
} TorrentError;

/* A v1 or v2 hash in hexadecimal: 40 or 64 characters. */
typedef struct {
  char text[65];
} TorrentId;

/* File priorities. libtorrent has others; we use only these two. */
enum { TORRENT_FILE_SKIP = 0, TORRENT_FILE_WANTED = 4 };

/* --- Torrent files --- */

/* The caller checks first that `path` is a file of acceptable size. */
int torrent_info_load(char const *path, TorrentInfo **out, TorrentError *error);
void torrent_info_free(TorrentInfo *info);
int torrent_info_id(TorrentInfo const *info, TorrentId *out, TorrentError *error);
size_t torrent_info_name(TorrentInfo const *info, char *buffer, size_t size);

typedef struct {
  int64_t size;
  size_t path_length;
  /* Padding between files: not shown and not saved. */
  bool pad;
  bool symlink;
} TorrentFile;
int torrent_info_file_count(TorrentInfo const *info);
/* The path is relative to the storage folder, and unchecked. */
int torrent_info_file(TorrentInfo const *info, int index, TorrentFile *out,
                      char *path, size_t path_size, TorrentError *error);

/* --- Torrents to add --- */

int torrent_params_from_info(TorrentInfo const *info, TorrentParams **out,
                             TorrentError *error);
int torrent_params_from_magnet(char const *uri, TorrentParams **out,
                               TorrentError *error);
/* `data` is what TORRENT_ALERT_RESUME_DATA gave. */
int torrent_params_from_resume_data(char const *data, size_t size,
                                    TorrentParams **out, TorrentError *error);
void torrent_params_free(TorrentParams *params);
int torrent_params_id(TorrentParams const *params, TorrentId *out,
                      TorrentError *error);
/* `out` is NULL while the file list is unknown (a magnet). Free it. */
int torrent_params_info(TorrentParams const *params, TorrentInfo **out,
                        TorrentError *error);
size_t torrent_params_save_path(TorrentParams const *params, char *buffer,
                                size_t size);
int torrent_params_set_save_path(TorrentParams *params, char const *path,
                                 TorrentError *error);
enum {
  TORRENT_PAUSED = 1,
  /* Nothing downloads, also when not paused. */
  TORRENT_UPLOAD_MODE = 2,
  /* libtorrent decides when to pause and resume. */
  TORRENT_AUTO_MANAGED = 4,
  /* Adding a torrent that is already there fails. */
  TORRENT_DUPLICATE_IS_ERROR = 8,
};
/* Sets the flags in `mask` to what they are in `flags`. */
void torrent_params_set_flags(TorrentParams *params, uint32_t flags,
                              uint32_t mask);
int torrent_params_set_priorities(TorrentParams *params,
                                  uint8_t const *priorities, size_t count,
                                  TorrentError *error);

/* --- Session --- */

/* `wake_fd` is a nonblocking eventfd. It becomes readable when there are alerts,
 * and must stay open until the session is closed. */
int torrent_session_open(int wake_fd, TorrentSession **out, TorrentError *error);
/* Waits for libtorrent to stop, trackers included. */
void torrent_session_close(TorrentSession *session);
/* Leaves `params` as it was. Free both. */
int torrent_session_add(TorrentSession *session, TorrentParams const *params,
                        TorrentHandle **out, TorrentError *error);
/* Never deletes downloaded files. The handle still has to be freed. */
int torrent_session_remove(TorrentSession *session, TorrentHandle const *handle,
                           TorrentError *error);

/* --- Torrents in a session --- */

void torrent_handle_free(TorrentHandle *handle);
/* False once the torrent was removed or the session closed. */
bool torrent_handle_valid(TorrentHandle const *handle);
bool torrent_handle_equal(TorrentHandle const *a, TorrentHandle const *b);

typedef struct {
  bool paused;
  /* Nothing left to download. Can be true too early while `checking`. */
  bool finished;
  /* Looking at what is on the disk. A paused torrent can stay like this. */
  bool checking;
  /* Just added, and not looked at yet: nothing else here is right. It takes a
   * moment, also when paused. */
  bool loading;
  bool failed;
  /* Why, if `failed`. */
  TorrentError error;
  size_t name_length, save_path_length;
  /* Of the wanted files, in millionths. */
  int32_t progress_ppm;
  int32_t download_rate, upload_rate;
  int32_t peers, known_peers, seeds;
  /* Bytes. */
  int64_t wanted, wanted_done, uploaded;
} TorrentStatus;
int torrent_handle_status(TorrentHandle const *handle, TorrentStatus *out,
                          char *name, size_t name_size, char *save_path,
                          size_t save_path_size, TorrentError *error);
/* `out` is NULL while the file list is unknown. Free it. */
int torrent_handle_info(TorrentHandle const *handle, TorrentInfo **out,
                        TorrentError *error);
/* One entry for each file, padding included. `count` is how many there are, and
 * at most `capacity` are written. Before the file list is known, none are. */
int torrent_handle_file_progress(TorrentHandle const *handle, int64_t *bytes,
                                 size_t capacity, size_t *count,
                                 TorrentError *error);
int torrent_handle_priorities(TorrentHandle const *handle, uint8_t *priorities,
                              size_t capacity, size_t *count,
                              TorrentError *error);
int torrent_handle_needs_save(TorrentHandle const *handle, bool *out,
                              TorrentError *error);

/* These only ask. What came of it is an alert, where one is named. */

/* TORRENT_ALERT_PAUSED, but not always: not if it was paused already, and
 * sometimes not while `checking`. */
int torrent_handle_pause(TorrentHandle *handle, TorrentError *error);
int torrent_handle_resume(TorrentHandle *handle, TorrentError *error);
/* TORRENT_ALERT_PRIORITIES */
int torrent_handle_set_priorities(TorrentHandle *handle,
                                  uint8_t const *priorities, size_t count,
                                  TorrentError *error);
int torrent_handle_set_upload_mode(TorrentHandle *handle, bool enabled,
                                   TorrentError *error);
int torrent_handle_set_upload_limit(TorrentHandle *handle, int bytes_per_second,
                                    TorrentError *error);
int torrent_handle_clear_error(TorrentHandle *handle, TorrentError *error);
int torrent_handle_clear_peers(TorrentHandle *handle, TorrentError *error);
/* Asks every tracker for peers now. */
int torrent_handle_reannounce(TorrentHandle *handle, TorrentError *error);
/* TORRENT_ALERT_FLUSHED */
int torrent_handle_flush(TorrentHandle *handle, TorrentError *error);
/* TORRENT_ALERT_RESUME_DATA or TORRENT_ALERT_RESUME_DATA_FAILED */
int torrent_handle_request_save(TorrentHandle *handle, TorrentError *error);
/* Tells libtorrent that the caller has moved the files to `path`. It moves and
 * checks nothing itself. TORRENT_ALERT_MOVED or TORRENT_ALERT_MOVE_FAILED */
int torrent_handle_set_moved(TorrentHandle *handle, char const *path,
                             TorrentError *error);

/* --- Alerts --- */

typedef enum {
  TORRENT_ALERT_OTHER,
  TORRENT_ALERT_PAUSED,
  TORRENT_ALERT_FLUSHED,
  TORRENT_ALERT_REMOVED,
  TORRENT_ALERT_RESUME_DATA,
  TORRENT_ALERT_RESUME_DATA_FAILED,
  /* A file could not be read or written. */
  TORRENT_ALERT_FILE_ERROR,
  TORRENT_ALERT_TORRENT_ERROR,
  TORRENT_ALERT_PRIORITIES,
  /* A magnet now knows its file list. */
  TORRENT_ALERT_METADATA,
  TORRENT_ALERT_MOVED,
  TORRENT_ALERT_MOVE_FAILED,
} TorrentAlertKind;

typedef struct {
  TorrentAlertKind kind;
  /* The torrent it is about, or NULL. Do not free it. */
  TorrentHandle const *torrent;
  /* Set by the error kinds, and by TORRENT_ALERT_PRIORITIES if it failed. */
  bool failed;
  TorrentError error;
  /* For TORRENT_ALERT_RESUME_DATA. */
  char const *data;
  size_t data_size;
} TorrentAlert;
/* Takes the alerts that are waiting and logs those about trackers, peers and
 * ports to stderr. The ones taken before are gone. */
int torrent_session_take_alerts(TorrentSession *session, size_t *count,
                                TorrentError *error);
/* What `out` points to lasts until the next call of this function or of
 * torrent_session_take_alerts. */
int torrent_session_alert(TorrentSession *session, size_t index,
                          TorrentAlert *out, TorrentError *error);

#ifdef __cplusplus
}
#endif
#endif
