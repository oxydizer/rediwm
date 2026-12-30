// Compile the production native band as a dependency, as the Settings
// portal and PAM desktop fixtures do. The program root has no Host.
const desktop = @import("desktop");
const ui = @import("ui");

test "native band desktop dependency shares the UI module with the fixture" {
    comptime {
        if (desktop.band_ink != ui.control_band_ink or
            desktop.band_raster != ui.control_band_raster or
            desktop.border_glow != ui.border_glow)
            @compileError("native and Classic band painters must have one module owner");
    }
}
