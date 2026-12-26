//! Borrowed selected-login lease identity, supplied only by the supervisor's
//! acquired Publication. No environment value or compositor packet creates it.
const std = @import("std");

pub const Identity = struct {
    generation: u64,
    session: []const u8,
    uid: u32,

    pub fn matches(self: Identity, other: Identity) bool {
        return self.generation != 0 and self.generation == other.generation and
            self.uid == other.uid and self.session.len != 0 and std.mem.eql(u8, self.session, other.session);
    }
};
