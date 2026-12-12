//! Kitty o=z payloads. The C store supplies the remaining graphics budget
//! after charging the transfer and all retained images.
const std = @import("std");
const flate = std.compress.flate;

const Error = error{ InvalidStream, DictionaryRequired, OutOfMemory };

/// The C caller owns the result and releases it with free().
export fn ft_graphics_inflate(src: [*]const u8, len: usize, room: usize, data: *[*]u8, size: *usize) c_int {
    const bytes = inflate(src[0..len], room) catch |err| return switch (err) {
        error.InvalidStream => @backingInt(std.c.E.INVAL),
        // The old engine reported Z_NEED_DICT as ENOMEM on the wire.
        error.DictionaryRequired, error.OutOfMemory => @backingInt(std.c.E.NOMEM),
    };
    data.* = bytes.ptr;
    size.* = bytes.len;
    return 0;
}

fn resize(ptr: ?*anyopaque, capacity: usize) Error![]u8 {
    const buffer: [*]u8 = @ptrCast(std.c.realloc(ptr, capacity) orelse return error.OutOfMemory);
    return buffer[0..capacity];
}

fn inflate(src: []const u8, room: usize) Error![]u8 {
    // Decompress does not validate FCHECK or handle preset dictionaries.
    const fdict = 1 << 5;
    if (src.len < 2 or std.mem.readInt(u16, src[0..2], .big) % 31 != 0)
        return error.InvalidStream;
    if (src[1] & fdict != 0) {
        // A dictionary request needs a valid CMF and a complete DICTID.
        if (src[0] & 0x0f != 8 or src[0] >> 4 > 7 or src.len < 2 + 4) return error.InvalidStream;
        return error.DictionaryRequired;
    }
    if (room == 0) return error.OutOfMemory;

    var input: std.Io.Reader = .fixed(src);
    // Direct mode uses the accumulated output as DEFLATE history. Keep it
    // intact when growing, never evicting stored images to inflate an upload.
    var decoder: flate.Decompress = .init(&input, .zlib, &.{});
    const min_capacity = 64;
    const initial = @min(room, @max(min_capacity, src.len *| 4));
    var output: std.Io.Writer = .fixed(try resize(null, initial));
    errdefer std.c.free(output.buffer.ptr);

    while (true) {
        // Even at the limit, consume the end marker and checksum. The fixed
        // writer refuses a further byte and never allocates on its own.
        const available = output.buffer.len - output.end;
        _ = decoder.reader.stream(&output, .limited(@max(available, 1))) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return error.InvalidStream,
            error.WriteFailed => return error.OutOfMemory,
        };
        if (output.end == output.buffer.len and output.end < room) {
            output.buffer = try resize(output.buffer.ptr, @min(room, output.end *| 2));
        }
    }
    // The standard library reports the trailer but leaves validation to us.
    if (output.end == 0 or std.hash.Adler32.hash(output.buffered()) != decoder.container_metadata.zlib.adler)
        return error.InvalidStream;
    if (output.end == output.buffer.len) return output.buffer;
    return resize(output.buffer.ptr, output.end);
}
