//! The torrent helper's tests in one program, which the system's compiler links.
test {
    _ = @import("files/torrent/bridge_tests.zig");
    _ = @import("files/torrent/cleanup.zig");
    _ = @import("files/torrent/commands.zig");
    _ = @import("files/torrent/deletion.zig");
    _ = @import("files/torrent/helper.zig");
    _ = @import("files/torrent/packets.zig");
    _ = @import("files/torrent/state_file.zig");
    _ = @import("files/torrent/storage.zig");
}
