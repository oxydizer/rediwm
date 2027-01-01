//! The report is built separately from local UI replies. No hostname,
//! per-user settings, raw tool output, service names or package names.
const std = @import("std");
const platform = @import("platform");
const Context = @import("context.zig");
const protocol = @import("protocol.zig");
const Inventory = @import("hardware.zig");
const desktop = @import("desktop.zig");
const software = @import("software.zig");
const performance = @import("performance.zig");
const Text = Context.Text;
const Section = struct { name: Text, groups: []const protocol.Group };

fn snapshot(ctx: Context, full: bool) ![]const Section {
    const inv = try Inventory.collect(ctx);
    const portal = try software.portal(ctx);
    const overview = Section{ .name = "Overview", .groups = try desktop.overview(ctx, inv) };
    if (full) return ctx.a.dupe(Section, &.{
        overview,
        .{ .name = "Hardware", .groups = try inv.details(ctx, false) },
        .{ .name = "Graphics", .groups = try desktop.graphics(ctx, inv) },
        .{ .name = "Software", .groups = try software.collect(ctx, portal, false) },
        .{ .name = "Compatibility", .groups = try software.checks(ctx, inv, portal) },
        .{ .name = "Performance", .groups = try performance.collect(ctx) },
    });
    const diagnostics = try ctx.a.dupe(protocol.Group, &.{
        try software.versions(ctx),
        try software.integration(ctx, portal),
        try ctx.group("Graphics", &.{Context.row("DMA-BUF", desktop.dmaBuf(ctx.request.dmabuf))}),
        try desktop.outputs(ctx),
        try performance.frames(ctx),
    });
    return ctx.a.dupe(Section, &.{ overview, .{ .name = "Diagnostics", .groups = diagnostics } });
}

fn serialize(a: std.mem.Allocator, sections: []const Section, format: usize) !Text {
    var result = std.Io.Writer.Allocating.init(a);
    errdefer result.deinit();
    const writer = &result.writer;
    if (format == 2) {
        var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
        try json.beginObject();
        try json.objectField("schema");
        try json.write(1);
        try json.objectField("sections");
        try json.beginObject();
        for (sections) |section| {
            try json.objectField(section.name);
            try json.write(section.groups);
        }
        try json.endObject();
        try json.endObject();
        try writer.writeByte('\n');
    } else {
        const markdown = format == 1;
        for (sections) |section| {
            if (markdown) try writer.writeAll("# ");
            try writer.print("{s}\n", .{section.name});
            for (section.groups) |group| {
                try writer.writeAll(if (markdown) "\n## " else "\n");
                try writer.print("{s}\n", .{group.title});
                for (group.rows) |row| {
                    try writer.print("- {s}: ", .{row.label});
                    for (row.value) |char| {
                        if (markdown and std.mem.indexOfScalar(u8, "\\`*_{}[]()<>!|", char) != null) try writer.writeByte('\\');
                        try writer.writeByte(char);
                    }
                    try writer.writeByte('\n');
                }
            }
            try writer.writeByte('\n');
        }
    }
    return result.toOwnedSlice();
}

pub fn share(ctx: Context) !protocol.Reply {
    const full = ctx.request.action == .export_report;
    const format = ctx.request.format;
    const extensions = [_]Text{ "txt", "md", "json" };
    if (format >= extensions.len) return error.InvalidFormat;
    const body = try serialize(ctx.a, try snapshot(ctx, full), format);
    if (!full) return .{ .summary = body };
    const home = ctx.env.getPosix("HOME") orelse return error.NoHome;
    if (!std.fs.path.isAbsolute(home)) return error.NoHome;
    const downloads = try platform.user_dirs.resolve(ctx.a, ctx.io, ctx.env, "XDG_DOWNLOAD_DIR") orelse home;
    const folder = if (std.mem.eql(u8, downloads, home)) try std.fs.path.join(ctx.a, &.{ home, "Downloads" }) else downloads;
    var unique: [8]u8 = undefined;
    ctx.io.random(&unique);
    const path = try ctx.fmt("{s}/RediWM-report-{s}.{s}", .{ folder, std.fmt.bytesToHex(unique, .lower), extensions[format] });
    var output = try std.Io.Dir.cwd().createFileAtomic(ctx.io, path, .{ .make_path = true, .replace = false, .permissions = .fromMode(0o600) });
    defer output.deinit(ctx.io);
    try output.file.writeStreamingAll(ctx.io, body);
    try output.file.sync(ctx.io);
    try output.link(ctx.io);
    return .{ .saved = path };
}

test "shared formats preserve data and escape Markdown and JSON" {
    const a = std.testing.allocator;
    const sections = [_]Section{.{ .name = "Overview", .groups = &.{.{ .title = "Hardware", .rows = &.{Context.row("GPU", "<test> [model]")} }} }};
    const plain = try serialize(a, &sections, 0);
    defer a.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "- GPU: <test> [model]") != null);
    const markdown = try serialize(a, &sections, 1);
    defer a.free(markdown);
    try std.testing.expect(std.mem.indexOf(u8, markdown, "\\<test\\> \\[model\\]") != null);
    const json = try serialize(a, &sections, 2);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("schema").?.integer);
    try std.testing.expect(parsed.value.object.get("sections").?.object.contains("Overview"));
}

test "stalled probes share a deadline and partial results still serialize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = try std.testing.environ.createMap(a);
    var ctx = Context{
        .a = a,
        .io = std.testing.io,
        .env = std.testing.environ,
        .tools = &tools,
        .request = undefined,
        .deadline_ms = platform.clock.monotonicMs() + 5000,
    };
    const known = try ctx.run("sh", &.{ "-c", "echo fixture" });
    try std.testing.expectEqualStrings("fixture", known);
    ctx.command_limit_ms = 200;
    ctx.deadline_ms = platform.clock.monotonicMs() + 750;
    const sleep = "/bin/sleep";
    const silent = try ctx.run("sh", &.{ "-c", "exec " ++ sleep ++ " 5" });
    try std.testing.expect(platform.clock.monotonicMs() < ctx.deadline_ms);
    ctx.command_limit_ms = 3000;
    const closed = try ctx.run("sh", &.{ "-c", "exec " ++ sleep ++ " 5 >&- 2>&-" });
    const elapsed_after_deadline = platform.clock.monotonicMs() - ctx.deadline_ms;
    try std.testing.expect(elapsed_after_deadline >= 0 and elapsed_after_deadline < 1000);
    const skipped = try ctx.run("sh", &.{ "-c", "echo late" });
    try std.testing.expectEqualStrings("", skipped);
    const rows = [_]protocol.Row{ Context.row("Known", known), Context.row("Silent", silent), Context.row("Closed", closed) };
    const sections = [_]Section{.{ .name = "Overview", .groups = &.{.{ .title = "Hardware", .rows = &rows }} }};
    const body = try serialize(a, &sections, 0);
    try std.testing.expect(std.mem.containsAtLeast(u8, body, 1, "Known: fixture"));
    try std.testing.expect(std.mem.containsAtLeast(u8, body, 2, Context.unknown));
}
