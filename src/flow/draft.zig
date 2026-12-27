//! Editable blocks own their strings. An ID follows its block through
//! reordering, so a field, drag or deletion always addresses that block.
const std = @import("std");
const rules = @import("rules.zig");
const Text = @import("../utility.zig").Text;
const Step = rules.Step;
const Kind = rules.Kind;
const Rule = rules.Rule;
const Trigger = rules.Trigger;

const filters = @import("conditions.zig");
const Filter = struct {
    id: usize,
    kind: filters.Kind,
    value: Text = .{},
    negate: bool = false,
    join: filters.Join = .all,
};

const Block = struct {
    id: usize,
    kind: Kind,
    value: Text = .{},
};

pub const Draft = struct {
    name: Text = .{},
    enabled: bool = false,
    trigger: Trigger = .manual,
    match: Text = .{},
    collection: Text = .{},
    filters_list: [filters.limit]Filter = undefined,
    filter_count: usize = 0,
    blocks: [rules.max_steps]Block = undefined,
    len: usize = 0,
    next_id: usize = 1,

    pub fn load(self: *Draft, rule: Rule) !void {
        self.* = .{ .trigger = rule.trigger, .enabled = rule.enabled, .next_id = self.next_id };
        try self.name.set(rule.name);
        try self.match.set(rule.match);
        try self.collection.set(rule.collection);
        for (rule.conditions) |condition| try self.addFilter(condition);
        for (rule.actions) |action| try self.insert(self.len, action);
    }

    pub fn ruleView(self: *const Draft, steps: *[rules.max_steps]Step, conditions: *[filters.limit]filters.Condition) Rule {
        for (self.filters_list[0..self.filter_count], 0..) |*item, i| conditions[i] = .{ .kind = item.kind, .value = item.value.get(), .negate = item.negate, .join = item.join };
        for (self.blocks[0..self.len], 0..) |*block, i| steps[i] = .{ .kind = block.kind, .value = block.value.get() };
        return .{ .name = self.name.get(), .enabled = self.enabled, .trigger = self.trigger, .match = self.match.get(), .actions = steps[0..self.len], .conditions = conditions[0..self.filter_count], .collection = self.collection.get() };
    }

    pub fn addFilter(self: *Draft, item: filters.Condition) !void {
        if (self.filter_count == filters.limit) return error.TooManyConditions;
        const filter = &self.filters_list[self.filter_count];
        filter.* = .{ .kind = item.kind, .id = self.next_id, .join = item.join, .negate = item.negate };
        try filter.value.set(item.value);
        self.next_id += 1;
        self.filter_count += 1;
    }

    pub fn filterIndex(self: *const Draft, id: usize) ?usize {
        for (self.filters_list[0..self.filter_count], 0..) |*item, i| if (item.id == id) return i;
        return null;
    }

    pub fn removeFilter(self: *Draft, i: usize) void {
        @memmove(self.filters_list[i .. self.filter_count - 1], self.filters_list[i + 1 .. self.filter_count]);
        self.filter_count -= 1;
        if (self.filter_count > 0) self.filters_list[0].join = .all;
    }

    pub fn index(self: *const Draft, id: usize) ?usize {
        for (self.blocks[0..self.len], 0..) |*block, i| if (block.id == id) return i;
        return null;
    }

    pub fn insert(self: *Draft, at: usize, step: Step) !void {
        if (self.len == self.blocks.len) return error.TooManyActions;
        if (at > self.len) return error.MissingBlock;
        var block = Block{ .id = self.next_id, .kind = step.kind };
        try block.value.set(step.value);
        self.next_id += 1;
        @memmove(self.blocks[at + 1 .. self.len + 1], self.blocks[at..self.len]);
        self.blocks[at] = block;
        self.len += 1;
    }

    pub fn remove(self: *Draft, at: usize) void {
        @memmove(self.blocks[at .. self.len - 1], self.blocks[at + 1 .. self.len]);
        self.len -= 1;
    }

    pub fn move(self: *Draft, from: usize, target: usize) void {
        if (from == target) return;
        const saved = self.blocks[from];
        if (from < target) {
            @memmove(self.blocks[from..target], self.blocks[from + 1 .. target + 1]);
        } else {
            @memmove(self.blocks[target + 1 .. from + 1], self.blocks[target..from]);
        }
        self.blocks[target] = saved;
    }
};

pub const recipes = [_]Rule{
    .{ .name = "Headphones", .trigger = .headphones, .actions = &.{
        .{ .kind = .audio_output }, .{ .kind = .volume, .value = "35" }, .{ .kind = .music },
    } },
    .{ .name = "WebP screenshots", .trigger = .screenshot, .actions = &.{.{ .kind = .webp }} },
    .{ .name = "Back up Documents", .trigger = .usb, .actions = &.{.{ .kind = .offer_backup }} },
    .{ .name = "Game mode", .trigger = .application, .actions = &.{
        .{ .kind = .power_profile, .value = "performance" }, .{ .kind = .dnd, .value = "on" },
    } },
    .{ .name = "Evening", .trigger = .sunset, .actions = &.{
        .{ .kind = .theme, .value = "rediwm-dark" }, .{ .kind = .night_light, .value = "on" },
    } },
    .{ .name = "Development", .trigger = .shortcut, .match = "Super+Alt+F9", .actions = &.{
        .{ .kind = .launch, .value = "rediwm-terminal" }, .{ .kind = .launch, .value = "rediwm-editor" }, .{ .kind = .launch, .value = "rediwm-files" },
    } },
    .{ .name = "Headphone mode", .trigger = .headphones, .collection = "Audio", .conditions = &.{
        .{ .kind = .weekday, .value = "Saturday" }, .{ .kind = .weekday, .value = "Sunday", .join = .any },
    }, .actions = &.{ .{ .kind = .volume, .value = "35" }, .{ .kind = .dnd, .value = "on" }, .{ .kind = .music, .value = "Play" } } },
    .{ .name = "Sort downloads", .trigger = .download, .actions = &.{.{ .kind = .organize }} },
};
