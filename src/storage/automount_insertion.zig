//! Correlation policy for verified Linux physical attachment events.
//! A UDisks object addition alone is not attachment evidence.
const std = @import("std");

pub const Attachment = struct {
    // Kernel disk sequence, not a reusable device number or filesystem UUID.
    disk_sequence: u64,
    event_sequence: u64,
};

pub const Tracker = struct {
    const capacity = 64;
    entries: [capacity]Attachment = @splat(.{ .disk_sequence = 0, .event_sequence = 0 }),
    baseline_sequence: u64 = 0,
    last_sequence: u64 = 0,
    valid: bool = false,

    pub fn baseline(self: *Tracker, sequence: u64) void {
        self.* = .{ .baseline_sequence = sequence, .last_sequence = sequence, .valid = sequence != 0 };
    }

    pub fn invalidate(self: *Tracker) void {
        self.* = .{};
    }

    // Only a trusted whole-disk add event may call this. The source must
    // invalidate on loss, overflow or uncertain continuity.
    pub fn attached(self: *Tracker, event: Attachment) bool {
        if (!self.valid or event.event_sequence <= self.last_sequence or event.disk_sequence == 0) return false;
        self.last_sequence = event.event_sequence;
        for (self.entries) |entry| {
            if (entry.disk_sequence == event.disk_sequence) return false;
        }
        for (&self.entries) |*entry| {
            if (entry.disk_sequence == 0) {
                entry.* = event;
                return true;
            }
        }
        self.invalidate();
        return false;
    }

    pub fn removed(self: *Tracker, disk_sequence: u64) void {
        for (&self.entries) |*entry| {
            if (entry.disk_sequence == disk_sequence) entry.* = .{ .disk_sequence = 0, .event_sequence = 0 };
        }
    }

    pub fn evidence(self: *const Tracker, disk_sequence: u64) ?Attachment {
        if (!self.valid or disk_sequence == 0) return null;
        for (self.entries) |entry| {
            if (entry.disk_sequence == disk_sequence) return entry;
        }
        return null;
    }
};

test "physical evidence requires fresh disk sequence and survives no baseline" {
    var tracker: Tracker = .{};
    try std.testing.expect(!tracker.attached(.{ .disk_sequence = 7, .event_sequence = 11 }));
    tracker.baseline(10);
    try std.testing.expect(!tracker.attached(.{ .disk_sequence = 7, .event_sequence = 10 }));
    try std.testing.expect(tracker.attached(.{ .disk_sequence = 7, .event_sequence = 11 }));
    try std.testing.expect(!tracker.attached(.{ .disk_sequence = 7, .event_sequence = 12 }));
    try std.testing.expect(tracker.evidence(7) != null);
    tracker.removed(7);
    try std.testing.expect(tracker.evidence(7) == null);
    try std.testing.expect(tracker.attached(.{ .disk_sequence = 8, .event_sequence = 13 }));
    tracker.baseline(13);
    try std.testing.expect(tracker.evidence(8) == null);
    tracker.invalidate();
    try std.testing.expect(!tracker.attached(.{ .disk_sequence = 9, .event_sequence = 14 }));
}

test "capacity exhaustion invalidates all attachment evidence" {
    var tracker: Tracker = .{};
    tracker.baseline(1);
    for (0..Tracker.capacity) |i| {
        const n: u64 = @intCast(i + 2);
        try std.testing.expect(tracker.attached(.{ .disk_sequence = n, .event_sequence = n }));
    }
    try std.testing.expect(!tracker.attached(.{ .disk_sequence = 100, .event_sequence = 100 }));
    try std.testing.expect(tracker.evidence(2) == null);
}
