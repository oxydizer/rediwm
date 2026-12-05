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

fn printRendererSetting(info: std.json.Value) void {
    const setting = info.object.get("renderer_setting") orelse return;
    if (setting != .string) return;
    const fallback = info.object.get("renderer_fallback");
    printOut("  Renderer setting: {s}{s}\n", .{ setting.string, if (fallback != null and fallback.? == .bool and fallback.?.bool) " (using GLES2 after Vulkan fallback)" else "" });
}

pub fn printTextReply(val: std.json.Value) void {
    switch (val) {
        .string => |string| printOut("{s}\n", .{string}),
        .object => |obj| {
            if (obj.get("Version")) |version| {
                if (version == .string) printOut("rediwm {s}\n", .{version.string});
            } else if (obj.get("Capabilities")) |caps| {
                printOut("Capabilities:\n", .{});
                if (caps == .array) {
                    for (caps.array.items) |c_val| {
                        if (c_val == .string) printOut("  - {s}\n", .{c_val.string});
                    }
                }
            } else if (obj.get("Windows")) |wins| {
                if (wins == .array) {
                    printOut("Windows ({d}):\n", .{wins.array.items.len});
                    for (wins.array.items) |w| {
                        if (w == .object) {
                            const id = if (w.object.get("id")) |i| if (i == .integer) i.integer else 0 else 0;
                            const title = if (w.object.get("title")) |title_value| if (title_value == .string) title_value.string else "<no title>" else "<no title>";
                            const app = if (w.object.get("app_id")) |app_id| if (app_id == .string) app_id.string else "<no app_id>" else "<no app_id>";
                            const focused = if (w.object.get("is_focused")) |is_focused| if (is_focused == .bool) is_focused.bool else false else false;
                            const urgent = if (w.object.get("is_urgent")) |is_urgent| if (is_urgent == .bool) is_urgent.bool else false else false;
                            const min = if (w.object.get("is_minimized")) |is_minimized| if (is_minimized == .bool) is_minimized.bool else false else false;
                            const x = if (w.object.get("x")) |i| if (i == .integer) i.integer else 0 else 0;
                            const y = if (w.object.get("y")) |i| if (i == .integer) i.integer else 0 else 0;
                            const w_px = if (w.object.get("width")) |i| if (i == .integer) i.integer else 0 else 0;
                            const h_px = if (w.object.get("height")) |i| if (i == .integer) i.integer else 0 else 0;

                            printOut("  [{d}] {s} ({s}) at ({d},{d}) size {d}x{d}{s}{s}{s}\n", .{
                                id,
                                title,
                                app,
                                x,
                                y,
                                w_px,
                                h_px,
                                if (focused) " [focused]" else "",
                                if (min) " [minimized]" else "",
                                if (urgent) " [urgent]" else "",
                            });
                        }
                    }
                }
            } else if (obj.get("Outputs")) |outs| {
                if (outs == .array) {
                    printOut("Outputs ({d}):\n", .{outs.array.items.len});
                    for (outs.array.items) |output| {
                        if (output == .object) {
                            const name = if (output.object.get("name")) |name_value| if (name_value == .string) name_value.string else "?" else "?";
                            const lw = if (output.object.get("logical_width")) |i| if (i == .integer) i.integer else 0 else 0;
                            const lh = if (output.object.get("logical_height")) |i| if (i == .integer) i.integer else 0 else 0;
                            const scale = if (output.object.get("scale")) |scale_value| if (scale_value == .float) scale_value.float else 1.0 else 1.0;
                            const focused = if (output.object.get("is_focused")) |is_focused| if (is_focused == .bool) is_focused.bool else false else false;
                            printOut("  {s}: {d}x{d} @ scale {d:.1}{s}\n", .{ name, lw, lh, scale, if (focused) " [focused]" else "" });
                        }
                    }
                }
            } else if (obj.get("FocusedWindow")) |focused_window| {
                if (focused_window == .null) {
                    printOut("No window focused\n", .{});
                } else if (focused_window == .object) {
                    const id = if (focused_window.object.get("id")) |i| if (i == .integer) i.integer else 0 else 0;
                    const title = if (focused_window.object.get("title")) |title_value| if (title_value == .string) title_value.string else "<no title>" else "<no title>";
                    printOut("Focused window [{d}]: {s}\n", .{ id, title });
                }
            } else if (obj.get("Workspaces")) |workspaces| {
                if (workspaces == .array) for (workspaces.array.items) |workspace| {
                    if (workspace != .object) continue;
                    const id = workspace.object.get("id") orelse continue;
                    const name = workspace.object.get("name") orelse continue;
                    if (id == .integer and name == .string) printOut("Workspace [{d}]: {s}\n", .{ id.integer, name.string });
                };
            } else if (obj.get("PanelStats")) |panel_stats| {
                if (panel_stats == .object) {
                    const paints = if (panel_stats.object.get("paints")) |paints_value| if (paints_value == .integer) paints_value.integer else 0 else 0;
                    const allocated = if (panel_stats.object.get("allocated_bytes")) |allocated_bytes| if (allocated_bytes == .integer) allocated_bytes.integer else 0 else 0;
                    const reused = if (panel_stats.object.get("reused_bytes")) |reused_bytes| if (reused_bytes == .integer) reused_bytes.integer else 0 else 0;
                    const paint_ns = if (panel_stats.object.get("paint_ns")) |paint_ns_value| if (paint_ns_value == .integer) paint_ns_value.integer else 0 else 0;
                    printOut("Panel paints: {d}\nAllocated bytes: {d}\nReused bytes: {d}\nPaint ns: {d}\n", .{ paints, allocated, reused, paint_ns });
                }
            } else if (obj.get("AudioState")) |audio_state| {
                if (audio_state == .object) {
                    const vol = if (audio_state.object.get("master_volume")) |master_volume| if (master_volume == .float) master_volume.float else 0 else 0;
                    const muted = if (audio_state.object.get("master_muted")) |master_muted| if (master_muted == .bool) master_muted.bool else false else false;
                    const sink = if (audio_state.object.get("default_sink")) |default_sink| if (default_sink == .string) default_sink.string else "?" else "?";
                    printOut("Output: {s}\nMaster volume: {d:.0}%{s}\n", .{ sink, vol * 100, if (muted) " (muted)" else "" });
                    if (audio_state.object.get("streams")) |streams| {
                        if (streams == .array) {
                            for (streams.array.items) |stream| {
                                if (stream != .object) continue;
                                const name = if (stream.object.get("name")) |name_value| if (name_value == .string) name_value.string else "?" else "?";
                                const svol = if (stream.object.get("volume")) |volume| if (volume == .float) volume.float else 0 else 0;
                                const smuted = if (stream.object.get("muted")) |muted_value| if (muted_value == .bool) muted_value.bool else false else false;
                                printOut("  {s}: {d:.0}%{s}\n", .{ name, svol * 100, if (smuted) " (muted)" else "" });
                            }
                        }
                    }
                }
            } else if (obj.get("Screenshot")) |screenshot| {
                if (screenshot == .object) {
                    const w = if (screenshot.object.get("width")) |i| if (i == .integer) i.integer else 0 else 0;
                    const h = if (screenshot.object.get("height")) |i| if (i == .integer) i.integer else 0 else 0;
                    const out_n = if (screenshot.object.get("output_name")) |output_name| if (output_name == .string) output_name.string else "?" else "?";
                    const mode_s = if (screenshot.object.get("capture_mode")) |capture_mode| if (capture_mode == .string) capture_mode.string else "?" else "?";
                    const seq = if (screenshot.object.get("frame_seq")) |frame_seq| if (frame_seq == .integer) frame_seq.integer else 0 else 0;

                    if (screenshot.object.get("path")) |path| {
                        if (path == .string) {
                            printOut("Screenshot saved: {s} ({d}x{d}, output {s}, mode {s}, frame {d})\n", .{ path.string, w, h, out_n, mode_s, seq });
                            return;
                        }
                    }
                    printOut("Screenshot {d}x{d} (output {s}, mode {s}, frame {d})\n", .{ w, h, out_n, mode_s, seq });
                }
            } else if (obj.get("DescribeIPC")) |describe_ipc| {
                if (describe_ipc == .object) {
                    const backend = if (describe_ipc.object.get("backend")) |b| if (b == .string) b.string else "?" else "?";
                    const renderer = if (describe_ipc.object.get("renderer")) |r| if (r == .string) r.string else "?" else "?";
                    printOut("Compositor backend: {s}, renderer: {s}\n", .{ backend, renderer });
                    printRendererSetting(describe_ipc);
                    if (describe_ipc.object.get("commands")) |cmds| {
                        if (cmds == .array) {
                            printOut("Available commands ({d}):\n", .{cmds.array.items.len});
                            for (cmds.array.items) |cmd| {
                                if (cmd == .object) {
                                    const name = if (cmd.object.get("name")) |name_value| if (name_value == .string) name_value.string else "?" else "?";
                                    const kind = if (cmd.object.get("kind")) |k| if (k == .string) k.string else "?" else "?";
                                    const desc = if (cmd.object.get("description")) |description| if (description == .string) description.string else "" else "";
                                    printOut("  [{s}] {s} - {s}\n", .{ kind, name, desc });
                                }
                            }
                        }
                    }
                }
            } else if (obj.get("State")) |state| {
                if (state == .object) {
                    const seq = if (state.object.get("seq")) |seq_value| if (seq_value == .integer) seq_value.integer else 0 else 0;
                    const session = if (state.object.get("session_id")) |session_id| if (session_id == .string) session_id.string else "" else "";
                    printOut("State (seq {d}, session {s}):\n", .{ seq, session });
                    if (state.object.get("windows")) |w| {
                        if (w == .array) printOut("  Windows: {d} mapped\n", .{w.array.items.len});
                    }
                    if (state.object.get("outputs")) |outputs| {
                        if (outputs == .array) printOut("  Outputs: {d} active\n", .{outputs.array.items.len});
                    }
                    if (state.object.get("focused_window_id")) |focused_window_id| {
                        if (focused_window_id == .integer) {
                            printOut("  Focused window: [{d}]\n", .{focused_window_id.integer});
                        } else {
                            printOut("  Focused window: none\n", .{});
                        }
                    }
                }
            } else if (obj.get("WindowDebug")) |window_debug| {
                if (window_debug == .object) {
                    const id = if (window_debug.object.get("id")) |i| if (i == .integer) i.integer else 0 else 0;
                    const title = if (window_debug.object.get("title")) |title_value| if (title_value == .string) title_value.string else "<none>" else "<none>";
                    const app = if (window_debug.object.get("app_id")) |app_id| if (app_id == .string) app_id.string else "<none>" else "<none>";
                    const min = if (window_debug.object.get("minimized")) |minimized| if (minimized == .bool) minimized.bool else false else false;
                    const max = if (window_debug.object.get("maximized")) |maximized| if (maximized == .bool) maximized.bool else false else false;
                    const fullscreen = if (window_debug.object.get("fullscreen")) |fullscreen_value| if (fullscreen_value == .bool) fullscreen_value.bool else false else false;
                    const zoom = if (window_debug.object.get("zoom_percent")) |zoom_percent| if (zoom_percent == .integer) zoom_percent.integer else 100 else 100;
                    const bw = if (window_debug.object.get("buffer_width")) |w| if (w == .integer) w.integer else 0 else 0;
                    const bh = if (window_debug.object.get("buffer_height")) |h| if (h == .integer) h.integer else 0 else 0;
                    const bscale = if (window_debug.object.get("buffer_scale")) |buffer_scale| if (buffer_scale == .float) buffer_scale.float else 1.0 else 1.0;
                    printOut("Window [{d}] \"{s}\" (app: {s}):\n", .{ id, title, app });
                    printOut("  State: minimized={}, maximized={}, fullscreen={}, zoom={d}%\n", .{ min, max, fullscreen, zoom });
                    printOut("  Buffer: {d}x{d} @ scale {d:.1}\n", .{ bw, bh, bscale });
                    if (window_debug.object.get("client_box")) |client_box| {
                        if (client_box == .object) {
                            const cx = if (client_box.object.get("x")) |value| if (value == .integer) value.integer else 0 else 0;
                            const cy = if (client_box.object.get("y")) |value| if (value == .integer) value.integer else 0 else 0;
                            const cw = if (client_box.object.get("width")) |width| if (width == .integer) width.integer else 0 else 0;
                            const ch = if (client_box.object.get("height")) |height| if (height == .integer) height.integer else 0 else 0;
                            printOut("  Client box: ({d},{d}) {d}x{d}\n", .{ cx, cy, cw, ch });
                        }
                    }
                }
            } else if (obj.get("ShellState")) |shell_state| {
                if (shell_state == .object) {
                    printOut("Shell State:\n", .{});
                    const start_menu = shell_state.object.get("start_menu");
                    printOut("  Start menu: {s}\n", .{if (start_menu != null and start_menu.? != .null) "open" else "closed"});
                    const cc = shell_state.object.get("control_center");
                    printOut("  Control center: {s}\n", .{if (cc != null and cc.? != .null) "open" else "closed"});
                    const power_menu = shell_state.object.get("power_menu");
                    printOut("  Power menu: {s}\n", .{if (power_menu != null and power_menu.? != .null) "open" else "closed"});
                    if (shell_state.object.get("taskbars")) |taskbars| {
                        if (taskbars == .array) printOut("  Taskbars: {d} active\n", .{taskbars.array.items.len});
                    }
                }
            } else if (obj.get("InputState")) |input_state| {
                if (input_state == .object) {
                    const px = if (input_state.object.get("pointer_x")) |x| if (x == .float) x.float else 0 else 0;
                    const py = if (input_state.object.get("pointer_y")) |y| if (y == .float) y.float else 0 else 0;
                    const cursor_mode = if (input_state.object.get("cursor_mode")) |cursor_mode_value| if (cursor_mode_value == .string) cursor_mode_value.string else "passthrough" else "passthrough";
                    printOut("Input State:\n", .{});
                    printOut("  Pointer: ({d:.1}, {d:.1}) mode: {s}\n", .{ px, py, cursor_mode });
                    if (input_state.object.get("pointer_focused_window_id")) |p_id| {
                        if (p_id == .integer) printOut("  Pointer focus: [{d}]\n", .{p_id.integer});
                    }
                    if (input_state.object.get("keyboard_focused_window_id")) |k_id| {
                        if (k_id == .integer) printOut("  Keyboard focus: [{d}]\n", .{k_id.integer});
                    }
                }
            } else if (obj.get("HitTest")) |hit_test| {
                if (hit_test == .object) {
                    const target_type = if (hit_test.object.get("target_type")) |target_type_value| if (target_type_value == .string) target_type_value.string else "?" else "?";
                    const lx = if (hit_test.object.get("local_x")) |x| if (x == .float) x.float else 0 else 0;
                    const ly = if (hit_test.object.get("local_y")) |y| if (y == .float) y.float else 0 else 0;
                    printOut("Hit Test: target={s} local=({d:.1},{d:.1})", .{ target_type, lx, ly });
                    if (hit_test.object.get("window_id")) |w| {
                        if (w == .integer) printOut(" window_id={d}", .{w.integer});
                    }
                    if (hit_test.object.get("widget")) |widget| {
                        if (widget == .string) printOut(" widget={s}", .{widget.string});
                    }
                    if (hit_test.object.get("output")) |out| {
                        if (out == .string) printOut(" output={s}", .{out.string});
                    }
                    printOut("\n", .{});
                }
            } else if (obj.get("SceneTree")) |scene_tree| {
                if (scene_tree == .object) {
                    const total = if (scene_tree.object.get("total_nodes")) |total_nodes| if (total_nodes == .integer) total_nodes.integer else 0 else 0;
                    printOut("Scene Tree ({d} nodes):\n", .{total});
                    if (scene_tree.object.get("nodes")) |nodes| {
                        if (nodes == .array) {
                            for (nodes.array.items) |node| {
                                if (node == .object) {
                                    const id = if (node.object.get("id")) |i| if (i == .integer) i.integer else 0 else 0;
                                    const role = if (node.object.get("role")) |r| if (r == .string) r.string else "?" else "?";
                                    const ntype = if (node.object.get("node_type")) |node_type| if (node_type == .string) node_type.string else "?" else "?";
                                    const enabled = if (node.object.get("enabled")) |enabled_value| if (enabled_value == .bool) enabled_value.bool else false else false;
                                    const nx = if (node.object.get("x")) |x| if (x == .integer) x.integer else 0 else 0;
                                    const ny = if (node.object.get("y")) |y| if (y == .integer) y.integer else 0 else 0;
                                    printOut("  [{d}] {s} ({s}) at ({d},{d}) enabled={}\n", .{ id, role, ntype, nx, ny, enabled });
                                }
                            }
                        }
                    }
                }
            } else if (obj.get("LayerSurfaces")) |layer_surfaces| {
                if (layer_surfaces == .object) {
                    if (layer_surfaces.object.get("surfaces")) |surfs| {
                        if (surfs == .array) {
                            printOut("Layer Surfaces ({d}):\n", .{surfs.array.items.len});
                            for (surfs.array.items) |surf| {
                                if (surf == .object) {
                                    const ns = if (surf.object.get("namespace")) |namespace| if (namespace == .string) namespace.string else "?" else "?";
                                    const layer = if (surf.object.get("layer")) |layer_value| if (layer_value == .string) layer_value.string else "?" else "?";
                                    const out = if (surf.object.get("output")) |output| if (output == .string) output.string else "?" else "?";
                                    printOut("  [{s}] {s} on {s}\n", .{ layer, ns, out });
                                }
                            }
                        }
                    }
                }
            } else if (obj.get("WidgetTree")) |widget_tree| {
                if (widget_tree == .object) {
                    const pnl = if (widget_tree.object.get("panel")) |panel| if (panel == .string) panel.string else "?" else "?";
                    printOut("Widget Tree ({s}):\n", .{pnl});
                    if (widget_tree.object.get("widgets")) |w_arr| {
                        if (w_arr == .array) {
                            for (w_arr.array.items) |w| {
                                if (w == .object) {
                                    const id = if (w.object.get("id")) |i| if (i == .integer) i.integer else 0 else 0;
                                    const role = if (w.object.get("role")) |r| if (r == .string) r.string else "?" else "?";
                                    const label = if (w.object.get("label")) |label_value| if (label_value == .string) label_value.string else "" else "";
                                    const path = if (w.object.get("path")) |path_value| if (path_value == .string) path_value.string else null else null;
                                    if (path) |found_path| {
                                        printOut("  [{d}] {s} path={s} \"{s}\"\n", .{ id, role, found_path, label });
                                    } else {
                                        printOut("  [{d}] {s} \"{s}\"\n", .{ id, role, label });
                                    }
                                }
                            }
                        }
                    }
                }
            } else if (obj.get("ListPanels")) |list_panels| {
                if (list_panels == .object) {
                    if (list_panels.object.get("panels")) |p_arr| {
                        if (p_arr == .array) {
                            printOut("Panels:\n", .{});
                            for (p_arr.array.items) |entry| {
                                if (entry == .object) {
                                    const name = if (entry.object.get("name")) |name_value| if (name_value == .string) name_value.string else "?" else "?";
                                    const is_open = if (entry.object.get("open")) |open| if (open == .bool) open.bool else false else false;
                                    printOut("  {s}: {s}\n", .{ name, if (is_open) "open" else "closed" });
                                }
                            }
                        }
                    }
                }
            } else if (obj.get("ConfigStatus")) |config_status| {
                if (config_status == .object) {
                    const path = if (config_status.object.get("config_path")) |config_path| if (config_path == .string) config_path.string else "<default>" else "<default>";
                    const gen = if (config_status.object.get("generation")) |g| if (g == .integer) g.integer else 0 else 0;
                    const res = if (config_status.object.get("last_reload_result")) |r| if (r == .string) r.string else "ok" else "ok";
                    printOut("Config: {s} (generation {d}, status: {s})\n", .{ path, gen, res });
                    if (config_status.object.get("last_reload_error")) |err_val| {
                        if (err_val == .string) printOut("  Error: {s}\n", .{err_val.string});
                    }
                }
            } else if (obj.get("RuntimeInfo")) |runtime_info| {
                if (runtime_info == .object) {
                    const comp = if (runtime_info.object.get("compositor")) |c_val| if (c_val == .string) c_val.string else "rediwm" else "rediwm";
                    const ver = if (runtime_info.object.get("version")) |version| if (version == .string) version.string else "0.1.0" else "0.1.0";
                    const wlv = if (runtime_info.object.get("wlroots_version")) |w| if (w == .string) w.string else "0.20" else "0.20";
                    const backend = if (runtime_info.object.get("backend")) |b| if (b == .string) b.string else "?" else "?";
                    const renderer = if (runtime_info.object.get("renderer")) |r| if (r == .string) r.string else "?" else "?";
                    const session = if (runtime_info.object.get("session_id")) |session_id| if (session_id == .string) session_id.string else "" else "";
                    printOut("{s} {s} (wlroots {s}, backend: {s}, renderer: {s}, session: {s})\n", .{ comp, ver, wlv, backend, renderer, session });
                    printRendererSetting(runtime_info);
                }
            } else if (obj.get("PerformanceStats")) |performance_stats| {
                if (performance_stats == .object) {
                    const commits = if (performance_stats.object.get("output_commits")) |c_val| if (c_val == .integer) c_val.integer else 0 else 0;
                    const failed = if (performance_stats.object.get("output_failed_commits")) |output_failed_commits| if (output_failed_commits == .integer) output_failed_commits.integer else 0 else 0;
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
                    const missed = if (performance_stats.object.get("missed_frames")) |missed_frames| if (missed_frames == .integer) missed_frames.integer else 0 else 0;
                    const tb_paints = if (performance_stats.object.get("titlebar_paints")) |titlebar_paints| if (titlebar_paints == .integer) titlebar_paints.integer else 0 else 0;
                    const ft_paints = if (performance_stats.object.get("footer_paints")) |footer_paints| if (footer_paints == .integer) footer_paints.integer else 0 else 0;
                    const edge_att = if (performance_stats.object.get("edge_samples_attempted")) |edge_samples_attempted| if (edge_samples_attempted == .integer) edge_samples_attempted.integer else 0 else 0;
                    const edge_ok = if (performance_stats.object.get("edge_samples_succeeded")) |edge_samples_succeeded| if (edge_samples_succeeded == .integer) edge_samples_succeeded.integer else 0 else 0;
                    const edge_skip = if (performance_stats.object.get("edge_samples_skipped")) |edge_samples_skipped| if (edge_samples_skipped == .integer) edge_samples_skipped.integer else 0 else 0;
                    const pnl_paints = if (performance_stats.object.get("panel_paints")) |panel_paints| if (panel_paints == .integer) panel_paints.integer else 0 else 0;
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
                    printOut("  Titlebar paints: {d}, Footer paints: {d}\n", .{ tb_paints, ft_paints });
                    printOut("  Edge samples: {d} attempted, {d} succeeded, {d} skipped\n", .{ edge_att, edge_ok, edge_skip });
                    printOut("  Panel paints: {d}\n", .{pnl_paints});
                }
            } else if (obj.get("WaitFor")) |wait_for| {
                if (wait_for == .object) {
                    const cond = if (wait_for.object.get("condition")) |c_val| if (c_val == .string) c_val.string else "?" else "?";
                    const elapsed = if (wait_for.object.get("elapsed_ms")) |elapsed_ms| if (elapsed_ms == .integer) elapsed_ms.integer else 0 else 0;
                    const timed_out = if (wait_for.object.get("timed_out")) |timed_out_value| if (timed_out_value == .bool) timed_out_value.bool else false else false;
                    if (timed_out) {
                        printOut("Wait condition '{s}' timed out after {d}ms\n", .{ cond, elapsed });
                    } else {
                        printOut("Wait condition '{s}' satisfied in {d}ms\n", .{ cond, elapsed });
                    }
                }
            } else if (obj.get("WaitForFrame")) |wff| {
                if (wff == .object) {
                    const out = if (wff.object.get("output")) |output| if (output == .string) output.string else "?" else "?";
                    const seq = if (wff.object.get("frame_seq")) |frame_seq| if (frame_seq == .integer) frame_seq.integer else 0 else 0;
                    const elapsed = if (wff.object.get("elapsed_ms")) |elapsed_ms| if (elapsed_ms == .integer) elapsed_ms.integer else 0 else 0;
                    const timed_out = if (wff.object.get("timed_out")) |timed_out_value| if (timed_out_value == .bool) timed_out_value.bool else false else false;
                    if (timed_out) {
                        printOut("Wait for frame on {s} timed out after {d}ms\n", .{ out, elapsed });
                    } else {
                        printOut("Frame {d} rendered on {s} in {d}ms\n", .{ seq, out, elapsed });
                    }
                }
            } else if (obj.get("DumpBuffer")) |dump_buffer| {
                if (dump_buffer == .object) {
                    const tgt = if (dump_buffer.object.get("target")) |target| if (target == .string) target.string else "?" else "?";
                    const w = if (dump_buffer.object.get("width")) |width| if (width == .integer) width.integer else 0 else 0;
                    const h = if (dump_buffer.object.get("height")) |height| if (height == .integer) height.integer else 0 else 0;
                    const stride = if (dump_buffer.object.get("stride")) |stride_value| if (stride_value == .integer) stride_value.integer else 0 else 0;
                    printOut("Dumped buffer ({s}): {d}x{d}, stride {d}\n", .{ tgt, w, h, stride });
                }
            } else if (obj.get("SamplePixels")) |sample_pixels| {
                if (sample_pixels == .object) {
                    const out = if (sample_pixels.object.get("output")) |output| if (output == .string) output.string else "?" else "?";
                    const w = if (sample_pixels.object.get("width")) |width| if (width == .integer) width.integer else 0 else 0;
                    const h = if (sample_pixels.object.get("height")) |height| if (height == .integer) height.integer else 0 else 0;
                    printOut("Sampled {d}x{d} pixels on {s}\n", .{ w, h, out });
                }
            } else if (obj.get("WindowRules")) |window_rules| {
                if (window_rules == .object) {
                    const wid = if (window_rules.object.get("window_id")) |w| if (w == .integer) w.integer else 0 else 0;
                    printOut("Window Rules for [{d}]:\n", .{wid});
                    if (window_rules.object.get("matched_rules")) |matched_rules| {
                        if (matched_rules == .array) {
                            printOut("  Matched rules: [", .{});
                            for (matched_rules.array.items, 0..) |item, i| {
                                if (i > 0) printOut(", ", .{});
                                if (item == .integer) printOut("{d}", .{item.integer});
                            }
                            printOut("]\n", .{});
                        }
                    }
                    if (window_rules.object.get("open")) |open| {
                        printOut("  Open rules: {f}\n", .{std.json.fmt(open, .{})});
                    }
                    if (window_rules.object.get("live")) |live| {
                        printOut("  Live rules: {f}\n", .{std.json.fmt(live, .{})});
                    }
                    if (window_rules.object.get("resolved_before_app_id")) |r| {
                        if (r == .bool) printOut("  Resolved before app_id: {}\n", .{r.bool});
                    }
                }
            } else if (obj.get("MatchWindowRules")) |mwr| {
                if (mwr == .object) {
                    printOut("Match Window Rules:\n", .{});
                    if (mwr.object.get("matched_rules")) |matched_rules| {
                        if (matched_rules == .array) {
                            printOut("  Matched rules: [", .{});
                            for (matched_rules.array.items, 0..) |item, i| {
                                if (i > 0) printOut(", ", .{});
                                if (item == .integer) printOut("{d}", .{item.integer});
                            }
                            printOut("]\n", .{});
                        }
                    }
                    if (mwr.object.get("open")) |open| {
                        printOut("  Open rules: {f}\n", .{std.json.fmt(open, .{})});
                    }
                    if (mwr.object.get("live")) |live| {
                        printOut("  Live rules: {f}\n", .{std.json.fmt(live, .{})});
                    }
                }
            } else if (obj.get("NightLight")) |night_light| {
                if (night_light == .object) {
                    const enabled = if (night_light.object.get("enabled")) |enabled_value| if (enabled_value == .bool) enabled_value.bool else false else false;
                    const sched = if (night_light.object.get("schedule")) |schedule| if (schedule == .string) schedule.string else "?" else "?";
                    const phase = if (night_light.object.get("phase")) |phase_value| if (phase_value == .string) phase_value.string else "?" else "?";
                    const temp = if (night_light.object.get("temperature")) |temperature| if (temperature == .integer) temperature.integer else 0 else 0;
                    const overridden = if (night_light.object.get("clock_overridden")) |clock_overridden| if (clock_overridden == .bool) clock_overridden.bool else false else false;
                    printOut("Night Light: {s} (schedule: {s}, phase: {s}, temp: {d}K", .{
                        if (enabled) "enabled" else "disabled",
                        sched,
                        phase,
                        temp,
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
                    if (night_light.object.get("outputs")) |outs| {
                        if (outs == .array) {
                            for (outs.array.items) |out_item| {
                                if (out_item == .object) {
                                    const name = if (out_item.object.get("name")) |name_value| if (name_value == .string) name_value.string else "?" else "?";
                                    const gsize = if (out_item.object.get("gamma_size")) |g| if (g == .integer) g.integer else 0 else 0;
                                    const on = if (out_item.object.get("night_light")) |night_light_value| if (night_light_value == .bool) night_light_value.bool else false else false;
                                    const temperature = if (out_item.object.get("temperature")) |temperature_value| if (temperature_value == .integer) temperature_value.integer else 0 else 0;
                                    const status = if (out_item.object.get("status")) |status_value| if (status_value == .string) status_value.string else "?" else "?";
                                    printOut("  {s}: status={s} gamma_size={d} night_light={s} temp={d}K", .{
                                        name,
                                        status,
                                        gsize,
                                        if (on) "on" else "off",
                                        temperature,
                                    });
                                    if (out_item.object.get("gamma")) |gamma| {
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
                    }
                }
            } else if (obj.get("KeyboardLayouts")) |state| {
                printOut("Keyboard layouts:\n{f}\n", .{std.json.fmt(state, .{ .whitespace = .indent_2 })});
            } else if (obj.get("InputSources")) |state| {
                printOut("Input sources:\n{f}\n", .{std.json.fmt(state, .{ .whitespace = .indent_2 })});
            } else if (obj.get("TextInput")) |state| {
                printOut("Text input:\n{f}\n", .{std.json.fmt(state, .{ .whitespace = .indent_2 })});
            } else if (obj.get("Notifications")) |notif_val| {
                if (notif_val == .object) {
                    const dnd = if (notif_val.object.get("dnd")) |dnd_value| if (dnd_value == .bool) dnd_value.bool else false else false;
                    printOut("Notifications (DND: {s}):\n", .{if (dnd) "on" else "off"});
                    if (notif_val.object.get("toasts")) |toasts| {
                        if (toasts == .array) {
                            printOut("Active Toasts ({d}):\n", .{toasts.array.items.len});
                            for (toasts.array.items) |item| {
                                if (item == .object) {
                                    const id = if (item.object.get("id")) |value| if (value == .integer) value.integer else 0 else 0;
                                    const app = if (item.object.get("app_name")) |app_name| if (app_name == .string) app_name.string else "" else "";
                                    const summary = if (item.object.get("summary")) |summary_value| if (summary_value == .string) summary_value.string else "" else "";
                                    printOut("  [{d}] {s}: {s}\n", .{ id, app, summary });
                                }
                            }
                        }
                    }
                }
            } else {
                printOut("Handled\n", .{});
            }
        },
        else => printOut("Handled\n", .{}),
    }
}
