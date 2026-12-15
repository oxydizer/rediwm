const std = @import("std");
const identity = @import("pointer_identity.zig");
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

const mouse: identity.Facts = .{
    .bus = 3,
    .vendor = 0x046d,
    .product = 0xc077,
    .name = "Example mouse",
    .interface = "00",
};

fn build(facts: identity.Facts) ?identity.Identity {
    return identity.build(identity.pointer_prefix, facts);
}

test "persistent identity requires more than device name and model" {
    try expect(build(mouse) == null);
    var empty = mouse;
    empty.serial = "";
    empty.uniq = "";
    empty.path = "";
    try expect(build(empty) == null);
}

test "serial identity survives reconnect and port changes" {
    var first = mouse;
    first.serial = "A123";
    first.path = "pci-0000:00:14.0-usb-0:1:1.0";
    var reconnect = first;
    reconnect.path = "pci-0000:00:14.0-usb-0:5:1.0";
    const a = build(first).?;
    const b = build(reconnect).?;
    try expectEqualStrings(a.text(), b.text());
    try expect(a.basis == .unique);
    try expectEqualStrings("pointer-v1:", a.text()[0..11]);
    try expect(a.text().len == 75);
}

test "uniq is preferred over serial and changing connection paths" {
    var first = mouse;
    first.uniq = "11:22:33:44:55:66";
    first.serial = "receiver";
    var second = first;
    second.serial = "different-receiver";
    second.path = "different-port";
    const a = build(first).?;
    const b = build(second).?;
    try expectEqualStrings(a.text(), b.text());
    second.uniq = "11:22:33:44:55:77";
    const other = build(second).?;
    try expect(!std.mem.eql(u8, a.text(), other.text()));
}

test "identical unnumbered mice are distinguished by physical path" {
    var first = mouse;
    first.path = "pci-0000:00:14.0-usb-0:1:1.0";
    var second = first;
    second.path = "pci-0000:00:14.0-usb-0:2:1.0";
    const a = build(first).?;
    const b = build(second).?;
    try expect(a.basis == .path);
    try expect(!std.mem.eql(u8, a.text(), b.text()));
    const reconnected = build(first).?;
    try expectEqualStrings(a.text(), reconnected.text());
}

test "serials do not alias other models or logical interfaces" {
    var first = mouse;
    first.serial = "123";
    const a = build(first).?;
    inline for (.{ "vendor", "product", "bus" }) |field| {
        var second = first;
        @field(second, field) += 1;
        const b = build(second).?;
        try expect(!std.mem.eql(u8, a.text(), b.text()));
    }
    var second = first;
    second.interface = "01";
    try expect(!std.mem.eql(u8, a.text(), build(second).?.text()));
    second = first;
    second.name = "Different mouse";
    try expect(!std.mem.eql(u8, a.text(), build(second).?.text()));
}

test "identity frames strings rather than joining with delimiters" {
    var first = mouse;
    first.serial = "serial:123";
    first.interface = "01";
    var second = first;
    second.serial = "serial";
    second.interface = "123:01";
    try expect(!std.mem.eql(u8, build(first).?.text(), build(second).?.text()));
}

test "touch keys never alias pointer keys for the same hardware" {
    var touch = mouse;
    touch.name = "Example touchscreen";
    touch.serial = "A123";
    const pointer = build(touch).?;
    const touchscreen = identity.build(identity.touch_prefix, touch).?;
    try expect(!std.mem.eql(u8, pointer.text(), touchscreen.text()));
    try expect(std.mem.startsWith(u8, touchscreen.text(), "touch-v1:"));
    try expect(touchscreen.text().len == 73);
}
