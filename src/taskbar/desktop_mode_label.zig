//! What the taskbar menus of both compositors call a desktop mode.
const i18n = @import("i18n");
const DesktopMode = @import("config").loader.DesktopMode;

pub fn of(mode: DesktopMode) []const u8 {
    return switch (mode) {
        .classic => i18n.tr("Classic"),
        .canvas => i18n.tr("Canvas"),
        .tiling => i18n.tr("Tiling"),
        .scrolling => i18n.tr("Scrolling"),
    };
}
