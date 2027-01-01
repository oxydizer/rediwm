//! IPC v1 query parameters, including Settings snapshots.

const std = @import("std");
const commands = @import("commands.zig");
const EventFilter = @import("protocol_results.zig").EventFilter;
const ParseError = @import("protocol_parse.zig").ParseError;
const parseOptionalOutputName = @import("protocol_parse.zig").parseOptionalOutputName;
const parseU64 = @import("protocol_parse.zig").parseU64;
const parseOptU64 = @import("protocol_parse.zig").parseOptU64;
const parseOptU32 = @import("protocol_parse.zig").parseOptU32;
const parseI32 = @import("protocol_parse.zig").parseI32;
const emptyRequest = @import("protocol_parse.zig").emptyRequest;
const Request = @import("protocol.zig").Request;
const protocol_params = @import("protocol_params.zig");
const parseMatchWindowRules = protocol_params.parseMatchWindowRules;

pub fn parseQueryParams(allocator: std.mem.Allocator, command_tag: commands.RouteTag(.query), params: ?std.json.ObjectMap) ParseError!Request {
    switch (command_tag) {
        .get_settings_state => {
            const fields = params orelse return .{ .get_settings_state = .{} };
            const value = fields.get("diagnostics") orelse return .{ .get_settings_state = .{} };
            if (value != .bool) return error.InvalidRequest;
            return .{ .get_settings_state = .{ .diagnostics = value.bool } };
        },
        .storage_mount, .storage_unmount => {
            const fields = params orelse return error.InvalidRequest;
            if (fields.count() != 1) return error.InvalidRequest;
            const value = fields.get("object") orelse return error.InvalidRequest;
            if (value != .string) return error.InvalidRequest;
            const prefix = "/org/freedesktop/UDisks2/block_devices/";
            if (!std.mem.startsWith(u8, value.string, prefix) or value.string.len <= prefix.len or value.string.len >= 160) return error.InvalidRequest;
            for (value.string[prefix.len..]) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '_') return error.InvalidRequest;
            }
            const object = allocator.dupe(u8, value.string) catch return error.OutOfMemory;
            return if (command_tag == .storage_mount) .{ .storage_mount = object } else .{ .storage_unmount = object };
        },
        .get_window_debug => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("window_id") orelse fields.get("id") orelse return error.InvalidRequest;
            return .{ .get_window_debug = .{ .id = try parseU64(id_v) } };
        },
        .get_window_rules => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("window_id") orelse fields.get("id") orelse return error.InvalidRequest;
            return .{ .get_window_rules = .{ .id = try parseU64(id_v) } };
        },
        .match_window_rules => {
            if (params) |fields| {
                return parseMatchWindowRules(allocator, fields);
            }
            return .{ .match_window_rules = .{} };
        },
        .get_shell_state => {
            const output = try parseOptionalOutputName(allocator, params);
            return .{ .get_shell_state = .{ .output = output } };
        },

        .hit_test => {
            const fields = params orelse return error.InvalidRequest;
            const x_v = fields.get("x") orelse return error.InvalidRequest;
            const y_v = fields.get("y") orelse return error.InvalidRequest;
            const output = try parseOptionalOutputName(allocator, fields);
            return .{ .hit_test = .{
                .x = try parseI32(x_v),
                .y = try parseI32(y_v),
                .output = output,
            } };
        },
        .get_scene_tree => {
            var max_depth: ?u32 = null;
            if (params) |fields| {
                if (fields.get("max_depth")) |md_v| max_depth = try parseOptU32(md_v);
            }
            return .{ .get_scene_tree = .{ .max_depth = max_depth } };
        },

        .get_widget_tree => {
            const fields = params orelse return error.InvalidRequest;
            const panel_v = fields.get("panel") orelse return error.InvalidRequest;
            if (panel_v != .string or panel_v.string.len > 64) return error.InvalidRequest;
            const panel = allocator.dupe(u8, panel_v.string) catch return error.OutOfMemory;
            return .{ .get_widget_tree = .{ .panel = panel } };
        },

        .get_client_tree => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("window_id") orelse fields.get("id") orelse return error.InvalidRequest;
            var entry_offset: u32 = 0;
            var entry_count: u32 = 0;
            var timeout_ms: u32 = 2000;
            if (fields.get("entry_offset")) |v| entry_offset = try parseOptU32(v) orelse 0;
            if (fields.get("entry_count")) |v| entry_count = try parseOptU32(v) orelse 0;
            if (fields.get("timeout_ms")) |v| timeout_ms = try parseOptU32(v) orelse 2000;
            // Bounded by contract: an explicit range fits one payload, a
            // timeout cannot pin the loop for long.
            if (entry_count > @import("ui").client_inspection.max_entries) return error.InvalidRequest;
            if (timeout_ms == 0 or timeout_ms > 10_000) return error.InvalidRequest;
            return .{ .get_client_tree = .{
                .id = try parseU64(id_v),
                .entry_offset = entry_offset,
                .entry_count = entry_count,
                .timeout_ms = timeout_ms,
            } };
        },

        .list_panels => {
            return .list_panels;
        },

        .event_stream => {
            if (params) |fields| {
                var filter = EventFilter{};
                if (fields.get("window_id")) |win_v| filter.window_id = try parseOptU64(win_v);
                filter.output = try parseOptionalOutputName(allocator, fields);
                const ev_list_v = fields.get("events") orelse fields.get("kinds");
                if (ev_list_v) |k_v| {
                    if (k_v == .array) {
                        var kinds_list = std.ArrayList([]const u8).empty;
                        for (k_v.array.items) |item| {
                            if (item == .string) {
                                const str = allocator.dupe(u8, item.string) catch return error.OutOfMemory;
                                kinds_list.append(allocator, str) catch return error.OutOfMemory;
                            }
                        }
                        filter.events = kinds_list.toOwnedSlice(allocator) catch return error.OutOfMemory;
                    }
                }
                return .{ .event_stream_filtered = filter };
            }
            return .event_stream;
        },
        inline else => |tag| return emptyRequest(@tagName(tag)),
    }
}
