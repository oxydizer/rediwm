//! Byte-bounded page/tile cache (128 MiB) and thumbnail cache (16 MiB)
//! with LRU eviction and scale fallback.
const std = @import("std");
const layout = @import("layout.zig");

pub const PAGE_CACHE_LIMIT: usize = 128 * 1024 * 1024;
pub const THUMB_CACHE_LIMIT: usize = 16 * 1024 * 1024;

/// Tile bounds in pixels of the page's raster at the key's scale.
pub const TileKey = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,

    pub fn eql(self: TileKey, other: TileKey) bool {
        return self.x == other.x and self.y == other.y and self.w == other.w and self.h == other.h;
    }
};

pub const PageKey = struct {
    generation: u64,
    page_index: usize,
    raster_scale_milli: u32, // scale * 1000 rounded
    rotation: layout.Rotation,
    tile: ?TileKey = null,

    pub fn init(generation: u64, page_index: usize, scale: f64, rotation: layout.Rotation, tile: ?TileKey) PageKey {
        const rounded: u32 = @intFromFloat(@round(std.math.clamp(scale, 0.01, 100.0) * 1000.0));
        return .{
            .generation = generation,
            .page_index = page_index,
            .raster_scale_milli = rounded,
            .rotation = rotation,
            .tile = tile,
        };
    }

    pub fn eql(self: PageKey, other: PageKey) bool {
        if (self.generation != other.generation) return false;
        if (self.page_index != other.page_index) return false;
        if (self.raster_scale_milli != other.raster_scale_milli) return false;
        if (self.rotation != other.rotation) return false;
        if (self.tile == null and other.tile == null) return true;
        if (self.tile != null and other.tile != null) return self.tile.?.eql(other.tile.?);
        return false;
    }
};

pub const ThumbKey = struct {
    generation: u64,
    page_index: usize,
    rotation: layout.Rotation,
    card_w: u16,
    card_h: u16,

    pub fn eql(self: ThumbKey, other: ThumbKey) bool {
        return self.generation == other.generation and
            self.page_index == other.page_index and
            self.rotation == other.rotation and
            self.card_w == other.card_w and
            self.card_h == other.card_h;
    }
};

pub const PageCache = RasterCache(PageKey);
pub const ThumbCache = RasterCache(ThumbKey);
pub const CachedPage = PageCache.Entry;

/// Rasters under a `Key` (it has a `generation` and an `eql`), the least
/// recently used evicted first to stay within `byte_limit`.
fn RasterCache(comptime Key: type) type {
    return struct {
        const Self = @This();

        pub const Entry = struct {
            key: Key,
            pixels: []u32,
            width: i32,
            height: i32,
            stride: i32,
            bytes: usize,
            last_used: u64,
            allocator: std.mem.Allocator,

            pub fn deinit(self: *Entry) void {
                self.allocator.free(self.pixels);
            }
        };

        entries: std.ArrayList(Entry),
        byte_limit: usize,
        bytes: usize = 0,
        counter: u64 = 0,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, limit: usize) Self {
            return .{
                .entries = .empty,
                .byte_limit = limit,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.entries.items) |*entry| {
                entry.deinit();
            }
            self.entries.deinit(self.allocator);
            self.bytes = 0;
        }

        pub fn get(self: *Self, key: Key) ?*Entry {
            for (self.entries.items) |*entry| {
                if (entry.key.eql(key)) {
                    self.counter += 1;
                    entry.last_used = self.counter;
                    return entry;
                }
            }
            return null;
        }

        /// Pages only: finds any cached full-page render for this page in the
        /// current generation, so the UI can draw it scaled while the sharp new
        /// zoom level is being rendered.
        pub fn findBest(self: *Self, generation: u64, page_index: usize, rotation: layout.Rotation) ?*Entry {
            if (Key != PageKey) @compileError("only page renders stand in at another scale");
            var best: ?*Entry = null;
            for (self.entries.items) |*entry| {
                if (entry.key.generation == generation and
                    entry.key.page_index == page_index and
                    entry.key.rotation == rotation and
                    entry.key.tile == null)
                {
                    if (best == null or entry.last_used > best.?.last_used) {
                        best = entry;
                    }
                }
            }
            if (best) |found| {
                self.counter += 1;
                found.last_used = self.counter;
            }
            return best;
        }

        /// The raster is the cache's from this call on, whatever the outcome:
        /// it is kept, or freed here (invalid, larger than the whole cache, or
        /// no memory for its entry). The caller must not free it.
        pub fn put(self: *Self, entry: Entry) !void {
            var owned = entry;
            errdefer owned.deinit();

            // Checked dimensions & stride arithmetic
            if (owned.width <= 0 or owned.height <= 0 or owned.stride < owned.width * 4) {
                return error.InvalidDimensions;
            }
            if (owned.bytes > self.byte_limit) {
                owned.deinit();
                return; // Drop single rasters exceeding cache limit
            }

            // If duplicate key exists, remove it first
            var i: usize = 0;
            while (i < self.entries.items.len) {
                if (self.entries.items[i].key.eql(owned.key)) {
                    self.remove(i);
                } else {
                    i += 1;
                }
            }

            // Evict LRU entries until enough space
            while (self.bytes + owned.bytes > self.byte_limit and self.entries.items.len > 0) {
                self.evictOldest();
            }

            self.counter += 1;
            owned.last_used = self.counter;
            try self.entries.append(self.allocator, owned);
            self.bytes += owned.bytes;
        }

        fn remove(self: *Self, index: usize) void {
            var old = self.entries.swapRemove(index);
            self.bytes -= old.bytes;
            old.deinit();
        }

        fn evictOldest(self: *Self) void {
            if (self.entries.items.len == 0) return;
            var oldest_idx: usize = 0;
            var oldest_used = self.entries.items[0].last_used;

            for (self.entries.items[1..], 1..) |entry, idx| {
                if (entry.last_used < oldest_used) {
                    oldest_used = entry.last_used;
                    oldest_idx = idx;
                }
            }

            self.remove(oldest_idx);
        }

        pub fn clearGeneration(self: *Self, current_generation: u64) void {
            var i: usize = 0;
            while (i < self.entries.items.len) {
                if (self.entries.items[i].key.generation != current_generation) {
                    self.remove(i);
                } else {
                    i += 1;
                }
            }
        }
    };
}
