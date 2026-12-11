//! Temporary compatibility API during text selection migration.
const selection = @import("text_selection.zig");
pub const compound_suffixes = selection.compound_suffixes;
pub const stemLength = selection.stemLength;
pub const rangeAt = selection.rangeAt;
pub const ClickRun = selection.ClickRun;
