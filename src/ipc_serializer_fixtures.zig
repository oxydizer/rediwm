// Shared representative data for serializer compatibility tests. The baseline
// JSON was captured before replacing the manual encoders. Exercise both null
// and populated optional fields, nested arrays, and escaped strings.
const std = @import("std");
pub fn sample(comptime T: type, comptime populated: bool) T {
    return comptime switch (@typeInfo(T)) {
        .void => {},
        .bool => populated,
        .int => if (populated) 7 else 0,
        .float => if (populated) 1.23456 else 0,
        .optional => |optional| if (populated) sample(optional.child, populated) else null,
        .@"enum" => std.meta.tags(T)[0],
        .array => |array| @as([array.len]array.child, @splat(sample(array.child, populated))),
        .pointer => |pointer| if (pointer.size == .slice)
            (if (pointer.child == u8) "text \"quoted\"\n\\" else &[_]pointer.child{sample(pointer.child, populated)})
        else
            @compileError("add pointer fixture for " ++ @typeName(T)),
        .@"struct" => blk: {
            var value: T = undefined;
            for (@typeInfo(T).@"struct".field_names) |name| {
                // Extensions added after the captured Classic wire baseline are
                // covered separately; keep the original fixture contract intact.
                if (std.mem.eql(u8, name, "output_strips") or std.mem.eql(u8, name, "placeholder") or (@hasField(T, "content_type") and (std.mem.eql(u8, name, "tag") or std.mem.eql(u8, name, "description") or std.mem.eql(u8, name, "content_type")))) {
                    @field(value, name) = null;
                } else {
                    @field(value, name) = sample(@FieldType(T, name), populated);
                }
            }
            break :blk value;
        },
        else => @compileError("add serializer fixture for " ++ @typeName(T)),
    };
}
