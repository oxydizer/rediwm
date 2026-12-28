//! Clint's per-output adapter to the shared Scrolling strip.
//! The strip owns membership, dimensions, and view; the native configure
//! queue applies rectangles to real clients. Nothing invents a Canvas camera.
const std = @import("std");
const c = @import("native_scene");
const scroll = @import("scroll_layout.zig");
const alloc = std.heap.c_allocator;

pub const Entry = struct {
    strip: scroll.Strip = .{},
    members: std.ArrayList(scroll.Member) = .empty,
    identity: u32 = 0,
    valid: bool = false,
    area: scroll.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    gap: u32 = 0,
    options: scroll.Options = .{},
    center: scroll.Center = .on_overflow,
    widths: [8]f64 = @splat(0),
    width_count: usize = 0,
    manual_view: bool = false,

    pub fn deinit(self: *Entry) void {
        self.strip.deinit(alloc);
        self.members.deinit(alloc);
        self.* = .{};
    }

    pub fn sync(self: *Entry, server: *c.struct_server, members: []const scroll.Member, area: scroll.Box, gap: u32, head: *const c.struct_output_head) bool {
        const identity = head.mode.identity;
        if (self.identity != identity) self.deinit();
        var prefs: c.struct_desktop_scroll_preferences = .{ .width = 0.5, .widths = .{ 1.0 / 3.0, 0.5, 2.0 / 3.0, 1, 0, 0, 0, 0 }, .width_count = 4, .center = c.DESKTOP_SCROLL_OVERFLOW, .direction = c.DESKTOP_SCROLL_AUTO };
        if (server.desktop_input) |host| if (host.*.scroll_preferences) |read| read(host.*.context, &head.mode.name, &prefs);
        const options: scroll.Options = .{
            .width = scroll.clampFraction(prefs.width),
            .direction = switch (prefs.direction) {
                c.DESKTOP_SCROLL_HORIZONTAL => .horizontal,
                c.DESKTOP_SCROLL_VERTICAL => .vertical,
                else => if (area.height > area.width) .vertical else .horizontal,
            },
        };
        self.width_count = @min(prefs.width_count, self.widths.len);
        self.widths = prefs.widths;
        self.center = switch (prefs.center) {
            c.DESKTOP_SCROLL_NEVER => .never,
            c.DESKTOP_SCROLL_ALWAYS => .always,
            else => .on_overflow,
        };
        var same = self.valid and self.identity == identity and std.meta.eql(self.area, area) and self.gap == gap and
            std.meta.eql(self.options, options) and self.members.items.len == members.len;
        if (same) for (self.members.items, members) |a, b| {
            if (!std.meta.eql(a, b)) {
                same = false;
                break;
            }
        };
        if (!same) {
            self.valid = false;
            self.members.ensureTotalCapacity(alloc, members.len) catch return false;
            self.strip.sync(alloc, members, area, gap, options) catch return false;
            self.members.clearRetainingCapacity();
            self.members.appendSliceAssumeCapacity(members);
            self.identity = identity;
            self.area = area;
            self.gap = gap;
            self.options = options;
            self.valid = true;
        }
        self.reveal(server);
        return true;
    }

    fn reveal(self: *Entry, server: *c.struct_server) void {
        self.strip.clampView();
        if (self.manual_view) {
            self.strip.place();
            return;
        }
        // A seat selection precedes the focus commit in repaint. Use its real
        // owner so focusing an offscreen tile or its dialog reveals the column.
        if (server.seat) |seat| {
            // Headless scene bindings deliberately keep the seat opaque.
            if (@hasDecl(c, "seat_init")) {
                if (seat.*.selected) |selected| {
                    if (selected.*.map_id != 0 and !selected.*.minimized) {
                        const owner = @import("native_workspace.zig").owner(selected);
                        self.strip.reveal(.{ .id = owner.map_id }, self.center);
                        return;
                    }
                }
            }
        }
        if (server.focused_window != 0) self.strip.reveal(.{ .id = server.focused_window }, self.center) else {
            self.strip.clampView();
            self.strip.place();
        }
    }

    pub fn action(self: *Entry, server: *c.struct_server, key: scroll.Key, shortcut: c_int) bool {
        if (!self.valid or self.strip.rectangle(key) == null) return false;
        switch (shortcut) {
            c.SHORTCUT_LAYOUT_SWAP_LEFT, c.SHORTCUT_LAYOUT_SWAP_RIGHT, c.SHORTCUT_LAYOUT_SWAP_UP, c.SHORTCUT_LAYOUT_SWAP_DOWN => {
                const horizontal = shortcut == c.SHORTCUT_LAYOUT_SWAP_LEFT or shortcut == c.SHORTCUT_LAYOUT_SWAP_RIGHT;
                const side: scroll.Side = if (shortcut == c.SHORTCUT_LAYOUT_SWAP_LEFT or shortcut == c.SHORTCUT_LAYOUT_SWAP_UP) .before else .after;
                const moved = if (horizontal == (self.strip.direction == .horizontal)) self.strip.moveColumn(key, side) else self.strip.moveInColumn(key, side);
                if (!moved) return false;
            },
            c.SHORTCUT_LAYOUT_RESIZE_LEFT, c.SHORTCUT_LAYOUT_RESIZE_RIGHT, c.SHORTCUT_LAYOUT_RESIZE_UP, c.SHORTCUT_LAYOUT_RESIZE_DOWN => {
                const horizontal = shortcut == c.SHORTCUT_LAYOUT_RESIZE_LEFT or shortcut == c.SHORTCUT_LAYOUT_RESIZE_RIGHT;
                const amount: i32 = if (shortcut == c.SHORTCUT_LAYOUT_RESIZE_LEFT or shortcut == c.SHORTCUT_LAYOUT_RESIZE_UP) -32 else 32;
                if (horizontal == (self.strip.direction == .horizontal)) self.strip.stepWidth(key, amount) else self.strip.stepWeight(key, amount);
            },
            c.SHORTCUT_SCROLL_CONSUME_LEFT, c.SHORTCUT_SCROLL_CONSUME_RIGHT => {
                const side: scroll.Side = if (shortcut == c.SHORTCUT_SCROLL_CONSUME_LEFT) .before else .after;
                if (!(self.strip.consume(alloc, key, side) catch return false)) return false;
            },
            c.SHORTCUT_SCROLL_CYCLE_WIDTH => {
                if (self.width_count == 0) return false;
                self.strip.cycleWidth(key, self.widths[0..self.width_count]);
            },
            else => return false,
        }
        self.manual_view = false;
        self.strip.rearrange(alloc) catch return false;
        self.reveal(server);
        return true;
    }
};
