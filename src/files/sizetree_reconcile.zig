//! Prepare a directory's changes before publishing them under the service mutex.
const std = @import("std");
const tree = @import("sizetree.zig");
const demand = @import("sizetree_demand.zig");
const reclaim = @import("sizetree_reclaim.zig");
const Service = tree.Service;
const Id = tree.Id;
const no_id = tree.no_id;
const Key = tree.Key;

const Change = struct {
    key: Key,
    existing: ?Id,
    attach: bool,
    name: ?[]u8,
};

pub const Plan = struct {
    listed: std.AutoHashMapUnmanaged(Key, void) = .empty,
    changes: std.ArrayList(Change) = .empty,
    removed: Id = no_id,

    pub fn deinit(self: *Plan, a: std.mem.Allocator) void {
        std.debug.assert(self.removed == no_id);
        for (self.changes.items) |change| if (change.name) |name| a.free(name);
        self.changes.deinit(a);
        self.listed.deinit(a);
    }

    pub fn prepare(self: *Plan, svc: *Service, id: Id, found: []const Service.Child) !void {
        const a = svc.allocator;
        try self.listed.ensureTotalCapacity(a, @intCast(found.len));
        try self.changes.ensureTotalCapacity(a, found.len);

        var new_count: usize = 0;
        var attachments: usize = 0;
        for (found) |child| {
            const entry = self.listed.getOrPutAssumeCapacity(child.key);
            if (entry.found_existing) continue; // Use the first name for a key.
            const existing = svc.findNode(child.key);
            const attach = if (existing) |old| svc.nodes.items[old].parent != id else true;
            if (attach) if (existing) |old| {
                if (old == id or svc.isAncestor(old, id)) continue;
            };
            if (attach) attachments += 1;
            if (existing == null) new_count += 1;
            const name = if (existing != null and std.mem.eql(u8, svc.nodes.items[existing.?].name, child.name))
                null
            else
                try a.dupe(u8, child.name);
            self.changes.appendAssumeCapacity(.{
                .key = child.key,
                .existing = existing,
                .attach = attach,
                .name = name,
            });
        }

        var extra_slots = new_count;
        var free = svc.free_head;
        while (free != no_id and extra_slots != 0) : (extra_slots -= 1)
            free = svc.nodes.items[free].parent;
        try svc.reserveNodeSlots(extra_slots);
        if (new_count != 0) try svc.by_key.ensureUnusedCapacity(a, @intCast(new_count));
        try svc.nodes.items[id].children.ensureUnusedCapacity(a, attachments);
    }

    fn apply(self: *Plan, svc: *Service, id: Id) void {
        const parent = &svc.nodes.items[id];
        // Move listed nodes before deleting omitted subtrees. A listed node
        // can still be linked below an omitted child in the cached tree.
        for (self.changes.items) |*change| {
            if (change.existing) |child| {
                svc.clearPathMissing(child);
                svc.nodes.items[child].waiting_for_parent = false;
                if (change.name) |name| {
                    svc.allocator.free(svc.nodes.items[child].name);
                    svc.nodes.items[child].name = name;
                }
                if (change.attach) {
                    svc.detach(child);
                    svc.attachPrepared(id, child);
                }
            } else {
                const child = svc.newNodePrepared(change.key, change.name.?, parent.level);
                svc.attachPrepared(id, child);
                change.existing = child;
            }
            change.name = null;
        }

        var i: usize = 0;
        var last_removed: Id = no_id;
        var removed_total: i64 = 0;
        var removed_pending: i64 = 0;
        var removed_unreadable: i64 = 0;
        var removed_demand: usize = 0;
        while (i < parent.children.items.len) {
            const child = parent.children.items[i];
            const node = &svc.nodes.items[child];
            if (self.listed.contains(node.key)) {
                i += 1;
                continue;
            }
            removed_total += node.total;
            removed_pending += node.pending;
            removed_unreadable += node.unreadable;
            removed_demand += node.subtree_demand;
            svc.unlinkChild(id, child);
            svc.retireRoot(child);
            // A detached root has no child index. Reuse it to link the
            // removal list until the service mutex is released.
            node.child_index = no_id;
            if (last_removed == no_id) {
                self.removed = child;
            } else {
                svc.nodes.items[last_removed].child_index = child;
            }
            last_removed = child;
        }
        if (last_removed != no_id) {
            reclaim.childrenRemoved(svc, id);
            svc.propagate(id, -removed_total, -removed_pending, -removed_unreadable);
            demand.adjustAncestors(svc, id, removed_demand, 0);
        }

        for (self.changes.items) |change| {
            const child = change.existing.?;
            const node = &svc.nodes.items[child];
            if (node.self_pending and node.queued == null and !node.scanning)
                svc.enqueue(child, node.level);
        }
    }

    /// Keep the service mutex held through transferRemoved. Physical
    /// reclamation may then proceed independently of this plan.
    pub fn publish(self: *Plan, svc: *Service, id: Id, own: i64, unreadable: bool) void {
        self.apply(svc, id);
        const node = &svc.nodes.items[id];
        const own_delta = own - node.own;
        const unread_delta: i64 = @as(i64, @intFromBool(unreadable)) - @intFromBool(node.self_unreadable);
        const rescan = node.rescan;
        const pending_delta: i64 = @as(i64, @intFromBool(rescan)) - @intFromBool(node.self_pending);
        node.own = own;
        node.self_unreadable = unreadable;
        node.self_pending = rescan;
        node.scanning = false;
        node.rescan = false;
        // Keep the pending contribution across an immediate rescan.
        svc.propagate(id, own_delta, pending_delta, unread_delta);
        if (rescan) svc.enqueue(id, node.level);
        svc.bump();
    }

    pub fn transferRemoved(self: *Plan, svc: *Service) void {
        while (self.removed != no_id) {
            const root = self.removed;
            self.removed = @intCast(svc.nodes.items[root].child_index);
            svc.queueRemoved(root);
        }
    }

    pub fn reclaimRemoved(self: *Plan, svc: *Service) void {
        self.transferRemoved(svc);
        while (!svc.advanceRemoved(std.math.maxInt(usize))) {}
    }

    pub fn commit(self: *Plan, svc: *Service, id: Id, own: i64, unreadable: bool) void {
        self.publish(svc, id, own, unreadable);
        self.reclaimRemoved(svc);
    }
};

pub fn finishScan(svc: *Service, id: Id, own: i64, found: []const Service.Child, unreadable: bool) !void {
    var plan: Plan = .{};
    defer plan.deinit(svc.allocator);
    try plan.prepare(svc, id, found);
    plan.commit(svc, id, own, unreadable);
}
