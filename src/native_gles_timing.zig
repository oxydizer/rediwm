//! Opt-in measurements in Clint's owned EGL context. Render passes never
//! nest. Read elapsed queries only after availability; never wait for one.
const std = @import("std");
const c = @import("native_scene");

pub const Kind = enum { primary, window, background, proof };
const slot_count = 32;
const Metric = struct {
    attempts: u64 = 0,
    samples: u64 = 0,
    total: u64 = 0,
    max: u64 = 0,
    bins: [201]u64 = @splat(0), // 100 us buckets, overflow at 20 ms.

    fn add(self: *Metric, ns: u64) void {
        self.samples += 1;
        self.total +|= ns;
        self.max = @max(self.max, ns);
        self.bins[@intCast(@min(ns / 100_000, self.bins.len - 1))] += 1;
    }

    fn p95(self: *const Metric) u64 {
        if (self.samples == 0) return 0;
        const rank = self.samples - self.samples / 20;
        var count: u64 = 0;
        for (self.bins, 0..) |n, i| {
            count += n;
            if (count >= rank) return if (i == self.bins.len - 1) self.max / 1000 + @intFromBool(self.max % 1000 != 0) else (@as(u64, i) + 1) * 100;
        }
        unreachable;
    }
};

const Slot = struct { id: c.GLuint = 0, pending: bool = false, kind: Kind = .primary };

fn load(comptime T: type, name: [*:0]const u8) T {
    return @ptrCast(c.eglGetProcAddress(name));
}

fn supports() bool {
    const raw: [*:0]const u8 = c.glGetString(c.GL_EXTENSIONS) orelse return false;
    var names = std.mem.tokenizeScalar(u8, std.mem.span(raw), ' ');
    while (names.next()) |name| if (std.mem.eql(u8, name, "GL_EXT_disjoint_timer_query")) return true;
    return false;
}

pub const Timer = struct {
    slots: [slot_count]Slot = @splat(.{}),
    kinds: [4]Metric = @splat(.{}),
    active: ?usize = null,
    stopped: bool = false,
    invalid: bool = false,
    disjoint: u64 = 0,
    gen: c.PFNGLGENQUERIESEXTPROC,
    del: c.PFNGLDELETEQUERIESEXTPROC,
    begin_query: c.PFNGLBEGINQUERYEXTPROC,
    end_query: c.PFNGLENDQUERYEXTPROC,
    available: c.PFNGLGETQUERYOBJECTUIVEXTPROC,
    result: c.PFNGLGETQUERYOBJECTUI64VEXTPROC,

    pub fn init() ?Timer {
        if (!supports()) return null;
        var self: Timer = .{
            .gen = load(c.PFNGLGENQUERIESEXTPROC, "glGenQueriesEXT") orelse return null,
            .del = load(c.PFNGLDELETEQUERIESEXTPROC, "glDeleteQueriesEXT") orelse return null,
            .begin_query = load(c.PFNGLBEGINQUERYEXTPROC, "glBeginQueryEXT") orelse return null,
            .end_query = load(c.PFNGLENDQUERYEXTPROC, "glEndQueryEXT") orelse return null,
            .available = load(c.PFNGLGETQUERYOBJECTUIVEXTPROC, "glGetQueryObjectuivEXT") orelse return null,
            .result = load(c.PFNGLGETQUERYOBJECTUI64VEXTPROC, "glGetQueryObjectui64vEXT") orelse return null,
        };
        const query = load(c.PFNGLGETQUERYIVEXTPROC, "glGetQueryivEXT") orelse return null;
        var bits: c.GLint = 0;
        query(c.GL_TIME_ELAPSED_EXT, c.GL_QUERY_COUNTER_BITS_EXT, &bits);
        if (c.glGetError() != c.GL_NO_ERROR or bits != 64) return null;
        var baseline: c.GLint = 0;
        c.glGetIntegerv(c.GL_GPU_DISJOINT_EXT, &baseline);
        var ids: [slot_count]c.GLuint = @splat(0);
        self.gen.?(slot_count, &ids);
        for (&self.slots, ids) |*slot, id| slot.id = id;
        if (c.glGetError() != c.GL_NO_ERROR or std.mem.indexOfScalar(c.GLuint, &ids, 0) != null) {
            self.del.?(slot_count, &ids);
            return null;
        }
        return self;
    }

    fn metric(self: *Timer, kind: Kind) *Metric {
        return &self.kinds[@backingInt(kind)];
    }

    fn checkDisjoint(self: *Timer) bool {
        var disjoint: c.GLint = 0;
        c.glGetIntegerv(c.GL_GPU_DISJOINT_EXT, &disjoint);
        if (disjoint != 0) {
            // Conservatively refuse the entire A/B measurement. A clock
            // reset can affect multiple outstanding queries.
            self.disjoint += 1;
            self.invalid = true;
        }
        return self.invalid;
    }

    fn collect(self: *Timer) void {
        if (self.checkDisjoint()) return;
        for (&self.slots) |*slot| {
            if (!slot.pending) continue;
            var ready: c.GLuint = 0;
            self.available.?(slot.id, c.GL_QUERY_RESULT_AVAILABLE_EXT, &ready);
            if (ready == 0) continue;
            var elapsed: c.GLuint64 = 0;
            self.result.?(slot.id, c.GL_QUERY_RESULT_EXT, &elapsed);
            slot.pending = false;
            self.metric(slot.kind).add(elapsed);
        }
        _ = self.checkDisjoint();
    }

    pub fn begin(self: *Timer, kind: Kind) void {
        if (self.stopped) return;
        self.metric(kind).attempts += 1;
        if (self.invalid) return;
        if (self.active != null) {
            self.invalid = true;
            return;
        }
        self.collect();
        if (self.invalid) return;
        for (&self.slots, 0..) |*slot, i| {
            if (slot.pending) continue;
            slot.kind = kind;
            self.begin_query.?(c.GL_TIME_ELAPSED_EXT, slot.id);
            self.active = i;
            return;
        }
        // A full ring drops a measurement, never stalls rendering.
    }

    pub fn end(self: *Timer) void {
        const i = self.active orelse return;
        self.end_query.?(c.GL_TIME_ELAPSED_EXT);
        self.slots[i].pending = true;
        self.active = null;
    }

    pub fn stop(self: *Timer) void {
        self.stopped = true;
    }

    // Called after the existing renderer teardown glFinish, with its own
    // context current. There is no new waiting operation in the probe.
    pub fn finish(self: *Timer) void {
        if (self.active != null) {
            self.invalid = true;
            self.end();
        }
        self.collect();
        std.debug.print("clint-resize-gpu supported=1 stopped={d} invalid={d} disjoint={d}\n", .{ @intFromBool(self.stopped), @intFromBool(self.invalid), self.disjoint });
        inline for ([_]Kind{ .primary, .window, .background, .proof }) |kind| {
            const m = self.metric(kind);
            std.debug.print("clint-resize-gpu-pass kind={s} attempts={d} samples={d} dropped={d} total_ns={d} mean_us={d} p95_upper_us={d} max_us={d}\n", .{ @tagName(kind), m.attempts, m.samples, m.attempts -| m.samples, m.total, if (m.samples == 0) 0 else m.total / m.samples / 1000, m.p95(), m.max / 1000 });
        }
        var ids: [slot_count]c.GLuint = undefined;
        for (self.slots, 0..) |slot, i| ids[i] = slot.id;
        self.del.?(slot_count, &ids);
    }
};
