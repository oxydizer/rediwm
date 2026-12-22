//! Layered Paint document with an owned composite and bounded undo/redo.
//! The model has no window-system dependency and is movable by value.
const std = @import("std");
const layer = @import("layer.zig");
const history = @import("history.zig");

pub const Layer = layer.Layer;
pub const LayerId = layer.Id;
pub const Label = layer.Label;
pub const BlendMode = layer.BlendMode;
pub const Tool = enum { pencil, eraser };
pub const white: u32 = 0xffffffff;
pub const max_side: u32 = 4096;
pub const max_pixels: usize = 4096 * 1024;
pub const max_layers = history.max_layers;
pub const max_document_bytes = history.max_bytes;
const max_steps = history.max_steps;

const Point = struct { x: i32, y: i32 };
const Segment = struct { first: Point, last: Point };
const Stroke = struct {
    last: Point,
    color: u32,
    diameter: i32,
    opacity: u8,
    tool: Tool,
    changed: bool = false,
};

pub const Canvas = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    /// Premultiplied ARGB composite. Consumers render or export this buffer.
    /// Only the model writes it, except for initial PNG import via replaceFromPixels.
    pixels: []u32,
    /// Bottom to top. Clients read metadata; use layer methods to change it.
    layers: std.ArrayList(Layer) = .empty,
    active_layer_id: LayerId = 2,
    next_layer_id: LayerId = 3,
    /// Stable content identity, restored by undo/redo; selection is not an edit.
    state_id: u64 = 1,
    next_state_id: u64 = 2,
    brush_size: u8 = 1,
    brush_opacity: u8 = 255,
    undo_stack: history.History = .{},
    redo_stack: history.History = .{},
    pending: ?history.Snapshot = null,
    stroke: ?Stroke = null,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !Canvas {
        const count = try pixelCount(width, height);
        const background_label = try Label.init("Background");
        const active_label = try Label.init("Layer 1");
        const pixels = try allocator.alloc(u32, count);
        var self: Canvas = .{ .allocator = allocator, .width = width, .height = height, .pixels = pixels };
        errdefer self.deinit();
        try self.layers.ensureTotalCapacity(allocator, 2);
        const background = try allocator.alloc(u32, count);
        @memset(background, white);
        self.layers.appendAssumeCapacity(.{
            .id = 1,
            .name = background_label,
            .locked = true,
            .pixels = background,
        });
        const active = try allocator.alloc(u32, count);
        @memset(active, 0);
        self.layers.appendAssumeCapacity(.{ .id = 2, .name = active_label, .pixels = active });
        @memset(pixels, white);
        return self;
    }

    /// Copy validated layers into a new document with empty history.
    /// Layer IDs survive native project round trips and never alias a new layer.
    pub fn initFromLayers(allocator: std.mem.Allocator, width: u32, height: u32, layers: []const Layer, active_layer_id: LayerId) !Canvas {
        const count = try pixelCount(width, height);
        try validateLayerBudget(width, height, layers.len);
        var max_id: LayerId = 0;
        var active = false;
        for (layers, 0..) |entry, i| {
            if (entry.id == 0 or entry.id == std.math.maxInt(LayerId)) return error.InvalidLayerId;
            for (layers[0..i]) |prior| {
                if (prior.id == entry.id) return error.InvalidLayerId;
            }
            if (entry.id == active_layer_id) active = true;
            max_id = @max(max_id, entry.id);
            if (entry.name.len == 0 or entry.name.len > layer.max_name_bytes or
                std.mem.indexOfScalar(u8, entry.name.get(), 0) != null or
                !std.unicode.utf8ValidateSlice(entry.name.get())) return error.InvalidName;
            try validatePixels(entry.pixels, count);
        }
        if (!active) return error.InvalidLayerId;
        const pixels = try allocator.alloc(u32, count);
        var self: Canvas = .{
            .allocator = allocator,
            .width = width,
            .height = height,
            .pixels = pixels,
            .active_layer_id = active_layer_id,
            .next_layer_id = max_id + 1,
        };
        errdefer self.deinit();
        try self.layers.ensureTotalCapacity(allocator, layers.len);
        for (layers) |entry| {
            var copy = entry;
            copy.pixels = try allocator.dupe(u32, entry.pixels);
            self.layers.appendAssumeCapacity(copy);
        }
        self.recompose();
        return self;
    }

    pub fn deinit(self: *Canvas) void {
        if (self.pending) |snapshot| snapshot.deinit(self.allocator);
        self.undo_stack.clear(self.allocator);
        self.redo_stack.clear(self.allocator);
        for (self.layers.items) |entry| self.allocator.free(entry.pixels);
        self.layers.deinit(self.allocator);
        self.allocator.free(self.pixels);
        self.* = undefined;
    }

    /// Replace a fresh canvas with a single, transparent-capable imported layer.
    /// The source may alias pixels (e.g. Cairo's PNG initial import destination).
    pub fn replaceFromPixels(self: *Canvas, pixels: []const u32) !void {
        try validatePixels(pixels, self.pixels.len);
        const label = try Label.init("Image");
        const id = try self.allocateLayerId();
        const copy = try self.allocator.dupe(u32, pixels);
        errdefer self.allocator.free(copy);
        self.cancelEdit();
        for (self.layers.items) |entry| self.allocator.free(entry.pixels);
        self.layers.items.len = 0;
        // Every valid canvas already has storage for at least one layer.
        self.layers.appendAssumeCapacity(.{ .id = id, .name = label, .pixels = copy });
        self.active_layer_id = id;
        self.undo_stack.clear(self.allocator);
        self.redo_stack.clear(self.allocator);
        self.advanceState();
        self.recompose();
    }

    fn makeSnapshot(self: *const Canvas, label: Label) history.Snapshot {
        return .{
            .width = self.width,
            .height = self.height,
            .layers = self.layers,
            .active_layer_id = self.active_layer_id,
            .state_id = self.state_id,
            .label = label,
        };
    }

    fn capture(self: *const Canvas, label: []const u8) !history.Snapshot {
        return self.makeSnapshot(try Label.init(label)).clone(self.allocator);
    }

    fn advanceState(self: *Canvas) void {
        self.state_id = self.next_state_id;
        self.next_state_id += 1;
    }

    fn record(self: *Canvas, before: history.Snapshot) void {
        self.redo_stack.clear(self.allocator);
        self.undo_stack.push(self.allocator, before);
        self.advanceState();
    }

    fn layerIndex(self: *const Canvas, id: LayerId) ?usize {
        for (self.layers.items, 0..) |entry, index| {
            if (entry.id == id) return index;
        }
        return null;
    }

    pub fn layerById(self: *const Canvas, id: LayerId) ?*const Layer {
        const index = self.layerIndex(id) orelse return null;
        return &self.layers.items[index];
    }

    pub fn activeLayer(self: *const Canvas) *const Layer {
        return self.layerById(self.active_layer_id).?;
    }

    fn activeMutable(self: *Canvas) *Layer {
        return &self.layers.items[self.layerIndex(self.active_layer_id).?];
    }

    fn beginMutation(self: *Canvas) !void {
        self.endStroke();
        if (self.pending != null) return error.EditInProgress;
    }

    pub fn selectLayer(self: *Canvas, id: LayerId) !void {
        try self.beginMutation();
        if (self.layerIndex(id) == null) return error.InvalidLayerId;
        self.active_layer_id = id;
    }

    fn allocateLayerId(self: *Canvas) !LayerId {
        if (self.next_layer_id == std.math.maxInt(LayerId)) return error.LayerLimit;
        const id = self.next_layer_id;
        self.next_layer_id += 1;
        return id;
    }

    pub fn addLayer(self: *Canvas, name: []const u8) !LayerId {
        return self.addLayerWithPixels(name, null);
    }

    /// Import a sized, premultiplied raster as a new layer in one undo step.
    pub fn importLayer(self: *Canvas, name: []const u8, pixels: []const u32) !LayerId {
        try validatePixels(pixels, self.pixels.len);
        return self.addLayerWithPixels(name, pixels);
    }

    fn addLayerWithPixels(self: *Canvas, name: []const u8, source: ?[]const u32) !LayerId {
        try self.beginMutation();
        try validateLayerBudget(self.width, self.height, self.layers.items.len + 1);
        const label = try Label.init(name);
        const id = try self.allocateLayerId();
        const pixels = try self.allocator.alloc(u32, self.pixels.len);
        errdefer self.allocator.free(pixels);
        if (source) |data| @memcpy(pixels, data) else @memset(pixels, 0);
        try self.layers.ensureUnusedCapacity(self.allocator, 1);
        const before = try self.capture("Add layer");
        self.layers.insertAssumeCapacity(self.layerIndex(self.active_layer_id).? + 1, .{ .id = id, .name = label, .pixels = pixels });
        self.active_layer_id = id;
        self.record(before);
        self.recompose();
        return id;
    }

    pub fn duplicateLayer(self: *Canvas, id: LayerId) !LayerId {
        try self.beginMutation();
        const index = self.layerIndex(id) orelse return error.InvalidLayerId;
        try validateLayerBudget(self.width, self.height, self.layers.items.len + 1);
        var copy = self.layers.items[index];
        var name: [layer.max_name_bytes]u8 = undefined;
        const suffix = " copy";
        var prefix_len = @min(copy.label().len, name.len - suffix.len);
        while (!std.unicode.utf8ValidateSlice(copy.label()[0..prefix_len])) prefix_len -= 1;
        @memcpy(name[0..prefix_len], copy.label()[0..prefix_len]);
        @memcpy(name[prefix_len..][0..suffix.len], suffix);
        copy.name = try Label.init(name[0 .. prefix_len + suffix.len]);
        copy.id = try self.allocateLayerId();
        copy.pixels = try self.allocator.dupe(u32, copy.pixels);
        errdefer self.allocator.free(copy.pixels);
        try self.layers.ensureUnusedCapacity(self.allocator, 1);
        const before = try self.capture("Duplicate layer");
        self.layers.insertAssumeCapacity(index + 1, copy);
        self.active_layer_id = copy.id;
        self.record(before);
        self.recompose();
        return copy.id;
    }

    pub fn deleteLayer(self: *Canvas, id: LayerId) !void {
        try self.beginMutation();
        const index = self.layerIndex(id) orelse return error.InvalidLayerId;
        if (self.layers.items.len == 1) return error.LastLayer;
        if (self.layers.items[index].locked) return error.LayerNotEditable;
        const before = try self.capture("Delete layer");
        const removed = self.layers.orderedRemove(index);
        self.allocator.free(removed.pixels);
        if (self.active_layer_id == id) self.active_layer_id = self.layers.items[index -| 1].id;
        self.record(before);
        self.recompose();
    }

    pub fn moveLayer(self: *Canvas, id: LayerId, index: usize) !void {
        try self.beginMutation();
        const from = self.layerIndex(id) orelse return error.InvalidLayerId;
        if (index >= self.layers.items.len) return error.InvalidLayerIndex;
        if (from == index) return;
        const before = try self.capture("Reorder layer");
        const moved = self.layers.orderedRemove(from);
        self.layers.insertAssumeCapacity(index, moved);
        self.record(before);
        self.recompose();
    }

    pub fn setLayerName(self: *Canvas, id: LayerId, name: []const u8) !void {
        try self.beginMutation();
        const index = self.layerIndex(id) orelse return error.InvalidLayerId;
        if (std.mem.eql(u8, self.layers.items[index].label(), name)) return;
        const value = try Label.init(name);
        const before = try self.capture("Rename layer");
        self.layers.items[index].name = value;
        self.record(before);
    }

    pub fn setLayerVisible(self: *Canvas, id: LayerId, visible: bool) !void {
        try self.setLayerField(id, "visible", visible, "Layer visibility");
    }

    pub fn setLayerLocked(self: *Canvas, id: LayerId, locked: bool) !void {
        try self.setLayerField(id, "locked", locked, "Layer lock");
    }

    pub fn setLayerOpacity(self: *Canvas, id: LayerId, opacity: u8) !void {
        try self.setLayerField(id, "opacity", opacity, "Layer opacity");
    }

    pub fn setLayerBlendMode(self: *Canvas, id: LayerId, mode: BlendMode) !void {
        try self.setLayerField(id, "blend_mode", mode, "Layer blend mode");
    }

    fn setLayerField(self: *Canvas, id: LayerId, comptime field: []const u8, value: anytype, label: []const u8) !void {
        try self.beginMutation();
        const index = self.layerIndex(id) orelse return error.InvalidLayerId;
        if (@field(self.layers.items[index], field) == value) return;
        const before = try self.capture(label);
        @field(self.layers.items[index], field) = value;
        self.record(before);
        if (!std.mem.eql(u8, field, "locked")) self.recompose();
    }

    pub fn clearLayer(self: *Canvas, id: LayerId) !void {
        try self.beginMutation();
        const index = self.layerIndex(id) orelse return error.InvalidLayerId;
        const entry = &self.layers.items[index];
        if (!entry.editable()) return error.LayerNotEditable;
        for (entry.pixels) |pixel| {
            if (pixel != 0) {
                const before = try self.capture("Clear layer");
                @memset(entry.pixels, 0);
                self.record(before);
                self.recompose();
                return;
            }
        }
    }

    /// Flatten an adjacent pair into its lower layer. If a non-normal blend
    /// depends on the backdrop below the pair, a two-layer merge cannot retain
    /// its appearance; reject that operation instead of silently changing it.
    pub fn mergeDown(self: *Canvas, id: LayerId) !void {
        try self.beginMutation();
        const index = self.layerIndex(id) orelse return error.InvalidLayerId;
        if (index == 0) return error.NoLowerLayer;
        const upper = self.layers.items[index];
        const lower = &self.layers.items[index - 1];
        if (!upper.editable() or !lower.editable()) return error.LayerNotEditable;
        if (index > 1) {
            if (lower.blend_mode != .normal) return error.IncompatibleBlendModes;
            if (upper.blend_mode != .normal) {
                if (lower.opacity != 255) return error.IncompatibleBlendModes;
                for (lower.pixels) |pixel| {
                    if (layer.alpha(pixel) != 255) return error.IncompatibleBlendModes;
                }
            }
        }
        const before = try self.capture("Merge down");
        for (lower.pixels, upper.pixels) |*back, front| {
            back.* = layer.composite(layer.scale(back.*, lower.opacity), layer.scale(front, upper.opacity), upper.blend_mode);
        }
        lower.opacity = 255;
        lower.blend_mode = .normal;
        self.active_layer_id = lower.id;
        self.allocator.free(self.layers.orderedRemove(index).pixels);
        self.record(before);
        self.recompose();
    }

    /// Allocate undo storage before exposing mutable, premultiplied pixels.
    /// Clients must finish or cancel before another model operation.
    pub fn beginEdit(self: *Canvas, label: []const u8) ![]u32 {
        try self.beginMutation();
        if (!self.activeLayer().editable()) return error.LayerNotEditable;
        self.pending = try self.capture(label);
        return self.activeMutable().pixels;
    }

    fn beforeActive(self: *const Canvas) []const u32 {
        const snapshot = &self.pending.?;
        for (snapshot.layers.items) |entry| {
            if (entry.id == snapshot.active_layer_id) return entry.pixels;
        }
        unreachable;
    }

    /// Immutable active layer at transaction start; useful for brushes that
    /// apply opacity only once per stroke.
    pub fn editOriginal(self: *const Canvas) ?[]const u32 {
        return if (self.pending != null) self.beforeActive() else null;
    }

    /// Publish external brush edits during a gesture without recording history.
    pub fn refreshEdit(self: *Canvas) void {
        if (self.pending != null) self.recompose();
    }

    /// Record an atomic edit only if pixels changed. A no-op preserves redo.
    pub fn finishEdit(self: *Canvas) bool {
        const before = self.pending orelse return false;
        const changed = self.pendingChanged();
        self.pending = null;
        self.stroke = null;
        if (changed) {
            self.record(before);
            self.recompose();
        } else before.deinit(self.allocator);
        return changed;
    }

    /// Restore the active raster without allocating or creating a history step.
    pub fn cancelEdit(self: *Canvas) void {
        const before = self.pending orelse return;
        @memcpy(self.activeMutable().pixels, self.beforeActive());
        self.pending = null;
        self.stroke = null;
        before.deinit(self.allocator);
        self.recompose();
    }

    fn compositePixel(self: *const Canvas, i: usize, preview: ?[]const u32, opacity_override: ?u8) u32 {
        var out: u32 = 0;
        for (self.layers.items) |entry| {
            const active = entry.id == self.active_layer_id;
            const opacity = if (active) opacity_override orelse entry.opacity else entry.opacity;
            if (!entry.visible or opacity == 0) continue;
            const pixel = if (preview != null and active) preview.?[i] else entry.pixels[i];
            out = layer.composite(out, layer.scale(pixel, opacity), entry.blend_mode);
        }
        return out;
    }

    fn recompose(self: *Canvas) void {
        for (self.pixels, 0..) |*pixel, i| pixel.* = self.compositePixel(i, null, null);
    }

    /// Composite a tool preview without changing the model, history, or saved
    /// output. Both supplied buffers are premultiplied; they must not overlap.
    pub fn compositeWithActivePixels(self: *const Canvas, target: []u32, preview_pixels: []const u32) !void {
        try self.validateActivePreview(target, preview_pixels);
        for (target, 0..) |*pixel, i| pixel.* = self.compositePixel(i, preview_pixels, null);
    }

    fn validateActivePreview(self: *const Canvas, target: []u32, preview_pixels: []const u32) !void {
        if (target.len != self.pixels.len or preview_pixels.len != target.len) return error.InvalidPixelCount;
        if (!self.activeLayer().editable()) return error.LayerNotEditable;
        if (overlap(target, self.pixels) or overlap(target, preview_pixels)) return error.AliasedPreview;
        for (self.layers.items) |entry| {
            if (overlap(target, entry.pixels)) return error.AliasedPreview;
        }
    }

    /// Composite only the modified spans of an otherwise valid preview.
    pub fn compositeWithActiveDamage(self: *const Canvas, target: []u32, preview_pixels: []const u32, rows: []const @import("raster_tools.zig").RowSpan) !void {
        try self.validateActivePreview(target, preview_pixels);
        if (rows.len != self.height) return error.InvalidPixelCount;
        for (rows, 0..) |span, y| {
            if (span.left > span.right or span.right > self.width) return error.InvalidPixelCount;
            const offset = y * self.width;
            for (offset + span.left..offset + span.right) |i| target[i] = self.compositePixel(i, preview_pixels, null);
        }
    }

    /// Preview active layer opacity without recording an edit or changing the composite.
    pub fn compositeWithActiveOpacity(self: *const Canvas, target: []u32, opacity: u8) !void {
        if (target.len != self.pixels.len) return error.InvalidPixelCount;
        if (overlap(target, self.pixels)) return error.AliasedPreview;
        for (self.layers.items) |entry| if (overlap(target, entry.pixels)) return error.AliasedPreview;
        for (target, 0..) |*pixel, i| pixel.* = self.compositePixel(i, null, opacity);
    }

    pub fn sample(self: *const Canvas, x: i32, y: i32) ?u32 {
        const index = self.pixelIndex(x, y) orelse return null;
        return self.pixels[index];
    }

    /// Compatibility for v1 callers, which treated all input colors as opaque.
    pub fn beginStroke(self: *Canvas, x: i32, y: i32, tool: Tool, color: u32) !void {
        return self.beginStrokeRgba(x, y, tool, color | 0xff000000);
    }

    /// Draw a straight ARGB color on a premultiplied layer. Erasing uses
    /// destination-out; repeated dabs within one stroke apply opacity once.
    pub fn beginStrokeRgba(self: *Canvas, x: i32, y: i32, tool: Tool, color: u32) !void {
        _ = try self.beginEdit(if (tool == .eraser) "Eraser stroke" else "Pencil stroke");
        self.stroke = .{
            .last = .{ .x = x, .y = y },
            .color = layer.premultiply(color),
            .diameter = std.math.clamp(self.brush_size, 1, 64),
            .opacity = self.brush_opacity,
            .tool = tool,
        };
        self.dab(x, y);
    }

    pub fn extendStroke(self: *Canvas, x: i32, y: i32) void {
        const s = if (self.stroke) |*active| active else return;
        const previous = s.last;
        s.last = .{ .x = x, .y = y };
        const segment = clip(previous, s.last, @intCast(self.width), @intCast(self.height), @divTrunc(s.diameter, 2)) orelse return;
        self.line(segment);
    }

    pub fn endStroke(self: *Canvas) void {
        if (self.stroke != null) _ = self.finishEdit();
    }

    pub fn historyCount(self: *const Canvas) usize {
        return self.undo_stack.len;
    }

    pub fn historyLabel(self: *const Canvas, index: usize) ?[]const u8 {
        if (index >= self.historyCount()) return null;
        return self.undo_stack.snapshots[index].label.get();
    }

    pub fn redoCount(self: *const Canvas) usize {
        return self.redo_stack.len;
    }

    pub fn redoLabel(self: *const Canvas, index: usize) ?[]const u8 {
        if (index >= self.redoCount()) return null;
        return self.redo_stack.snapshots[self.redoCount() - 1 - index].label.get();
    }

    fn pendingChanged(self: *const Canvas) bool {
        if (self.stroke) |stroke| return stroke.changed;
        return self.pending != null and !std.mem.eql(u32, self.beforeActive(), self.activeLayer().pixels);
    }

    pub fn canUndo(self: *const Canvas) bool {
        return self.undo_stack.len > 0 or self.pendingChanged();
    }

    pub fn canRedo(self: *const Canvas) bool {
        return self.redo_stack.len > 0 and !self.pendingChanged();
    }

    fn restoreHistory(self: *Canvas, from: *history.History, to: *history.History) bool {
        const target = from.peek() orelse return false;
        // Allocate a differently sized composite before altering either history.
        const replacement = if (target.width != self.width or target.height != self.height)
            self.allocator.alloc(u32, @as(usize, target.width) * target.height) catch return false
        else
            self.pixels;
        const snapshot = from.pop().?;
        const current = self.makeSnapshot(snapshot.label);
        self.width = snapshot.width;
        self.height = snapshot.height;
        self.layers = snapshot.layers;
        self.active_layer_id = snapshot.active_layer_id;
        self.state_id = snapshot.state_id;
        if (replacement.ptr != self.pixels.ptr) {
            self.allocator.free(self.pixels);
            self.pixels = replacement;
        }
        to.push(self.allocator, current);
        while (from.bytes + to.bytes > history.max_bytes) from.evictOldest(self.allocator);
        self.recompose();
        return true;
    }

    pub fn undo(self: *Canvas) bool {
        _ = self.finishEdit();
        return self.restoreHistory(&self.undo_stack, &self.redo_stack);
    }

    pub fn redo(self: *Canvas) bool {
        _ = self.finishEdit();
        return self.restoreHistory(&self.redo_stack, &self.undo_stack);
    }

    fn pixelIndex(self: *const Canvas, x: i32, y: i32) ?usize {
        if (x < 0 or y < 0) return null;
        const ux: u32 = @intCast(x);
        const uy: u32 = @intCast(y);
        if (ux >= self.width or uy >= self.height) return null;
        return @as(usize, uy) * self.width + ux;
    }

    fn dab(self: *Canvas, x: i32, y: i32) void {
        const s = if (self.stroke) |active| active else return;
        const radius = @divTrunc(s.diameter, 2);
        if (s.opacity == 0 or x < -radius or y < -radius or
            x >= @as(i32, @intCast(self.width)) + radius or
            y >= @as(i32, @intCast(self.height)) + radius) return;

        const before = self.beforeActive();
        const pixels = self.activeMutable().pixels;
        const even: i32 = if (@rem(s.diameter, 2) == 0) 1 else 0;
        const low = -radius + even;
        const color = layer.scale(s.color, s.opacity);
        var dy = low;
        while (dy <= radius) : (dy += 1) {
            const iy = y + dy;
            if (iy < 0 or iy >= @as(i32, @intCast(self.height))) continue;
            const dy2 = 2 * dy - even;
            var dx = low;
            while (dx <= radius) : (dx += 1) {
                const dx2 = 2 * dx - even;
                if (dx2 * dx2 + dy2 * dy2 > s.diameter * s.diameter) continue;
                const i = self.pixelIndex(x + dx, iy) orelse continue;
                const pixel = if (s.tool == .eraser) layer.erase(before[i], s.opacity) else layer.composite(before[i], color, .normal);
                if (pixel == pixels[i]) continue;
                pixels[i] = pixel;
                self.stroke.?.changed = true;
                self.pixels[i] = self.compositePixel(i, null, null);
            }
        }
    }

    fn line(self: *Canvas, segment: Segment) void {
        var x = segment.first.x;
        var y = segment.first.y;
        const dx: i32 = @intCast(@abs(segment.last.x - x));
        const dy: i32 = -@as(i32, @intCast(@abs(segment.last.y - y)));
        const sx: i32 = if (x < segment.last.x) 1 else -1;
        const sy: i32 = if (y < segment.last.y) 1 else -1;
        var err = dx + dy;
        while (true) {
            self.dab(x, y);
            if (x == segment.last.x and y == segment.last.y) break;
            const twice = 2 * err;
            if (twice >= dy) {
                err += dy;
                x += sx;
            }
            if (twice <= dx) {
                err += dx;
                y += sy;
            }
        }
    }

    pub fn resize(self: *Canvas, width: u32, height: u32) !void {
        try self.transform(width, height, .extend, "Resize canvas");
    }

    pub fn resizeScaled(self: *Canvas, width: u32, height: u32) !void {
        try self.transform(width, height, .scale, "Scale image");
    }

    pub fn crop(self: *Canvas, x: i32, y: i32, width: u32, height: u32) !void {
        if (x < 0 or y < 0 or @as(u64, @intCast(x)) + width > self.width or @as(u64, @intCast(y)) + height > self.height)
            return error.InvalidCrop;
        try self.transform(width, height, .{ .crop = .{ .x = x, .y = y } }, "Crop image");
    }

    pub fn rotate90(self: *Canvas, clockwise: bool) !void {
        try self.transform(self.height, self.width, if (clockwise) .rotate_cw else .rotate_ccw, "Rotate image");
    }

    pub fn flipHorizontal(self: *Canvas) !void {
        try self.transform(self.width, self.height, .flip_horizontal, "Flip horizontally");
    }

    pub fn flipVertical(self: *Canvas) !void {
        try self.transform(self.width, self.height, .flip_vertical, "Flip vertically");
    }

    const Transform = union(enum) { extend, scale, crop: Point, rotate_cw, rotate_ccw, flip_horizontal, flip_vertical };

    /// All layers share document geometry. Resize/rotate/crop operates on the
    /// whole document, including locked layers, and is one atomic undo step.
    fn transform(self: *Canvas, width: u32, height: u32, operation: Transform, action: []const u8) !void {
        try self.beginMutation();
        const count = try pixelCount(width, height);
        try validateLayerBudget(width, height, self.layers.items.len);
        if ((operation == .extend or operation == .scale) and width == self.width and height == self.height) return;
        var next: std.ArrayList(Layer) = .empty;
        errdefer {
            for (next.items) |entry| self.allocator.free(entry.pixels);
            next.deinit(self.allocator);
        }
        try next.ensureTotalCapacity(self.allocator, self.layers.items.len);
        for (self.layers.items) |entry| {
            var copy = entry;
            copy.pixels = try self.allocator.alloc(u32, count);
            next.appendAssumeCapacity(copy);
            for (0..height) |y| {
                for (0..width) |x| {
                    const source: ?struct { x: usize, y: usize } = switch (operation) {
                        .extend => if (x < self.width and y < self.height) .{ .x = x, .y = y } else null,
                        .scale => .{ .x = x * self.width / width, .y = y * self.height / height },
                        .crop => |offset| .{ .x = x + @as(usize, @intCast(offset.x)), .y = y + @as(usize, @intCast(offset.y)) },
                        .rotate_cw => .{ .x = y, .y = self.height - 1 - x },
                        .rotate_ccw => .{ .x = self.width - 1 - y, .y = x },
                        .flip_horizontal => .{ .x = self.width - 1 - x, .y = y },
                        .flip_vertical => .{ .x = x, .y = self.height - 1 - y },
                    };
                    copy.pixels[y * width + x] = if (source) |point| entry.pixels[point.y * self.width + point.x] else 0;
                }
            }
        }
        if (width == self.width and height == self.height) {
            var equal = true;
            for (next.items, self.layers.items) |new, old| {
                if (!std.mem.eql(u32, new.pixels, old.pixels)) {
                    equal = false;
                    break;
                }
            }
            if (equal) {
                for (next.items) |entry| self.allocator.free(entry.pixels);
                next.deinit(self.allocator);
                return;
            }
        }
        const composite = try self.allocator.alloc(u32, count);
        errdefer self.allocator.free(composite);
        const before = self.makeSnapshot(try Label.init(action));
        self.allocator.free(self.pixels);
        self.width = width;
        self.height = height;
        self.pixels = composite;
        self.layers = next;
        self.record(before);
        self.recompose();
    }
};

pub fn pixelCount(width: u32, height: u32) !usize {
    if (width == 0 or height == 0 or width > max_side or height > max_side)
        return error.InvalidCanvasSize;
    const count = @as(usize, width) * height;
    if (count > max_pixels) return error.InvalidCanvasSize;
    return count;
}

fn validateLayerBudget(width: u32, height: u32, count: usize) !void {
    if (count == 0 or count > max_layers or history.rasterBytes(width, height, count) > max_document_bytes)
        return error.LayerLimit;
}

fn overlap(a: []const u32, b: []const u32) bool {
    const left = @intFromPtr(a.ptr);
    const right = @intFromPtr(b.ptr);
    return left < right + b.len * @sizeOf(u32) and right < left + a.len * @sizeOf(u32);
}

fn validatePixels(pixels: []const u32, count: usize) !void {
    if (pixels.len != count) return error.InvalidPixelCount;
    for (pixels) |pixel| {
        const a = layer.alpha(pixel);
        if ((pixel & 255) > a or ((pixel >> 8) & 255) > a or ((pixel >> 16) & 255) > a)
            return error.InvalidPremultipliedPixel;
    }
}
fn clipAxis(origin: f64, delta: f64, low: f64, high: f64, entry: *f64, exit: *f64) bool {
    if (delta == 0) return origin >= low and origin <= high;
    const a = (low - origin) / delta;
    const b = (high - origin) / delta;
    entry.* = @max(entry.*, @min(a, b));
    exit.* = @min(exit.*, @max(a, b));
    return entry.* <= exit.*;
}

fn clip(a: Point, b: Point, width: i32, height: i32, radius: i32) ?Segment {
    // Limit work for pointers outside the drawable area, including a brush
    // whose center is outside but whose edge still touches the canvas.
    const x: f64 = @floatFromInt(a.x);
    const y: f64 = @floatFromInt(a.y);
    const dx: f64 = @floatFromInt(@as(i64, b.x) - a.x);
    const dy: f64 = @floatFromInt(@as(i64, b.y) - a.y);
    const low: f64 = @floatFromInt(-radius);
    const max_x: f64 = @floatFromInt(width - 1 + radius);
    const max_y: f64 = @floatFromInt(height - 1 + radius);
    var entry: f64 = 0;
    var exit: f64 = 1;
    if (!clipAxis(x, dx, low, max_x, &entry, &exit) or
        !clipAxis(y, dy, low, max_y, &entry, &exit)) return null;
    return .{
        .first = .{
            .x = @intFromFloat(@round(std.math.clamp(x + entry * dx, low, max_x))),
            .y = @intFromFloat(@round(std.math.clamp(y + entry * dy, low, max_y))),
        },
        .last = .{
            .x = @intFromFloat(@round(std.math.clamp(x + exit * dx, low, max_x))),
            .y = @intFromFloat(@round(std.math.clamp(y + exit * dy, low, max_y))),
        },
    };
}

test {
    _ = @import("model_tests.zig");
}
