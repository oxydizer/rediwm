const std = @import("std");
/// What the viewer opens. Keep `data/rediwm-images.desktop` in step.
pub fn candidate(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    inline for (.{ ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".tif", ".tiff", ".svg", ".svgz", ".ico", ".cur", ".avif", ".heic", ".heif", ".pnm", ".ppm", ".pgm", ".pbm" }) |suffix| {
        if (std.ascii.eqlIgnoreCase(ext, suffix)) return true;
    }
    return false;
}
