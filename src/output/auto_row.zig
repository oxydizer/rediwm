//! Place unpinned monitors in order to the right of the rightmost
//! pinned monitor, aligned with its top edge.
const Row = @This();
right: ?i32 = null,
top: i32 = 0,

pub fn include(self: *Row, x: i32, y: i32, width: i32) void {
    const edge = x +| width;
    if (self.right == null or edge > self.right.?) {
        self.right = edge;
        self.top = y;
    }
}

pub fn take(self: *Row, width: i32) [2]i32 {
    const x = self.right orelse 0;
    self.right = x +| width;
    return .{ x, self.top };
}
