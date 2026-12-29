//! The greeter never writes a config, and reads none from a home directory:
//! REDIWM_CONFIG, else the administrator's <sysconfdir>/rediwm/greeter.toml,
//! else built-in defaults.
const std = @import("std");
const loader = @import("config").loader;

pub fn load(a: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !loader.Config {
    if (environ.getPosix("REDIWM_CONFIG")) |path| if (path.len > 0) return parse(a, io, path);
    const system = @import("install_paths").sysconfdir ++ "/rediwm/greeter.toml";
    std.Io.Dir.cwd().access(io, system, .{}) catch return loader.default(a);
    return parse(a, io, system);
}

fn parse(a: std.mem.Allocator, io: std.Io, path: []const u8) !loader.Config {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    defer a.free(bytes);
    return loader.parse(a, bytes, path);
}
