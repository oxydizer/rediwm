const c = @import("native_scene");

/// Whether the surface is a toplevel window. X11 menus and other
/// override-redirect windows are not.
pub fn isWindow(surface: *const c.struct_surface) bool {
    return surface.top != null or (surface.xwindow != null and !surface.x_unmanaged);
}

/// A mapped window may be minimized, covered or on another workspace.
pub fn presentAny(surface: *const c.struct_surface) bool {
    return surface.map_id != 0 and isWindow(surface) and surface.base != null and surface.visual.buffer != null and surface.visual.buffer.*.image != null;
}
