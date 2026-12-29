//! The Files window's Wayland client: globals, seat, surface state and the
//! poll deadline. Its event handlers and drawing are in `client_*.zig` beside it
//! (window, input, dnd, clipboard, render); `main.zig` re-exports it.

const std = @import("std");
const ClientCursor = @import("ui").client_cursor;
const Outputs = @import("app_kit").Outputs;
const wl = @import("wayland").client.wl;
const xdg = @import("wayland").client.xdg;
const zxdg = @import("wayland").client.zxdg;
const ext = @import("wayland").client.ext;
const c = @import("c_gfx");
const app_mod = @import("app.zig");
const key_repeat_mod = @import("ui").key_repeat;
const shell_ui = @import("ui").cairo;
const ui_theme = @import("ui").theme;
const transfer = @import("transfer.zig");
const clipboard_mod = @import("clipboard.zig");
const main = @import("main.zig");
const Offer = main.Offer;
const DecorationMode = main.DecorationMode;
const ClipboardSource = main.ClipboardSource;
const DragIcon = main.DragIcon;
const Buffer = main.Buffer;
const Client = @This();

display: *wl.Display,
compositor: ?*wl.Compositor = null,
subcompositor: ?*wl.Subcompositor = null,
shm: ?*wl.Shm = null,
outputs: Outputs = .{},
scale: i32 = 1,
seat: ?*wl.Seat = null,
pointer: ?*wl.Pointer = null,
keyboard: ?*wl.Keyboard = null,
data_manager: ?*wl.DataDeviceManager = null,
data_device: ?*wl.DataDevice = null,
primary: @import("app_kit").PrimarySelection = .{},
primary_paste_revision: ?usize = null,
selection_offer: ?*Offer = null,
drag_offer: ?*Offer = null,
/// This window's copy of a drag over another window of the connection, kept
/// until the drag leaves (`client_dnd.dataEvent`).
foreign_offer: ?*Offer = null,
/// The serial of the drag's last `enter`, which `accept` must quote.
drag_enter_serial: u32 = 0,
/// Whether the drag over the window was last told a drop here would work.
drag_accepting: bool = false,
drag_moving: bool = false,
drag_x: f64 = 0,
drag_y: f64 = 0,
/// A dropped offer being read, and the pin gap it was dropped on.
drop_offer: ?*Offer = null,
drop_receiving: ?transfer.Receive = null,
drop_slot: ?usize = null,
drop_terminal: bool = false,
drop_trash: bool = false,
drop_move: bool = false,
clipboard_source: ?*ClipboardSource = null,
drag_source: ?*ClipboardSource = null,
drag_serial: u32 = 0,
left_button_held: bool = false,
/// The tag of the archive export a drag waits for (`app_archives.zig`).
pending_archive_drag: ?u64 = null,
pending_archive_drag_serial: u32 = 0,
drag_icon: ?DragIcon = null,
cursor_preferences: ?*@import("wayland").client.rediwm.CursorPreferencesV1 = null,
drag_hand: @import("../ui/drag_preview.zig").Hand = .right,
axis_source: wl.Pointer.AxisSource = .wheel,
momentum: @import("client_momentum.zig").State = .{},
finger_navigation: @import("ui").trackpad_navigation.Gesture = .{},
axis_delta: f64 = 0,
horizontal_delta: f64 = 0,
horizontal_notches: ?f64 = null,
axis_notches: ?f64 = null,
clipboard_revision: usize = 0,
offers: std.ArrayList(*Offer) = .empty,
input_serial: u32 = 0,
wm_base: ?*xdg.WmBase = null,
activation: ?*xdg.ActivationV1 = null,
background_effect_manager: ?*ext.BackgroundEffectManagerV1 = null,
tooltip_effect: ?*ext.BackgroundEffectSurfaceV1 = null,
tooltip_surface: ?*wl.Surface = null,
tooltip_subsurface: ?*wl.Subsurface = null,
tooltip_buffer: ?*Buffer = null,
tooltip_visible: bool = false,
/// Signature of the last tooltip frame successfully published.
tooltip_signature: u64 = 0,
tooltip_signature_valid: bool = false,
/// A changed tooltip is waiting for a compositor buffer release.
tooltip_pending: bool = false,
/// Superseded tooltip buffers remain owned until Wayland releases them.
tooltip_retired: @import("tooltip_retirement.zig").Queue(Buffer, 2) = .{},
preview_token: [4096:0]u8 = @splat(0),
preview_token_len: usize = 0,
editor_token_pending: bool = false,
decoration_manager: ?*zxdg.DecorationManagerV1 = null,
/// The chooser's parent: the requesting app's window, imported by handle, and
/// the dialog object that marks the chooser modal to it (`attachToParent`).
importer: ?*zxdg.ImporterV2 = null,
wm_dialog: ?*xdg.WmDialogV1 = null,
imported_parent: ?*zxdg.ImportedV2 = null,
dialog: ?*xdg.DialogV1 = null,
surface: *wl.Surface = undefined,
xdg_surface: *xdg.Surface = undefined,
xdg_toplevel: *xdg.Toplevel = undefined,
decoration: ?*zxdg.ToplevelDecorationV1 = null,
decoration_mode: DecorationMode = .unknown,
pointer_x: f64 = 0,
pointer_y: f64 = 0,
cursor: ClientCursor = .{},
tabs: @import("ui").client_tabs = .{},
csd_tabs: @import("ui").tab_strip = .{},
header_icon: @import("../client_header_icon.zig").Icon = .{},
csd_painted: ?@import("ui").tab_strip.Painted = null,
csd_trace_budget: u8 = 0,
csd_trace_synced: bool = false,
csd_primary: @import("ui").decoration_policy.Primary = .{},
inspection: @import("ui").client_inspection = .{},
inside: bool = false,
configured: bool = false,
/// An acked configure is applied only by a commit; the compositor holds
/// further interactive-resize configures until then, even when the new
/// frame is pixel-identical (e.g. the size-unchanged "resizing" configure).
ack_uncommitted: bool = false,
running: bool = true,
outstanding: usize = 0,
buffers: std.ArrayList(*Buffer) = .empty,
retained: std.ArrayList(u8) = .empty,
retained_w: i32 = 0,
/// Commits published so far, and the rows each of the last few changed, so
/// a recycled buffer catches up on just those rows (`refreshBuffer`).
commit_seq: u64 = 0,
bands: [4]@import("client_render.zig").RowBand = @splat(.{}),
/// Pending `wl_surface.frame` callback of the last commit; partial repaints
/// wait for it.
frame_callback: ?*wl.Callback = null,
applied_scale: i32 = 0,
receiving: ?transfer.Receive = null,
receiving_torrent_prefill: bool = false,
sends: std.ArrayList(transfer.Send) = .empty,
xkb_context: ?*c.xkb_context = null,
xkb_state: ?*c.xkb_state = null,
key_repeat: key_repeat_mod.KeyRepeat = .{},
compose: @import("ui").compose.Compose = .{},
ime: @import("ime.zig").Ime = undefined,
/// LC_CTYPE of the session; picks the Compose table (´+c is ç in pt_BR).
locale: []const u8 = "",
/// Held while the window has keyboard focus. Keys arrive at every window's
/// keyboard object, since the windows share one connection and seat.
focused: bool = false,
field_trace_rect: ?@import("header.zig").Rect = null,
/// A drag is over this window. The data device of every window of the
/// connection hears every drag that enters any of them.
drag_here: bool = false,
spring_navigation: u32 = 0,
spring_landed: ?u32 = null,
registry: ?*wl.Registry = null,
/// The window's own listing worker (`client_lifecycle.zig`).
worker: *@import("worker.zig").Worker = undefined,
/// Non-owning capability for this window's process-wide Files I/O service.
io_handle: @import("io_service.zig").Handle = undefined,
app: app_mod.App,

fn cursorPreferencesEvent(_: *@import("wayland").client.rediwm.CursorPreferencesV1, event: @import("wayland").client.rediwm.CursorPreferencesV1.Event, self: *Client) void {
    self.drag_hand = if (event.handedness.hand == 1) .left else .right;
}

pub fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Client) void {
    switch (event) {
        .global => |global| {
            const iface = std.mem.span(global.interface);
            if (self.app.chooser == null and !self.app.conflict_host)
                self.momentum.global(self.app.environ.getPosix("REDIWM_NATIVE_TOUCHPAD_PHYSICS"), global.name, iface, global.version);
            self.cursor.bind(registry, global.name, iface, global.version);
            self.tabs.bind(registry, global.name, iface, global.version);
            self.inspection.bind(registry, global.name, iface, global.version);
            if (std.mem.eql(u8, iface, "rediwm_cursor_preferences_v1") and self.cursor_preferences == null) {
                self.cursor_preferences = registry.bind(global.name, @import("wayland").client.rediwm.CursorPreferencesV1, 1) catch null;
                if (self.cursor_preferences) |preferences| preferences.setListener(*Client, cursorPreferencesEvent, self);
            }
            if (std.mem.eql(u8, iface, "zwp_text_input_manager_v3")) self.ime.manager = registry.bind(global.name, @import("wayland").client.zwp.TextInputManagerV3, 1) catch null;
            if (std.mem.eql(u8, iface, "wl_compositor")) {
                self.compositor = registry.bind(global.name, wl.Compositor, @min(global.version, 5)) catch null;
            } else if (std.mem.eql(u8, iface, "wl_subcompositor")) {
                self.subcompositor = registry.bind(global.name, wl.Subcompositor, 1) catch null;
            } else if (std.mem.eql(u8, iface, "wl_shm")) {
                self.shm = registry.bind(global.name, wl.Shm, 1) catch null;
            } else if (std.mem.eql(u8, iface, "wl_output")) {
                self.outputs.add(registry, global.name, global.version);
            } else if (std.mem.eql(u8, iface, "wl_seat") and self.seat == null) {
                self.seat = registry.bind(global.name, wl.Seat, @min(global.version, 8)) catch null;
                if (self.seat) |seat| seat.setListener(*Client, seatEvent, self);
            } else if (std.mem.eql(u8, iface, "wl_data_device_manager")) {
                self.data_manager = registry.bind(global.name, wl.DataDeviceManager, @min(global.version, 3)) catch null;
            } else if (std.mem.eql(u8, iface, "zwp_primary_selection_device_manager_v1") and self.app.chooser == null) {
                self.primary.bind(registry, global.name, global.version);
            } else if (std.mem.eql(u8, iface, "ext_background_effect_manager_v1")) {
                self.background_effect_manager = registry.bind(global.name, ext.BackgroundEffectManagerV1, 1) catch null;
            } else if (std.mem.eql(u8, iface, "xdg_activation_v1")) {
                self.activation = registry.bind(global.name, xdg.ActivationV1, 1) catch null;
            } else if (std.mem.eql(u8, iface, "xdg_wm_base")) {
                self.wm_base = registry.bind(global.name, xdg.WmBase, @min(global.version, 2)) catch null;
                if (self.wm_base) |wm_base| wm_base.setListener(*Client, wmBaseEvent, self);
            } else if (std.mem.eql(u8, iface, "zxdg_decoration_manager_v1")) {
                self.decoration_manager = registry.bind(global.name, zxdg.DecorationManagerV1, 1) catch null;
            } else if (std.mem.eql(u8, iface, "zxdg_importer_v2")) {
                self.importer = registry.bind(global.name, zxdg.ImporterV2, 1) catch null;
            } else if (std.mem.eql(u8, iface, "xdg_wm_dialog_v1")) {
                self.wm_dialog = registry.bind(global.name, xdg.WmDialogV1, 1) catch null;
            }
        },
        .global_remove => |ev| {
            self.momentum.globalRemove(ev.name);
            self.outputs.remove(ev.name);
        },
    }
}

/// Resolve the painted field from keyboard focus. A chooser's suggestion
/// highlight is not focus and deliberately does not participate here.
fn fieldTraceRect(self: *Client) ?@import("header.zig").Rect {
    const anim = @import("ui").anim;
    if (!self.configured or !self.focused or self.keyboard == null or self.app.menu != null or
        !@import("app_kit").settings.textFieldFocusTrace() or !anim.enabled() or anim.reducedMotion()) return null;
    if (self.app.dialog != null) return @import("app_paint.zig").dialogFieldTraceRect(&self.app);
    const filter_ui = @import("app_search_filter_ui.zig");
    if (filter_ui.popupOpen(&self.app)) return filter_ui.editorRect(&self.app);
    if (filter_ui.hasControlFocus(&self.app)) return null;
    const mode = if (self.app.chooser) |options| options.mode else null;
    const target = @import("editor_field.zig").traceTarget(self.app.focus, self.app.search_visible, mode) orelse return null;
    const box = switch (target) {
        .header => @import("header.zig").field(self.app.w, self.app.trashContext()),
        .filename => self.app.chooserRect(0),
    };
    return if (box.w > 0 and box.h > 0) box else null;
}

pub fn stepFieldTrace(self: *Client, now: i64) void {
    const target = self.fieldTraceRect();
    const phase = if (target != null) @import("ui").anim.outlinePhase(now) else null;
    const moved = !std.meta.eql(self.field_trace_rect, target);
    if (!moved and phase == self.app.field_trace_phase) return;
    if (moved) if (self.field_trace_rect) |old| self.app.addDamage(old);
    self.field_trace_rect = target;
    self.app.field_trace_phase = phase;
    if (target) |box| self.app.addDamage(box);
}

/// Worker results, the preview helper, clipboard pipes and input all wake
/// the poll, including file-operation state changes. Only animation and
/// known deadlines need a timeout; an idle window sleeps.
pub fn pollTimeout(self: *Client) c_int {
    const coast = self.momentum.timeoutMs();
    if (self.app.chooser_completion.ranking) return 1;
    if (self.app.folder_dwell.progress != null) return @import("ui").folder_dwell.frame_ms;
    if (self.app.wheel_glide.active() or self.app.selectionNeedsScroll() or self.app.hover_active or self.app.layout_active or self.app.scroll_appearance.active or self.app.sidebar_scroll_appearance.active or self.app.horizontal_appearance.active or self.app.terminal.active or self.app.terminal.bar.active) return @intCast(@min(16, coast orelse 16));
    const now = app_mod.nowMs();
    var deadline: ?i64 = self.app.torrents.retry_at;
    if (coast) |wait| deadline = earlier(deadline, now + wait);
    if (self.app.hasRunningFolderSize()) deadline = earlier(deadline, now + 33);
    if (self.fieldTraceRect() != null) {
        const period = @import("ui").anim.outline_tick_ms;
        deadline = earlier(deadline, now + period - @mod(now, period));
    }
    if (self.app.terminal.close_at) |at| deadline = earlier(deadline, at);
    if (self.app.terminal.selection_drag.deadline) |at| deadline = earlier(deadline, at);
    if (self.primary.timeoutMs(now)) |wait| deadline = earlier(deadline, now + wait);
    if (self.app.terminal.visible) if (self.app.terminal.bar.deadline) |at| {
        deadline = earlier(deadline, at);
    };
    if (self.app.status_notice != null) deadline = earlier(deadline, self.app.status_notice_until);
    if (self.app.scanNoticeDeadline()) |at| deadline = earlier(deadline, at);
    if (self.app.filename_tip_deadline_ms) |at| deadline = earlier(deadline, at);
    if (self.app.transferHoverPriorityDeadline()) |at| deadline = earlier(deadline, at);
    if (self.app.audioDeadline()) |at| deadline = earlier(deadline, at);
    if (self.app.serviceTimeout()) |wait| deadline = earlier(deadline, app_mod.nowMs() + wait);
    if (self.app.scroll_appearance.deadline) |at| deadline = earlier(deadline, at);
    if (self.app.horizontal_appearance.deadline) |at| deadline = earlier(deadline, at);
    if (self.app.sidebar_scroll_appearance.deadline) |at| deadline = earlier(deadline, at);
    // Transfers expire once strictly past their timeout.
    if (self.receiving) |receive| deadline = earlier(deadline, receive.started + transfer.timeout_ms + 1);
    if (self.drop_receiving) |receive| deadline = earlier(deadline, receive.started + transfer.timeout_ms + 1);
    for (self.sends.items) |send| deadline = earlier(deadline, send.started + transfer.timeout_ms + 1);
    if (self.key_repeat.timeoutMs(app_mod.nowMs())) |wait| deadline = earlier(deadline, app_mod.nowMs() + wait);
    const at = deadline orelse return -1;
    return @intCast(std.math.clamp(at - app_mod.nowMs(), 0, 60_000));
}

fn earlier(current: ?i64, candidate: i64) i64 {
    return if (current) |value| @min(value, candidate) else candidate;
}

const client_lifecycle = @import("client_lifecycle.zig");
pub const poll_slots = client_lifecycle.poll_slots;
pub const create = client_lifecycle.create;
pub const step = client_lifecycle.step;
pub const finished = client_lifecycle.finished;
pub const pollFill = client_lifecycle.pollFill;
pub const pollDrain = client_lifecycle.pollDrain;
pub const destroy = client_lifecycle.destroy;

const client_window = @import("client_window.zig");
pub const openEditor = client_window.openEditor;
pub const previewReturned = client_window.previewReturned;
const wmBaseEvent = client_window.wmBaseEvent;
pub const recomputeScale = client_window.recomputeScale;
pub const surfaceEvent = client_window.surfaceEvent;
const seatEvent = client_window.seatEvent;
pub const xdgSurfaceEvent = client_window.xdgSurfaceEvent;
pub const wantsCsd = client_window.wantsCsd;
pub const titlebarHeight = client_window.titlebarHeight;
pub const decorationEvent = client_window.decorationEvent;
pub const xdgToplevelEvent = client_window.xdgToplevelEvent;
pub const activateWith = client_window.activateWith;
pub const attachToParent = client_window.attachToParent;
pub const detachParent = client_window.detachParent;

const client_input = @import("client_input.zig");
pub const pointerEvent = client_input.pointerEvent;
pub const flushScroll = client_input.flushScroll;
pub const handlePointerMotion = client_input.handlePointerMotion;
pub const refreshCursor = client_input.refreshCursor;
pub const handlePointerButton = client_input.handlePointerButton;
pub const handleTitlebarClick = client_input.handleTitlebarClick;
pub const deliverKey = client_input.deliverKey;
pub const appRepeats = client_input.appRepeats;
pub const repeatDue = client_input.repeatDue;
pub const keyboardEvent = client_input.keyboardEvent;
pub const setCursor = client_input.setCursor;

const client_dnd = @import("client_dnd.zig");
pub const discardOffer = client_dnd.discardOffer;
pub const dataEvent = client_dnd.dataEvent;
pub const dragOver = client_dnd.dragOver;
pub const dragDropped = client_dnd.dragDropped;
pub const startDropReceive = client_dnd.startDropReceive;
pub const receiveDrop = client_dnd.receiveDrop;
pub const finishDrop = client_dnd.finishDrop;
pub const endDrop = client_dnd.endDrop;
pub const clearDragIcon = client_dnd.clearDragIcon;
pub const startFileDrag = client_dnd.startFileDrag;
pub const stepArchiveDrag = client_dnd.stepArchiveDrag;
pub const cancelPendingArchiveDrag = client_dnd.cancelPendingArchiveDrag;

const client_clipboard = @import("client_clipboard.zig");
pub const clipboardEvent = client_clipboard.clipboardEvent;
pub const destroyClipboardSource = client_clipboard.destroyClipboardSource;
pub const destroyDragSource = client_clipboard.destroyDragSource;
pub const publishClipboard = client_clipboard.publishClipboard;
pub const cancelReceive = client_clipboard.cancelReceive;
pub const receiveClipboard = client_clipboard.receiveClipboard;
pub const handleClipboard = client_clipboard.handleClipboard;
pub const syncPrimary = client_clipboard.syncPrimary;
pub const drainPrimary = client_clipboard.drainPrimary;

const client_render = @import("client_render.zig");
pub const acquireBuffer = client_render.acquireBuffer;
pub const render = client_render.render;
pub const renderTitlebar = client_render.renderTitlebar;
