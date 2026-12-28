//! Classic scene color adapter. The horizontal chrome painter and its
//! controls, coverage and packing are shared with other presenters.
const shared = @import("ui").chrome_paint;
const col = @import("color.zig");
const geometry = @import("geometry.zig");

pub const borderFill = shared.borderFill;
pub const windowBorderFill = shared.windowBorderFill;
pub const Color = shared.Color;
pub const Controls = shared.Controls;
pub const minimizeIconCoverage = shared.minimizeIconCoverage;
pub const maximizeIconCoverage = shared.maximizeIconCoverage;
pub const outlineSquare = shared.outlineSquare;
pub const closeIconCoverage = shared.closeIconCoverage;
pub const sdQuad = shared.sdQuad;
pub const sdRoundedBox = shared.sdRoundedBox;
pub const coverage = shared.coverage;
pub const edgeCoverage = shared.edgeCoverage;
pub const clamp01 = shared.clamp01;
pub const devicePixels = geometry.devicePixels;

pub fn borderColor(hover: f32) col.Premul {
    return col.Straight.fromRgba(shared.borderFill(hover).rgba()).premultiply();
}

pub fn windowBorderColor(hover: f32, workspace_focus: bool) col.Premul {
    return col.Straight.fromRgba(shared.windowBorderFill(hover, workspace_focus).rgba()).premultiply();
}

pub fn fillColor() col.Premul {
    return col.Straight.fromRgba(Color.chrome().rgba()).premultiply();
}

test {
    _ = shared;
}
