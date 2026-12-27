//! Explicit C state conversion for the shared move lease.
const c = @import("native_scene");
const model = @import("move_seam.zig");

pub fn boxToModel(b: c.struct_rediwm_snap) model.Box {
    return .{ .x = b.x, .y = b.y, .width = b.width, .height = b.height };
}
fn boxToWire(b: model.Box) c.struct_rediwm_snap {
    return .{ .x = b.x, .y = b.y, .width = b.width, .height = b.height };
}
fn outputFromWire(o: c.struct_move_seam_output) model.Output {
    return .{ .id = o.id, .revision = o.revision, .density = o.density, .box = boxToModel(o.box), .usable = boxToModel(o.usable) };
}
fn outputToWire(o: model.Output) c.struct_move_seam_output {
    return .{ .id = o.id, .revision = o.revision, .density = o.density, .box = boxToWire(o.box), .usable = boxToWire(o.usable) };
}

pub fn fromWire(w: *const c.struct_move_seam_state) model.State {
    return .{
        .previous = if (w.has_previous) .{ .x = w.previous_x, .y = w.previous_y } else null,
        .lease = if (w.side >= 1 and w.side <= 4) .{
            .side = @fromBackingInt(@intCast(w.side)),
            .origin = outputFromWire(w.origin),
            .neighbor = outputFromWire(w.neighbor),
        } else null,
    };
}

pub fn toWire(state: model.State) c.struct_move_seam_state {
    var result: c.struct_move_seam_state = .{};
    if (state.previous) |p| {
        result.previous_x = p.x;
        result.previous_y = p.y;
        result.has_previous = true;
    }
    if (state.lease) |lease| {
        result.side = @backingInt(lease.side);
        result.origin = outputToWire(lease.origin);
        result.neighbor = outputToWire(lease.neighbor);
    }
    return result;
}
