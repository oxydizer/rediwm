//! Rendering: shm buffers, the frame and the client-side titlebar.

const std = @import("std");
const ui_profile = @import("ui_profile.zig");
const c = @import("c.zig").api;
const app_mod = @import("app.zig");
const header = @import("header.zig");
const shell_ui = @import("ui").cairo;
const ui_theme = @import("ui").theme;
const a = std.heap.c_allocator;
const main = @import("main.zig");
const Buffer = main.Buffer;
const Client = @import("Client.zig");
const wl = @import("wayland").client.wl;

pub fn acquireBuffer(self: *Client, w: i32, h: i32) !*Buffer {
    var i: usize = 0;
    while (i < self.buffers.items.len) {
        const buffer = self.buffers.items[i];
        if (!buffer.busy and (buffer.w != w or buffer.h != h)) {
            _ = self.buffers.swapRemove(i);
            buffer.destroy();
        } else i += 1;
    }
    for (self.buffers.items) |buffer| {
        if (!buffer.busy) return buffer;
    }
    const buffer = try Buffer.create(self, w, h);
    errdefer buffer.destroy();
    try self.buffers.append(a, buffer);
    return buffer;
}

/// Device rows [y1, y2) one commit changed.
pub const RowBand = struct { y1: i32 = 0, y2: i32 = 0 };

const PixelRect = struct {
    x1: i32 = 0,
    y1: i32 = 0,
    x2: i32 = 0,
    y2: i32 = 0,
};

/// Brings a recycled `buffer` up to the last published image (`retained`):
/// only the rows committed since it was last painted, when they are still
/// in `self.bands`, else all of it.
fn refreshBuffer(self: *Client, buffer: *Buffer, bw: i32, bh: i32) void {
    const pixels: [*]u8 = @ptrCast(buffer.memory);
    const stride: usize = @intCast(bw * 4);
    if (buffer.seq == 0 or self.commit_seq - buffer.seq > self.bands.len) {
        @memcpy(pixels[0..buffer.len], self.retained.items);
        return;
    }
    var y1 = bh;
    var y2: i32 = 0;
    var seq = buffer.seq + 1;
    while (seq <= self.commit_seq) : (seq += 1) {
        const band = self.bands[seq % self.bands.len];
        y1 = @min(y1, band.y1);
        y2 = @max(y2, band.y2);
    }
    if (y2 <= y1) return;
    const from = @as(usize, @intCast(y1)) * stride;
    const to = @as(usize, @intCast(y2)) * stride;
    @memcpy(pixels[from..to], self.retained.items[from..to]);
}

fn frameDone(callback: *wl.Callback, _: wl.Callback.Event, self: *Client) void {
    callback.destroy();
    self.frame_callback = null;
}

const max_retired_tooltip_buffers = 2;

fn retireTooltipBuffer(self: *Client, buffer: *Buffer) bool {
    if (buffer.busy) {
        // Bound compositor-held memory. If full, retain the current buffer and
        // retry after a release rather than allocating another buffer.
        if (self.tooltip_retired.items.len >= max_retired_tooltip_buffers) return false;
        self.tooltip_retired.append(a, buffer) catch return false;
    } else {
        buffer.destroy();
    }
    return true;
}

fn filenameTooltipSignature(
    self: *Client,
    bounds: header.Rect,
    titlebar_height: i32,
    index: usize,
    name: []const u8,
) u64 {
    var signature = std.hash.Wyhash.hash(0, name);
    signature = std.hash.Wyhash.hash(signature, std.mem.asBytes(&bounds));
    signature = std.hash.Wyhash.hash(signature, std.mem.asBytes(&self.scale));
    signature = std.hash.Wyhash.hash(signature, std.mem.asBytes(&titlebar_height));
    signature = std.hash.Wyhash.hash(signature, std.mem.asBytes(&index));
    signature = std.hash.Wyhash.hash(signature, std.mem.asBytes(&ui_theme.global.app_toolbar));
    signature = std.hash.Wyhash.hash(signature, std.mem.asBytes(&ui_theme.global.app_divider));
    const text_size = shell_ui.textSize();
    signature = std.hash.Wyhash.hash(signature, std.mem.asBytes(&text_size));
    return std.hash.Wyhash.hash(signature, std.mem.asBytes(&ui_theme.global.window_fg));
}

fn syncFilenameTooltip(self: *Client, titlebar_height: i32) !bool {
    const surface = self.tooltip_surface orelse return false;
    // Reap buffers whose wl_buffer.release arrived since the previous frame.
    var i: usize = 0;
    while (i < self.tooltip_retired.items.len) {
        const buffer = self.tooltip_retired.items[i];
        if (buffer.busy) {
            i += 1;
        } else {
            _ = self.tooltip_retired.swapRemove(i);
            buffer.destroy();
        }
    }

    const rect = self.app.filename_tip_rect;
    if (rect == null) {
        const changed = self.tooltip_visible;
        if (self.tooltip_visible) {
            if (self.tooltip_effect) |effect| effect.setBlurRegion(null);
            surface.attach(null, 0, 0);
            surface.commit();
            self.tooltip_visible = false;
        }
        self.tooltip_signature_valid = false;
        if (self.tooltip_buffer) |buffer| {
            if (retireTooltipBuffer(self, buffer)) {
                self.tooltip_buffer = null;
                self.tooltip_pending = false;
            } else {
                self.tooltip_pending = true;
            }
        }
        return changed;
    }

    const bounds = rect.?;
    const index = self.app.filename_tip_index orelse return false;
    if (index >= self.app.items.items.len) return false;
    const name = self.app.items.items[index].text();
    const signature = filenameTooltipSignature(self, bounds, titlebar_height, index, name);
    // Parent-window repaints are common while a tooltip is stationary. Do not
    // redraw or reattach an identical busy buffer on every such frame.
    if (self.tooltip_visible and self.tooltip_signature_valid and self.tooltip_signature == signature) return false;

    const logical_w: i32 = @intFromFloat(@ceil(bounds.w));
    const logical_h: i32 = @intFromFloat(@ceil(bounds.h));
    const pixel_w = logical_w * self.scale;
    const pixel_h = logical_h * self.scale;

    var buffer = self.tooltip_buffer;
    if (buffer) |current| {
        if (current.busy or current.w != pixel_w or current.h != pixel_h) {
            if (!retireTooltipBuffer(self, current)) {
                // Under memory pressure, hide the stale tooltip and retain the
                // buffer here until release makes it safe to reuse.
                if (self.tooltip_visible) {
                    if (self.tooltip_effect) |effect| effect.setBlurRegion(null);
                    surface.attach(null, 0, 0);
                    surface.commit();
                    self.tooltip_visible = false;
                }
                self.tooltip_signature_valid = false;
                self.tooltip_pending = true;
                return true;
            }
            self.tooltip_buffer = null;
            buffer = null;
        }
    }
    if (buffer == null) {
        buffer = try Buffer.create(self, pixel_w, pixel_h);
        buffer.?.counts_frame = false;
        self.tooltip_buffer = buffer;
    }
    const image = buffer.?;
    const cr = c.cairo_create(image.image) orelse return error.CairoFailed;
    defer c.cairo_destroy(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_CLEAR);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
    c.cairo_scale(cr, @floatFromInt(self.scale), @floatFromInt(self.scale));
    self.app.renderFilenameTipSurface(cr);
    c.cairo_surface_flush(image.image);

    surface.setBufferScale(self.scale);
    self.tooltip_subsurface.?.setPosition(
        @intFromFloat(@floor(bounds.x)),
        @as(i32, @intFromFloat(@floor(bounds.y))) + titlebar_height,
    );
    surface.attach(image.wl_buffer, 0, 0);
    surface.damageBuffer(0, 0, image.w, image.h);
    if (self.tooltip_effect) |effect| {
        if (self.compositor.?.createRegion()) |region| {
            defer region.destroy();
            // Region coordinates are surface-local logical pixels.
            region.add(4, 0, logical_w - 8, 2);
            region.add(2, 2, logical_w - 4, 2);
            region.add(0, 4, logical_w, logical_h - 8);
            region.add(2, logical_h - 2, logical_w - 4, 2);
            region.add(4, logical_h - 4, logical_w - 8, 2);
            effect.setBlurRegion(region);
        } else |_| {
            // Blur is an enhancement: region allocation failure must not
            // prevent the filename tooltip itself from being committed.
            effect.setBlurRegion(null);
        }
    }
    surface.commit();
    image.busy = true;
    self.tooltip_visible = true;
    self.tooltip_signature = signature;
    self.tooltip_signature_valid = true;
    self.tooltip_pending = false;
    return true;
}

pub fn render(self: *Client) !void {
    _ = self.app.validatedMenuCount();
    if (!self.configured or !self.app.dirty or self.outstanding >= 2) return;
    const profile_started = ui_profile.start();
    defer ui_profile.finish(profile_started, "client_frame", self.app.items.items.len);

    // Partial repaints (hover, proximity glow, fades) follow the display,
    // not the pointer rate: wait for the last commit's frame callback.
    if ((self.app.paint_damage != null or self.app.progress_damage_count > 0) and
        self.frame_callback != null and !self.ack_uncommitted) return;

    const tbh = self.titlebarHeight();
    const w = self.app.w;
    const h = self.app.h + tbh;
    const bw = w * self.scale;
    const bh = h * self.scale;
    const buffer = try self.acquireBuffer(bw, bh);

    const retained_valid = self.retained.items.len == buffer.len and
        self.retained_w == bw and self.applied_scale == self.scale;
    const multi_partial = retained_valid and self.app.progress_damage_count > 0;
    const partial = retained_valid and self.app.paint_damage != null and !multi_partial;
    const max_progress_regions = 128;
    var progress_pixels: [max_progress_regions]PixelRect = undefined;
    var progress_pixel_count: usize = 0;
    var damage_regions: [max_progress_regions]header.Rect = undefined;
    var damage_region_count: usize = 0;
    // The rows this paint can change: the clip of a partial paint (rounded
    // out to device pixels like `clipDamage`), else everything. Outside
    // them the buffer already equals `retained`, so only these are compared
    // and copied back.
    var band: RowBand = .{ .y1 = 0, .y2 = bh };
    var cols: RowBand = .{ .y1 = 0, .y2 = bw }; // the same, for columns
    if (multi_partial) {
        const s: f64 = @floatFromInt(self.scale);
        band = .{ .y1 = bh, .y2 = 0 };

        for (self.app.progress_damage_regions[0..self.app.progress_damage_count]) |rect| {
            const top = (rect.y + @as(f64, @floatFromInt(tbh))) * s;
            const left = rect.x * s;
            const bottom = top + rect.h * s;
            const right = left + rect.w * s;
            const pixel = PixelRect{
                .x1 = @intFromFloat(std.math.clamp(@floor(left), 0, @as(f64, @floatFromInt(bw)))),
                .y1 = @intFromFloat(std.math.clamp(@floor(top), 0, @as(f64, @floatFromInt(bh)))),
                .x2 = @intFromFloat(std.math.clamp(@ceil(right), 0, @as(f64, @floatFromInt(bw)))),
                .y2 = @intFromFloat(std.math.clamp(@ceil(bottom), 0, @as(f64, @floatFromInt(bh)))),
            };
            if (pixel.x2 <= pixel.x1 or pixel.y2 <= pixel.y1) continue;

            progress_pixels[progress_pixel_count] = pixel;
            damage_regions[damage_region_count] = rect;
            progress_pixel_count += 1;
            damage_region_count += 1;
            band.y1 = @min(band.y1, pixel.y1);
            band.y2 = @max(band.y2, pixel.y2);
        }

        if (band.y2 <= band.y1) band = .{ .y1 = 0, .y2 = 0 };
        refreshBuffer(self, buffer, bw, bh);
        c.cairo_surface_mark_dirty(buffer.image);
    } else if (partial) {
        const damage = self.app.paint_damage.?;
        const s: f64 = @floatFromInt(self.scale);
        const top = (damage.y + @as(f64, @floatFromInt(tbh))) * s;
        const left = damage.x * s;
        band = .{
            .y1 = @intFromFloat(std.math.clamp(@floor(top), 0, @as(f64, @floatFromInt(bh)))),
            .y2 = @intFromFloat(std.math.clamp(@ceil(top + damage.h * s), 0, @as(f64, @floatFromInt(bh)))),
        };
        cols = .{
            .y1 = @intFromFloat(std.math.clamp(@floor(left), 0, @as(f64, @floatFromInt(bw)))),
            .y2 = @intFromFloat(std.math.clamp(@ceil(left + damage.w * s), 0, @as(f64, @floatFromInt(bw)))),
        };
        refreshBuffer(self, buffer, bw, bh);
        c.cairo_surface_mark_dirty(buffer.image);
    }
    const cr = c.cairo_create(buffer.image) orelse return error.CairoFailed;
    defer c.cairo_destroy(cr);

    c.cairo_scale(cr, @floatFromInt(self.scale), @floatFromInt(self.scale));
    if (multi_partial) {
        var clipped: [max_progress_regions]header.Rect = undefined;
        for (damage_regions[0..damage_region_count], 0..) |rect, i| {
            clipped[i] = rect;
            clipped[i].y += @floatFromInt(tbh);
        }
        app_mod.clipDamageRegions(cr, clipped[0..damage_region_count]);
    } else if (partial) {
        var rect = self.app.paint_damage.?;
        rect.y += @floatFromInt(tbh);
        app_mod.clipDamage(cr, rect);
    }

    if (tbh > 0) self.renderTitlebar(cr, w, tbh);

    c.cairo_save(cr);
    c.cairo_translate(cr, 0, @floatFromInt(tbh));
    // FIXME(progress-only rendering): Cairo clipping limits pixel writes, but
    // App.render() still traverses the full UI (including layout, visible-item
    // iteration, text measurement and sidebar rendering) for a tiny progress
    // update. Add a dedicated progress-only render path or cached static
    // layers, while preserving independent damage regions, retained-buffer
    // comparisons and the existing Wayland damage/commit behavior.
    self.app.render(cr);
    // Without wl_subcompositor, keep the tooltip as part of the main surface.
    // Glass is optional; the filename-help affordance must still work.
    if (self.tooltip_surface == null) {
        if (self.app.filename_tip_rect) |rect| {
            c.cairo_save(cr);
            c.cairo_translate(cr, rect.x, rect.y);
            self.app.renderFilenameTipSurface(cr);
            c.cairo_restore(cr);
        }
    }
    c.cairo_restore(cr);
    // Publish the tooltip as its own synchronized subsurface so the compositor
    // can blur the file listing behind it, not the desktop behind the window.
    const tooltip_parent_commit = try syncFilenameTooltip(self, tbh);

    c.cairo_surface_flush(buffer.image);

    const bytes: []const u8 = @as([*]const u8, @ptrCast(buffer.memory))[0..buffer.len];
    var x1 = bw;
    var y1 = bh;
    var x2: i32 = 0;
    var y2: i32 = 0;
    var changed_regions: [max_progress_regions]PixelRect = undefined;
    var changed_region_count: usize = 0;
    if (multi_partial) {
        const stride: usize = @intCast(bw * 4);
        for (progress_pixels[0..progress_pixel_count]) |region| {
            const col0: usize = @intCast(region.x1);
            const col1: usize = @intCast(region.x2);
            var rx1 = region.x2;
            var ry1 = region.y2;
            var rx2: i32 = 0;
            var ry2: i32 = 0;

            for (@intCast(region.y1)..@intCast(region.y2)) |row| {
                const offset = row * stride;
                const now: []const u32 = @alignCast(std.mem.bytesAsSlice(
                    u32,
                    bytes[offset + col0 * 4 .. offset + col1 * 4],
                ));
                const was: []const u32 = @alignCast(std.mem.bytesAsSlice(
                    u32,
                    self.retained.items[offset + col0 * 4 .. offset + col1 * 4],
                ));
                if (std.mem.eql(u32, now, was)) continue;

                ry1 = @min(ry1, @as(i32, @intCast(row)));
                ry2 = @as(i32, @intCast(row + 1));
                const left = std.mem.indexOfDiff(u32, now, was).?;
                var right = now.len;
                while (right > left and now[right - 1] == was[right - 1]) right -= 1;
                rx1 = @min(rx1, @as(i32, @intCast(col0 + left)));
                rx2 = @max(rx2, @as(i32, @intCast(col0 + right)));
            }

            if (rx2 <= rx1 or ry2 <= ry1) continue;
            changed_regions[changed_region_count] = .{
                .x1 = rx1,
                .y1 = ry1,
                .x2 = rx2,
                .y2 = ry2,
            };
            changed_region_count += 1;
            x1 = @min(x1, rx1);
            y1 = @min(y1, ry1);
            x2 = @max(x2, rx2);
            y2 = @max(y2, ry2);
        }
    } else if (self.retained.items.len != bytes.len or self.retained_w != bw or self.applied_scale != self.scale) {
        x1 = 0;
        y1 = 0;
        x2 = bw;
        y2 = bh;
    } else {
        // Compare against the last published image, never against this recycled buffer.
        const stride: usize = @intCast(bw * 4);
        const col0: usize = @intCast(cols.y1);
        const col1: usize = @intCast(cols.y2);
        for (@intCast(band.y1)..@intCast(band.y2)) |row| {
            const offset = row * stride;
            const now: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, bytes[offset + col0 * 4 .. offset + col1 * 4]));
            const was: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, self.retained.items[offset + col0 * 4 .. offset + col1 * 4]));
            if (std.mem.eql(u32, now, was)) continue;
            y1 = @min(y1, @as(i32, @intCast(row)));
            y2 = @as(i32, @intCast(row + 1));
            const left = std.mem.indexOfDiff(u32, now, was).?;
            var right = now.len;
            while (right > left and now[right - 1] == was[right - 1]) right -= 1;
            x1 = @min(x1, @as(i32, @intCast(col0 + left)));
            x2 = @max(x2, @as(i32, @intCast(col0 + right)));
        }
    }
    if (partial or multi_partial) {
        const stride: usize = @intCast(bw * 4);
        if (y2 > y1) {
            const from = @as(usize, @intCast(y1)) * stride;
            const to = @as(usize, @intCast(y2)) * stride;
            @memcpy(self.retained.items[from..to], bytes[from..to]);
        }
    } else {
        try self.retained.resize(a, bytes.len);
        @memcpy(self.retained.items, bytes);
    }
    self.retained_w = bw;
    if (self.applied_scale != self.scale) {
        self.surface.setBufferScale(self.scale);
        self.applied_scale = self.scale;
    }
    if (x2 > x1 and y2 > y1) {
        self.commit_seq += 1;
        self.bands[self.commit_seq % self.bands.len] = .{ .y1 = y1, .y2 = y2 };
        if (self.frame_callback == null) {
            if (self.surface.frame()) |callback| {
                callback.setListener(*Client, frameDone, self);
                self.frame_callback = callback;
            } else |_| {}
        }
        self.xdg_surface.setWindowGeometry(0, 0, w, h);
        self.surface.attach(buffer.wl_buffer, 0, 0);
        if (multi_partial) {
            for (changed_regions[0..changed_region_count]) |region| {
                self.surface.damageBuffer(
                    region.x1,
                    region.y1,
                    region.x2 - region.x1,
                    region.y2 - region.y1,
                );
            }
        } else {
            self.surface.damageBuffer(x1, y1, x2 - x1, y2 - y1);
        }
        self.surface.commit();
        buffer.busy = true;
        self.outstanding += 1;
    } else if (self.ack_uncommitted) {
        // Keep the attached buffer; the commit only applies the ack.
        self.xdg_surface.setWindowGeometry(0, 0, w, h);
        self.surface.commit();
    } else if (tooltip_parent_commit) {
        // Synchronized subsurface state (including blur regions) latches only
        // when the parent commits, even if its own pixels did not change.
        self.surface.commit();
    }
    // Committed or not, the buffer now holds exactly the published image.
    buffer.seq = self.commit_seq;
    self.ack_uncommitted = false;
    self.app.dirty = false;
    self.app.progress_damage_count = 0;
}

pub fn renderTitlebar(self: *Client, cr: *c.cairo_t, w: i32, h: i32) void {
    const w_f: f64 = @floatFromInt(w);
    const h_f: f64 = @floatFromInt(h);

    shell_ui.setSource(cr, ui_theme.global.window_bg);
    c.cairo_rectangle(cr, 0, 0, w_f, h_f);
    c.cairo_fill(cr);

    shell_ui.setSource(cr, ui_theme.global.app_divider);
    c.cairo_set_line_width(cr, 1);
    c.cairo_move_to(cr, 0, h_f - 0.5);
    c.cairo_line_to(cr, w_f, h_f - 0.5);
    c.cairo_stroke(cr);

    const title = std.mem.span(self.app.getTitle());
    shell_ui.setSource(cr, ui_theme.global.window_fg);
    const tw = app_mod.measureText(cr, title, 12, true);
    app_mod.drawText(cr, title, (w_f - tw) / 2.0, h_f / 2.0 + 4, 12, true);

    const close_w: f64 = @min(h_f, 32);
    const hovered = self.inside and self.pointer_y < h_f and self.pointer_x >= w_f - close_w;
    if (hovered) {
        shell_ui.setSource(cr, ui_theme.global.window_close_hover);
        c.cairo_rectangle(cr, w_f - close_w, 0, close_w, h_f);
        c.cairo_fill(cr);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
    } else {
        shell_ui.setSource(cr, ui_theme.global.window_dim);
    }
    const cx = w_f - close_w / 2.0;
    const cy = h_f / 2.0;
    c.cairo_set_line_width(cr, 1.5);
    c.cairo_move_to(cr, cx - 5, cy - 5);
    c.cairo_line_to(cr, cx + 5, cy + 5);
    c.cairo_move_to(cr, cx + 5, cy - 5);
    c.cairo_line_to(cr, cx - 5, cy + 5);
    c.cairo_stroke(cr);
}
