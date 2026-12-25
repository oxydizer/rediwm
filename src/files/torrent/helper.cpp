// One per-user torrent session. The UI is a disposable subscriber, never the
// owner of a transfer. All libtorrent and GIO state lives on this main loop.
//
// The parts: this file holds the engine, its alerts and the main loop;
// helper_transfers.cpp adds, configures, persists and restores transfers;
// helper_deletion.cpp checks storage identity and handles deletion;
// helper_peers.cpp publishes snapshots to the Files windows that subscribe
// and takes their commands; helper_session.cpp places app scopes and opens
// the session bus for notifications. helper.hpp has what they share. There
// is no tray icon: Files mirrors downloads as jobs, and the shell's Transfers
// panel shows them.
#include "helper.hpp"
#include <clocale>

namespace helper {

static GMainLoop *loop;
static int wake_fd = -1;
static guint ticker = 0, idle_exit = 0;
static unsigned ticks = 0;
static bool quitting = false, starting = true;
static void saved(std::string const &id) {
  auto it = saves.find(id);
  if (it != saves.end() && --it->second == 0)
    saves.erase(it);
}
void create_engine() {
  if (session)
    return;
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
  session = std::make_unique<lt::session>(settings);
  session->set_alert_notify([] {
    uint64_t one = 1;
    const auto written = write(wake_fd, &one, sizeof one);
    (void)written; // EAGAIN means an alert wake is already pending.
  });
}

static void diagnose_alert(lt::alert const *alert) {
  const char *kind = nullptr;
  if (lt::alert_cast<lt::tracker_announce_alert>(alert))
    kind = "tracker announce";
  else if (lt::alert_cast<lt::tracker_reply_alert>(alert))
    kind = "tracker reply";
  else if (lt::alert_cast<lt::tracker_error_alert>(alert))
    kind = "tracker error";
  else if (lt::alert_cast<lt::tracker_warning_alert>(alert))
    kind = "tracker warning";
  else if (lt::alert_cast<lt::peer_connect_alert>(alert))
    kind = "peer connected";
  else if (lt::alert_cast<lt::peer_disconnected_alert>(alert))
    kind = "peer disconnected";
  else if (lt::alert_cast<lt::peer_error_alert>(alert))
    kind = "peer error";
  else if (lt::alert_cast<lt::peer_blocked_alert>(alert))
    kind = "peer blocked";
  else if (lt::alert_cast<lt::portmap_alert>(alert))
    kind = "port mapping";
  else if (lt::alert_cast<lt::portmap_error_alert>(alert))
    kind = "port mapping error";
  else if (lt::alert_cast<lt::listen_failed_alert>(alert))
    kind = "listen failed";
  else if (lt::alert_cast<lt::udp_error_alert>(alert))
    kind = "UDP error";

  if (kind)
    std::cerr << "Transfers: [" << kind << "] "
              << alert->message() << '\n';
}

void wake_engine() {
  if (!session) {
    create_engine();
    restore();
  }
}
static void sleep_engine() {
  if (!session)
    return;
  for (auto &[id, t] : transfers) {
    if (t.handle.is_valid())
      t.cache_transfer();
    t.handle = {};
  }
  session->set_alert_notify({});
  session.reset();
}
// The engine may sleep, and what the transfer says now stays right. Not while
// libtorrent has yet to look at one that was just restored: that takes a moment,
// also when it is paused, and until then its progress is wrong.
static bool resting(Transfer const &t) {
  auto s = t.status();
  return (s.flags & lt::torrent_flags::paused) &&
         (!t.handle.is_valid() || s.errc ||
          s.state != lt::torrent_status::checking_resume_data);
}
// Finished, and known to be. While it checks what is on the disk, libtorrent can
// call a torrent finished before it has looked, and does not always confirm a
// pause then with the torrent_paused_alert that publishing waits for.
static bool finished(lt::torrent_status const &s) {
  return s.is_finished && s.state != lt::torrent_status::checking_files &&
         s.state != lt::torrent_status::checking_resume_data;
}

// Finished, and not in its own folder yet: maintain() starts that. It may have
// looked just before libtorrent knew that the torrent is finished.
static bool publication_due(Transfer const &t, lt::torrent_status const &s) {
  return t.handle.is_valid() && !t.pending && !t.configuring && finished(s) &&
         !t.published && !t.moving && !s.errc && t.error.empty();
}
static bool active() {
  for (auto &[id, t] : transfers)
    if (t.deletion_active() ||
        (!t.deleting() && (t.moving || t.configuring || !resting(t) ||
                         publication_due(t, t.status()))))
      return true;
  return false;
}
void advance_deletion(Transfer &t) {
  if (t.deletion_phase != DeletionPhase::waiting_storage)
    return;

  t.resume_after_publish = false;
  t.start_after_priority = false;

  // A submitted storage move must settle before capturing its path.
  if (t.storage_move_submitted || t.configuring)
    return;

  // Publication awaiting pause has not moved anything yet.
  t.moving = false;

  if (!t.handle.is_valid())
    throw std::runtime_error("Torrent handle unavailable for deletion");

  if (t.deletion_mode == DeletionMode::none)
    throw std::runtime_error("Missing torrent deletion mode");

  // Commit intent before detaching the torrent.
  persist(t);

  if (t.handle.status().flags & lt::torrent_flags::paused) {
    // An already paused torrent may not emit another pause alert.
    t.deletion_phase = DeletionPhase::waiting_flush;
    t.handle.flush_cache();
  } else {
    t.deletion_phase = DeletionPhase::waiting_pause;
    t.handle.pause();
  }
}

static void maintain() {
  std::vector<std::string> completed;
  for (auto &[id, t] : transfers) {
    if (t.deleting()) {
      try {
        if (t.deletion_phase == DeletionPhase::ready &&
            !t.deletion_probe &&
            deletion_workers.empty()) {
          authorize_deletion_cleanup(t);
          auto snapshot = t;
          deletion_workers.emplace(
              id, std::async(std::launch::async,
                             [snapshot = std::move(snapshot)] {
                               execute_deletion_cleanup(snapshot);
                             }));
          t.deletion_phase = DeletionPhase::cleaning;
        } else if (t.deletion_phase == DeletionPhase::cleaning) {
          auto worker = deletion_workers.find(id);
          if (worker == deletion_workers.end())
            throw std::runtime_error("Missing torrent cleanup worker");
          if (worker->second.wait_for(std::chrono::seconds(0)) ==
              std::future_status::ready) {
            auto result = std::move(worker->second);
            deletion_workers.erase(worker);
            result.get();
            finish_deletion_registration(t);
            completed.push_back(id);
          }
        } else {
          advance_deletion(t);
        }
      } catch (std::exception const &e) {
        t.error = e.what();
        t.deletion_phase = DeletionPhase::failed;
      }
      continue;
    }
    if (!session)
      continue;
    auto s = t.status();
    if (publication_due(t, s)) {
      t.moving = true;
      t.resume_after_publish =
          !(s.flags & lt::torrent_flags::paused) && t.ratio != 0;
      if (s.flags & lt::torrent_flags::paused)
        publish_storage(t);
      else
        t.handle.pause();
    }
    if (!t.pending && finished(s) && !(s.flags & lt::torrent_flags::paused) &&
        (t.ratio == 0 ||
         s.all_time_upload >= std::max<int64_t>(s.total_wanted, 1) * t.ratio)) {
      t.resume_after_publish = false;
      t.handle.pause();
      request_save(t);
    }
  }
  for (auto const &id : completed)
    transfers.erase(id);
}
static gboolean tick(gpointer) {
  ++ticks;
  if (ticks % 30 == 0)
    for (auto &[id, t] : transfers)
      if (!t.deleting() && t.handle.is_valid() &&
          t.handle.need_save_resume_data())
        request_save(t);
  maintain();
  publish();
  if (!active()) {
    ticker = 0;
    schedule();
    return G_SOURCE_REMOVE;
  }
  return G_SOURCE_CONTINUE;
}
void schedule() {
  if (!active() && saves.empty())
    sleep_engine();
  if (active() && !ticker)
    ticker = g_timeout_add_seconds(1, tick, nullptr);
  bool deleting = false;
  for (auto const &[id, t] : transfers)
    if (t.deletion_active() && !t.deletion_probe) {
      deleting = true;
      break;
    }
  if (quitting && saves.empty() && deletion_workers.empty() && !deleting)
    g_main_loop_quit(loop);
  // Let a concurrently opening Files window finish its connection before
  // retiring a stopped session. This is one deadline, never an idle poll.
  if (!starting && !active() && peers.empty() && saves.empty() &&
      deletion_workers.empty() && !idle_exit)
    idle_exit = g_timeout_add(
        250,
        [](gpointer) -> gboolean {
          idle_exit = 0;
          if (!active() && peers.empty() && saves.empty() &&
              deletion_workers.empty())
            g_main_loop_quit(loop);
          return G_SOURCE_REMOVE;
        },
        nullptr);
}
// A write error can leave a manually managed torrent in upload-only mode.
// A failed priority change may never receive a successful file_prio_alert.
// Keep the requested files for Resume, but let the idle engine sleep.
static void download_error(Transfer &t, lt::error_code const &error) {
  if (t.deleting() || !error || !t.error.empty())
    return;
  t.error = error.message();
  t.configuring = false;
  t.start_after_priority = false;
  t.handle.pause();
  request_save(t);
}

static gboolean alerts(gint, GIOCondition, gpointer) {
  uint64_t value;
  while (read(wake_fd, &value, sizeof value) > 0) {
  }
  if (!session)
    return G_SOURCE_CONTINUE;
  std::vector<lt::alert *> events;
  session->pop_alerts(&events);
  for (auto alert : events) {
    diagnose_alert(alert);
    auto ta = dynamic_cast<lt::torrent_alert *>(alert);
    if (!ta)
      continue;
    Transfer *t = nullptr;
    for (auto &[id, item] : transfers)
      if (item.handle == ta->handle) {
        t = &item;
        break;
      }
    if (!t)
      continue;
    try {
      if (t->deletion_phase == DeletionPhase::waiting_disk &&
          lt::alert_cast<lt::torrent_removed_alert>(alert)) {
        saves.erase(t->id);
        t->deletion_phase = DeletionPhase::ready;
        t->handle = {};
        continue;
      }

      if (t->deletion_phase == DeletionPhase::waiting_pause &&
          lt::alert_cast<lt::torrent_paused_alert>(alert)) {
        t->deletion_phase = DeletionPhase::waiting_flush;
        t->handle.flush_cache();
        continue;
      }

      if (t->deletion_phase == DeletionPhase::waiting_flush &&
          lt::alert_cast<lt::cache_flushed_alert>(alert)) {
        if (!(t->handle.status().flags & lt::torrent_flags::paused))
          throw std::runtime_error("Torrent resumed during deletion");
        // Record exactly what this transfer owns before detaching it.
        // Cleanup and crash recovery must never infer ownership from a
        // directory listing.
        persist_deletion_manifest(*t);
        t->cache_transfer();
        t->cached.flags |= lt::torrent_flags::paused;
        t->deletion_phase = DeletionPhase::waiting_disk;
        session->remove_torrent(t->handle);
        continue;
      }

      if (auto a = lt::alert_cast<lt::save_resume_data_alert>(alert)) {
        if (t->deletion_phase != DeletionPhase::waiting_disk &&
            t->deletion_phase != DeletionPhase::ready) {
          auto bytes = lt::write_resume_data_buf(a->params);
          atomic_write(state_dir + "/" + t->id + ".resume",
                       std::string(bytes.data(), bytes.size()));
          if (!t->error.empty() && t->can_resume())
            persist(*t);
        }
        saved(t->id);
      }
      if (lt::alert_cast<lt::save_resume_data_failed_alert>(alert))
        saved(t->id);
      if (auto a = lt::alert_cast<lt::file_error_alert>(alert))
        download_error(*t, a->error);
      if (auto a = lt::alert_cast<lt::torrent_error_alert>(alert))
        download_error(*t, a->error);
      if (auto a = lt::alert_cast<lt::file_prio_alert>(alert);
          a && t->configuring) {
        if (a->error)
          download_error(*t, a->error);
        else if (t->handle.get_file_priorities() == t->requested_priorities)
          finish_configuration(*t);
      }
      if (!t->deleting() && t->pending &&
          lt::alert_cast<lt::metadata_received_alert>(alert)) {
        t->handle.pause();
        validate(*t->info());
        if (snapshot().size() > max_packet - 4096)
          throw std::runtime_error(
              "File list exceeds the session metadata limit");
        request_save(*t);
      }
      if (!t->deleting() && t->moving &&
          lt::alert_cast<lt::torrent_paused_alert>(alert))
        publish_storage(*t);
      if (lt::alert_cast<lt::storage_moved_alert>(alert)) {
        t->moving = false;
        t->storage_move_submitted = false;
        t->published = true;
        if (t->deleting()) {
          t->resume_after_publish = false;
          continue;
        }
        if (t->resume_after_publish)
          t->handle.resume();
        persist(*t);
        request_save(*t);
        if (auto session = session_bus())
          g_dbus_connection_call(
              session, "org.freedesktop.Notifications",
              "/org/freedesktop/Notifications", "org.freedesktop.Notifications",
              "Notify",
              g_variant_new(
                  "(susss@as@a{sv}i)", "Files", 0u, "folder-download",
                  "Download complete", t->status().name.c_str(),
                  g_variant_new_strv(nullptr, 0),
                  g_variant_new_array(G_VARIANT_TYPE("{sv}"), nullptr, 0), -1),
              nullptr, G_DBUS_CALL_FLAGS_NO_AUTO_START, 2000, nullptr, nullptr,
              nullptr);
      }
      if (auto a = lt::alert_cast<lt::storage_moved_failed_alert>(alert)) {
        t->moving = false;
        t->storage_move_submitted = false;
        t->error = "Could not publish download: " + a->error.message();
        if (t->deleting()) {
          t->deletion_phase = DeletionPhase::failed;
          continue;
        }
        t->handle.pause();
        request_save(*t);
      }
    } catch (std::exception const &e) {
      t->error = e.what();
      if (t->deleting())
        t->deletion_phase = DeletionPhase::failed;
      if (t->handle.is_valid())
        t->handle.pause();
      saved(t->id);
    }
  }
  maintain();
  publish();
  schedule();
  return G_SOURCE_CONTINUE;
}
static gboolean stop(gpointer) {
  quitting = true;
  for (auto &[id, t] : transfers)
    if (!t.deleting())
      request_save(t);
  schedule();
  g_timeout_add_seconds(
      5,
      [](gpointer) -> gboolean {
        if (!deletion_workers.empty())
          return G_SOURCE_CONTINUE;
        g_main_loop_quit(loop);
        return G_SOURCE_REMOVE;
      },
      nullptr);
  return G_SOURCE_REMOVE;
}

} // namespace helper

using namespace helper;

int main(int argc, char **argv) {
  // libtorrent 2.0 converts paths by the locale; without one a folder such as
  // "Téléchargements" becomes another folder. Only the character type: messages
  // and numbers stay as they are.
  setlocale(LC_CTYPE, "");
  umask(0077);
  signal(SIGPIPE, SIG_IGN);
  try {
    if (getuid() == 0)
      throw std::runtime_error("Transfers must run as a user");
    const char *runtime = getenv("XDG_RUNTIME_DIR");
    if (!runtime)
      throw std::runtime_error("Missing runtime directory");
    struct stat st{};
    if (lstat(runtime, &st) || !S_ISDIR(st.st_mode) || st.st_uid != getuid() ||
        (st.st_mode & 077))
      throw std::runtime_error("Runtime directory is not private");
    auto socket_path = std::string(runtime) + "/files-transfers.sock";
    auto lock_path = socket_path + ".lock";
    int lock = open(lock_path.c_str(),
                    O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB))
      return 0;
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (socket_path.size() >= sizeof address.sun_path)
      throw std::runtime_error("Runtime path too long");
    strcpy(address.sun_path, socket_path.c_str());
    int listener =
        socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    unlink(socket_path.c_str());
    if (bind(listener, reinterpret_cast<sockaddr *>(&address),
             sizeof address) ||
        listen(listener, 16))
      throw std::runtime_error("Cannot listen for Files");
    const char *state = getenv("XDG_STATE_HOME");
    const char *home = getenv("HOME");
    state_dir =
        std::string(state ? state : (home ? home : "")) +
        (state ? "/rediwm/transfers" : "/.local/state/rediwm/transfers");
    fs::create_directories(state_dir);
    struct stat state_stat{};
    if (lstat(state_dir.c_str(), &state_stat) || !S_ISDIR(state_stat.st_mode) ||
        state_stat.st_uid != getuid() || (state_stat.st_mode & 077))
      throw std::runtime_error("Transfer state directory is not private");
    // Scope policy is supplied by the Files launcher, which uses the same
    // native/nested rules as its other user-app launches.
    use_scopes = argc > 1 && !strcmp(argv[1], "--scope");
    place_scope(getpid(), "transfers");
    loop = g_main_loop_new(nullptr, false);
    wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    g_unix_fd_add(wake_fd, G_IO_IN, alerts, nullptr);
    g_unix_fd_add(listener, G_IO_IN, accept_peer, nullptr);
    g_unix_signal_add(SIGTERM, stop, nullptr);
    g_unix_signal_add(SIGINT, stop, nullptr);
    restore();
    if (active())
      ticker = g_timeout_add_seconds(1, tick, nullptr);
    // Allow the spawning window time to connect; no recurring idle timer.
    g_timeout_add_seconds(
        5,
        [](gpointer) -> gboolean {
          starting = false;
          schedule();
          return G_SOURCE_REMOVE;
        },
        nullptr);
    g_main_loop_run(loop);
    sleep_engine();
    close(wake_fd);
    close(listener);
    unlink(socket_path.c_str());
    close(lock);
    g_main_loop_unref(loop);
  } catch (std::exception const &e) {
    std::cerr << "Transfers: " << e.what() << '\n';
    return 1;
  }
}
