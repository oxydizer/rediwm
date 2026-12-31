//! Shared by Settings and its unprivileged System Information helper.
pub const Tab = enum { overview, hardware, graphics, software, compatibility, performance };
pub const Action = enum { load, copy, export_report, override, cpu, gpu, storage };
pub fn timeoutMs(action: Action) i32 {
    return if (action == .export_report) 30000 else 15000;
}

pub const Row = struct { label: []const u8, value: []const u8 };
pub const Group = struct { title: []const u8, rows: []const Row };
pub const Reply = struct {
    groups: []const Group = &.{},
    name: []const u8 = "",
    model: []const u8 = "",
    uptime: []const u8 = "",
    icon: []const u8 = "generic",
    device: usize = 0,
    summary: []const u8 = "",
    saved: []const u8 = "",
    benchmark: []const u8 = "",
    log_viewer: []const u8 = "",
};

pub const Display = struct {
    width: i32,
    height: i32,
    refresh: i32,
    scale: f32,
    enabled: bool,
    vrr: ?bool,
    adaptive: bool,
    allowed: ?bool,
    scanout: bool,
    backend: []const u8,
};

pub const Sample = struct { avg_ms: f64, samples: usize };
pub const Timing = struct { frame_time_ms: f64, missed_frames: ?u64 };
pub const Request = struct {
    tab: Tab,
    action: Action,
    choice: usize,
    format: usize,
    benchmarks: [3][]const u8,
    version: []const u8,
    commit: []const u8,
    date: []const u8,
    zig: []const u8,
    renderer: []const u8,
    fallback: bool,
    backend: []const u8,
    displays: []const Display,
    gl_renderer: []const u8,
    gl_version: []const u8,
    gtk_colors: bool,
    qt_colors: bool,
    xwayland: ?bool,
    drm: ?u64,
    dmabuf: ?bool,
    battery: bool,
    charge: ?u8,
    health: ?u8,
    uptime: i64,
    ram: ?u64,
    cpu_frame: Sample,
    gpu_elapsed: Sample,
    timing: Timing,
};
