const wl = @import("wayland").server.wl;
const Resource = @import("wayland").server.rediwm.CursorPreferencesV1;
const Server = @import("Server.zig");
const gpa = @import("main.zig").gpa;
const Self = @This();

const Subscriber = struct {
    resource: *Resource,
    link: wl.list.Link = undefined,
};

global: *wl.Global,
server: *Server,
subscribers: wl.list.Head(Subscriber, .link) = undefined,
last: ?u32 = null,

pub fn init(self: *Self, server: *Server) !void {
    self.* = .{ .global = try wl.Global.create(server.wl_server, Resource, 1, *Self, self, bind), .server = server };
    self.subscribers.init();
}

pub fn deinit(self: *Self) void {
    self.global.destroy();
    while (self.subscribers.first()) |subscriber| subscriber.resource.destroy();
}

fn value(self: *Self) u32 {
    return if (@import("input/cursor.zig").dragPreviewHand(&self.server.input) == .left) 1 else 0;
}

pub fn publish(self: *Self) void {
    const hand = self.value();
    @import("std").log.info("drag-hand publish: {d}", .{hand});
    if (self.last == hand) return;
    self.last = hand;
    var iterator = self.subscribers.iterator(.forward);
    while (iterator.next()) |subscriber| subscriber.resource.sendHandedness(hand);
}

fn bind(client: *wl.Client, self: *Self, version: u32, id: u32) void {
    const subscriber = gpa.create(Subscriber) catch {
        client.postNoMemory();
        return;
    };
    const resource = Resource.create(client, version, id) catch {
        gpa.destroy(subscriber);
        client.postNoMemory();
        return;
    };
    subscriber.* = .{ .resource = resource };
    self.subscribers.append(subscriber);
    resource.setHandler(*Subscriber, request, destroyed, subscriber);
    @import("std").log.info("drag-hand bind: {d}", .{self.value()});
    resource.sendHandedness(self.value());
}

fn request(resource: *Resource, _: Resource.Request, _: *Subscriber) void {
    resource.destroy();
}

fn destroyed(_: *Resource, subscriber: *Subscriber) void {
    subscriber.link.remove();
    gpa.destroy(subscriber);
}
