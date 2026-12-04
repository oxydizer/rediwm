//! Serializing a parsed command as one v1 request line.

const std = @import("std");
const msg_cli = @import("msg_cli.zig");
const protocol = @import("protocol");
const Command = msg_cli.Command;

/// The request line for `command`; `doctor` is handled locally and never sent.
pub fn buildRequest(allocator: std.mem.Allocator, command: Command) !std.ArrayList(u8) {
    var req_buf = std.ArrayList(u8).empty;
    errdefer req_buf.deinit(allocator);

    switch (command) {
        .doctor => unreachable,
        .version => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"version\"}\n"),
        .capabilities => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"capabilities\"}\n"),
        .windows => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"windows\"}\n"),
        .outputs => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"outputs\"}\n"),
        .focused_window => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"focused_window\"}\n"),
        .workspaces => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"workspaces\"}\n"),
        .event_stream => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.events != null or args.window_id != null or args.output != null) {
                try buffer_writer.writeAll("{\"version\":1,\"command\":\"event_stream\",\"params\":{");
                var comma = false;
                if (args.events) |evs| {
                    try buffer_writer.writeAll("\"events\":[");
                    for (evs, 0..) |ev, i| {
                        if (i > 0) try buffer_writer.writeByte(',');
                        try buffer_writer.print("{f}", .{std.json.fmt(ev, .{})});
                    }
                    try buffer_writer.writeByte(']');
                    comma = true;
                }
                if (args.window_id) |wid| {
                    if (comma) try buffer_writer.writeByte(',');
                    try buffer_writer.print("\"window_id\":{d}", .{wid});
                    comma = true;
                }
                if (args.output) |out| {
                    if (comma) try buffer_writer.writeByte(',');
                    try buffer_writer.print("\"output\":{f}", .{std.json.fmt(out, .{})});
                    comma = true;
                }
                try buffer_writer.writeAll("}}\n");
            } else {
                try buffer_writer.writeAll("{\"version\":1,\"command\":\"event_stream\"}\n");
            }
        },
        .focus_window => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"focus_window\",\"params\":{{\"id\":{d}}}}}\n", .{args.id});
        },
        .close_window => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.id) |id| {
                try buffer_writer.print("{{\"version\":1,\"command\":\"close_window\",\"params\":{{\"id\":{d}}}}}\n", .{id});
            } else {
                try buffer_writer.writeAll("{\"version\":1,\"command\":\"close_window\"}\n");
            }
        },
        .move_window_to => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"move_window_to\",\"params\":{{\"id\":{d}", .{args.id});
            if (args.x) |x| if (args.y) |y| try buffer_writer.print(",\"x\":{d},\"y\":{d}", .{ x, y });
            if (args.output) |output| try buffer_writer.print(",\"output\":{f}", .{std.json.fmt(output, .{})});
            try buffer_writer.writeAll("}}\n");
        },
        .spawn => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.writeAll("{\"version\":1,\"command\":\"spawn\",\"params\":{\"argv\":[");
            for (args.argv, 0..) |arg, i| {
                if (i > 0) try buffer_writer.writeByte(',');
                try buffer_writer.print("{f}", .{std.json.fmt(arg, .{})});
            }
            try buffer_writer.writeAll("]}}\n");
        },
        .move_cursor => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.output) |out| {
                try buffer_writer.print("{{\"version\":1,\"command\":\"move_cursor\",\"params\":{{\"x\":{d},\"y\":{d},\"output\":{f}}}}}\n", .{ args.x, args.y, std.json.fmt(out, .{}) });
            } else {
                try buffer_writer.print("{{\"version\":1,\"command\":\"move_cursor\",\"params\":{{\"x\":{d},\"y\":{d}}}}}\n", .{ args.x, args.y });
            }
        },
        .move_cursor_relative => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"move_cursor_relative\",\"params\":{{\"dx\":{d},\"dy\":{d}}}}}\n", .{ args.dx, args.dy });
        },
        .pointer_button => |button| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"pointer_button\",\"params\":{{\"button\":{d},\"pressed\":{s}}}}}\n", .{ button.button, if (button.pressed) "true" else "false" });
        },
        .click => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"click\",\"params\":{{\"button\":{d}}}}}\n", .{args.button});
        },
        .scroll => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"scroll\",\"params\":{{\"dx\":{d},\"dy\":{d}}}}}\n", .{ args.dx, args.dy });
        },
        .key => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"key\",\"params\":{{\"keycode\":{d},\"pressed\":{s}}}}}\n", .{ args.keycode, if (args.pressed) "true" else "false" });
        },
        .key_press => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"key_press\",\"params\":{{\"key\":{f}}}}}\n", .{std.json.fmt(args.key, .{})});
        },
        .type_text => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"type_text\",\"params\":{{\"text\":{f}}}}}\n", .{std.json.fmt(args.text, .{})});
        },
        .drag => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.output) |out| {
                try buffer_writer.print("{{\"version\":1,\"command\":\"drag\",\"params\":{{\"from_x\":{d},\"from_y\":{d},\"to_x\":{d},\"to_y\":{d},\"button\":{d},\"output\":{f}}}}}\n", .{ args.from_x, args.from_y, args.to_x, args.to_y, args.button, std.json.fmt(out, .{}) });
            } else {
                try buffer_writer.print("{{\"version\":1,\"command\":\"drag\",\"params\":{{\"from_x\":{d},\"from_y\":{d},\"to_x\":{d},\"to_y\":{d},\"button\":{d}}}}}\n", .{ args.from_x, args.from_y, args.to_x, args.to_y, args.button });
            }
        },
        .screenshot => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.writeAll("{\"version\":1,\"command\":\"screenshot\",\"params\":{");
            var comma = false;
            if (args.output) |out| {
                try buffer_writer.print("\"output\":{f}", .{std.json.fmt(out, .{})});
                comma = true;
            }
            if (args.window_id) |wid| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"window_id\":{d}", .{wid});
                comma = true;
            }
            if (args.mode) |mode| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"mode\":{f}", .{std.json.fmt(mode, .{})});
                comma = true;
            }
            if (args.include_cursor) {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.writeAll("\"include_cursor\":true");
                comma = true;
            }
            if (args.path) |path| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"path\":{f}", .{std.json.fmt(path, .{})});
                comma = true;
            }
            try buffer_writer.writeAll("}}\n");
        },
        .set_master_volume => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"set_master_volume\",\"params\":{{\"volume\":{d}}}}}\n", .{args.volume});
        },
        .toggle_mute => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"toggle_mute\"}\n"),
        .set_app_volume => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"set_app_volume\",\"params\":{{\"index\":{d},\"volume\":{d}}}}}\n", .{ args.index, args.volume });
        },
        .set_app_mute => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"set_app_mute\",\"params\":{{\"index\":{d},\"muted\":{s}}}}}\n", .{ args.index, if (args.muted) "true" else "false" });
        },
        .get_audio_state => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_audio_state\"}\n"),
        .get_panel_stats => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_panel_stats\"}\n"),
        .reset_panel_stats => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"reset_panel_stats\"}\n"),
        .set_anim_time => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.ms) |ms| {
                try buffer_writer.print("{{\"version\":1,\"command\":\"set_anim_time\",\"params\":{{\"ms\":{d}}}}}\n", .{ms});
            } else {
                try buffer_writer.writeAll("{\"version\":1,\"command\":\"set_anim_time\",\"params\":{\"ms\":null}}\n");
            }
        },
        .open_start_menu => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"open_start_menu\"}\n"),
        .open_control_center => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"open_control_center\"}\n"),
        .open_power_menu => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"open_power_menu\"}\n"),
        .raw => |raw| {
            try req_buf.appendSlice(allocator, raw);
            if (!std.mem.endsWith(u8, raw, "\n")) {
                try req_buf.append(allocator, '\n');
            }
        },
        .state => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_state\"}\n"),
        .describe => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"describe_ipc\"}\n"),
        .window_debug => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"get_window_debug\",\"params\":{{\"id\":{d}}}}}\n", .{args.id});
        },
        .window_rules => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"get_window_rules\",\"params\":{{\"id\":{d}}}}}\n", .{args.id});
        },
        .match_window_rules => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.writeAll("{\"version\":1,\"command\":\"match_window_rules\",\"params\":{");
            var comma = false;
            if (args.app_id) |app| {
                try buffer_writer.print("\"app_id\":{f}", .{std.json.fmt(app, .{})});
                comma = true;
            }
            if (args.title) |title| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"title\":{f}", .{std.json.fmt(title, .{})});
                comma = true;
            }
            if (args.x11_class) |cls| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"x11_class\":{f}", .{std.json.fmt(cls, .{})});
                comma = true;
            }
            if (args.x11_instance) |inst| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"x11_instance\":{f}", .{std.json.fmt(inst, .{})});
                comma = true;
            }
            if (args.backend) |backend| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"backend\":{f}", .{std.json.fmt(backend, .{})});
                comma = true;
            }
            if (args.dialog) |dialog| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"dialog\":{}", .{dialog});
            }
            try buffer_writer.writeAll("}}\n");
        },
        .night_light => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_night_light\"}\n"),
        .notifications => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_notifications\"}\n"),
        .shell_state => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.output) |out| {
                try buffer_writer.print("{{\"version\":1,\"command\":\"get_shell_state\",\"params\":{{\"output\":{f}}}}}\n", .{std.json.fmt(out, .{})});
            } else {
                try buffer_writer.writeAll("{\"version\":1,\"command\":\"get_shell_state\"}\n");
            }
        },
        .keyboard_layouts => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_keyboard_layouts\"}\n"),
        .switch_layout => |target| {
            const buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.writeAll("{\"version\":1,\"command\":\"switch_layout\",\"params\":{\"layout\":");
            switch (target) {
                .next => try buffer_writer.writeAll("\"next\""),
                .prev => try buffer_writer.writeAll("\"prev\""),
                .index => |idx| try buffer_writer.print("{d}", .{idx}),
            }
            try buffer_writer.writeAll("}}\n");
        },
        .input_sources => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_input_sources\"}\n"),
        .switch_input_source => |target| {
            const buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.writeAll("{\"version\":1,\"command\":\"switch_input_source\",\"params\":{\"source\":");
            switch (target) {
                .next => try buffer_writer.writeAll("\"next\""),
                .prev => try buffer_writer.writeAll("\"prev\""),
                .index => |idx| try buffer_writer.print("{d}", .{idx}),
            }
            try buffer_writer.writeAll("}}\n");
        },
        .text_input => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_text_input\"}\n"),
        .input_state => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_input_state\"}\n"),
        .hit_test => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.output) |out| {
                try buffer_writer.print("{{\"version\":1,\"command\":\"hit_test\",\"params\":{{\"x\":{d},\"y\":{d},\"output\":{f}}}}}\n", .{ args.x, args.y, std.json.fmt(out, .{}) });
            } else {
                try buffer_writer.print("{{\"version\":1,\"command\":\"hit_test\",\"params\":{{\"x\":{d},\"y\":{d}}}}}\n", .{ args.x, args.y });
            }
        },
        .scene_tree => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.max_depth) |max_depth| {
                try buffer_writer.print("{{\"version\":1,\"command\":\"get_scene_tree\",\"params\":{{\"max_depth\":{d}}}}}\n", .{max_depth});
            } else {
                try buffer_writer.writeAll("{\"version\":1,\"command\":\"get_scene_tree\"}\n");
            }
        },
        .layers => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_layer_surfaces\"}\n"),
        .panels => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"list_panels\"}\n"),
        .widget_tree => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"get_widget_tree\",\"params\":{{\"panel\":{f}}}}}\n", .{std.json.fmt(args.panel, .{})});
        },
        .config => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_config_status\"}\n"),
        .runtime => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_runtime_info\"}\n"),
        .perf => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"get_performance_stats\"}\n"),
        .perf_reset => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"reset_performance_stats\"}\n"),
        .wait => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"wait_for\",\"params\":{{\"condition\":{f}", .{std.json.fmt(args.condition, .{})});
            if (args.timeout_ms) |timeout_ms| try buffer_writer.print(",\"timeout_ms\":{d}", .{timeout_ms});
            if (args.window_id) |wid| try buffer_writer.print(",\"window_id\":{d}", .{wid});
            if (args.output) |out| try buffer_writer.print(",\"output\":{f}", .{std.json.fmt(out, .{})});
            try buffer_writer.writeAll("}}\n");
        },
        .wait_frame => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.writeAll("{\"version\":1,\"command\":\"wait_for_frame\",\"params\":{");
            var comma = false;
            if (args.output) |out| {
                try buffer_writer.print("\"output\":{f}", .{std.json.fmt(out, .{})});
                comma = true;
            }
            if (args.timeout_ms) |timeout_ms| {
                if (comma) try buffer_writer.writeByte(',');
                try buffer_writer.print("\"timeout_ms\":{d}", .{timeout_ms});
            }
            try buffer_writer.writeAll("}}\n");
        },
        .dump_buffer => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"dump_buffer\",\"params\":{{\"target\":{f}", .{std.json.fmt(args.target, .{})});
            if (args.window_id) |wid| try buffer_writer.print(",\"window_id\":{d}", .{wid});
            if (args.output) |out| try buffer_writer.print(",\"output\":{f}", .{std.json.fmt(out, .{})});
            try buffer_writer.writeAll("}}\n");
        },
        .sample_pixels => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"sample_pixels\",\"params\":{{\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d}", .{ args.x, args.y, args.width, args.height });
            if (args.output) |out| try buffer_writer.print(",\"output\":{f}", .{std.json.fmt(out, .{})});
            try buffer_writer.writeAll("}}\n");
        },
        .output_config => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"set_output_config\",\"params\":{{\"output\":{f}", .{std.json.fmt(args.output, .{})});
            inline for (.{ "width", "height", "refresh_mhz", "x", "y", "scale" }) |field| {
                if (@field(args, field)) |value| try buffer_writer.print(",\"{s}\":{d}", .{ field, value });
            }
            if (args.auto_scale) try buffer_writer.writeAll(",\"scale\":\"auto\"");
            if (args.auto_position) try buffer_writer.writeAll(",\"position\":\"auto\"");
            if (args.enabled) |value| try buffer_writer.print(",\"enabled\":{s}", .{if (value) "true" else "false"});
            if (args.primary) |value| try buffer_writer.print(",\"primary\":{s}", .{if (value) "true" else "false"});
            if (args.transform) |value| try buffer_writer.print(",\"transform\":\"{s}\"", .{protocol.outputTransformName(value)});
            if (args.adaptive_sync) |value| try buffer_writer.print(",\"adaptive_sync\":\"{s}\"", .{@tagName(value)});
            if (args.hdr) |value| try buffer_writer.print(",\"hdr\":\"{s}\"", .{@tagName(value)});
            if (args.sdr_white) |value| try buffer_writer.print(",\"sdr_white\":{d}", .{value});
            if (args.scroll_direction) |value| try buffer_writer.print(",\"scroll_direction\":\"{s}\"", .{@tagName(value)});
            try buffer_writer.writeAll("}}\n");
        },
        .maximize => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"maximize_window\",\"params\":{{\"id\":{d}}}}}\n", .{args.id});
        },
        .minimize => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"minimize_window\",\"params\":{{\"id\":{d}}}}}\n", .{args.id});
        },
        .restore => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"restore_window\",\"params\":{{\"id\":{d}}}}}\n", .{args.id});
        },
        .fullscreen => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            if (args.output) |out| {
                try buffer_writer.print("{{\"version\":1,\"command\":\"fullscreen_window\",\"params\":{{\"id\":{d},\"output\":{f}}}}}\n", .{ args.id, std.json.fmt(out, .{}) });
            } else {
                try buffer_writer.print("{{\"version\":1,\"command\":\"fullscreen_window\",\"params\":{{\"id\":{d}}}}}\n", .{args.id});
            }
        },
        .set_zoom => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"set_window_zoom\",\"params\":{{\"id\":{d},\"percent\":{d}}}}}\n", .{ args.id, args.percent });
        },
        .close_panel => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"close_panel\",\"params\":{{\"panel\":{f}}}}}\n", .{std.json.fmt(args.panel, .{})});
        },
        .reload => try req_buf.appendSlice(allocator, "{\"version\":1,\"command\":\"reload_config\"}\n"),
        .launch => |args| {
            var buffer_writer = protocol.BufferWriter{ .list = &req_buf, .allocator = allocator };
            try buffer_writer.print("{{\"version\":1,\"command\":\"launch_app\",\"params\":{{\"desktop_id\":{f}}}}}\n", .{std.json.fmt(args.desktop_id, .{})});
        },
    }
    return req_buf;
}
