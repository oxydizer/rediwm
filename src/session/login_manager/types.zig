pub const Action = enum { poweroff, reboot, @"suspend" };
pub const Inhibitor = enum { lid, sleep };
pub const Event = enum { sleep, shutdown, lock, owner_changed };
pub const ActionError = enum { unknown_method, inhibited, authorization_required, denied, other };
pub const Api = struct { with_flags: bool = false, list_inhibitors: bool = false };

pub const SessionField = enum { id, uid, remote, local, desktop, kind, class, state };
pub const Context = struct { display_device: []const u8 = "" };

pub const Request = union(enum) {
    open_session: Context,
    close_session: []const u8,
    session_for_cookie: []const u8,
    session_for_pid: u32,
    session: []const u8,
    session_field: struct { path: []const u8, field: SessionField },
    list_sessions,
    brightness: struct { path: []const u8, subsystem: []const u8, device: []const u8, value: u32 },
    locked_hint: struct { path: []const u8, locked: bool },
    capability: Action,
    action: struct { kind: Action, interactive: bool, with_flags: bool },
    inhibit: Inhibitor,
    list_inhibitors,
    inspect,
    owner,
};

pub const Target = struct {
    destination: []const u8,
    path: []const u8,
    interface: []const u8,
    member: []const u8,
    signature: []const u8 = "",
    flags: u8 = 0,
};
