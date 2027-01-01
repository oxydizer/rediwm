//! Pure launch/session environment policy, shared with poll-based app clients.
const std = @import("std");

pub const EnvView = struct {
    nested_flag: ?[]const u8 = null,
    backends: ?[]const u8 = null,
    import_flag: ?[]const u8 = null,
    config_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
    login_session: ?[]const u8 = null,
    primary: ?[]const u8 = null,
    host_display: ?[]const u8 = null,
};

pub fn viewFromEnviron(environ: std.process.Environ) EnvView {
    return .{
        .nested_flag = environ.getPosix("REDIWM_NESTED"),
        .backends = environ.getPosix("WLR_BACKENDS"),
        .import_flag = environ.getPosix("REDIWM_IMPORT_ACTIVATION_ENV"),
        .config_home = environ.getPosix("XDG_CONFIG_HOME"),
        .home = environ.getPosix("HOME"),
        .login_session = environ.getPosix("REDIWM_LOGIN_SESSION"),
        .primary = environ.getPosix("REDIWM_SESSION_PRIMARY"),
        .host_display = environ.getPosix("WAYLAND_DISPLAY"),
    };
}

pub fn isTruthy(text: ?[]const u8) bool {
    const value = text orelse return false;
    return value.len > 0 and !std.mem.eql(u8, value, "0") and !std.mem.eql(u8, value, "false");
}

pub fn isFalsy(text: ?[]const u8) bool {
    const value = text orelse return false;
    return std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "false");
}

/// Set for a compositor that follows another one in the same session: after a
/// crash, an update or a renderer fallback. Private, like the login fields.
pub const restarted_env = "REDIWM_SESSION_RESTARTED";

/// This process belongs to a login of its own that has just happened. The
/// supervisor sets the session and children never inherit it.
pub fn freshLogin(environ: std.process.Environ) bool {
    return isTruthy(environ.getPosix("REDIWM_LOGIN_SESSION")) and environ.getPosix(restarted_env) == null;
}

/// Nested Wayland, headless test backends, or an explicit REDIWM_NESTED flag.
/// A DRM login typically leaves WLR_BACKENDS unset (or "drm") — not nested.
pub fn isNested(view: EnvView) bool {
    if (isTruthy(view.nested_flag)) return true;
    const backends = view.backends orelse return view.host_display != null;
    return std.mem.indexOf(u8, backends, "wayland") != null or
        std.mem.indexOf(u8, backends, "headless") != null;
}

/// Whether this compositor adds the bass filter to the sound server. The filter
/// is a smart-filter sink that WirePlumber puts in every stream's path, and
/// removing it makes WirePlumber pause the players that were feeding it
/// (linking.pause-playback). So only a compositor holding a seat session adds
/// one: a nested or headless one shares its host's sound server. `flag` is
/// REDIWM_BASS_FILTER, which overrides this for tests with a private server.
pub fn wantsBassFilter(flag: ?[]const u8, seat_session: bool) bool {
    if (isTruthy(flag)) return true;
    if (isFalsy(flag)) return false;
    return seat_session;
}

// A harness can opt out of unrelated services only in an explicit private
// renderer/seat fixture. No normal seat login changes its reconnect policy.
pub fn simulatedKmsFixture(environ: std.process.Environ) bool {
    return std.mem.eql(u8, environ.getPosix("LIBSEAT_BACKEND") orelse "", "fixture") and
        environ.getPosix("REDIWM_TEST_KMS_CASE") != null and environ.getPosix("REDIWM_TEST_SEAT_FD") != null;
}

pub fn fixtureDisablesService(environ: std.process.Environ, flag: []const u8, live_session: bool) bool {
    if (live_session or !std.mem.eql(u8, environ.getPosix(flag) orelse "", "1")) return false;
    const backends = environ.getPosix("WLR_BACKENDS") orelse "";
    if (std.mem.indexOf(u8, backends, "headless") != null or std.mem.indexOf(u8, backends, "wayland") != null) return true;
    if (isTruthy(environ.getPosix("REDIWM_NESTED"))) return true;
    // The native KMS interposer supplies a simulated libseat connection
    // and its private descriptor, not an actual hardware or login seat.
    return simulatedKmsFixture(environ);
}

pub fn fixtureDisablesAudio(environ: std.process.Environ, live_session: bool) bool {
    // A dedicated native private audio fixture must keep its real backend,
    // including recovery from a missing or restarted server.
    if (isTruthy(environ.getPosix("REDIWM_NATIVE_AUDIO_TEST_PRIVATE"))) return false;
    return fixtureDisablesService(environ, "REDIWM_TEST_NO_AUDIO", live_session);
}

test "native audio service fixture skip requires explicit private backend and never changes live login" {
    const headless: std.process.Environ = .{ .block = .{ .slice = &.{ "REDIWM_TEST_NO_AUDIO=1", "WLR_BACKENDS=headless" } } };
    const fake_seat: std.process.Environ = .{ .block = .{ .slice = &.{ "REDIWM_TEST_NO_AUDIO=1", "LIBSEAT_BACKEND=fixture", "REDIWM_TEST_KMS_CASE=input", "REDIWM_TEST_SEAT_FD=8" } } };
    const real: std.process.Environ = .{ .block = .{ .slice = &.{ "REDIWM_TEST_NO_AUDIO=1", "WLR_BACKENDS=drm" } } };
    const audio: std.process.Environ = .{ .block = .{ .slice = &.{ "REDIWM_TEST_NO_AUDIO=1", "REDIWM_NATIVE_AUDIO_TEST_PRIVATE=1", "WLR_BACKENDS=wayland" } } };
    try std.testing.expect(fixtureDisablesAudio(headless, false));
    try std.testing.expect(fixtureDisablesAudio(fake_seat, false));
    try std.testing.expect(!fixtureDisablesAudio(headless, true));
    try std.testing.expect(!fixtureDisablesAudio(fake_seat, true));
    try std.testing.expect(!fixtureDisablesAudio(real, false));
    try std.testing.expect(!fixtureDisablesAudio(audio, false));
    try std.testing.expect(!fixtureDisablesAudio(.empty, false));
    try std.testing.expect(!fixtureDisablesService(fake_seat, "REDIWM_TEST_NO_LOGIN_MANAGER", false));
    try std.testing.expect(simulatedKmsFixture(fake_seat));
    try std.testing.expect(!simulatedKmsFixture(real));
}
