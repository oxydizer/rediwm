//! Media filters and single-file selection for the player.
const std = @import("std");
const Client = @import("../files/chooser_client.zig").Chooser;
const contract = @import("../files/chooser.zig");
const a = std.heap.c_allocator;

const tr = @import("app_kit").i18n.tr;

const video_types = [_]contract.Rule{
    .{ .kind = 1, .value = "video/mp4" },
    .{ .kind = 1, .value = "video/x-m4v" },
    .{ .kind = 1, .value = "video/matroska" },
    .{ .kind = 1, .value = "video/x-matroska" },
    .{ .kind = 1, .value = "video/webm" },
    .{ .kind = 1, .value = "video/quicktime" },
    .{ .kind = 1, .value = "video/x-msvideo" },
    .{ .kind = 1, .value = "video/mpeg" },
    .{ .kind = 1, .value = "video/mp2t" },
    .{ .kind = 1, .value = "video/ogg" },
    .{ .kind = 1, .value = "video/x-ogm+ogg" },
    .{ .kind = 1, .value = "video/x-flv" },
    .{ .kind = 1, .value = "video/3gpp" },
    .{ .kind = 1, .value = "video/3gpp2" },
    .{ .kind = 1, .value = "video/x-ms-wmv" },
};

pub const Chooser = struct {
    pub const Kind = enum { video, video_or_subtitles, subtitles };
    client: Client,
    kind: Kind,

    pub fn open(io: std.Io, directory: []const u8, kind: Kind) !Chooser {
        const srt = [_]contract.Rule{.{ .kind = 0, .value = "*.[sS][rR][tT]" }};
        const all_media = video_types ++ srt;
        const options: contract.Options = .{
            .title = if (kind == .subtitles) tr("Open subtitles") else tr("Open File"),
            .current_folder = directory,
            .filters = &.{
                switch (kind) {
                    .video => .{ .name = tr("Videos"), .rules = &video_types },
                    .video_or_subtitles => .{ .name = tr("Videos and SRT subtitles"), .rules = &all_media },
                    .subtitles => .{ .name = tr("SRT subtitles"), .rules = &srt },
                },
                .{ .name = tr("All files"), .rules = &.{.{ .kind = 0, .value = "*" }} },
            },
        };
        return .{ .client = try Client.open(io, options), .kind = kind };
    }

    pub fn deinit(self: *Chooser, io: std.Io) void {
        self.client.deinit(io);
    }

    pub fn take(self: *Chooser, io: std.Io) !?[:0]u8 {
        const result = try self.client.take(io);
        defer result.deinit();
        if (result.value.paths.len == 0) return null;
        return try a.dupeSentinel(u8, result.value.paths[0], 0);
    }
};
