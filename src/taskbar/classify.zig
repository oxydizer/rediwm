//! Classic Toplevel adapter for taskbar fallback classification and titles.
const Toplevel = @import("../Toplevel.zig");
const model = @import("geometry_model.zig");
const AppKind = model.AppKind;
pub const containsIgnoreCase = model.containsIgnoreCase;
pub const matchesAny = model.matchesAny;
pub const classifyText = model.classifyText;
pub const monogram = model.monogram;
pub fn classify(toplevel: *Toplevel) AppKind {
    return classifyText(toplevel.appId(), toplevel.title());
}
pub fn chipTitle(toplevel: *Toplevel) []const u8 {
    const title = toplevel.title();
    return model.chipTitle(if (title.len == 0) toplevel.appId() else "", title);
}
pub fn monogramOf(toplevel: *Toplevel, storage: *[4]u8) []const u8 {
    return monogram(toplevel.appId(), toplevel.title(), storage);
}
