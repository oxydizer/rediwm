//! Desktop drags that leave the desktop: a compositor-owned Wayland drag.
//!
//! A drag of desktop icons is the desktop's own (`App`, `desktop_grab`)
//! while the pointer is over the desktop. When it crosses onto anything
//! else (a window, a panel), `handOver` turns it into a seat drag: the
//! files go out as `text/uri-list` with the Files transfer marker, copy and
//! move are offered, and the compositor's usual drag handling (Ctrl, drag
//! dodge, taskbar reveal, Escape) applies as for any client drag.
//!
//! **The receiver changes the files.** Like Files' own drags
//! (`application/x-rediwm-file-transfer`), this source never deletes on
//! `dnd_finished`: Files performs moves in its receiving job, other clients
//! copy. Desktop's icons follow the folder through the watcher.
//!
//! **No client owns it.** `wlr_drag_create` takes a seat client, but with a
//! data source attached it reads only `seat_client->seat` (wlroots 0.20
//! `wlr_drag.c`; `wlr_seat.c` compares the pointer when a real client
//! goes). `stand_in` is a zeroed `wlr_seat_client` naming the seat and
//! nothing else; it never reaches a client or a resource. Recheck this on a
//! wlroots upgrade.
//!
//! Released back over the desktop, the drag ends there as the desktop's own
//! drop (`dropOwn`), with the files it carried. Methods of `Desktop`.
const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const c = @import("c_gfx");
const Desktop = @import("embedded.zig").Desktop;
const Server = @import("../Server.zig");
const clipboard = @import("../clipboard.zig");
const DragSnapshot = @import("app_transfer.zig").DragSnapshot;
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const a = std.heap.c_allocator;

pub const StandIn = [@sizeOf(wlr.Seat.Client)]u8;

/// The data source of a drag that left the desktop.
pub const Outbound = struct {
    base: wlr.DataSource,
    server: *Server,
    uris: []const u8,
    snap: DragSnapshot,
    /// Releases the source after a finished drop.
    idle: ?*wl.EventSource = null,

    const impl: wlr.DataSource.Impl = .{
        .send = send,
        .accept = null,
        .destroy = destroy,
        .dnd_drop = null,
        // Present so wlroots cancels (destroys) an unaccepted drop.
        .dnd_finish = finished,
        .dnd_action = null,
    };

    pub fn from(source: *wlr.DataSource) ?*Outbound {
        if (source.impl != &impl) return null;
        return @fieldParentPtr("base", source);
    }

    fn send(source: *wlr.DataSource, _: [*:0]const u8, fd: i32) callconv(.c) void {
        const self: *Outbound = @fieldParentPtr("base", source);
        // Both offered types carry the URI list; the marker only promises
        // that the receiver performs moves.
        clipboard.startTransfer(self.server, fd, self.uris);
    }

    /// The receiver is done. Nothing to delete (see the file comment);
    /// release the source outside wlroots' own call.
    fn finished(source: *wlr.DataSource) callconv(.c) void {
        const self: *Outbound = @fieldParentPtr("base", source);
        if (self.idle == null) self.idle = self.server.wl_server.getEventLoop().addIdle(*Outbound, release, self) catch null;
    }

    fn release(self: *Outbound) void {
        self.idle = null;
        wlr.DataSource.destroy(&self.base);
    }

    fn destroy(source: *wlr.DataSource) callconv(.c) void {
        const self: *Outbound = @fieldParentPtr("base", source);
        if (self.idle) |idle| idle.remove();
        a.free(self.uris);
        self.snap.deinit();
        a.destroy(self);
    }
};

/// Turns the desktop's drag into a seat drag. False (the drag stays the
/// desktop's) when it carries no file or anything fails.
pub fn handOver(self: *Desktop) bool {
    const input = &self.server.input;
    if (input.seat.drag != null or !self.app.dragging) return false;
    // Drawn while the desktop still knows the drag.
    const picture = dragPicture(self);
    const hand = self.app.drag_hand;
    var keep_picture = false;
    defer if (!keep_picture) if (picture) |shown| shown.base.drop();

    const snap = self.app.takeDrag() orelse return false;
    const uris = dnd_uris(snap.paths) orelse {
        snap.deinit();
        return false;
    };
    const source = a.create(Outbound) catch {
        a.free(uris);
        snap.deinit();
        return false;
    };
    source.* = .{ .base = undefined, .server = self.server, .uris = uris, .snap = snap };
    // From here the source's destroy frees everything.
    wlr.DataSource.init(&source.base, &Outbound.impl);
    if (!clipboard.offerMime(&source.base, "text/uri-list") or !clipboard.offerMime(&source.base, "application/x-rediwm-file-transfer")) {
        wlr.DataSource.destroy(&source.base);
        return false;
    }
    const DndAction = wl.DataDeviceManager.DndAction.Enum;
    source.base.actions = @intCast(@backingInt(DndAction.copy) | @backingInt(DndAction.move));

    const stand_in: *wlr.Seat.Client = @ptrCast(@alignCast(&self.stand_in));
    stand_in.seat = input.seat;
    const drag = wlr.Drag.create(stand_in, &source.base, null) catch {
        wlr.DataSource.destroy(&source.base);
        return false;
    };
    // `startDrag` (input/drag.zig) runs from here: Ctrl preference, dodge.
    input.seat.startPointerDrag(drag, self.server.wl_server.nextSerial());
    drag.events.destroy.add(&self.own_drag_destroy);
    if (picture) |shown| keep_picture = showPicture(self, shown, hand);
    self.schedule();
    return true;
}

fn dnd_uris(paths: []const []const u8) ?[]const u8 {
    const list = @import("dnd.zig").uriList(a, paths) catch return null;
    return list;
}

/// The stack (or single icon) the desktop draws for the drag, rasterized
/// for the pointer.
fn dragPicture(self: *Desktop) ?*PanelBuffer {
    const area = self.app.geometry.rect(.{});
    const scale = if (self.scale > 0) self.scale else 1;
    const buffer = PanelBuffer.create(area.w, area.h, scale) catch return null;
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(buffer.pixels.ptr), c.CAIRO_FORMAT_ARGB32, buffer.width, buffer.height, buffer.width * 4) orelse {
        buffer.base.drop();
        return null;
    };
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse {
        buffer.base.drop();
        return null;
    };
    defer c.cairo_destroy(cr);
    c.cairo_scale(cr, scale, scale);
    self.app.paintDragImage(cr);
    c.cairo_surface_flush(surface);
    return buffer;
}

fn ignoreInput(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

/// Shows `picture` as the drag icon: Input positions `drag_icon_tree` at
/// the pointer, and the picture sits where the grabbed icon was under it.
fn showPicture(self: *Desktop, picture: *PanelBuffer, hand: @import("../ui/drag_preview.zig").Hand) bool {
    const input = &self.server.input;
    const tree = self.server.overlay_tree.createSceneTree() catch return false;
    const node = tree.createSceneBuffer(null) catch {
        tree.node.destroy();
        return false;
    };
    node.point_accepts_input = ignoreInput;
    node.setFilterMode(.bilinear);
    node.setBuffer(&picture.base);
    picture.base.drop();
    const area = self.app.geometry.rect(.{});
    node.setDestSize(area.w, area.h);
    // `App.iconRect` puts a dragged icon at (pointer − w/2, pointer − 40).
    node.node.setPosition(-@divTrunc(area.w, 2), -40);
    if (input.drag_icon_tree) |old| old.node.destroy();
    input.drag_icon_tree = tree;
    tree.node.events.destroy.add(&input.drag_icon_destroy);
    tree.node.raiseToTop();
    self.own_icon = tree;
    self.own_copy_badge = makeCopyBadge(self, tree, area, hand);
    const ctrl = if (input.seat.getKeyboard()) |keyboard| keyboard.getModifiers().ctrl else false;
    self.dragModifiers(ctrl);
    input.positionDragIcon();
    return true;
}

/// The drag this desktop started ended (dropped, refused or cancelled).
pub fn ownDragDestroyed(listener: *wl.Listener(*wlr.Drag), _: *wlr.Drag) void {
    const self: *Desktop = @fieldParentPtr("own_drag_destroy", listener);
    self.own_drag_destroy.link.remove();
    const input = &self.server.input;
    if (self.own_icon) |tree| if (input.drag_icon_tree == tree) tree.node.destroy();
    self.own_icon = null;
    self.own_copy_badge = null;
}

/// A drag this desktop handed over, released over the desktop: it ends here
/// as the desktop's own drop. False when the drag is not the desktop's.
pub fn dropOwn(self: *Desktop, button: u32) bool {
    const seat = self.server.input.seat;
    const drag = seat.drag orelse return false;
    const source = Outbound.from(drag.source orelse return false) orelse return false;
    if (button != seat.pointer_state.grab_button) return false;
    const ctrl = if (seat.getKeyboard()) |keyboard| keyboard.getModifiers().ctrl else false;
    const local = self.localPoint(self.server.input.cursor.x, self.server.input.cursor.y);
    self.app.x = local.x;
    self.app.y = local.y;
    // Ending the grab destroys the drag without cancelling the source.
    seat.pointerEndGrab();
    self.app.dropSnapshot(source.snap, ctrl);
    wlr.DataSource.destroy(&source.base);
    self.schedule();
    return true;
}

/// Abandons a drag this desktop started, before the desktop goes away
/// (`stand_in` lives in it).
pub fn cancelOwn(self: *Desktop) void {
    const seat = self.server.input.seat;
    const drag = seat.drag orelse return;
    const source = Outbound.from(drag.source orelse return) orelse return;
    wlr.DataSource.destroy(&source.base);
    if (seat.drag != null) seat.pointerEndGrab();
}

fn makeCopyBadge(self: *Desktop, tree: *sn.Tree, area: @import("grid.zig").Rect, hand: @import("../ui/drag_preview.zig").Hand) ?*sn.Buffer {
    const scale = if (self.scale > 0) self.scale else 1;
    const buffer = PanelBuffer.create(area.w, area.h, scale) catch return null;
    defer buffer.base.drop();
    const surface = c.cairo_image_surface_create_for_data(@ptrCast(buffer.pixels.ptr), c.CAIRO_FORMAT_ARGB32, buffer.width, buffer.height, buffer.width * 4) orelse return null;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return null;
    defer c.cairo_destroy(cr);
    c.cairo_scale(cr, scale, scale);
    @import("app_paint.zig").drawCopyBadge(cr, .{ .x = 0, .y = 0, .w = area.w, .h = area.h }, hand);
    c.cairo_surface_flush(surface);
    const node = tree.createSceneBuffer(null) catch return null;
    node.point_accepts_input = ignoreInput;
    node.setBuffer(&buffer.base);
    node.setDestSize(area.w, area.h);
    node.node.setPosition(-@divTrunc(area.w, 2), -40);
    return node;
}
