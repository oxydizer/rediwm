const std = @import("std");
const kit = @import("app_kit");
const c = kit.c;
const ui = kit.ui;
const form = @import("../utility.zig");
const Panel = form.Panel;
const box = form.box;
const eq = form.eq;
const catalog = @import("catalog.zig");
const a = std.heap.c_allocator;
const tr = kit.i18n.tr;

const Face = opaque {};
extern fn redifonts_release(face: *Face) void;
extern fn redifonts_sample(face: *Face, text: [*]const u8, length: c_int) void;
extern fn redifonts_face(path: [*:0]const u8, index: c_int, bytes: ?[*]const u8, length: usize) ?*Face;
extern fn redifonts_shape(cr: *c.cairo_t, face: *Face, size: f64, start: c_int, length: c_int, x: f64, baseline: f64, draw: bool) f64;

const Specimen = struct {
    cr: *c.cairo_t,
    face: *Face,
    size: f64,
    sample: [*]const u8,
    fn width(context: *const anyopaque, text: []const u8) f64 {
        const self: *const Specimen = @ptrCast(@alignCast(context));
        return redifonts_shape(self.cr, self.face, self.size, @intCast(@intFromPtr(text.ptr) - @intFromPtr(self.sample)), @intCast(text.len), 0, 0, false);
    }
};

const Preview = struct {
    face: ?*Face = null,
    name: form.Text = .{},
    area: form.Rect = undefined,
    lines: ui.text_area.Layout = .{},

    fn clear(self: *Preview) void {
        if (self.face) |face| redifonts_release(face);
        self.face = null;
        self.lines.deinit(a);
        self.name.len = 0;
    }

    fn set(self: *Preview, face: ?*Face, family: []const u8, style: []const u8) !void {
        const loaded = face orelse return error.CannotPreviewFont;
        errdefer redifonts_release(loaded);
        var name: form.Text = .{};
        const label = std.fmt.bufPrint(&name.bytes, "{s}  ·  {s}", .{ family, style }) catch return error.InvalidFont;
        name.len = label.len;
        self.clear();
        self.face = loaded;
        self.name = name;
    }
};

pub const App = struct {
    pub const title = "RediFonts";

    pub fn explain(err: anyerror) []const u8 {
        return switch (err) {
            error.InvalidFont, error.InvalidCollection, error.UnsupportedFontType, error.CannotPreviewFont => tr("Choose a valid, scalable TTF, OTF, TTC, or OTC file."),
            error.InvalidFontName => tr("Choose a font with a valid filename."),
            error.InvalidFontSize => tr("Choose a regular font file of up to 64 MiB."),
            error.CannotOpenFont => tr("Could not open the font. Check the path and permissions."),
            error.DropOneFontAtATime => tr("Drop one font file at a time."),
            else => @errorName(err),
        };
    }

    pub const options: kit.window.Options = .{ .app_id = "rediwm-fonts", .default_width = 1010, .default_height = 710, .min_width = 730, .min_height = 520 };
    io: std.Io,
    env: std.process.Environ,
    library: catalog.Catalog,
    sample: form.Text = .{},
    search: form.Text = .{},
    path: form.Text = .{},
    candidate: ?catalog.Candidate = null,
    candidate_slot: usize = 0,
    comparison: [2]Preview = .{ .{}, .{} },
    selected: usize = 0,
    size: u32 = 32,
    start: usize = 0,
    page_size: usize = 0,
    matching: usize = 0,
    list_width: f32 = 0,

    pub fn init(init_data: std.process.Init) !App {
        var self = App{ .io = init_data.io, .env = init_data.minimal.environ, .library = try .init() };
        errdefer self.deinit();
        try self.sample.set("The quick brown fox jumps over the lazy dog. 0123456789");
        for (self.library.faces.items, 0..) |face, i| {
            if (i > 0 and eq(face.family, self.library.faces.items[0].family)) continue;
            self.pick(i) catch continue;
            if (self.selected == 1) break;
            self.selected = 1;
        }
        self.selected = 0;
        return self;
    }

    pub fn deinit(self: *App) void {
        self.discardCandidate();
        self.library.deinit();
        for (&self.comparison) |*preview| preview.clear();
    }

    fn pick(self: *App, i: usize) !void {
        const face = self.library.faces.items[i];
        try self.comparison[self.selected].set(redifonts_face(face.path, face.index, null, 0), face.family, face.style);
        // Replacing the staged specimen must also retire its Install action.
        if (self.candidate_slot == self.selected) self.discardCandidate();
    }

    fn discardCandidate(self: *App) void {
        if (self.candidate) |*file| file.deinit();
        self.candidate = null;
    }

    pub fn stage(self: *App, path: []const u8) !void {
        var file = try catalog.Candidate.init(self.io, path);
        errdefer file.deinit();
        if (path.len > self.path.bytes.len) return error.TextTooLong;
        try self.comparison[self.selected].set(redifonts_face(file.path, 0, file.data.ptr, file.data.len), file.family, file.style);
        try self.path.set(path);
        self.discardCandidate();
        self.candidate = file;
        self.candidate_slot = self.selected;
    }

    fn refresh(self: *App) !void {
        if (c.FcInitReinitialize() == 0) return error.FontRefreshFailed;
        const updated = try catalog.Catalog.init();
        self.library.deinit();
        self.library = updated;
        self.start = 0;
    }

    fn install(self: *App, panel: *Panel) !void {
        const file = if (self.candidate) |*candidate| candidate else return error.PreviewFirst;
        const path = file.install(self.io, self.env) catch |err| {
            if (err == error.PathAlreadyExists) return panel.message(tr("A font named {path} is already installed"), .{ .path = std.fs.path.basename(file.path) });
            return err;
        };
        defer a.free(path);
        self.search.set(file.family) catch {
            self.search.len = 0;
        };
        self.discardCandidate();
        self.path.len = 0;
        self.refresh() catch return panel.message(tr("Installed {path}. Refresh the list to see it."), .{ .path = path });
        panel.message(tr("Installed {path}"), .{ .path = path });
    }

    pub fn edit(self: *App, id: []const u8, value: []const u8) !void {
        if (eq(id, "search")) {
            try self.search.set(value);
            self.start = 0;
        } else if (eq(id, "sample")) {
            try self.sample.set(value);
        } else if (eq(id, "path")) {
            self.discardCandidate();
            try self.path.set(value);
        }
    }

    pub fn action(self: *App, panel: *Panel, id: []const u8) !void {
        if (form.indexOf(id, "face-")) |face_id| {
            for (self.library.faces.items, 0..) |face, i| {
                if (face.id() != face_id) continue;
                try self.pick(i);
                panel.message("{path}", .{ .path = face.path });
                break;
            }
        } else if (eq(id, "compare-a")) {
            self.selected = 0;
        } else if (eq(id, "compare-b")) {
            self.selected = 1;
        } else if (eq(id, "larger")) {
            self.size = @min(96, self.size + 2);
        } else if (eq(id, "smaller")) {
            self.size = @max(8, self.size - 2);
        } else if (eq(id, "previous")) {
            self.start -|= self.page_size;
        } else if (eq(id, "next")) {
            if (self.start + self.page_size < self.matching) self.start += self.page_size;
        } else if (eq(id, "refresh")) {
            try self.refresh();
            panel.message(tr("Refreshed the font list"), .{});
        } else if (eq(id, "preview")) {
            try self.stage(self.path.get());
            panel.message(tr("Previewing {path}"), .{ .path = self.path.get() });
        } else if (eq(id, "install")) try self.install(panel);
    }

    pub fn scroll(self: *App, x: f32, _: f32, dy: f64) bool {
        if (x > self.list_width) return false;
        if (dy < 0) self.start -|= 2 else self.start = @min(self.matching -| self.page_size, self.start + 2);
        return true;
    }

    pub fn dropTarget(_: *App, _: ?[]const u8) ?u64 {
        return 1;
    }

    pub fn receive(self: *App, panel: *Panel, _: u64, paths: []const []const u8) !void {
        if (paths.len != 1) return error.DropOneFontAtATime;
        try self.stage(paths[0]);
        panel.message(tr("Previewing {path}. Choose Install to keep it."), .{ .path = paths[0] });
    }

    pub fn layout(self: *App, panel: *Panel) void {
        const width = std.math.clamp(panel.w * 0.34, 240, 400);
        self.list_width = width;
        const x = width + 30;
        const right = panel.w - x - 18;
        panel.label(box(18, 10, width, 28), tr("Installed fonts"), .heading);
        panel.field(box(18, 46, width - 12, 36), "search", self.search.get(), tr("Filter by family or style"));
        const row_h = 37;
        self.page_size = @min(48, @as(usize, @intFromFloat(@max(1, @floor((panel.h - 180) / row_h)))));
        var matches: usize = 0;
        for (self.library.faces.items) |face| {
            if (!face.matches(self.search.get())) continue;
            if (matches >= self.start and matches < self.start + self.page_size) {
                const y: f32 = 94 + @as(f32, @floatFromInt(matches - self.start)) * row_h;
                panel.button(box(18, y, width - 12, 32), panel.fmt("face-{d}", .{face.id()}), panel.fmt("{s} · {s}", .{ face.family, face.style }), .{});
            }
            matches += 1;
        }
        self.matching = matches;
        if (matches == 0) panel.label(box(18, 94, width - 12, 32), tr("No matching fonts"), .detail);
        const nav_y = panel.h - 80;
        panel.button(box(18, nav_y, 50, 34), "previous", "‹", .{ .enabled = self.start > 0 });
        panel.label(box(78, nav_y, width - 130, 34), panel.fmt("{d}–{d} / {d}", .{ @min(self.start + 1, matches), @min(self.start + self.page_size, matches), matches }), .detail);
        panel.button(box(width - 44, nav_y, 50, 34), "next", "›", .{ .enabled = self.start + self.page_size < matches });

        panel.label(box(x, 10, right - 175, 28), tr("Type to compare"), .heading);
        panel.button(box(x + right - 158, 8, 42, 30), "smaller", "−", .{ .enabled = self.size > 8 });
        panel.label(box(x + right - 105, 8, 60, 30), panel.fmt("{d} px", .{self.size}), .body);
        panel.button(box(x + right - 42, 8, 42, 30), "larger", "+", .{ .enabled = self.size < 96 });
        panel.field(box(x, 46, right, 36), "sample", self.sample.get(), tr("Your sample text"));
        const section = (panel.h - 244) / 2;
        for (&self.comparison, 0..) |*preview, i| {
            const y = 94 + @as(f32, @floatFromInt(i)) * section;
            panel.button(box(x, y, 48, 32), if (i == 0) "compare-a" else "compare-b", if (i == 0) "A" else "B", .{ .primary = self.selected == i });
            panel.label(box(x + 60, y, right - 60, 32), if (preview.face == null) tr("Choose a font") else preview.name.get(), .heading);
            preview.area = box(x, y + 38, right, section - 44);
        }
        const bottom = panel.h - 147;
        if (self.candidate) |*file| {
            panel.label(box(x, bottom, right, 26), panel.translated(tr("Ready to install · {slot} · {family} · Faces · {count}"), .{ .slot = if (self.candidate_slot == 0) "A" else "B", .family = file.family, .count = file.count }), .body);
        } else panel.label(box(x, bottom, right, 26), tr("Drop a TTF, OTF, TTC, or OTC file to preview it"), .detail);
        panel.field(box(x, bottom + 28, right, 34), "path", self.path.get(), tr("Path to a font file"));
        panel.button(box(x, bottom + 70, 114, 34), "preview", tr("Preview"), .{ .enabled = self.path.len > 0 });
        panel.button(box(x + 122, bottom + 70, 124, 34), "install", tr("Install"), .{ .primary = true, .enabled = self.candidate != null });
        panel.button(box(x + right - 108, bottom + 70, 108, 34), "refresh", tr("Refresh"), .{});
    }

    pub fn paint(self: *App, _: *Panel, cr: *c.cairo_t) void {
        const text = self.sample.get();
        if (text.len == 0) return;
        const scale_bits: u32 = @bitCast(ui.cairo.scaleOf(cr));
        const revision = std.hash.Wyhash.hash(@as(u64, scale_bits) << 32 | self.size, text);
        for (&self.comparison) |*preview| {
            const face = preview.face orelse continue;
            const area = preview.area;
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            c.cairo_rectangle(cr, area.x, area.y, area.w, area.h);
            c.cairo_clip(cr);
            ui.cairo.setSource(cr, ui.theme.global.window_fg);
            const size: f64 = @floatFromInt(self.size);
            redifonts_sample(face, text.ptr, @intCast(text.len));
            const specimen = Specimen{ .sample = text.ptr, .cr = cr, .face = face, .size = size };
            preview.lines.update(a, text, @truncate(revision), area.w - 4, .{ .context = &specimen, .width = Specimen.width }) catch continue;
            const pitch = size * 1.22;
            const limit: usize = @intFromFloat(@max(1, @floor(area.h / pitch)));
            const lines = preview.lines.lines.items[0..@min(limit, preview.lines.lines.items.len)];
            const height = @as(f64, @floatFromInt(lines.len)) * pitch;
            var baseline = area.y + (area.h - height) / 2 + pitch / 2 + size * 0.30;
            for (lines) |range| {
                const line = text[range.start..range.end];
                if (redifonts_shape(cr, face, size, @intCast(range.start), @intCast(line.len), area.x + 2, baseline, true) < 0) {
                    ui.cairo.drawText(cr, tr("Preview unavailable"), area.x, baseline, ui.cairo.textSize(), false);
                    break;
                }
                baseline += pitch;
            }
        }
    }
};
