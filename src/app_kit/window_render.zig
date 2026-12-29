//! Frames for the app-kit window host (`window.zig`): the render that paints
//! only what changed (`frameDamage`) into a released buffer, the client-side
//! titlebar, and frame callbacks for App animations. Methods of `Host(App)`,
//! aliased there.
const std = @import("std");
const ui = @import("ui");
const wl = @import("wayland").client.wl;
const c = @import("c_gfx");
const shell_ui = ui.cairo;
const ui_theme = ui.theme;
const Raster = @import("raster_partition.zig").Partition;

pub fn Render(comptime Client: type) type {
    return struct {
        /// Asks for the next frame callback if an App animation wants one, or to
        /// pace its small repaints (`repaintPending`); the commit that follows
        /// carries the request.
        pub fn requestAnimationFrame(self: *Client) void {
            if (self.frame_callback != null) return;
            if (!Client.has_pending_repaint) {
                if (!Client.has_animation or !self.app.animating) return;
            }
            const callback = self.surface.frame() catch return;
            callback.setListener(*Client, frameDone, self);
            self.frame_callback = callback;
        }

        pub fn frameDone(callback: *wl.Callback, _: wl.Callback.Event, self: *Client) void {
            callback.destroy();
            self.frame_callback = null;
            if (Client.has_animation and self.app.animating) self.app.dirty = true;
        }

        pub fn wantsFrame(self: *const Client) bool {
            if (!self.configured or self.app.suspended or self.buffers.outstanding >= 2) return false;
            if (!self.app.dirty) {
                // A small repaint waits for the display, not the pointer.
                if (!Client.has_pending_repaint) return false;
                if (self.frame_callback != null or !self.app.repaintPending()) return false;
            }
            if (@hasDecl(@TypeOf(self.app.*), "holdFrame")) return !self.app.holdFrame();
            return true;
        }

        pub fn render(self: *Client) !void {
            self.updateCursor();
            if (!self.wantsFrame()) return;

            const tbh = self.titlebarHeight();
            const w = self.app.w;
            const h = self.app.h + tbh;
            const raster_scale: f64 = if (self.viewport != null) self.density else @floatFromInt(self.scale);
            const bw: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(w)) * raster_scale));
            const bh: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(h)) * raster_scale));
            const buffer = (try self.buffers.acquire(bw, bh)) orelse return;

            // What changed since the last commit, in surface coordinates.
            var damage = self.damage;
            if (Client.has_header_tabs and tbh == 0 and Client.header_tabs.install(self, null)) damage = .whole;
            if (Client.has_damage) {
                const app_damage = self.app.frameDamage();
                if (app_damage.full) damage = .whole else for (app_damage.slice()) |rect| damage.add(.{ .x = rect.x, .y = rect.y + tbh, .w = rect.w, .h = rect.h });
            } else damage = .whole;
            if (Client.has_header_tabs and self.app.takeHeaderDamage() and tbh > 0)
                damage.add(.{ .x = 0, .y = 0, .w = w, .h = tbh });
            if (damage.isEmpty()) {
                // Nothing to show, but an animation still waits for the display.
                if (Client.has_animation and self.app.animating and self.frame_callback == null) {
                    self.requestAnimationFrame();
                    self.surface.commit();
                }
                self.app.dirty = false;
                return;
            }
            // A recycled buffer also missed what was drawn into the other one.
            var repaint = damage;
            repaint.merge(&buffer.stale);
            // A checked receipt requires all header pixels, not a fragment
            // intersecting a recycled buffer's damage. Body-only damage
            // never repaints or replaces the receipt.
            var paint_header = tbh > 0;
            if (Client.has_header_tabs and tbh > 0) {
                paint_header = repaint.covers(w, h, 0.6) or touchesHeader(&repaint, tbh);
                if (paint_header) {
                    const header: ui.repaint.Rect = .{ .x = 0, .y = 0, .w = w, .h = tbh };
                    repaint.add(header);
                    // Stale-buffer repair is not new damage: propagating it
                    // to the other buffer would keep the header perpetually stale.
                    if (touchesHeader(&damage, tbh)) damage.add(header);
                }
            }

            const cr = c.cairo_create(buffer.image) orelse return error.CairoFailed;
            defer c.cairo_destroy(cr);

            const sx = @as(f64, @floatFromInt(bw)) / @as(f64, @floatFromInt(w));
            const raster = Raster.init(tbh, self.app.h, bh) orelse return error.CairoFailed;
            if (!repaint.covers(w, h, 0.6)) {
                // Whole device pixels, so the clip is a pixel region.
                for (repaint.slice()) |rect| {
                    if (raster.damageRect(w, bw, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h })) |px|
                        c.cairo_rectangle(cr, @floatFromInt(px.x), @floatFromInt(px.y), @floatFromInt(px.w), @floatFromInt(px.h));
                }
                c.cairo_clip(cr);
            }
            if (paint_header) {
                c.cairo_save(cr);
                // Each painter owns whole device rows. At a fractional
                // shared edge two SOURCE paints with partial antialias
                // coverage would leave a translucent seam, even if both
                // colors are opaque.
                c.cairo_rectangle(cr, 0, 0, @floatFromInt(bw), @floatFromInt(raster.seam));
                c.cairo_clip(cr);
                c.cairo_scale(cr, sx, raster.headerScale());
                const receipt = self.renderTitlebar(cr, w, tbh);
                c.cairo_restore(cr);
                if (Client.has_header_tabs and Client.header_tabs.targetsChanged(self, if (receipt) |*r| r else null))
                    damage.add(.{ .x = 0, .y = 0, .w = w, .h = tbh });
                if (Client.has_header_tabs and Client.header_tabs.install(self, receipt)) {
                    // The new content inset changes PTY rows and caret
                    // coordinates. Paint the complete new viewport in this
                    // same committed buffer, rather than leave stale rows.
                    _ = self.app.frameDamage();
                    c.cairo_reset_clip(cr);
                    damage = .whole;
                    if (Client.has_text_input) self.text_input.sync(tbh);
                }
            }

            c.cairo_save(cr);
            // Match the header's exact device edge, including for a painter
            // using cairo_paint or device-space layers. The body still sees
            // the same logical origin and dimensions.
            if (tbh > 0) {
                c.cairo_rectangle(cr, 0, @floatFromInt(raster.seam), @floatFromInt(bw), @floatFromInt(bh - raster.seam));
                c.cairo_clip(cr);
            }
            c.cairo_translate(cr, 0, @floatFromInt(raster.seam));
            c.cairo_scale(cr, sx, raster.bodyScale());
            self.app.render(cr);
            c.cairo_restore(cr);

            c.cairo_surface_flush(buffer.image);
            if (c.cairo_status(cr) != c.CAIRO_STATUS_SUCCESS or c.cairo_surface_status(buffer.image) != c.CAIRO_STATUS_SUCCESS) return error.CairoFailed;

            const buffer_scale: i32 = if (self.viewport != null) 1 else self.scale;
            if (self.applied_scale != buffer_scale) {
                self.surface.setBufferScale(buffer_scale);
                self.applied_scale = buffer_scale;
            }
            if (self.viewport) |viewport| viewport.setDestination(w, h);
            self.xdg_surface.setWindowGeometry(0, 0, w, h);
            self.buffers.painted(buffer, &damage);
            self.buffers.submit(buffer);
            self.surface.attach(buffer.wl_buffer, 0, 0);
            // The compositor must receive the same device region we painted,
            // not re-round a logical rectangle through a uniform transform.
            if (self.surface.getVersion() >= 4) {
                if (damage.full) {
                    self.surface.damageBuffer(0, 0, bw, bh);
                } else {
                    for (damage.slice()) |rect| {
                        if (raster.damageRect(w, bw, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h })) |px|
                            self.surface.damageBuffer(px.x, px.y, px.w, px.h);
                    }
                }
            } else if (damage.full or (tbh > 0 and self.viewport != null)) {
                // Legacy wl_surface cannot express buffer coordinates.
                // A full logical region conservatively covers the split.
                self.surface.damage(0, 0, w, h);
            } else for (damage.slice()) |rect| self.surface.damage(rect.x, rect.y, rect.w, rect.h);
            self.requestAnimationFrame();
            self.surface.commit();
            self.damage.clear();
            self.app.dirty = if (Client.has_header_tabs) self.app.header_dirty else false;
        }

        pub fn renderTitlebar(self: *Client, cr: *c.cairo_t, w: i32, h: i32) ?ui.tab_strip.Painted {
            // Replace, not blend: a translucent color would build up over the
            // frame this buffer still holds.
            c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
            shell_ui.setSource(cr, ui_theme.global.window_bg);
            c.cairo_rectangle(cr, 0, 0, @floatFromInt(w), @floatFromInt(h));
            c.cairo_fill(cr);
            c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
            const receipt = if (Client.has_header_tabs) Client.header_tabs.paint(self, cr) else null;
            if (receipt == null) {
                shell_ui.setSource(cr, ui_theme.global.window_fg);
                c.cairo_save(cr);
                c.cairo_rectangle(cr, 0, 0, @floatFromInt(@max(0, w - h)), @floatFromInt(h));
                c.cairo_clip(cr);
                shell_ui.drawText(cr, std.mem.span(self.app.getTitle()), 16, @as(f64, @floatFromInt(h)) / 2 + shell_ui.statusSize() / 3, shell_ui.statusSize(), true);
                c.cairo_restore(cr);
            }
            self.arrangeClose();
            if (shell_ui.Layer.begin(cr, .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) })) |value| {
                var layer = value;
                ui.paint.paint(&self.close_button, &layer.renderer);
                layer.finish();
            }
            return receipt;
        }
    };
}

fn touchesHeader(region: *const ui.repaint.Region, height: i32) bool {
    if (region.full) return true;
    for (region.slice()) |rect| if (rect.y < height and rect.y + rect.h > 0) return true;
    return false;
}
