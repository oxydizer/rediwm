//! Backend-neutral decoration overrides. A Border rim is a presentation
//! policy, not a change to the user's saved other-app chrome preference.
const std = @import("std");
const loader = @import("loader.zig");
const rules = @import("window_rules.zig");
const Other = @FieldType(loader.CompositorConfig, "other_app_chrome");

pub fn effective(config: *const loader.CompositorConfig) Other {
    return if (config.window_controls == .border) .always else config.other_app_chrome;
}

pub fn decorationMode(config: *const loader.CompositorConfig, rule: ?rules.DecorationMode, is_xdg: bool, app_id: []const u8) rules.DecorationMode {
    if (rule) |explicit| return explicit;
    // Only RediWM Wayland clients negotiate their own headers regardless
    // of a global override. X11 decoration hints remain under that override.
    if (is_xdg and std.mem.startsWith(u8, app_id, "rediwm-")) return .auto;
    return switch (effective(config)) {
        .automatic => .auto,
        .always => .server,
        .never => .client,
    };
}

test "Border forces a foreign rim without changing the saved preference" {
    var cfg: loader.CompositorConfig = .{};
    for ([_]Other{ .automatic, .always, .never }, [_]rules.DecorationMode{ .auto, .server, .client }) |saved, buttons_mode| {
        cfg.other_app_chrome = saved;
        cfg.window_controls = .buttons;
        try std.testing.expectEqual(saved, effective(&cfg));
        try std.testing.expectEqual(buttons_mode, decorationMode(&cfg, null, true, "firefox"));
        cfg.window_controls = .border;
        try std.testing.expectEqual(Other.always, effective(&cfg));
        try std.testing.expectEqual(rules.DecorationMode.server, decorationMode(&cfg, null, true, "firefox"));
        try std.testing.expectEqual(rules.DecorationMode.server, decorationMode(&cfg, null, false, "foreign-x11"));
        try std.testing.expectEqual(rules.DecorationMode.auto, decorationMode(&cfg, null, true, "rediwm-files"));
        try std.testing.expectEqual(rules.DecorationMode.server, decorationMode(&cfg, null, false, "rediwm-files"));
        for ([_]rules.DecorationMode{ .auto, .server, .client }) |rule| {
            try std.testing.expectEqual(rule, decorationMode(&cfg, rule, true, "firefox"));
            try std.testing.expectEqual(rule, decorationMode(&cfg, rule, true, "rediwm-files"));
        }
        try std.testing.expectEqual(saved, cfg.other_app_chrome);
        cfg.window_controls = .buttons;
        try std.testing.expectEqual(buttons_mode, decorationMode(&cfg, null, true, "firefox"));
    }
}
