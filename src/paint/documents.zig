//! Paint's bounded document strip. The application owns the active Canvas;
//! this manager owns the inactive canvases. A tab ID identifies a document,
//! not its position. Reordering does not change IDs or active canvas ownership.
const std = @import("std");
const model = @import("model.zig");

pub const max_documents = 8;
pub const max_title_bytes = 255;

pub const Document = struct {
    id: u32,
    // Null only for the active document. Do not copy or deinitialize this
    // payload outside Manager; the application owns its active canvas.
    canvas: ?model.Canvas = null,
    name_storage: [max_title_bytes]u8 = undefined,
    name_len: usize = 0,
    dirty: bool = false,
    saved_state_id: u64 = 1,
    zoom: f64 = 1,
    pan_x: f64 = 0,
    pan_y: f64 = 0,

    fn init(id: u32, name: []const u8) Document {
        var document: Document = .{ .id = id };
        if (!document.setTitle(name)) _ = document.setTitle("Untitled");
        return document;
    }

    pub fn title(self: *const Document) []const u8 {
        return self.name_storage[0..self.name_len];
    }

    /// The saved state is an identity, not a history index. Undo to this
    /// state clears the dirty marker; edits after undo never reuse its ID.
    pub fn markSaved(self: *Document, canvas_state_id: u64) void {
        self.saved_state_id = canvas_state_id;
        self.dirty = false;
    }

    pub fn syncDirty(self: *Document, canvas_state_id: u64) void {
        self.dirty = canvas_state_id != self.saved_state_id;
    }

    /// Invalid input leaves the current title unchanged. No name storage
    /// allocation, truncation, or partial UTF-8 sequences.
    pub fn setTitle(self: *Document, name: []const u8) bool {
        if (!validTitle(name)) return false;
        // Allow callers to rename using a slice of the old title.
        var copy: [max_title_bytes]u8 = undefined;
        @memcpy(copy[0..name.len], name);
        @memcpy(self.name_storage[0..name.len], copy[0..name.len]);
        self.name_len = name.len;
        return true;
    }
};

fn validTitle(name: []const u8) bool {
    return name.len > 0 and name.len <= max_title_bytes and
        std.mem.indexOfScalar(u8, name, 0) == null and std.unicode.utf8ValidateSlice(name);
}

pub const CloseResult = enum {
    closed,
    confirm,
    last,
    missing,
};

pub const Manager = struct {
    items: [max_documents]Document = undefined,
    len: usize = 0,
    active: u32 = 0,
    // Never reuse a tab ID during the application's lifetime.
    next_id: u64 = 2,

    /// The application already owns the first canvas.
    pub fn init(name: []const u8) Manager {
        var manager: Manager = .{};
        manager.items[0] = Document.init(1, name);
        manager.len = 1;
        manager.active = 1;
        return manager;
    }

    /// Free only inactive canvases. The application frees its active canvas.
    pub fn deinit(self: *Manager) void {
        for (self.items[0..self.len]) |*document| {
            if (document.canvas) |*canvas| canvas.deinit();
            document.canvas = null;
        }
        self.len = 0;
        self.active = 0;
    }

    pub fn documents(self: *const Manager) []const Document {
        return self.items[0..self.len];
    }

    fn indexOf(self: *const Manager, id: u32) ?usize {
        for (self.documents(), 0..) |document, index| {
            if (document.id == id) return index;
        }
        return null;
    }

    pub fn find(self: *Manager, id: u32) ?*Document {
        return &self.items[self.indexOf(id) orelse return null];
    }

    pub fn findConst(self: *const Manager, id: u32) ?*const Document {
        return &self.items[self.indexOf(id) orelse return null];
    }

    pub fn activeDocument(self: *Manager) *Document {
        return self.find(self.active).?;
    }

    pub fn activeDocumentConst(self: *const Manager) *const Document {
        return self.findConst(self.active).?;
    }

    /// End a pointer stroke before changing tabs. The caller should also
    /// cancel any app-level drag/capture before invoking this method.
    /// Invalid IDs make no changes, and selecting the current tab is a no-op.
    pub fn switchTo(self: *Manager, active_canvas: *model.Canvas, id: u32) bool {
        const target = self.find(id) orelse return false;
        if (id == self.active) return true;
        const previous = self.activeDocument();
        std.debug.assert(previous.canvas == null);
        const next_canvas = target.canvas.?;
        active_canvas.endStroke();
        previous.canvas = active_canvas.*;
        active_canvas.* = next_canvas;
        target.canvas = null;
        self.active = id;
        return true;
    }

    /// On success, ownership of new_canvas transfers to the manager and the
    /// document is selected. On error, both caller-owned canvases and the strip
    /// remain unchanged. The new canvas must not share storage with a tab.
    pub fn add(self: *Manager, active_canvas: *model.Canvas, new_canvas: model.Canvas, name: []const u8) !u32 {
        if (self.len >= max_documents) return error.TooManyDocuments;
        if (self.next_id > std.math.maxInt(u32)) return error.TabIdExhausted;
        if (!validTitle(name)) return error.InvalidTitle;
        if (new_canvas.pixels.ptr == active_canvas.pixels.ptr) return error.CanvasAlreadyOwned;
        for (self.documents()) |document| {
            if (document.canvas) |inactive| {
                if (new_canvas.pixels.ptr == inactive.pixels.ptr) return error.CanvasAlreadyOwned;
            }
        }
        const id: u32 = @intCast(self.next_id);
        self.items[self.len] = Document.init(id, name);
        self.items[self.len].canvas = new_canvas;
        self.len += 1;
        self.next_id += 1;
        const selected = self.switchTo(active_canvas, id);
        std.debug.assert(selected);
        return id;
    }

    /// Remove a document without losing unsaved work. The UI must confirm a
    /// dirty close and retry with discard=true. The last tab stays in place:
    /// the caller decides whether to close the window or make another tab.
    /// An active close selects its nearest right neighbor, or the left one.
    pub fn close(self: *Manager, active_canvas: *model.Canvas, id: u32, discard: bool) CloseResult {
        const index = self.indexOf(id) orelse return .missing;
        if (self.items[index].dirty and !discard) return .confirm;
        if (self.len == 1) return .last;
        if (id == self.active) {
            const replacement = if (index + 1 < self.len) index + 1 else index - 1;
            const selected = self.switchTo(active_canvas, self.items[replacement].id);
            std.debug.assert(selected);
        }
        if (self.items[index].canvas) |*canvas| canvas.deinit();
        for (index..self.len - 1) |position| {
            self.items[position] = self.items[position + 1];
        }
        self.len -= 1;
        self.items[self.len] = undefined;
        return .closed;
    }

    /// Index is the desired final position, as reported by client tabs.
    pub fn reorder(self: *Manager, id: u32, index: usize) bool {
        const from = self.indexOf(id) orelse return false;
        if (index >= self.len) return false;
        if (from == index) return true;
        const document = self.items[from];
        if (from < index) {
            for (from..index) |position| {
                self.items[position] = self.items[position + 1];
            }
        } else {
            var position = from;
            while (position > index) : (position -= 1) {
                self.items[position] = self.items[position - 1];
            }
        }
        self.items[index] = document;
        return true;
    }
};

test "switch transfers canvas ownership and preserves per-document metadata" {
    const allocator = std.testing.allocator;
    var first = try model.Canvas.init(allocator, 20, 20);
    defer first.deinit();
    var manager = Manager.init("First");
    defer manager.deinit();
    const first_pixels = first.pixels.ptr;
    first.brush_size = 3;
    manager.activeDocument().dirty = true;
    manager.activeDocument().zoom = 2;
    manager.activeDocument().pan_x = 12;

    var second_canvas = try model.Canvas.init(allocator, 40, 30);
    const second_pixels = second_canvas.pixels.ptr;
    second_canvas.brush_size = 9;
    const second = manager.add(&first, second_canvas, "Second") catch |err| {
        second_canvas.deinit();
        return err;
    };
    try std.testing.expectEqual(@as(u32, 2), second);
    try std.testing.expectEqual(second_pixels, first.pixels.ptr);
    try std.testing.expectEqual(@as(u8, 9), first.brush_size);
    try std.testing.expect(manager.activeDocument().canvas == null);
    try std.testing.expectEqual(first_pixels, manager.find(1).?.canvas.?.pixels.ptr);

    try std.testing.expect(manager.switchTo(&first, 1));
    try std.testing.expectEqual(first_pixels, first.pixels.ptr);
    try std.testing.expectEqual(@as(u8, 3), first.brush_size);
    try std.testing.expectEqualStrings("First", manager.activeDocument().title());
    try std.testing.expect(manager.activeDocument().dirty);
    try std.testing.expectEqual(@as(f64, 2), manager.activeDocument().zoom);
    try std.testing.expectEqual(@as(f64, 12), manager.activeDocument().pan_x);
    try std.testing.expect(!manager.switchTo(&first, 999));
    try std.testing.expectEqual(@as(u32, 1), manager.active);
    try std.testing.expect(manager.switchTo(&first, 1));
    try std.testing.expectEqual(first_pixels, first.pixels.ptr);
}

test "reorder keeps IDs and active canvas, close confirms dirty tabs" {
    const allocator = std.testing.allocator;
    var active = try model.Canvas.init(allocator, 10, 10);
    defer active.deinit();
    var manager = Manager.init("First");
    defer manager.deinit();
    var second_canvas = try model.Canvas.init(allocator, 20, 20);
    const second = manager.add(&active, second_canvas, "Second") catch |err| {
        second_canvas.deinit();
        return err;
    };
    manager.activeDocument().dirty = true;
    var third_canvas = try model.Canvas.init(allocator, 30, 30);
    const third = manager.add(&active, third_canvas, "Third") catch |err| {
        third_canvas.deinit();
        return err;
    };
    const third_pixels = active.pixels.ptr;
    try std.testing.expect(manager.reorder(third, 0));
    try std.testing.expectEqual(third, manager.documents()[0].id);
    try std.testing.expectEqual(third, manager.active);
    try std.testing.expectEqual(third_pixels, active.pixels.ptr);
    try std.testing.expect(manager.reorder(third, 2));
    try std.testing.expectEqual(third, manager.documents()[2].id);
    try std.testing.expect(!manager.reorder(second, 3));

    try std.testing.expectEqual(CloseResult.confirm, manager.close(&active, second, false));
    try std.testing.expectEqual(@as(usize, 3), manager.len);
    try std.testing.expectEqual(CloseResult.closed, manager.close(&active, second, true));
    try std.testing.expectEqual(third_pixels, active.pixels.ptr);
    try std.testing.expectEqual(CloseResult.closed, manager.close(&active, third, false));
    try std.testing.expectEqual(@as(u32, 1), manager.active);
    try std.testing.expectEqual(@as(u32, 10), active.width);
    manager.activeDocument().dirty = true;
    try std.testing.expectEqual(CloseResult.confirm, manager.close(&active, 1, false));
    try std.testing.expectEqual(CloseResult.last, manager.close(&active, 1, true));
    try std.testing.expectEqual(CloseResult.missing, manager.close(&active, third, true));
    try std.testing.expectEqual(@as(usize, 1), manager.len);

    var replacement = try model.Canvas.init(allocator, 40, 40);
    const next = manager.add(&active, replacement, "Next") catch |err| {
        replacement.deinit();
        return err;
    };
    try std.testing.expectEqual(@as(u32, 4), next);
}

test "bounded capacity and invalid titles preserve ownership" {
    const allocator = std.testing.allocator;
    var active = try model.Canvas.init(allocator, 1, 1);
    defer active.deinit();
    var manager = Manager.init("Valid");
    defer manager.deinit();
    const initial_pixels = active.pixels.ptr;
    try std.testing.expect(!manager.activeDocument().setTitle(""));
    try std.testing.expect(!manager.activeDocument().setTitle("invalid\xff"));
    try std.testing.expectEqualStrings("Valid", manager.activeDocument().title());
    try std.testing.expectError(error.CanvasAlreadyOwned, manager.add(&active, active, "Alias"));
    var invalid = try model.Canvas.init(allocator, 2, 2);
    defer invalid.deinit();
    try std.testing.expectError(error.InvalidTitle, manager.add(&active, invalid, ""));
    try std.testing.expectEqual(initial_pixels, active.pixels.ptr);

    for (1..max_documents) |_| {
        var next = try model.Canvas.init(allocator, 1, 1);
        _ = manager.add(&active, next, "Tab") catch |err| {
            next.deinit();
            return err;
        };
    }
    const last_pixels = active.pixels.ptr;
    try std.testing.expectError(error.TooManyDocuments, manager.add(&active, invalid, "Overflow"));
    try std.testing.expectEqual(@as(usize, max_documents), manager.len);
    try std.testing.expectEqual(last_pixels, active.pixels.ptr);
}

test "switch ends strokes, and dirty identity follows save and undo" {
    const allocator = std.testing.allocator;
    var active = try model.Canvas.init(allocator, 8, 8);
    defer active.deinit();
    var manager = Manager.init("Drawing");
    defer manager.deinit();
    try active.beginStroke(2, 2, .pencil, 0xff000000);
    var other_canvas = try model.Canvas.init(allocator, 8, 8);
    const other = manager.add(&active, other_canvas, "Other") catch |err| {
        other_canvas.deinit();
        return err;
    };
    try std.testing.expect(!active.canUndo());
    try std.testing.expect(manager.switchTo(&active, 1));
    try std.testing.expect(active.canUndo());
    try std.testing.expect(active.stroke == null);
    const document = manager.activeDocument();
    document.markSaved(12);
    document.syncDirty(13);
    try std.testing.expect(document.dirty);
    document.syncDirty(12);
    try std.testing.expect(!document.dirty);
    try std.testing.expectEqual(CloseResult.closed, manager.close(&active, 1, false));
    try std.testing.expectEqual(other, manager.active);
}
