//! Bounded live preview leaves shared by shell consumers. The source's
//! committed image is retained, not copied or read back from the GPU. A leaf
//! has its own crop, position and sampling matrix; it never becomes a client
//! surface or participates in pointer focus, preferred scale or output enter.
const std = @import("std");
const c = @import("native_scene");
const wl = @import("native_resource.zig");
const geometry = @import("switcher/preview_geometry.zig");
const role = @import("native_surface_role.zig");
const alloc = std.heap.c_allocator;
const Surface = c.struct_surface;
const Server = c.struct_server;
const View = c.struct_scene_view;
const Node = c.struct_rediwm_node;
const Box = c.struct_rediwm_snap;
pub const max_cards = geometry.max_cards;
/// As many as Classic shows at once in Start.
pub const max_start_cards = geometry.max_start_visible;
const max_layers = geometry.max_layers;

pub const Request = struct {
    id: u64 = 0,
    box: Box = .{},
    polar: ?struct { sector: c.struct_desktop_sector, selected: bool } = null,
    linear_clip: ?struct { origin: i32, width: i32 } = null,
    /// The part that shows of a card a list has scrolled partly out of view.
    shown: ?Box = null,
};

const Layer = struct {
    source: *Surface,
    box: geometry.Rect,
    crop: geometry.Source,
};

pub fn contentSize(s: *Surface) ?geometry.Size {
    if (s.base == null or s.visual.buffer == null) return null;
    const b = s.visual.buffer;
    if (b.*.image == null or b.*.transform != c.WL_OUTPUT_TRANSFORM_NORMAL) return null;
    var width: c_int = 0;
    var height: c_int = 0;
    c.rediwm_buffer_size(b, &width, &height);
    if (width <= 0 or height <= 0) return null;
    return .{ .width = width, .height = height };
}

fn layerAt(source: *Surface, x: i64, y: i64) ?Layer {
    const size = contentSize(source) orelse return null;
    const src = source.visual.buffer.*.src_box;
    return .{ .source = source, .box = .{
        .x = std.math.cast(i32, x) orelse return null,
        .y = std.math.cast(i32, y) orelse return null,
        .width = size.width,
        .height = size.height,
    }, .crop = .{ .x = src.x, .y = src.y, .width = src.width, .height = src.height } };
}

// Use the applied tree's own stacking order, not the visible output stack
// (which excludes minimized/covered windows). Only real attached
// subsurfaces are traversed. A popup, chrome, shell or input-method node is
// never eligible merely because it is geometrically inside the window.
fn collect(source: *Surface, x: i64, y: i64, depth: usize, layers: *[max_layers]Layer, used: *usize, complete: ?*bool) void {
    if (source.tree == null or used.* == layers.len) return;
    var nodes = wl.Iterator(Node, "link").init(&source.tree.*.children);
    while (nodes.next()) |node| {
        if (used.* == layers.len) break;
        if (node == &source.visual.buffer.*.node) {
            if (layerAt(source, x + node.x, y + node.y)) |layer| {
                layers[used.*] = layer;
                used.* += 1;
            } else if (complete) |ok| { ok.* = false; }
        } else if (node.type == c.REDIWM_NODE_TREE and node.enabled) {
            var children = wl.Iterator(Surface, "pending_link").init(&source.children);
            while (children.next()) |child| {
                if (child.tree == null or child.subsurface == null or child.parent != source or node != &child.tree.*.node) continue;
                // Do not descend through an unmapped parent.
                if (depth < geometry.max_depth and contentSize(child) != null) {
                    collect(child, x + node.x, y + node.y, depth + 1, layers, used, complete);
                } else if (complete) |ok| { ok.* = false; }
                break;
            }
        }
    }
}

fn find(server: *Server, id: u64) ?*Surface {
    if (id == 0) return null;
    var surfaces = wl.Surfaces.init(&server.surfaces);
    while (surfaces.next()) |s| if (s.map_id == id and role.presentAny(s)) return s;
    return null;
}

const Slot = struct {
    view: View = .{ .preview_layer = true },
    gone: c.struct_wl_listener = .{ .notify = sourceGone },
    source_serial: u64 = 0,
    clip: c.struct_rediwm_clip = .{},

    fn resetClip(self: *Slot) void {
        if (self.view.shell_clip == null) return;
        self.view.shell_clip = null;
        c.rediwm_buffer_set_sector_rect(self.view.buffer, null);
    }

    fn clear(self: *Slot) void {
        if (self.view.preview_source != null) {
            self.view.preview_source.*.preview_visible_outputs = 0;
            c.wl_list_remove(&self.gone.link);
            self.view.preview_source = null;
        }
        self.resetClip();
        self.source_serial = 0;
        if (self.view.mask) |mask| _ = c.pixman_image_unref(mask);
        self.view.mask = null;
        c.rediwm_node_set_enabled(&self.view.buffer.*.node, false);
        c.rediwm_buffer_set_image(self.view.buffer, null);
    }

    fn sourceGone(raw: [*c]c.struct_wl_listener, _: ?*anyopaque) callconv(.c) void {
        const listener: *c.struct_wl_listener = raw;
        const self: *Slot = @fieldParentPtr("gone", listener);
        if (comptime @hasDecl(c, "seat_init")) if (self.view.shell_clip != null) {
            const server = self.view.preview_source.*.server;
            if (server.*.seat != null) server.*.seat.*.switcher.circle_stale = true;
        };
        self.clear();
    }

    fn bind(self: *Slot, layer: Layer, at: geometry.Placement, x: i32, y: i32) bool {
        self.resetClip();
        const source = layer.source;
        const b = source.visual.buffer;
        const width = at.right - at.left;
        const height = at.bottom - at.top;
        // Pixman's software path maps local preview coordinates to the same
        // crop as GLES/Vulkan. The original image's transform is restored
        // after every preview draw.
        var mapping: c.pixman_f_transform_t = undefined;
        c.pixman_f_transform_init_scale(&mapping, at.crop.width / @as(f64, @floatFromInt(width)), at.crop.height / @as(f64, @floatFromInt(height)));
        mapping.m[0][2] = at.crop.x;
        mapping.m[1][2] = at.crop.y;
        if (c.pixman_transform_from_pixman_f_transform(&self.view.preview_matrix, &mapping) == 0) return false;
        if (self.view.preview_source != source) {
            self.clear();
            self.view.preview_source = source;
            c.wl_signal_add(&b.*.node.events.destroy, &self.gone);
        }
        const dst = self.view.buffer;
        if (dst.*.image != b.*.image) {
            c.rediwm_buffer_set_image(dst, b.*.image);
        } else if (self.source_serial != source.visual.image_serial) {
            c.rediwm_buffer_damage(dst, null);
        }
        self.source_serial = source.visual.image_serial;
        if (self.view.mask != source.visual.mask) {
            if (self.view.mask) |mask| _ = c.pixman_image_unref(mask);
            self.view.mask = if (source.visual.mask) |mask| c.pixman_image_ref(mask) else null;
        }
        c.rediwm_buffer_set_alpha_multiplier(dst, b.*.alpha_multiplier);
        c.rediwm_buffer_set_opacity(dst, b.*.opacity);
        c.rediwm_buffer_set_source(dst, .{ .x = at.crop.x, .y = at.crop.y, .width = at.crop.width, .height = at.crop.height });
        c.rediwm_buffer_set_dest_size(dst, width, height);
        c.rediwm_node_set_position(&dst.*.node, c.rediwm_node_coordinate(@as(i64, x) + at.left), c.rediwm_node_coordinate(@as(i64, y) + at.top));
        c.rediwm_node_set_enabled(&dst.*.node, true);
        c.rediwm_node_raise_to_top(&dst.*.node);
        return true;
    }
};

// The shell consumer must first validate its own lease (the switcher
// already verifies its active seat, workspace, layout and originating focus).
// Headless scene builds deliberately have only an opaque seat pointer.
pub fn allowed(server: *const Server, lease_valid: bool) bool {
    return lease_valid and server.failed == 0 and !server.capture_suspended and server.locker == null and server.guard_view == null and server.seat != null;
}

// Private disabled scene subtree. Its leaves retain applied images and
// destruction listeners, but can never appear as flat cards on the desktop.
pub const RetainedCard = struct {
    deck: Deck = .{},
    draws: [max_layers]c.struct_scene_draw = undefined,
    serials: [max_layers]u64 = undefined,

    pub fn bind(self: *RetainedCard, server: *Server, lease: bool, id: u64, width: i32, height: i32) bool {
        if (self.prepare(server, lease, id, width, height)) return true;
        self.deck.clear();
        return false;
    }

    fn prepare(self: *RetainedCard, server: *Server, lease: bool, id: u64, width: i32, height: i32) bool {
        if (!allowed(server, lease) or !server.seat.*.active or server.graphics == null) return false;
        const root = find(server, id) orelse return false;
        const size = contentSize(root) orelse return false;
        var layers: [max_layers]Layer = undefined;
        var used: usize = 0;
        var complete = true;
        collect(root, -@as(i64, root.visual.buffer.*.node.x), -@as(i64, root.visual.buffer.*.node.y), 0, &layers, &used, &complete);
        if (!complete or used == max_layers) return false;
        var next: usize = 0;
        var base = false;
        for (layers[0..used]) |layer| {
            const at = geometry.placement(size, layer.box, layer.crop, .{ .width = width, .height = height }) orelse return false;
            const item = self.deck.slot(server, next) orelse return false;
            self.deck.active = @max(self.deck.active, next + 1);
            if (!item.bind(layer, at, 0, 0)) return false;
            const view = &item.view;
            const b = view.buffer;
            view.item.kind = c.REDIWM_ITEM_BUFFER;
            view.item.enabled = true;
            view.item.scale = 1;
            c.rediwm_item_set_buffer(&view.item, b, b.*.opacity * b.*.alpha_multiplier);
            self.draws[next] = .{
                .view = view,
                .source = .{ .width = @floatFromInt(view.item.width), .height = @floatFromInt(view.item.height) },
                .target = .{ .x = at.left, .y = at.top, .width = at.right - at.left, .height = at.bottom - at.top },
            };
            self.serials[next] = item.source_serial;
            if (layer.source == root) base = true;
            next += 1;
        }
        if (!base) return false;
        self.deck.releaseFrom(next);
        self.deck.active = next;
        return true;
    }
};

pub const Deck = struct {
    // One disabled tree is pruned by the normal scene walker when closed.
    root: ?*c.struct_rediwm_tree = null,
    active: usize = 0,
    slots: [@max(max_cards, max_start_cards) * max_layers]?*Slot = @splat(null),

    fn slot(self: *Deck, server: *Server, index: usize) ?*Slot {
        if (self.slots[index]) |existing| return existing;
        const parent = self.root orelse blk: {
            const tree: *c.struct_rediwm_tree = c.rediwm_tree_create(&server.scene.*.tree) orelse return null;
            c.rediwm_node_set_enabled(&tree.node, false);
            self.root = tree;
            break :blk tree;
        };
        const result = alloc.create(Slot) catch return null;
        result.* = .{};
        result.view.buffer = c.rediwm_buffer_create_bound(parent, null, null) orelse {
            alloc.destroy(result);
            return null;
        };
        result.view.buffer.*.node.data = &result.view;
        c.rediwm_buffer_set_filter(result.view.buffer, c.REDIWM_FILTER_BILINEAR);
        c.rediwm_node_set_enabled(&result.view.buffer.*.node, false);
        self.slots[index] = result;
        return result;
    }

    fn releaseFrom(self: *Deck, first: usize) void {
        if (first < self.active) for (self.slots[first..self.active]) |maybe| {
            const item = maybe orelse break;
            item.clear();
        };
    }

    pub fn clear(self: *Deck) void {
        self.releaseFrom(0);
        self.active = 0;
        if (self.root) |root| c.rediwm_node_set_enabled(&root.node, false);
    }

    pub fn deinit(self: *Deck) void {
        self.clear();
        for (&self.slots) |*maybe| {
            const item = maybe.* orelse break;
            c.rediwm_node_destroy(&item.view.buffer.*.node);
            alloc.destroy(item);
            maybe.* = null;
        }
        if (self.root) |root| c.rediwm_node_destroy(&root.node);
        self.root = null;
    }

    // Call from the existing shell ordering pass after placing the backing
    // panel. None of these leaves own a refresh timer or request a frame.
    // Atomic from the shell's perspective. A failed import, missing base
    // layer or unsupported filter retires every leaf before linear redraw.
    pub fn syncPolar(self: *Deck, server: *Server, requests: []const Request) bool {
        // The headless scene has no seat, so no switcher either.
        if (comptime !@hasDecl(c, "seat_init")) return false;
        if (self.bindPolar(server, requests)) {
            server.seat.*.switcher.circle_stale = false;
            return true;
        }
        self.clear();
        return false;
    }

    fn bindPolar(self: *Deck, server: *Server, requests: []const Request) bool {
        if (!allowed(server, true) or server.graphics == null or requests.len == 0) return false;
        const ready = server.polar_ready orelse return false;
        var next: usize = 0;
        for (requests) |request| {
            const polar = request.polar orelse return false;
            const s = polar.sector;
            const root = find(server, request.id) orelse return false;
            const size = contentSize(root) orelse return false;
            const w: f32 = @floatFromInt(size.width);
            const h: f32 = @floatFromInt(size.height);
            var layers: [max_layers]Layer = undefined;
            var used: usize = 0;
            collect(root, -@as(i64, root.visual.buffer.*.node.x), -@as(i64, root.visual.buffer.*.node.y), 0, &layers, &used, null);
            if (used == max_layers) return false;
            const collapsed = s.arc.radii[0] == s.arc.radii[1];
            if (!collapsed and !c.rediwm_sector_validate(&s.arc)) return false;
            var base = false;
            for (layers[0..used]) |layer| {
                const at = geometry.placement(size, layer.box, layer.crop, size) orelse continue;
                if (layer.source == root) base = true;
                if (!ready(server, layer.source.visual.buffer.*.image)) return false;
                // Classic starts with a zero-width annulus. It owns neither
                // a draw nor a hit until the opening curve grows it.
                if (collapsed) continue;
                if (next == self.slots.len) return false;
                const slot_item = self.slot(server, next) orelse return false;
                const box = request.box;
                if (!slot_item.bind(layer, .{ .left = 0, .top = 0, .right = box.width, .bottom = box.height, .crop = at.crop }, box.x, box.y)) return false;
                next += 1;
                // Include newly acquired leaves in rollback on any later refusal.
                self.active = @max(self.active, next);
                slot_item.clip = @import("native_circle_clip.zig").resolve(s, box, polar.selected, @as(f64, w) / h);
                slot_item.view.shell_clip = &slot_item.clip;
                const part = [4]f32{ @as(f32, @floatFromInt(at.left)) / w, @as(f32, @floatFromInt(at.top)) / h, @as(f32, @floatFromInt(at.right - at.left)) / w, @as(f32, @floatFromInt(at.bottom - at.top)) / h };
                c.rediwm_buffer_set_sector_rect(slot_item.view.buffer, if (at.left == 0 and at.top == 0 and at.right == size.width and at.bottom == size.height) null else &part);
            }
            if (!base) return false;
        }
        self.releaseFrom(next);
        self.active = next;
        if (self.root) |tree| {
            c.rediwm_node_set_enabled(&tree.node, next != 0);
            if (next != 0) c.rediwm_node_raise_to_top(&tree.node);
        }
        return true;
    }
    pub fn sync(self: *Deck, server: *Server, lease_valid: bool, requests: []const Request) void {
        if (!allowed(server, lease_valid) or requests.len > @max(max_cards, max_start_cards)) return self.clear();
        var next: usize = 0;
        for (requests) |request| {
            const root = find(server, request.id) orelse continue;
            const size = contentSize(root) orelse continue;
            const fitted = geometry.fitWithin(@floatFromInt(size.width), @floatFromInt(size.height), request.box.width, request.box.height) orelse continue;
            const x = c.rediwm_node_coordinate(@as(i64, request.box.x) + @divTrunc(request.box.width - fitted.width, 2));
            const y = c.rediwm_node_coordinate(@as(i64, request.box.y) + @divTrunc(request.box.height - fitted.height, 2));
            var layers: [max_layers]Layer = undefined;
            var used: usize = 0;
            collect(root, -@as(i64, root.visual.buffer.*.node.x), -@as(i64, root.visual.buffer.*.node.y), 0, &layers, &used, null);
            const first = next;
            var failed = false;
            for (layers[0..used]) |layer| {
                var at = geometry.placement(size, layer.box, layer.crop, .{ .width = fitted.width, .height = fitted.height }) orelse continue;
                // Fit the entire window first. Crop each layer in panel space
                // so a partially visible neighbor never scales into the margin.
                if (request.linear_clip) |clip| {
                    const local = std.math.cast(i32, @as(i64, x) - clip.origin + at.left) orelse continue;
                    const placed = @import("switcher/linear_layout.zig").clipPlacement(at.crop, local, at.top, at.right - at.left, at.bottom - at.top, clip.width) orelse continue;
                    at.left += placed.x - local;
                    at.right = at.left + placed.width;
                    at.crop = placed.crop;
                }
                if (request.shown) |shown| {
                    at = geometry.clipped(at, .{
                        .x = std.math.cast(i32, @as(i64, shown.x) - x) orelse continue,
                        .y = std.math.cast(i32, @as(i64, shown.y) - y) orelse continue,
                        .width = shown.width,
                        .height = shown.height,
                    }) orelse continue;
                }
                const item = self.slot(server, next) orelse { failed = true; break; };
                if (!item.bind(layer, at, x, y)) { failed = true; break; }
                next += 1;
            }
            // A failed bind does not leave a partial window's content under
            // the next card. Retire its layers and retain the ordinary icon.
            if (failed) {
                for (self.slots[first..next]) |item| if (item) |slot_item| slot_item.clear();
                next = first;
            }
        }
        self.releaseFrom(next);
        self.active = next;
        if (self.root) |root| {
            c.rediwm_node_set_enabled(&root.node, next != 0);
            if (next != 0) c.rediwm_node_raise_to_top(&root.node);
        }
    }
};

test "preview protection gate rejects unavailable seat, revoked lease and capture fence" {
    var server: Server = .{};
    try std.testing.expect(!allowed(&server, true));
    var identity: u64 = 0;
    server.seat = @ptrCast(&identity); // never dereferenced by this gate
    try std.testing.expect(allowed(&server, true));
    try std.testing.expect(!allowed(&server, false));
    server.capture_suspended = true;
    try std.testing.expect(!allowed(&server, true));
}
