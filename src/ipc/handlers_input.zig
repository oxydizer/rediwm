//! Synthetic input actions: pointer, keys, text, gestures, drags and widget clicks.

const std = @import("std");
const wlr = @import("wlroots");
const wl = @import("wayland").server.wl;
const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const protocol = @import("protocol.zig");
const virtual_input_mod = @import("../input/virtual.zig");
const VirtualInput = virtual_input_mod.VirtualInput;
const Client = @import("server.zig").Client;
const events = @import("events.zig");
const handlers_widgets = @import("handlers_widgets.zig");
const handlers_data = @import("handlers_data.zig");
const computeTargetPoint = handlers_widgets.computeTargetPoint;
const findWidgetNode = handlers_widgets.findWidgetNode;
const resolveWidget = handlers_widgets.resolveWidget;
const cloneRequestId = handlers_data.cloneRequestId;
const freeRequestId = handlers_data.freeRequestId;
const findOutputByName = handlers_data.findOutputByName;
const handlers = @import("handlers.zig");
const handleAction = handlers.handleAction;

pub fn handleInputAction(
    server: *Server,
    request_id: ?protocol.RequestId,
    action: protocol.Action,
    allocator: std.mem.Allocator,
    client: ?*Client,
) !protocol.Response {
    switch (action) {
        .move_cursor => |args| {
            const target_out: *Output = if (args.output) |name|
                findOutputByName(server, name) orelse {
                    const msg = try std.fmt.allocPrint(allocator, "UnknownOutput: {s}", .{name});
                    return .{ .err = msg };
                }
            else
                server.getDefaultOutput() orelse return .{ .err = "NoOutput" };

            var box: wlr.Box = undefined;
            server.output_layout.getBox(target_out.wlr_output, &box);

            if (args.x < 0 or args.y < 0 or args.x >= box.width or args.y >= box.height) {
                return .{ .err = "InvalidCoordinates: out of bounds" };
            }

            const lx: f64 = @floatFromInt(box.x + args.x);
            const ly: f64 = @floatFromInt(box.y + args.y);
            server.input.warpCursor(lx, ly, VirtualInput.nowMs());
            return .{ .ok = .handled };
        },
        .move_cursor_relative => |args| {
            const new_x = server.input.cursor.x + @as(f64, @floatFromInt(args.dx));
            const new_y = server.input.cursor.y + @as(f64, @floatFromInt(args.dy));
            server.input.warpCursor(new_x, new_y, VirtualInput.nowMs());
            return .{ .ok = .handled };
        },
        .set_cursor_theme => |args| {
            const size = args.size orelse server.config.input.cursor_size;
            const applied = server.input.applyCursorThemeImpl(
                args.xcursor,
                args.hyprcursor orelse "",
                size,
                args.force,
                args.picker,
            );
            if (!applied) return .{ .err = "CursorThemeNotLoaded: the previous cursor theme is unchanged" };
            return .{ .ok = .handled };
        },
        .pointer_button => |args| {
            const virtual_input = server.virtual_input orelse return .{ .err = "Unsupported" };
            if (client) |connected| {
                if (args.pressed) {
                    try connected.held_buttons.put(args.button, {});
                } else {
                    _ = connected.held_buttons.remove(args.button);
                }
            }
            virtual_input.pointer.sendButton(VirtualInput.nowMs(), args.button, if (args.pressed) .pressed else .released);
            return .{ .ok = .handled };
        },
        .click => |args| {
            const virtual_input = server.virtual_input orelse return .{ .err = "Unsupported" };
            var steps = std.ArrayList(virtual_input_mod.Step).empty;
            try steps.append(virtual_input.allocator, .{ .pointer_button = .{ .button = args.button, .state = .pressed } });
            try steps.append(virtual_input.allocator, .{ .pointer_button = .{ .button = args.button, .state = .released } });

            const seq = try virtual_input.allocator.create(virtual_input_mod.Sequence);
            const duped_rid = if (request_id) |rid| try cloneRequestId(rid, virtual_input.allocator) else null;
            seq.* = .{
                .client_id = if (client) |connected| connected.id else null,
                .request_id = duped_rid,
                .steps = steps,
                .on_complete = @import("server.zig").onSequenceComplete,
            };

            virtual_input.startSequence(seq) catch |err| {
                seq.steps.deinit(virtual_input.allocator);
                if (seq.request_id) |rid| freeRequestId(rid, virtual_input.allocator);
                virtual_input.allocator.destroy(seq);
                if (err == error.Busy) return .{ .err = "Busy" };
                return err;
            };

            return .{ .ok = .async_pending };
        },
        .scroll => |args| {
            const now = VirtualInput.nowMs();
            const source: wl.Pointer.AxisSource = if (args.finger) .finger else .continuous;
            // Touchpad fingers lifting: a stop on both axes.
            const stop = args.finger and args.dx == 0 and args.dy == 0;
            if (args.dy != 0 or stop) {
                server.input.processAxis(now, .vertical_scroll, args.dy, 0, source, .identical);
            }
            if (args.dx != 0 or stop) {
                server.input.processAxis(now, .horizontal_scroll, args.dx, 0, source, .identical);
            }
            server.input.seat.pointerNotifyFrame();
            return .{ .ok = .handled };
        },
        .pinch => |args| {
            const now = VirtualInput.nowMs();
            switch (args.phase) {
                .begin => server.input.handlePinchBegin(now, args.fingers),
                .update => server.input.handlePinchUpdate(now, args.dx, args.dy, args.scale, args.rotation),
                .end => server.input.handlePinchEnd(now, args.cancelled),
            }
            return .{ .ok = .handled };
        },
        .swipe => |args| {
            const now = VirtualInput.nowMs();
            switch (args.phase) {
                .begin => server.input.handleSwipeBegin(now, args.fingers),
                .update => server.input.handleSwipeUpdate(now, args.dx, args.dy),
                .end => server.input.handleSwipeEnd(now, args.cancelled),
            }
            return .{ .ok = .handled };
        },
        .hold => |args| {
            const now = VirtualInput.nowMs();
            switch (args.phase) {
                .begin => server.input.handleHoldBegin(now, args.fingers),
                .end => server.input.handleHoldEnd(now, args.cancelled),
                .update => return .{ .err = "Unsupported" },
            }
            return .{ .ok = .handled };
        },
        .key => |args| {
            const virtual_input = server.virtual_input orelse return .{ .err = "Unsupported" };
            if (client) |connected| {
                if (args.pressed) {
                    try connected.held_keys.put(args.keycode, {});
                } else {
                    _ = connected.held_keys.remove(args.keycode);
                }
            }
            virtual_input.keyboard.sendKey(VirtualInput.nowMs(), args.keycode, if (args.pressed) .pressed else .released);
            return .{ .ok = .handled };
        },
        .key_press => |args| {
            const virtual_input = server.virtual_input orelse return .{ .err = "Unsupported" };
            const info = virtual_input.keyboard.lookupKeyName(args.key) orelse {
                const msg = try std.fmt.allocPrint(allocator, "UnknownKey: {s}", .{args.key});
                return .{ .err = msg };
            };

            var steps = std.ArrayList(virtual_input_mod.Step).empty;
            if (info.shift) {
                try steps.append(virtual_input.allocator, .{ .shift_modifier = .{ .active = true } });
            }
            try steps.append(virtual_input.allocator, .{ .key = .{ .keycode = info.evdev_keycode, .state = .pressed } });
            try steps.append(virtual_input.allocator, .{ .key = .{ .keycode = info.evdev_keycode, .state = .released } });
            if (info.shift) {
                try steps.append(virtual_input.allocator, .{ .shift_modifier = .{ .active = false } });
            }

            const seq = try virtual_input.allocator.create(virtual_input_mod.Sequence);
            const duped_rid = if (request_id) |rid| try cloneRequestId(rid, virtual_input.allocator) else null;
            seq.* = .{
                .client_id = if (client) |connected| connected.id else null,
                .request_id = duped_rid,
                .steps = steps,
                .on_complete = @import("server.zig").onSequenceComplete,
            };

            virtual_input.startSequence(seq) catch |err| {
                seq.steps.deinit(virtual_input.allocator);
                if (seq.request_id) |rid| freeRequestId(rid, virtual_input.allocator);
                virtual_input.allocator.destroy(seq);
                if (err == error.Busy) return .{ .err = "Busy" };
                return err;
            };

            return .{ .ok = .async_pending };
        },
        .type_text => |args| {
            const virtual_input = server.virtual_input orelse return .{ .err = "Unsupported" };
            if (!std.unicode.utf8ValidateSlice(args.text)) return .{ .err = "InvalidRequest: invalid UTF-8" };

            for (args.text) |byte| {
                if (virtual_input.keyboard.lookupChar(byte) == null) {
                    const msg = try std.fmt.allocPrint(allocator, "UnsupportedCharacter: '{c}'", .{byte});
                    return .{ .err = msg };
                }
            }

            var steps = std.ArrayList(virtual_input_mod.Step).empty;
            for (args.text) |byte| {
                const info = virtual_input.keyboard.lookupChar(byte).?;
                if (info.shift) {
                    try steps.append(virtual_input.allocator, .{ .shift_modifier = .{ .active = true } });
                }
                try steps.append(virtual_input.allocator, .{ .key = .{ .keycode = info.evdev_keycode, .state = .pressed } });
                try steps.append(virtual_input.allocator, .{ .key = .{ .keycode = info.evdev_keycode, .state = .released } });
                if (info.shift) {
                    try steps.append(virtual_input.allocator, .{ .shift_modifier = .{ .active = false } });
                }
            }

            const seq = try virtual_input.allocator.create(virtual_input_mod.Sequence);
            const duped_rid = if (request_id) |rid| try cloneRequestId(rid, virtual_input.allocator) else null;
            seq.* = .{
                .client_id = if (client) |connected| connected.id else null,
                .request_id = duped_rid,
                .steps = steps,
                .on_complete = @import("server.zig").onSequenceComplete,
            };

            virtual_input.startSequence(seq) catch |err| {
                seq.steps.deinit(virtual_input.allocator);
                if (seq.request_id) |rid| freeRequestId(rid, virtual_input.allocator);
                virtual_input.allocator.destroy(seq);
                if (err == error.Busy) return .{ .err = "Busy" };
                return err;
            };

            return .{ .ok = .async_pending };
        },
        .drag => |args| {
            const virtual_input = server.virtual_input orelse return .{ .err = "Unsupported" };
            const target_out: *Output = if (args.output) |name|
                findOutputByName(server, name) orelse {
                    const msg = try std.fmt.allocPrint(allocator, "UnknownOutput: {s}", .{name});
                    return .{ .err = msg };
                }
            else
                server.getDefaultOutput() orelse return .{ .err = "NoOutput" };

            var box: wlr.Box = undefined;
            server.output_layout.getBox(target_out.wlr_output, &box);

            if (args.from_x < 0 or args.from_y < 0 or args.from_x >= box.width or args.from_y >= box.height or
                args.to_x < 0 or args.to_y < 0 or args.to_x >= box.width or args.to_y >= box.height)
            {
                return .{ .err = "InvalidCoordinates: out of bounds" };
            }

            const start_x: f64 = @floatFromInt(box.x + args.from_x);
            const start_y: f64 = @floatFromInt(box.y + args.from_y);
            const end_x: f64 = @floatFromInt(box.x + args.to_x);
            const end_y: f64 = @floatFromInt(box.y + args.to_y);

            var steps = std.ArrayList(virtual_input_mod.Step).empty;
            try steps.append(virtual_input.allocator, .{ .move_cursor = .{ .x = start_x, .y = start_y } });
            try steps.append(virtual_input.allocator, .{ .pointer_button = .{ .button = args.button, .state = .pressed } });

            const num_steps: usize = 10;
            var i: usize = 1;
            while (i <= num_steps) : (i += 1) {
                const fraction = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(num_steps));
                const cur_x = start_x + (end_x - start_x) * fraction;
                const cur_y = start_y + (end_y - start_y) * fraction;
                try steps.append(virtual_input.allocator, .{ .move_cursor = .{ .x = cur_x, .y = cur_y } });
            }

            try steps.append(virtual_input.allocator, .{ .pointer_button = .{ .button = args.button, .state = .released } });

            const seq = try virtual_input.allocator.create(virtual_input_mod.Sequence);
            const duped_rid = if (request_id) |rid| try cloneRequestId(rid, virtual_input.allocator) else null;
            seq.* = .{
                .client_id = if (client) |connected| connected.id else null,
                .request_id = duped_rid,
                .steps = steps,
                .on_complete = @import("server.zig").onSequenceComplete,
            };

            virtual_input.startSequence(seq) catch |err| {
                seq.steps.deinit(virtual_input.allocator);
                if (seq.request_id) |rid| freeRequestId(rid, virtual_input.allocator);
                virtual_input.allocator.destroy(seq);
                if (err == error.Busy) return .{ .err = "Busy" };
                return err;
            };

            return .{ .ok = .async_pending };
        },
        .click_widget => |args| {
            const outcome = try resolveWidget(server, args.path, allocator);
            const target = switch (outcome) {
                .ok => |node| node,
                .panel_not_open => return .{ .err = "PanelNotOpen" },
                .not_found => return .{ .err = "NotFound" },
                .not_visible => return .{ .err = "NotVisible" },
                .disabled => return .{ .err = "Disabled" },
            };

            const gbox = target.global_box orelse return .{ .err = "NotFound" };
            const point = computeTargetPoint(gbox, args.at);

            server.input.warpCursor(@floatFromInt(point.x), @floatFromInt(point.y), VirtualInput.nowMs());

            const virtual_input = server.virtual_input orelse return .{ .err = "Unsupported" };
            const btn = args.button orelse 0x110;
            const now = VirtualInput.nowMs();
            virtual_input.pointer.sendButton(now, btn, .pressed);
            virtual_input.pointer.sendButton(now, btn, .released);

            if (server.ipc) |ipc| {
                var node_arena = std.heap.ArenaAllocator.init(allocator);
                defer node_arena.deinit();
                if (findWidgetNode(server, args.path, node_arena.allocator()) catch null) |updated_node| {
                    const slash_idx = std.mem.indexOfScalar(u8, args.path, '/');
                    const panel_name = if (slash_idx) |idx| args.path[0..idx] else "panel";
                    events.onWidgetChanged(ipc, panel_name, updated_node);
                }
            }

            return .{ .ok = .{ .click_widget = .{
                .point = point,
                .x = point.x,
                .y = point.y,
            } } };
        },
        .hover_widget => |args| {
            const outcome = try resolveWidget(server, args.path, allocator);
            const target = switch (outcome) {
                .ok => |node| node,
                .panel_not_open => return .{ .err = "PanelNotOpen" },
                .not_found => return .{ .err = "NotFound" },
                .not_visible => return .{ .err = "NotVisible" },
                .disabled => return .{ .err = "Disabled" },
            };

            const gbox = target.global_box orelse return .{ .err = "NotFound" };
            const point = computeTargetPoint(gbox, args.at);

            server.input.warpCursor(@floatFromInt(point.x), @floatFromInt(point.y), VirtualInput.nowMs());

            return .{ .ok = .{ .hover_widget = .{
                .point = point,
                .x = point.x,
                .y = point.y,
            } } };
        },
        else => unreachable,
    }
}
