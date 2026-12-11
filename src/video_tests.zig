//! Unit tests of rediwm-video (src/video/).
test {
    _ = @import("video/feedback.zig");
    _ = @import("video/queue.zig");
    _ = @import("video/clock.zig");
    _ = @import("video/mpris.zig");
    _ = @import("video/subtitles.zig");
}
