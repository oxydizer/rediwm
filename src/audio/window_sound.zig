//! One byte per toplevel, shared with the native scene without importing
//! the player or Settings. A map seeds placement, including opening rules.
//! Only the guarded false-to-true minimize path supplies .minimize.
pub const Action = enum { map, commit, minimize, unmap };
pub const Cue = enum(u8) { open, close, maximize, minimize };
const State = enum(u8) { absent, normal, maximized };

pub fn current(raw: u8, maximized: bool) bool {
    return raw == @backingInt(if (maximized) State.maximized else State.normal);
}

pub fn observe(raw: *u8, action: Action, maximized: bool, visible: bool) ?Cue {
    const before: State = @fromBackingInt(raw.*);
    const after: State = if (maximized) .maximized else .normal;
    if (action == .map) {
        if (before != .absent) return null;
        raw.* = @backingInt(after);
        return if (visible) .open else null;
    }
    if (before == .absent) return null;
    switch (action) {
        .map => unreachable,
        .unmap => {
            raw.* = @backingInt(State.absent);
            return if (visible) .close else null;
        },
        .minimize => return if (visible) .minimize else null,
        .commit => {
            raw.* = @backingInt(after);
            return if (visible and before == .normal and maximized) .maximize else null;
        },
    }
}
