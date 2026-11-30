// Transfers: adding, configuring, persisting and restoring them, and the
// commands Files sends. Part of rediwm-transfers (helper.cpp).
#include "helper.hpp"
#include <algorithm>
#include <dirent.h>
#include <linux/openat2.h>

namespace helper {

void request_save(Transfer &t) {
  if (t.handle.is_valid() && !t.deleting()) {
    ++saves[t.id];
    t.handle.save_resume_data(lt::torrent_handle::save_info_dict);
  }
}
void finish_configuration(Transfer &t) {
  t.configuring = false;
  t.pending = false;
  t.requested_priorities.clear();
  if (t.deleting()) {
    t.start_after_priority = false;
    return;
  }
  t.handle.set_upload_limit(t.limit);
  t.handle.unset_flags(lt::torrent_flags::upload_mode);
  if (t.start_after_priority) {
    t.handle.resume();
    // Peers now, not at the next interval (minutes for a finished one).
    t.handle.force_reannounce(0, -1, lt::torrent_handle::ignore_min_interval);
  }
  persist(t);
  request_save(t);
}
static std::string hash_id(lt::info_hash_t const &h) {
  std::ostringstream out;
  if (h.has_v2())
    out << h.v2;
  else
    out << h.v1;
  return out.str();
}
void atomic_write(std::string const &path, std::string const &data) {
  auto tmp = path + ".tmp";
  int fd = open(tmp.c_str(),
                O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
  if (fd < 0)
    throw std::runtime_error("Cannot save transfer state");
  size_t n = 0;
  while (n < data.size()) {
    auto r = write(fd, data.data() + n, data.size() - n);
    if (r <= 0) {
      close(fd);
      throw std::runtime_error("Cannot save transfer state");
    }
    n += size_t(r);
  }
  bool ok = fsync(fd) == 0;
  close(fd);
  if (!ok || rename(tmp.c_str(), path.c_str()))
    throw std::runtime_error("Cannot save transfer state");
  // The rename must survive a crash, not just the file contents.
  auto parent = fs::path(path).parent_path();
  int dir = open(parent.c_str(),
                 O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (dir < 0)
    throw std::runtime_error("Cannot open transfer state directory");
  ok = fsync(dir) == 0;
  close(dir);
  if (!ok)
    throw std::runtime_error("Cannot sync transfer state directory");
}
void persist(Transfer &t) {
  GKeyFile *key = g_key_file_new();
  g_key_file_set_string(key, "transfer", "source", t.source.c_str());
  g_key_file_set_string(key, "transfer", "destination", t.destination.c_str());
  g_key_file_set_string(key, "transfer", "publication", t.publication.c_str());
  g_key_file_set_uint64(key, "transfer", "storage_device",
                        t.storage_device);
  g_key_file_set_uint64(key, "transfer", "storage_inode",
                        t.storage_inode);
  g_key_file_set_boolean(key, "transfer", "pending", t.pending);
  g_key_file_set_boolean(key, "transfer", "published", t.published);
  g_key_file_set_integer(key, "transfer", "ratio", t.ratio);
  g_key_file_set_integer(key, "transfer", "limit", t.limit);
  g_key_file_set_integer(key, "transfer", "deletion_mode",
                         static_cast<int>(t.deletion_mode));
  g_key_file_set_boolean(key, "transfer", "deletion_probe",
                         t.deletion_probe);
  gsize n;
  char *data = g_key_file_to_data(key, &n, nullptr);
  try {
    atomic_write(state_dir + "/" + t.id + ".ini", std::string(data, n));
  } catch (...) {
    g_free(data);
    g_key_file_unref(key);
    throw;
  }
  g_free(data);
  g_key_file_unref(key);
}

static fs::path normalized_directory(fs::path path) {
  for (auto const &part : path)
    if (part == "..")
      throw std::runtime_error("Unsafe parent directory component");
  path = path.lexically_normal();
  while (path != path.root_path() && path.filename().empty())
    path = path.parent_path();
  return path;
}

static fs::path deletion_root(Transfer const &t,
                              fs::path const &storage_path) {
  if ((t.id.size() != 40 && t.id.size() != 64) ||
      t.id.find_first_not_of("0123456789abcdef") != std::string::npos)
    throw std::runtime_error("Invalid torrent identity");

  auto destination = normalized_directory(t.destination);
  if (!destination.is_absolute())
    throw std::runtime_error("Invalid torrent destination");

  auto expected = destination / ".rediwm-partials" / t.id;
  if (t.published) {
    expected = normalized_directory(t.publication);
    if (!expected.is_absolute() ||
        expected.parent_path() != destination ||
        expected.extension() != ".download")
      throw std::runtime_error("Invalid torrent publication directory");
  }

  auto storage = normalized_directory(storage_path);
  if (!storage.is_absolute() || storage == destination ||
      storage != expected)
    throw std::runtime_error("Torrent storage is outside its deletion boundary");

  return storage;
}

static fs::path deletion_root(Transfer const &t) {
  return deletion_root(t, t.handle.status().save_path);
}

static void protect_torrent_source(Transfer const &t,
                                   fs::path const &storage) {
  if (t.source.rfind("magnet:?", 0) == 0)
    return;

  auto root = fs::canonical(storage);
  auto source = fs::path(t.source);
  auto contains = [&](fs::path const &path) {
    auto relative = path.lexically_relative(root);
    return !relative.empty() && !relative.is_absolute() &&
           *relative.begin() != "..";
  };

  auto source_entry =
      fs::weakly_canonical(source.parent_path()) / source.filename();

  if (contains(source_entry) ||
      contains(fs::weakly_canonical(source)))
    throw std::runtime_error(
        "Torrent storage contains the original torrent file");
}

static int open_deletion_root(fs::path const &path) {
  if (!path.is_absolute() || path == path.root_path())
    throw std::runtime_error("Invalid deletion root");

  int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (fd < 0)
    throw std::runtime_error("Cannot open filesystem root");

  for (auto const &part : path.relative_path()) {
    if (part.empty() || part == "." || part == "..") {
      close(fd);
      throw std::runtime_error("Invalid deletion path component");
    }
    int next = openat(fd, part.c_str(),
                      O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    close(fd);
    if (next < 0)
      throw std::runtime_error("Cannot safely open torrent storage");
    fd = next;
  }
  return fd;
}

static int open_cleanup_directory(int parent, char const *name) {
  struct open_how how {};
  how.flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW;
  how.resolve = RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS |
                RESOLVE_NO_XDEV;
  int fd = static_cast<int>(
      syscall(SYS_openat2, parent, name, &how, sizeof(how)));
  if (fd < 0)
    throw std::runtime_error("Cannot safely open cleanup directory");
  return fd;
}

static void remove_directory_contents(int fd) {
  int scan_fd = dup(fd);
  if (scan_fd < 0)
    throw std::runtime_error("Cannot duplicate cleanup descriptor");

  DIR *stream = fdopendir(scan_fd);
  if (!stream) {
    close(scan_fd);
    throw std::runtime_error("Cannot enumerate torrent directory");
  }
  auto close_stream = [](DIR *dir) { closedir(dir); };
  std::unique_ptr<DIR, decltype(close_stream)> entries(stream, close_stream);

  for (;;) {
    errno = 0;
    auto *entry = readdir(entries.get());
    if (!entry) {
      if (errno)
        throw std::runtime_error("Cannot read torrent directory");
      break;
    }

    std::string name = entry->d_name;
    if (name == "." || name == "..")
      continue;

    struct stat st {};
    if (fstatat(fd, name.c_str(), &st, AT_SYMLINK_NOFOLLOW))
      throw std::runtime_error("Cannot inspect torrent directory entry");

    if (S_ISDIR(st.st_mode)) {
      int child = open_cleanup_directory(fd, name.c_str());
      try {
        struct stat opened {};
        if (fstat(child, &opened) ||
            opened.st_dev != st.st_dev ||
            opened.st_ino != st.st_ino)
          throw std::runtime_error("Cleanup directory identity changed");

        remove_directory_contents(child);

        struct stat current {};
        if (fstatat(fd, name.c_str(), &current, AT_SYMLINK_NOFOLLOW) ||
            current.st_dev != opened.st_dev ||
            current.st_ino != opened.st_ino)
          throw std::runtime_error("Cleanup directory was replaced");

        if (unlinkat(fd, name.c_str(), AT_REMOVEDIR))
          throw std::runtime_error("Cannot remove torrent subdirectory");
      } catch (...) {
        close(child);
        throw;
      }
      close(child);
    } else {
      if (unlinkat(fd, name.c_str(), 0))
        throw std::runtime_error("Cannot remove torrent directory entry");
    }
  }
}

static void verify_storage_identity(Transfer const &t,
                                    fs::path const &path) {
  if (t.storage_inode == 0)
    throw std::runtime_error("Torrent storage identity is not recorded");

  struct stat st {};
  int fd = open_deletion_root(path);
  bool ok = fstat(fd, &st) == 0;
  close(fd);

  if (!ok || st.st_uid != getuid() ||
      static_cast<uint64_t>(st.st_dev) != t.storage_device ||
      static_cast<uint64_t>(st.st_ino) != t.storage_inode)
    throw std::runtime_error("Torrent storage directory identity changed");
}

static fs::path cleanup_path(Transfer const &t,
                             fs::path const &storage) {
  return storage.parent_path() / (".rediwm-delete-" + t.id);
}

static fs::path isolate_deletion_root(Transfer const &t,
                                       fs::path const &storage) {
  auto target = cleanup_path(t, storage);
  struct stat isolated {};
  if (lstat(target.c_str(), &isolated) == 0) {
    verify_storage_identity(t, target);

    struct stat original {};
    if (lstat(storage.c_str(), &original) == 0)
      throw std::runtime_error(
          "Both original and isolated torrent storage exist");
    if (errno != ENOENT)
      throw std::runtime_error("Cannot inspect original torrent storage");

    protect_torrent_source(t, target);
    int parent = open_deletion_root(target.parent_path());
    bool synced = fsync(parent) == 0;
    close(parent);
    if (!synced)
      throw std::runtime_error("Cannot sync isolated torrent storage");

    return target;
  }
  if (errno != ENOENT)
    throw std::runtime_error("Cannot inspect isolated torrent storage");

  verify_storage_identity(t, storage);
  protect_torrent_source(t, storage);

  auto source_name = storage.filename().string();
  auto target_name = target.filename().string();
  int parent = open_deletion_root(storage.parent_path());

  try {
    struct stat st {};
    if (fstatat(parent, source_name.c_str(), &st,
                AT_SYMLINK_NOFOLLOW) ||
        !S_ISDIR(st.st_mode) ||
        static_cast<uint64_t>(st.st_dev) != t.storage_device ||
        static_cast<uint64_t>(st.st_ino) != t.storage_inode)
      throw std::runtime_error("Torrent storage identity changed");

    if (syscall(SYS_renameat2, parent, source_name.c_str(),
                parent, target_name.c_str(), RENAME_NOREPLACE))
      throw std::runtime_error("Cannot isolate torrent storage");

    if (fstatat(parent, target_name.c_str(), &st,
                AT_SYMLINK_NOFOLLOW) ||
        !S_ISDIR(st.st_mode) ||
        static_cast<uint64_t>(st.st_dev) != t.storage_device ||
        static_cast<uint64_t>(st.st_ino) != t.storage_inode)
      throw std::runtime_error("Isolated torrent storage identity changed");

    if (fsync(parent))
      throw std::runtime_error("Cannot sync isolated torrent storage");
  } catch (...) {
    close(parent);
    throw;
  }
  close(parent);
  return target;
}

static void remove_isolated_storage(Transfer const &t,
                                    fs::path const &storage) {
  auto isolated = cleanup_path(t, storage);
  auto name = isolated.filename().string();
  int parent = open_deletion_root(isolated.parent_path());
  int root = -1;

  try {
    root = open_cleanup_directory(parent, name.c_str());

    struct stat st {};
    if (fstat(root, &st) || st.st_uid != getuid() ||
        static_cast<uint64_t>(st.st_dev) != t.storage_device ||
        static_cast<uint64_t>(st.st_ino) != t.storage_inode)
      throw std::runtime_error("Isolated torrent storage identity changed");

    protect_torrent_source(t, isolated);
    remove_directory_contents(root);

    if (fsync(root))
      throw std::runtime_error("Cannot sync cleaned torrent storage");

    struct stat current {};
    if (fstatat(parent, name.c_str(), &current, AT_SYMLINK_NOFOLLOW) ||
        current.st_dev != st.st_dev ||
        current.st_ino != st.st_ino)
      throw std::runtime_error("Isolated torrent storage was replaced");

    if (unlinkat(parent, name.c_str(), AT_REMOVEDIR))
      throw std::runtime_error("Cannot remove isolated torrent storage");

    if (fsync(parent))
      throw std::runtime_error("Cannot sync torrent storage removal");
  } catch (...) {
    if (root >= 0)
      close(root);
    close(parent);
    throw;
  }

  close(root);
  close(parent);
}

static void trash_storage(Transfer const &t,
                          fs::path const &storage,
                          fs::path const &original) {
  auto root = fs::path(g_get_user_data_dir()) / "Trash";
  auto files_path = root / "files";
  auto info_path = root / "info";

  if (g_mkdir_with_parents(root.c_str(), 0700))
    throw std::runtime_error("Cannot create Trash directory");

  for (auto const &path : {root, files_path, info_path}) {
    if (mkdir(path.c_str(), 0700) && errno != EEXIST)
      throw std::runtime_error("Cannot create Trash directory");

    struct stat st {};
    if (lstat(path.c_str(), &st) || !S_ISDIR(st.st_mode) ||
        st.st_uid != getuid() || (st.st_mode & 077))
      throw std::runtime_error("Unsafe Trash directory");
  }

  if (!original.is_absolute())
    throw std::runtime_error("Invalid original Trash path");

  auto name = "rediwm-" + t.id;
  auto info_name = name + ".trashinfo";
  auto source_name = storage.filename().string();
  int parent = open_deletion_root(storage.parent_path());
  int files = open_deletion_root(files_path);
  int info = open_deletion_root(info_path);
  int trash = open_deletion_root(root);

  try {
    struct stat files_stat {}, info_stat {}, trash_stat {};
    if (fstat(files, &files_stat) || fstat(info, &info_stat) ||
        fstat(trash, &trash_stat))
      throw std::runtime_error("Cannot verify Trash directory identities");

    if (!S_ISDIR(files_stat.st_mode) ||
        !S_ISDIR(info_stat.st_mode) ||
        !S_ISDIR(trash_stat.st_mode) ||
        files_stat.st_uid != getuid() ||
        info_stat.st_uid != getuid() ||
        trash_stat.st_uid != getuid() ||
        (files_stat.st_mode & 077) ||
        (info_stat.st_mode & 077) ||
        (trash_stat.st_mode & 077) ||
        files_stat.st_dev != info_stat.st_dev ||
        files_stat.st_dev != trash_stat.st_dev)
      throw std::runtime_error("Unsafe Trash directory identities");

    struct stat source {};
    bool source_exists =
        fstatat(parent, source_name.c_str(), &source,
                AT_SYMLINK_NOFOLLOW) == 0;
    int source_error = errno;
    if (!source_exists && source_error != ENOENT)
      throw std::runtime_error("Cannot inspect isolated Trash source");

    struct stat target {};
    bool target_exists =
        fstatat(files, name.c_str(), &target, AT_SYMLINK_NOFOLLOW) == 0;
    int target_error = errno;
    if (!target_exists && target_error != ENOENT)
      throw std::runtime_error("Cannot inspect Trash destination");

    if (source_exists && target_exists)
      throw std::runtime_error(
          "Both isolated source and Trash destination exist");

    struct stat identity = source_exists ? source : target;
    if ((!source_exists && !target_exists) ||
        !S_ISDIR(identity.st_mode) || identity.st_uid != getuid() ||
        static_cast<uint64_t>(identity.st_dev) != t.storage_device ||
        static_cast<uint64_t>(identity.st_ino) != t.storage_inode)
      throw std::runtime_error("Trash directory identity changed");

    if (source_exists) {
      verify_storage_identity(t, storage);
      protect_torrent_source(t, storage);
    }

    if (fstat(files, &files_stat) ||
        files_stat.st_dev != identity.st_dev)
      throw std::runtime_error(
          "Trash is on another filesystem; refusing unsafe move");

    auto encoded = g_uri_escape_string(original.c_str(), "/", TRUE);
    if (!encoded)
      throw std::runtime_error("Cannot encode original Trash path");
    std::unique_ptr<char, decltype(&g_free)> escaped(encoded, g_free);

    auto path_line = "Path=" + std::string(escaped.get()) + "\n";
    int existing = openat(info, info_name.c_str(),
                          O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (existing >= 0) {
      struct stat st {};
      if (fstat(existing, &st) || !S_ISREG(st.st_mode) ||
          st.st_uid != getuid() || st.st_size > 4096) {
        close(existing);
        throw std::runtime_error("Unsafe existing Trash metadata");
      }
      std::string contents(static_cast<size_t>(st.st_size), '\0');
      size_t offset = 0;
      while (offset < contents.size()) {
        auto n = read(existing, contents.data() + offset,
                      contents.size() - offset);
        if (n <= 0) {
          close(existing);
          throw std::runtime_error("Cannot read Trash metadata");
        }
        offset += static_cast<size_t>(n);
      }
      close(existing);
      if (contents.find(path_line) == std::string::npos)
        throw std::runtime_error("Trash metadata belongs to another path");
    } else {
      if (errno != ENOENT)
        throw std::runtime_error("Cannot inspect Trash metadata");

      GDateTime *now = g_date_time_new_now_local();
      char *date = g_date_time_format(now, "%Y-%m-%dT%H:%M:%S");
      g_date_time_unref(now);
      if (!date)
        throw std::runtime_error("Cannot create Trash deletion date");
      std::unique_ptr<char, decltype(&g_free)> deletion_date(date, g_free);

      std::string metadata = "[Trash Info]\n" + path_line +
                             "DeletionDate=" + deletion_date.get() + "\n";
      auto temporary =
          "." + info_name + ".tmp-" + std::to_string(getpid());
      int fd = openat(info, temporary.c_str(),
                      O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC |
                          O_NOFOLLOW, 0600);
      if (fd < 0)
        throw std::runtime_error("Cannot create Trash metadata");

      size_t offset = 0;
      while (offset < metadata.size()) {
        auto n = write(fd, metadata.data() + offset,
                       metadata.size() - offset);
        if (n <= 0) {
          close(fd);
          unlinkat(info, temporary.c_str(), 0);
          throw std::runtime_error("Cannot write Trash metadata");
        }
        offset += static_cast<size_t>(n);
      }
      bool synced = fsync(fd) == 0;
      close(fd);
      if (!synced ||
          syscall(SYS_renameat2, info, temporary.c_str(),
                  info, info_name.c_str(), RENAME_NOREPLACE)) {
        unlinkat(info, temporary.c_str(), 0);
        throw std::runtime_error("Cannot publish Trash metadata");
      }
      if (fsync(info))
        throw std::runtime_error("Cannot sync Trash metadata");
    }

    if (source_exists) {
      struct stat current {};
      if (fstatat(parent, source_name.c_str(), &current,
                  AT_SYMLINK_NOFOLLOW) ||
          current.st_dev != identity.st_dev ||
          current.st_ino != identity.st_ino)
        throw std::runtime_error("Isolated Trash source was replaced");

      if (syscall(SYS_renameat2, parent, source_name.c_str(),
                  files, name.c_str(), RENAME_NOREPLACE))
        throw std::runtime_error("Cannot move torrent into Trash");
      if (fsync(parent) || fsync(files))
        throw std::runtime_error("Cannot sync Trash move");

      if (getenv("REDIWM_TORRENT_TEST_DELETE") &&
          getenv("REDIWM_TORRENT_TEST_CRASH_AFTER_TRASH_MOVE")) {
        auto marker = state_dir + "/" + t.id +
                      ".trash-crash-injected";
        int fd = open(marker.c_str(),
                      O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC |
                          O_NOFOLLOW, 0600);
        if (fd >= 0) {
          fsync(fd);
          close(fd);
          _exit(86);
        }
        if (errno != EEXIST)
          throw std::runtime_error("Cannot create Trash crash marker");
      }
    }
  } catch (...) {
    close(trash);
    close(info);
    close(files);
    close(parent);
    throw;
  }

  close(trash);
  close(info);
  close(files);
  close(parent);
}

static bool manifest_boolean(GKeyFile *key, char const *name) {
  GError *error = nullptr;
  bool value = g_key_file_get_boolean(key, "deletion", name, &error);
  if (error) {
    g_error_free(error);
    throw std::runtime_error("Invalid torrent deletion manifest boolean");
  }
  return value;
}

static uint64_t manifest_uint64(GKeyFile *key, char const *name) {
  GError *error = nullptr;
  auto value = g_key_file_get_uint64(key, "deletion", name, &error);
  if (error) {
    g_error_free(error);
    throw std::runtime_error("Invalid torrent deletion manifest integer");
  }
  return value;
}

static fs::path validate_deletion_manifest(Transfer const &t,
                                          GKeyFile *key) {
  auto get = [&](char const *name) {
    char *value = g_key_file_get_string(key, "deletion", name, nullptr);
    std::string result = value ? value : "";
    g_free(value);
    return result;
  };

  if (g_key_file_get_integer(key, "deletion", "version", nullptr) != 2 ||
      get("torrent_id") != t.id ||
      t.deletion_mode == DeletionMode::none ||
      g_key_file_get_integer(key, "deletion", "mode", nullptr) !=
          static_cast<int>(t.deletion_mode) ||
      manifest_boolean(key, "pending") != t.pending ||
      manifest_boolean(key, "published") != t.published ||
      t.storage_inode == 0 ||
      manifest_uint64(key, "storage_device") != t.storage_device ||
      manifest_uint64(key, "storage_inode") != t.storage_inode)
    throw std::runtime_error("Invalid torrent deletion manifest");

  (void)manifest_boolean(key, "cleanup_authorized");
  if (manifest_boolean(key, "storage_isolated") &&
      (!manifest_boolean(key, "cleanup_authorized") ||
       t.pending ||
       (t.deletion_mode != DeletionMode::permanent &&
        t.deletion_mode != DeletionMode::trash)))
    throw std::runtime_error("Invalid torrent isolation state");
  if (manifest_boolean(key, "cleanup_completed") &&
      !manifest_boolean(key, "cleanup_authorized"))
    throw std::runtime_error("Invalid torrent cleanup completion");

  auto storage = deletion_root(t, get("storage_root"));
  auto trash_root = fs::path(g_get_user_data_dir()) / "Trash";
  auto trash_name = "rediwm-" + t.id;
  if (get("trash_files") != (trash_root / "files").string() ||
      get("trash_info") != (trash_root / "info").string() ||
      get("trash_name") != trash_name ||
      get("trash_original") != storage.string())
    throw std::runtime_error("Invalid torrent Trash destination");

  return storage;
}

void authorize_deletion_cleanup(Transfer &t) {
  if (t.deletion_probe ||
      t.deletion_phase != DeletionPhase::ready ||
      t.handle.is_valid())
    throw std::runtime_error("Torrent cleanup is not ready");

  auto path = state_dir + "/" + t.id + ".delete";
  std::unique_ptr<GKeyFile, decltype(&g_key_file_unref)> key(
      g_key_file_new(), g_key_file_unref);

  if (!g_key_file_load_from_file(key.get(), path.c_str(),
                                 G_KEY_FILE_NONE, nullptr))
    throw std::runtime_error("Cannot load torrent deletion manifest");

  auto storage = validate_deletion_manifest(t, key.get());
  if (manifest_boolean(key.get(), "cleanup_authorized"))
    return;

  verify_storage_identity(t, storage);
  if (!t.pending)
    protect_torrent_source(t, storage);

  g_key_file_set_boolean(key.get(), "deletion",
                         "cleanup_authorized", true);

  gsize size = 0;
  char *data = g_key_file_to_data(key.get(), &size, nullptr);
  std::unique_ptr<char, decltype(&g_free)> bytes(data, g_free);
  atomic_write(path, std::string(bytes.get(), size));
}

void persist_deletion_manifest(Transfer &t) {
  if (!t.handle.is_valid())
    throw std::runtime_error("Cannot manifest a detached torrent");

  auto info = t.handle.torrent_file();
  if (!t.pending && !info)
    throw std::runtime_error("Torrent metadata unavailable for deletion");
  if (!t.pending)
    validate(*info);

  auto storage = deletion_root(t).string();

  verify_storage_identity(t, storage);
  if (!t.pending)
    protect_torrent_source(t, storage);

  struct stat root_stat {};
  int root_fd = open_deletion_root(storage);
  bool stat_ok = fstat(root_fd, &root_stat) == 0;
  close(root_fd);
  if (!stat_ok || !S_ISDIR(root_stat.st_mode) ||
      root_stat.st_uid != getuid() ||
      static_cast<uint64_t>(root_stat.st_dev) != t.storage_device ||
      static_cast<uint64_t>(root_stat.st_ino) != t.storage_inode)
    throw std::runtime_error("Unsafe torrent storage root");

  std::vector<int64_t> progress;
  std::vector<lt::download_priority_t> priorities;
  if (!t.pending) {
    t.handle.file_progress(progress, lt::torrent_handle::piece_granularity);
    priorities = t.handle.get_file_priorities();
  }

  GKeyFile *key = g_key_file_new();
  g_key_file_set_integer(key, "deletion", "version", 2);
  g_key_file_set_boolean(key, "deletion", "cleanup_authorized", false);
  g_key_file_set_boolean(key, "deletion", "cleanup_completed", false);
  g_key_file_set_boolean(key, "deletion", "storage_isolated", false);
  g_key_file_set_string(key, "deletion", "torrent_id", t.id.c_str());
  g_key_file_set_integer(key, "deletion", "mode",
                         static_cast<int>(t.deletion_mode));
  g_key_file_set_boolean(key, "deletion", "pending", t.pending);
  g_key_file_set_boolean(key, "deletion", "published", t.published);
  g_key_file_set_string(key, "deletion", "storage_root", storage.c_str());
  auto trash_root = fs::path(g_get_user_data_dir()) / "Trash";
  auto trash_name = "rediwm-" + t.id;
  auto trash_files = trash_root / "files";
  auto trash_info = trash_root / "info";
  auto trash_original = fs::path(storage);
  g_key_file_set_string(key, "deletion", "trash_files",
                        trash_files.c_str());
  g_key_file_set_string(key, "deletion", "trash_info",
                        trash_info.c_str());
  g_key_file_set_string(key, "deletion", "trash_name",
                        trash_name.c_str());
  g_key_file_set_string(key, "deletion", "trash_original",
                        trash_original.c_str());
  g_key_file_set_uint64(key, "deletion", "storage_device",
                        static_cast<guint64>(root_stat.st_dev));
  g_key_file_set_uint64(key, "deletion", "storage_inode",
                        static_cast<guint64>(root_stat.st_ino));

  int count = 0;
  if (!t.pending) {
    auto const &files = info->files();
    for (auto index : files.file_range()) {
    if (files.pad_file_at(index))
      continue;
    auto i = size_t(int(index));
    auto group = "file-" + std::to_string(count++);
    g_key_file_set_string(key, group.c_str(), "path",
                          files.file_path(index).c_str());
    g_key_file_set_uint64(key, group.c_str(), "size",
                          static_cast<guint64>(files.file_size(index)));
    auto done = i < progress.size() ? progress[i] : 0;
    done = std::clamp<int64_t>(done, 0, files.file_size(index));
    g_key_file_set_uint64(key, group.c_str(), "done",
                          static_cast<guint64>(done));
    g_key_file_set_boolean(
        key, group.c_str(), "wanted",
        i < priorities.size() &&
            priorities[i] != lt::dont_download);
    }
  }
  g_key_file_set_integer(key, "deletion", "file_count", count);

  gsize size = 0;
  char *data = g_key_file_to_data(key, &size, nullptr);
  try {
    atomic_write(state_dir + "/" + t.id + ".delete",
                 std::string(data, size));
  } catch (...) {
    g_free(data);
    g_key_file_unref(key);
    throw;
  }
  g_free(data);
  g_key_file_unref(key);
}

void validate(lt::torrent_info const &info) {
  if (info.num_files() > int(max_files))
    throw std::runtime_error("This torrent exceeds the 512 file limit");
  auto const &files = info.files();
  for (auto i : files.file_range()) {
    fs::path path(files.file_path(i));
    if (path.is_absolute() || path.empty() ||
        (files.file_flags(i) & lt::file_storage::flag_symlink))
      throw std::runtime_error("Unsafe torrent file path");
    for (auto const &part : path)
      if (part == ".." || part == "." || part.empty())
        throw std::runtime_error("Unsafe torrent file path");
  }
}
/// A local torrent file's metadata, checked like a transfer's.
static std::shared_ptr<lt::torrent_info> load(std::string const &source) {
  if (source.empty() || source[0] != '/' || !fs::is_regular_file(source) ||
      fs::file_size(source) > 8 * 1024 * 1024)
    throw std::runtime_error("Choose a local torrent file (maximum 8 MiB)");
  lt::error_code ec;
  auto info = std::make_shared<lt::torrent_info>(source, ec);
  if (ec)
    throw std::runtime_error(ec.message());
  validate(*info);
  return info;
}
static void remove_transfer_state(std::string const &id,
                                  char const *suffix) {
  auto path = state_dir + "/" + id + suffix;
  if (unlink(path.c_str()) && errno != ENOENT)
    throw std::runtime_error("Cannot remove torrent state file");

  int fd = open(state_dir.c_str(),
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0)
    throw std::runtime_error("Cannot open transfer state directory");

  bool ok = fsync(fd) == 0;
  close(fd);
  if (!ok)
    throw std::runtime_error("Cannot sync transfer state directory");
}

static void clear_deletion_manifest(std::string const &id) {
  remove_transfer_state(id, ".delete");
}

void finish_deletion_registration(Transfer const &t) {
  remove_transfer_state(t.id, ".resume");
  remove_transfer_state(t.id, ".ini");
  clear_deletion_manifest(t.id);
  saves.erase(t.id);
}

void execute_deletion_cleanup(Transfer const &t) {
  if (t.deletion_probe ||
      t.deletion_phase != DeletionPhase::ready ||
      t.handle.is_valid())
    throw std::runtime_error("Torrent cleanup is not ready");

  auto path = state_dir + "/" + t.id + ".delete";
  std::unique_ptr<GKeyFile, decltype(&g_key_file_unref)> key(
      g_key_file_new(), g_key_file_unref);

  if (!g_key_file_load_from_file(key.get(), path.c_str(),
                                 G_KEY_FILE_NONE, nullptr))
    throw std::runtime_error("Cannot load torrent deletion manifest");

  auto storage = validate_deletion_manifest(t, key.get());
  if (!manifest_boolean(key.get(), "cleanup_authorized"))
    throw std::runtime_error("Torrent cleanup is not authorized");

  if (!t.pending && !manifest_boolean(key.get(), "cleanup_completed")) {
    switch (t.deletion_mode) {
    case DeletionMode::trash: {
      auto isolated = cleanup_path(t, storage);
      if (!manifest_boolean(key.get(), "storage_isolated")) {
        isolate_deletion_root(t, storage);
        g_key_file_set_boolean(key.get(), "deletion",
                               "storage_isolated", true);
        gsize isolated_size = 0;
        char *isolated_data =
            g_key_file_to_data(key.get(), &isolated_size, nullptr);
        std::unique_ptr<char, decltype(&g_free)> isolated_bytes(
            isolated_data, g_free);
        atomic_write(path, std::string(isolated_bytes.get(), isolated_size));
      }
      trash_storage(t, isolated, storage);
      break;
    }
    case DeletionMode::permanent:
      if (!manifest_boolean(key.get(), "storage_isolated")) {
        isolate_deletion_root(t, storage);
        g_key_file_set_boolean(key.get(), "deletion",
                               "storage_isolated", true);
        gsize isolated_size = 0;
        char *isolated_data =
            g_key_file_to_data(key.get(), &isolated_size, nullptr);
        std::unique_ptr<char, decltype(&g_free)> isolated_bytes(
            isolated_data, g_free);
        atomic_write(path, std::string(isolated_bytes.get(), isolated_size));
      }
      remove_isolated_storage(t, storage);
      break;
    default:
      throw std::runtime_error("Invalid torrent deletion mode");
    }
  }

  g_key_file_set_boolean(key.get(), "deletion", "cleanup_completed", true);
  gsize size = 0;
  char *data = g_key_file_to_data(key.get(), &size, nullptr);
  std::unique_ptr<char, decltype(&g_free)> bytes(data, g_free);
  atomic_write(path, std::string(bytes.get(), size));

}

static std::string add(std::string const &source,
                       std::string const &destination) {
  if (transfers.size() >= max_torrents)
    throw std::runtime_error("Transfer limit reached (64)");
  if (destination.empty() || destination[0] != '/' ||
      !fs::is_directory(destination))
    throw std::runtime_error("Choose an existing absolute destination folder");
  lt::add_torrent_params p;
  lt::error_code ec;
  if (source.rfind("magnet:?", 0) == 0) {
    p = lt::parse_magnet_uri(source, ec);
    if (ec)
      throw std::runtime_error(ec.message());
  } else {
    p.ti = load(source);
    p.info_hashes = p.ti->info_hashes();
  }
  auto id = hash_id(p.info_hashes);
  if (transfers.count(id))
    throw std::runtime_error("This torrent is already in Transfers");
  clear_deletion_manifest(id);
  auto staging = fs::path(destination) / ".rediwm-partials" / id;
  // A private, exclusive staging directory avoids treating incomplete payloads
  // as ordinary files and prevents an existing file from being overwritten.
  auto parent = staging.parent_path();
  if (fs::exists(parent)) {
    struct stat st{};
    if (lstat(parent.c_str(), &st) || !S_ISDIR(st.st_mode) ||
        st.st_uid != getuid() || (st.st_mode & 077))
      throw std::runtime_error("Unsafe partial-download directory");
  } else if (mkdir(parent.c_str(), 0700))
    throw std::runtime_error("Cannot create partial-download directory");
  // A download removed earlier keeps its partial data there: adding it
  // again picks up where it was (libtorrent checks what is there). Only a
  // private directory of ours is taken over.
  if (mkdir(staging.c_str(), 0700)) {
    struct stat st{};
    if (errno != EEXIST || lstat(staging.c_str(), &st) || !S_ISDIR(st.st_mode) ||
        st.st_uid != getuid() || (st.st_mode & 077))
      throw std::runtime_error("Cannot create partial-download directory");
  }
  struct stat storage_stat {};
  int storage_fd = open_deletion_root(normalized_directory(staging));
  bool storage_ok = fstat(storage_fd, &storage_stat) == 0;
  close(storage_fd);
  if (!storage_ok || !S_ISDIR(storage_stat.st_mode) ||
      storage_stat.st_uid != getuid() || (storage_stat.st_mode & 077))
    throw std::runtime_error("Cannot identify torrent storage directory");

  p.save_path = staging.string();
  p.flags &= ~lt::torrent_flags::auto_managed;
  p.flags |=
      lt::torrent_flags::upload_mode | lt::torrent_flags::duplicate_is_error;
  if (p.ti)
    p.file_priorities.assign(p.ti->num_files(), lt::dont_download);
  if (!p.ti)
    p.flags &= ~lt::torrent_flags::paused;
  auto handle = session->add_torrent(p, ec);
  if (ec) {
    std::error_code kept; // only when empty: partial data stays
    fs::remove(staging, kept);
    throw std::runtime_error(ec.message());
  }
  Transfer t{handle, id, source, destination};
  t.storage_device = static_cast<uint64_t>(storage_stat.st_dev);
  t.storage_inode = static_cast<uint64_t>(storage_stat.st_ino);
  transfers.emplace(id, std::move(t));
  if (snapshot().size() > max_packet - 4096) {
    session->remove_torrent(handle);
    transfers.erase(id);
    throw std::runtime_error("Transfer metadata exceeds the session limit; "
                             "remove an unused transfer first");
  }
  persist(transfers.at(id));
  request_save(transfers.at(id));
  return id;
}
static std::string string_member(JsonObject *o, char const *name) {
  auto node = json_object_get_member(o, name);
  if (!node || json_node_get_value_type(node) != G_TYPE_STRING)
    throw std::runtime_error("Missing string field");
  return json_node_get_string(node);
}
/// The priorities `files` asks for: those listed download, the rest not.
static std::vector<lt::download_priority_t>
chosen(JsonObject *o, lt::torrent_info const &info) {
  auto node = json_object_get_member(o, "files");
  if (!node || !JSON_NODE_HOLDS_ARRAY(node))
    throw std::runtime_error("Choose at least one file");
  auto arr = json_node_get_array(node);
  std::vector<lt::download_priority_t> priorities(info.num_files(),
                                                  lt::dont_download);
  for (guint i = 0; i < json_array_get_length(arr); ++i) {
    auto index = json_array_get_int_element(arr, i);
    if (index < 0 || index >= info.num_files())
      throw std::runtime_error("Invalid file index");
    priorities[size_t(index)] = lt::default_priority;
  }
  return priorities;
}
static bool any_wanted(std::vector<lt::download_priority_t> const &p) {
  for (auto v : p)
    if (v != lt::dont_download)
      return true;
  return false;
}
/// Applies `priorities` to a transfer. File priorities become effective
/// asynchronously, after disk work: until the matching alert it stays
/// upload-only and paused, so unwanted files never briefly inherit the
/// default priority. `run` resumes it then.
static void configure(Transfer &t,
                      std::vector<lt::download_priority_t> const &priorities,
                      bool run) {
  t.configuring = true;
  t.start_after_priority = run;
  t.requested_priorities = priorities;
  t.handle.set_flags(lt::torrent_flags::upload_mode);
  t.handle.pause();
  if (t.handle.get_file_priorities() == priorities)
    finish_configuration(t);
  else
    t.handle.prioritize_files(priorities);
}
/// Starts a pending transfer with the files in `o` and its seeding limits.
static void start(Transfer &t, JsonObject *o) {
  auto info = t.info();
  if (!t.pending || !info || t.configuring)
    throw std::runtime_error("Waiting for torrent metadata");
  validate(*info);
  auto priorities = chosen(o, *info);
  if (!any_wanted(priorities))
    throw std::runtime_error("Choose at least one file");
  auto ratio = int(json_object_get_int_member_with_default(o, "ratio", 1));
  auto limit =
      int(json_object_get_int_member_with_default(o, "limit", 1048576));
  if (ratio < 0 || ratio > 2 || limit < 16384 || limit > 10485760)
    throw std::runtime_error("Invalid seeding limits");
  t.ratio = ratio;
  t.limit = limit;
  configure(t, priorities, true);
}
/// Changes which files of a started (or starting) transfer download. Files no longer
/// wanted keep what they have; newly wanted ones make a finished, stopped
/// transfer download again. A transfer paused by the user stays paused.
static void select(Transfer &t, JsonObject *o) {
  // Still starting: the new choice replaces the one being applied.
  if (t.pending && !t.configuring)
    return start(t, o);
  auto info = t.info();
  if (!info)
    throw std::runtime_error("Waiting for torrent metadata");
  auto priorities = chosen(o, *info);
  if (!any_wanted(priorities))
    throw std::runtime_error(
        "Keep at least one file, or remove the download");
  auto s = t.status();
  auto old = t.configuring ? t.requested_priorities
                           : t.handle.get_file_priorities();
  bool more = false;
  for (size_t i = 0; i < priorities.size(); ++i)
    more = more || (priorities[i] != lt::dont_download &&
                    (i >= old.size() || old[i] == lt::dont_download));
  bool paused = bool(s.flags & lt::torrent_flags::paused);
  bool run = t.configuring ? t.start_after_priority
                           : !paused || (more && s.is_finished);
  t.resume_after_publish = false;
  // A seed forgets peers that were seeds too, and never asks them again;
  // the announce after configuring finds them afresh.
  if (more && s.is_finished)
    t.handle.clear_peers();
  configure(t, priorities, run);
}
std::string command(JsonObject *o) {
  auto op = string_member(o, "op");
  if (op == "list")
    return {};
  if (op == "inspect") {
    auto source = string_member(o, "source");
    auto info = load(source);
    auto id = hash_id(info->info_hashes());
    return inspection(*info, id, source);
  }
  if (op == "files") {
    auto it = transfers.find(string_member(o, "id"));
    if (it == transfers.end())
      throw std::runtime_error("Transfer no longer exists");
    return detail(it->second);
  }
  wake_engine();
  if (op == "add") {
    auto id = add(string_member(o, "source"), string_member(o, "destination"));
    // Files chosen with the torrent file start at once.
    if (json_object_has_member(o, "files"))
      start(transfers.at(id), o);
    return {};
  }
  if (op == "pause_all" || op == "stop_seeding") {
    for (auto &[id, t] : transfers)
      if (!t.deleting() &&
          (op == "pause_all" || t.status().is_finished)) {
        t.resume_after_publish = false;
        t.start_after_priority = false;
        t.handle.pause();
        request_save(t);
      }
    return {};
  }
  auto id = string_member(o, "id");
  auto it = transfers.find(id);
  if (it == transfers.end())
    throw std::runtime_error("Transfer no longer exists");
  auto &t = it->second;
  if (t.deleting())
    throw std::runtime_error("Torrent deletion is in progress");

  if (op == "probe_delete" || op == "delete_trash" ||
      op == "delete_permanent") {
    // The disk-barrier probe is test-only. Actual deletion is a supported
    // production operation and retains the same manifest and safety checks.
    if (op == "probe_delete" && !getenv("REDIWM_TORRENT_TEST_DELETE"))
      throw std::runtime_error("Unknown command");
    t.deletion_mode = op == "delete_trash"
                          ? DeletionMode::trash
                          : DeletionMode::permanent;
    t.deletion_phase = DeletionPhase::waiting_storage;
    t.deletion_probe = op == "probe_delete";
    try {
      persist(t);
    } catch (...) {
      t.deletion_mode = DeletionMode::none;
      t.deletion_phase = DeletionPhase::none;
      t.deletion_probe = false;
      throw;
    }
    t.resume_after_publish = false;
    t.start_after_priority = false;
    advance_deletion(t);
    return {};
  }

  if (op == "remove") {
    session->remove_torrent(t.handle); // Never delete payloads.
    fs::remove(state_dir + "/" + id + ".ini");
    fs::remove(state_dir + "/" + id + ".resume");
    saves.erase(id);
    transfers.erase(it);
    return {};
  }
  if (op == "pause") {
    t.resume_after_publish = false;
    t.start_after_priority = false;
    t.handle.pause();
  } else if (op == "resume") {
    if (t.pending)
      throw std::runtime_error("Choose files and start the download first");
    t.error.clear();
    t.handle.clear_error();
    t.handle.resume();
  } else if (op == "start") {
    start(t, o);
    return {};
  } else if (op == "select") {
    select(t, o);
    return {};
  } else
    throw std::runtime_error("Unknown command");
  persist(t);
  request_save(t);
  return {};
}

void publish_storage(Transfer &t) {
  // Publish the entire private staging directory in one no-replace
  // rename. libtorrent's fail_if_exist has a check/rename race.
  auto s = t.status();
  auto name = fs::path(s.name).filename().string();
  if (name.empty() || name == "." || name == "..")
    name = t.id;
  name.resize(std::min<size_t>(name.size(), 160));
  while (!name.empty() && !g_utf8_validate(name.c_str(), name.size(), nullptr))
    name.pop_back();
  if (name.empty())
    name = t.id;
  t.publication = (fs::path(t.destination) / (name + ".download")).string();
  try {
    if (t.storage_inode != 0)
      verify_storage_identity(t, deletion_root(t));
    persist(t); // recovery knows both locations before the rename
    if (syscall(SYS_renameat2, AT_FDCWD, s.save_path.c_str(), AT_FDCWD,
                t.publication.c_str(), RENAME_NOREPLACE))
      throw std::runtime_error("Destination already exists or cannot be "
                               "written; partial files are kept");
    t.handle.move_storage(t.publication,
                          lt::move_flags_t::reset_save_path_unchecked);
    t.storage_move_submitted = true;
  } catch (std::exception const &e) {
    t.moving = false;
    t.storage_move_submitted = false;
    t.error = e.what();
    t.handle.pause();
    request_save(t);
  }
}

void restore() {
  for (auto const &entry : fs::directory_iterator(state_dir)) {
    if (entry.path().extension() != ".ini" || transfers.size() >= max_torrents)
      continue;
    try {
      auto id = entry.path().stem().string();
      if (id.size() != 40 && id.size() != 64)
        continue;
      auto key = g_key_file_new();
      if (!g_key_file_load_from_file(key, entry.path().c_str(), G_KEY_FILE_NONE,
                                     nullptr)) {
        g_key_file_unref(key);
        continue;
      }
      auto get = [&](char const *name) {
        char *p = g_key_file_get_string(key, "transfer", name, nullptr);
        std::string s = p ? p : "";
        g_free(p);
        return s;
      };
      Transfer t;
      t.id = id;
      t.source = get("source");
      t.destination = get("destination");
      t.publication = get("publication");
      t.storage_device =
          g_key_file_get_uint64(key, "transfer", "storage_device", nullptr);
      t.storage_inode =
          g_key_file_get_uint64(key, "transfer", "storage_inode", nullptr);
      t.pending = g_key_file_get_boolean(key, "transfer", "pending", nullptr);
      t.published =
          g_key_file_get_boolean(key, "transfer", "published", nullptr);
      t.ratio = g_key_file_get_integer(key, "transfer", "ratio", nullptr);
      t.limit = g_key_file_get_integer(key, "transfer", "limit", nullptr);
      auto deletion_mode =
          g_key_file_get_integer(key, "transfer", "deletion_mode", nullptr);
      t.deletion_probe =
          g_key_file_get_boolean(key, "transfer", "deletion_probe", nullptr);
      g_key_file_unref(key);
      // Never attach an interrupted deletion to a new engine. A durable
      // ownership manifest proves that the torrent was paused, flushed and
      // detached from the engine before cleanup could begin.
      if (deletion_mode != 0) {
        if (deletion_mode == static_cast<int>(DeletionMode::trash))
          t.deletion_mode = DeletionMode::trash;
        else if (deletion_mode == static_cast<int>(DeletionMode::permanent))
          t.deletion_mode = DeletionMode::permanent;
        t.deletion_phase = DeletionPhase::failed;
        t.cached.flags |= lt::torrent_flags::paused;
        t.error = t.deletion_probe
                      ? "Test-only deletion probe interrupted; payload preserved"
                      : "Torrent deletion interrupted; cleanup status unknown";

        if (!t.deletion_probe) {
          try {
            auto manifest = state_dir + "/" + t.id + ".delete";
            std::unique_ptr<GKeyFile, decltype(&g_key_file_unref)> deletion(
                g_key_file_new(), g_key_file_unref);

            if (g_key_file_load_from_file(deletion.get(), manifest.c_str(),
                                          G_KEY_FILE_NONE, nullptr)) {
              validate_deletion_manifest(t, deletion.get());
              if (manifest_boolean(deletion.get(), "cleanup_completed")) {
                finish_deletion_registration(t);
                transfers.erase(id);
                continue;
              } else {
                // Authorization is deliberately repeated by maintain() after
                // restore. authorize_deletion_cleanup() rechecks storage
                // identity and source protection before persisting it.
                t.deletion_phase = DeletionPhase::ready;
                t.error.clear();
              }
            }
          } catch (std::exception const &e) {
            t.error = std::string("Torrent deletion recovery failed: ") +
                      e.what();
          }
        }

        transfers.insert_or_assign(id, std::move(t));
        continue;
      }
      auto path = state_dir + "/" + id + ".resume";
      if (!fs::exists(path) || fs::file_size(path) > 16 * 1024 * 1024)
        continue;
      std::ifstream file(path, std::ios::binary);
      std::vector<char> data((std::istreambuf_iterator<char>(file)), {});
      lt::error_code ec;
      auto p = lt::read_resume_data(data, ec);
      if (ec)
        continue;
      if (p.ti)
        validate(*p.ti);
      // A crash between atomic publication and the next resume alert must
      // not redownload into the now-missing staging directory.
      if (!t.publication.empty() && !fs::exists(p.save_path) &&
          fs::is_directory(t.publication)) {
        p.save_path = t.publication;
        t.published = true;
      }
      p.flags &= ~lt::torrent_flags::auto_managed;
      if (t.pending) {
        p.flags |= lt::torrent_flags::upload_mode;
        if (p.ti)
          p.flags |= lt::torrent_flags::paused;
      }
      create_engine();
      t.handle = session->add_torrent(p, ec);
      if (!ec)
        transfers.insert_or_assign(id, std::move(t));
    } catch (std::exception const &e) {
      std::cerr << "Restore transfer: " << e.what() << '\n';
    }
  }
}

} // namespace helper
