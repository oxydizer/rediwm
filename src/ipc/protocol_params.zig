//! IPC v1 per-command parameter parsing for queries and actions.

const std = @import("std");
const commands = @import("commands.zig");
const RectData = @import("protocol_data.zig").RectData;
const MatchWindowRulesParams = @import("protocol_data.zig").MatchWindowRulesParams;
const FractionCoord = @import("protocol_data.zig").FractionCoord;
const EventFilter = @import("protocol_results.zig").EventFilter;
const LayoutTarget = @import("protocol_results.zig").LayoutTarget;
const ServiceMode = @import("protocol_results.zig").ServiceMode;
const ParseError = @import("protocol_parse.zig").ParseError;
const parseOptionalOutputName = @import("protocol_parse.zig").parseOptionalOutputName;
const parseU64 = @import("protocol_parse.zig").parseU64;
const parseOptU64 = @import("protocol_parse.zig").parseOptU64;
const parseU32 = @import("protocol_parse.zig").parseU32;
const parseOptU32 = @import("protocol_parse.zig").parseOptU32;
const parseOptI64 = @import("protocol_parse.zig").parseOptI64;
const parseI32 = @import("protocol_parse.zig").parseI32;
const parseGesturePhase = @import("protocol_parse.zig").parseGesturePhase;
const parseF64 = @import("protocol_parse.zig").parseF64;
const parseFractionCoord = @import("protocol_parse.zig").parseFractionCoord;
const parseVolume = @import("protocol_parse.zig").parseVolume;
const parseRect = @import("protocol_parse.zig").parseRect;
const emptyAction = @import("protocol_parse.zig").emptyAction;
const emptyRequest = @import("protocol_parse.zig").emptyRequest;
const parseWaitCondition = @import("protocol_wait.zig").parseWaitCondition;
const parseOutputConfigParams = @import("protocol_params_output.zig").parseOutputConfigParams;
const Action = @import("protocol.zig").Action;
const Request = @import("protocol.zig").Request;

pub fn parseWaitForParams(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ParseError!Action {
    const cond_val = obj.get("condition") orelse return error.InvalidRequest;
    const condition = try parseWaitCondition(allocator, cond_val);
    var timeout_ms: u64 = 5000;
    if (obj.get("timeout_ms")) |t_val| timeout_ms = try parseU64(t_val);
    return .{ .wait_for = .{ .condition = condition, .timeout_ms = timeout_ms } };
}

pub fn parseWaitForFrameParams(allocator: std.mem.Allocator, params: ?std.json.ObjectMap) ParseError!Action {
    const output = try parseOptionalOutputName(allocator, params);
    var timeout_ms: u64 = 5000;
    if (params) |fields| {
        if (fields.get("timeout_ms")) |t_val| timeout_ms = try parseU64(t_val);
    }
    return .{ .wait_for_frame = .{ .output = output, .timeout_ms = timeout_ms } };
}

pub fn parseDumpBufferParams(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ParseError!Action {
    const tgt_val = obj.get("target") orelse return error.InvalidRequest;
    if (tgt_val != .string or tgt_val.string.len > 64) return error.InvalidRequest;
    const target = allocator.dupe(u8, tgt_val.string) catch return error.OutOfMemory;
    var win_id: ?u64 = null;
    if (obj.get("window_id")) |win_v| win_id = try parseOptU64(win_v);
    const output = try parseOptionalOutputName(allocator, obj);
    return .{ .dump_buffer = .{ .target = target, .window_id = win_id, .output = output } };
}

pub fn parseSamplePixelsParams(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ParseError!Action {
    const x_val = obj.get("x") orelse return error.InvalidRequest;
    const y_val = obj.get("y") orelse return error.InvalidRequest;
    const output = try parseOptionalOutputName(allocator, obj);
    var width: u32 = 1;
    var height: u32 = 1;
    if (obj.get("width")) |w_val| width = try parseU32(w_val);
    if (obj.get("height")) |h_val| height = try parseU32(h_val);
    if (width == 0 or width > 1024 or height == 0 or height > 1024) return error.InvalidRequest;
    var raw = false;
    if (obj.get("raw")) |value| {
        if (value != .bool) return error.InvalidRequest;
        raw = value.bool;
    }
    return .{ .sample_pixels = .{
        .output = output,
        .x = try parseI32(x_val),
        .y = try parseI32(y_val),
        .width = width,
        .height = height,
        .raw = raw,
    } };
}

pub fn parseMatchWindowRules(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ParseError!Request {
    var params: MatchWindowRulesParams = .{};
    if (obj.get("app_id")) |app_id| {
        if (app_id == .string) params.app_id = allocator.dupe(u8, app_id.string) catch return error.OutOfMemory else if (app_id != .null) return error.InvalidRequest;
    }
    if (obj.get("title")) |title| {
        if (title == .string) params.title = allocator.dupe(u8, title.string) catch return error.OutOfMemory else if (title != .null) return error.InvalidRequest;
    }
    if (obj.get("x11_class") orelse obj.get("class")) |x11_class| {
        if (x11_class == .string) params.x11_class = allocator.dupe(u8, x11_class.string) catch return error.OutOfMemory else if (x11_class != .null) return error.InvalidRequest;
    }
    if (obj.get("x11_instance") orelse obj.get("instance")) |x11_instance| {
        if (x11_instance == .string) params.x11_instance = allocator.dupe(u8, x11_instance.string) catch return error.OutOfMemory else if (x11_instance != .null) return error.InvalidRequest;
    }
    if (obj.get("backend")) |backend| {
        if (backend == .string) params.backend = allocator.dupe(u8, backend.string) catch return error.OutOfMemory else if (backend != .null) return error.InvalidRequest;
    }
    if (obj.get("dialog")) |dialog| {
        if (dialog == .bool) params.dialog = dialog.bool else if (dialog != .null) return error.InvalidRequest;
    }
    return .{ .match_window_rules = params };
}

/// "next", "prev" or a layout's index.
fn layoutTarget(value: std.json.Value) error{InvalidRequest}!LayoutTarget {
    return switch (value) {
        .string => |name| LayoutTarget.named(name) orelse error.InvalidRequest,
        .integer => |index| .{ .index = std.math.cast(u32, index) orelse return error.InvalidRequest },
        else => error.InvalidRequest,
    };
}

pub fn parseQueryParams(allocator: std.mem.Allocator, command_tag: commands.RouteTag(.query), params: ?std.json.ObjectMap) ParseError!Request {
    switch (command_tag) {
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

pub fn requiredText(allocator: std.mem.Allocator, fields: std.json.ObjectMap, key: []const u8, max: usize) ParseError![]const u8 {
    const value = fields.get(key) orelse return error.InvalidRequest;
    if (value != .string or value.string.len == 0 or value.string.len > max or std.mem.indexOfScalar(u8, value.string, 0) != null) return error.InvalidRequest;
    return allocator.dupe(u8, value.string);
}

/// `requiredText`'s check, without the copy.
fn validText(value: std.json.Value, max: usize) bool {
    return value == .string and value.string.len != 0 and value.string.len <= max and std.mem.indexOfScalar(u8, value.string, 0) == null;
}
pub fn persistParam(fields: std.json.ObjectMap) ParseError!bool {
    const value = fields.get("persist") orelse return true;
    if (value != .bool) return error.InvalidRequest;
    return value.bool;
}

pub fn parseActionParams(allocator: std.mem.Allocator, command_tag: commands.RouteTag(.action), params: ?std.json.ObjectMap) ParseError!Action {
    switch (command_tag) {
        .settings_action => {
            const fields = params orelse return error.InvalidRequest;
            const value = fields.get("action") orelse return error.InvalidRequest;
            return .{ .settings_action = std.json.parseFromValueLeaky(@import("protocol_settings.zig").Action, allocator, value, .{}) catch return error.InvalidRequest };
        },
        .open_control_center => {
            const page = if (params) |fields| fields.get("page") orelse .null else std.json.Value.null;
            return .{ .open_control_center = .{ .page = switch (page) {
                .null => null,
                .string => |name| std.meta.stringToEnum(@import("protocol_settings.zig").Page, name) orelse return error.InvalidRequest,
                else => return error.InvalidRequest,
            } } };
        },
        .theme_apply => {
            const fields = params orelse return error.InvalidRequest;
            return .{ .theme_apply = .{ .id = try requiredText(allocator, fields, "id", 64) } };
        },
        .theme_install => {
            const fields = params orelse return error.InvalidRequest;
            const replace_value = fields.get("replace");
            if (replace_value != null and replace_value.? != .bool) return error.InvalidRequest;
            return .{ .theme_install = .{ .path = try requiredText(allocator, fields, "path", 4095), .replace = if (replace_value) |value| value.bool else false } };
        },
        .switch_layout => {
            const fields = params orelse return error.InvalidRequest;
            return .{ .switch_layout = try layoutTarget(fields.get("layout") orelse return error.InvalidRequest) };
        },
        .switch_input_source => {
            const fields = params orelse return error.InvalidRequest;
            return .{ .switch_input_source = try layoutTarget(fields.get("source") orelse return error.InvalidRequest) };
        },
        .set_touch_mapping => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse return error.InvalidRequest;
            const output_v = fields.get("output") orelse return error.InvalidRequest;
            // Validate both before allocating either, so a rejected request
            // cannot leak its peer's copy.
            if (!validText(id_v, 1024) or !validText(output_v, 256)) return error.InvalidRequest;
            return .{ .set_touch_mapping = .{
                .id = try requiredText(allocator, fields, "id", 1024),
                .output = try requiredText(allocator, fields, "output", 256),
            } };
        },
        .focus_window => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse fields.get("window_id") orelse return error.InvalidRequest;
            return .{ .focus_window = .{ .id = try parseU64(id_v) } };
        },
        .close_window => {
            var id: ?u64 = null;
            if (params) |fields| {
                if (fields.get("id")) |id_v| id = try parseOptU64(id_v);
                if (id == null) {
                    if (fields.get("window_id")) |id_v| id = try parseOptU64(id_v);
                }
            }
            return .{ .close_window = .{ .id = id } };
        },
        .move_window_to => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse fields.get("window_id") orelse return error.InvalidRequest;
            const x_v = fields.get("x");
            const y_v = fields.get("y");
            const output_v = fields.get("output");
            if ((x_v == null) != (y_v == null) and output_v == null) return error.InvalidRequest;
            var output: ?[]const u8 = null;
            if (x_v == null) {
                if (output_v) |value| {
                    if (value != .string or value.string.len == 0) return error.InvalidRequest;
                    output = try allocator.dupe(u8, value.string);
                }
            }
            if (x_v == null and output == null) return error.InvalidRequest;
            return .{ .move_window_to = .{
                .id = try parseU64(id_v),
                .x = if (x_v) |value| try parseI32(value) else 0,
                .y = if (y_v) |value| try parseI32(value) else 0,
                .output = output,
            } };
        },
        .spawn => {
            const fields = params orelse return error.InvalidRequest;
            const argv_val = fields.get("argv") orelse return error.InvalidRequest;
            if (argv_val != .array or argv_val.array.items.len > 256) return error.InvalidRequest;
            var list = std.ArrayList([]const u8).empty;
            for (argv_val.array.items) |item| {
                if (item != .string or item.string.len > 4096) return error.InvalidRequest;
                const str = allocator.dupe(u8, item.string) catch return error.OutOfMemory;
                list.append(allocator, str) catch return error.OutOfMemory;
            }
            return .{ .spawn = .{ .argv = list.toOwnedSlice(allocator) catch return error.OutOfMemory } };
        },
        .move_cursor => {
            const fields = params orelse return error.InvalidRequest;
            const x_v = fields.get("x") orelse return error.InvalidRequest;
            const y_v = fields.get("y") orelse return error.InvalidRequest;
            const output = try parseOptionalOutputName(allocator, fields);
            return .{ .move_cursor = .{
                .x = try parseI32(x_v),
                .y = try parseI32(y_v),
                .output = output,
            } };
        },
        .move_cursor_relative => {
            const fields = params orelse return error.InvalidRequest;
            const dx_v = fields.get("dx") orelse return error.InvalidRequest;
            const dy_v = fields.get("dy") orelse return error.InvalidRequest;
            return .{ .move_cursor_relative = .{
                .dx = try parseI32(dx_v),
                .dy = try parseI32(dy_v),
            } };
        },
        .pointer_button => {
            const fields = params orelse return error.InvalidRequest;
            const b_v = fields.get("button") orelse return error.InvalidRequest;
            const pr_v = fields.get("pressed") orelse return error.InvalidRequest;
            if (pr_v != .bool) return error.InvalidRequest;
            return .{ .pointer_button = .{ .button = try parseU32(b_v), .pressed = pr_v.bool } };
        },
        .click => {
            var btn: u32 = 0x110;
            if (params) |fields| {
                if (fields.get("button")) |b_v| btn = try parseU32(b_v);
            }
            return .{ .click = .{ .button = btn } };
        },
        .scroll => {
            const fields = params orelse return error.InvalidRequest;
            const dx_v = fields.get("dx") orelse return error.InvalidRequest;
            const dy_v = fields.get("dy") orelse return error.InvalidRequest;
            var finger = false;
            if (fields.get("finger")) |finger_value| {
                if (finger_value != .bool) return error.InvalidRequest;
                finger = finger_value.bool;
            }
            return .{ .scroll = .{ .dx = try parseF64(dx_v), .dy = try parseF64(dy_v), .finger = finger } };
        },
        .pinch => {
            const fields = params orelse return error.InvalidRequest;
            const phase = try parseGesturePhase(fields.get("phase") orelse return error.InvalidRequest);
            var scale: f64 = 1;
            var dx: f64 = 0;
            var dy: f64 = 0;
            var rotation: f64 = 0;
            var fingers: u32 = 2;
            var canceled = false;
            if (fields.get("scale")) |scale_value| scale = try parseF64(scale_value);
            if (fields.get("dx")) |value| dx = try parseF64(value);
            if (fields.get("dy")) |value| dy = try parseF64(value);
            if (fields.get("rotation")) |rotation_value| rotation = try parseF64(rotation_value);
            if (fields.get("fingers")) |fingers_value| fingers = try parseU32(fingers_value);
            if (fields.get("cancelled")) |canceled_value| {
                if (canceled_value != .bool) return error.InvalidRequest;
                canceled = canceled_value.bool;
            }
            return .{ .pinch = .{
                .phase = phase,
                .scale = scale,
                .dx = dx,
                .dy = dy,
                .rotation = rotation,
                .fingers = fingers,
                .fingers_supplied = fields.contains("fingers"),
                .canceled = canceled,
            } };
        },
        .swipe => {
            const fields = params orelse return error.InvalidRequest;
            const phase = try parseGesturePhase(fields.get("phase") orelse return error.InvalidRequest);
            var dx: f64 = 0;
            var dy: f64 = 0;
            var fingers: u32 = 2;
            var canceled = false;
            if (fields.get("dx")) |value| dx = try parseF64(value);
            if (fields.get("dy")) |value| dy = try parseF64(value);
            if (fields.get("fingers")) |fingers_value| fingers = try parseU32(fingers_value);
            if (fields.get("cancelled")) |canceled_value| {
                if (canceled_value != .bool) return error.InvalidRequest;
                canceled = canceled_value.bool;
            }
            return .{ .swipe = .{
                .phase = phase,
                .dx = dx,
                .dy = dy,
                .fingers = fingers,
                .fingers_supplied = fields.contains("fingers"),
                .canceled = canceled,
            } };
        },
        .hold => {
            const fields = params orelse return error.InvalidRequest;
            const phase = try parseGesturePhase(fields.get("phase") orelse return error.InvalidRequest);
            var fingers: u32 = 2;
            var canceled = false;
            if (fields.get("fingers")) |fingers_value| fingers = try parseU32(fingers_value);
            if (fields.get("cancelled")) |canceled_value| {
                if (canceled_value != .bool) return error.InvalidRequest;
                canceled = canceled_value.bool;
            }
            return .{ .hold = .{
                .phase = phase,
                .fingers = fingers,
                .canceled = canceled,
            } };
        },
        .key => {
            const fields = params orelse return error.InvalidRequest;
            const kc_v = fields.get("keycode") orelse return error.InvalidRequest;
            const pr_v = fields.get("pressed") orelse return error.InvalidRequest;
            if (pr_v != .bool) return error.InvalidRequest;
            return .{ .key = .{ .keycode = try parseU32(kc_v), .pressed = pr_v.bool } };
        },
        .key_press => {
            const fields = params orelse return error.InvalidRequest;
            const k_v = fields.get("key") orelse return error.InvalidRequest;
            if (k_v != .string or k_v.string.len > 64) return error.InvalidRequest;
            const key = allocator.dupe(u8, k_v.string) catch return error.OutOfMemory;
            return .{ .key_press = .{ .key = key } };
        },
        .type_text => {
            const fields = params orelse return error.InvalidRequest;
            const t_v = fields.get("text") orelse return error.InvalidRequest;
            if (t_v != .string or t_v.string.len > 65536) return error.InvalidRequest;
            const text = allocator.dupe(u8, t_v.string) catch return error.OutOfMemory;
            return .{ .type_text = .{ .text = text } };
        },
        .drag => {
            const fields = params orelse return error.InvalidRequest;
            const fx_val = fields.get("from_x") orelse return error.InvalidRequest;
            const fy_val = fields.get("from_y") orelse return error.InvalidRequest;
            const tx_val = fields.get("to_x") orelse return error.InvalidRequest;
            const ty_val = fields.get("to_y") orelse return error.InvalidRequest;
            var button: u32 = 0x110;
            if (fields.get("button")) |b_val| button = try parseU32(b_val);
            const output = try parseOptionalOutputName(allocator, fields);
            return .{ .drag = .{
                .from_x = try parseI32(fx_val),
                .from_y = try parseI32(fy_val),
                .to_x = try parseI32(tx_val),
                .to_y = try parseI32(ty_val),
                .button = button,
                .output = output,
            } };
        },
        .screenshot => {
            const output = try parseOptionalOutputName(allocator, params);
            var window_id: ?u64 = null;
            var mode: ?[]const u8 = null;
            var include_cursor: bool = false;
            var path: ?[]const u8 = null;
            var crop: ?RectData = null;
            var crop_space: ?[]const u8 = null;

            if (params) |fields| {
                if (fields.get("window_id")) |win_v| window_id = try parseOptU64(win_v);
                if (fields.get("mode")) |m_v| {
                    if (m_v == .string) {
                        if (m_v.string.len > 64) return error.InvalidRequest;
                        mode = allocator.dupe(u8, m_v.string) catch return error.OutOfMemory;
                    } else if (m_v != .null) return error.InvalidRequest;
                }
                if (fields.get("include_cursor")) |ic_v| {
                    if (ic_v == .bool) include_cursor = ic_v.bool else return error.InvalidRequest;
                }
                if (fields.get("path")) |path_value| {
                    if (path_value == .string) {
                        if (path_value.string.len > 4096) return error.InvalidRequest;
                        path = allocator.dupe(u8, path_value.string) catch return error.OutOfMemory;
                    } else if (path_value != .null) return error.InvalidRequest;
                }
                if (fields.get("crop")) |cr_v| {
                    if (cr_v != .null) crop = try parseRect(cr_v);
                }
                if (fields.get("crop_space")) |cs_v| {
                    if (cs_v == .string) {
                        if (cs_v.string.len > 64) return error.InvalidRequest;
                        crop_space = allocator.dupe(u8, cs_v.string) catch return error.OutOfMemory;
                    } else if (cs_v != .null) return error.InvalidRequest;
                }
            }
            return .{ .screenshot = .{
                .output = output,
                .window_id = window_id,
                .mode = mode,
                .include_cursor = include_cursor,
                .path = path,
                .crop = crop,
                .crop_space = crop_space,
            } };
        },

        .set_camera => {
            const fields = params orelse return error.InvalidRequest;
            const x_v = fields.get("x") orelse return error.InvalidRequest;
            const y_v = fields.get("y") orelse return error.InvalidRequest;
            return .{ .set_camera = .{
                .x = try parseI32(x_v),
                .y = try parseI32(y_v),
            } };
        },

        .set_zoom => {
            const fields = params orelse return error.InvalidRequest;
            const pct_v = fields.get("percent") orelse return error.InvalidRequest;
            if (pct_v != .integer) return error.InvalidRequest;
            if (pct_v.integer < 1 or pct_v.integer > 100) return error.InvalidRequest;
            return .{ .set_zoom = .{ .percent = @intCast(pct_v.integer) } };
        },
        .set_master_volume => {
            const fields = params orelse return error.InvalidRequest;
            const vol_v = fields.get("volume") orelse return error.InvalidRequest;
            return .{ .set_master_volume = .{ .volume = try parseVolume(vol_v) } };
        },

        .set_app_volume => {
            const fields = params orelse return error.InvalidRequest;
            const idx_v = fields.get("index") orelse return error.InvalidRequest;
            const vol_v = fields.get("volume") orelse return error.InvalidRequest;
            return .{ .set_app_volume = .{
                .index = try parseU32(idx_v),
                .volume = try parseVolume(vol_v),
            } };
        },
        .set_app_mute => {
            const fields = params orelse return error.InvalidRequest;
            const idx_v = fields.get("index") orelse return error.InvalidRequest;
            const m_v = fields.get("muted") orelse return error.InvalidRequest;
            if (m_v != .bool) return error.InvalidRequest;
            return .{ .set_app_mute = .{
                .index = try parseU32(idx_v),
                .muted = m_v.bool,
            } };
        },

        .set_anim_time => {
            const fields = params orelse return error.InvalidRequest;
            const ms_val = fields.get("ms") orelse return error.InvalidRequest;
            const ms: ?i64 = switch (ms_val) {
                .integer => |i| i,
                .null => null,
                else => return error.InvalidRequest,
            };
            return .{ .set_anim_time = .{ .ms = ms } };
        },

        .wait_for => {
            return parseWaitForParams(allocator, params orelse return error.InvalidRequest);
        },
        .wait_for_frame => {
            return parseWaitForFrameParams(allocator, params);
        },
        .dump_buffer => {
            return parseDumpBufferParams(allocator, params orelse return error.InvalidRequest);
        },
        .sample_pixels => {
            return parseSamplePixelsParams(allocator, params orelse return error.InvalidRequest);
        },

        .set_output_config => return .{ .set_output_config = try parseOutputConfigParams(allocator, params) },
        .set_idle_config => {
            const fields = params orelse return error.InvalidRequest;
            var enabled: ?bool = null;
            var blank: ?u32 = null;
            var suspend_sec: ?u32 = null;
            if (fields.get("enabled")) |ev| {
                if (ev == .bool) enabled = ev.bool else return error.InvalidRequest;
            }
            if (fields.get("blank_after_seconds")) |blank_after_seconds| blank = try parseU32(blank_after_seconds);
            if (fields.get("suspend_after_seconds")) |suspend_after_seconds| suspend_sec = try parseU32(suspend_after_seconds);
            return .{ .set_idle_config = .{
                .enabled = enabled,
                .blank_after_seconds = blank,
                .suspend_after_seconds = suspend_sec,
            } };
        },
        .advance_idle_time => {
            const fields = params orelse return error.InvalidRequest;
            const sec_v = fields.get("seconds") orelse return error.InvalidRequest;
            return .{ .advance_idle_time = .{ .seconds = try parseU32(sec_v) } };
        },
        .set_service_mode => {
            const fields = params orelse return error.InvalidRequest;
            const service = try requiredText(allocator, fields, "service", 255);
            if (!std.mem.endsWith(u8, service, ".service") or std.mem.indexOfAny(u8, service, "/\\\n\r") != null or service[0] == '-') return error.InvalidRequest;
            const mode = fields.get("mode") orelse return error.InvalidRequest;
            if (mode != .string) return error.InvalidRequest;
            return .{ .set_service_mode = .{ .service = service, .mode = std.meta.stringToEnum(ServiceMode, mode.string) orelse return error.InvalidRequest } };
        },
        .play_sound => {
            const fields = params orelse return error.InvalidRequest;
            return .{ .play_sound = .{ .event = try requiredText(allocator, fields, "event", 128) } };
        },
        .set_wallpaper => {
            const fields = params orelse return error.InvalidRequest;
            const value = fields.get("path") orelse return error.InvalidRequest;
            if (value != .string or value.string.len > 4096 or std.mem.indexOfScalar(u8, value.string, 0) != null) return error.InvalidRequest;
            return .{ .set_wallpaper = .{ .path = try allocator.dupe(u8, value.string), .persist = try persistParam(fields) } };
        },
        .set_accent_color => {
            const fields = params orelse return error.InvalidRequest;
            const value = fields.get("color") orelse return error.InvalidRequest;
            if (value != .string or (value.string.len != 7 and value.string.len != 9) or value.string[0] != '#') return error.InvalidRequest;
            var color: [4]f32 = .{ 0, 0, 0, 1 };
            for (0..(value.string.len - 1) / 2) |i| {
                const channel = std.fmt.parseInt(u8, value.string[1 + i * 2 .. 3 + i * 2], 16) catch return error.InvalidRequest;
                color[i] = @as(f32, @floatFromInt(channel)) / 255;
            }
            return .{ .set_accent_color = .{ .color = color, .persist = try persistParam(fields) } };
        },
        .set_night_light => {
            const fields = params orelse return error.InvalidRequest;
            var enabled: ?bool = null;
            var temperature: ?u16 = null;
            if (fields.get("enabled")) |enabled_value| {
                if (enabled_value != .bool) return error.InvalidRequest;
                enabled = enabled_value.bool;
            }
            if (fields.get("temperature")) |temperature_value| {
                const number = try parseU32(temperature_value);
                if (number < 1700 or number > 10000) return error.InvalidRequest;
                temperature = @intCast(number);
            }
            if (enabled == null and temperature == null) return error.InvalidRequest;
            return .{ .set_night_light = .{ .enabled = enabled, .temperature = temperature, .persist = try persistParam(fields) } };
        },
        .set_night_light_clock => {
            var sec: ?i64 = null;
            if (params) |fields| {
                if (fields.get("unix_seconds")) |unix_seconds| sec = try parseOptI64(unix_seconds);
            }
            return .{ .set_night_light_clock = .{ .unix_seconds = sec } };
        },
        .set_cursor_theme => {
            const fields = params orelse return error.InvalidRequest;
            const theme_v = fields.get("xcursor") orelse return error.InvalidRequest;
            if (theme_v != .string or theme_v.string.len > 256) return error.InvalidRequest;
            var hyprcursor: ?[]const u8 = null;
            if (fields.get("hyprcursor")) |id_v| {
                if (id_v != .string or id_v.string.len > 256) return error.InvalidRequest;
                hyprcursor = allocator.dupe(u8, id_v.string) catch return error.OutOfMemory;
            }
            var size: ?u32 = null;
            if (fields.get("size")) |size_v| size = try parseU32(size_v);
            var force = false;
            if (fields.get("force")) |force_v| {
                if (force_v != .bool) return error.InvalidRequest;
                force = force_v.bool;
            }
            var picker = true;
            if (fields.get("picker")) |picker_v| {
                if (picker_v != .bool) return error.InvalidRequest;
                picker = picker_v.bool;
            }
            const theme = allocator.dupe(u8, theme_v.string) catch return error.OutOfMemory;
            return .{ .set_cursor_theme = .{
                .xcursor = theme,
                .hyprcursor = hyprcursor,
                .size = size,
                .force = force,
                .picker = picker,
            } };
        },
        .set_desktop_mode => {
            const fields = params orelse return error.InvalidRequest;
            const mode = fields.get("mode") orelse return error.InvalidRequest;
            if (mode != .string) return error.InvalidRequest;
            return .{ .set_desktop_mode = .{ .mode = @import("config").loader.DesktopMode.fromName(mode.string) orelse return error.InvalidRequest, .persist = try persistParam(fields) } };
        },
        .switch_workspace, .move_to_workspace, .set_workspace_layout => {
            const fields = params orelse return error.InvalidRequest;
            const id = try parseU32(fields.get("workspace") orelse return error.InvalidRequest);
            if (id == 0 or id > 32) return error.InvalidRequest;
            switch (command_tag) {
                .switch_workspace => return .{ .switch_workspace = .{ .workspace = @intCast(id) } },
                .move_to_workspace => return .{ .move_to_workspace = .{ .id = try parseU64(fields.get("id") orelse return error.InvalidRequest), .workspace = @intCast(id) } },
                else => {
                    // `automatic` is the older form: true follows the desktop mode.
                    if (fields.get("automatic")) |automatic| {
                        if (automatic != .bool) return error.InvalidRequest;
                        return .{ .set_workspace_layout = .{ .workspace = @intCast(id), .layout = if (automatic.bool) null else .floating } };
                    }
                    const value = fields.get("layout") orelse return error.InvalidRequest;
                    if (value != .string) return error.InvalidRequest;
                    const layout = if (std.mem.eql(u8, value.string, "default")) null else std.meta.stringToEnum(@import("config").workspace_layout.Layout, value.string) orelse return error.InvalidRequest;
                    return .{ .set_workspace_layout = .{ .workspace = @intCast(id), .layout = layout } };
                },
            }
        },
        .set_window_gap => {
            const fields = params orelse return error.InvalidRequest;
            const gap = try parseU32(fields.get("gap") orelse return error.InvalidRequest);
            if (gap > 512) return error.InvalidRequest;
            return .{ .set_window_gap = .{ .gap = gap, .persist = try persistParam(fields) } };
        },
        .set_floating_apps => {
            const fields = params orelse return error.InvalidRequest;
            const values = fields.get("apps") orelse return error.InvalidRequest;
            if (values != .array or values.array.items.len > 256) return error.InvalidRequest;
            const apps = try allocator.alloc([]const u8, values.array.items.len);
            for (values.array.items, apps) |value, *dest| {
                if (value != .string or value.string.len == 0 or value.string.len > 512) return error.InvalidRequest;
                dest.* = try allocator.dupe(u8, value.string);
            }
            return .{ .set_floating_apps = .{ .apps = apps, .persist = try persistParam(fields) } };
        },
        .tiling_action => {
            const fields = params orelse return error.InvalidRequest;
            const action = fields.get("action") orelse return error.InvalidRequest;
            if (action != .string) return error.InvalidRequest;
            const tag = std.meta.stringToEnum(@import("config").keybinds.TilingAction, action.string) orelse return error.InvalidRequest;
            return .{ .tiling_action = .{ .action = tag, .id = if (fields.get("id")) |id| try parseOptU64(id) else null } };
        },
        .maximize_window => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse fields.get("window_id") orelse return error.InvalidRequest;
            return .{ .maximize_window = .{ .id = try parseU64(id_v) } };
        },
        .minimize_window => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse fields.get("window_id") orelse return error.InvalidRequest;
            return .{ .minimize_window = .{ .id = try parseU64(id_v) } };
        },
        .restore_window => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse fields.get("window_id") orelse return error.InvalidRequest;
            return .{ .restore_window = .{ .id = try parseU64(id_v) } };
        },
        .tab_group_join => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse return error.InvalidRequest;
            const into_v = fields.get("into") orelse return error.InvalidRequest;
            return .{ .tab_group_join = .{
                .id = try parseU64(id_v),
                .into = try parseU64(into_v),
                .index = if (fields.get("index")) |index| try parseOptU64(index) else null,
            } };
        },
        .tab_group_leave => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse return error.InvalidRequest;
            return .{ .tab_group_leave = .{ .id = try parseU64(id_v) } };
        },
        .fullscreen_window => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse fields.get("window_id") orelse return error.InvalidRequest;
            const output = try parseOptionalOutputName(allocator, fields);
            return .{ .fullscreen_window = .{ .id = try parseU64(id_v), .output = output } };
        },

        .set_window_size => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse fields.get("window_id") orelse return error.InvalidRequest;
            const w_v = fields.get("width") orelse return error.InvalidRequest;
            const h_v = fields.get("height") orelse return error.InvalidRequest;
            return .{ .set_window_size = .{
                .id = try parseU64(id_v),
                .width = try parseI32(w_v),
                .height = try parseI32(h_v),
            } };
        },
        .set_always_on_top => {
            const fields = params orelse return error.InvalidRequest;
            const id = fields.get("id") orelse return error.InvalidRequest;
            const enabled = fields.get("enabled") orelse return error.InvalidRequest;
            if (enabled != .bool) return error.InvalidRequest;
            return .{ .set_always_on_top = .{ .id = try parseU64(id), .enabled = enabled.bool } };
        },
        .set_window_zoom => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse fields.get("window_id") orelse return error.InvalidRequest;
            const p_v = fields.get("percent") orelse return error.InvalidRequest;
            if (p_v != .integer) return error.InvalidRequest;
            if (p_v.integer != 100 and p_v.integer != 85 and p_v.integer != 70 and p_v.integer != 55) return error.InvalidRequest;
            return .{ .set_window_zoom = .{
                .id = try parseU64(id_v),
                .percent = @intCast(p_v.integer),
            } };
        },
        .close_panel => {
            const fields = params orelse return error.InvalidRequest;
            const p_v = fields.get("panel") orelse return error.InvalidRequest;
            if (p_v != .string or p_v.string.len > 64) return error.InvalidRequest;
            const panel = allocator.dupe(u8, p_v.string) catch return error.OutOfMemory;
            return .{ .close_panel = .{ .panel = panel } };
        },

        .launch_app => {
            const fields = params orelse return error.InvalidRequest;
            const d_val = fields.get("desktop_id") orelse return error.InvalidRequest;
            if (d_val != .string or d_val.string.len > 256) return error.InvalidRequest;
            const desktop_id = allocator.dupe(u8, d_val.string) catch return error.OutOfMemory;
            var uris: []const []const u8 = &.{};
            if (fields.get("uris")) |values| {
                if (values != .array or values.array.items.len > 128) return error.InvalidRequest;
                const list = try allocator.alloc([]const u8, values.array.items.len);
                for (values.array.items, list) |value, *item| {
                    if (value != .string or value.string.len > 8192) return error.InvalidRequest;
                    item.* = try allocator.dupe(u8, value.string);
                }
                uris = list;
            }
            return .{ .launch_app = .{ .desktop_id = desktop_id, .uris = uris } };
        },
        .dismiss_notification => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse return error.InvalidRequest;
            var reason: ?u32 = null;
            if (fields.get("reason")) |r_v| reason = try parseOptU32(r_v);
            return .{ .dismiss_notification = .{ .id = try parseU32(id_v), .reason = reason } };
        },
        .invoke_notification_action => {
            const fields = params orelse return error.InvalidRequest;
            const id_v = fields.get("id") orelse return error.InvalidRequest;
            const key_v = fields.get("action_key") orelse return error.InvalidRequest;
            if (key_v != .string or key_v.string.len > 256) return error.InvalidRequest;
            const action_key = allocator.dupe(u8, key_v.string) catch return error.OutOfMemory;
            return .{ .invoke_notification_action = .{ .id = try parseU32(id_v), .action_key = action_key } };
        },
        .set_dnd => {
            const fields = params orelse return error.InvalidRequest;
            const en_v = fields.get("enabled") orelse return error.InvalidRequest;
            if (en_v != .bool) return error.InvalidRequest;
            return .{ .set_dnd = .{ .enabled = en_v.bool } };
        },
        .click_widget => {
            const fields = params orelse return error.InvalidRequest;
            const path_val = fields.get("path") orelse return error.InvalidRequest;
            if (path_val != .string or path_val.string.len == 0) return error.InvalidRequest;
            const path = allocator.dupe(u8, path_val.string) catch return error.OutOfMemory;

            var button: ?u32 = null;
            if (fields.get("button")) |b_v| {
                if (b_v != .null) button = try parseU32(b_v);
            }

            var at = FractionCoord{};
            if (fields.get("at")) |at_v| {
                if (at_v != .null) at = try parseFractionCoord(at_v);
            }

            return .{ .click_widget = .{
                .path = path,
                .button = button,
                .at = at,
            } };
        },
        .hover_widget => {
            const fields = params orelse return error.InvalidRequest;
            const path_val = fields.get("path") orelse return error.InvalidRequest;
            if (path_val != .string or path_val.string.len == 0) return error.InvalidRequest;
            const path = allocator.dupe(u8, path_val.string) catch return error.OutOfMemory;

            var at = FractionCoord{};
            if (fields.get("at")) |at_v| {
                if (at_v != .null) at = try parseFractionCoord(at_v);
            }

            return .{ .hover_widget = .{
                .path = path,
                .at = at,
            } };
        },
        inline else => |tag| return emptyAction(@tagName(tag)),
    }
}
