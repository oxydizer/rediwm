//! Copied into the disposable compositor build only.
const std = @import("std");
const c = @import("c");
const wl = @import("wayland").server.wl;
const Server = @import("Server.zig");
const Output = @import("Output.zig");
const color = @import("color.zig");
const protocol = @import("ipc/protocol.zig");
const gpa = @import("main.zig").gpa;

const wlr = @import("wlroots");
const raster = @import("secret_service/prompt_raster_fixture.zig");
const Phase = enum { pattern, empty, masked, removed };
var current: Phase = .pattern;
const Owner = @import("secret_service/prompt_host_fixture.zig");
const Synthetic = @import("input/virtual.zig").SyntheticKeyboard;
var negative_device: ?*wlr.InputDevice = null;
var negative_owner: ?*Owner = null;
var refused_edges: usize = 0;
var refused_modifiers: usize = 0;

pub fn observeModifiers(device: *wlr.InputDevice) bool {
    if (negative_device != device) return false;
    refused_modifiers += 1;
    return true;
}

pub const Cause = enum { lock, deactivate, focus };
var observed: ?Cause = null;

// The same synchronous loss watcher as device loss and private pipe EOF.
// Never authorize a new prompt on resume or a later focus change.
fn lifecycle(context: *anyopaque, reason: @import("capture/prompt_fence.zig").Cause) void {
    const owner: *Owner = @ptrCast(@alignCast(context));
    if (owner.fence.owner != null or owner.fence.loss != reason) return fail(@src());
    owner.observer.cancel();
    owner.checkWiped() catch return fail(@src());
    observed = switch (reason) {
        .lock => .lock,
        .deactivate => .deactivate,
        .focus => .focus,
        .device, .end => null,
    };
}

const FocusPeer = struct {
    listener: wl.Listener(*wlr.Surface) = .init(created),
    surface: ?*wlr.Surface = null,

    fn created(listener: *wl.Listener(*wlr.Surface), surface: *wlr.Surface) void {
        const self: *FocusPeer = @fieldParentPtr("listener", listener);
        if (self.surface != null) return fail(@src());
        self.surface = surface;
    }

    fn takeFocus(server: *Server, owner: *Owner) !void {
        const sockets = try pair();
        defer _ = c.close(sockets[1]);
        const client = wl.Client.create(server.wl_server, sockets[0]) orelse return error.NoClient;
        var peer: FocusPeer = .{};
        server.compositor.events.new_surface.add(&peer.listener);
        defer peer.listener.link.remove();
        try send(sockets[1], &.{ 1, (12 << 16) | 1, 2 });
        try bind(sockets[1], client, server.compositor.global, "wl_compositor", 3);
        try send(sockets[1], &.{ 3, 12 << 16, 4 }); // create_surface, no buffer or role
        try server.wl_server.getEventLoop().dispatch(0);
        const surface = peer.surface orelse return error.NoSurface;
        const seat = server.input.seat;
        try check(@src(), seat.keyboard_state.focused_surface == null and observed == null and
            owner.modal.phase == .visible and owner.modal.password.len == 4);
        seat.keyboardEnter(surface, &.{}, null);
        try check(@src(), seat.keyboard_state.focused_surface == surface and observed == .focus);
        try owner.checkWiped();
        seat.keyboardClearFocus();
    }
};

fn exerciseLoss(server: *Server, owner: *Owner, cause: Cause) !void {
    const power = server.power orelse return error.NoPowerManager;
    const link = &power.link;
    try check(@src(), link.closing and link.conn == null and server.session == null and
        observed == null and owner.modal.phase == .visible and owner.modal.password.len == 4);
    switch (cause) {
        .lock => try check(@src(), !link.lock(link.context) and server.locker == null),
        .deactivate => {
            const sleep = link.sleep orelse return error.NoSleepCallback;
            sleep(link.context, true);
        },
        .focus => try FocusPeer.takeFocus(server, owner),
    }
    try check(@src(), observed == cause and link.conn == null and owner.observer.loss == null);
    try owner.checkWiped();
}

// A lifetime token only. This device never sends keys or grants authority.
var bound_device: ?*wlr.InputDevice = null;
var unrelated_device: ?*wlr.InputDevice = null;
var removed_bound = false;
var removed_unrelated = false;

pub fn fixtureKeyboardDestroyed(device: *wlr.InputDevice) void {
    if (device == unrelated_device) {
        unrelated_device = null;
        removed_unrelated = true;
    }
    if (device != bound_device) return;
    bound_device = null;
    const owner = negative_owner orelse return fail(@src());
    if (owner.fence.loss != .device) return fail(@src());
    owner.checkWiped() catch return fail(@src());
    removed_bound = true;
}

// Only the disposable server’s own synthetic IPC keyboard. No key data.
pub fn rejectFixtureKeyboard(device: *wlr.InputDevice) bool {
    if (negative_device != device) return false;
    const owner = negative_owner orelse {
        fail(@src());
        return true;
    };
    // Challenge the modal with a fixed marker, never the event contents.
    if (!owner.fence.blocked or owner.permit == null or
        owner.modal.key(owner.permit.?, .virtual_keyboard, .password, "x", 3))
    {
        fail(@src());
        return true;
    }
    refused_edges += 1;
    return true;
}

fn rejectPair(keyboard: *Synthetic, owner: *Owner) !void {
    const before_count = owner.modal.password.len;
    const before_edges = refused_edges;
    const before_modifiers = refused_modifiers;
    keyboard.sendShiftModifier(true);
    keyboard.sendShiftModifier(false);
    try check(@src(), refused_modifiers == before_modifiers + 2);
    keyboard.sendKey(1, 45, .pressed);
    keyboard.sendKey(2, 45, .released);
    try check(@src(), refused_edges == before_edges + 2 and owner.modal.password.len == before_count);
}

const Release = struct {
    gone: bool = false,
    source: usize = 0,
    wiped: bool = false,
    node: ?*@import("node.zig").Buffer = null,
    texture: usize = 0,
    owner: usize = 0,
    destroyed: bool = false,
    node_destroy: wl.Listener(void) = .init(nodeGone),
    listener: wl.Listener(void) = .init(notify),

    fn nodeGone(listener: *wl.Listener(void)) void {
        const self: *@This() = @fieldParentPtr("node_destroy", listener);
        self.node = null;
        listener.link.remove();
        if (!detaching) fail(@src());
    }

    fn notify(listener: *wl.Listener(void)) void {
        const self: *@This() = @fieldParentPtr("listener", listener);
        self.gone = true;
        snapshot("buffer-destroy");
        listener.link.remove();
    }
};
var releases: [2]Release = .{ .{}, .{} };

var detaching = false;

// The buffer destroy signal precedes the sensitive-storage wipe.
pub fn afterWipe(base: *wlr.Buffer, storage: []const u32) void {
    for (&releases) |*r| {
        if (r.source != @intFromPtr(base) or r.wiped) continue;
        if (!r.gone or storage.len != raster.side * raster.side or !std.mem.allEqual(u32, storage, 0))
            return fail(@src());
        r.wiped = true;
        snapshot("source-wiped");
        return;
    }
}

// Only the direct GLES ownership path is eligible. The callback runs
// after wlr_texture_destroy, with identities saved before destruction.
export fn classic_fixture_destroyed(node: usize, texture: usize) void {
    if (!detaching) return;
    for (&releases) |*r| {
        if (r.texture == 0 or r.texture != texture) continue;
        if (node != r.owner or r.destroyed) return fail(@src());
        r.destroyed = true;
        snapshot("texture-destroy");
        return;
    }
}

extern fn classic_fixture_finish(renderer: *anyopaque, expected: *wlr.Renderer) bool;

// Trusted, transient readback only in the disposable compositor. No file,
// IPC response or client buffer ever owns these bytes.
fn verifyBuffer(output: *Output, state: *wlr.Output.State, h: *Head) bool {
    if (!state.committed.buffer) return badBuffer(@src());
    const buffer = state.buffer orelse return badBuffer(@src());
    if (current == .pattern) return true;
    const texture = wlr.Texture.fromBuffer(output.server.renderer, buffer) orelse return badBuffer(@src());
    defer texture.destroy();
    var pixels: raster.Pixels = @splat(0);
    defer std.crypto.secureZero(u32, &pixels);
    const options: wlr.Texture.ReadPixelsOptions = .{
        .data = &pixels,
        .format = 0x34325241, // DRM_FORMAT_ARGB8888
        .stride = raster.side * 4,
        .dst_x = 0,
        .dst_y = 0,
        .src_box = .{ .x = 0, .y = 0, .width = raster.side, .height = raster.side },
    };
    if (!texture.readPixels(&options)) return badBuffer(@src());
    if (current == .empty) {
        var empty: raster.Pixels = undefined;
        raster.drawMask(@import("ui").sdf, &empty, "");
        return std.mem.eql(u32, &empty, &pixels) or badBuffer(@src());
    }
    if (!raster.matches(&pixels, current == .masked)) return badBuffer(@src());
    if (current == .removed) {
        h.clean_copy = pixels;
    } else {
        var expected: raster.Pixels = undefined;
        defer std.crypto.secureZero(u32, &expected);
        raster.draw(@import("ui").sdf, &expected, true);
        if (!std.mem.eql(u32, &expected, &pixels)) return badBuffer(@src());
    }
    return true;
}

fn badBuffer(comptime source: std.builtin.SourceLocation) bool {
    fail(source);
    return false;
}

const Head = struct {
    id: usize,
    seq: ?u32 = null,
    committed: bool = false,
    shown: bool = false,
    clean_copy: ?raster.Pixels = null,
};
var heads: [2]Head = undefined;
var armed = false;
var failed = false;
var worker_id: u64 = 0;
var worker_seen = false;
var rejected: usize = 0;

fn snapshot(label: []const u8) void {
    std.debug.print("fixture {s} phase={s} armed={} detached={} gone={},{} worker={} rejected={d} failed={}\n", .{
        label, @tagName(current), armed, detached, releases[0].gone, releases[1].gone, worker_seen, rejected, failed,
    });
    std.debug.print("fixture wiped={},{} detaching={} texture_gone={},{}\n", .{
        releases[0].wiped, releases[1].wiped, detaching, releases[0].destroyed, releases[1].destroyed,
    });
    if (armed) for (&heads) |*h| {
        std.debug.print("fixture head={d} seq={?d} committed={} shown={} clean={}\n", .{
            h.id, h.seq, h.committed, h.shown, h.clean_copy != null,
        });
    };
}

var detached = false;

fn fail(comptime source: std.builtin.SourceLocation) void {
    if (!failed) {
        std.debug.print("fixture failure {s}:{d} {s}\n", .{ source.file, source.line, source.fn_name });
        snapshot("first-failure");
    }
    failed = true;
}

fn check(comptime source: std.builtin.SourceLocation, ok: bool) !void {
    if (!ok) {
        fail(source);
        return error.FixtureInvariantFailed;
    }
}

fn head(output: *Output) ?*Head {
    if (!armed) return null;
    for (&heads) |*h| if (h.id == output.id) return h;
    fail(@src());
    return null;
}

// The headless backend may send present inside commit. Both the return
// value and the exact matching event are mandatory, in either order.
pub fn before(output: *Output, state: *wlr.Output.State) void {
    const h = head(output) orelse return;
    if (h.seq == null) {
        if (!verifyBuffer(output, state, h)) fail(@src());
        h.seq = output.wlr_output.commit_seq +% 1;
    }
}

pub fn after(output: *Output, success: bool) void {
    const h = head(output) orelse return;
    if (h.committed) return;
    if (!success or h.seq != output.wlr_output.commit_seq) fail(@src());
    h.committed = true;
}

pub fn present(output: *Output, seq: u32, success: bool) void {
    const h = head(output) orelse return;
    if (h.seq != seq) return;
    if (!success) fail(@src());
    h.shown = success;
}

pub fn raw(result: @import("screenshot/worker.zig").Result) void {
    if (worker_id != 0 and result.job_id == worker_id) {
        if (result.data == null or result.err_msg != null or worker_seen) fail(@src());
        worker_seen = true;
    }
}

pub fn published(result: @import("screenshot/worker.zig").Result) void {
    if (worker_id == 0) return;
    if (result.data != null or result.png != null or result.path != null or
        !std.mem.eql(u8, result.err_msg orelse "", "AuthenticationActive")) fail(@src());
    rejected += 1;
}

fn denied(response: protocol.Response) !void {
    try check(@src(), response == .err and std.mem.eql(u8, response.err, "AuthenticationActive"));
}

fn probe(server: *Server) !void {
    try check(@src(), server.prompt_capture.blocked and server.locker == null and server.polkit_dialog == null);
    try denied(try server.screenshot_mgr.?.queueRequest(.{}, gpa, 1, null, false));
    try denied(try @import("ipc/handlers.zig").handleRequest(server, null, .get_state, gpa, null));
    try denied(server.shell.client_inspection.submit(null, null, 1, 0, 1, 100));
    @import("capture/recording.zig").toggle(server);
    try server.screenshot_selector.open(server);
    try check(@src(), server.screenshot_selector.tree == null and server.recording.client == null and server.recording.child == null);
    try check(@src(), server.taskbar_preview == null and server.preview_hover.pending == null);
    try check(@src(), server.capture_mgr.?.activeCount() == 0 and server.shell.client_inspection.pending.items.len == 0);
    try check(@src(), server.screenshot_mgr.?.pending_jobs.items.len == 0 and !failed);
}

fn phase(server: *Server, label: Phase) !void {
    current = label;
    for (&heads) |*h| h.* = .{ .id = h.id };
    armed = true;
    defer armed = false;
    snapshot("begin");
    server.scheduleFrames();
    while (true) {
        try server.wl_server.getEventLoop().dispatch(-1);
        try probe(server);
        try check(@src(), server.outputs.length() == heads.len);
        var it = server.outputs.iterator(.forward);
        var complete = true;
        while (it.next()) |output| {
            const h = head(output) orelse return error.TopologyChanged;
            try check(@src(), output.isAvailable());
            complete = complete and h.shown and h.committed;
        }
        if (complete and server.screenshot_mgr.?.worker_pool.outstanding == 0) break;
    }
    for (&heads) |*h| std.debug.print("fixture {s} output={d} commit={d}\n", .{ @tagName(label), h.id, h.seq.? });
}

fn pair() ![2]c_int {
    var sockets: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sockets) != 0) return error.SocketFailed;
    return sockets;
}

fn send(fd: c_int, words: []const u32) !void {
    const bytes = std.mem.sliceAsBytes(words);
    if (c.write(fd, bytes.ptr, bytes.len) != bytes.len) return error.ShortWrite;
}

fn bind(fd: c_int, client: *wl.Client, global: *wl.Global, comptime interface: []const u8, id: u32) !void {
    const n = (interface.len + 4) / 4;
    var message: [6 + n]u32 = @splat(0);
    message[0] = 2; // wl_registry.bind
    message[1] = @sizeOf(@TypeOf(message)) << 16;
    message[2] = global.getName(client);
    try check(@src(), message[2] != 0);
    message[3] = interface.len + 1;
    @memcpy(std.mem.sliceAsBytes(message[4..][0..n])[0..interface.len], interface);
    message[4 + n] = 1;
    message[5 + n] = id;
    try send(fd, &message);
}

// A real v1 pending frame without a destination buffer. No copy or export.
fn pendingFrame(server: *Server, output: *Output) !c_int {
    const sockets = try pair();
    errdefer _ = c.close(sockets[1]);
    const client = wl.Client.create(server.wl_server, sockets[0]) orelse return error.NoClient;
    try send(sockets[1], &.{ 1, (12 << 16) | 1, 2 }); // get_registry
    try bind(sockets[1], client, output.wlr_output.global.?, "wl_output", 3);
    try bind(sockets[1], client, server.capture_mgr.?.screencopy.global, "zwlr_screencopy_manager_v1", 4);
    try send(sockets[1], &.{ 4, 20 << 16, 5, 0, 3 }); // capture_output
    try server.wl_server.getEventLoop().dispatch(0);
    try check(@src(), !server.capture_mgr.?.screencopy.frames.empty());
    return sockets[1];
}

pub fn run(server: *Server) !void {
    try check(@src(), server.session == null and server.outputs.length() == 2 and !server.prompt_capture.blocked);
    const output = server.getDefaultOutput() orelse return error.NoOutput;
    const ipc = server.ipc orelse return error.NoIpc;
    const mgr = server.screenshot_mgr orelse return error.NoScreenshots;
    if (server.capture_mgr == null) return error.NoCapture;
    const peer = try pendingFrame(server, output);
    defer _ = c.close(peer);
    const sockets = try pair();
    defer _ = c.close(sockets[1]);
    const client = try @import("ipc/server.zig").Client.create(ipc, sockets[0], null);
    const recorder = try pair();
    defer _ = c.close(recorder[1]);
    const endpoint = wl.Client.create(server.wl_server, recorder[0]) orelse return error.NoRecorder;
    server.recording.client = endpoint;
    endpoint.addDestroyListener(&server.recording.client_destroy);
    try check(@src(), server.preview_hover.enter(.{ .output_id = output.id, .window_id = 1 }, 0, false) == .wait);
    try check(@src(), (try ipc.wait_mgr.registerFrame(client.id, null, null, 10000)) == .ok);
    try check(@src(), (try mgr.queueRequest(.{}, gpa, client.id, null, false)) == .ok);
    worker_id = try server.prompt_capture.admitScreenshot();
    const a = mgr.allocator;
    try mgr.worker_pool.enqueue(.{
        .job_id = worker_id,
        .client_id = client.id,
        .width = 2,
        .height = 2,
        .output_name = try a.dupe(u8, "PRIVATE"),
        .capture_mode = try a.dupe(u8, "output"),
        .frame_seq = 1,
        .path = null,
        .pixels = try a.dupe(u32, &.{ 0xffab13ef, 0xff033dc9, 0xff033dc9, 0xffab13ef }),
    });
    try check(@src(), mgr.pending_jobs.items.len == 1 and mgr.worker_pool.outstanding == 1);
    try check(@src(), server.inhibitPromptCapture() and !server.inhibitPromptCapture());
    try check(@src(), ipc.wait_mgr.clientCount(client.id) == 0 and rejected == 1);
    try probe(server);

    const tree = try server.overlay_tree.createSceneTree();
    var outputs = server.outputs.iterator(.forward);
    for (&heads) |*h| {
        const out = outputs.next() orelse return error.NoOutput;
        h.* = .{ .id = out.id };
        const box = out.cached_box;
        try check(@src(), box.width >= 64 and box.height >= 64);
        for (0..4) |i| {
            const ink = if (i == 0 or i == 3) (comptime color.Straight.hex("#ab13ef")) else (comptime color.Straight.hex("#033dc9"));
            const tile = try color.createRect(tree, 32, 32, ink.premultiply());
            tile.node.setPosition(box.x + @as(i32, @intCast(i % 2)) * 32, box.y + @as(i32, @intCast(i / 2)) * 32);
            try check(@src(), tile.node.visible());
        }
    }
    try phase(server, .pattern);
    try check(@src(), worker_seen and rejected == 2 and !failed);
    tree.node.destroy();
    const backing = try server.overlay_tree.createSceneTree();
    defer backing.node.destroy();
    var owner = try Owner.init(server.wl_server.getEventLoop(), &server.prompt_capture, .{ heads[0].id, heads[1].id });
    defer owner.deinit();
    const claim = try owner.arm();
    const virtual = server.virtual_input orelse return error.NoSyntheticKeyboard;
    try check(@src(), virtual.active_sequence == null);
    const keyboard = virtual.keyboard;
    negative_owner = &owner;
    defer negative_owner = null;
    negative_device = &keyboard.wlr_kbd.base;
    defer negative_device = null;
    const requested = server.environ.getPosix("REDIWM_PRIVATE_LIFECYCLE");
    const cause: ?Cause = if (requested) |name| std.meta.stringToEnum(Cause, name) orelse return error.UnknownLoss else null;
    const seat_loss = server.environ.getPosix("REDIWM_PRIVATE_SEAT_LOSS") != null;
    if (seat_loss and cause != null) return error.MixedCases;
    var token: ?*Synthetic = null;
    defer {
        bound_device = null;
        if (token) |remaining| remaining.destroy();
    }
    if (seat_loss) {
        token = try Synthetic.create(server, gpa);
        bound_device = &token.?.wlr_kbd.base;
    }
    try check(@src(), server.prompt_capture.watch(.{
        .context = &owner,
        .cancel = lifecycle,
        .device = if (bound_device) |device| device else null,
    }));
    // Drop the borrowed pointer before owner deinit on every exit.
    defer server.prompt_capture.lose(.end);
    var roster = server.input.keyboards.iterator(.forward);
    var checked = false;
    while (roster.next()) |entry| {
        if (entry.device != &keyboard.wlr_kbd.base) continue;
        try check(@src(), !entry.promptCandidate(&owner, "seat0"));
        checked = true;
    }
    try check(@src(), checked);
    const field = try server.overlay_tree.createSceneTree();
    var initial = server.outputs.iterator(.forward);
    for (&heads) |*h| {
        const out = initial.next() orelse return error.NoOutput;
        try check(@src(), out.id == h.id);
        const blank = try @import("panel_buffer.zig").PanelBuffer.createUnpooled(raster.side, raster.side, 1);
        defer blank.base.drop();
        blank.sensitive = true;
        raster.drawMask(@import("ui").sdf, blank.pixels, "");
        const node = try field.createSceneBuffer(&blank.base);
        node.node.setPosition(out.cached_box.x, out.cached_box.y);
    }
    try rejectPair(keyboard, &owner);
    try phase(server, .empty);
    for (&heads) |*h| try owner.emptyPresented(h.id);
    const glyphs = try owner.enter(claim);
    try rejectPair(keyboard, &owner);
    field.node.destroy();
    const prompt = try server.overlay_tree.createSceneTree();
    var targets = server.outputs.iterator(.forward);
    for (&releases, heads) |*release, h| {
        const out = targets.next() orelse return error.NoOutput;
        try check(@src(), out.id == h.id);
        const box = out.cached_box;
        const black = try color.createRect(backing, raster.side, raster.side, (comptime color.Straight.hex("#000000")).premultiply());
        black.node.setPosition(box.x, box.y);
        const panel = try @import("panel_buffer.zig").PanelBuffer.createUnpooled(raster.side, raster.side, 1);
        defer panel.base.drop();
        panel.sensitive = true;
        release.source = @intFromPtr(&panel.base);
        panel.base.events.destroy.add(&release.listener);
        raster.drawMask(@import("ui").sdf, panel.pixels, glyphs);
        const node = try prompt.createSceneBuffer(&panel.base);
        release.node = node;
        release.owner = @intFromPtr(node);
        node.node.events.destroy.add(&release.node_destroy);
        node.node.setPosition(box.x, box.y);
        try check(@src(), node.node.visible());
    }
    try phase(server, .masked);
    if (seat_loss) {
        const other = try Synthetic.create(server, gpa);
        unrelated_device = &other.wlr_kbd.base;
        other.destroy();
        try check(@src(), removed_unrelated and !removed_bound and owner.modal.phase == .visible and
            owner.modal.password.len == 4 and owner.source != null and server.prompt_capture.blocked);
        const original = token.?;
        token = null;
        original.destroy();
        // No dispatch between device removal and checking revocation.
        try check(@src(), removed_bound and bound_device == null and owner.observer.loss == null and
            owner.observer.status == .retired and owner.observer.generation != claim.ticket.manager_generation);
        if (owner.enter(claim)) |_| return error.ReplayAfterRemoval else |err| if (err != error.Revoked) return err;
        try probe(server);
    } else if (cause) |expected| {
        try exerciseLoss(server, &owner, expected);
        try check(@src(), owner.observer.status == .retired and owner.observer.generation != claim.ticket.manager_generation);
        if (owner.enter(claim)) |_| return error.ReplayAfterLoss else |err| if (err != error.Revoked) return err;
        try probe(server);
    } else {
        try owner.disconnect();
        server.prompt_capture.lose(.end);
    }
    try check(@src(), server.prompt_capture.owner == null and server.prompt_capture.loss != null);
    try owner.checkWiped();
    try rejectPair(keyboard, &owner);
    snapshot("before-detach");
    // GLES releases the source on upload. Require a wiped, released
    // source AND a live, independently owned texture on each visible node.
    for (&releases) |*release| {
        try check(@src(), release.gone and release.wiped and release.node != null);
        const node = release.node.?;
        try check(@src(), node.node.visible() and node.buffer == null and !node.own_buffer);
        try check(@src(), node.texture != null and node.uploaded == null);
        const texture = node.texture.?;
        try check(@src(), texture.renderer == server.renderer and texture.width == raster.side and texture.height == raster.side);
        release.texture = @intFromPtr(texture);
    }
    try check(@src(), releases[0].texture != releases[1].texture);
    try check(@src(), classic_fixture_finish(server.output_renderer, server.renderer));
    snapshot("masked-gles-complete");
    detaching = true;
    prompt.node.destroy();
    detaching = false;
    detached = true;
    snapshot("after-detach");
    for (&releases) |*release| try check(@src(), release.node == null and release.destroyed);
    try phase(server, .removed);
    try check(@src(), classic_fixture_finish(server.output_renderer, server.renderer));
    snapshot("clean-gles-complete");
    try probe(server);
    for (&releases) |*release| try check(@src(), release.gone);
    for (&heads) |*h| try owner.cleanPresented(h.id, h.seq.?);
    try owner.drained();
    negative_owner = null;
    negative_device = null;
    try check(@src(), bound_device == null and unrelated_device == null and !failed);
    try check(@src(), refused_edges == 6 and refused_modifiers == 6 and server.prompt_capture.blocked);
    std.debug.print("CLASSIC_ISOLATION_OK keys=6 modifiers=6 synthetic_candidate=false\n", .{});
    if (cause) |expected| std.debug.print("CLASSIC_LIFECYCLE_OK cause={s} revoked=true replay=0 drained=true\n", .{@tagName(expected)});
    if (seat_loss) std.debug.print("CLASSIC_DEVICE_LOSS_OK unrelated=1 revoked=1 replay=0 drained=true\n", .{});
    std.debug.print("CLASSIC_SEAT_OK empty=2 synthetic_rejected=6 revoked=true drained=true\n", .{});
    // Only these two verified, already clean tiles may reach the encoder.
    // No live server capability is reopened by the fixture.
    const encode = @import("screenshot/encode.zig").encodePng;
    const baseline: raster.Pixels = @splat(raster.clean);
    const expected_png = try encode(gpa, raster.side, raster.side, &baseline, raster.side);
    defer gpa.free(expected_png);
    for (&heads) |*h| {
        const clean_copy = if (h.clean_copy) |*pixels| pixels else return error.MissingCleanCopy;
        const png = try encode(gpa, raster.side, raster.side, clean_copy, raster.side);
        defer gpa.free(png);
        try check(@src(), std.mem.eql(u8, png, expected_png));
    }
    std.debug.print("CLASSIC_MASK_OK shown=2 clean=2 released=2\n", .{});
    try probe(server);
    // Verify the actual stream, not just the worker callback. One wait
    // and both screenshots must return only the constant denial.
    while (client.write_buf.items.len != 0) try server.wl_server.getEventLoop().dispatch(-1);
    const expected = "{\"Err\":\"AuthenticationActive\"}\n";
    var response: [3 * expected.len + 1]u8 = undefined;
    var received: usize = 0;
    while (received < 3 * expected.len) {
        const count = c.recv(sockets[1], response[received..].ptr, response.len - received, c.MSG_DONTWAIT);
        if (count <= 0) return error.MissingReply;
        received += @intCast(count);
    }
    try check(@src(), received == 3 * expected.len);
    for (0..3) |i| try check(@src(), std.mem.eql(u8, response[i * expected.len ..][0..expected.len], expected));
    std.debug.print("CLASSIC_FENCE_OK blocked=true heads=2 rejected=2\n", .{});
}
