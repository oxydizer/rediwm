//! Root of `zig build test-event-sounds`: lookup, policy and playback of
//! desktop event sounds, without a compositor.
test {
    _ = @import("audio/event_sounds.zig");
}
