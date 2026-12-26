//! The config file's name for a wl_output transform.
const Transform = @import("config").output_transform.Transform;

pub fn fromWl(transform: @import("wayland").server.wl.Output.Transform) Transform {
    return switch (transform) {
        .@"90" => .@"90",
        .@"180" => .@"180",
        .@"270" => .@"270",
        .flipped => .flipped,
        .flipped_90 => .flipped_90,
        .flipped_180 => .flipped_180,
        .flipped_270 => .flipped_270,
        else => .normal,
    };
}
