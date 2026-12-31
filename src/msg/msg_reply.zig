//! rediwm-msg reply printing: JSON and the readable text forms.

const std = @import("std");
const protocol = @import("protocol");

pub fn printUnwrappedJson(ok_val: std.json.Value, key: []const u8) !void {
    if (ok_val == .object) {
        if (ok_val.object.get(key)) |inner| {
            try printJsonValue(inner);
            return;
        }
    }
    try printJsonValue(ok_val);
}

pub fn printJsonValue(val: std.json.Value) !void {
    const c = std.posix.system;
    var list = std.ArrayList(u8).empty;
    defer list.deinit(std.heap.c_allocator);
    var buffer_writer = protocol.BufferWriter{ .list = &list, .allocator = std.heap.c_allocator };
    try buffer_writer.print("{f}\n", .{std.json.fmt(val, .{})});
    _ = c.write(std.posix.STDOUT_FILENO, list.items.ptr, list.items.len);
}

pub fn printOut(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    if (std.fmt.bufPrint(&buf, fmt, args)) |text| {
        _ = std.posix.system.write(std.posix.STDOUT_FILENO, text.ptr, text.len);
    } else |_| {
        if (std.fmt.allocPrint(std.heap.c_allocator, fmt, args)) |text| {
            defer std.heap.c_allocator.free(text);
            _ = std.posix.system.write(std.posix.STDOUT_FILENO, text.ptr, text.len);
        } else |_| {}
    }
}

fn field(parent: std.json.Value, key: []const u8, comptime tag: std.meta.Tag(std.json.Value)) ?@FieldType(std.json.Value, @tagName(tag)) {
    if (parent != .object) return null;
    const value = parent.object.get(key) orelse return null;
    if (value != tag) return null;
    return @field(value, @tagName(tag));
}

pub fn replyTimedOut(reply: std.json.Value) bool {
    if (reply != .object) return false;
    const wait = reply.object.get("WaitFor") orelse reply.object.get("WaitForFrame") orelse return false;
    return field(wait, "timed_out", .bool) orelse false;
}

pub fn printTextReply(reply: std.json.Value) void {
    if (reply == .string) return printOut("{s}\n", .{reply.string});
    if (reply != .object) return printOut("Handled\n", .{});
    const object = reply.object;
    if (object.get("Version")) |version| {
        if (version == .string) printOut("rediwm {s}\n", .{version.string});
        return;
    }
    if (object.get("Capabilities")) |value| return printCapabilities(value);
    if (object.get("Windows")) |value| return printWindows(value);
    if (object.get("Outputs")) |value| return printOutputs(value);
    if (object.get("FocusedWindow")) |value| return printFocusedWindow(value);
    if (object.get("Workspaces")) |value| return printWorkspaces(value);
    if (object.get("PanelStats")) |value| return printPanelStats(value);
    if (object.get("AudioState")) |value| return printAudioState(value);
    if (object.get("Screenshot")) |value| return printScreenshot(value);
    if (object.get("DescribeIPC")) |value| return printDescribeIPC(value);
    if (object.get("State")) |value| return printState(value);
    if (object.get("WindowDebug")) |value| return printWindowDebug(value);
    if (object.get("ShellState")) |value| return printShellState(value);
    if (object.get("InputState")) |value| return printInputState(value);
    if (object.get("HitTest")) |value| return printHitTest(value);
    if (object.get("SceneTree")) |value| return printSceneTree(value);
    if (object.get("LayerSurfaces")) |value| return printLayerSurfaces(value);
    if (object.get("WidgetTree")) |value| return printWidgetTree(value);
    if (object.get("ListPanels")) |value| return printListPanels(value);
    if (object.get("ConfigStatus")) |value| return printConfigStatus(value);
    if (object.get("RuntimeInfo")) |value| return printRuntimeInfo(value);
    if (object.get("PerformanceStats")) |value| return printPerformanceStats(value);
    if (object.get("WaitFor")) |value| return printWaitFor(value);
    if (object.get("WaitForFrame")) |value| return printWaitForFrame(value);
    if (object.get("DumpBuffer")) |value| return printDumpBuffer(value);
    if (object.get("SamplePixels")) |value| return printSamplePixels(value);
    if (object.get("WindowRules")) |value| return printWindowRules(value);
    if (object.get("MatchWindowRules")) |value| return printMatchWindowRules(value);
    if (object.get("NightLight")) |value| return printNightLight(value);
    if (object.get("KeyboardLayouts")) |state| return printOut("Keyboard layouts:\n{f}\n", .{std.json.fmt(state, .{ .whitespace = .indent_2 })});
    if (object.get("InputSources")) |state| return printOut("Input sources:\n{f}\n", .{std.json.fmt(state, .{ .whitespace = .indent_2 })});
    if (object.get("TextInput")) |state| return printOut("Text input:\n{f}\n", .{std.json.fmt(state, .{ .whitespace = .indent_2 })});
    if (object.get("Notifications")) |value| return printNotifications(value);
    printOut("Handled\n", .{});
}

fn printCapabilities(capabilities: std.json.Value) void {
    printOut("Capabilities:\n", .{});
    if (capabilities == .array) {
        for (capabilities.array.items) |capability| {
            if (capability == .string) printOut("  - {s}\n", .{capability.string});
        }
    }
}

fn printWindows(windows: std.json.Value) void {
    if (windows != .array) return;
    printOut("Windows ({d}):\n", .{windows.array.items.len});
    for (windows.array.items) |window| {
        if (window != .object) continue;
        const id = field(window, "id", .integer) orelse 0;
        const title = field(window, "title", .string) orelse "<no title>";
        const app = field(window, "app_id", .string) orelse "<no app_id>";
        const focused = field(window, "is_focused", .bool) orelse false;
        const urgent = field(window, "is_urgent", .bool) orelse false;
        const minimized = field(window, "is_minimized", .bool) orelse false;
        const x = field(window, "x", .integer) orelse 0;
        const y = field(window, "y", .integer) orelse 0;
        const width = field(window, "width", .integer) orelse 0;
        const height = field(window, "height", .integer) orelse 0;

        printOut("  [{d}] {s} ({s}) at ({d},{d}) size {d}x{d}{s}{s}{s}\n", .{
            id,
            title,
            app,
            x,
            y,
            width,
            height,
            if (focused) " [focused]" else "",
            if (minimized) " [minimized]" else "",
            if (urgent) " [urgent]" else "",
        });
    }
}

fn printOutputs(outputs: std.json.Value) void {
    if (outputs != .array) return;
    printOut("Outputs ({d}):\n", .{outputs.array.items.len});
    for (outputs.array.items) |output| {
        if (output != .object) continue;
        const name = field(output, "name", .string) orelse "?";
        const logical_width = field(output, "logical_width", .integer) orelse 0;
        const logical_height = field(output, "logical_height", .integer) orelse 0;
        const scale = field(output, "scale", .float) orelse 1.0;
        const focused = field(output, "is_focused", .bool) orelse false;
        printOut("  {s}: {d}x{d} @ scale {d:.1}{s}\n", .{ name, logical_width, logical_height, scale, if (focused) " [focused]" else "" });
    }
}

fn printFocusedWindow(focused_window: std.json.Value) void {
    if (focused_window == .null) {
        printOut("No window focused\n", .{});
    } else if (focused_window == .object) {
        const id = field(focused_window, "id", .integer) orelse 0;
        const title = field(focused_window, "title", .string) orelse "<no title>";
        printOut("Focused window [{d}]: {s}\n", .{ id, title });
    }
}

fn printWorkspaces(workspaces: std.json.Value) void {
    if (workspaces == .array) for (workspaces.array.items) |workspace| {
        if (workspace != .object) continue;
        const id = workspace.object.get("id") orelse continue;
        const name = workspace.object.get("name") orelse continue;
        if (id == .integer and name == .string) printOut("Workspace [{d}]: {s}\n", .{ id.integer, name.string });
    };
}

fn printPanelStats(panel_stats: std.json.Value) void {
    if (panel_stats != .object) return;
    const paints = field(panel_stats, "paints", .integer) orelse 0;
    const allocated = field(panel_stats, "allocated_bytes", .integer) orelse 0;
    const reused = field(panel_stats, "reused_bytes", .integer) orelse 0;
    const paint_ns = field(panel_stats, "paint_ns", .integer) orelse 0;
    printOut("Panel paints: {d}\nAllocated bytes: {d}\nReused bytes: {d}\nPaint ns: {d}\n", .{ paints, allocated, reused, paint_ns });
}

fn printAudioState(audio_state: std.json.Value) void {
    if (audio_state != .object) return;
    const volume = field(audio_state, "master_volume", .float) orelse 0;
    const muted = field(audio_state, "master_muted", .bool) orelse false;
    const sink = field(audio_state, "default_sink", .string) orelse "?";
    printOut("Output: {s}\nMaster volume: {d:.0}%{s}\n", .{ sink, volume * 100, if (muted) " (muted)" else "" });
    if (field(audio_state, "streams", .array)) |streams| {
        for (streams.items) |stream| {
            if (stream != .object) continue;
            const name = field(stream, "name", .string) orelse "?";
            const stream_volume = field(stream, "volume", .float) orelse 0;
            const stream_muted = field(stream, "muted", .bool) orelse false;
            printOut("  {s}: {d:.0}%{s}\n", .{ name, stream_volume * 100, if (stream_muted) " (muted)" else "" });
        }
    }
}

fn printScreenshot(screenshot: std.json.Value) void {
    if (screenshot != .object) return;
    const w = field(screenshot, "width", .integer) orelse 0;
    const h = field(screenshot, "height", .integer) orelse 0;
    const output_name = field(screenshot, "output_name", .string) orelse "?";
    const capture_mode = field(screenshot, "capture_mode", .string) orelse "?";
    const frame_seq = field(screenshot, "frame_seq", .integer) orelse 0;

    if (screenshot.object.get("path")) |path| {
        if (path == .string) {
            printOut("Screenshot saved: {s} ({d}x{d}, output {s}, mode {s}, frame {d})\n", .{ path.string, w, h, output_name, capture_mode, frame_seq });
            return;
        }
    }
    printOut("Screenshot {d}x{d} (output {s}, mode {s}, frame {d})\n", .{ w, h, output_name, capture_mode, frame_seq });
}

fn printRendererSetting(info: std.json.Value) void {
    const setting = field(info, "renderer_setting", .string) orelse return;
    const fallback = field(info, "renderer_fallback", .bool) orelse false;
    printOut("  Renderer setting: {s}{s}\n", .{ setting, if (fallback) " (using GLES2 after Vulkan fallback)" else "" });
}

fn printDescribeIPC(describe_ipc: std.json.Value) void {
    if (describe_ipc != .object) return;
    const backend = field(describe_ipc, "backend", .string) orelse "?";
    const renderer = field(describe_ipc, "renderer", .string) orelse "?";
    printOut("Compositor backend: {s}, renderer: {s}\n", .{ backend, renderer });
    printRendererSetting(describe_ipc);
    if (field(describe_ipc, "commands", .array)) |commands| {
        printOut("Available commands ({d}):\n", .{commands.items.len});
        for (commands.items) |command| {
            if (command != .object) continue;
            const name = field(command, "name", .string) orelse "?";
            const kind = field(command, "kind", .string) orelse "?";
            const description = field(command, "description", .string) orelse "";
            printOut("  [{s}] {s} - {s}\n", .{ kind, name, description });
        }
    }
}

fn printState(state: std.json.Value) void {
    if (state != .object) return;
    const seq = field(state, "seq", .integer) orelse 0;
    const session = field(state, "session_id", .string) orelse "";
    printOut("State (seq {d}, session {s}):\n", .{ seq, session });
    if (field(state, "windows", .array)) |windows| printOut("  Windows: {d} mapped\n", .{windows.items.len});
    if (field(state, "outputs", .array)) |outputs| printOut("  Outputs: {d} active\n", .{outputs.items.len});
    if (state.object.get("focused_window_id")) |focused_window_id| {
        if (focused_window_id == .integer) {
            printOut("  Focused window: [{d}]\n", .{focused_window_id.integer});
        } else {
            printOut("  Focused window: none\n", .{});
        }
    }
}

fn printWindowDebug(window_debug: std.json.Value) void {
    if (window_debug != .object) return;
    const id = field(window_debug, "id", .integer) orelse 0;
    const title = field(window_debug, "title", .string) orelse "<none>";
    const app = field(window_debug, "app_id", .string) orelse "<none>";
    const minimized = field(window_debug, "minimized", .bool) orelse false;
    const maximized = field(window_debug, "maximized", .bool) orelse false;
    const fullscreen = field(window_debug, "fullscreen", .bool) orelse false;
    const zoom = field(window_debug, "zoom_percent", .integer) orelse 100;
    const bw = field(window_debug, "buffer_width", .integer) orelse 0;
    const bh = field(window_debug, "buffer_height", .integer) orelse 0;
    const buffer_scale = field(window_debug, "buffer_scale", .float) orelse 1.0;
    printOut("Window [{d}] \"{s}\" (app: {s}):\n", .{ id, title, app });
    printOut("  State: minimized={}, maximized={}, fullscreen={}, zoom={d}%\n", .{ minimized, maximized, fullscreen, zoom });
    printOut("  Buffer: {d}x{d} @ scale {d:.1}\n", .{ bw, bh, buffer_scale });
    if (window_debug.object.get("client_box")) |client_box| {
        if (client_box == .object) {
            const cx = field(client_box, "x", .integer) orelse 0;
            const cy = field(client_box, "y", .integer) orelse 0;
            const cw = field(client_box, "width", .integer) orelse 0;
            const ch = field(client_box, "height", .integer) orelse 0;
            printOut("  Client box: ({d},{d}) {d}x{d}\n", .{ cx, cy, cw, ch });
        }
    }
}

fn printShellState(shell_state: std.json.Value) void {
    if (shell_state != .object) return;
    printOut("Shell State:\n", .{});
    const start_menu = shell_state.object.get("start_menu");
    printOut("  Start menu: {s}\n", .{if (start_menu != null and start_menu.? != .null) "open" else "closed"});
    const cc = shell_state.object.get("control_center");
    printOut("  Control center: {s}\n", .{if (cc != null and cc.? != .null) "open" else "closed"});
    const power_menu = shell_state.object.get("power_menu");
    printOut("  Power menu: {s}\n", .{if (power_menu != null and power_menu.? != .null) "open" else "closed"});
    if (field(shell_state, "taskbars", .array)) |taskbars| printOut("  Taskbars: {d} active\n", .{taskbars.items.len});
}

fn printInputState(input_state: std.json.Value) void {
    if (input_state != .object) return;
    const px = field(input_state, "pointer_x", .float) orelse 0;
    const py = field(input_state, "pointer_y", .float) orelse 0;
    const cursor_mode = field(input_state, "cursor_mode", .string) orelse "passthrough";
    printOut("Input State:\n", .{});
    printOut("  Pointer: ({d:.1}, {d:.1}) mode: {s}\n", .{ px, py, cursor_mode });
    if (field(input_state, "pointer_focused_window_id", .integer)) |pointer_window_id| printOut("  Pointer focus: [{d}]\n", .{pointer_window_id});
    if (field(input_state, "keyboard_focused_window_id", .integer)) |keyboard_window_id| printOut("  Keyboard focus: [{d}]\n", .{keyboard_window_id});
}

fn printHitTest(hit_test: std.json.Value) void {
    if (hit_test != .object) return;
    const target_type = field(hit_test, "target_type", .string) orelse "?";
    const lx = field(hit_test, "local_x", .float) orelse 0;
    const ly = field(hit_test, "local_y", .float) orelse 0;
    printOut("Hit Test: target={s} local=({d:.1},{d:.1})", .{ target_type, lx, ly });
    if (field(hit_test, "window_id", .integer)) |window_id| printOut(" window_id={d}", .{window_id});
    if (field(hit_test, "widget", .string)) |widget| printOut(" widget={s}", .{widget});
    if (field(hit_test, "output", .string)) |output| printOut(" output={s}", .{output});
    printOut("\n", .{});
}

fn printSceneTree(scene_tree: std.json.Value) void {
    if (scene_tree != .object) return;
    const total = field(scene_tree, "total_nodes", .integer) orelse 0;
    printOut("Scene Tree ({d} nodes):\n", .{total});
    if (field(scene_tree, "nodes", .array)) |nodes| {
        for (nodes.items) |node| {
            if (node != .object) continue;
            const id = field(node, "id", .integer) orelse 0;
            const role = field(node, "role", .string) orelse "?";
            const node_type = field(node, "node_type", .string) orelse "?";
            const enabled = field(node, "enabled", .bool) orelse false;
            const nx = field(node, "x", .integer) orelse 0;
            const ny = field(node, "y", .integer) orelse 0;
            printOut("  [{d}] {s} ({s}) at ({d},{d}) enabled={}\n", .{ id, role, node_type, nx, ny, enabled });
        }
    }
}

fn printLayerSurfaces(layer_surfaces: std.json.Value) void {
    if (layer_surfaces != .object) return;
    if (field(layer_surfaces, "surfaces", .array)) |surfaces| {
        printOut("Layer Surfaces ({d}):\n", .{surfaces.items.len});
        for (surfaces.items) |surface| {
            if (surface != .object) continue;
            const namespace = field(surface, "namespace", .string) orelse "?";
            const layer = field(surface, "layer", .string) orelse "?";
            const output = field(surface, "output", .string) orelse "?";
            printOut("  [{s}] {s} on {s}\n", .{ layer, namespace, output });
        }
    }
}

fn printWidgetTree(widget_tree: std.json.Value) void {
    if (widget_tree != .object) return;
    const panel = field(widget_tree, "panel", .string) orelse "?";
    printOut("Widget Tree ({s}):\n", .{panel});
    if (field(widget_tree, "widgets", .array)) |widgets| {
        for (widgets.items) |widget| {
            if (widget != .object) continue;
            const id = field(widget, "id", .integer) orelse 0;
            const role = field(widget, "role", .string) orelse "?";
            const label = field(widget, "label", .string) orelse "";
            const path = field(widget, "path", .string);
            if (path) |found_path| {
                printOut("  [{d}] {s} path={s} \"{s}\"\n", .{ id, role, found_path, label });
            } else {
                printOut("  [{d}] {s} \"{s}\"\n", .{ id, role, label });
            }
        }
    }
}

fn printListPanels(list_panels: std.json.Value) void {
    if (list_panels != .object) return;
    if (field(list_panels, "panels", .array)) |panels| {
        printOut("Panels:\n", .{});
        for (panels.items) |entry| {
            if (entry != .object) continue;
            const name = field(entry, "name", .string) orelse "?";
            const is_open = field(entry, "open", .bool) orelse false;
            printOut("  {s}: {s}\n", .{ name, if (is_open) "open" else "closed" });
        }
    }
}

fn printConfigStatus(config_status: std.json.Value) void {
    if (config_status != .object) return;
    const path = field(config_status, "config_path", .string) orelse "<default>";
    const generation = field(config_status, "generation", .integer) orelse 0;
    const result = field(config_status, "last_reload_result", .string) orelse "ok";
    printOut("Config: {s} (generation {d}, status: {s})\n", .{ path, generation, result });
    if (field(config_status, "last_reload_error", .string)) |err_val| printOut("  Error: {s}\n", .{err_val});
}

fn printRuntimeInfo(runtime_info: std.json.Value) void {
    if (runtime_info != .object) return;
    const compositor = field(runtime_info, "compositor", .string) orelse "rediwm";
    const version = field(runtime_info, "version", .string) orelse "0.1.0";
    const wlroots_version = field(runtime_info, "wlroots_version", .string) orelse "0.20";
    const backend = field(runtime_info, "backend", .string) orelse "?";
    const renderer = field(runtime_info, "renderer", .string) orelse "?";
    const session = field(runtime_info, "session_id", .string) orelse "";
    printOut("{s} {s} (wlroots {s}, backend: {s}, renderer: {s}, session: {s})\n", .{ compositor, version, wlroots_version, backend, renderer, session });
    printRendererSetting(runtime_info);
}

fn printPerformanceStats(performance_stats: std.json.Value) void {
    if (performance_stats != .object) return;
    if (field(performance_stats, "scope", .string)) |scope| {
        if (std.mem.eql(u8, scope, "clint-native")) {
            printOut("Performance Stats (Clint measured subset; omitted fields unavailable):\n{f}\n", .{std.json.fmt(performance_stats, .{ .whitespace = .indent_2 })});
            return;
        }
    }
    const commits = field(performance_stats, "output_commits", .integer) orelse 0;
    const failed = field(performance_stats, "output_failed_commits", .integer) orelse 0;
    const fps = if (performance_stats.object.get("fps")) |fps_value| switch (fps_value) {
        .float => |number| number,
        .integer => |i| @as(f64, @floatFromInt(i)),
        else => 0,
    } else 0;
    const frame_ms = if (performance_stats.object.get("frame_time_ms")) |frame_time_ms| switch (frame_time_ms) {
        .float => |number| number,
        .integer => |i| @as(f64, @floatFromInt(i)),
        else => 0,
    } else 0;
    const missed = field(performance_stats, "missed_frames", .integer) orelse 0;
    const titlebar_paints = field(performance_stats, "titlebar_paints", .integer) orelse 0;
    const footer_paints = field(performance_stats, "footer_paints", .integer) orelse 0;
    const edge_attempted = field(performance_stats, "edge_samples_attempted", .integer) orelse 0;
    const edge_succeeded = field(performance_stats, "edge_samples_succeeded", .integer) orelse 0;
    const edge_skipped = field(performance_stats, "edge_samples_skipped", .integer) orelse 0;
    const panel_paints = field(performance_stats, "panel_paints", .integer) orelse 0;
    printOut("Performance Stats:\n", .{});
    printOut("  {d:.1} commits/s, {d:.1} ms commit interval, {d} estimated missed\n", .{ fps, frame_ms, missed });
    if (performance_stats.object.get("frame_work")) |work| {
        if (work == .object) {
            inline for (.{ "cpu_frame", "taskbar_cpu", "chrome_cpu", "panels_cpu", "projection_cpu", "glass_cpu", "scene_commit_cpu", "gpu_elapsed" }) |name| {
                if (work.object.get(name)) |duration| {
                    if (duration == .object) {
                        printOut("  {s}: {f}\n", .{ name, std.json.fmt(duration, .{}) });
                    }
                }
            }
            if (work.object.get("gpu_timing_available")) |available| {
                if (available == .bool and !available.bool)
                    printOut("  GPU timing unavailable on this renderer\n", .{});
            }
        }
    }
    printOut("  Output commits: {d} (failed: {d})\n", .{ commits, failed });
    printOut("  Titlebar paints: {d}, Footer paints: {d}\n", .{ titlebar_paints, footer_paints });
    printOut("  Edge samples: {d} attempted, {d} succeeded, {d} skipped\n", .{ edge_attempted, edge_succeeded, edge_skipped });
    printOut("  Panel paints: {d}\n", .{panel_paints});
}

fn printWaitFor(wait_for: std.json.Value) void {
    if (wait_for != .object) return;
    const condition = field(wait_for, "condition", .string) orelse "?";
    const elapsed_ms = field(wait_for, "elapsed_ms", .integer) orelse 0;
    const timed_out = field(wait_for, "timed_out", .bool) orelse false;
    if (timed_out) {
        printOut("Wait condition '{s}' timed out after {d}ms\n", .{ condition, elapsed_ms });
    } else {
        printOut("Wait condition '{s}' satisfied in {d}ms\n", .{ condition, elapsed_ms });
    }
}

fn printWaitForFrame(wait_for_frame: std.json.Value) void {
    if (wait_for_frame != .object) return;
    const output = field(wait_for_frame, "output", .string) orelse "?";
    const elapsed_ms = field(wait_for_frame, "elapsed_ms", .integer) orelse 0;
    const timed_out = field(wait_for_frame, "timed_out", .bool) orelse false;
    if (timed_out) {
        printOut("Wait for frame on {s} timed out after {d}ms\n", .{ output, elapsed_ms });
    } else {
        const frame_seq = field(wait_for_frame, "frame_seq", .integer) orelse 0;
        printOut("Frame {d} rendered on {s} in {d}ms\n", .{ frame_seq, output, elapsed_ms });
    }
}

fn printDumpBuffer(dump_buffer: std.json.Value) void {
    if (dump_buffer != .object) return;
    const target = field(dump_buffer, "target", .string) orelse "?";
    const w = field(dump_buffer, "width", .integer) orelse 0;
    const h = field(dump_buffer, "height", .integer) orelse 0;
    const stride = field(dump_buffer, "stride", .integer) orelse 0;
    printOut("Dumped buffer ({s}): {d}x{d}, stride {d}\n", .{ target, w, h, stride });
}

fn printSamplePixels(sample_pixels: std.json.Value) void {
    if (sample_pixels != .object) return;
    const output = field(sample_pixels, "output", .string) orelse "?";
    const w = field(sample_pixels, "width", .integer) orelse 0;
    const h = field(sample_pixels, "height", .integer) orelse 0;
    printOut("Sampled {d}x{d} pixels on {s}\n", .{ w, h, output });
}

fn printWindowRules(window_rules: std.json.Value) void {
    if (window_rules != .object) return;
    const window_id = field(window_rules, "window_id", .integer) orelse 0;
    printOut("Window Rules for [{d}]:\n", .{window_id});
    printMatchedRules(window_rules);
    if (field(window_rules, "resolved_before_app_id", .bool)) |resolved| printOut("  Resolved before app_id: {}\n", .{resolved});
}

fn printMatchWindowRules(match_window_rules: std.json.Value) void {
    if (match_window_rules != .object) return;
    printOut("Match Window Rules:\n", .{});
    printMatchedRules(match_window_rules);
}

fn printNightLight(night_light: std.json.Value) void {
    if (night_light != .object) return;
    const enabled = field(night_light, "enabled", .bool) orelse false;
    const schedule = field(night_light, "schedule", .string) orelse "?";
    const phase = field(night_light, "phase", .string) orelse "?";
    const current_temperature = field(night_light, "temperature", .integer) orelse 0;
    const overridden = field(night_light, "clock_overridden", .bool) orelse false;
    printOut("Night Light: {s} (schedule: {s}, phase: {s}, temp: {d}K", .{
        if (enabled) "enabled" else "disabled",
        schedule,
        phase,
        current_temperature,
    });
    if (overridden) {
        printOut(", clock overridden", .{});
    }
    if (night_light.object.get("next_change_unix")) |next_change_unix| {
        if (next_change_unix == .integer) {
            printOut(", next change: {d}", .{next_change_unix.integer});
        }
    }
    printOut(")\n", .{});
    if (field(night_light, "outputs", .array)) |outputs| {
        for (outputs.items) |output| {
            if (output != .object) continue;
            const name = field(output, "name", .string) orelse "?";
            const gamma_size = field(output, "gamma_size", .integer) orelse 0;
            const on = field(output, "night_light", .bool) orelse false;
            const temperature = field(output, "temperature", .integer) orelse 0;
            const status = field(output, "status", .string) orelse "?";
            printOut("  {s}: status={s} gamma_size={d} night_light={s} temp={d}K", .{
                name,
                status,
                gamma_size,
                if (on) "on" else "off",
                temperature,
            });
            if (output.object.get("gamma")) |gamma| {
                if (gamma == .float) {
                    printOut(" gamma={d:.2}", .{gamma.float});
                } else if (gamma == .integer) {
                    printOut(" gamma={d:.1}", .{@as(f64, @floatFromInt(gamma.integer))});
                }
            }
            printOut("\n", .{});
        }
    }
}

fn printNotifications(notifications: std.json.Value) void {
    if (notifications != .object) return;
    const dnd = field(notifications, "dnd", .bool) orelse false;
    printOut("Notifications (DND: {s}):\n", .{if (dnd) "on" else "off"});
    if (field(notifications, "toasts", .array)) |toasts| {
        printOut("Active Toasts ({d}):\n", .{toasts.items.len});
        for (toasts.items) |item| {
            if (item != .object) continue;
            const id = field(item, "id", .integer) orelse 0;
            const app = field(item, "app_name", .string) orelse "";
            const summary = field(item, "summary", .string) orelse "";
            printOut("  [{d}] {s}: {s}\n", .{ id, app, summary });
        }
    }
}

fn printMatchedRules(rules: std.json.Value) void {
    if (field(rules, "matched_rules", .array)) |matched_rules| {
        printOut("  Matched rules: [", .{});
        for (matched_rules.items, 0..) |item, i| {
            if (i > 0) printOut(", ", .{});
            if (item == .integer) printOut("{d}", .{item.integer});
        }
        printOut("]\n", .{});
    }
    if (rules.object.get("open")) |open| {
        printOut("  Open rules: {f}\n", .{std.json.fmt(open, .{})});
    }
    if (rules.object.get("live")) |live| {
        printOut("  Live rules: {f}\n", .{std.json.fmt(live, .{})});
    }
}
