//! Serialized local consent boundary for the future standalone prompt.
//! No D-Bus, compositor, clipboard, argv, environment, or PAM interface.
//! Only the trusted local UI may obtain a ticket and submit its input.
//! The fixture calls this with disposable synthetic data, never live secrets.
const std = @import("std");
const items = @import("vault_items.zig");
const envelope = @import("vault_envelope.zig");
const secure = @import("../network/secure_allocator.zig").allocator;

pub const Mode = @import("prompt_frame.zig").Mode;
pub const lifetime_ms: u64 = 60_000;
pub const min_setup_bytes = 12;

pub const Input = struct {
    bytes: *[envelope.max_password_bytes]u8,
    len: usize = 0,

    pub fn init() !Input {
        const bytes = try secure.create([envelope.max_password_bytes]u8);
        @memset(bytes, 0);
        return .{ .bytes = bytes };
    }

    pub fn deinit(self: *Input) void {
        secure.destroy(self.bytes);
        self.* = undefined;
    }

    pub fn append(self: *Input, bytes: []const u8) !void {
        if (bytes.len > self.bytes.len - self.len) return error.InvalidPassphraseLength;
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn clear(self: *Input) void {
        std.crypto.secureZero(u8, self.bytes);
        self.len = 0;
    }

    pub fn value(self: *const Input) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Ticket = @import("prompt_frame.zig").Ticket;

pub const Controller = struct {
    const Pending = struct { ticket: Ticket, started_ms: u64, deadline_ms: u64 };
    generation: u64 = 0,
    pending: ?Pending = null,
    password: Input,
    confirmation: Input,
    old_password: Input,

    pub fn init() !Controller {
        var password = try Input.init();
        errdefer password.deinit();
        var confirmation = try Input.init();
        errdefer confirmation.deinit();
        return .{ .password = password, .confirmation = confirmation, .old_password = try Input.init() };
    }

    pub fn deinit(self: *Controller) void {
        self.retire();
        self.password.deinit();
        self.confirmation.deinit();
        self.old_password.deinit();
        self.* = undefined;
    }

    fn validateMode(store: *const items.ItemStore, mode: Mode) !void {
        if (!store.vault.isLocked()) return error.AlreadyUnlocked;
        switch (try store.vault.store.presence()) {
            .recovery_required => return error.RecoveryRequired,
            .absent => if (mode != .setup) return error.VaultMissing,
            .existing => if (mode == .setup) return error.VaultAlreadyExists,
        }
    }

    // All times are monotonic milliseconds from the same owning worker.
    // The controller owns both locked input buffers and clears on retirement.
    pub fn begin(self: *Controller, store: *const items.ItemStore, mode: Mode, now_ms: u64) !Ticket {
        _ = self.expire(now_ms);
        if (self.pending != null) return error.PromptBusy;
        try validateMode(store, mode);
        const generation = std.math.add(u64, self.generation, 1) catch return error.PromptExhausted;
        const deadline = std.math.add(u64, now_ms, lifetime_ms) catch return error.PromptExhausted;
        const ticket: Ticket = .{ .generation = generation, .mode = mode };
        self.generation = generation;
        self.pending = .{ .ticket = ticket, .started_ms = now_ms, .deadline_ms = deadline };
        return ticket;
    }

    fn same(a: Ticket, b: Ticket) bool {
        return a.generation == b.generation and a.mode == b.mode;
    }

    pub fn expire(self: *Controller, now_ms: u64) bool {
        const pending = self.pending orelse return false;
        if (now_ms < pending.started_ms or now_ms >= pending.deadline_ms) {
            self.retire();
            return true;
        }
        return false;
    }

    pub fn cancel(self: *Controller, ticket: Ticket) bool {
        const pending = self.pending orelse return false;
        if (!same(ticket, pending.ticket)) return false;
        self.retire();
        return true;
    }

    pub fn retire(self: *Controller) void {
        self.pending = null;
        self.password.clear();
        self.confirmation.clear();
        self.old_password.clear();
    }

    pub const Field = enum { password, confirmation, old_password };

    pub fn append(self: *Controller, ticket: Ticket, field: Field, now_ms: u64, bytes: []const u8) !void {
        _ = self.expire(now_ms);
        const pending = self.pending orelse return error.PromptRetired;
        if (!same(ticket, pending.ticket)) return error.PromptRetired;
        if ((field == .confirmation and ticket.mode == .unlock) or (field == .old_password and ticket.mode != .rotate)) return error.InvalidInput;
        const buffer = switch (field) { .password => &self.password, .confirmation => &self.confirmation, .old_password => &self.old_password };
        buffer.append(bytes) catch |err| {
            self.retire();
            return err;
        };
    }

    pub fn clearField(self: *Controller, ticket: Ticket, field: Field, now_ms: u64) !void {
        _ = self.expire(now_ms);
        const pending = self.pending orelse return error.PromptRetired;
        if (!same(ticket, pending.ticket)) return error.PromptRetired;
        switch (field) { .password => self.password.clear(), .confirmation => self.confirmation.clear(), .old_password => self.old_password.clear() }
    }

    /// One submission per ticket. The ticket is consumed before expensive
    /// key derivation. A wrong password never becomes setup, and setup
    /// cannot overwrite an existing vault. Wipe input even on rejection.
    pub fn submit(self: *Controller, store: *items.ItemStore, ticket: Ticket, now_ms: u64) !void {
        _ = self.expire(now_ms);
        const pending = self.pending orelse return error.PromptRetired;
        if (!same(ticket, pending.ticket)) return error.PromptRetired;
        self.pending = null;
        defer self.password.clear();
        defer self.confirmation.clear();
        defer self.old_password.clear();
        const password = &self.password;
        const confirmation = &self.confirmation;
        try validateMode(store, ticket.mode);
        if (password.len == 0) return error.InvalidPassphraseLength;
        switch (ticket.mode) {
            .setup => {
                if (password.len < min_setup_bytes) return error.InvalidPassphraseLength;
                // Compare fixed, zero-padded buffers as well as lengths.
                if (password.len != confirmation.len or std.crypto.timing_safe.compare(u8, password.bytes, confirmation.bytes, .little) != .eq)
                    return error.ConfirmationMismatch;
                try store.initialize(password.value());
            },
            .unlock => {
                if (confirmation.len != 0 or self.old_password.len != 0) return error.InvalidInput;
                try store.unlock(password.value());
            },
            .rotate => {
                if (self.old_password.len == 0 or password.len < min_setup_bytes) return error.InvalidPassphraseLength;
                if (password.len != confirmation.len or std.crypto.timing_safe.compare(u8, password.bytes, confirmation.bytes, .little) != .eq)
                    return error.ConfirmationMismatch;
                try store.rotatePassword(self.old_password.value(), password.value());
            },
        }
    }
};

fn testDir(parent: std.Io.Dir) !std.Io.Dir {
    const io = std.testing.io;
    try parent.createDir(io, "vault", .fromMode(0o700));
    return parent.openDir(io, "vault", .{ .follow_symlinks = false });
}

const sample = "synthetic local prompt password";
fn expectWiped(input: *const Input) !void {
    try std.testing.expectEqual(@as(usize, 0), input.len);
    for (input.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "setup and unlock are distinct; every submission consumes and wipes input" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var store = try items.ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    var controller = try Controller.init();
    defer controller.deinit();
    try std.testing.expectError(error.VaultMissing, controller.begin(&store, .unlock, 0));
    const rejected = try controller.begin(&store, .setup, 0);
    try controller.append(rejected, .password, 1, sample);
    try controller.append(rejected, .confirmation, 1, "synthetic mismatch");
    try std.testing.expectError(error.ConfirmationMismatch, controller.submit(&store, rejected, 1));
    try expectWiped(&controller.password);
    try expectWiped(&controller.confirmation);
    try std.testing.expectEqual(@import("vault_store.zig").Presence.absent, try store.vault.store.presence());
    const setup = try controller.begin(&store, .setup, 2);
    try controller.append(setup, .password, 3, sample);
    try controller.append(setup, .confirmation, 3, sample);
    try controller.submit(&store, setup, 3);
    try expectWiped(&controller.password);
    try expectWiped(&controller.confirmation);
    try std.testing.expect(!store.vault.isLocked());
    store.lock();
    try std.testing.expectError(error.VaultAlreadyExists, controller.begin(&store, .setup, 4));
    const wrong = try controller.begin(&store, .unlock, 5);
    try controller.append(wrong, .password, 6, "synthetic wrong password");
    try std.testing.expectError(error.AuthenticationFailed, controller.submit(&store, wrong, 6));
    try expectWiped(&controller.password);
    try std.testing.expect(store.vault.isLocked());
    const unlock = try controller.begin(&store, .unlock, 7);
    try controller.append(unlock, .password, 8, sample);
    try controller.submit(&store, unlock, 8);
    try expectWiped(&controller.password);
    try std.testing.expect(!store.vault.isLocked());
}

test "cancel, timeout and old generations never authorize a new local prompt" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var store = try items.ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    var controller = try Controller.init();
    defer controller.deinit();
    const cancelled = try controller.begin(&store, .setup, 100);
    try std.testing.expectError(error.PromptBusy, controller.begin(&store, .setup, 101));
    try controller.append(cancelled, .password, 101, sample);
    try std.testing.expect(controller.cancel(cancelled));
    try expectWiped(&controller.password);
    const latest = try controller.begin(&store, .setup, 102);
    try std.testing.expect(!controller.cancel(cancelled));
    try std.testing.expectError(error.PromptRetired, controller.append(cancelled, .password, 103, sample));
    try std.testing.expectError(error.PromptRetired, controller.submit(&store, cancelled, 103));
    try expectWiped(&controller.password);
    try expectWiped(&controller.confirmation);
    try controller.append(latest, .password, 103, sample);
    try controller.append(latest, .confirmation, 103, sample);
    try std.testing.expectError(error.PromptRetired, controller.submit(&store, latest, 102 + lifetime_ms));
    try expectWiped(&controller.password);
    try expectWiped(&controller.confirmation);
    try std.testing.expect(store.vault.isLocked());
    try std.testing.expectEqual(@import("vault_store.zig").Presence.absent, try store.vault.store.presence());
}

test "an orphaned authenticated predecessor never offers setup or automatic recovery" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var store = try items.ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    try store.initialize(sample);
    _ = try store.create(.{ .label = "fixture", .content_type = "text/plain", .value = "synthetic", .attributes = &.{} });
    store.lock();
    try dir.deleteFile(io, "vault.bin");
    try std.testing.expectEqual(@import("vault_store.zig").Presence.recovery_required, try store.vault.store.presence());
    var controller = try Controller.init();
    defer controller.deinit();
    try std.testing.expectError(error.RecoveryRequired, controller.begin(&store, .setup, 0));
    try std.testing.expectError(error.RecoveryRequired, controller.begin(&store, .unlock, 0));
    try std.testing.expect(store.vault.isLocked());
}


test "rotation ticket requires old password and matching new fields, consumes and wipes all three" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testDir(tmp.dir);
    defer dir.close(io);
    var store = try items.ItemStore.init(dir, io, std.testing.allocator);
    defer store.deinit();
    var controller = try Controller.init();
    defer controller.deinit();
    try std.testing.expectError(error.VaultMissing, controller.begin(&store, .rotate, 0));
    try store.initialize(sample);
    store.lock();
    const next = "synthetic rotated password";
    const rejected = try controller.begin(&store, .rotate, 1);
    try controller.append(rejected, .old_password, 2, sample);
    try controller.append(rejected, .password, 2, next);
    try controller.append(rejected, .confirmation, 2, "synthetic mismatch");
    try std.testing.expectError(error.ConfirmationMismatch, controller.submit(&store, rejected, 2));
    try expectWiped(&controller.old_password);
    try expectWiped(&controller.password);
    try expectWiped(&controller.confirmation);
    try store.unlock(sample);
    store.lock();
    const wrong = try controller.begin(&store, .rotate, 3);
    try controller.append(wrong, .old_password, 4, "wrong password");
    try controller.append(wrong, .password, 4, next);
    try controller.append(wrong, .confirmation, 4, next);
    try std.testing.expectError(error.AuthenticationFailed, controller.submit(&store, wrong, 4));
    try expectWiped(&controller.old_password);
    try std.testing.expect(store.vault.isLocked());
    const accepted = try controller.begin(&store, .rotate, 5);
    try controller.append(accepted, .old_password, 6, sample);
    try controller.append(accepted, .password, 6, next);
    try controller.append(accepted, .confirmation, 6, next);
    try controller.submit(&store, accepted, 6);
    try expectWiped(&controller.old_password);
    try expectWiped(&controller.password);
    try expectWiped(&controller.confirmation);
    store.lock();
    try std.testing.expectError(error.AuthenticationFailed, store.unlock(sample));
    try store.unlock(next);
}
