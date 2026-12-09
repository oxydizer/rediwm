const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");

const Server = @import("../Server.zig");
const Output = @import("../Output.zig");
const Head = @import("../Head.zig");
const loader = @import("config").loader;
const NightLightConfig = loader.NightLightConfig;
const color = @import("color.zig");
const schedule = @import("config").schedule;
const solar = @import("solar.zig");
const protocol = @import("../ipc/protocol.zig");

const log = std.log.scoped(.night_light);

const c_time = @import("c");

pub const NightLight = struct {
    server: ?*Server = null,
    config: NightLightConfig = .{},
    clock_override: ?i64 = null,
    timer_source: ?*wl.EventSource = null,

    current_temperature: u16 = 6500,
    current_phase: protocol.NightLightPhase = .off,
    next_change_unix: ?i64 = null,

    pub fn init(self: *NightLight, server: *Server, config: NightLightConfig) !void {
        self.server = server;
        self.config = config;
        self.clock_override = null;

        const loop = server.wl_server.getEventLoop();
        self.timer_source = loop.addTimer(*NightLight, handleTimerCallback, self) catch |err| blk: {
            log.warn("init: failed to register timer: {}", .{err});
            break :blk null;
        };

        self.tick();
    }

    pub fn deinit(self: *NightLight) void {
        if (self.timer_source) |source| {
            source.remove();
            self.timer_source = null;
        }
    }

    fn handleTimerCallback(self: *NightLight) c_int {
        self.tick();
        return 0;
    }

    pub fn setClockOverride(self: *NightLight, override_sec: ?i64) void {
        self.clock_override = override_sec;
        self.tick();
    }

    pub fn reconfigure(self: *NightLight, new_config: NightLightConfig) void {
        self.config = new_config;
        self.tick();
    }

    fn disarmTimer(self: *NightLight) void {
        if (self.timer_source) |source| {
            source.timerUpdate(0) catch {};
        }
    }

    fn setTimerMs(self: *NightLight, ms: u32) void {
        if (self.timer_source) |source| {
            source.timerUpdate(@intCast(ms)) catch |err| {
                log.warn("setTimerMs: timerUpdate failed: {}", .{err});
            };
        }
    }

    pub fn tick(self: *NightLight) void {
        c_time.tzset();
        const now: c_time.time_t = if (self.clock_override) |clock_override| @intCast(clock_override) else c_time.time(null);
        var tm_storage: c_time.struct_tm = undefined;
        const broken_down = c_time.localtime_r(&now, &tm_storage);
        const utc_offset_s: i32 = if (broken_down) |found| @intCast(found.*.tm_gmtoff) else 0;
        const now_unix: i64 = @intCast(now);

        if (!self.config.enabled) {
            self.current_temperature = 6500;
            self.current_phase = .off;
            self.next_change_unix = null;
            self.disarmTimer();
            self.retargetAll();
            return;
        }

        switch (self.config.schedule) {
            .always => {
                self.current_temperature = self.config.temperature;
                self.current_phase = .night;
                self.next_change_unix = null;
                self.disarmTimer();
                self.retargetAll();
            },
            .fixed => {
                const eval = schedule.evaluate(self.config, now_unix, utc_offset_s);
                self.current_temperature = eval.temperature;
                self.current_phase = switch (eval.phase) {
                    .off => .off,
                    .day => .day,
                    .to_night => .to_night,
                    .night => .night,
                    .to_day => .to_day,
                };
                self.next_change_unix = eval.next_change_unix;
                self.retargetAll();

                // Re-arm timer:
                // 10s during a ramp; otherwise min(next_change - now, 60s)
                if (eval.phase == .to_night or eval.phase == .to_day) {
                    self.setTimerMs(10_000);
                } else {
                    const diff = if (eval.next_change_unix) |ncu| ncu - now_unix else 60;
                    const secs = @max(1, @min(diff, 60));
                    self.setTimerMs(@intCast(secs * 1000));
                }
            },
            .sun => {
                const lat = self.config.latitude orelse 0.0;
                const lon = self.config.longitude orelse 0.0;
                const elevation = solar.elevation(now_unix, lat, lon);
                const el_next = solar.elevation(now_unix + 60, lat, lon);
                const rising = el_next > elevation;

                const day_temp = self.config.day_temperature;
                const night_temp = self.config.temperature;

                if (elevation >= 0.0) {
                    self.current_phase = .day;
                    self.current_temperature = day_temp;
                } else if (elevation <= -6.0) {
                    self.current_phase = .night;
                    self.current_temperature = night_temp;
                } else {
                    self.current_phase = if (rising) .to_day else .to_night;
                    const progress = -elevation / 6.0; // 0.0 at day (0°), 1.0 at night (-6°)
                    // Interpolate in mireds:
                    const mired_day = 1_000_000.0 / @as(f64, @floatFromInt(day_temp));
                    const mired_night = 1_000_000.0 / @as(f64, @floatFromInt(night_temp));
                    const mired = mired_day + progress * (mired_night - mired_day);
                    self.current_temperature = @intFromFloat(@round(1_000_000.0 / mired));
                }
                self.next_change_unix = null;
                self.retargetAll();
                // Sun mode always uses the 60s cap:
                self.setTimerMs(60_000);
            },
        }
    }

    pub fn retargetAll(self: *NightLight) void {
        const server = self.server orelse return;
        var it = server.heads.iterator(.forward);
        while (it.next()) |head| {
            self.retargetOutput(head);
        }
    }

    pub fn outputTemperature(self: *NightLight, head: *Head) u16 {
        const server = self.server orelse return 6500;
        if (!self.config.enabled) return 6500;
        const name = std.mem.span(head.wlr_output.name);
        for (server.config.outputs) |out_cfg| {
            if (std.mem.eql(u8, out_cfg.name, name)) {
                if (!out_cfg.night_light) return 6500;
                break;
            }
        }
        return self.current_temperature;
    }

    pub fn queryInfo(self: *NightLight) struct {
        enabled: bool,
        schedule: []const u8,
        phase: protocol.NightLightPhase,
        temperature: u16,
        next_change_unix: ?i64,
        clock_overridden: bool,
    } {
        return .{
            .enabled = self.config.enabled,
            .schedule = @tagName(self.config.schedule),
            .phase = self.current_phase,
            .temperature = self.current_temperature,
            .next_change_unix = self.next_change_unix,
            .clock_overridden = self.clock_override != null,
        };
    }

    pub fn retargetOutput(self: *NightLight, head: *Head) void {
        const server = self.server orelse return;
        if (head.color.external != null) return;
        if (head.user_disabled) {
            head.color.status = .disabled;
            return;
        }

        const name = std.mem.span(head.wlr_output.name);
        var nl_enabled = true;
        var gamma: f32 = 1.0;
        for (server.config.outputs) |out_cfg| {
            if (std.mem.eql(u8, out_cfg.name, name)) {
                nl_enabled = out_cfg.night_light;
                gamma = out_cfg.gamma;
                break;
            }
        }

        // On an HDR signal night light is part of the encode (head/hdr.zig):
        // the gamma table, which would act on PQ, stays neutral.
        const hdr = @import("../head/hdr.zig");
        const hdr_signal = hdr.signal(head);
        if (hdr_signal) {
            hdr.sync(head);
            gamma = 1.0;
        }
        const target_temp: u16 = if (self.config.enabled and nl_enabled and !hdr_signal) self.current_temperature else 6500;
        const is_neutral = (target_temp == 6500 and gamma == 1.0);

        const gamma_size = head.wlr_output.getGammaSize();
        const target_key: Output.ColorKey = .{
            .temperature = @intCast(((target_temp + 5) / 10) * 10),
            .gamma_milli = @intFromFloat(@round(gamma * 1000.0)),
            .gamma_size = gamma_size,
        };

        if (is_neutral) {
            if (head.color.transform == null and (head.color.status == .neutral or head.color.status == .unsupported)) {
                // Already neutral and no transform attached.
                head.color.status = .neutral;
                head.color.key = target_key;
                return;
            }
            if (gamma_size < 2) {
                head.color.replaceTransform(null);
                head.color.status = .neutral;
                head.color.pending = false;
                head.color.key = target_key;
                return;
            }
            // Transitioning to neutral with gamma_size >= 2! Commit NULL transform to restore default.
            head.color.replaceTransform(null);
            head.color.key = target_key;
            head.color.pending = true;
            head.color.consecutive_failures = 0;
            head.wlr_output.scheduleFrame();
            return;
        }

        // Non-neutral target: check hardware gamma LUT support
        if (gamma_size < 2) {
            if (head.color.status != .unsupported) {
                head.color.status = .unsupported;
                if (!head.color.logged_unsupported) {
                    head.color.logged_unsupported = true;
                    log.warn("{s}: hardware gamma LUT unsupported (gamma size {})", .{ head.wlr_output.name, gamma_size });
                }
            }
            return;
        }

        // Non-neutral target:
        if (head.color.key) |k| {
            if (std.meta.eql(k, target_key) and head.color.status != .pending) {
                // Dedupe: target unchanged!
                return;
            }
        }

        // Build LUT:
        const gpa = @import("../main.zig").gpa;
        const r = gpa.alloc(u16, gamma_size) catch return;
        defer gpa.free(r);
        const g = gpa.alloc(u16, gamma_size) catch return;
        defer gpa.free(g);
        const b = gpa.alloc(u16, gamma_size) catch return;
        defer gpa.free(b);

        const white = color.whitepoint(target_temp);
        color.fillLut(r, g, b, white, gamma);

        const new_transform = Output.wlr_color_transform_init_lut_3x1d(gamma_size, r.ptr, g.ptr, b.ptr);
        if (new_transform == null) {
            log.err("failed to create color transform for output '{s}'", .{head.wlr_output.name});
            return;
        }

        head.color.replaceTransform(new_transform);
        head.color.key = target_key;
        head.color.pending = true;
        head.color.status = .pending;
        head.color.consecutive_failures = 0;
        head.wlr_output.scheduleFrame();
    }
};
