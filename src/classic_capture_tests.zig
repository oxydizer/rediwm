const std = @import("std");
const t = std.testing;
const sentinel = [_]u32{ 0xffab13ef, 0xff033dc9, 0xff033dc9, 0xffab13ef };
const wl = @import("wayland").server.wl;
const worker = @import("screenshot/worker.zig");
const Fence = @import("capture/prompt_fence.zig");

const Fixture = struct {
    gate: Fence = .{},
    source: []const u32 = &sentinel,
    side: u32 = 2,
    calls: usize = 0,
    expected_png: []const u8,
    expected_data: []const u8,
    matched: usize = 0,
    var delivered: usize = 0;
    var refused: usize = 0;

    fn publish(result: worker.Result) void {
        if (result.err_msg != null and result.client_id == 7 and result.data == null and result.png == null and result.path == null and result.output_name.len == 0 and result.width == 0) {
            refused += 1;
        } else if (result.png != null or result.data != null) {
            delivered += 1;
        }
    }

    fn complete(raw: *anyopaque, result: worker.Result) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        const valid = if (result.client_id == null)
            std.mem.eql(u8, result.png orelse "", self.expected_png)
        else
            std.mem.eql(u8, result.data orelse "", self.expected_data);
        if (valid) self.matched += 1;
        self.gate.deliver(result, publish);
    }

    fn enqueue(self: *@This(), pool: *worker.WorkerPool, id: u64, client: ?u64) !void {
        try t.expectEqual(id, try self.gate.admitScreenshot());
        const a = t.allocator;
        const output = try a.dupe(u8, "PRIVATE-1");
        errdefer a.free(output);
        const mode = try a.dupe(u8, "output");
        errdefer a.free(mode);
        const pixels = try a.dupe(u32, self.source);
        errdefer a.free(pixels);
        try pool.enqueue(.{ .job_id = id, .client_id = client, .width = self.side, .height = self.side, .output_name = output, .capture_mode = mode, .frame_seq = id, .path = null, .pixels = pixels });
    }

    fn drain(self: *@This(), loop: *wl.EventLoop, count: usize) !void {
        for (0..20) |_| {
            if (self.calls == count) return;
            try loop.dispatch(100);
        }
        try t.expectEqual(count, self.calls);
    }
};

test "classic prompt fences real pending picker and IPC PNG deliveries" {
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    const png = try @import("screenshot/encode.zig").encodePng(t.allocator, 2, 2, &sentinel, 2);
    defer t.allocator.free(png);
    const encoder = std.base64.standard.Encoder;
    const data = try t.allocator.alloc(u8, encoder.calcSize(png.len));
    defer t.allocator.free(data);
    Fixture.delivered = 0;
    Fixture.refused = 0;
    var fixture: Fixture = .{ .expected_png = png, .expected_data = encoder.encode(data, png) };
    const pool = try worker.WorkerPool.initWithContext(t.allocator, loop, &fixture, Fixture.complete);
    defer pool.deinit();
    try fixture.enqueue(pool, 1, null);
    try fixture.enqueue(pool, 2, 7);
    try fixture.drain(loop, 2);
    try t.expectEqual(2, Fixture.delivered);
    try fixture.enqueue(pool, 3, null);
    try fixture.enqueue(pool, 4, 7);
    try t.expect(fixture.gate.close());
    try t.expect(!fixture.gate.close());
    try t.expectError(error.AuthenticationActive, fixture.enqueue(pool, 5, null));
    try fixture.drain(loop, 4);
    try t.expectEqual(2, Fixture.delivered);
    try t.expectEqual(1, Fixture.refused);
    try t.expectEqual(0, pool.outstanding);
    // Test-only reopening. No production presentation proof exists yet.
    fixture.gate.blocked = false;
    try fixture.enqueue(pool, 5, 7);
    try t.expect(fixture.gate.close());
    // Force the late-callback case even after removal of the active block.
    fixture.gate.blocked = false;
    try fixture.drain(loop, 5);
    try t.expectEqual(2, Fixture.refused);
    try fixture.enqueue(pool, 6, null);
    try fixture.drain(loop, 6);
    try t.expectEqual(3, Fixture.delivered);
    try t.expectEqual(6, fixture.matched);
    try t.expectEqual(0, pool.outstanding);
}

test "classic prompt masks render while screenshot workers receive only clean pixels" {
    const raster = @import("secret_service/prompt_raster_fixture.zig");
    var pixels: raster.Pixels = @splat(raster.clean);
    const png = try @import("screenshot/encode.zig").encodePng(t.allocator, raster.side, raster.side, &pixels, raster.side);
    defer t.allocator.free(png);
    const loop = try wl.EventLoop.create();
    defer loop.destroy();
    Fixture.delivered = 0;
    Fixture.refused = 0;
    var fixture: Fixture = .{ .source = &pixels, .side = raster.side, .expected_png = png, .expected_data = "" };
    const pool = try worker.WorkerPool.initWithContext(t.allocator, loop, &fixture, Fixture.complete);
    defer pool.deinit();
    try fixture.enqueue(pool, 1, null);
    try fixture.drain(loop, 1);
    try t.expect(fixture.gate.close());
    raster.draw(@import("ui/sdf.zig"), &pixels, true);
    try t.expect(raster.matches(&pixels, true));
    try t.expectError(error.AuthenticationActive, fixture.enqueue(pool, 2, null));
    try t.expectError(error.AuthenticationActive, fixture.enqueue(pool, 2, 7));
    try t.expect(!raster.matches(&pixels, false));
    raster.draw(@import("ui/sdf.zig"), &pixels, false);
    if (!raster.matches(&pixels, false)) return error.ResidualPromptPixels;
    // Offline only. No presentation is inferred from this CPU raster.
    fixture.gate.blocked = false;
    try fixture.enqueue(pool, 2, null);
    try fixture.drain(loop, 2);
    try t.expectEqual(2, fixture.matched);
    try t.expectEqual(2, Fixture.delivered);
    try t.expectEqual(0, pool.outstanding);
}

test "classic prompt owner lifecycle" {
    _ = @import("prompt_owner_tests.zig");
}
