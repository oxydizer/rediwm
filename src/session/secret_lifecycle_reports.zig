//! Private compositor-to-login-supervisor lifecycle reports. The inherited
//! socket, not a public IPC or environment field, supplies provenance.
//! The opt-in flag only requests reporting; it grants no startup authority.
const std = @import("std");

pub const opt_in = "REDIWM_SECRET_LIFECYCLE";
pub const Report = enum {
    authority_ready,
    suspended,
    authority_lost,
    session_ended,

    pub fn packet(self: Report) []const u8 {
        return switch (self) {
            .authority_ready => "secret-authority-ready",
            .suspended => "secret-suspended",
            .authority_lost => "secret-authority-lost",
            .session_ended => "secret-session-ended",
        };
    }
};

pub fn parse(bytes: []const u8) ?Report {
    for (std.enums.values(Report)) |report| {
        if (std.mem.eql(u8, bytes, report.packet())) return report;
    }
    return null;
}
