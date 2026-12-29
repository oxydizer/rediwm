//! Default-off, bounded pointer edge and compositor-grab observations.
//! Only numeric IDs, integer coordinates, routing and counts are recorded.
//! No event is injected and no rendering or input state is changed.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const Seat = c.struct_seat;
const Surface = c.struct_surface;
const installed = @hasDecl(@import("root"), "Host");

pub const Route = enum { none, band_held, shell, staged_band, border_segment, border_resize, title, super_move, super_divider, unmatched_release, desktop, client };
const Kind = enum { click, grab, focus };
const Budget = struct {
    counts: [3]u32 = @splat(0),
    sequence: u32 = 0,
    fn take(self: *Budget, kind: Kind) ?u32 {
        const index = @backingInt(kind);
        const limit: u32 = switch (kind) { .click => 512, .grab => 128, .focus => 256 };
        if (self.counts[index] >= limit) return null;
        self.counts[index] += 1;
        self.sequence += 1;
        return self.sequence;
    }
};
var enabled: ?bool = null;
var budget: Budget = .{};

fn requested() bool {
    if (!installed) return false;
    if (enabled == null) {
        enabled = if (std.c.getenv("REDIWM_NATIVE_BORDER_INPUT_TRACE")) |value| std.mem.eql(u8, std.mem.span(value), "1") else false;
    }
    return enabled.?;
}

fn private(surface: ?*const Surface) bool {
    const s = surface orelse return false;
    return s.lock_head != null or s.ime_role or (s.root != null and (s.root.*.lock_head != null or s.root.*.ime_role));
}

pub fn allowed(seat: *const Seat) bool {
    if (!requested()) return false;
    const server = seat.server;
    return server.*.publish != null and server.*.test_fixture_card == null and server.*.locker == null and
        !server.*.capture_suspended and seat.active and !seat.touch.emulating and seat.text.shell_token == 0 and
        !private(seat.hover) and !private(seat.focus) and !private(seat.selected) and !private(seat.grab.target);
}

pub const Id = struct { map: u64 = 0, object: u32 = 0 };
pub fn id(surface: ?*const Surface) Id {
    const s = surface orelse return .{};
    return .{
        .map = if (s.root != null) s.root.*.map_id else s.map_id,
        .object = if (s.base != null) c.wl_resource_get_id(s.base) else 0,
    };
}

const Snapshot = struct {
    hover: Id, focus: Id, selected: Id, grab: Id,
    x256: i32, y256: i32, sx256: i32, sy256: i32,
    buttons: u32, press_serial: u32, menu_press: u32,
    rim_button: u32, edges: u32,
    band: bool, desktop: bool, panel: bool, panel_hover: bool,
    dismiss: bool, transfer: bool, constrained: bool, inside: bool,
    moved: bool, interactive: bool, divider: bool, pointer_resources: u32,
};

fn snapshot(seat: *Seat) Snapshot {
    var owned: u32 = 0;
    var pointers = wl.Resources.init(&seat.pointers);
    while (pointers.next()) |resource| if (wl.owns(resource, seat.hover)) { owned +|= 1; };
    return .{
        .hover = id(seat.hover), .focus = id(seat.focus), .selected = id(seat.selected), .grab = id(seat.grab.target),
        .x256 = seat.x, .y256 = seat.y, .sx256 = seat.sx, .sy256 = seat.sy,
        .buttons = seat.buttons, .press_serial = seat.press_serial, .menu_press = seat.menu_press_serial,
        .rim_button = seat.grab.rim_button, .edges = seat.grab.edges,
        .band = seat.band_buttons, .desktop = seat.desktop_grab, .panel = seat.panel_grab, .panel_hover = seat.panel_hover,
        .dismiss = seat.dismiss_grab, .transfer = seat.transfer != null, .constrained = seat.protocols.active != null, .inside = seat.inside,
        .moved = seat.grab.moved, .interactive = seat.grab.interactive, .divider = seat.grab.divider, .pointer_resources = owned,
    };
}

pub const Receipt = struct {
    route: Route = .none,
    target: Id = .{},
    wire_target: Id = .{},
    wire_serial: u32 = 0,
    wire_count: u32 = 0,
    wire_sx256: i32 = 0,
    wire_sy256: i32 = 0,
};

pub fn clickBefore(seat: *Seat, physical: bool) ?Snapshot {
    return if (physical and allowed(seat) and budget.counts[@backingInt(Kind.click)] < 512) snapshot(seat) else null;
}

pub fn clickAfter(seat: *Seat, before: ?Snapshot, time: u32, code: u32, pressed: bool, receipt: Receipt) void {
    const pre = before orelse return;
    if (!allowed(seat)) return;
    const sequence = budget.take(.click) orelse return;
    std.debug.print("clint-border-input order={d} kind=click time_ms={d} code={d} pressed={d} receipt={any} before={any} after={any}\n", .{ sequence, time, code, @intFromBool(pressed), receipt, pre, snapshot(seat) });
}

pub fn grabStart(seat: *Seat, rim: bool) void {
    if (!allowed(seat)) return;
    const sequence = budget.take(.grab) orelse return;
    std.debug.print("clint-border-input order={d} kind=grab_begin rim={d} state={any}\n", .{ sequence, @intFromBool(rim), snapshot(seat) });
}

pub fn grabBeforeEnd(seat: *Seat) ?Snapshot {
    return if ((seat.grab.target != null or seat.grab.peer != null or seat.grab.divider) and allowed(seat)) snapshot(seat) else null;
}

pub fn grabAfterEnd(seat: *Seat, before: ?Snapshot, cancel: bool) void {
    const pre = before orelse return;
    if (!allowed(seat)) return;
    const sequence = budget.take(.grab) orelse return;
    std.debug.print("clint-border-input order={d} kind=grab_end cancel={d} before={any} after={any}\n", .{ sequence, @intFromBool(cancel), pre, snapshot(seat) });
}

pub fn focusBefore(seat: *Seat, target: ?*Surface, keyboard: bool) ?Id {
    if (!allowed(seat) or private(target)) return null;
    return id(if (keyboard) seat.focus else seat.hover);
}

pub fn focusAfter(seat: *Seat, before: ?Id, keyboard: bool, leave_count: u32, enter_count: u32) void {
    const pre = before orelse return;
    if (!allowed(seat)) return;
    const sequence = budget.take(.focus) orelse return;
    std.debug.print("clint-border-input order={d} kind={s} old={any} leave={d} enter={d} state={any}\n", .{ sequence, if (keyboard) "keyboard_focus" else "pointer_focus", pre, leave_count, enter_count, snapshot(seat) });
}

test "border input trace budgets are independent and bounded" {
    var samples: Budget = .{};
    for (0..512) |_| try std.testing.expect(samples.take(.click) != null);
    try std.testing.expect(samples.take(.click) == null);
    for (0..128) |_| try std.testing.expect(samples.take(.grab) != null);
    try std.testing.expect(samples.take(.grab) == null);
    for (0..256) |_| try std.testing.expect(samples.take(.focus) != null);
    try std.testing.expect(samples.take(.focus) == null);
    try std.testing.expectEqual(@as(u32, 896), samples.sequence);
}
