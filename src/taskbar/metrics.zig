//! Classic taskbar metric adapters: renderer polygon capability and scene lookup.
const Taskbar = @import("../Taskbar.zig");
const wlr = @import("wlroots");
const chrome = @import("../chrome.zig");
const model = @import("geometry_model.zig");
var polygon_cache: model.PolygonCache = .{};
fn polygonInfo() model.PolygonInfo {
    return polygon_cache.resolve(chrome.shapes, chrome.polygonsReady);
}
pub fn hasPolygon() bool {
    return polygonInfo().active;
}
pub fn barRadius() f32 {
    return model.barRadius(polygonInfo());
}
pub fn startButtonLeft() i32 {
    return model.startButtonLeft(polygonInfo());
}
pub fn endInset(end: model.End) i32 {
    return model.endInset(polygonInfo(), end);
}
pub fn rightPad() i32 {
    return model.rightPad(polygonInfo());
}
pub fn firstChipX() i32 {
    return model.firstChipX(polygonInfo());
}
pub fn startButtonBox(bar: *Taskbar) wlr.Box {
    const area = if (bar.position.vertical()) bar.itemBox(.start) else null;
    return model.startButtonBox(wlr.Box, bar.box, if (area == null) bar.startX() else 0, area);
}
pub const barHeight = model.barHeight;
pub const edgeGap = model.edgeGap;
pub const reservedHeight = model.reservedHeight;
pub const chipGap = model.chipGap;
pub const chipVerticalMargin = model.chipVerticalMargin;
pub const chipSize = model.chipSize;
pub const tileSize = model.tileSize;
pub const chipPad = model.chipPad;
pub const trayHit = model.trayHit;
pub const buttonSize = model.buttonSize;
pub const startButtonGap = model.startButtonGap;
pub const startIconSize = model.startIconSize;
pub const chipRasterPad = model.chipRasterPad;
