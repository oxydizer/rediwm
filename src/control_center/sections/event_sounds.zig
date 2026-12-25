//! Audio > Sounds. The catalog and preview controls remain available even
//! when no mixer is connected. Only automatic playback requires opting in.
const std = @import("std");
const i18n = @import("i18n");
const config = @import("config");
const cues = config.sound_cues.cues;
const Widget = @import("ui").layout.Widget;
const panel = @import("../panel.zig");
const Server = @import("../../Server.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const sounds = @import("../../audio/sounds.zig");

const Row = struct {
    children: [2]Widget = undefined,
    text: [3]Widget = undefined,
};

pub const Section = struct {
    header: [2]Widget = undefined,
    enable: [2]Widget = undefined,
    explanation: [2]Widget = undefined,
    rows: [cues.len]Row = undefined,
    contents: [cues.len + std.enums.values(config.sound_cues.Category).len]Widget = undefined,
    failed_preview: ?usize = null,
    preview_error: []const u8 = "",
    save_failed: bool = false,
};

pub fn append(cc: *panel.ControlCenter) void {
    const section = &cc.event_sounds;
    const cfg = cc.server.config.compositor;
    const detail = if (section.save_failed)
        i18n.tr("Could not save the sound setting.")
    else if (!cfg.sound_enabled)
        i18n.tr("Desktop sounds are disabled in the configuration. You can still preview them.")
    else
        i18n.tr("Preview Enterprise LCARS sounds even when automatic playback is off.");
    section.enable = .{
        panel.rowText(&section.explanation, i18n.tr("Play sounds automatically"), detail),
        .{ .name = "automatic_sounds", .kind = .{ .toggle = .{
            .on = cfg.automatic_sounds,
            .owner = cc,
            .on_change = changed,
        } } },
    };
    section.header = .{ panel.sectionTitle(i18n.tr("Sounds")), panel.settingRow(&section.enable) };
    var header = panel.card(&section.header);
    header.name = "event_sounds";
    header.grid_span = true;
    cc.append(header);

    var count: usize = 0;
    var start: usize = 0;
    inline for (cues, 0..) |cue, i| {
        if (comptime i == 0 or cues[i - 1].category != cue.category) {
            if (i != 0) cc.append(panel.card(section.contents[start..count]));
            start = count;
            section.contents[count] = panel.sectionTitle(switch (cue.category) {
                .system => i18n.tr("System"),
                .windows => i18n.tr("Windows"),
                .alerts => i18n.tr("Alerts"),
                .interface => i18n.tr("Interface"),
                .hardware => i18n.tr("Hardware"),
            });
            count += 1;
        }
        const row = &section.rows[i];
        const specs = comptime std.fmt.comptimePrint("{s} · {d} ms · {d} Hz", .{ cue.voice, cue.duration_ms, cue.peak_hz });
        row.text = .{
            panel.settingLabel(cue.name),
            panel.description(cue.event ++ " · " ++ cue.mapping),
            panel.description(if (section.failed_preview == i) section.preview_error else specs),
        };
        row.children = .{
            .{ .kind = .container, .direction = .column, .gap = panel.metrics.label_gap, .children = &row.text },
            .{ .name = "preview_" ++ cue.mapping, .kind = .{ .button = .{
                .label = i18n.tr("Play"),
                .leading_icon = .play,
                .owner = cc,
                .id = i,
                .on_click = preview,
            } } },
        };
        section.contents[count] = panel.settingRow(&row.children);
        count += 1;
    }
    cc.append(panel.card(section.contents[start..count]));
}

pub fn preview(owner: ?*anyopaque, id: usize) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    const section = &cc.event_sounds;
    sounds.preview(cc.server, id) catch |err| {
        section.failed_preview = id;
        section.preview_error = switch (err) {
            error.SoundPlayersBusy => i18n.tr("Wait for a sound to finish."),
            error.SoundPlayerUnavailable => i18n.tr("Playback requires paplay."),
            else => i18n.tr("Could not play this sound."),
        };
        cc.refresh();
        return;
    };
    if (section.failed_preview != null) {
        section.failed_preview = null;
        cc.refresh();
    }
}

fn changed(owner: ?*anyopaque, _: usize, on: bool) void {
    const cc: *panel.ControlCenter = @ptrCast(@alignCast(owner orelse return));
    save_jobs.queueWith(cc.server, config.setting_save.saveCompositor, .{ "automatic_sounds", on }, .{}, on, saved) catch |err|
        saved(cc.server, on, err);
}

fn saved(server: *Server, on: bool, result: anyerror!void) void {
    if (result) |_| server.config.compositor.automatic_sounds = on else |_| {}
    if (server.input.open_control_center) |cc| {
        cc.event_sounds.save_failed = std.meta.isError(result);
        if (cc.showingPage(.audio)) cc.refresh();
    }
}
