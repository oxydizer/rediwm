//! Text differences for Files (Git View's "View changes") and the editor.
//!
//! `lines.diff` compares two texts line by line (Myers' algorithm in linear
//! space, with a cost limit for very different inputs and a cancel flag for
//! worker threads) and returns hunks; `words.diff` finds the changed bytes
//! inside a pair of changed lines; `unified` groups hunks with context and
//! writes the unified format. Nothing here allocates per line beyond the
//! line table, reads files or knows about Git: callers pass bytes in.
//! Tests: `zig build test-diff`.

pub const myers = @import("myers.zig");
pub const lines = @import("lines.zig");
pub const words = @import("words.zig");
pub const unified = @import("unified.zig");

pub const Diff = lines.Diff;
pub const Hunk = lines.Hunk;
pub const Line = lines.Line;
pub const Options = lines.Options;

test {
    _ = @import("diff_tests.zig");
}
