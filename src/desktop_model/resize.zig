//! Pointer deltas, size constraints and fixed-edge placement. The host
//! supplies its edge flags so snapshots keep their original public type.
const std = @import("std");

pub fn Geometry(comptime Edges: type) type {
    return struct {
        pub const ResizeSnapshot = struct {
            initial_cursor_x: f64,
            initial_cursor_y: f64,
            initial_frame_x: i32,
            initial_frame_y: i32,
            initial_client_width: i32,
            initial_client_height: i32,
            titlebar_height: i32,
            frame_border: i32,
            horizontal_frame: i32,
            footer_height: i32,
            fixed_client_left: i32,
            fixed_client_right: i32,
            fixed_client_top: i32,
            fixed_client_bottom: i32,
            edges: Edges,
        };

        pub fn createSnapshot(
            cursor_x: f64,
            cursor_y: f64,
            frame_x: i32,
            frame_y: i32,
            client_width: i32,
            client_height: i32,
            titlebar_height: i32,
            frame_border: i32,
            footer_height: i32,
            edges: Edges,
        ) ResizeSnapshot {
            const fixed_left = frame_x + frame_border;
            const fixed_right = frame_x + frame_border + client_width;
            const fixed_top = frame_y + titlebar_height;
            const fixed_bottom = frame_y + titlebar_height + client_height;
            return .{
                .initial_cursor_x = cursor_x,
                .initial_cursor_y = cursor_y,
                .initial_frame_x = frame_x,
                .initial_frame_y = frame_y,
                .initial_client_width = client_width,
                .initial_client_height = client_height,
                .titlebar_height = titlebar_height,
                .frame_border = frame_border,
                .horizontal_frame = 2 * frame_border,
                .footer_height = footer_height,
                .fixed_client_left = fixed_left,
                .fixed_client_right = fixed_right,
                .fixed_client_top = fixed_top,
                .fixed_client_bottom = fixed_bottom,
                .edges = edges,
            };
        }

        pub const SizeConstraints = struct {
            min_width: i32 = 0,
            max_width: i32 = 0, // 0 = unbounded
            min_height: i32 = 0,
            max_height: i32 = 0, // 0 = unbounded
            control_min_width: i32 = 0,
        };

        pub const ClientSize = struct { width: i32, height: i32 };

        pub const CoupledClientSizes = struct {
            active: ClientSize,
            peer: ClientSize,
        };

        fn effectiveMinWidth(constraints: SizeConstraints) i32 {
            var min_width = @max(1, constraints.min_width);
            if (constraints.control_min_width > min_width and
                (constraints.max_width == 0 or constraints.control_min_width <= constraints.max_width))
            {
                min_width = @intCast(constraints.control_min_width);
            }
            return min_width;
        }

        /// Resize two opposite horizontal edges from one pointer delta. Both widths
        /// share one integer delta, clamped to the intersection of both clients'
        /// constraints, so their common boundary cannot split.
        pub fn computeCoupledHorizontalClientSizes(
            active_snapshot: ResizeSnapshot,
            peer_snapshot: ResizeSnapshot,
            cursor_x: f64,
            active_constraints: SizeConstraints,
            peer_constraints: SizeConstraints,
        ) ?CoupledClientSizes {
            const direction: i32 = if (active_snapshot.edges.right and peer_snapshot.edges.left)
                1
            else if (active_snapshot.edges.left and peer_snapshot.edges.right)
                -1
            else
                return null;

            const active_min = effectiveMinWidth(active_constraints);
            const peer_min = effectiveMinWidth(peer_constraints);
            const lower_from_active = active_min - active_snapshot.initial_client_width;
            const lower_from_peer = if (peer_constraints.max_width > 0)
                peer_snapshot.initial_client_width - peer_constraints.max_width
            else
                std.math.minInt(i32);
            const upper_from_active = if (active_constraints.max_width > 0)
                active_constraints.max_width - active_snapshot.initial_client_width
            else
                std.math.maxInt(i32);
            const upper_from_peer = peer_snapshot.initial_client_width - peer_min;
            const lower = @max(lower_from_active, lower_from_peer);
            const upper = @min(upper_from_active, upper_from_peer);

            // If constraints changed so that no shared boundary is feasible, keep
            // the existing boundary instead of allowing independent clamps to split.
            const raw_delta = (cursor_x - active_snapshot.initial_cursor_x) *
                @as(f64, @floatFromInt(direction));
            const bounded_delta = if (lower <= upper)
                std.math.clamp(raw_delta, @as(f64, @floatFromInt(lower)), @as(f64, @floatFromInt(upper)))
            else
                0;
            const delta: i32 = @intFromFloat(@round(bounded_delta));

            var active_size = computeDesiredClientSize(
                active_snapshot,
                active_snapshot.initial_cursor_x,
                active_snapshot.initial_cursor_y,
                active_constraints,
            );
            var peer_size = computeDesiredClientSize(
                peer_snapshot,
                peer_snapshot.initial_cursor_x,
                peer_snapshot.initial_cursor_y,
                peer_constraints,
            );
            active_size.width = active_snapshot.initial_client_width + delta;
            peer_size.width = peer_snapshot.initial_client_width - delta;
            return .{ .active = active_size, .peer = peer_size };
        }

        pub fn computeDesiredClientSize(
            snapshot: ResizeSnapshot,
            cursor_x: f64,
            cursor_y: f64,
            constraints: SizeConstraints,
        ) ClientSize {
            const dx = cursor_x - snapshot.initial_cursor_x;
            const dy = cursor_y - snapshot.initial_cursor_y;

            var target_w: i32 = snapshot.initial_client_width;
            if (snapshot.edges.left) {
                target_w = snapshot.initial_client_width - @as(i32, @intFromFloat(@round(dx)));
            } else if (snapshot.edges.right) {
                target_w = snapshot.initial_client_width + @as(i32, @intFromFloat(@round(dx)));
            }

            var target_h: i32 = snapshot.initial_client_height;
            if (snapshot.edges.top) {
                target_h = snapshot.initial_client_height - @as(i32, @intFromFloat(@round(dy)));
            } else if (snapshot.edges.bottom) {
                target_h = snapshot.initial_client_height + @as(i32, @intFromFloat(@round(dy)));
            }

            var min_w: i32 = @max(1, constraints.min_width);
            const min_h: i32 = @max(1, constraints.min_height);

            if (constraints.control_min_width > min_w) {
                if (constraints.max_width == 0 or constraints.control_min_width <= constraints.max_width) {
                    min_w = constraints.control_min_width;
                }
            }

            target_w = @max(target_w, min_w);
            target_h = @max(target_h, min_h);

            if (constraints.max_width > 0) {
                target_w = @min(target_w, constraints.max_width);
            }
            if (constraints.max_height > 0) {
                target_h = @min(target_h, constraints.max_height);
            }

            return .{ .width = target_w, .height = target_h };
        }

        pub fn computeFramePosition(
            snapshot: ResizeSnapshot,
            committed_client_width: i32,
            committed_client_height: i32,
        ) struct { x: i32, y: i32 } {
            var frame_x = snapshot.initial_frame_x;
            if (snapshot.edges.left) {
                frame_x = snapshot.fixed_client_right - committed_client_width - snapshot.frame_border;
            }

            var frame_y = snapshot.initial_frame_y;
            if (snapshot.edges.top) {
                frame_y = snapshot.fixed_client_bottom - committed_client_height - snapshot.titlebar_height;
            }

            return .{ .x = frame_x, .y = frame_y };
        }

        pub fn selectEdgesFromQuadrant(
            cursor_x: f64,
            cursor_y: f64,
            frame_x: i32,
            frame_y: i32,
            frame_width: i32,
            frame_height: i32,
        ) Edges {
            const mid_x = @as(f64, @floatFromInt(frame_x)) + @as(f64, @floatFromInt(frame_width)) / 2.0;
            const mid_y = @as(f64, @floatFromInt(frame_y)) + @as(f64, @floatFromInt(frame_height)) / 2.0;
            return .{
                .left = cursor_x < mid_x,
                .right = cursor_x >= mid_x,
                .top = cursor_y < mid_y,
                .bottom = cursor_y >= mid_y,
            };
        }

        /// How far a grab reaches past the frame. `Toplevel.resize_grab` covers this
        /// band whether or not a shadow is drawn there.
        pub const reach_outside: f64 = 10.0;
        /// How far it reaches into the frame, where the titlebar is exposed. Beside and
        /// below the client the frame border is 1 px and the client surface is above
        /// it, so `inside_client` keeps those pixels the client's.
        pub const reach_inside: f64 = 4.0;

        pub fn detectResizeEdges(
            fx: f64,
            fy: f64,
            frame_width: i32,
            frame_height: i32,
            titlebar_height: i32,
            frame_border: i32,
            footer_height: i32,
            /// Border window controls: the frame's own pixels belong to the control
            /// band, so only the reach outside the frame resizes.
            outside_only: bool,
        ) ?Edges {
            const fw = @as(f64, @floatFromInt(frame_width));
            const fh = @as(f64, @floatFromInt(frame_height));

            if (fx < -reach_outside or fx > fw + reach_outside or fy < -reach_outside or fy > fh + reach_outside) {
                return null;
            }

            if (outside_only and fx >= 0 and fx < fw and fy >= 0 and fy < fh) return null;

            const corner_w = @min(16.0, fw / 2.0);
            const corner_h = @min(16.0, fh / 2.0);

            const tb_h = @as(f64, @floatFromInt(titlebar_height));
            const border = @as(f64, @floatFromInt(frame_border));
            const foot_h = @as(f64, @floatFromInt(footer_height));

            const inside_client = (fx >= border and fx < fw - border and fy >= tb_h and fy < fh - foot_h);
            if (inside_client) return null;

            var edges = Edges{};

            const is_nw = (fx < corner_w and fy < corner_h);
            const is_ne = (fx >= fw - corner_w and fy < corner_h);
            const is_sw = (fx < corner_w and fy >= fh - corner_h);
            const is_se = (fx >= fw - corner_w and fy >= fh - corner_h);

            if (is_nw) {
                edges.top = true;
                edges.left = true;
            } else if (is_ne) {
                edges.top = true;
                edges.right = true;
            } else if (is_sw) {
                edges.bottom = true;
                edges.left = true;
            } else if (is_se) {
                edges.bottom = true;
                edges.right = true;
            } else if (fy < reach_inside) {
                edges.top = true;
            } else if (fy >= fh - @max(foot_h, reach_inside)) {
                edges.bottom = true;
            } else if (fx < reach_inside) {
                edges.left = true;
            } else if (fx >= fw - reach_inside) {
                edges.right = true;
            }

            if (edges.isNone()) return null;
            return edges;
        }
    };
}

test "a shared boundary stays put when the two minimum widths cannot fit" {
    const model = Geometry(struct {
        left: bool = false,
        right: bool = false,
        top: bool = false,
        bottom: bool = false,
    });
    const a = model.createSnapshot(0, 0, -101, 0, 100, 60, 0, 0, 0, .{ .right = true });
    const b = model.createSnapshot(0, 0, -1, 0, 100, 60, 0, 0, 0, .{ .left = true });
    const pair = model.computeCoupledHorizontalClientSizes(a, b, 25.5, .{ .min_width = 130 }, .{ .min_width = 120 }).?;
    try std.testing.expectEqual(@as(i32, 100), pair.active.width);
    try std.testing.expectEqual(@as(i32, 100), pair.peer.width);
}
