//! The process that owns a shared service client (NetworkManager, Bluetooth,
//! systemd, the config lane): the compositor, or rediwm-settings, whose root
//! file names its own host. Both answer to the same few members: `io`,
//! `environ`, `wl_server.getEventLoop()`, `config`, `config_disk`, `locker`,
//! `settingsChanged()` and `settingsShows(page)`.
const root = @import("root");

pub const in_settings = @hasDecl(root, "SettingsHost");
pub const Server = if (in_settings) root.SettingsHost else @import("Server.zig");
