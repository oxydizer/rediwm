//! Shared file-opening preferences. Hosts own activation and process lifetime.
const std = @import("std");
const associations = @import("associations.zig");

pub fn prefersAudio(path: []const u8, enabled: bool) bool {
    return enabled and @import("../player/formats.zig").candidate(path) and
        !associations.hasExplicitDefault(path, "rediwm-player.desktop");
}

pub fn prefersEditor(path: []const u8) bool {
    return @import("../editor/formats.zig").opensByDefault(path) and
        !associations.hasExplicitDefault(path, "rediwm-editor.desktop");
}

pub fn isPdf(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".pdf");
}

pub fn prefersPdf(path: []const u8) bool {
    return isPdf(path) and !associations.hasAlternativeDefault(path, "rediwm-pdf.desktop");
}

test "PDF recognition is case insensitive and extension based" {
    try std.testing.expect(isPdf("/home/user/document.PDF"));
    try std.testing.expect(!isPdf("/home/user/document.pdf.txt"));
}

test "disabled audio preference does not consult associations" {
    try std.testing.expect(!prefersAudio("/home/user/song.mp3", false));
}
