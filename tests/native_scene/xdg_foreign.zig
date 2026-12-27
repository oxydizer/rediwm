// The real request tables: a handle crosses versions, gives a window its
// parent, and every way to end it takes only that parent back.
const std = @import("std");
const c = @import("native_scene");
const f = @import("protocols.zig");
const expect = std.testing.expect;
const Surface = c.struct_surface;
const e = &f.entries;

const Fixture = struct {
    server: c.struct_server = .{},
    windows: [3]Surface = @splat(.{}),
    buffer: c.struct_rediwm_buffer = .{},
    scene: ?*c.struct_rediwm_scene = null,

    // Entries 1 to 3 are the windows, 4 the version 1 exporter, 5 the
    // version 2 importer.
    fn init(self: *Fixture) !void {
        f.globals = 0;
        f.errors = 0;
        f.posted = @splat(0);
        c.wl_list_init(&f.notifications);
        c.wl_list_init(&self.server.surfaces);
        c.wl_list_init(&self.server.popups);
        self.server.heads[0].box = .{ .width = 100, .height = 80 };
        self.scene = c.rediwm_scene_create(null, null);
        self.buffer.image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0).?;
        for (&self.windows, 1..) |*win, i| {
            win.server = &self.server;
            win.root = win;
            win.tree = c.rediwm_tree_create(&self.scene.?.tree);
            win.visual.buffer = &self.buffer;
            win.map_id = i;
            win.base = e[i].handle();
            win.role = win.base;
            win.top = win.base;
            e[i].data = win;
            c.wl_list_insert(&self.server.surfaces, &win.link);
        }
        try expect(c.init_xdg_foreign(&self.server) and f.globals == 4);
        f.bindings[0].?(null, null, 1, 4);
        f.bindings[3].?(null, null, 1, 5);
    }

    fn deinit(self: *Fixture) void {
        f.watch_string = null;
        c.rediwm_scene_destroy(self.scene);
        _ = c.pixman_image_unref(self.buffer.image);
        for (e[1..]) |*item| item.* = .{};
    }

    fn exportFirst(_: *Fixture, id: u32) void {
        f.watch_string = e[id].handle();
        e[4].requests(c.struct_zxdg_exporter_v1_interface).@"export".?(null, e[4].handle(), id, e[1].handle());
    }

    fn import(_: *Fixture, id: u32) void {
        e[5].requests(c.struct_zxdg_importer_v2_interface).import_toplevel.?(null, e[5].handle(), id, &f.last_string);
    }

    fn adopt(_: *Fixture, id: u32, window: usize) void {
        e[id].requests(c.struct_zxdg_imported_v2_interface).set_parent_of.?(null, e[id].handle(), e[window].handle());
    }

    /// The window's role ends.
    fn close(self: *Fixture, window: usize) void {
        if (window == 1) { // Only an exported window is watched.
            const link: *c.struct_wl_list = f.notifications.next;
            const listener: *c.struct_wl_listener = @fieldParentPtr("link", link);
            listener.notify.?(listener, null);
        }
        c.window_unparent(&self.windows[window - 1]);
        self.windows[window - 1].top = null;
    }
};

test "a foreign handle parents a window until the export ends" {
    var t: Fixture = .{};
    try t.init();
    defer t.deinit();
    const parent = &t.windows[0];
    const child = &t.windows[1];
    t.exportFirst(6);
    try expect(f.posted[6] == 1 and std.mem.indexOfScalar(u8, &f.last_string, 0) == 32);
    t.import(7);
    try expect(f.posted[7] == 0);
    t.adopt(7, 2);
    t.adopt(7, 2);
    try expect(child.owner == parent and f.errors == 0);
    // A cycle is refused, and leaves both as they were.
    t.adopt(7, 1);
    try expect(f.errors == 1 and f.last_error == c.XDG_TOPLEVEL_ERROR_INVALID_PARENT);
    try expect(parent.owner == null and child.owner == parent);

    c.wl_resource_destroy(e[6].handle());
    try expect(child.owner == null and f.posted[7] == 1);
    t.adopt(7, 2); // the client did not read the event yet
    try expect(child.owner == null and f.errors == 1);
    c.wl_resource_destroy(e[7].handle());
    t.import(8); // too late, and never valid again
    try expect(f.posted[8] == 1);
    try expect(c.wl_list_empty(&f.notifications) != 0);
}

test "only the import that gave the current parent takes it back" {
    var t: Fixture = .{};
    try t.init();
    defer t.deinit();
    const first = &t.windows[0];
    const child = &t.windows[1];
    const third = &t.windows[2];
    t.exportFirst(6);
    t.import(7);
    t.import(8);
    // Two imports of one window: the later one holds it.
    t.adopt(7, 2);
    t.adopt(8, 2);
    c.wl_resource_destroy(e[7].handle());
    try expect(child.owner == first);
    c.wl_resource_destroy(e[8].handle());
    try expect(child.owner == null);
    // Away and back again: the first import has no claim to the second time.
    t.import(7);
    t.adopt(7, 2);
    try expect(c.window_set_owner(child, third) and c.window_set_owner(child, first));
    c.wl_resource_destroy(e[7].handle());
    try expect(child.owner == first);
    // Nor to the same parent that the client then set itself.
    t.import(7);
    t.adopt(7, 2);
    c.window_parent(null, child.top, first.top);
    c.wl_resource_destroy(e[7].handle());
    try expect(child.owner == first and f.errors == 0);
    // A refused cycle changes nothing about who holds the child.
    t.import(7);
    t.adopt(7, 2);
    try expect(!c.window_set_owner(first, child) and !c.window_set_owner(child, child));
    c.wl_resource_destroy(e[7].handle());
    try expect(child.owner == null);
}

test "ending an import spares a parent the window chose since, and windows may close first" {
    var t: Fixture = .{};
    try t.init();
    defer t.deinit();
    t.exportFirst(6);
    t.import(7);
    t.adopt(7, 2);
    try expect(c.window_set_owner(&t.windows[1], &t.windows[2]));
    c.wl_resource_destroy(e[7].handle());
    try expect(t.windows[1].owner == &t.windows[2] and f.posted[7] == 0);

    // The child closes, then the exported window: its object stays inert.
    t.import(8);
    t.adopt(8, 2);
    try expect(t.windows[1].owner == &t.windows[0]);
    t.close(2);
    t.close(1);
    try expect(f.posted[8] == 1 and c.wl_list_empty(&f.notifications) != 0);
    c.wl_resource_destroy(e[8].handle());
    c.wl_resource_destroy(e[6].handle());
    t.exportFirst(9);
    try expect(f.errors == 1 and e[9].implementation == null);
}
