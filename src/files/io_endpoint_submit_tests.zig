//! `Hello`, `SubmitJob` and scoped `Subscribe` (docs/plans/files-io-api.md
//! §3): the wire rules, then whole jobs through a real endpoint, Service and
//! coordinator with no window open.
const std = @import("std");
const c = @import("c.zig").api;
const wire = @import("io_endpoint_wire.zig");
const io_endpoint = @import("io_endpoint.zig");
const io_service = @import("io_service.zig");
const io_coordinator = @import("io_coordinator.zig");
const support = @import("io_coordinator_test_support.zig");

const allocator = std.testing.allocator;

fn parseSubmit(line: []const u8) !wire.Submit {
    var result = try wire.parse(allocator, line);
    switch (result) {
        .rejected => |rejection| {
            std.debug.print("rejected: {s}\n", .{rejection.message});
            return error.TestUnexpectedResult;
        },
        .request => |*parsed| {
            defer parsed.deinit();
            const submit = parsed.request.submit;
            // The strings live in the parse arena: keep only what is checked.
            return .{ .operation = submit.operation, .sources = &.{}, .destination = null, .conflicts = submit.conflicts, .tag = null };
        },
    }
}

test "endpoint wire: SubmitJob parses each operation, with ask as the default policy" {
    const copy = try parseSubmit(
        \\{"version":1,"id":"1","command":"SubmitJob","params":{"operation":"copy","sources":["/a/x","/a/y"],"destination":"/b","tag":"drop-1","extra":true}}
    );
    try std.testing.expectEqual(wire.Operation.copy, copy.operation);
    try std.testing.expectEqual(wire.ConflictPolicy.ask, copy.conflicts);
    const move = try parseSubmit(
        \\{"version":1,"id":"2","command":"SubmitJob","params":{"operation":"move","sources":["/a/x"],"destination":"/b","conflicts":"rename"}}
    );
    try std.testing.expectEqual(wire.ConflictPolicy.rename, move.conflicts);
    _ = try parseSubmit(
        \\{"version":1,"id":"3","command":"SubmitJob","params":{"operation":"duplicate","sources":["/a/x","/a/y"]}}
    );
    _ = try parseSubmit(
        \\{"version":1,"id":"4","command":"SubmitJob","params":{"operation":"trash","sources":["/a/x"]}}
    );
    _ = try parseSubmit(
        \\{"version":1,"id":"5","command":"SubmitJob","params":{"operation":"delete","sources":["/a/x"]}}
    );
}

const long_tag: [65]u8 = @splat('t');

test "endpoint wire: bad SubmitJobs are refused with a reason" {
    const cases = [_]struct { params: []const u8, code: wire.ErrorCode }{
        .{ .params = "{}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"shred\",\"sources\":[\"/a\"]}", .code = .UNSUPPORTED_OPERATION },
        .{ .params = "{\"operation\":\"copy\",\"sources\":[],\"destination\":\"/b\"}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"copy\",\"sources\":[\"relative\"],\"destination\":\"/b\"}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"copy\",\"sources\":[\"/a\",\"/a\"],\"destination\":\"/b\"}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"copy\",\"sources\":[\"/a\"]}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"copy\",\"sources\":[\"/a\"],\"destination\":\"b\"}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"move\",\"sources\":[\"/a\",\"/b\"],\"destination\":\"/b\"}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"trash\",\"sources\":[\"/a\"],\"destination\":\"/b\"}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"trash\",\"sources\":[\"/a\"],\"conflicts\":\"skip\"}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"copy\",\"sources\":[\"/a\"],\"destination\":\"/b\",\"conflicts\":\"replace\"}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"duplicate\",\"sources\":[\"/a/x\",\"/b/y\"]}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"duplicate\",\"sources\":[\"/\"]}", .code = .INVALID_ARGUMENT },
        .{ .params = "{\"operation\":\"copy\",\"sources\":[\"/a\"],\"destination\":\"/b\",\"tag\":\"" ++ long_tag ++ "\"}", .code = .INVALID_ARGUMENT },
    };
    for (cases) |case| {
        const line = try std.fmt.allocPrint(allocator, "{{\"version\":1,\"id\":\"x\",\"command\":\"SubmitJob\",\"params\":{s}}}", .{case.params});
        defer allocator.free(line);
        switch (try wire.parse(allocator, line)) {
            .request => |parsed| {
                var owned = parsed;
                owned.deinit();
                std.debug.print("accepted: {s}\n", .{case.params});
                return error.TestUnexpectedResult;
            },
            .rejected => |rejection| {
                try std.testing.expectEqual(case.code, rejection.code);
                try std.testing.expectEqualStrings("x", rejection.id());
            },
        }
    }
}

test "endpoint wire: too many sources are refused" {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    try line.appendSlice(allocator, "{\"version\":1,\"id\":\"x\",\"command\":\"SubmitJob\",\"params\":{\"operation\":\"delete\",\"sources\":[");
    for (0..wire.max_sources + 1) |i| {
        if (i > 0) try line.append(allocator, ',');
        try line.print(allocator, "\"/f{d}\"", .{i});
    }
    try line.appendSlice(allocator, "]}}");
    switch (try wire.parse(allocator, line.items)) {
        .request => |parsed| {
            var owned = parsed;
            owned.deinit();
            return error.TestUnexpectedResult;
        },
        .rejected => |rejection| try std.testing.expectEqual(wire.ErrorCode.INVALID_ARGUMENT, rejection.code),
    }
}

test "endpoint wire: Subscribe takes a scope, all by default" {
    const cases = [_]struct { line: []const u8, scope: wire.Scope }{
        .{ .line = "{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\"}", .scope = .all },
        .{ .line = "{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{}}", .scope = .all },
        .{ .line = "{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}", .scope = .own },
    };
    for (cases) |case| {
        var result = try wire.parse(allocator, case.line);
        switch (result) {
            .rejected => return error.TestUnexpectedResult,
            .request => |*parsed| {
                defer parsed.deinit();
                try std.testing.expectEqual(case.scope, parsed.request.subscribe);
            },
        }
    }
    switch (try wire.parse(allocator, "{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"mine\"}}")) {
        .request => |parsed| {
            var owned = parsed;
            owned.deinit();
            return error.TestUnexpectedResult;
        },
        .rejected => |rejection| try std.testing.expectEqual(wire.ErrorCode.INVALID_ARGUMENT, rejection.code),
    }
}

test "endpoint wire: a request buffer grows to the request limit, and no further" {
    var lines: wire.RequestLines = .{};
    defer lines.deinit(allocator);
    const first = "{\"a\":1}\n{\"b\"";
    var room = try lines.free(allocator);
    @memcpy(room[0..first.len], first);
    lines.commit(first.len);
    try std.testing.expectEqualStrings("{\"a\":1}", (try lines.next()).?);
    try std.testing.expect((try lines.next()) == null);
    room = try lines.free(allocator);
    @memcpy(room[0..4], ":2}\n");
    lines.commit(4);
    try std.testing.expectEqualStrings("{\"b\":2}", (try lines.next()).?);

    var long: wire.RequestLines = .{};
    defer long.deinit(allocator);
    while (true) {
        room = try long.free(allocator);
        if (room.len == 0) break;
        @memset(room, 'x');
        long.commit(room.len);
    }
    try std.testing.expectEqual(@as(usize, wire.max_request_line + 1), long.buf.items.len);
    try std.testing.expectError(error.TooLong, long.next());
}

/// A Files process's job side with no window: Service, coordinator and
/// endpoint, and a scratch folder.
const Instance = struct {
    service: io_service.Service = .{},
    coordinator: io_coordinator.Coordinator = undefined,
    endpoint: io_endpoint.Endpoint = undefined,
    runtime_buf: [64]u8 = undefined,
    runtime: []const u8 = "",
    paths: io_endpoint.Paths = undefined,
    scratch_buf: [256]u8 = undefined,
    scratch: []const u8 = "",

    fn start(self: *Instance) !void {
        const template = "/tmp/rediwm_submit_XXXXXX";
        @memcpy(self.runtime_buf[0..template.len], template);
        self.runtime_buf[template.len] = 0;
        self.runtime = std.mem.span(@as([*:0]const u8, @ptrCast(c.mkdtemp(@ptrCast(&self.runtime_buf)) orelse return error.MkdtempFailed)));
        self.scratch = try support.makeTempDir(&self.scratch_buf);
        self.paths = try io_endpoint.Paths.init(allocator, self.runtime, "wayland-test");
        try self.service.init();
        self.service.preflight_enabled = true;
        self.service.staging_key = @splat(0x32);
        self.service.staging_epoch = @splat(0x61);
        self.service.staging_parent = try std.fs.path.join(std.heap.c_allocator, &.{ self.runtime, "staging" });
        try support.makeDirectory(self.service.staging_parent.?);
        const staging_z = try support.allocZ(allocator, self.service.staging_parent.?);
        defer allocator.free(staging_z);
        const identity = @import("platform").dirwalk.statAt(c.AT_FDCWD, staging_z) orelse return error.StagingStatFailed;
        self.service.staging_parent_identity = .{ .device = identity.dev, .inode = identity.ino };
        try self.coordinator.init(allocator, std.testing.io, &self.service);
        switch (io_endpoint.claim(allocator, &self.paths, .{ .path = "/" })) {
            .instance => |fd| try self.endpoint.start(allocator, fd, self.paths.socket, &self.service),
            else => return error.TestUnexpectedResult,
        }
    }

    /// In `main.zig`'s order: the endpoint first, then the drain.
    fn stop(self: *Instance) void {
        self.endpoint.deinit();
        self.coordinator.deinit();
        var staging: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&staging, "{s}/staging", .{self.runtime}, 0)) |staging_path| {
            _ = c.rmdir(staging_path);
        } else |_| {}
        self.service.deinit();
        _ = c.unlink(self.paths.lock);
        self.paths.deinit(allocator);
        _ = c.rmdir(@ptrCast(&self.runtime_buf));
    }

    fn path(self: *const Instance, name: []const u8) ![]u8 {
        return support.join(allocator, self.scratch, name);
    }

    fn connect(self: *const Instance) !Client {
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
        var address: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
        address.sun_family = c.AF_UNIX;
        @memcpy(address.sun_path[0..self.paths.socket.len], self.paths.socket);
        if (std.c.connect(fd, @ptrCast(&address), @sizeOf(c.struct_sockaddr_un)) != 0) return error.ConnectFailed;
        return .{ .fd = fd };
    }
};

const Client = struct {
    fd: c_int,
    received: std.ArrayList(u8) = .empty,

    fn close(self: *Client) void {
        _ = c.close(self.fd);
        self.received.deinit(allocator);
    }

    fn send(self: *Client, line: []const u8) void {
        _ = c.send(self.fd, line.ptr, line.len, c.MSG_NOSIGNAL);
        _ = c.send(self.fd, "\n", 1, c.MSG_NOSIGNAL);
    }

    /// Reads until `needle` arrived, or five seconds passed.
    fn waitFor(self: *Client, needle: []const u8) !void {
        var waited: usize = 0;
        while (std.mem.indexOf(u8, self.received.items, needle) == null) {
            var pfd = [_]c.struct_pollfd{.{ .fd = self.fd, .events = c.POLLIN, .revents = 0 }};
            if (c.poll(&pfd, 1, 100) <= 0) {
                waited += 1;
                if (waited == 50) {
                    std.debug.print("waited for {s}, got:\n{s}\n", .{ needle, self.received.items });
                    return error.Timeout;
                }
                continue;
            }
            var buf: [4096]u8 = undefined;
            const n = c.recv(self.fd, &buf, buf.len, 0);
            if (n <= 0) return error.Closed;
            try self.received.appendSlice(allocator, buf[0..@intCast(n)]);
        }
    }
};

test "endpoint: Hello names the operations and limits" {
    var instance: Instance = .{};
    try instance.start();
    defer instance.stop();
    var client = try instance.connect();
    defer client.close();
    client.send("{\"version\":1,\"id\":\"h\",\"command\":\"Hello\"}");
    try client.waitFor("\"id\":\"h\",\"result\"");
    try client.waitFor("\"operations\":[\"copy\",\"move\",\"duplicate\",\"trash\",\"delete\"]");
    try client.waitFor("\"conflict_policies\":[\"ask\",\"skip\",\"rename\",\"cancel\"]");
    try client.waitFor("\"max_sources\":1024");
}

test "endpoint: a client submits with no window open, learns the id at once and follows only its own jobs" {
    var instance: Instance = .{};
    try instance.start();
    defer instance.stop();

    const source = try instance.path("photo.txt");
    defer allocator.free(source);
    const destination = try instance.path("into");
    defer allocator.free(destination);
    const copied = try support.join(allocator, destination, "photo.txt");
    defer allocator.free(copied);
    const duplicated = try instance.path("photo (1).txt");
    defer allocator.free(duplicated);
    const doomed = try instance.path("doomed.txt");
    defer allocator.free(doomed);
    defer {
        support.cleanup(copied, false);
        support.cleanup(duplicated, false);
        support.cleanup(source, false);
        support.cleanup(doomed, false);
        support.cleanup(destination, true);
        support.cleanup(instance.scratch, true);
    }
    try support.writeFile(source, "pixels");
    try support.writeFile(doomed, "bye");
    try support.makeDirectory(destination);

    var desktop = try instance.connect();
    defer desktop.close();
    var panel = try instance.connect();
    defer panel.close();
    var other = try instance.connect();
    defer other.close();

    // The panel sees every job, another client only its own (none).
    panel.send("{\"version\":1,\"id\":\"all\",\"command\":\"Subscribe\"}");
    try panel.waitFor("\"event\":\"snapshot\"");
    other.send("{\"version\":1,\"id\":\"own\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}");
    try other.waitFor("\"event\":\"snapshot\"");

    desktop.send("{\"version\":1,\"id\":\"o\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}");
    try desktop.waitFor("\"event\":\"snapshot\"");
    const copy = try std.fmt.allocPrint(allocator,
        \\{{"version":1,"id":"c","command":"SubmitJob","params":{{"operation":"copy","sources":["{s}"],"destination":"{s}","tag":"drop-1"}}}}
    , .{ source, destination });
    defer allocator.free(copy);
    desktop.send(copy);
    // The first id the Service hands out, in the answer itself.
    try desktop.waitFor("\"id\":\"c\",\"result\":{\"job_id\":1}");
    try desktop.waitFor("\"tag\":\"drop-1\"");
    try desktop.waitFor("\"state\":\"completed\"");
    try support.waitForContents(copied, "pixels");
    // Where it landed, with the final record, to the submitter.
    const result = try std.fmt.allocPrint(allocator, "\"results\":[{{\"source\":\"{s}\",\"status\":\"done\",\"path\":\"{s}\"}}]", .{ source, copied });
    defer allocator.free(result);
    try desktop.waitFor(result);

    const duplicate = try std.fmt.allocPrint(allocator,
        \\{{"version":1,"id":"d","command":"SubmitJob","params":{{"operation":"duplicate","sources":["{s}"]}}}}
    , .{source});
    defer allocator.free(duplicate);
    desktop.send(duplicate);
    try desktop.waitFor("\"id\":\"d\",\"result\":{\"job_id\":2}");
    try support.waitForContents(duplicated, "pixels");

    const delete = try std.fmt.allocPrint(allocator,
        \\{{"version":1,"id":"x","command":"SubmitJob","params":{{"operation":"delete","sources":["{s}"],"tag":"bin"}}}}
    , .{doomed});
    defer allocator.free(delete);
    desktop.send(delete);
    try desktop.waitFor("\"id\":\"x\",\"result\":{\"job_id\":3}");
    try desktop.waitFor("\"tag\":\"bin\"");
    try support.waitForRemoval(doomed);
    try std.testing.expectEqualStrings("pixels", try readSmall(source));

    // The panel saw the desktop's jobs; the other client saw none of them.
    try panel.waitFor("\"tag\":\"drop-1\"");
    try panel.waitFor("\"tag\":\"bin\"");
    // A request of its own, answered after anything queued before it.
    other.send("{\"version\":1,\"id\":\"ping\",\"command\":\"Hello\"}");
    try other.waitFor("\"id\":\"ping\"");
    try std.testing.expect(std.mem.indexOf(u8, other.received.items, "drop-1") == null);
    // Results go only to the connection that submitted.
    try std.testing.expect(std.mem.indexOf(u8, panel.received.items, "\"results\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, other.received.items, "\"id\":1,") == null);
}

var small_buf: [64]u8 = undefined;

fn readSmall(path: []const u8) ![]const u8 {
    const content = try support.readFile(allocator, path);
    defer allocator.free(content);
    @memcpy(small_buf[0..content.len], content);
    return small_buf[0..content.len];
}

test "endpoint: a submit the planner refuses ends failed, with its reason by name" {
    var instance: Instance = .{};
    try instance.start();
    defer instance.stop();
    defer support.cleanup(instance.scratch, true);
    var client = try instance.connect();
    defer client.close();
    // Unknown source: admitted (the endpoint never stats), then failed by
    // the planner with its reason on the record.
    client.send("{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}");
    try client.waitFor("\"event\":\"snapshot\"");
    client.send("{\"version\":1,\"id\":\"m\",\"command\":\"SubmitJob\",\"params\":{\"operation\":\"copy\",\"sources\":[\"/nonexistent/rediwm-missing\"],\"destination\":\"/tmp\"}}");
    try client.waitFor("\"id\":\"m\",\"result\":{\"job_id\":1}");
    try client.waitFor("\"state\":\"failed\"");
    try client.waitFor("\"error\":\"");
}

fn submitCopy(client: *Client, id: []const u8, source: []const u8, destination: []const u8) !void {
    const line = try std.fmt.allocPrint(allocator,
        \\{{"version":1,"id":"{s}","command":"SubmitJob","params":{{"operation":"copy","sources":["{s}"],"destination":"{s}"}}}}
    , .{ id, source, destination });
    defer allocator.free(line);
    client.send(line);
}

test "production archive export survives endpoint and window disconnection after acknowledged admission" {
    if (!@import("platform").fs.hasAtomicRenameNoReplace()) return error.SkipZigTest;
    var instance: Instance = .{};
    try instance.start();
    defer {
        instance.stop();
        support.cleanup(instance.scratch, true);
    }
    var producer = try instance.service.registerWindow();
    var producer_open = true;
    defer if (producer_open) producer.close();
    const archive = try instance.path("source.zip");
    defer allocator.free(archive);
    try @import("archive_tests.zig").writeArchiveFixture(archive, &.{"member.txt"});
    const destination = try instance.path("dest");
    defer allocator.free(destination);
    try support.makeDirectory(destination);

    var export_command: io_service.Command = .{
        .kind = .submit_job,
        .payload = try io_service.OwnedPayload.createArchive(allocator, .@"export", archive, "/tmp", &.{"member.txt"}),
    };
    defer export_command.deinitPayload();
    try support.sendOwned(producer, &export_command);
    var view = support.View.init(producer, &instance.service);
    try view.waitState(export_command.job_id, .completed);

    var request: io_service.Command = .{
        .kind = .request,
        .payload = try io_service.OwnedPayload.createRequest(allocator, .{ .archive_handoff = .{ .job_id = export_command.job_id } }),
    };
    defer request.deinitPayload();
    try support.sendOwned(producer, &request);
    const reply = for (0..100) |_| {
        if (producer.takeReply() catch null) |response| break response;
        if (support.waitReadable(instance.service.updateWakeFd(), 50)) _ = instance.service.drainUpdateWake();
    } else return error.HandoffTimeout;
    defer reply.destroy();
    const handoff = reply.data.handoff orelse return error.MissingArchiveHandoff;
    const namespace = @import("io_staging_namespace.zig");
    const staged = namespace.classifyPath(handoff.staging, &instance.service.staging_key.?, instance.service.staging_epoch).current;
    try std.testing.expectEqual(handoff.resource_id, staged.identity.id);
    const source = try support.join(allocator, handoff.staging, "member.txt");
    defer allocator.free(source);

    var client = try instance.connect();
    var client_open = true;
    defer if (client_open) client.close();
    const tasks = @import("io_service_tasks.zig");
    tasks.preflight_test_gate.arm();
    defer tasks.preflight_test_gate.release();
    try submitCopy(&client, "copy", source, destination);
    client.send("{\"version\":1,\"id\":\"barrier\",\"command\":\"Hello\"}");
    try client.waitFor("\"id\":\"barrier\",\"result\"");
    try std.testing.expect(std.mem.indexOf(u8, client.received.items, "\"id\":\"copy\"") == null);
    tasks.test_gate.arm();
    defer tasks.test_gate.release();
    tasks.preflight_test_gate.release();
    try client.waitFor("\"id\":\"copy\",\"result\":{\"job_id\":");
    client.close();
    client_open = false;
    producer.close();
    producer_open = false;
    try std.testing.expect(support.pathExists(source));
    tasks.test_gate.release();

    const output = try support.join(allocator, destination, "member.txt");
    defer allocator.free(output);
    try support.waitForContents(output, "payload");
    try support.waitForRemoval(handoff.staging);
}

test "endpoint: two clients submitting at once each get only their own results" {
    var instance: Instance = .{};
    try instance.start();
    defer instance.stop();
    const into = try instance.path("into");
    defer allocator.free(into);
    try support.makeDirectory(into);

    var names: [6][]u8 = undefined;
    var landed: [6][]u8 = undefined;
    for (&names, &landed, 0..) |*name, *dest, i| {
        const base = try std.fmt.allocPrint(allocator, "file-{d}.txt", .{i});
        defer allocator.free(base);
        name.* = try instance.path(base);
        dest.* = try support.join(allocator, into, base);
        try support.writeFile(name.*, base);
    }
    defer {
        for (names, landed) |name, dest| {
            support.cleanup(dest, false);
            support.cleanup(name, false);
            allocator.free(name);
            allocator.free(dest);
        }
        support.cleanup(into, true);
        support.cleanup(instance.scratch, true);
    }

    var a = try instance.connect();
    defer a.close();
    var b = try instance.connect();
    defer b.close();
    for ([_]*Client{ &a, &b }) |client| {
        client.send("{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}");
        try client.waitFor("\"event\":\"snapshot\"");
    }
    // Interleaved: a gets the even files, b the odd ones.
    // Each connection permits one outstanding preflight. Submit a pair
    // concurrently, then wait for both admissions before the next pair.
    for (0..3) |pair| {
        var id_buffer: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "c{d}", .{pair});
        try submitCopy(&a, id, names[pair * 2], into);
        try submitCopy(&b, id, names[pair * 2 + 1], into);
        var ack_buffer: [96]u8 = undefined;
        const ack = try std.fmt.bufPrint(&ack_buffer, "\"id\":\"{s}\",\"result\":{{\"job_id\":", .{id});
        try a.waitFor(ack);
        try b.waitFor(ack);
    }
    for (names, landed, 0..) |name, dest, i| {
        const mine = if (i % 2 == 0) &a else &b;
        const theirs = if (i % 2 == 0) &b else &a;
        const result = try std.fmt.allocPrint(allocator, "{{\"source\":\"{s}\",\"status\":\"done\",\"path\":\"{s}\"}}", .{ name, dest });
        defer allocator.free(result);
        try mine.waitFor(result);
        try std.testing.expect(std.mem.indexOf(u8, theirs.received.items, name) == null);
    }
}

test "endpoint: a move across filesystems publishes, then removes the source" {
    var instance: Instance = .{};
    try instance.start();
    defer instance.stop();
    defer support.cleanup(instance.scratch, true);
    // A source on another filesystem than the scratch folder.
    var shm_template = "/dev/shm/rediwm_move_XXXXXX".*;
    const shm_dir = std.mem.span(@as([*:0]const u8, @ptrCast(c.mkdtemp(&shm_template) orelse return error.SkipZigTest)));
    defer support.cleanup(shm_dir, true);
    var shm_stat: c.struct_stat = undefined;
    var scratch_stat: c.struct_stat = undefined;
    const scratch_z = try support.allocZ(allocator, instance.scratch);
    defer allocator.free(scratch_z);
    if (c.stat(shm_dir.ptr, &shm_stat) != 0 or c.stat(scratch_z, &scratch_stat) != 0) return error.SkipZigTest;
    if (shm_stat.st_dev == scratch_stat.st_dev) return error.SkipZigTest;

    const source = try support.join(allocator, shm_dir, "far.txt");
    defer allocator.free(source);
    const moved = try instance.path("far.txt");
    defer allocator.free(moved);
    defer support.cleanup(moved, false);
    defer support.cleanup(source, false);
    try support.writeFile(source, "across filesystems");

    var client = try instance.connect();
    defer client.close();
    client.send("{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}");
    try client.waitFor("\"event\":\"snapshot\"");
    const line = try std.fmt.allocPrint(allocator,
        \\{{"version":1,"id":"m","command":"SubmitJob","params":{{"operation":"move","sources":["{s}"],"destination":"{s}"}}}}
    , .{ source, instance.scratch });
    defer allocator.free(line);
    client.send(line);
    const result = try std.fmt.allocPrint(allocator, "{{\"source\":\"{s}\",\"status\":\"done\",\"path\":\"{s}\"}}", .{ source, moved });
    defer allocator.free(result);
    try client.waitFor(result);
    try support.waitForContents(moved, "across filesystems");
    try support.waitForRemoval(source);
}

test "endpoint: duplicating twice gives the next free names, never overwriting" {
    var instance: Instance = .{};
    try instance.start();
    defer instance.stop();
    const source = try instance.path("note.txt");
    defer allocator.free(source);
    const first = try instance.path("note (1).txt");
    defer allocator.free(first);
    const second = try instance.path("note (2).txt");
    defer allocator.free(second);
    defer {
        support.cleanup(second, false);
        support.cleanup(first, false);
        support.cleanup(source, false);
        support.cleanup(instance.scratch, true);
    }
    try support.writeFile(source, "text");
    var client = try instance.connect();
    defer client.close();
    client.send("{\"version\":1,\"id\":\"s\",\"command\":\"Subscribe\",\"params\":{\"scope\":\"own\"}}");
    try client.waitFor("\"event\":\"snapshot\"");
    const line = try std.fmt.allocPrint(allocator,
        \\{{"version":1,"id":"d","command":"SubmitJob","params":{{"operation":"duplicate","sources":["{s}"]}}}}
    , .{source});
    defer allocator.free(line);
    client.send(line);
    const one = try std.fmt.allocPrint(allocator, "\"path\":\"{s}\"", .{first});
    defer allocator.free(one);
    try client.waitFor(one);
    client.send(line);
    const two = try std.fmt.allocPrint(allocator, "\"path\":\"{s}\"", .{second});
    defer allocator.free(two);
    try client.waitFor(two);
    try std.testing.expectEqualStrings("text", try readSmall(first));
    try std.testing.expectEqualStrings("text", try readSmall(second));
    try std.testing.expectEqualStrings("text", try readSmall(source));
}

test "endpoint: a malformed line is answered and the connection kept; past the connection limit a client is closed" {
    var instance: Instance = .{};
    try instance.start();
    defer instance.stop();
    defer support.cleanup(instance.scratch, true);
    var client = try instance.connect();
    defer client.close();
    client.send("{not json");
    try client.waitFor("\"code\":\"INVALID_REQUEST\"");
    client.send("{\"version\":1,\"id\":\"after\",\"command\":\"Hello\"}");
    try client.waitFor("\"id\":\"after\",\"result\"");

    // Fill the remaining slots, then one more.
    var others: [7]Client = undefined;
    for (&others) |*other| {
        other.* = try instance.connect();
        other.send("{\"version\":1,\"id\":\"h\",\"command\":\"Hello\"}");
        try other.waitFor("\"id\":\"h\"");
    }
    defer for (&others) |*other| other.close();
    var extra = try instance.connect();
    defer extra.close();
    extra.send("{\"version\":1,\"id\":\"h\",\"command\":\"Hello\"}");
    try std.testing.expectError(error.Closed, extra.waitFor("\"id\":\"h\""));
}
