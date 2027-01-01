const Server = @import("Server.zig");
const routes = @import("config").keybinds.routes;
const Audio = @import("audio/pipewire.zig").AudioManager;
const osd = @import("osd.zig");

pub fn audioState(server: *Server, microphone: bool) ?osd.State {
    const mgr = server.audio orelse return null;
    mgr.lock();
    defer mgr.unlock();
    if (microphone) {
        for (mgr.sources.items) |source| if (source.is_default) return .{ .kind = .microphone, .active = source.muted };
    } else {
        for (mgr.sinks.items) |sink| if (sink.is_default) return .{ .kind = .volume, .level = sink.volume, .active = sink.muted };
    }
    return null;
}

pub fn execute(server: *Server, action: routes.Hardware) void {
    switch (action) {
        .brightness => |step| server.brightness.adjust(server, if (step == .increase) 1 else -1),
        .audio => |audio| {
            const state = audioState(server, audio == .mic_mute) orelse return;
            const mgr = server.audio.?;
            if (audio != .mic_mute) server.sounds.volumeAsked();
            mgr.hardwareAction(routes.namedEnum(Audio.HardwareAction, audio));
            // Display only the last confirmed snapshot; the audio wake callback
            // updates the visible OSD once the server reports its actual state.
            osd.show(server, state);
        },
    }
}
