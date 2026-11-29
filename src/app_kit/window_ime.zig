//! text-input-v3 for the app-kit window host (`window.zig`), the protocol
//! fcitx5 and ibus speak: enable the seat's text input while the App has a
//! composition target, advertise that target's caret box and content type, and
//! hand preedit and committed text back to the App. Methods of `Host(App)`,
//! aliased there.
const std = @import("std");
const wl = @import("wayland").client.wl;
const zwp = @import("wayland").client.zwp;
const c = std.heap.c_allocator;

/// Where text-input composition goes, in the App's content coordinates (the
/// host adds its titlebar offset). `id` tells targets apart when their caret
/// boxes are equal, such as two terminal tabs whose cursors share a cell.
pub const Target = struct {
    id: u64,
    rect: [4]i32,
    /// A terminal: multiline text with a `terminal` content purpose.
    terminal: bool = false,
};

/// The text-input object and the batch being assembled from its events.
pub const State = struct {
    manager: ?*zwp.TextInputManagerV3 = null,
    input: ?*zwp.TextInputV3 = null,
    /// The window's surface: enter and leave name it.
    surface: ?*wl.Surface = null,
    entered: bool = false,
    enabled: bool = false,
    /// Commits issued on the text-input object; a done batch applies only when
    /// its serial matches the last one.
    serial: u32 = 0,
    /// The target advertised by the last commit.
    target: ?Target = null,
    /// The host's titlebar offset applied to the last advertised rectangle,
    /// so a decoration change moves it even when the content target does not.
    offset: i32 = 0,
    commit_text: std.ArrayList(u8) = .empty,
    preedit_text: std.ArrayList(u8) = .empty,
    has_commit: bool = false,
    has_preedit: bool = false,
    invalid: bool = false,
};

pub fn Api(comptime Client: type, comptime App: type) type {
    return struct {
        const has_ime = @hasDecl(App, "imeTarget") and @hasDecl(App, "imePreedit") and @hasDecl(App, "imeCommit");

        fn clear(ime: *State) void {
            ime.commit_text.clearRetainingCapacity();
            ime.preedit_text.clearRetainingCapacity();
            ime.has_commit = false;
            ime.has_preedit = false;
            ime.invalid = false;
        }

        pub fn setup(self: *Client, seat: *wl.Seat) !void {
            if (!has_ime) return;
            const manager = self.ime.manager orelse return;
            self.ime.input = try manager.getTextInput(seat);
            self.ime.input.?.setListener(*Client, event, self);
        }

        pub fn deinit(self: *Client) void {
            if (!has_ime) return;
            const ime = &self.ime;
            if (ime.input) |input| input.destroy();
            if (ime.manager) |manager| manager.destroy();
            ime.input = null;
            ime.manager = null;
            ime.commit_text.deinit(c);
            ime.preedit_text.deinit(c);
        }

        fn event(input: *zwp.TextInputV3, ev: zwp.TextInputV3.Event, self: *Client) void {
            if (!has_ime) return;
            const ime = &self.ime;
            switch (ev) {
                .enter => |e| {
                    if (e.surface != ime.surface) return;
                    ime.entered = true;
                },
                .leave => |e| {
                    if (e.surface != ime.surface) return;
                    // enable belongs to the surface from enter: disable it before
                    // dropping that surface, or the compositor still believes the
                    // input is enabled and a later enable after re-entering changes
                    // nothing. The input method is then never re-activated and
                    // composition silently stops after a window switch.
                    if (ime.enabled) {
                        input.disable();
                        input.commit();
                        ime.serial +%= 1;
                    }
                    ime.entered = false;
                    ime.enabled = false;
                    ime.target = null;
                    clear(ime);
                    self.app.imePreedit("");
                    self.app.dirty = true;
                },
                .preedit_string => |e| {
                    ime.preedit_text.clearRetainingCapacity();
                    ime.has_preedit = true;
                    if (e.text) |s| {
                        const bytes = std.mem.span(s);
                        if (bytes.len <= 4096 and std.unicode.utf8ValidateSlice(bytes)) ime.preedit_text.appendSlice(c, bytes) catch {} else ime.invalid = true;
                    }
                },
                .commit_string => |e| {
                    ime.commit_text.clearRetainingCapacity();
                    ime.has_commit = true;
                    if (e.text) |s| {
                        const bytes = std.mem.span(s);
                        if (bytes.len <= 4096 and std.unicode.utf8ValidateSlice(bytes)) ime.commit_text.appendSlice(c, bytes) catch {} else ime.invalid = true;
                    }
                },
                // A terminal advertises no surrounding text, so an input method
                // asking to delete some has nothing to delete here; its commit in
                // the same batch still stands.
                .delete_surrounding_text => {},
                .done => |e| {
                    defer clear(ime);
                    if (ime.invalid or !ime.enabled or e.serial != ime.serial) return;
                    // A batch answers the state advertised before it: drop one
                    // whose target has gone away (a menu opened, the session
                    // exited) while the events were in flight.
                    const advertised = ime.target orelse return;
                    const current = self.app.imeTarget() orelse {
                        self.app.imePreedit("");
                        return;
                    };
                    if (current.id != advertised.id) return;
                    if (ime.has_commit and ime.commit_text.items.len > 0) self.app.imeCommit(ime.commit_text.items);
                    self.app.imePreedit(if (ime.has_preedit) ime.preedit_text.items else "");
                },
            }
        }

        /// Advertises the App's current target, or disables the input when it
        /// has none. Runs each loop before the frame, so a moving caret reaches
        /// the input method with the frame that draws it.
        pub fn sync(self: *Client) void {
            if (!has_ime) return;
            const ime = &self.ime;
            const input = ime.input orelse return;
            const target: ?Target = if (ime.entered and !self.app.closed and !self.app.suspended) self.app.imeTarget() else null;
            if (target == null) {
                if (ime.enabled) {
                    input.disable();
                    input.commit();
                    ime.serial +%= 1;
                    ime.enabled = false;
                    ime.target = null;
                    clear(ime);
                    self.app.imePreedit("");
                }
                return;
            }
            if (ime.enabled) {
                if (ime.target) |advertised| if (std.meta.eql(advertised, target.?) and ime.offset == self.titlebarHeight()) return;
            }
            // A new target replaces any composition left from the old one; the
            // same target keeps it while only the caret box moves.
            const restart = !ime.enabled or ime.target == null or ime.target.?.id != target.?.id;
            if (restart) {
                input.enable();
                self.app.imePreedit("");
                clear(ime);
            }
            ime.enabled = true;
            ime.target = target;
            ime.offset = self.titlebarHeight();
            input.setSurroundingText("", 0, 0);
            input.setContentType(.{ .multiline = target.?.terminal }, if (target.?.terminal) .terminal else .normal);
            input.setCursorRectangle(target.?.rect[0], target.?.rect[1] + ime.offset, @max(1, target.?.rect[2]), @max(1, target.?.rect[3]));
            input.commit();
            ime.serial +%= 1;
        }
    };
}
