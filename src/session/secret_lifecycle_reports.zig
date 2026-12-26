//! Private compositor-to-login-supervisor lifecycle reports. The inherited
//! socket, not a public IPC or environment field, supplies provenance.
//! The opt-in flag only requests reporting; it grants no startup authority.
const std = @import("std");

pub const opt_in = "REDIWM_SECRET_LIFECYCLE";
// One-shot terminal barrier, not ordinary lock/resume. A positive reply
// means the owned provider exited cleanly and its private group is empty.
// It is not a capture/presentation acknowledgement.
pub const retirement_ack = "secret-retired";
pub const retirement_refused = "secret-retire-refused";
pub const Report = enum {
    // Old generationless packet is recognized only to refuse it.
    authority_ready,
    authority_request,
    suspended,
    authority_lost,
    session_ended,
    retire_barrier,

    pub fn packet(self: Report) []const u8 {
        return switch (self) {
            .authority_ready => "secret-authority-ready",
            .authority_request => "secret-authority-request",
            .suspended => "secret-suspended",
            .authority_lost => "secret-authority-lost",
            .session_ended => "secret-session-ended",
            .retire_barrier => "secret-retire-barrier",
        };
    }
};

pub fn parse(bytes: []const u8) ?Report {
    for (std.enums.values(Report)) |report| {
        if (std.mem.eql(u8, bytes, report.packet())) return report;
    }
    return null;
}
