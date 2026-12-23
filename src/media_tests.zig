//! Media policy, wire protocol and client callback tests.
test {
    _ = @import("player/queue_model.zig");
    _ = @import("player/playback_policy.zig");
    _ = @import("player/settings_model.zig");
    _ = @import("player/mpris_codec.zig");
    _ = @import("player/mpris_service.zig");
    _ = @import("player/mpris_signals.zig");
    _ = @import("player/directory_worker.zig");
    _ = @import("player/settings_storage.zig");
    _ = @import("media/snapshot.zig");
    _ = @import("media/presentation.zig");
    _ = @import("media/selection.zig");
    _ = @import("media/registry.zig");
    _ = @import("media/protocol.zig");
    _ = @import("media/client.zig");
    _ = @import("media/lifecycle.zig");
}
