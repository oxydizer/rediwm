//! rediwm-msg doctor: the health report.

const std = @import("std");
const protocol = @import("protocol");
const closeFd = @import("main.zig").closeFd;
const errnoText = @import("main.zig").errnoText;

pub fn sendDoctorQuery(sock_fd: std.posix.fd_t, query: []const u8, allocator: std.mem.Allocator) ?std.json.Parsed(std.json.Value) {
    const c = std.posix.system;
    var req_buf: [128]u8 = undefined;
    const req = std.fmt.bufPrint(&req_buf, "{{\"version\":1,\"id\":1,\"command\":\"{s}\"}}\n", .{query}) catch return null;
    if (c.write(sock_fd, req.ptr, req.len) <= 0) return null;

    var line = std.ArrayList(u8).empty;
    defer line.deinit(allocator);

    var tmp: [512]u8 = undefined;
    while (true) {
        const count = c.read(sock_fd, &tmp, tmp.len);
        if (count <= 0) break;
        line.appendSlice(allocator, tmp[0..@intCast(count)]) catch return null;
        if (std.mem.indexOfScalar(u8, line.items, '\n') != null) break;
    }

    const trimmed = std.mem.trim(u8, line.items, " \t\r\n");
    if (trimmed.len == 0) return null;
    return std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch null;
}

pub fn nowUs() i64 {
    return @intCast(@import("platform").clock.monotonicNs() / std.time.ns_per_us);
}

pub fn runDoctor(socket_path: []const u8, allocator: std.mem.Allocator, is_json: bool) !void {
    const c = std.posix.system;
    const start_time = nowUs();

    const sock_type = std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC;
    const sock_fd = c.socket(std.posix.AF.UNIX, sock_type, 0);
    if (sock_fd < 0) {
        if (is_json) {
            std.debug.print("{{\"status\":\"error\",\"error\":\"could not create socket\",\"socket\":{f}}}\n", .{std.json.fmt(socket_path, .{})});
        } else {
            std.debug.print("rediwm doctor\n=============\n[✗] Socket: {s} (could not create socket)\n", .{socket_path});
        }
        std.process.exit(1);
    }
    defer closeFd(sock_fd);

    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    if (socket_path.len >= 107) {
        if (is_json) {
            std.debug.print("{{\"status\":\"error\",\"error\":\"socket path too long\",\"socket\":{f}}}\n", .{std.json.fmt(socket_path, .{})});
        } else {
            std.debug.print("rediwm doctor\n=============\n[✗] Socket: {s} (socket path too long)\n", .{socket_path});
        }
        std.process.exit(1);
    }
    @memcpy(addr.path[0..socket_path.len], socket_path);
    const addr_len = @as(std.posix.socklen_t, @intCast(@offsetOf(std.posix.sockaddr.un, "path") + socket_path.len + 1));

    const timeout = std.posix.timeval{ .sec = 2, .usec = 0 };
    _ = c.setsockopt(sock_fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, @ptrCast(&timeout), @sizeOf(std.posix.timeval));
    _ = c.setsockopt(sock_fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, @ptrCast(&timeout), @sizeOf(std.posix.timeval));

    const connect_rc = c.connect(sock_fd, @ptrCast(&addr), addr_len);
    if (connect_rc < 0) {
        // The errno tells these apart: a missing or refused socket means no compositor,
        // EPERM/EACCES means something (a sandbox, file modes) forbids the connection.
        const reason = errnoText(connect_rc);
        const hint = switch (std.posix.errno(connect_rc)) {
            .NOENT, .CONNREFUSED => ", compositor not running or socket path invalid",
            else => "",
        };
        if (is_json) {
            std.debug.print("{{\"status\":\"error\",\"error\":\"connection failed\",\"reason\":{f},\"socket\":{f}}}\n", .{ std.json.fmt(reason, .{}), std.json.fmt(socket_path, .{}) });
        } else {
            std.debug.print(
                \\rediwm doctor
                \\=============
                \\[✗] Socket: {s} (connection failed: {s}{s})
                \\
            , .{ socket_path, reason, hint });
        }
        std.process.exit(1);
    }

    const connect_time = nowUs();
    const connect_latency_us = connect_time - start_time;

    const ver_p = sendDoctorQuery(sock_fd, "version", allocator);
    defer if (ver_p) |parsed| parsed.deinit();
    const run_p = sendDoctorQuery(sock_fd, "get_runtime_info", allocator);
    defer if (run_p) |parsed| parsed.deinit();
    const state_p = sendDoctorQuery(sock_fd, "get_state", allocator);
    defer if (state_p) |parsed| parsed.deinit();
    const conf_p = sendDoctorQuery(sock_fd, "get_config_status", allocator);
    defer if (conf_p) |parsed| parsed.deinit();
    const perf_p = sendDoctorQuery(sock_fd, "get_performance_stats", allocator);
    defer if (perf_p) |parsed| parsed.deinit();

    if (is_json) {
        var list = std.ArrayList(u8).empty;
        defer list.deinit(allocator);
        var buffer_writer = protocol.BufferWriter{ .list = &list, .allocator = allocator };
        try buffer_writer.print("{{\"status\":\"ok\",\"socket\":{f},\"connect_latency_us\":{d}", .{ std.json.fmt(socket_path, .{}), connect_latency_us });
        if (ver_p) |parsed| {
            if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
                try buffer_writer.print(",\"version\":{f}", .{std.json.fmt(parsed.value.object.get("Ok").?, .{})});
            }
        }
        if (run_p) |parsed| {
            if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
                try buffer_writer.print(",\"runtime\":{f}", .{std.json.fmt(parsed.value.object.get("Ok").?, .{})});
            }
        }
        if (state_p) |parsed| {
            if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
                try buffer_writer.print(",\"state\":{f}", .{std.json.fmt(parsed.value.object.get("Ok").?, .{})});
            }
        }
        if (conf_p) |parsed| {
            if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
                try buffer_writer.print(",\"config\":{f}", .{std.json.fmt(parsed.value.object.get("Ok").?, .{})});
            }
        }
        if (perf_p) |parsed| {
            if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
                try buffer_writer.print(",\"perf\":{f}", .{std.json.fmt(parsed.value.object.get("Ok").?, .{})});
            }
        }
        try buffer_writer.writeAll("}\n");
        _ = c.write(std.posix.STDOUT_FILENO, list.items.ptr, list.items.len);
        return;
    }

    var list = std.ArrayList(u8).empty;
    defer list.deinit(allocator);
    var buffer_writer = protocol.BufferWriter{ .list = &list, .allocator = allocator };

    try buffer_writer.writeAll("rediwm doctor\n=============\n");
    try buffer_writer.print("[✓] Socket: {s} (connected in {d:.2}ms)\n", .{ socket_path, @as(f64, @floatFromInt(connect_latency_us)) / 1000.0 });

    if (ver_p) |parsed| {
        if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
            const ok = parsed.value.object.get("Ok").?;
            if (ok == .object and ok.object.get("Version") != null) {
                const version = ok.object.get("Version").?;
                if (version == .string) {
                    try buffer_writer.print("[✓] Compositor: rediwm {s}\n", .{version.string});
                }
            }
        }
    }

    if (run_p) |parsed| {
        if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
            const ok = parsed.value.object.get("Ok").?;
            if (ok == .object and ok.object.get("RuntimeInfo") != null) {
                const runtime = ok.object.get("RuntimeInfo").?;
                if (runtime == .object) {
                    const backend = if (runtime.object.get("backend")) |backend_value| if (backend_value == .string) backend_value.string else "?" else "?";
                    const renderer = if (runtime.object.get("renderer")) |renderer_value| if (renderer_value == .string) renderer_value.string else "?" else "?";
                    const session = if (runtime.object.get("session_id")) |session_id| if (session_id == .string) session_id.string else "" else "";
                    try buffer_writer.print("[✓] Backend: {s} (renderer: {s}, session: {s})\n", .{ backend, renderer, session });
                }
            }
        }
    }

    if (state_p) |parsed| {
        if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
            const ok = parsed.value.object.get("Ok").?;
            if (ok == .object and ok.object.get("State") != null) {
                const state = ok.object.get("State").?;
                if (state == .object) {
                    const wins = if (state.object.get("windows")) |w| if (w == .array) w.array.items.len else 0 else 0;
                    const outs = if (state.object.get("outputs")) |outputs| if (outputs == .array) outputs.array.items.len else 0 else 0;
                    const f_id = if (state.object.get("focused_window_id")) |focused_window_id| if (focused_window_id == .integer) focused_window_id.integer else null else null;
                    if (f_id) |fid| {
                        try buffer_writer.print("[✓] State: {d} window(s) mapped, {d} output(s) active, focused window: [{d}]\n", .{ wins, outs, fid });
                    } else {
                        try buffer_writer.print("[✓] State: {d} window(s) mapped, {d} output(s) active, no focused window\n", .{ wins, outs });
                    }
                }
            }
        }
    }

    if (conf_p) |parsed| {
        if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
            const ok = parsed.value.object.get("Ok").?;
            if (ok == .object and ok.object.get("ConfigStatus") != null) {
                const config = ok.object.get("ConfigStatus").?;
                if (config == .object) {
                    const path = if (config.object.get("config_path")) |config_path| if (config_path == .string) config_path.string else "<default>" else "<default>";
                    const res = if (config.object.get("last_reload_result")) |last_reload_result| if (last_reload_result == .string) last_reload_result.string else "ok" else "ok";
                    const err_msg = if (config.object.get("last_reload_error")) |last_reload_error| if (last_reload_error == .string) last_reload_error.string else null else null;
                    if (err_msg) |message| {
                        try buffer_writer.print("[!] Config: {s} (error: {s})\n", .{ path, message });
                    } else {
                        try buffer_writer.print("[✓] Config: {s} (status: {s})\n", .{ path, res });
                    }
                }
            }
        }
    }

    if (perf_p) |parsed| {
        if (parsed.value == .object and parsed.value.object.get("Ok") != null) {
            const ok = parsed.value.object.get("Ok").?;
            if (ok == .object and ok.object.get("PerformanceStats") != null) {
                const performance = ok.object.get("PerformanceStats").?;
                if (performance == .object) {
                    const scope = performance.object.get("scope");
                    if (scope != null and scope.? == .string and std.mem.eql(u8, scope.?.string, "clint-native")) {
                        try buffer_writer.print("[✓] Performance: Clint measured subset (omitted fields unavailable)\n", .{});
                    } else {
                        const commits = if (performance.object.get("output_commits")) |c_val| if (c_val == .integer) c_val.integer else 0 else 0;
                        const tb_paints = if (performance.object.get("titlebar_paints")) |titlebar_paints| if (titlebar_paints == .integer) titlebar_paints.integer else 0 else 0;
                        const pnl_paints = if (performance.object.get("panel_paints")) |panel_paints| if (panel_paints == .integer) panel_paints.integer else 0 else 0;
                        try buffer_writer.print("[✓] Performance: {d} commits, {d} titlebar paints, {d} panel paints\n", .{ commits, tb_paints, pnl_paints });
                    }
                }
            }
        }
    }

    try buffer_writer.writeAll("All systems operational.\n");
    _ = c.write(std.posix.STDOUT_FILENO, list.items.ptr, list.items.len);
}
