// Torrent storage identity, deletion manifests and cleanup.
// Part of rediwm-transfers (helper.cpp).
#include "helper.hpp"
#include <algorithm>
#include <dirent.h>
#include <linux/openat2.h>

namespace helper {

fs::path normalized_directory(fs::path path) {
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

fs::path deletion_root(Transfer const &t) {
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

int open_deletion_root(fs::path const &path) {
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

// A folder that is being emptied, and where it is.
struct CleanupLevel {
  int fd;
  struct stat const &st;
  int parent;
  char const *name;
  CleanupLevel const *above;
  // Only for the storage: where the folder that holds it is.
  fs::path parent_path = {};
};

// An open folder can be moved, and stays open: what is in it is then not ours to
// delete any more. So this folder and all above it, up to "/", must be where they
// were. Call this last before each removal. Linux has no call that checks and
// removes at once: a move in the moment between can cost one entry.
static void check_cleanup_level(CleanupLevel const &deepest) {
  for (auto level = &deepest; level; level = level->above) {
    struct stat current {};
    if (fstatat(level->parent, level->name, &current, AT_SYMLINK_NOFOLLOW) ||
        current.st_dev != level->st.st_dev ||
        current.st_ino != level->st.st_ino)
      throw std::runtime_error(level->above
                                   ? "Cleanup directory was replaced"
                                   : "Isolated torrent storage was replaced");
    if (level->above)
      continue;
    struct stat pinned {};
    bool found = false;
    try {
      int parent = open_deletion_root(level->parent_path);
      found = !fstat(parent, &current);
      close(parent);
    } catch (std::exception const &) {
    }
    if (!found || fstat(level->parent, &pinned) ||
        current.st_dev != pinned.st_dev || current.st_ino != pinned.st_ino)
      throw std::runtime_error("Isolated torrent storage was replaced");
  }
}

static void remove_directory_contents(CleanupLevel const &level) {
  int fd = level.fd;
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

        CleanupLevel below{child, opened, fd, name.c_str(), &level};
        remove_directory_contents(below);
        check_cleanup_level(below);

        if (unlinkat(fd, name.c_str(), AT_REMOVEDIR))
          throw std::runtime_error("Cannot remove torrent subdirectory");
      } catch (...) {
        close(child);
        throw;
      }
      close(child);
    } else {
      check_cleanup_level(level);
      if (unlinkat(fd, name.c_str(), 0))
        throw std::runtime_error("Cannot remove torrent directory entry");
    }
  }
}

void verify_storage_identity(Transfer const &t,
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
    CleanupLevel level{root, st, parent, name.c_str(), nullptr,
                       isolated.parent_path()};
    remove_directory_contents(level);

    if (fsync(root))
      throw std::runtime_error("Cannot sync cleaned torrent storage");

    check_cleanup_level(level);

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

bool manifest_boolean(GKeyFile *key, char const *name) {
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

fs::path validate_deletion_manifest(Transfer const &t,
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

void clear_deletion_manifest(std::string const &id) {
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

} // namespace helper
