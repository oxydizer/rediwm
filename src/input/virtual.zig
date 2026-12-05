const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");

const Server = @import("../Server.zig");
const Keyboard = @import("../Keyboard.zig");
const Pointer = @import("../Pointer.zig");

const log = std.log.scoped(.virtual_input);

pub const KeyInfo = struct {
    evdev_keycode: u32,
    shift: bool,
};

pub const Step = union(enum) {
    move_cursor: struct { x: f64, y: f64 },
    pointer_button: struct { button: u32, state: wl.Pointer.ButtonState },
    key: struct { keycode: u32, state: wl.Keyboard.KeyState },
    shift_modifier: struct { active: bool },
    axis: struct { orientation: wl.Pointer.Axis, delta: f64 },
};

pub const Sequence = struct {
    client_id: ?u64 = null,
    request_id: ?@import("../ipc/protocol.zig").RequestId = null,
    steps: std.ArrayList(Step),
    current_index: usize = 0,
    timer_source: ?*wl.EventSource = null,
    on_complete: ?*const fn (vi: *VirtualInput, seq: *Sequence, err: ?[]const u8) void = null,
};

pub const SyntheticKeyboard = struct {
    // wlroots retains the implementation pointer for the device lifetime.
    const impl = wlr.Keyboard.Impl{ .name = "synthetic-keyboard" };
    server: *Server,
    wlr_kbd: wlr.Keyboard = undefined,
    sym_map: std.AutoHashMap(xkb.Keysym, KeyInfo),
    allocator: std.mem.Allocator,

    pub fn create(server: *Server, allocator: std.mem.Allocator) !*SyntheticKeyboard {
        const synthetic = try allocator.create(SyntheticKeyboard);
        errdefer allocator.destroy(synthetic);

        synthetic.* = .{
            .server = server,
            .sym_map = std.AutoHashMap(xkb.Keysym, KeyInfo).init(allocator),
            .allocator = allocator,
        };

        const context = xkb.Context.new(.no_flags) orelse return error.KeyboardInitFailed;
        defer context.unref();
        const keymap = xkb.Keymap.newFromNames(context, &.{ .rules = null, .model = null, .layout = "us", .variant = "", .options = "" }, .no_flags) orelse return error.KeyboardInitFailed;
        defer keymap.unref();

        wlr.Keyboard.init(&synthetic.wlr_kbd, &impl, "synthetic-keyboard");
        errdefer wlr.Keyboard.finish(&synthetic.wlr_kbd);
        errdefer synthetic.sym_map.deinit();

        if (!synthetic.wlr_kbd.setKeymap(keymap)) return error.KeyboardInitFailed;
        synthetic.wlr_kbd.setRepeatInfo(25, 600);

        try synthetic.populateLookupTable(keymap);
        try Keyboard.createSynthetic(server, &synthetic.wlr_kbd.base);

        return synthetic;
    }

    pub fn destroy(synthetic: *SyntheticKeyboard) void {
        synthetic.sym_map.deinit();
        wlr.Keyboard.finish(&synthetic.wlr_kbd);
        synthetic.allocator.destroy(synthetic);
    }

    fn populateLookupTable(synthetic: *SyntheticKeyboard, keymap: *xkb.Keymap) !void {
        const min_k = keymap.minKeycode();
        const max_k = keymap.maxKeycode();
        var k: xkb.Keycode = min_k;
        while (k <= max_k) : (k += 1) {
            const num_layouts = keymap.numLayoutsForKey(k);
            var group: u32 = 0;
            while (group < num_layouts) : (group += 1) {
                const num_levels = keymap.numLevelsForKey(k, group);
                var level: u32 = 0;
                while (level < num_levels) : (level += 1) {
                    const syms = keymap.keyGetSymsByLevel(k, group, level);
                    const shift = (level > 0);
                    for (syms) |sym| {
                        if (k >= 8) {
                            const evdev_code = k - 8;
                            if (synthetic.sym_map.get(sym) == null) {
                                try synthetic.sym_map.put(sym, .{
                                    .evdev_keycode = evdev_code,
                                    .shift = shift,
                                });
                            }
                        }
                    }
                }
            }
        }
    }

    pub fn lookupChar(synthetic: *SyntheticKeyboard, char: u8) ?KeyInfo {
        const sym = xkb.Keysym.fromUTF32(char);
        if (@intFromEnum(sym) == 0) return null;
        return synthetic.sym_map.get(sym);
    }

    pub fn lookupKeyName(synthetic: *SyntheticKeyboard, name: []const u8) ?KeyInfo {
        var buf: [128:0]u8 = undefined;
        if (name.len >= buf.len) return null;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;

        const sym = xkb.Keysym.fromName(&buf, .no_flags);
        if (@intFromEnum(sym) != 0) {
            if (synthetic.sym_map.get(sym)) |info| return info;
        }
        if (name.len == 1) {
            return synthetic.lookupChar(name[0]);
        }
        return null;
    }

    pub fn sendKey(synthetic: *SyntheticKeyboard, time_msec: u32, keycode: u32, state: wl.Keyboard.KeyState) void {
        var event = wlr.Keyboard.event.Key{
            .time_msec = time_msec,
            .keycode = keycode,
            .update_state = true,
            .state = state,
        };
        synthetic.wlr_kbd.notifyKey(&event);
    }

    pub fn sendShiftModifier(synthetic: *SyntheticKeyboard, active: bool) void {
        if (synthetic.wlr_kbd.keymap) |keymap| {
            const shift_idx = keymap.modGetIndex("Shift");
            const shift_mask: u32 = if (shift_idx != xkb.mod_invalid) (@as(u32, 1) << @intCast(shift_idx)) else 1;
            const depressed = if (active) shift_mask else 0;
            synthetic.wlr_kbd.notifyModifiers(.{
                .depressed = depressed,
                .latched = 0,
                .locked = 0,
                .group = 0,
            });
        }
    }
};

pub const SyntheticPointer = struct {
    const impl = wlr.Pointer.Impl{ .name = "synthetic-pointer" };
    server: *Server,
    wlr_ptr: wlr.Pointer = undefined,
    allocator: std.mem.Allocator,

    pub fn create(server: *Server, allocator: std.mem.Allocator) !*SyntheticPointer {
        const synthetic = try allocator.create(SyntheticPointer);
        errdefer allocator.destroy(synthetic);

        synthetic.* = .{
            .server = server,
            .allocator = allocator,
        };

        wlr.Pointer.init(&synthetic.wlr_ptr, &impl, "synthetic-pointer");
        errdefer wlr.Pointer.finish(&synthetic.wlr_ptr);

        server.input.cursor.attachInputDevice(&synthetic.wlr_ptr.base);
        try Pointer.create(&server.input, &synthetic.wlr_ptr.base);

        return synthetic;
    }

    pub fn destroy(synthetic: *SyntheticPointer) void {
        wlr.Pointer.finish(&synthetic.wlr_ptr);
        synthetic.allocator.destroy(synthetic);
    }

    pub fn sendButton(synthetic: *SyntheticPointer, time_msec: u32, button: u32, state: wl.Pointer.ButtonState) void {
        synthetic.server.input.processButton(&synthetic.wlr_ptr.base, button, state, time_msec);
        synthetic.server.input.seat.pointerNotifyFrame();
    }
};

pub const VirtualInput = struct {
    server: *Server,
    allocator: std.mem.Allocator,
    keyboard: *SyntheticKeyboard,
    pointer: *SyntheticPointer,
    active_sequence: ?*Sequence = null,

    pub fn create(server: *Server, allocator: std.mem.Allocator) !*VirtualInput {
        const virtual_input = try allocator.create(VirtualInput);
        errdefer allocator.destroy(virtual_input);

        const kbd = try SyntheticKeyboard.create(server, allocator);
        errdefer kbd.destroy();

        const ptr = try SyntheticPointer.create(server, allocator);
        errdefer ptr.destroy();

        // Headless backends have no physical new_input event to advertise these
        // capabilities. Clients must still bind the synthetic keyboard/pointer.
        server.input.seat.setCapabilities(.{ .keyboard = true, .pointer = true });

        virtual_input.* = .{
            .server = server,
            .allocator = allocator,
            .keyboard = kbd,
            .pointer = ptr,
        };

        return virtual_input;
    }

    pub fn destroy(virtual_input: *VirtualInput) void {
        if (virtual_input.active_sequence) |seq| {
            virtual_input.cancelSequence(seq);
        }
        virtual_input.keyboard.destroy();
        virtual_input.pointer.destroy();
        virtual_input.allocator.destroy(virtual_input);
    }

    pub fn startSequence(virtual_input: *VirtualInput, seq: *Sequence) !void {
        if (virtual_input.active_sequence != null) return error.Busy;
        virtual_input.active_sequence = seq;
        errdefer virtual_input.active_sequence = null;

        const event_loop = virtual_input.server.wl_server.getEventLoop();
        const source = try event_loop.addTimer(
            *VirtualInput,
            handleSequenceTimer,
            virtual_input,
        );
        seq.timer_source = source;
        source.timerUpdate(1) catch {};
    }

    pub fn cancelSequence(virtual_input: *VirtualInput, seq: *Sequence) void {
        if (seq.timer_source) |source| {
            source.remove();
            seq.timer_source = null;
        }
        seq.steps.deinit(virtual_input.allocator);
        if (seq.request_id) |rid| {
            switch (rid) {
                .string => |string| virtual_input.allocator.free(string),
                .integer => {},
            }
        }
        if (virtual_input.active_sequence == seq) {
            virtual_input.active_sequence = null;
        }
        virtual_input.allocator.destroy(seq);
    }

    fn handleSequenceTimer(virtual_input: *VirtualInput) c_int {
        const seq = virtual_input.active_sequence orelse return 0;
        if (virtual_input.server.locker != null or virtual_input.server.polkit_dialog != null) {
            if (seq.on_complete) |done| done(virtual_input, seq, "SessionLocked");
            virtual_input.cancelSequence(seq);
            return 0;
        }
        const now = nowMs();

        if (seq.current_index < seq.steps.items.len) {
            const step = seq.steps.items[seq.current_index];
            seq.current_index += 1;

            switch (step) {
                .move_cursor => |move_cursor| {
                    virtual_input.server.input.warpCursor(move_cursor.x, move_cursor.y, now);
                },
                .pointer_button => |pointer_button| {
                    virtual_input.pointer.sendButton(now, pointer_button.button, pointer_button.state);
                },
                .key => |k| {
                    virtual_input.keyboard.sendKey(now, k.keycode, k.state);
                },
                .shift_modifier => |shift_modifier| {
                    virtual_input.keyboard.sendShiftModifier(shift_modifier.active);
                },
                .axis => |axis| {
                    virtual_input.server.input.processAxis(now, axis.orientation, axis.delta, 0, .continuous, .identical);
                    virtual_input.server.input.seat.pointerNotifyFrame();
                },
            }

            if (seq.current_index < seq.steps.items.len) {
                if (seq.timer_source) |source| {
                    source.timerUpdate(8) catch {};
                }
                return 0;
            }
        }

        // Sequence finished
        const on_complete = seq.on_complete;
        const target_seq = seq;
        virtual_input.active_sequence = null;
        if (seq.timer_source) |source| {
            source.remove();
            target_seq.timer_source = null;
        }

        if (on_complete) |func| {
            func(virtual_input, target_seq, null);
        }

        target_seq.steps.deinit(virtual_input.allocator);
        if (target_seq.request_id) |rid| {
            switch (rid) {
                .string => |string| virtual_input.allocator.free(string),
                .integer => {},
            }
        }
        virtual_input.allocator.destroy(target_seq);

        return 0;
    }

    pub fn nowMs() u32 {
        const ms: u64 = @intCast(@import("platform").clock.monotonicMs());
        return @truncate(ms);
    }
};
