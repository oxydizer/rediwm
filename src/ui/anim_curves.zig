//! Animation curve math: settle times, spring, decay, duration and bezier sampling.

const std = @import("std");
const Ease = @import("anim.zig").Ease;
const Spring = @import("anim.zig").Spring;
const Decay = @import("anim.zig").Decay;
const Curve = @import("anim.zig").Curve;
const Anim = @import("anim.zig").Anim;

pub const SettleTimes = struct { settle: i64, clamped: i64 };

pub fn computeSettle(from: f32, to: f32, velocity0: f32, curve: Curve) SettleTimes {
    return switch (curve) {
        .off => .{ .settle = 0, .clamped = 0 },
        .duration => |duration| .{ .settle = @max(duration.ms, 0), .clamped = @max(duration.ms, 0) },
        .spring => |spring| springSettle(from, to, velocity0, spring),
        .decay => |decay| blk: {
            const ms = decayDurationMs(velocity0, decay.rate, decay.threshold);
            break :blk .{ .settle = ms, .clamped = ms };
        },
    };
}

pub const f32_eps: f64 = std.math.floatEps(f32);

pub const SpringMode = enum { critical, under, over };

pub const SpringEval = struct {
    to: f64,
    x0: f64,
    v0: f64,
    beta: f64,
    omega: f64,
    mode: SpringMode,
    epsilon: f64,
};

pub fn springEval(from: f32, to: f32, velocity0: f32, params: Spring) ?SpringEval {
    const k: f64 = params.stiffness;
    if (!(k > 0) or !std.math.isFinite(k)) return null;
    const ratio = @max(@as(f64, params.damping_ratio), 1e-3);
    const mass: f64 = 1.0;
    const critical = 2.0 * @sqrt(mass * k);
    const damping = ratio * critical;
    const beta = damping / (2.0 * mass);
    const omega0 = @sqrt(k / mass);
    const mode: SpringMode = if (@abs(beta - omega0) <= f32_eps)
        .critical
    else if (beta < omega0)
        .under
    else
        .over;
    const omega = switch (mode) {
        .critical => 0.0,
        .under => @sqrt(omega0 * omega0 - beta * beta),
        .over => @sqrt(beta * beta - omega0 * omega0),
    };
    return .{
        .to = to,
        .x0 = @as(f64, from) - @as(f64, to),
        .v0 = velocity0,
        .beta = beta,
        .omega = omega,
        .mode = mode,
        .epsilon = @max(@as(f64, params.epsilon), 1e-12),
    };
}

pub fn springOscillate(spring: SpringEval, time: f64) f64 {
    const env = @exp(-spring.beta * time);
    switch (spring.mode) {
        .critical => return spring.to + env * (spring.x0 + (spring.beta * spring.x0 + spring.v0) * time),
        .under => {
            const w = spring.omega;
            const sin_coeff = (spring.beta * spring.x0 + spring.v0) / w;
            return spring.to + env * (spring.x0 * @cos(w * time) + sin_coeff * @sin(w * time));
        },
        .over => {
            const w = spring.omega;
            const sinh_coeff = (spring.beta * spring.x0 + spring.v0) / w;
            const arg = w * time;
            const cosh_term = std.math.cosh(arg);
            const sinh_term = std.math.sinh(arg);
            const y = spring.to + env * (spring.x0 * cosh_term + sinh_coeff * sinh_term);
            if (!std.math.isFinite(y)) return spring.to;
            return y;
        },
    }
}

pub fn springVelocityAt(spring: SpringEval, time: f64) f64 {
    const env = @exp(-spring.beta * time);
    switch (spring.mode) {
        .critical => {
            const slope = spring.beta * spring.x0 + spring.v0;
            return env * (slope - spring.beta * (spring.x0 + slope * time));
        },
        .under => {
            const w = spring.omega;
            const sin_coeff = (spring.beta * spring.x0 + spring.v0) / w;
            const angle = w * time;
            const cos_wt = @cos(angle);
            const sin_wt = @sin(angle);
            return env * (-spring.beta * (spring.x0 * cos_wt + sin_coeff * sin_wt) + w * (sin_coeff * cos_wt - spring.x0 * sin_wt));
        },
        .over => {
            const w = spring.omega;
            const sinh_coeff = (spring.beta * spring.x0 + spring.v0) / w;
            const arg = w * time;
            const cosh_term = std.math.cosh(arg);
            const sinh_term = std.math.sinh(arg);
            const y = env * (-spring.beta * (spring.x0 * cosh_term + sinh_coeff * sinh_term) + w * (spring.x0 * sinh_term + sinh_coeff * cosh_term));
            if (!std.math.isFinite(y)) return 0;
            return y;
        },
    }
}

pub fn secondsToMs(seconds: f64) i64 {
    if (!std.math.isFinite(seconds) or seconds >= 60) return 60_000;
    if (seconds <= 0) return 0;
    return @intFromFloat(@ceil(seconds * 1000.0));
}

pub fn springSettle(from: f32, to: f32, velocity0: f32, params: Spring) SettleTimes {
    const spring = springEval(from, to, velocity0, params) orelse return .{ .settle = 0, .clamped = 0 };
    if (@abs(spring.x0) <= spring.epsilon and @abs(spring.v0) <= spring.epsilon) return .{ .settle = 0, .clamped = 0 };

    const settle_s = springDuration(spring);
    const settle = secondsToMs(settle_s);
    const clamped_s = springClampedDuration(spring) orelse settle_s;
    var clamped = secondsToMs(clamped_s);
    if (clamped > settle) clamped = settle;
    return .{ .settle = settle, .clamped = clamped };
}

pub fn springDuration(spring: SpringEval) f64 {
    const delta: f64 = 0.001;
    if (@abs(spring.beta) <= f32_eps or spring.beta < 0) return 60;
    if (@abs(spring.x0) <= spring.epsilon and @abs(spring.v0) <= spring.epsilon) return 0;

    var x0 = -@log(spring.epsilon) / spring.beta;
    if (spring.mode != .over) return x0;

    var y0 = springOscillate(spring, x0);
    var slope = (springOscillate(spring, x0 + delta) - y0) / delta;
    if (@abs(slope) < 1e-18 or !std.math.isFinite(slope)) return x0;
    var x1 = (spring.to - y0 + slope * x0) / slope;
    var y1 = springOscillate(spring, x1);
    var i: usize = 0;
    while (@abs(spring.to - y1) > spring.epsilon) {
        if (i > 1000) return x0;
        x0 = x1;
        y0 = y1;
        slope = (springOscillate(spring, x0 + delta) - y0) / delta;
        if (@abs(slope) < 1e-18 or !std.math.isFinite(slope) or !std.math.isFinite(x0)) return x0;
        x1 = (spring.to - y0 + slope * x0) / slope;
        y1 = springOscillate(spring, x1);
        if (!std.math.isFinite(y1) or !std.math.isFinite(x1)) return x0;
        i += 1;
    }
    if (!std.math.isFinite(x1) or x1 < 0) return x0;
    return x1;
}

pub fn springClampedDuration(spring: SpringEval) ?f64 {
    if (@abs(spring.beta) <= f32_eps or spring.beta < 0) return 60;
    if (@abs(spring.x0) <= spring.epsilon) return 0;
    const from = spring.to + spring.x0;
    var i: u16 = 1;
    var y = springOscillate(spring, @as(f64, i) / 1000.0);
    while ((spring.to - from > f32_eps and spring.to - y > spring.epsilon) or
        (from - spring.to > f32_eps and y - spring.to > spring.epsilon))
    {
        if (i > 3000) return null;
        i += 1;
        y = springOscillate(spring, @as(f64, i) / 1000.0);
    }
    return @as(f64, i) / 1000.0;
}

pub fn sampleSpring(from: f32, to: f32, velocity0: f32, params: Spring, t_s: f64) Anim.Sample {
    const spring = springEval(from, to, velocity0, params) orelse return .{ .value = to, .velocity = 0 };
    const x = springOscillate(spring, t_s);
    const velocity = springVelocityAt(spring, t_s);
    // niri's numerical-stability clamp: 10× the travel, in case cosh blows up.
    const range = (@as(f64, to) - @as(f64, from)) * 10.0;
    const low = @min(@as(f64, from) - range, @as(f64, to) + range);
    const high = @max(@as(f64, from) - range, @as(f64, to) + range);
    const clamped = std.math.clamp(x, @min(low, high), @max(low, high));
    return .{
        .value = @floatCast(if (std.math.isFinite(clamped)) clamped else to),
        .velocity = @floatCast(if (std.math.isFinite(velocity)) velocity else 0),
    };
}

pub fn decayCoeff(rate: f32) f64 {
    const clamped_rate = std.math.clamp(@as(f64, rate), 0.001, 0.999);
    return 1000.0 * @log(clamped_rate);
}

pub fn decayResting(from: f32, velocity0: f32, rate: f32) f32 {
    const coeff = decayCoeff(rate);
    return @floatCast(@as(f64, from) - @as(f64, velocity0) / coeff);
}

pub fn decayDurationMs(velocity0: f32, rate: f32, threshold: f32) i64 {
    const coeff = decayCoeff(rate);
    const vel = @abs(@as(f64, velocity0));
    const thresh = @max(@as(f64, threshold), 1e-6);
    if (vel <= thresh) return 0;
    const inner = -coeff * thresh / vel;
    if (inner <= 0) return 0;
    const seconds = @log(inner) / coeff;
    return secondsToMs(seconds);
}

pub fn sampleDecay(from: f32, velocity0: f32, decay: Decay, t_s: f64) Anim.Sample {
    const coeff = decayCoeff(decay.rate);
    const env = @exp(coeff * t_s);
    const x = @as(f64, from) + (@as(f64, velocity0) / coeff) * (env - 1.0);
    const velocity = @as(f64, velocity0) * env;
    return .{ .value = @floatCast(x), .velocity = @floatCast(velocity) };
}

pub fn sampleDuration(from: f32, to: f32, elapsed_ms: f64, duration_ms: i64, ease: Ease) Anim.Sample {
    if (duration_ms <= 0) return .{ .value = to, .velocity = 0 };
    const dur: f64 = @floatFromInt(duration_ms);
    if (elapsed_ms >= dur) return .{ .value = to, .velocity = 0 };
    const progress = if (elapsed_ms <= 0) 0 else elapsed_ms / dur;
    const t32: f32 = @floatCast(progress);
    const eased: f32 = switch (ease) {
        .out_cubic => 1 - std.math.pow(f32, 1 - t32, 3),
        .flip_bezier => cubicBezierY(t32, 0.22, 0.9, 0.3, 1),
        .in_out_sine => 0.5 - 0.5 * @cos(std.math.pi * t32),
    };
    const deriv = easeDeriv(ease, progress);
    const vel = (to - from) * deriv * (1000.0 / dur);
    return .{
        .value = from + (to - from) * eased,
        .velocity = @floatCast(vel),
    };
}

pub fn easeDeriv(ease: Ease, progress: f64) f64 {
    const clamped = std.math.clamp(progress, 0, 1);
    return switch (ease) {
        .out_cubic => 3.0 * (1.0 - clamped) * (1.0 - clamped),
        .flip_bezier => cubicBezierDeriv(clamped, 0.22, 0.9, 0.3, 1.0),
        .in_out_sine => 0.5 * std.math.pi * @sin(std.math.pi * clamped),
    };
}

pub fn bezierComponent64(param: f64, control1: f64, control2: f64) f64 {
    const rest = 1.0 - param;
    return 3.0 * rest * rest * param * control1 + 3.0 * rest * param * param * control2 + param * param * param;
}

pub fn bezierDeriv64(param: f64, control1: f64, control2: f64) f64 {
    const rest = 1.0 - param;
    return 3.0 * rest * rest * control1 + 6.0 * rest * param * (control2 - control1) + 3.0 * param * param * (1.0 - control2);
}

pub fn cubicBezierDeriv(fraction: f64, x1: f64, y1: f64, x2: f64, y2: f64) f64 {
    var low: f64 = 0;
    var high: f64 = 1;
    var param: f64 = fraction;
    for (0..24) |_| {
        const x = bezierComponent64(param, x1, x2);
        if (@abs(x - fraction) < 1e-6) break;
        if (x < fraction) low = param else high = param;
        param = (low + high) / 2.0;
    }
    const dx = bezierDeriv64(param, x1, x2);
    const dy = bezierDeriv64(param, y1, y2);
    if (@abs(dx) < 1e-12) return 0;
    return dy / dx;
}

pub fn bezierComponent(param: f32, control1: f32, control2: f32) f32 {
    const rest = 1 - param;
    return 3 * rest * rest * param * control1 + 3 * rest * param * param * control2 + param * param * param;
}

// Solves x(u) = t for the CSS-style cubic-bezier(x1,y1,x2,y2) easing curve
// (implicit endpoints (0,0) and (1,1)) and returns y(u). Bisection keeps this
// robust without needing the curve's derivative. Kept for the existing f32
// duration path's exact historical samples.
pub fn cubicBezierY(fraction: f32, x1: f32, y1: f32, x2: f32, y2: f32) f32 {
    var low: f32 = 0;
    var high: f32 = 1;
    var param: f32 = fraction;
    for (0..20) |_| {
        const x = bezierComponent(param, x1, x2);
        if (@abs(x - fraction) < 1e-4) break;
        if (x < fraction) low = param else high = param;
        param = (low + high) / 2;
    }
    return bezierComponent(param, y1, y2);
}
