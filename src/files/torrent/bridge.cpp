// libtorrent behind a C interface, for the torrent helper in Zig. bridge.h has
// the rules; nothing else may include a libtorrent header.
#include "bridge.h"
#include <algorithm>
#include <cstring>
#include <iostream>
#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/write_resume_data.hpp>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <unistd.h>
#include <vector>
namespace lt = libtorrent;

struct TorrentInfo {
  std::shared_ptr<lt::torrent_info const> info;
};
struct TorrentParams {
  lt::add_torrent_params params;
};
struct TorrentHandle {
  lt::torrent_handle handle;
};
struct TorrentSession {
  std::unique_ptr<lt::session> session;
  std::vector<lt::alert *> alerts;
  // What the last torrent_session_alert() handed out.
  TorrentHandle torrent;
  std::vector<char> resume_data;
};

static_assert(uint8_t(lt::dont_download) == TORRENT_FILE_SKIP);
static_assert(uint8_t(lt::default_priority) == TORRENT_FILE_WANTED);

namespace {

// Copies what fits and a zero byte, and returns the length of all of it.
size_t copy_text(std::string const &text, char *buffer, size_t size) noexcept {
  if (buffer && size) {
    auto n = std::min(text.size(), size - 1);
    memcpy(buffer, text.data(), n);
    buffer[n] = 0;
  }
  return text.size();
}
void set_error(TorrentError *error, char const *text) noexcept {
  if (!error)
    return;
  auto n = strlen(text);
  if (n >= sizeof error->text) {
    n = sizeof error->text - 1;
    // Not in the middle of a UTF-8 character.
    while (n && (static_cast<unsigned char>(text[n]) & 0xc0) == 0x80)
      --n;
  }
  memcpy(error->text, text, n);
  error->text[n] = 0;
}
// Runs `body`, and turns what it throws into a result for C.
template <typename Body> int guarded(TorrentError *error, Body body) noexcept {
  try {
    body();
    return 0;
  } catch (std::exception const &e) {
    set_error(error, e.what());
  } catch (...) {
    set_error(error, "Unknown libtorrent error");
  }
  return -1;
}
// libtorrent's own exceptions add where they come from; users see only this.
void check(lt::error_code const &ec) {
  if (ec)
    throw std::runtime_error(ec.message());
}
void copy_id(lt::info_hash_t const &hashes, TorrentId *out) {
  std::ostringstream text;
  if (hashes.has_v2())
    text << hashes.v2;
  else
    text << hashes.v1;
  copy_text(text.str(), out->text, sizeof out->text);
}
std::vector<lt::download_priority_t> priorities_from(uint8_t const *values,
                                                     size_t count) {
  std::vector<lt::download_priority_t> result;
  result.reserve(count);
  for (size_t i = 0; i < count; ++i)
    result.emplace_back(values[i]);
  return result;
}
lt::torrent_flags_t flags_from(uint32_t bits) {
  lt::torrent_flags_t flags{};
  if (bits & TORRENT_PAUSED)
    flags |= lt::torrent_flags::paused;
  if (bits & TORRENT_UPLOAD_MODE)
    flags |= lt::torrent_flags::upload_mode;
  if (bits & TORRENT_AUTO_MANAGED)
    flags |= lt::torrent_flags::auto_managed;
  if (bits & TORRENT_DUPLICATE_IS_ERROR)
    flags |= lt::torrent_flags::duplicate_is_error;
  return flags;
}

char const *diagnostic(lt::alert const *alert) {
  if (lt::alert_cast<lt::tracker_announce_alert>(alert))
    return "tracker announce";
  if (lt::alert_cast<lt::tracker_reply_alert>(alert))
    return "tracker reply";
  if (lt::alert_cast<lt::tracker_error_alert>(alert))
    return "tracker error";
  if (lt::alert_cast<lt::tracker_warning_alert>(alert))
    return "tracker warning";
  if (lt::alert_cast<lt::peer_connect_alert>(alert))
    return "peer connected";
  if (lt::alert_cast<lt::peer_disconnected_alert>(alert))
    return "peer disconnected";
  if (lt::alert_cast<lt::peer_error_alert>(alert))
    return "peer error";
  if (lt::alert_cast<lt::peer_blocked_alert>(alert))
    return "peer blocked";
  if (lt::alert_cast<lt::portmap_alert>(alert))
    return "port mapping";
  if (lt::alert_cast<lt::portmap_error_alert>(alert))
    return "port mapping error";
  if (lt::alert_cast<lt::listen_failed_alert>(alert))
    return "listen failed";
  if (lt::alert_cast<lt::udp_error_alert>(alert))
    return "UDP error";
  return nullptr;
}

} // namespace

// Torrent files

int torrent_info_load(char const *path, TorrentInfo **out,
                      TorrentError *error) {
  *out = nullptr;
  return guarded(error, [&] {
    lt::error_code ec;
    auto info = std::make_shared<lt::torrent_info>(std::string(path), ec);
    check(ec);
    *out = new TorrentInfo{info};
  });
}
void torrent_info_free(TorrentInfo *info) { delete info; }
int torrent_info_id(TorrentInfo const *info, TorrentId *out,
                    TorrentError *error) {
  return guarded(error, [&] { copy_id(info->info->info_hashes(), out); });
}
size_t torrent_info_name(TorrentInfo const *info, char *buffer, size_t size) {
  return copy_text(info->info->name(), buffer, size);
}
int torrent_info_file_count(TorrentInfo const *info) {
  return info->info->num_files();
}
int torrent_info_file(TorrentInfo const *info, int index, TorrentFile *out,
                      char *path, size_t path_size, TorrentError *error) {
  return guarded(error, [&] {
    if (index < 0 || index >= info->info->num_files())
      throw std::runtime_error("Invalid file index");
    auto const &files = info->info->files();
    lt::file_index_t file(index);
    out->size = files.file_size(file);
    out->pad = files.pad_file_at(file);
    out->symlink = bool(files.file_flags(file) & lt::file_storage::flag_symlink);
    out->path_length = copy_text(files.file_path(file), path, path_size);
  });
}

// Torrents to add

int torrent_params_from_info(TorrentInfo const *info, TorrentParams **out,
                             TorrentError *error) {
  *out = nullptr;
  return guarded(error, [&] {
    auto result = std::make_unique<TorrentParams>();
    // libtorrent 2.0 wants it mutable, but only reads what it is given.
    result->params.ti = std::const_pointer_cast<lt::torrent_info>(info->info);
    result->params.info_hashes = info->info->info_hashes();
    *out = result.release();
  });
}
int torrent_params_from_magnet(char const *uri, TorrentParams **out,
                               TorrentError *error) {
  *out = nullptr;
  return guarded(error, [&] {
    lt::error_code ec;
    auto params = lt::parse_magnet_uri(std::string(uri), ec);
    check(ec);
    *out = new TorrentParams{std::move(params)};
  });
}
int torrent_params_from_resume_data(char const *data, size_t size,
                                    TorrentParams **out, TorrentError *error) {
  *out = nullptr;
  return guarded(error, [&] {
    lt::error_code ec;
    auto params = lt::read_resume_data({data, std::ptrdiff_t(size)}, ec);
    check(ec);
    *out = new TorrentParams{std::move(params)};
  });
}
void torrent_params_free(TorrentParams *params) { delete params; }
int torrent_params_id(TorrentParams const *params, TorrentId *out,
                      TorrentError *error) {
  return guarded(error, [&] { copy_id(params->params.info_hashes, out); });
}
int torrent_params_info(TorrentParams const *params, TorrentInfo **out,
                        TorrentError *error) {
  *out = nullptr;
  return guarded(error, [&] {
    if (params->params.ti)
      *out = new TorrentInfo{params->params.ti};
  });
}
size_t torrent_params_save_path(TorrentParams const *params, char *buffer,
                                size_t size) {
  return copy_text(params->params.save_path, buffer, size);
}
int torrent_params_set_save_path(TorrentParams *params, char const *path,
                                 TorrentError *error) {
  return guarded(error, [&] { params->params.save_path = path; });
}
void torrent_params_set_flags(TorrentParams *params, uint32_t flags,
                              uint32_t mask) {
  params->params.flags &= ~flags_from(mask);
  params->params.flags |= flags_from(flags & mask);
}
int torrent_params_set_priorities(TorrentParams *params,
                                  uint8_t const *priorities, size_t count,
                                  TorrentError *error) {
  return guarded(error, [&] {
    params->params.file_priorities = priorities_from(priorities, count);
  });
}

// Session

int torrent_session_open(int wake_fd, TorrentSession **out,
                         TorrentError *error) {
  *out = nullptr;
  return guarded(error, [&] {
    lt::settings_pack settings;
    settings.set_int(lt::settings_pack::alert_mask,
                     lt::alert_category::error | lt::alert_category::storage |
                         lt::alert_category::status |
                         lt::alert_category::tracker |
                         lt::alert_category::connect |
                         lt::alert_category::peer |
                         lt::alert_category::port_mapping);
    settings.set_int(lt::settings_pack::connections_limit, 100);
    settings.set_int(lt::settings_pack::upload_rate_limit, 1024 * 1024);
    // Peers from the DHT and the local network from the start: a magnet
    // without live trackers has no other way to its file list, and a torrent
    // added before the DHT ran would wait for the next announce round.
    settings.set_bool(lt::settings_pack::enable_dht, true);
    settings.set_bool(lt::settings_pack::enable_lsd, true);
    settings.set_bool(lt::settings_pack::enable_upnp, false);
    settings.set_bool(lt::settings_pack::enable_natpmp, false);
    auto result = std::make_unique<TorrentSession>();
    result->session = std::make_unique<lt::session>(settings);
    // Runs on a libtorrent thread.
    result->session->set_alert_notify([wake_fd] {
      uint64_t one = 1;
      const auto written = write(wake_fd, &one, sizeof one);
      (void)written; // EAGAIN means an alert wake is already pending.
    });
    *out = result.release();
  });
}
void torrent_session_close(TorrentSession *session) {
  if (!session)
    return;
  guarded(nullptr, [&] { session->session->set_alert_notify({}); });
  delete session;
}
int torrent_session_add(TorrentSession *session, TorrentParams const *params,
                        TorrentHandle **out, TorrentError *error) {
  *out = nullptr;
  return guarded(error, [&] {
    auto result = std::make_unique<TorrentHandle>();
    lt::error_code ec;
    result->handle = session->session->add_torrent(params->params, ec);
    check(ec);
    *out = result.release();
  });
}
int torrent_session_remove(TorrentSession *session, TorrentHandle const *handle,
                           TorrentError *error) {
  return guarded(error,
                 [&] { session->session->remove_torrent(handle->handle); });
}

// Torrents in a session

void torrent_handle_free(TorrentHandle *handle) { delete handle; }
bool torrent_handle_valid(TorrentHandle const *handle) {
  return handle->handle.is_valid();
}
bool torrent_handle_equal(TorrentHandle const *a, TorrentHandle const *b) {
  return a->handle == b->handle;
}
int torrent_handle_status(TorrentHandle const *handle, TorrentStatus *out,
                          char *name, size_t name_size, char *save_path,
                          size_t save_path_size, TorrentError *error) {
  return guarded(error, [&] {
    auto s = handle->handle.status();
    *out = {};
    out->paused = bool(s.flags & lt::torrent_flags::paused);
    out->finished = s.is_finished;
    out->checking = s.state == lt::torrent_status::checking_files ||
                    s.state == lt::torrent_status::checking_resume_data;
    out->loading = s.state == lt::torrent_status::checking_resume_data;
    out->failed = bool(s.errc);
    if (s.errc)
      set_error(&out->error, s.errc.message().c_str());
    out->name_length = copy_text(s.name, name, name_size);
    out->save_path_length = copy_text(s.save_path, save_path, save_path_size);
    out->progress_ppm = s.progress_ppm;
    out->download_rate = s.download_payload_rate;
    out->upload_rate = s.upload_payload_rate;
    out->peers = s.num_peers;
    out->known_peers = s.list_peers;
    out->seeds = s.num_seeds;
    out->wanted = s.total_wanted;
    out->wanted_done = s.total_wanted_done;
    out->uploaded = s.all_time_upload;
  });
}
int torrent_handle_info(TorrentHandle const *handle, TorrentInfo **out,
                        TorrentError *error) {
  *out = nullptr;
  return guarded(error, [&] {
    if (auto info = handle->handle.torrent_file())
      *out = new TorrentInfo{info};
  });
}
int torrent_handle_file_progress(TorrentHandle const *handle, int64_t *bytes,
                                 size_t capacity, size_t *count,
                                 TorrentError *error) {
  *count = 0;
  return guarded(error, [&] {
    if (!handle->handle.torrent_file())
      return;
    std::vector<int64_t> progress;
    handle->handle.file_progress(progress,
                                 lt::torrent_handle::piece_granularity);
    std::copy_n(progress.begin(), std::min(progress.size(), capacity), bytes);
    *count = progress.size();
  });
}
int torrent_handle_priorities(TorrentHandle const *handle, uint8_t *priorities,
                              size_t capacity, size_t *count,
                              TorrentError *error) {
  *count = 0;
  return guarded(error, [&] {
    auto current = handle->handle.get_file_priorities();
    for (size_t i = 0; i < std::min(current.size(), capacity); ++i)
      priorities[i] = uint8_t(current[i]);
    *count = current.size();
  });
}
int torrent_handle_needs_save(TorrentHandle const *handle, bool *out,
                              TorrentError *error) {
  *out = false;
  return guarded(error, [&] { *out = handle->handle.need_save_resume_data(); });
}
int torrent_handle_pause(TorrentHandle *handle, TorrentError *error) {
  return guarded(error, [&] { handle->handle.pause(); });
}
int torrent_handle_resume(TorrentHandle *handle, TorrentError *error) {
  return guarded(error, [&] { handle->handle.resume(); });
}
int torrent_handle_set_priorities(TorrentHandle *handle,
                                  uint8_t const *priorities, size_t count,
                                  TorrentError *error) {
  return guarded(error, [&] {
    handle->handle.prioritize_files(priorities_from(priorities, count));
  });
}
int torrent_handle_set_upload_mode(TorrentHandle *handle, bool enabled,
                                   TorrentError *error) {
  return guarded(error, [&] {
    if (enabled)
      handle->handle.set_flags(lt::torrent_flags::upload_mode);
    else
      handle->handle.unset_flags(lt::torrent_flags::upload_mode);
  });
}
int torrent_handle_set_upload_limit(TorrentHandle *handle, int bytes_per_second,
                                    TorrentError *error) {
  return guarded(error,
                 [&] { handle->handle.set_upload_limit(bytes_per_second); });
}
int torrent_handle_clear_error(TorrentHandle *handle, TorrentError *error) {
  return guarded(error, [&] { handle->handle.clear_error(); });
}
int torrent_handle_clear_peers(TorrentHandle *handle, TorrentError *error) {
  return guarded(error, [&] { handle->handle.clear_peers(); });
}
int torrent_handle_reannounce(TorrentHandle *handle, TorrentError *error) {
  return guarded(error, [&] {
    handle->handle.force_reannounce(0, -1,
                                    lt::torrent_handle::ignore_min_interval);
  });
}
int torrent_handle_flush(TorrentHandle *handle, TorrentError *error) {
  return guarded(error, [&] { handle->handle.flush_cache(); });
}
int torrent_handle_request_save(TorrentHandle *handle, TorrentError *error) {
  return guarded(error, [&] {
    handle->handle.save_resume_data(lt::torrent_handle::save_info_dict);
  });
}
int torrent_handle_set_moved(TorrentHandle *handle, char const *path,
                             TorrentError *error) {
  return guarded(error, [&] {
    handle->handle.move_storage(path,
                                lt::move_flags_t::reset_save_path_unchecked);
  });
}

// Alerts

int torrent_session_take_alerts(TorrentSession *session, size_t *count,
                                TorrentError *error) {
  *count = 0;
  return guarded(error, [&] {
    session->alerts.clear();
    session->session->pop_alerts(&session->alerts);
    for (auto alert : session->alerts)
      if (auto kind = diagnostic(alert))
        std::cerr << "Transfers: [" << kind << "] " << alert->message() << '\n';
    *count = session->alerts.size();
  });
}
int torrent_session_alert(TorrentSession *session, size_t index,
                          TorrentAlert *out, TorrentError *error) {
  return guarded(error, [&] {
    *out = {};
    auto alert = session->alerts.at(index);
    if (auto about = dynamic_cast<lt::torrent_alert *>(alert)) {
      session->torrent.handle = about->handle;
      out->torrent = &session->torrent;
    }
    auto fail = [&](lt::error_code const &ec) {
      out->failed = bool(ec);
      if (ec)
        set_error(&out->error, ec.message().c_str());
    };
    if (lt::alert_cast<lt::torrent_paused_alert>(alert)) {
      out->kind = TORRENT_ALERT_PAUSED;
    } else if (lt::alert_cast<lt::cache_flushed_alert>(alert)) {
      out->kind = TORRENT_ALERT_FLUSHED;
    } else if (lt::alert_cast<lt::torrent_removed_alert>(alert)) {
      out->kind = TORRENT_ALERT_REMOVED;
    } else if (auto a = lt::alert_cast<lt::save_resume_data_alert>(alert)) {
      out->kind = TORRENT_ALERT_RESUME_DATA;
      session->resume_data = lt::write_resume_data_buf(a->params);
      out->data = session->resume_data.data();
      out->data_size = session->resume_data.size();
    } else if (auto a =
                   lt::alert_cast<lt::save_resume_data_failed_alert>(alert)) {
      out->kind = TORRENT_ALERT_RESUME_DATA_FAILED;
      fail(a->error);
    } else if (auto a = lt::alert_cast<lt::file_error_alert>(alert)) {
      out->kind = TORRENT_ALERT_FILE_ERROR;
      fail(a->error);
    } else if (auto a = lt::alert_cast<lt::torrent_error_alert>(alert)) {
      out->kind = TORRENT_ALERT_TORRENT_ERROR;
      fail(a->error);
    } else if (auto a = lt::alert_cast<lt::file_prio_alert>(alert)) {
      out->kind = TORRENT_ALERT_PRIORITIES;
      fail(a->error);
    } else if (lt::alert_cast<lt::metadata_received_alert>(alert)) {
      out->kind = TORRENT_ALERT_METADATA;
    } else if (lt::alert_cast<lt::storage_moved_alert>(alert)) {
      out->kind = TORRENT_ALERT_MOVED;
    } else if (auto a =
                   lt::alert_cast<lt::storage_moved_failed_alert>(alert)) {
      out->kind = TORRENT_ALERT_MOVE_FAILED;
      fail(a->error);
    }
  });
}
