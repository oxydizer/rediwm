// Bounded, opt-in repaint provenance. Each site marks the direct request for
// repaint, not proof of a unique visible cause. Coalesced/nested requests are
// preserved as a union, and a publication without repaint has no source.
const std = @import("std");

pub const Site = enum(u6) {
    unknown,
    auto_layout_window_toggle_floating,
    auto_layout_desktop_layout_workspace_toggle,
    auto_layout_window_layout_action,
    capture_capture_discarded,
    capture_session_capture,
    cursor_destroyed,
    cursor_refresh,
    cursor_set_shape,
    dialog_window_parent,
    dialog_set_modal,
    direct_input_capabilities,
    direct_input_pointer,
    drag_end_grab,
    drag_start_drag,
    kms_enable_output,
    kms_show_first_frame,
    kms_show_first_frame_2,
    layer_gone,
    lock_surface_gone,
    lock_abandoned,
    lock_release,
    lock_lock_key,
    lock_lock_local,
    lock_desktop_request_cover,
    lock_request_lock,
    nested_frame_parent_tick,
    nested_frame_parent_discarded,
    nested_frame_gpu_ready,
    nested_output_resize,
    pointer_warp,
    pointer_constraints_gone,
    popup_popup_dismiss,
    screenshot_desktop_capture_request,
    seat_grab_move_to,
    seat_grab_start_grab,
    seat_grab_benchmark,
    seat_input_move_icon,
    seat_windows_seat_activate_window,
    seat_windows_switch_to,
    seat_windows_move_to,
    server_serve,
    shell_deadline,
    shell_worker,
    shell_idle,
    shell_desktop_guard_changed,
    shell_desktop_capture_picker_retire,
    shell_windows_desktop_benchmark_glx,
    subsurface_gone,
    surface_unmap,
    text_refresh_popup,
    transaction_present,
    transaction_tree_destroy,
    window_window_minimize,
    xwm_windows_detach,
    xwm_windows_associate,
    xwm_windows_publish_hints,
    xwm_windows_apply_modal,
    xwm_windows_observe_states,
    xwm_windows_read_property,
    xwm_windows_handle,
    xwm_windows_handle_2,
    xwm_windows_xwm_apply_snap,
    window_rules_changed,
};

pub const count = std.enums.values(Site).len;
pub const Detail = enum(u5) {
    panel,
    desktop,
    osd,
    tooltip,
    panel_preexisting,
    panel_clock,
    panel_workspace,
    panel_recording,
    panel_capture,
    panel_windows,
    panel_start,
    panel_notices,
    panel_power,
    panel_emoji,
    panel_calendar,
    panel_volume,
    panel_battery_shimmer,
    panel_settings,
    panel_geometry,
    band_visual,
};

pub fn detailBit(kind: Detail) u32 {
    return @as(u32, 1) << @intFromEnum(kind);
}

pub fn emit(server: anytype, site: Site) void {
    emitDetail(server, site, 0);
}

pub fn emitDetail(server: anytype, site: Site, detail: u32) void {
    if (server.*.causal_origin != null) {
        server.*.causal_origin_site = @intFromEnum(site);
        server.*.causal_origin_detail = detail;
    }
    @import("native_scene").repaint(server);
}

pub const Batch = struct {
    mask: u64 = 0,
    calls: u64 = 0,
    first: Site = .unknown,
    latest: Site = .unknown,
    detail: u32 = 0,

    pub fn note(self: *Batch, raw_site: u32, detail: u32) void {
        const site: Site = if (raw_site < count) @enumFromInt(raw_site) else .unknown;
        if (self.calls == 0) self.first = site;
        self.latest = site;
        self.calls +|= 1;
        self.mask |= @as(u64, 1) << @intFromEnum(site);
        self.detail |= detail;
    }

    pub fn merge(self: *Batch, other: Batch) void {
        if (other.calls == 0) return;
        if (self.calls == 0) self.first = other.first;
        self.latest = other.latest;
        self.calls +|= other.calls;
        self.mask |= other.mask;
        self.detail |= other.detail;
    }
};

test "nested and coalesced repaint sources preserve order, union and unknown" {
    var batch: Batch = .{};
    batch.note(@intFromEnum(Site.shell_deadline), detailBit(.panel_clock));
    batch.note(@intFromEnum(Site.shell_deadline), detailBit(.panel_battery_shimmer));
    var published: Batch = .{};
    published.merge(batch);
    batch = .{};
    batch.note(500, 0);
    batch.note(@intFromEnum(Site.transaction_present), 0);
    published.merge(batch);
    try std.testing.expectEqual(@as(u64, 4), published.calls);
    try std.testing.expectEqual(Site.shell_deadline, published.first);
    try std.testing.expectEqual(Site.transaction_present, published.latest);
    try std.testing.expectEqual(@as(u64, 3), @as(u64, @popCount(published.mask)));
    try std.testing.expect(published.mask & 1 != 0);
    try std.testing.expectEqual(detailBit(.panel_clock) | detailBit(.panel_battery_shimmer), published.detail);
    const before = published;
    published.merge(.{});
    try std.testing.expectEqualDeep(before, published);
}
