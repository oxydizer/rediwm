//! Recursive split geometry, independent of compositor objects and focus order.
//! Members arrive in stable insertion order. Suspended leaves retain their split;
//! overflow is admitted oldest-first and retried only when the caller changes state.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Box = @import("geometry.zig").Rect;
/// Outer margins must leave at least one pixel on each nonempty axis.
/// A scrolling border seam may widen only the interior gutter.
pub const Gaps = struct {
    outer: i32,
    inner: i32,

    pub fn resolve(viewport: Box, requested: u32, min_inner: i32) Gaps {
        const limit = @max(0, @divTrunc(@min(viewport.width, viewport.height) - 1, 2));
        const outer: i32 = @intCast(@min(requested, @as(u32, @intCast(limit))));
        return .{ .outer = outer, .inner = @min(limit, @max(min_inner, outer)) };
    }

    pub fn content(length: i32, outer: i32) i32 {
        return @max(0, length - 2 * outer);
    }

    pub fn inset(self: Gaps, viewport: Box) Box {
        return .{
            .x = viewport.x + self.outer,
            .y = viewport.y + self.outer,
            .width = content(viewport.width, self.outer),
            .height = content(viewport.height, self.outer),
        };
    }
};

pub const Key = struct { id: u64 };
pub const Cover = enum { none, maximized, fullscreen };
pub const Member = struct {
    key: Key,
    order: u64 = 0,
    active: bool = true,
    /// Scrolling can expand this member in place.
    cover: Cover = .none,
    min_width: i32 = 1,
    min_height: i32 = 1,
    max_width: i32 = 0,
    max_height: i32 = 0,
    /// Where a new member goes: this placed leaf is split. Without one, or when
    /// it has no tile, the member splits the leaf admitted before it.
    anchor: ?Key = null,

    pub const Frame = struct {
        control_min_width: i32,
        horizontal: i32,
        vertical: i32,
    };

    /// Convert client constraints to outer tile limits exactly once. A host
    /// with no frame information keeps its supplied upper bounds verbatim.
    pub fn fromClient(client: Member, frame: ?Frame) Member {
        var tile = client;
        tile.min_width = @max(1, client.min_width);
        tile.min_height = @max(1, client.min_height);
        const edges = frame orelse return tile;
        if (edges.control_min_width > tile.min_width and
            (client.max_width == 0 or edges.control_min_width <= client.max_width))
            tile.min_width = edges.control_min_width;
        tile.min_width +|= edges.horizontal;
        tile.min_height +|= edges.vertical;
        tile.max_width = if (client.max_width > 0) client.max_width +| edges.horizontal else 0;
        tile.max_height = if (client.max_height > 0) client.max_height +| edges.vertical else 0;
        return tile;
    }

    /// Split leaves keep their origin. A scrolling cell centers the bounded
    /// client within its allocation without moving subsequent cells.
    pub const Alignment = enum { start, center };

    fn fitAxis(span: i32, minimum: i32, maximum: i32, alignment: Alignment) i32 {
        if (maximum <= 0 or maximum >= span) return span;
        const bounded = @max(minimum, maximum);
        return if (alignment == .start) @min(span, bounded) else bounded;
    }

    pub fn fit(self: Member, allocation: Box, alignment: Alignment) Box {
        var rect = allocation;
        rect.width = fitAxis(allocation.width, self.min_width, self.max_width, alignment);
        rect.height = fitAxis(allocation.height, self.min_height, self.max_height, alignment);
        if (alignment == .center) {
            rect.x += @divTrunc(allocation.width - rect.width, 2);
            rect.y += @divTrunc(allocation.height - rect.height, 2);
        }
        return rect;
    }

    /// Windows sharing one leaf retain its original key and insertion anchor.
    /// Zero maxima impose no bound. A later cover supersedes an earlier one.
    pub fn merge(existing: *Member, member: Member) void {
        existing.active = existing.active or member.active;
        if (member.cover != .none) existing.cover = member.cover;
        existing.order = @min(existing.order, member.order);
        existing.min_width = @max(existing.min_width, member.min_width);
        existing.min_height = @max(existing.min_height, member.min_height);
        existing.max_width = boundedMin(existing.max_width, member.max_width);
        existing.max_height = boundedMin(existing.max_height, member.max_height);
    }

    fn boundedMin(first: i32, second: i32) i32 {
        return if (first == 0) second else if (second == 0) first else @min(first, second);
    }
};
pub const Axis = enum { horizontal, vertical };
pub const Direction = enum {
    left,
    right,
    up,
    down,

    pub fn axis(self: Direction) Axis {
        return if (self == .left or self == .right) .horizontal else .vertical;
    }

    pub fn backward(self: Direction) bool {
        return self == .left or self == .up;
    }

    pub fn stepPixels(self: Direction) i32 {
        return if (self.backward()) -32 else 32;
    }
};
pub const Placement = struct { anchor: Key, axis: Axis, ratio: f64 = 0.5, before: bool = false };
pub const Split = struct { axis: Axis, ratio: f64, span: i32 };
const Size = struct { width: i32 = 0, height: i32 = 0 };
pub const Node = struct {
    member: ?Member = null,
    children: ?struct { a: *Node, b: *Node } = null,
    axis: Axis = .horizontal,
    ratio: f64 = 0.5,
    enabled: bool = false,
    rect: ?Box = null,
    outer_edges: std.EnumSet(Direction) = .empty,
    split: ?Split = null,

    fn destroy(node: *Node, allocator: Allocator) void {
        if (node.children) |children| {
            children.a.destroy(allocator);
            children.b.destroy(allocator);
        }
        allocator.destroy(node);
    }
    fn find(node: *Node, key: Key) ?*Node {
        if (node.member) |member| return if (std.meta.eql(member.key, key)) node else null;
        const children = node.children.?;
        return children.a.find(key) orelse children.b.find(key);
    }
    fn parent(node: *Node, key: Key) ?*Node {
        const children = node.children orelse return null;
        for ([_]*Node{ children.a, children.b }) |child| {
            if (child.member) |member| if (std.meta.eql(member.key, key)) return node;
        }
        return children.a.parent(key) orelse children.b.parent(key);
    }
    fn clone(node: *const Node, allocator: Allocator) Allocator.Error!*Node {
        const copy = try allocator.create(Node);
        errdefer allocator.destroy(copy);
        copy.* = node.*;
        if (node.children) |children| {
            const first_child = try children.a.clone(allocator);
            errdefer first_child.destroy(allocator);
            copy.children = .{ .a = first_child, .b = try children.b.clone(allocator) };
        }
        return copy;
    }
    fn firstKey(node: *Node) Key {
        if (node.member) |member| return member.key;
        const children = node.children.?;
        return if (children.a.minimum(0).width > 0 or children.b.minimum(0).width == 0) children.a.firstKey() else children.b.firstKey();
    }
    fn splitFor(node: *Node, key: Key, axis: ?Axis) ?*Node {
        const children = node.children orelse return null;
        const child = if (children.a.find(key) != null) children.a else if (children.b.find(key) != null) children.b else return null;
        if (child.splitFor(key, axis)) |found| return found;
        if (node.split != null and (axis == null or node.axis == axis.?)) return node;
        return null;
    }
    fn collect(node: *Node, allocator: Allocator, members: *std.ArrayList(Member)) Allocator.Error!void {
        if (node.member) |member| return members.append(allocator, member);
        const children = node.children.?;
        try children.a.collect(allocator, members);
        try children.b.collect(allocator, members);
    }
    fn minimum(node: *const Node, gap: i32) Size {
        if (node.member) |member| return if (node.enabled) .{ .width = @max(1, member.min_width), .height = @max(1, member.min_height) } else .{};
        const children = node.children.?;
        const first_min = children.a.minimum(gap);
        const second_min = children.b.minimum(gap);
        if (first_min.width == 0) return second_min;
        if (second_min.width == 0) return first_min;
        return switch (node.axis) {
            .horizontal => .{ .width = first_min.width +| second_min.width +| gap, .height = @max(first_min.height, second_min.height) },
            .vertical => .{ .width = @max(first_min.width, second_min.width), .height = first_min.height +| second_min.height +| gap },
        };
    }
    fn place(node: *Node, box: Box, gap: i32, outer_edges: std.EnumSet(Direction)) void {
        node.rect = null;
        node.split = null;
        if (node.member) |member| {
            if (!node.enabled) return;
            node.rect = member.fit(box, .start);
            node.outer_edges = outer_edges;
            return;
        }
        const children = node.children.?;
        const first_min = children.a.minimum(gap);
        const second_min = children.b.minimum(gap);
        if (first_min.width == 0 or second_min.width == 0) {
            children.a.place(box, gap, outer_edges);
            children.b.place(box, gap, outer_edges);
            return;
        }
        var first = box;
        var second = box;
        switch (node.axis) {
            .horizontal => {
                const available = box.width - gap;
                first.width = std.math.clamp(@as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(available)) * node.ratio))), first_min.width, available - second_min.width);
                second.x += first.width + gap;
                second.width = available - first.width;
            },
            .vertical => {
                const available = box.height - gap;
                first.height = std.math.clamp(@as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(available)) * node.ratio))), first_min.height, available - second_min.height);
                second.y += first.height + gap;
                second.height = available - first.height;
            },
        }
        const span = if (node.axis == .horizontal) box.width - gap else box.height - gap;
        node.split = .{ .axis = node.axis, .span = span, .ratio = @as(f64, @floatFromInt(if (node.axis == .horizontal) first.width else first.height)) / @as(f64, @floatFromInt(span)) };
        var first_edges = outer_edges;
        var second_edges = outer_edges;
        first_edges.remove(if (node.axis == .horizontal) .right else .down);
        second_edges.remove(if (node.axis == .horizontal) .left else .up);
        children.a.place(first, gap, first_edges);
        children.b.place(second, gap, second_edges);
    }
};

pub const Tree = struct {
    root: ?*Node = null,

    pub fn deinit(tree: *Tree, allocator: Allocator) void {
        if (tree.root) |node| node.destroy(allocator);
        tree.* = .{};
    }
    pub fn contains(tree: *const Tree, key: Key) bool {
        return if (tree.root) |node| node.find(key) != null else false;
    }
    /// Edges facing the outside of the layout. A live divider remains resizable.
    pub fn outerEdges(tree: *const Tree, key: Key) std.EnumSet(Direction) {
        const node = (tree.root orelse return .empty).find(key) orelse return .empty;
        return if (node.rect != null) node.outer_edges else .empty;
    }
    pub fn rectangle(tree: *const Tree, key: Key) ?Box {
        const node = (tree.root orelse return null).find(key) orelse return null;
        return node.rect;
    }
    pub fn insert(tree: *Tree, allocator: Allocator, member: Member, beside: ?Key, axis: Axis) !void {
        if (tree.contains(member.key)) return;
        const leaf = try allocator.create(Node);
        errdefer allocator.destroy(leaf);
        leaf.* = .{ .member = member };
        const root = tree.root orelse {
            tree.root = leaf;
            return;
        };
        var anchor = if (beside) |key| root.find(key) orelse root else root;
        while (anchor.children) |children| anchor = children.b;
        const previous = try allocator.create(Node);
        previous.* = anchor.*;
        anchor.* = .{ .children = .{ .a = previous, .b = leaf }, .axis = axis };
    }
    pub fn clone(tree: *const Tree, allocator: Allocator) !Tree {
        return .{ .root = if (tree.root) |root| try root.clone(allocator) else null };
    }
    /// Compare placement, ignoring cached geometry and live client constraints.
    pub fn eql(tree: *const Tree, other: *const Tree) bool {
        return eqlNode(tree.root, other.root);
    }
    fn eqlNode(left_node: ?*const Node, right_node: ?*const Node) bool {
        const first = left_node orelse return right_node == null;
        const second = right_node orelse return false;
        if (first.member) |member| {
            return if (second.member) |other| std.meta.eql(member.key, other.key) else false;
        }
        if (second.member != null or first.axis != second.axis or first.ratio != second.ratio) return false;
        const first_children = first.children.?;
        const second_children = second.children.?;
        return eqlNode(first_children.a, second_children.a) and eqlNode(first_children.b, second_children.b);
    }
    pub fn getMember(tree: *const Tree, key: Key) ?Member {
        return ((tree.root orelse return null).find(key) orelse return null).member;
    }
    pub fn rename(tree: *Tree, old: Key, new: Key) void {
        if (tree.contains(new)) return;
        const node = (tree.root orelse return).find(old) orelse return;
        node.member.?.key = new;
    }
    pub fn placement(tree: *const Tree, key: Key) ?Placement {
        const parent = (tree.root orelse return null).parent(key) orelse return null;
        const children = parent.children.?;
        const before = children.a.find(key) != null;
        return .{ .anchor = (if (before) children.b else children.a).firstKey(), .axis = parent.axis, .ratio = parent.ratio, .before = before };
    }
    pub fn insertAt(tree: *Tree, allocator: Allocator, value: Member, at: Placement) !void {
        if (tree.contains(value.key)) return;
        try tree.insert(allocator, value, at.anchor, at.axis);
        const node = (tree.root orelse return).parent(value.key) orelse return;
        node.ratio = std.math.clamp(at.ratio, 0.05, 0.95);
        if (at.before) std.mem.swap(*Node, &node.children.?.a, &node.children.?.b);
    }
    pub fn splitFor(tree: *const Tree, key: Key, axis: ?Axis) ?Split {
        return ((tree.root orelse return null).splitFor(key, axis) orelse return null).split;
    }
    /// Which subtree of the grabbed split contains this member, if any.
    pub fn splitSide(tree: *const Tree, grabbed: Key, member: Key, axis: Axis) ?Direction {
        const split = (tree.root orelse return null).splitFor(grabbed, axis) orelse return null;
        const children = split.children.?;
        if (children.a.find(member) != null) return if (axis == .horizontal) .left else .up;
        if (children.b.find(member) != null) return if (axis == .horizontal) .right else .down;
        return null;
    }

    /// Resolve pixel motion from the supplied split snapshot. Drag callers
    /// keep the press-time ratio while keyboard steps use the current one.
    pub fn moveDivider(tree: *Tree, key: Key, split: Split, pixels: f64) bool {
        if (split.span <= 0) return false;
        tree.setRatio(key, split.axis, split.ratio + pixels / @as(f64, @floatFromInt(split.span)));
        return true;
    }

    pub fn setRatio(tree: *Tree, key: Key, axis: Axis, ratio: f64) void {
        if (!std.math.isFinite(ratio)) return;
        const node = (tree.root orelse return).splitFor(key, axis) orelse return;
        node.ratio = std.math.clamp(ratio, 0.05, 0.95);
    }
    /// Used by drag previews on a private copy; admission order stays independent
    /// of split traversal and survives swaps and subtree moves.
    pub fn arrangeExisting(tree: *Tree, allocator: Allocator, usable: Box, gap: u32) !void {
        const root = tree.root orelse return;
        var members: std.ArrayList(Member) = .empty;
        defer members.deinit(allocator);
        try root.collect(allocator, &members);
        std.mem.sort(Member, members.items, {}, struct {
            fn less(_: void, left: Member, right: Member) bool {
                return if (left.order != right.order) left.order < right.order else left.key.id < right.key.id;
            }
        }.less);
        tree.arrange(members.items, usable, gap);
    }
    pub fn neighbor(tree: *const Tree, key: Key, direction: Direction) ?Key {
        const source = tree.rectangle(key) orelse return null;
        var result: ?Key = null;
        var score: f64 = std.math.inf(f64);
        neighborNode(tree.root orelse return null, key, source, direction, &result, &score);
        return result;
    }
    fn neighborNode(node: *Node, key: Key, source: Box, direction: Direction, result: *?Key, best: *f64) void {
        if (node.children) |children| {
            neighborNode(children.a, key, source, direction, result, best);
            neighborNode(children.b, key, source, direction, result, best);
            return;
        }
        const member = node.member.?;
        if (std.meta.eql(member.key, key)) return;
        const box = node.rect orelse return;
        const dx = @as(f64, @floatFromInt(box.x - source.x)) + @as(f64, @floatFromInt(box.width - source.width)) / 2;
        const dy = @as(f64, @floatFromInt(box.y - source.y)) + @as(f64, @floatFromInt(box.height - source.height)) / 2;
        const along = switch (direction) {
            .left => -dx,
            .right => dx,
            .up => -dy,
            .down => dy,
        };
        if (along <= 0) return;
        const across = if (direction == .left or direction == .right) dy else dx;
        const score = along * along + 4 * across * across;
        if (score < best.*) {
            best.* = score;
            result.* = member.key;
        }
    }
    pub fn remove(tree: *Tree, allocator: Allocator, key: Key) void {
        tree.root = removeNode(tree.root, allocator, key);
    }
    fn removeNode(maybe_node: ?*Node, allocator: Allocator, key: Key) ?*Node {
        const node = maybe_node orelse return null;
        if (node.member) |member| {
            if (!std.meta.eql(member.key, key)) return node;
            allocator.destroy(node);
            return null;
        }
        const children = node.children.?;
        const first_removed = removeNode(children.a, allocator, key);
        const second_removed = removeNode(children.b, allocator, key);
        if (first_removed != null and second_removed != null) {
            node.children = .{ .a = first_removed.?, .b = second_removed.? };
            return node;
        }
        allocator.destroy(node);
        return first_removed orelse second_removed;
    }
    pub const Edit = union(enum) { rotate, swap: Direction, resize: Direction };

    /// Mutate the split tree only. Hosts own eligibility, undo and reflow.
    pub fn edit(tree: *Tree, key: Key, action: Edit) bool {
        switch (action) {
            .rotate => {
                if (tree.splitFor(key, null) == null) return false;
                tree.rotate(key);
            },
            .swap => |direction| {
                const other = tree.neighbor(key, direction) orelse return false;
                tree.swap(key, other);
            },
            .resize => |direction| {
                const split = tree.splitFor(key, direction.axis()) orelse return false;
                return tree.moveDivider(key, split, @floatFromInt(direction.stepPixels()));
            },
        }
        return true;
    }

    pub fn swap(tree: *Tree, first_key: Key, second_key: Key) void {
        const root = tree.root orelse return;
        const one = root.find(first_key) orelse return;
        const two = root.find(second_key) orelse return;
        std.mem.swap(?Member, &one.member, &two.member);
    }
    pub fn rotate(tree: *Tree, key: Key) void {
        const node = (tree.root orelse return).splitFor(key, null) orelse return;
        node.axis = if (node.axis == .horizontal) .vertical else .horizontal;
    }
    pub fn resize(tree: *Tree, key: Key, delta: f64) void {
        if (!std.math.isFinite(delta)) return;
        const node = (tree.root orelse return).parent(key) orelse return;
        node.ratio = std.math.clamp(node.ratio + delta, 0.05, 0.95);
    }
    fn missing(node: *Node, members: []const Member) ?Key {
        if (node.member) |member| {
            for (members) |candidate| if (std.meta.eql(member.key, candidate.key)) return null;
            return member.key;
        }
        const children = node.children.?;
        return missing(children.a, members) orelse missing(children.b, members);
    }
    /// Master on the left, a balanced vertical stack on the right. Keep the
    /// existing divider ratios on resize, focus, and ordinary client commits.
    pub fn syncMaster(tree: *Tree, a: Allocator, members: []const Member, box: Box, gap: u32) !void {
        if (!masterMatches(tree.root, members, true)) {
            // Preserve swaps and drop order already expressed by the tree.
            var placed: std.ArrayList(Member) = .empty;
            defer placed.deinit(a);
            if (tree.root) |root| try root.collect(a, &placed);
            var order: std.ArrayList(Member) = .empty;
            defer order.deinit(a);
            try order.ensureTotalCapacity(a, members.len);
            for (placed.items) |old| for (members) |member| {
                if (std.meta.eql(member.key, old.key)) {
                    order.appendAssumeCapacity(member);
                    break;
                }
            };
            for (members) |member| if (!tree.contains(member.key)) order.appendAssumeCapacity(member);
            const ratio = if (tree.root) |root_node| if (root_node.children != null and root_node.axis == .horizontal) root_node.ratio else @as(f64, 0.6) else 0.6;
            if (!masterMatches(tree.root, order.items, true)) {
                const root = if (order.items.len > 0) try masterBranch(a, order.items, true) else null;
                if (root) |root_node| root_node.ratio = ratio;
                tree.deinit(a);
                tree.root = root;
            }
        }
        for (members) |member| if (tree.root.?.find(member.key)) |leaf| {
            leaf.member = member;
        };
        tree.arrange(members, box, gap);
    }

    fn masterMatches(node: ?*Node, members: []const Member, primary: bool) bool {
        const current = node orelse return members.len == 0;
        if (members.len == 0) return false;
        if (members.len == 1) return current.member != null and std.meta.eql(current.member.?.key, members[0].key);
        const children = current.children orelse return false;
        const cut = if (primary) 1 else members.len / 2;
        return current.axis == (if (primary) Axis.horizontal else Axis.vertical) and masterMatches(children.a, members[0..cut], false) and masterMatches(children.b, members[cut..], false);
    }

    fn masterBranch(a: Allocator, members: []const Member, primary: bool) Allocator.Error!*Node {
        const created = try a.create(Node);
        errdefer a.destroy(created);
        if (members.len == 1) {
            created.* = .{ .member = members[0] };
        } else {
            const cut = if (primary) 1 else members.len / 2;
            const left = try masterBranch(a, members[0..cut], false);
            errdefer left.destroy(a);
            const right = try masterBranch(a, members[cut..], false);
            created.* = .{ .axis = if (primary) .horizontal else .vertical, .ratio = if (primary) 0.6 else @as(f64, @floatFromInt(cut)) / @as(f64, @floatFromInt(members.len)), .children = .{ .a = left, .b = right } };
        }
        return created;
    }

    /// Membership synchronization is transactional per insertion on allocation failure.
    pub fn sync(tree: *Tree, allocator: Allocator, members: []const Member, usable: Box, requested_gap: u32) !void {
        while (tree.root) |root| {
            const key = missing(root, members) orelse break;
            tree.remove(allocator, key);
        }
        if (tree.root) |root| {
            for (members) |member| {
                if (root.find(member.key)) |node| node.member = member;
            }
        }
        tree.arrange(members, usable, requested_gap);
        var beside: ?Key = null;
        for (members) |member| {
            if (!tree.contains(member.key)) {
                const at = if (member.anchor) |anchor| (if (tree.rectangle(anchor) != null) anchor else beside) else beside;
                var rect = usable;
                if (at) |key| rect = tree.rectangle(key) orelse usable;
                try tree.insert(allocator, member, at, if (rect.width >= rect.height) .horizontal else .vertical);
                tree.arrange(members, usable, requested_gap);
            }
            if (tree.rectangle(member.key) != null) beside = member.key;
        }
    }
    pub fn arrange(tree: *Tree, members: []const Member, usable: Box, requested_gap: u32) void {
        const root = tree.root orelse return;
        const gaps = Gaps.resolve(usable, requested_gap, 0);
        const gap = gaps.inner;
        const box = gaps.inset(usable);
        disable(root);
        for (members) |member| {
            const node = root.find(member.key) orelse continue;
            node.enabled = member.active;
            const size = root.minimum(gap);
            if (size.width > box.width or size.height > box.height) node.enabled = false;
        }
        root.place(box, gap, .full);
    }
    fn disable(node: *Node) void {
        node.enabled = false;
        if (node.children) |children| {
            disable(children.a);
            disable(children.b);
        }
    }
};

const testing = std.testing;
const screen: Box = .{ .x = -1280, .y = -120, .width = 1281, .height = 673 };
test "stable splits, gaps, suspension, overflow and recovery" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    var members = [_]Member{ .{ .key = .{ .id = 1 }, .min_width = 200 }, .{ .key = .{ .id = 2 }, .min_width = 200 }, .{ .key = .{ .id = 3 }, .min_width = 200 } };
    try tree.sync(testing.allocator, &members, screen, 8);
    const first = tree.rectangle(members[0].key).?;
    const second = tree.rectangle(members[1].key).?;
    const third = tree.rectangle(members[2].key).?;
    try testing.expectEqual(first.x + first.width + 8, second.x);
    try testing.expectEqual(second.y + second.height + 8, third.y);
    try testing.expectEqual(screen.x + screen.width - 8, third.x + third.width);
    try testing.expectEqual(std.EnumSet(Direction).initMany(&.{ .left, .up, .down }), tree.outerEdges(members[0].key));
    try testing.expectEqual(std.EnumSet(Direction).initMany(&.{ .right, .down }), tree.outerEdges(members[2].key));
    try tree.sync(testing.allocator, &members, screen, 8);
    try testing.expectEqual(first, tree.rectangle(members[0].key).?);
    members[1].active = false;
    try tree.sync(testing.allocator, &members, screen, 8);
    try testing.expectEqual(first, tree.rectangle(members[0].key).?);
    try testing.expectEqual(@as(?Box, null), tree.rectangle(members[1].key));
    try testing.expectEqual(std.EnumSet(Direction).initMany(&.{ .right, .up, .down }), tree.outerEdges(members[2].key));
    members[1].active = true;
    members[2].min_width = 1200;
    try tree.sync(testing.allocator, &members, screen, 8);
    try testing.expectEqual(@as(?Box, null), tree.rectangle(members[2].key));
    members[2].min_width = 200;
    try tree.sync(testing.allocator, &members, screen, 8);
    try testing.expectEqual(third, tree.rectangle(members[2].key).?);
    try tree.sync(testing.allocator, members[0..1], screen, 8);
    try testing.expectEqual(screen.width - 16, tree.rectangle(members[0].key).?.width);
    try testing.expectEqual(std.EnumSet(Direction).full, tree.outerEdges(members[0].key));
}

test "a split drag identifies both complete subtrees without pulling in outsiders" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    const left: Member = .{ .key = .{ .id = 1 } };
    const upper: Member = .{ .key = .{ .id = 2 } };
    const lower: Member = .{ .key = .{ .id = 3 } };
    try tree.insert(testing.allocator, left, null, .horizontal);
    try tree.insert(testing.allocator, upper, left.key, .horizontal);
    try tree.insert(testing.allocator, lower, upper.key, .vertical);
    tree.arrange(&.{ left, upper, lower }, screen, 8);
    try testing.expectEqual(Direction.left, tree.splitSide(left.key, left.key, .horizontal).?);
    try testing.expectEqual(Direction.right, tree.splitSide(left.key, upper.key, .horizontal).?);
    try testing.expectEqual(Direction.right, tree.splitSide(left.key, lower.key, .horizontal).?);
    try testing.expectEqual(Direction.up, tree.splitSide(upper.key, upper.key, .vertical).?);
    try testing.expectEqual(Direction.down, tree.splitSide(upper.key, lower.key, .vertical).?);
    try testing.expect(tree.splitSide(upper.key, left.key, .vertical) == null);
}

test "rotation, resizing, swapping and bounded clients" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    const members = [_]Member{ .{ .key = .{ .id = 1 } }, .{ .key = .{ .id = 2 }, .max_width = 300 } };
    try tree.sync(testing.allocator, &members, screen, 8);
    try testing.expectEqual(@as(i32, 300), tree.rectangle(members[1].key).?.width);
    tree.swap(members[0].key, members[1].key);
    tree.arrange(&members, screen, 8);
    try testing.expect(tree.rectangle(members[1].key).?.x < tree.rectangle(members[0].key).?.x);
    tree.rotate(members[0].key);
    tree.resize(members[0].key, 0.2);
    tree.arrange(&members, screen, 8);
    try testing.expect(tree.rectangle(members[1].key).?.height > tree.rectangle(members[0].key).?.height);
    tree.remove(testing.allocator, members[0].key);
    tree.arrange(members[1..], screen, 8);
    try testing.expect(!tree.contains(members[0].key));
}

test "a new member splits its anchor, else the member before it" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    var members = [_]Member{ .{ .key = .{ .id = 1 }, .order = 1 }, .{ .key = .{ .id = 2 }, .order = 2 }, .{ .key = .{ .id = 3 }, .order = 3, .anchor = .{ .id = 1 } } };
    try tree.sync(testing.allocator, members[0..2], screen, 8);
    const second = tree.rectangle(members[1].key).?;
    try tree.sync(testing.allocator, &members, screen, 8);
    // The tall left tile splits top/bottom; the right one keeps its tile.
    const first = tree.rectangle(members[0].key).?;
    const third = tree.rectangle(members[2].key).?;
    try testing.expectEqual(second, tree.rectangle(members[1].key).?);
    try testing.expectEqual(first.x, third.x);
    try testing.expectEqual(first.y + first.height + 8, third.y);
    // An anchor without a tile falls back to the member admitted before.
    members[0].active = false;
    var fourth = [_]Member{ members[0], members[1], members[2], .{ .key = .{ .id = 4 }, .order = 4, .anchor = .{ .id = 1 } } };
    try tree.sync(testing.allocator, &fourth, screen, 8);
    try testing.expectEqual(tree.placement(fourth[3].key).?.anchor, members[2].key);
}

test "insertion allocation failures preserve the original leaf" {
    const Case = struct {
        fn run(allocator: Allocator) !void {
            var tree: Tree = .{};
            defer tree.deinit(allocator);
            const one: Member = .{ .key = .{ .id = 1 } };
            try tree.insert(allocator, one, null, .horizontal);
            tree.insert(allocator, .{ .key = .{ .id = 2 } }, one.key, .vertical) catch |err| {
                try testing.expect(tree.contains(one.key));
                return err;
            };
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}

test "directional controls, reinsertion and cancellation preserve surviving members" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    const members = [_]Member{ .{ .key = .{ .id = 1 }, .order = 1 }, .{ .key = .{ .id = 2 }, .order = 2 }, .{ .key = .{ .id = 3 }, .order = 3 } };
    try tree.sync(testing.allocator, &members, screen, 8);
    const before = tree.rectangle(members[2].key).?;
    const at = tree.placement(members[2].key).?;
    tree.remove(testing.allocator, members[2].key);
    try tree.insertAt(testing.allocator, members[2], at);
    tree.arrange(&members, screen, 8);
    try testing.expectEqual(before, tree.rectangle(members[2].key).?);
    try testing.expectEqual(members[1].key, tree.neighbor(members[2].key, .up).?);
    var saved = try tree.clone(testing.allocator);
    defer saved.deinit(testing.allocator);
    try testing.expect(tree.eql(&saved));
    // Re-raster geometry alone is not a user layout change.
    try saved.arrangeExisting(testing.allocator, .{ .x = -100, .y = 20, .width = 1100, .height = 720 }, 12);
    try testing.expect(tree.eql(&saved));
    const split = tree.splitFor(members[2].key, .horizontal).?;
    tree.setRatio(members[2].key, split.axis, 0.8);
    try testing.expect(!tree.eql(&saved));
    tree.arrange(&members, screen, 8);
    try testing.expect(tree.rectangle(members[2].key).?.width < before.width);
    // A snapshot contains keys, not client pointers. Closing a neighbor while
    // resizing and then canceling prunes the closed leaf safely.
    try saved.sync(testing.allocator, members[1..], screen, 8);
    try testing.expect(!saved.contains(members[0].key));
    try testing.expectEqual(before.height, saved.rectangle(members[2].key).?.height);
    saved.rename(members[2].key, .{ .id = 42 });
    try testing.expect(saved.contains(.{ .id = 42 }));
}

test "snapshot allocation failures leave a live layout intact" {
    const Case = struct {
        fn run(allocator: Allocator) !void {
            var tree: Tree = .{};
            defer tree.deinit(allocator);
            try tree.insert(allocator, .{ .key = .{ .id = 1 } }, null, .horizontal);
            try tree.insert(allocator, .{ .key = .{ .id = 2 } }, null, .vertical);
            var copy = tree.clone(allocator) catch |err| {
                try testing.expect(tree.contains(.{ .id = 1 }) and tree.contains(.{ .id = 2 }));
                return err;
            };
            defer copy.deinit(allocator);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}

test "client constraints, shared leaves and frame limits drive split geometry" {
    const frame: Member.Frame = .{ .horizontal = 8, .vertical = 24, .control_min_width = 160 };
    const client: Member = .{ .key = .{ .id = 1 }, .min_width = 0, .min_height = -1, .max_width = 140, .order = 9, .active = false };
    const bare = Member.fromClient(client, null);
    try testing.expectEqual(@as(i32, 1), bare.min_width);
    try testing.expectEqual(@as(i32, 1), bare.min_height);
    try testing.expectEqual(@as(i32, 140), bare.max_width);
    var group = Member.fromClient(client, frame);
    try testing.expectEqual(@as(i32, 9), group.min_width);
    try testing.expectEqual(@as(i32, 148), group.max_width);
    try testing.expectEqual(@as(i32, 0), group.max_height);
    group.merge(Member.fromClient(.{ .key = client.key, .order = 3, .min_width = 100, .max_height = 240 }, null));
    try testing.expect(group.active and group.order == 3);
    try testing.expectEqual(@as(i32, 100), group.min_width);
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    const peer = Member.fromClient(.{ .key = .{ .id = 2 } }, frame);
    try testing.expectEqual(@as(i32, 168), peer.min_width);
    try testing.expectEqual(@as(i32, 25), peer.min_height);
    const members = [_]Member{ group, peer };
    try tree.sync(testing.allocator, &members, screen, 8);
    const rect = tree.rectangle(group.key).?;
    try testing.expectEqual(@as(i32, 148), rect.width);
    try testing.expectEqual(@as(i32, 240), rect.height);
    const limit = std.math.maxInt(i32);
    const huge = Member.fromClient(.{ .key = client.key, .min_width = limit, .max_height = limit }, frame);
    try testing.expectEqual(limit, huge.min_width);
    try testing.expectEqual(limit, huge.max_height);
}

test "split edits reject absent targets and change only the requested divider" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    const left: Key = .{ .id = 1 };
    const right: Key = .{ .id = 2 };
    const members = [_]Member{ .{ .key = left }, .{ .key = right } };
    try tree.sync(testing.allocator, members[0..1], screen, 8);
    try testing.expect(!tree.edit(left, .rotate));
    try tree.sync(testing.allocator, &members, screen, 8);
    const start = tree.rectangle(left).?;
    try testing.expect(!tree.edit(left, .{ .swap = .left }));
    try testing.expect(!tree.edit(left, .{ .resize = .up }));
    try testing.expect(tree.edit(left, .{ .resize = .right }));
    tree.arrange(&members, screen, 8);
    try testing.expectEqual(start.width + 32, tree.rectangle(left).?.width);
    try testing.expect(tree.edit(left, .{ .swap = .right }));
    tree.arrange(&members, screen, 8);
    try testing.expect(tree.rectangle(left).?.x > tree.rectangle(right).?.x);
    try testing.expect(tree.edit(left, .rotate));
    tree.arrange(&members, screen, 8);
    try testing.expect(tree.rectangle(left).?.y > tree.rectangle(right).?.y);
}

test "divider drags use the original split even after intermediate arrangements" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    const members = [_]Member{ .{ .key = .{ .id = 1 } }, .{ .key = .{ .id = 2 } } };
    const key = members[0].key;
    try tree.sync(testing.allocator, &members, screen, 8);
    const split = tree.splitFor(key, .horizontal).?;
    const start = tree.rectangle(key).?.width;
    for ([_]i32{ 16, 32, -32, 0 }) |pixels| {
        try testing.expect(tree.moveDivider(key, split, @floatFromInt(pixels)));
        tree.arrange(&members, screen, 8);
        try testing.expectEqual(start + pixels, tree.rectangle(key).?.width);
    }
}

test "layout gaps preserve usable pixels and keep seams inside the viewport" {
    const tiny: Box = .{ .x = -20, .y = 17, .width = 6, .height = 11 };
    const gaps = Gaps.resolve(tiny, std.math.maxInt(u32), 0);
    try testing.expectEqual(Gaps{ .outer = 2, .inner = 2 }, gaps);
    try testing.expectEqual(Box{ .x = -18, .y = 19, .width = 2, .height = 7 }, gaps.inset(tiny));
    try testing.expectEqual(Gaps{ .outer = 0, .inner = 2 }, Gaps.resolve(tiny, 0, 3));
    try testing.expectEqual(Gaps{ .outer = 1, .inner = 3 }, Gaps.resolve(screen, 1, 3));
    try testing.expectEqual(@as(i32, 0), Gaps.content(0, 0));
}

test "bounded clients preserve split origins and center inside scrolling cells" {
    const allocation: Box = .{ .x = -42, .y = 7, .width = 200, .height = 101 };
    var member: Member = .{ .key = .{ .id = 1 }, .max_width = 99, .max_height = 60 };
    try testing.expectEqual(Box{ .x = -42, .y = 7, .width = 99, .height = 60 }, member.fit(allocation, .start));
    try testing.expectEqual(Box{ .x = 8, .y = 27, .width = 99, .height = 60 }, member.fit(allocation, .center));
    member.min_width = 140;
    member.max_height = 0;
    try testing.expectEqual(Box{ .x = -12, .y = 7, .width = 140, .height = 101 }, member.fit(allocation, .center));
    member.min_width = 240;
    try testing.expectEqual(allocation, member.fit(allocation, .start));
}
