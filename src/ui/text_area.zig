//! Keep the host and its Cairo painter on the same portable layout types.
const core = @import("widget_toolkit").text_area;

pub const Measure = core.Measure;
pub const Line = core.Line;
pub const Layout = core.Layout;
pub const scrollToLine = core.scrollToLine;
pub const nextBoundary = core.nextBoundary;
pub const prevBoundary = core.prevBoundary;
