//! Noninstalled fixture, solely for the isolated private-bus test.
const std = @import("std");

pub fn main(init: std.process.Init) u8 {
    return @import("desktop").SettingsPortal.fixtureMain(init);
}
