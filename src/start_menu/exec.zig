//! Desktop-entry command and URI parser, shared by launch and registration.
const std = @import("std");
const Allocator = std.mem.Allocator;
const AppEntry = @import("applications.zig").AppEntry;

/// Ignore literal percent signs and unrelated fields such as %i and %c.
pub fn fileArguments(exec: []const u8) enum { none, single, multiple } {
    var index: usize = 0;
    while (index + 1 < exec.len) : (index += 1) {
        if (exec[index] != '%') continue;
        index += 1;
        switch (exec[index]) {
            'f', 'u' => return .single,
            'F', 'U' => return .multiple,
            else => {},
        }
    }
    return .none;
}

/// Parses an Exec string into an argument vector according to the Desktop Entry Specification.
pub fn parseExec(
    allocator: Allocator,
    exec: []const u8,
    entry: ?*const AppEntry,
) ![]const []const u8 {
    return parseExecUris(allocator, exec, entry, &.{});
}

pub fn parseExecUris(allocator: Allocator, exec: []const u8, entry: ?*const AppEntry, uris: []const []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (argv.items) |arg| allocator.free(arg);
        argv.deinit(allocator);
    }

    var i: usize = 0;
    while (i < exec.len) {
        // Skip leading whitespace
        while (i < exec.len and (exec[i] == ' ' or exec[i] == '\t')) : (i += 1) {}
        if (i >= exec.len) break;

        var arg_buf: std.ArrayList(u8) = .empty;
        defer arg_buf.deinit(allocator);

        var in_double_quotes = false;
        var omit_arg = false;
        var icon_expansion = false;

        while (i < exec.len) {
            const char = exec[i];

            if (!in_double_quotes and (char == ' ' or char == '\t')) {
                break;
            }

            if (char == '"') {
                in_double_quotes = !in_double_quotes;
                i += 1;
                continue;
            }

            if (char == '\\' and i + 1 < exec.len) {
                const next = exec[i + 1];
                if (in_double_quotes) {
                    if (next == '"' or next == '`' or next == '$' or next == '\\') {
                        try arg_buf.append(allocator, next);
                        i += 2;
                        continue;
                    }
                } else {
                    try arg_buf.append(allocator, next);
                    i += 2;
                    continue;
                }
            }

            if (char == '%') {
                if (i + 1 < exec.len) {
                    const code = exec[i + 1];
                    i += 2;
                    switch (code) {
                        '%' => try arg_buf.append(allocator, '%'),
                        'c' => {
                            if (entry) |app| try arg_buf.appendSlice(allocator, app.name);
                        },
                        'k' => {
                            if (entry) |app| try arg_buf.appendSlice(allocator, app.desktop_file_path);
                        },
                        'i' => {
                            if (arg_buf.items.len == 0) {
                                icon_expansion = true;
                            } else if (entry) |app| {
                                if (app.icon) |icon| {
                                    try arg_buf.appendSlice(allocator, "--icon ");
                                    try arg_buf.appendSlice(allocator, icon);
                                }
                            }
                        },
                        'f', 'F', 'u', 'U' => {
                            if (arg_buf.items.len != 0 or in_double_quotes or (i < exec.len and exec[i] != ' ' and exec[i] != '\t')) return error.InvalidFieldCode;
                            const count = if (code == 'f' or code == 'u') @min(uris.len, 1) else uris.len;
                            for (uris[0..count]) |uri| {
                                const value = if (code == 'f' or code == 'F') try fileUriPath(allocator, uri) else try allocator.dupe(u8, uri);
                                errdefer allocator.free(value);
                                try argv.append(allocator, value);
                            }
                            omit_arg = true;
                        },
                        'd', 'D', 'n', 'N', 'v', 'm' => {
                            // When launching without a target file/URL, standalone field codes omit the arg
                            if (arg_buf.items.len == 0) {
                                omit_arg = true;
                            }
                        },
                        else => {},
                    }
                    continue;
                }
            }

            try arg_buf.append(allocator, char);
            i += 1;
        }

        if (icon_expansion) {
            if (entry) |app| {
                if (app.icon) |icon| {
                    try argv.append(allocator, try allocator.dupe(u8, "--icon"));
                    try argv.append(allocator, try allocator.dupe(u8, icon));
                }
            }
            continue;
        }

        if (omit_arg and arg_buf.items.len == 0) {
            continue;
        }

        if (arg_buf.items.len > 0) {
            try argv.append(allocator, try arg_buf.toOwnedSlice(allocator));
        }
    }

    return argv.toOwnedSlice(allocator);
}

pub fn fileUriPath(allocator: Allocator, uri: []const u8) ![]u8 {
    const parsed = std.Uri.parse(uri) catch return error.InvalidUri;
    if (!std.ascii.eqlIgnoreCase(parsed.scheme, "file") or parsed.user != null or parsed.password != null or parsed.port != null) return error.NonLocalFileUri;
    if (parsed.host) |host| {
        const name = switch (host) {
            .raw, .percent_encoded => |value| value,
        };
        if (name.len != 0 and !std.ascii.eqlIgnoreCase(name, "localhost")) return error.NonLocalFileUri;
    }
    if (parsed.query != null) return error.InvalidUri;
    const encoded = switch (parsed.path) {
        .raw, .percent_encoded => |value| value,
    };
    if (encoded.len == 0 or encoded[0] != '/') return error.NonLocalFileUri;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        const byte = if (encoded[i] == '%') blk: {
            if (i + 2 >= encoded.len) return error.InvalidUri;
            const value = std.fmt.parseInt(u8, encoded[i + 1 .. i + 3], 16) catch return error.InvalidUri;
            i += 2;
            break :blk value;
        } else encoded[i];
        if (byte == 0) return error.InvalidUri;
        try result.append(allocator, byte);
    }
    return result.toOwnedSlice(allocator);
}

test "parseExec standard quoting and field code omission" {
    const parsed = try parseExec(std.testing.allocator, "gedit --new-window %U", null);
    defer {
        for (parsed) |arg| std.testing.allocator.free(arg);
        std.testing.allocator.free(parsed);
    }
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("gedit", parsed[0]);
    try std.testing.expectEqualStrings("--new-window", parsed[1]);
}

test "parseExec double quotes and escaped spaces" {
    const parsed = try parseExec(std.testing.allocator, "\"my app\" \\\"quoted\\\" second", null);
    defer {
        for (parsed) |arg| std.testing.allocator.free(arg);
        std.testing.allocator.free(parsed);
    }
    try std.testing.expectEqual(@as(usize, 3), parsed.len);
    try std.testing.expectEqualStrings("my app", parsed[0]);
    try std.testing.expectEqualStrings("\"quoted\"", parsed[1]);
    try std.testing.expectEqualStrings("second", parsed[2]);
}

test "parseExec expands field code %c and literal %%" {
    const entry = AppEntry{
        .id = "app.desktop",
        .desktop_file_path = "/usr/share/applications/app.desktop",
        .name = "My Application",
        .exec = "foo --name=%c %%",
    };
    const parsed = try parseExec(std.testing.allocator, entry.exec, &entry);
    defer {
        for (parsed) |arg| std.testing.allocator.free(arg);
        std.testing.allocator.free(parsed);
    }
    try std.testing.expectEqual(@as(usize, 3), parsed.len);
    try std.testing.expectEqualStrings("foo", parsed[0]);
    try std.testing.expectEqualStrings("--name=My Application", parsed[1]);
    try std.testing.expectEqualStrings("%", parsed[2]);
}

test "parseExec expands %i to --icon argument" {
    const entry = AppEntry{
        .id = "app.desktop",
        .desktop_file_path = "/usr/share/applications/app.desktop",
        .name = "App",
        .icon = "firefox",
        .exec = "firefox %i",
    };
    const parsed = try parseExec(std.testing.allocator, entry.exec, &entry);
    defer {
        for (parsed) |arg| std.testing.allocator.free(arg);
        std.testing.allocator.free(parsed);
    }
    try std.testing.expectEqual(@as(usize, 3), parsed.len);
    try std.testing.expectEqualStrings("firefox", parsed[0]);
    try std.testing.expectEqualStrings("--icon", parsed[1]);
    try std.testing.expectEqualStrings("firefox", parsed[2]);
}

test "application URI expansion preserves arguments and decodes local files" {
    const a = std.testing.allocator;
    const argv = try parseExecUris(a, "viewer %F -- %U", null, &.{"file:///tmp/a%20b.txt"});
    defer {
        for (argv) |arg| a.free(arg);
        a.free(argv);
    }
    try std.testing.expectEqual(@as(usize, 4), argv.len);
    try std.testing.expectEqualStrings("/tmp/a b.txt", argv[1]);
    try std.testing.expectEqualStrings("file:///tmp/a%20b.txt", argv[3]);
    try std.testing.expectError(error.NonLocalFileUri, fileUriPath(a, "file://remote/tmp/file"));
    try std.testing.expectError(error.InvalidUri, fileUriPath(a, "file:///tmp/%00"));
}

test "Files desktop %F preserves two Unicode and escaped filename arguments" {
    const allocator = std.testing.allocator;
    const argv = try parseExecUris(allocator, "rediwm-files %F", null, &.{
        "file:///tmp/na%C3%AFve%25%20demo.txt",
        "file:///tmp/second%20file.txt",
    });
    defer {
        for (argv) |arg| allocator.free(arg);
        allocator.free(argv);
    }
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("rediwm-files", argv[0]);
    try std.testing.expectEqualStrings("/tmp/naïve% demo.txt", argv[1]);
    try std.testing.expectEqualStrings("/tmp/second file.txt", argv[2]);
}
