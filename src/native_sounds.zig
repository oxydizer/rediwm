//! Clint's event sounds: what the shared service (`audio/event_sounds.zig`)
//! needs from the desktop, and the answers to its IPC callers.
const catalog = @import("audio/sound_catalog.zig");
const Service = @import("audio/event_sounds.zig");
const Ipc = @import("ipc/native_server.zig");
const protocol = @import("ipc/protocol.zig");
const native = @import("c_native");
const Host = @import("native_desktop.zig").Host;
const from = Host.from;

pub fn start(self: *Host) !void {
    try self.sounds.start(self.io, self.env, self.loop, .{
        .context = self,
        .prefs = prefs,
        .automatic = automatic,
        .blocked = blocked,
    });
    // Without a supervisor nothing announces the session (`acknowledged`).
    if (!self.supervised_session) self.sounds.sessionReady(false);
}

fn prefs(context: *anyopaque) catalog.Prefs {
    const self = from(context);
    const loaded = if (self.preferences) |*value| value else return .{};
    return .of(&loaded.compositor, @import("i18n").chosen(loaded.region.language, self.env));
}

fn automatic(context: *anyopaque) bool {
    return if (from(context).preferences) |*loaded| loaded.compositor.automatic_sounds else false;
}

fn blocked(context: *anyopaque) bool {
    return from(context).session_locked;
}

// ----- signals -----

pub fn systemBell(context: ?*anyopaque) callconv(.c) void {
    from(context).sounds.ringBell();
}

/// Only for hardware that comes or goes while this session has the console:
/// the list read at its start, also after a console switch, is not reported.
pub fn deviceChanged(context: ?*anyopaque, plugged: bool) callconv(.c) void {
    from(context).sounds.deviceChanged(plugged);
}

pub fn windowChanged(context: ?*anyopaque, cue: u8) callconv(.c) void {
    const self = from(context);
    const quiet = self.notifications.dnd or self.notifications.game_dnd or self.layout_restores != 0;
    self.sounds.windowChanged(@fromBackingInt(cue), quiet);
}

pub fn notificationHeard(context: ?*anyopaque, notice: Service.Notice) void {
    from(context).sounds.notificationShown(notice);
}

pub fn volumeAsked(context: ?*anyopaque) void {
    from(context).sounds.volumeAsked();
}

pub fn audioChanged(self: *Host) void {
    const outputs = self.audio.snapshot.outputs();
    const index = @import("volume_snapshot.zig").defaultDevice(outputs);
    const known = self.audio.snapshot.connected and index != null;
    self.sounds.volumeConfirmed(if (known) outputs[index.?].volume else null, known and outputs[index.?].muted);
}

pub fn quit(self: *Host) void {
    // Best effort: the session ends without waiting for the player.
    self.sounds.loggingOut();
    native.desktop_session_quit(self.server);
}

// ----- requests -----

/// Answered later, from the worker's result.
pub fn request(context: *anyopaque, caller: Ipc.Caller, wanted: Ipc.SoundRequest) !void {
    const self = from(context);
    const reply: Service.Reply = .{ .context = self, .client = caller.client, .request = caller.request, .send = answer };
    switch (wanted) {
        .inspect => try self.sounds.inspect(reply),
        .play => |name| try self.sounds.play(name, reply),
        .preview => |name| try self.sounds.preview(name, reply),
    }
}

fn answer(context: *anyopaque, client: u64, id: ?protocol.RequestId, response: protocol.Response) void {
    if (from(context).ipc) |ipc| ipc.respond(.{ .client = client, .request = id }, response);
}
