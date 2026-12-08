//! Input-method composition for the app-kit window host (`window.zig`):
//! text-input-v3, which the compositor relays to Fcitx5 or IBus. The App
//! says where composition goes and receives the preedit and the commits;
//! enabling and disabling stay here. No surrounding text is
//! advertised, so the input method never deletes around the caret.
const std = @import("std");
const wl = @import("wayland").client.wl;
const zwp = @import("wayland").client.zwp;
const a = std.heap.c_allocator;

/// Accept text edits from the current enable epoch, including replies to
/// earlier caret-state commits. Serial arithmetic wraps at u32.
fn acceptsDone(first: u32, latest: u32, received: u32, enabled: bool) bool {
    return enabled and received -% first <= latest -% first;
}

test "text-input-v3 done serial fences stale batches" {
    const testing = std.testing;
    try testing.expect(acceptsDone(7, 7, 7, true));
    try testing.expect(!acceptsDone(8, 9, 7, true));
    try testing.expect(!acceptsDone(7, 7, 7, false));
    try testing.expect(acceptsDone(0, 0, 0, true));
    try testing.expect(acceptsDone(7, 9, 8, true));
    try testing.expect(!acceptsDone(7, 9, 10, true));
    try testing.expect(acceptsDone(std.math.maxInt(u32), 0, std.math.maxInt(u32), true));
    var wrapped: u32 = std.math.maxInt(u32);
    wrapped +%= 1;
    try testing.expectEqual(@as(u32, 0), wrapped);
    try testing.expect(acceptsDone(wrapped, wrapped, 0, true));
    try testing.expect(!acceptsDone(wrapped, wrapped, std.math.maxInt(u32), true));
}

/// Where an App wants composition now: its optional
/// `composition(*App) ?Composition`, asked every loop iteration and again
/// before a commit is delivered. Null turns the input method off.
pub const Composition = struct {
    /// What the text goes to (a tab, a field). A new target starts over:
    /// the preedit is cleared and the input enabled again.
    target: u64,
    generation: u64 = 0,
    /// The caret in content coordinates (logical pixels below the titlebar).
    /// The input method shows its candidates beside it.
    caret: Caret,
    purpose: zwp.TextInputV3.ContentPurpose = .normal,
    hint: zwp.TextInputV3.ContentHint = .{},

    pub const Caret = struct { x: i32, y: i32, w: i32, h: i32 };
};

/// The input method's text shown at the caret until it commits. `cursor`
/// is its caret as byte offsets [begin, end] into `text` (a line when they
/// are equal, a highlight otherwise), or null when it hides it.
pub const Preedit = struct {
    text: []const u8 = "",
    cursor: ?[2]usize = null,

    fn eql(self: Preedit, other: Preedit) bool {
        return std.mem.eql(u8, self.text, other.text) and std.meta.eql(self.cursor, other.cursor);
    }
};

/// Longest preedit or commit taken from the input method, in bytes.
const max_text = 4096;

pub fn TextInput(comptime App: type) type {
    return struct {
        const Self = @This();
        const Sent = struct {
            target: u64,
            generation: u64,
            /// Surface coordinates, as sent.
            caret: [4]i32,
            purpose: zwp.TextInputV3.ContentPurpose,
            hint: zwp.TextInputV3.ContentHint,
        };

        app: *App = undefined,
        manager: ?*zwp.TextInputManagerV3 = null,
        input: ?*zwp.TextInputV3 = null,
        /// The window's surface; enter and leave name it.
        surface: ?*wl.Surface = null,
        entered: bool = false,
        enabled: bool = false,
        /// Serial of the latest text-input state commit sent by this client.
        serial: u32 = 0,
        enable_serial: u32 = 0,
        /// The state the input method has, while enabled.
        sent: ?Sent = null,
        /// The batch being received, applied on `done`.
        preedit: std.ArrayList(u8) = .empty,
        preedit_cursor: [2]i32 = .{ 0, 0 },
        commit: std.ArrayList(u8) = .empty,
        invalid: bool = false,
        /// The App shows a preedit.
        showing: bool = false,

        pub fn bind(self: *Self, registry: *wl.Registry, name: u32) void {
            if (self.manager == null) self.manager = registry.bind(name, zwp.TextInputManagerV3, 1) catch null;
        }

        pub fn setup(self: *Self, app: *App, seat: *wl.Seat, surface: *wl.Surface) void {
            self.app = app;
            self.surface = surface;
            const manager = self.manager orelse return;
            self.input = manager.getTextInput(seat) catch return;
            self.input.?.setListener(*Self, event, self);
        }

        pub fn deinit(self: *Self) void {
            if (self.input) |input| input.destroy();
            if (self.manager) |manager| manager.destroy();
            self.preedit.deinit(a);
            self.commit.deinit(a);
        }

        fn reset(self: *Self) void {
            self.preedit.clearRetainingCapacity();
            self.preedit_cursor = .{ 0, 0 };
            self.commit.clearRetainingCapacity();
            self.invalid = false;
        }

        fn store(self: *Self, list: *std.ArrayList(u8), text: ?[*:0]const u8) void {
            list.clearRetainingCapacity();
            const bytes = std.mem.span(text orelse return);
            if (bytes.len > max_text or !std.unicode.utf8ValidateSlice(bytes)) {
                self.invalid = true;
                return;
            }
            list.appendSlice(a, bytes) catch {
                list.clearRetainingCapacity();
                self.invalid = true;
            };
        }

        fn show(self: *Self, preedit: Preedit) void {
            if (!self.showing and preedit.text.len == 0) return;
            self.showing = preedit.text.len > 0;
            self.app.setPreedit(preedit);
        }

        fn disable(self: *Self, input: *zwp.TextInputV3) void {
            if (self.enabled) {
                input.disable();
                input.commit();
                self.serial +%= 1;
            }
            self.enabled = false;
            self.sent = null;
            self.reset();
            self.show(.{});
        }

        fn event(input: *zwp.TextInputV3, ev: zwp.TextInputV3.Event, self: *Self) void {
            switch (ev) {
                .enter => |enter| if (enter.surface == self.surface) {
                    self.entered = true;
                },
                .leave => |args| if (args.surface == self.surface) {
                    // enable belongs to the surface from enter: disable it
                    // before dropping that surface. Left enabled, the
                    // compositor sees no change when the surface is entered
                    // again, and the input method is never activated again.
                    self.disable(input);
                    self.entered = false;
                },
                .preedit_string => |args| {
                    self.store(&self.preedit, args.text);
                    self.preedit_cursor = .{ args.cursor_begin, args.cursor_end };
                },
                .commit_string => |args| self.store(&self.commit, args.text),
                // Nothing around the caret was advertised.
                .delete_surrounding_text => {},
                // Reject batches from previous enable epochs, not older caret updates.
                .done => |args| self.apply(args.serial),
            }
        }

        fn apply(self: *Self, serial: u32) void {
            defer self.reset();
            if (!acceptsDone(self.enable_serial, self.serial, serial, self.enabled)) return;
            const sent = self.sent orelse return;
            // The App moved on (another tab or field); sync starts over there.
            const now = self.app.composition() orelse return self.show(.{});
            if (now.target != sent.target or now.generation != sent.generation) return self.show(.{});
            if (self.invalid) return self.show(.{});
            if (self.commit.items.len > 0) self.app.commitComposition(self.commit.items);
            self.show(.{ .text = self.preedit.items, .cursor = self.cursor() });
        }

        /// The preedit caret, if shown and on character boundaries.
        fn cursor(self: *const Self) ?[2]usize {
            const begin = self.preedit_cursor[0];
            const end = self.preedit_cursor[1];
            const text = self.preedit.items;
            if (begin < 0 or end < begin or end > text.len) return null;
            const ends: [2]usize = .{ @intCast(begin), @intCast(end) };
            for (ends) |at| if (at < text.len and text[at] & 0xc0 == 0x80) return null;
            return ends;
        }

        /// Sends what changed in the App's composition: enabled for a new
        /// target, the caret when it moves. Runs before every frame.
        pub fn sync(self: *Self, titlebar: i32) void {
            const input = self.input orelse return;
            const wanted = if (self.entered) self.app.composition() else null;
            const composition = wanted orelse return self.disable(input);
            const caret = composition.caret;
            const next: Sent = .{
                .target = composition.target,
                .generation = composition.generation,
                .caret = .{ caret.x, caret.y + titlebar, @max(1, caret.w), @max(1, caret.h) },
                .purpose = composition.purpose,
                .hint = composition.hint,
            };
            const same_target = if (self.sent) |sent| self.enabled and sent.target == next.target and sent.generation == next.generation else false;
            if (same_target) {
                if (std.meta.eql(self.sent.?, next)) return;
                // While composing, the candidates stay where they opened: a new
                // state would make the input method's reply stale, and the
                // compositor drops stale commits.
                if (self.showing) return;
            } else {
                // A new target is a new field to the input method, which
                // drops what it was composing: a second enable alone does
                // not reach it as a change.
                self.disable(input);
                input.enable();
                self.enable_serial = self.serial +% 1;
            }
            self.enabled = true;
            self.sent = next;
            input.setContentType(next.hint, next.purpose);
            input.setCursorRectangle(next.caret[0], next.caret[1], next.caret[2], next.caret[3]);
            input.commit();
            self.serial +%= 1;
        }
    };
}

test "adapter rejects delayed batches after target reentry" {
    const Fake = struct {
        target: u64 = 1,
        generation: u64 = 0,
        commits: usize = 0,
        shown: usize = 0,
        pub fn composition(self: *@This()) ?Composition {
            return .{ .target = self.target, .generation = self.generation, .caret = .{ .x = 0, .y = 0, .w = 1, .h = 1 } };
        }
        pub fn commitComposition(self: *@This(), bytes: []const u8) void {
            self.commits += bytes.len;
        }
        pub fn setPreedit(self: *@This(), value: Preedit) void {
            self.shown = value.text.len;
        }
    };
    var app: Fake = .{};
    var adapter: TextInput(Fake) = .{ .app = &app, .enabled = true, .serial = 9, .enable_serial = 8 };
    defer adapter.deinit();
    adapter.sent = .{ .target = 1, .generation = 0, .caret = .{ 0, 0, 1, 1 }, .purpose = .normal, .hint = .{} };
    adapter.store(&adapter.commit, "stale");
    adapter.store(&adapter.preedit, "old");
    adapter.apply(7);
    try std.testing.expectEqual(@as(usize, 0), app.commits);
    try std.testing.expectEqual(@as(usize, 0), app.shown);
    try std.testing.expectEqual(@as(usize, 0), adapter.commit.items.len);
    app.target = 2;
    app.generation = 1;
    adapter.store(&adapter.commit, "wrong target");
    adapter.store(&adapter.preedit, "wrong target");
    adapter.apply(9);
    try std.testing.expectEqual(@as(usize, 0), app.commits);
    try std.testing.expectEqual(@as(usize, 0), app.shown);
    app.target = 1;
    app.generation = 2;
    adapter.store(&adapter.preedit, "wrong generation");
    adapter.store(&adapter.commit, "wrong generation");
    adapter.apply(9);
    try std.testing.expectEqual(@as(usize, 0), app.commits);
    try std.testing.expectEqual(@as(usize, 0), app.shown);
    // Model the state after sync sends disable/commit and enable/commit,
    // followed by another caret-state commit.
    adapter.sent.?.generation = 2;
    adapter.enable_serial = 11;
    adapter.serial = 12;
    adapter.store(&adapter.commit, "previous epoch");
    adapter.store(&adapter.preedit, "previous epoch");
    adapter.apply(9);
    try std.testing.expectEqual(@as(usize, 0), app.commits);
    try std.testing.expectEqual(@as(usize, 0), app.shown);
    try std.testing.expectEqual(@as(usize, 0), adapter.preedit.items.len);
    adapter.store(&adapter.commit, "new");
    adapter.store(&adapter.preedit, "中");
    adapter.preedit_cursor = .{ 1, 3 };
    try std.testing.expect(adapter.cursor() == null);
    adapter.preedit_cursor = .{ 0, 3 };
    try std.testing.expectEqual(@as(?[2]usize, .{ 0, 3 }), adapter.cursor());
    adapter.apply(11);
    try std.testing.expectEqual(@as(usize, 3), app.commits);
    try std.testing.expectEqual(@as(usize, 3), app.shown);
}
