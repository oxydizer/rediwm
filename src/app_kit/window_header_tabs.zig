//! Client header tabs share the existing tab-strip painter, policy and stable
//! painted targets. A client-owned header never publishes private SSD tabs.
const ui = @import("ui");
const c = @import("c_gfx");
const Strip = ui.tab_strip;
const policy = ui.decoration_policy;
const left = policy.header_tabs_left;

pub fn HeaderTabs(comptime Client: type) type {
    return struct {
        fn width(self: *const Client) f64 {
            const controls_left: f64 = @floatFromInt(self.app.w - self.titlebarHeight());
            return policy.headerTabsWidth(self.app.w, controls_left);
        }

        fn wanted(self: *Client) bool {
            const app = self.app;
            if (policy.tabs(self.decoration_mode, self.tabs.strip != null, app.headerSelectedId() != 0, self.fullscreen) != .client_header or self.titlebarHeight() <= 0) return false;
            var list: [Strip.max_tabs]ui.client_tabs.Tab = undefined;
            app.header_strip.fitHeight(self.titlebarHeight());
            return app.header_strip.fits(width(self), app.headerTabList(&list), app.headerSelectedId());
        }

        pub fn paint(self: *Client, cr: *c.cairo_t) ?Strip.Painted {
            if (!wanted(self)) return null;
            var list: [Strip.max_tabs]ui.client_tabs.Tab = undefined;
            var receipt: Strip.Painted = undefined;
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            c.cairo_translate(cr, left, 0);
            return if (self.app.header_strip.paintRecorded(cr, width(self), self.app.headerTabList(&list), self.app.headerSelectedId(), .{ .icon = .more }, &receipt)) receipt else null;
        }

        fn live(self: *Client) ?*const Strip.Painted {
            const receipt = if (self.header_painted) |*r| r else return null;
            if (!wanted(self)) return null;
            var list: [Strip.max_tabs]ui.client_tabs.Tab = undefined;
            return if (receipt.matches(width(self), @floatFromInt(self.titlebarHeight()), self.app.headerTabList(&list), self.app.headerSelectedId())) receipt else null;
        }

        fn contains(self: *const Client, x: f64, y: f64) bool {
            const r = if (self.header_painted) |*receipt| receipt else return false;
            return x >= left and x < left + r.width and y >= 0 and y < r.height;
        }

        pub fn motion(self: *Client, point: ?[2]f64) void {
            const next = if (live(self)) |receipt| receipt.hoverKey(if (point) |p| .{ p[0] - left, p[1] } else null) else 0;
            if (next == self.app.header_strip.hover) return;
            self.app.header_strip.hover = next;
            self.invalidateTitlebar();
        }

        pub fn press(self: *Client, x: f64, y: f64) bool {
            if (!contains(self, x, y)) return false;
            const receipt = live(self) orelse return true;
            const action = receipt.press(x - left, y);
            if (action == .none) return false;
            self.app.headerAction(action);
            self.invalidateTitlebar();
            return true;
        }

        pub fn scroll(self: *Client, x: f64, y: f64, dy: f64) bool {
            if (!contains(self, x, y)) return false;
            const receipt = live(self) orelse return true;
            const action = receipt.scroll(dy);
            if (action != .none and !self.app.menu.isOpen()) {
                self.app.headerAction(action);
                self.invalidateTitlebar();
            }
            return true;
        }

        pub fn targetsChanged(self: *const Client, next: ?*const Strip.Painted) bool {
            const old = if (self.header_painted) |*r| r else return next != null;
            return if (next) |r| !old.sameTargets(r) else true;
        }

        // Returns whether moving the strip changed the content inset. The
        // host then paints the complete body using its new grid geometry.
        pub fn install(self: *Client, receipt: ?Strip.Painted) bool {
            const old = self.app.strip_in_titlebar;
            self.header_painted = receipt;
            self.app.setTitlebarTabs(self.serverTabs() or receipt != null, if (receipt) |r| r.width else 0);
            return old != self.app.strip_in_titlebar;
        }
    };
}
