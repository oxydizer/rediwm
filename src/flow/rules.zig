//! RediFlow's on-disk format is a sequence, never executable source. A
//! workflow is validated in full before its first action runs.
const std = @import("std");
const config = @import("config");
const kit = @import("app_kit");
const form = @import("../utility.zig");
const filters = @import("conditions.zig");
const eq = form.eq;
const a = std.heap.c_allocator;
const tr = kit.i18n.tr;

pub const max_rules = 64;
pub const max_steps = 16;
pub const max_file = 2 * 1024 * 1024;
pub const filename = "flows.json";

pub const Trigger = enum {
    manual,
    application,
    headphones,
    screenshot,
    usb,
    sunset,
    shortcut,
    download,
    daily,

    pub fn label(self: Trigger) []const u8 {
        return switch (self) {
            .manual => tr("Run manually"),
            .application => tr("App opens"),
            .headphones => tr("Headphones connect"),
            .screenshot => tr("Screenshot saved"),
            .usb => tr("USB drive connects"),
            .sunset => tr("Sunset"),
            .shortcut => tr("Keyboard shortcut"),
            .download => tr("Download finishes"),
            .daily => tr("Time of day"),
        };
    }

    pub fn hint(self: Trigger) []const u8 {
        return switch (self) {
            .application => tr("Exact app ID, such as rediwm-editor"),
            .headphones => tr("Optional device name filter"),
            .screenshot, .download => tr("Folder path (blank uses the system default)"),
            .usb => tr("Drive label or filesystem UUID"),
            .sunset => tr("Latitude, longitude"),
            .shortcut => tr("For example, Super+Alt+F9"),
            .daily => tr("Local time in HH:MM"),
            .manual => "",
        };
    }
};

pub const Kind = enum {
    launch,
    music,
    volume,
    audio_output,
    dnd,
    theme,
    night_light,
    power_profile,
    webp,
    organize,
    offer_backup,
    notify,

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .launch => tr("Open app"),
            .music => tr("Music player"),
            .volume => tr("Set volume (%)"),
            .audio_output => tr("Switch audio"),
            .dnd => tr("Do Not Disturb"),
            .theme => tr("Apply theme"),
            .night_light => tr("Night light"),
            .power_profile => tr("Power profile"),
            .webp => tr("Save as WebP"),
            .organize => tr("Organize by type"),
            .offer_backup => tr("Offer backup"),
            .notify => tr("Notification"),
        };
    }

    pub fn hint(self: Kind) []const u8 {
        return switch (self) {
            .launch => tr("Program and arguments"),
            .music => tr("Drop a song or leave blank for Music"),
            .volume => tr("0 to 100"),
            .audio_output => tr("Sink name or connected headphones"),
            .dnd, .night_light => tr("on or off"),
            .theme => tr("Installed theme ID"),
            .power_profile => tr("performance, balanced, power-saver"),
            .webp => tr("Keep PNG and add a lossless copy"),
            .organize => tr("Move into a category subfolder"),
            .offer_backup => tr("Documents to the mounted drive"),
            .notify => tr("Message"),
        };
    }

    pub fn initial(self: Kind) []const u8 {
        return switch (self) {
            .volume => "35",
            .dnd, .night_light => "on",
            .theme => "rediwm-dark",
            .power_profile => "performance",
            .launch => "rediwm-files",
            .notify => "Workflow finished",
            else => "",
        };
    }

    pub fn editable(self: Kind) bool {
        return switch (self) {
            .webp, .organize, .offer_backup => false,
            else => true,
        };
    }
};

pub const Step = struct {
    kind: Kind,
    value: []const u8 = "",
};

pub const Rule = struct {
    name: []const u8,
    enabled: bool = false,
    trigger: Trigger = .manual,
    match: []const u8 = "",
    actions: []const Step,
    conditions: []const filters.Condition = &.{},
    collection: []const u8 = "",

    pub fn identifier(self: Rule) u64 {
        return std.hash.Wyhash.hash(0, self.name);
    }

    pub fn automatic(self: Rule) bool {
        return self.enabled and self.trigger != .manual and self.trigger != .shortcut;
    }

    pub fn validate(self: Rule, env: std.process.Environ) !void {
        if (!valid(self.name) or self.name.len == 0 or self.name.len > 128 or trim(self.name).len != self.name.len)
            return error.InvalidWorkflowName;
        if (!valid(self.collection) or self.collection.len > 64 or trim(self.collection).len != self.collection.len) return error.InvalidCollection;
        if (self.conditions.len > filters.limit) return error.TooManyConditions;
        for (self.conditions) |condition| try condition.validate();
        if (!valid(self.match)) return error.InvalidTriggerValue;
        if (self.actions.len == 0) return error.AddAnAction;
        if (self.actions.len > max_steps) return error.TooManyActions;
        switch (self.trigger) {
            .manual => if (self.match.len != 0) return error.UnexpectedTriggerValue,
            .application, .usb => if (trim(self.match).len == 0) return error.TriggerNeedsAValue,
            .daily => _ = try timeOfDay(self.match),
            .sunset => _ = try coordinates(self.match),
            .shortcut => {
                const key = try config.keybinds.parseKeybind(self.match);
                if (!key.modifiers.logo and !key.modifiers.alt and !key.modifiers.ctrl) return error.ShortcutNeedsAModifier;
            },
            .headphones => {},
            .screenshot, .download => {
                if (self.match.len > 0 and !std.fs.path.isAbsolute(self.match)) return error.UseAnAbsoluteFolderPath;
            },
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var organized = false;
        for (self.actions) |step| {
            const value = step.value;
            if (!valid(value)) return error.InvalidActionValue;
            if (!step.kind.editable() and value.len > 0) return error.UnexpectedActionValue;
            switch (step.kind) {
                .volume => _ = try volume(value),
                .launch => if (!desktopId(value)) {
                    _ = try arguments(arena.allocator(), env, value);
                },
                .music => if (value.len > 0 and !eq(value, "Play") and !eq(value, "Pause") and !std.fs.path.isAbsolute(value)) return error.UseAnAbsoluteFilePath,
                .audio_output => if (value.len == 0 and self.trigger != .headphones) return error.MissingOutputName,
                .dnd, .night_light => if (!eq(value, "on") and !eq(value, "off")) return error.ExpectedOnOrOff,
                .theme, .notify => if (trim(value).len == 0) return error.MissingActionValue,
                .power_profile => if (!eq(value, "balanced") and !eq(value, "performance") and !eq(value, "power-saver")) return error.InvalidProfile,
                .webp => if (self.trigger != .screenshot or organized) return error.UseScreenshotTrigger,
                .organize => {
                    if (self.trigger != .download or organized) return error.UseOneOrganizeOnDownload;
                    organized = true;
                },
                .offer_backup => if (self.trigger != .usb) return error.UseUsbTrigger,
            }
        }
    }
};

pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidWorkflowName => tr("Enter a workflow name of up to 128 bytes without outer spaces."),
        error.DuplicateWorkflowName => tr("Choose a unique workflow name."),
        error.AddAnAction => tr("Add an action before saving or running."),
        error.TooManyActions => tr("A workflow can contain up to 16 actions."),
        error.TriggerNeedsAValue => tr("Enter a value for this trigger."),
        error.InvalidCoordinates => tr("Enter latitude and longitude separated by a comma."),
        error.InvalidTimeRange => tr("Enter a time range such as 22:00-06:00."),
        error.InvalidCollection => tr("Use up to 64 bytes without outer spaces for a collection."),
        error.MissingConditionValue => tr("Enter a value for each condition."),
        error.NetworkUnavailable => tr("Could not check the current Wi-Fi network."),
        error.NoPlayer => tr("Open a music player first."),
        error.PermissionDenied, error.AccessDenied => tr("Permission denied"),
        error.FileNotFound => tr("File not found"),
        error.PathAlreadyExists => tr("The destination already exists"),
        error.InvalidTime => tr("Use 24-hour time, such as 17:30."),
        error.InvalidVolume => tr("Use a whole number from 0 to 100 for volume."),
        error.ShortcutConflict, error.DuplicateShortcut => tr("That keyboard shortcut is already taken."),
        error.InvalidKeybind, error.ShortcutNeedsAModifier => tr("Choose a shortcut with Super, Ctrl, or Alt."),
        error.UseScreenshotTrigger => tr("Choose Screenshot saved to create WebP copies."),
        error.UseUsbTrigger => tr("Choose USB drive connects to offer a backup."),
        error.UseOneOrganizeOnDownload => tr("Use one Organize action with Download finishes."),
        error.ConnectedDriveRequired, error.FileEventRequired, error.ConnectedHeadphonesRequired => tr("Enable and save this workflow, then trigger it on the desktop."),
        error.MissingOutputName => tr("Enter an output name or choose the headphone trigger."),
        error.WorkflowsChangedOnDisk => tr("Other edits were saved. Reopen RediFlow before editing."),
        error.UseAnAbsoluteFolderPath, error.UseAnAbsoluteFilePath => tr("Use a full path starting with a slash."),
        error.AudioChangeFailed => tr("Could not switch the audio output or set its volume."),
        error.PowerProfileUnavailable => tr("The system could not apply this power profile."),
        error.ActionRefused => tr("The desktop refused the action. Check its settings."),
        else => @errorName(err),
    };
}

pub fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

pub fn valid(text: []const u8) bool {
    return text.len <= 4096 and std.unicode.utf8ValidateSlice(text) and std.mem.indexOfAny(u8, text, "\x00\r\n") == null;
}

pub fn desktopId(text: []const u8) bool {
    return std.mem.endsWith(u8, text, ".desktop") and std.mem.indexOfAny(u8, text, "/ \t") == null;
}

pub fn arguments(allocator: std.mem.Allocator, env: std.process.Environ, command: []const u8) ![]const []const u8 {
    var map = try env.createMap(allocator);
    defer map.deinit();
    const argv = try config.shortcut_command.parse(allocator, command, &map);
    if (eq(std.fs.path.basename(argv[0]), "rediwm-flow") and argv.len > 1) return error.RecursiveWorkflow;
    return argv;
}

pub fn volume(text: []const u8) !u8 {
    if (text.len == 0 or std.mem.indexOfNone(u8, text, "0123456789") != null) return error.InvalidVolume;
    const value = std.fmt.parseInt(u8, text, 10) catch return error.InvalidVolume;
    if (value > 100) return error.InvalidVolume;
    return value;
}

pub fn timeOfDay(text: []const u8) !u16 {
    if (text.len != 5 or text[2] != ':' or std.mem.indexOfNone(u8, text, "0123456789:") != null) return error.InvalidTime;
    const h = std.fmt.parseInt(u16, text[0..2], 10) catch return error.InvalidTime;
    const minutes = std.fmt.parseInt(u16, text[3..5], 10) catch return error.InvalidTime;
    if (h > 23 or minutes > 59) return error.InvalidTime;
    return h * 60 + minutes;
}

pub const Location = struct { lat: f64, lon: f64 };
pub fn coordinates(text: []const u8) !Location {
    const split = std.mem.indexOfScalar(u8, text, ',') orelse return error.InvalidCoordinates;
    const lat = std.fmt.parseFloat(f64, trim(text[0..split])) catch return error.InvalidCoordinates;
    const lon = std.fmt.parseFloat(f64, trim(text[split + 1 ..])) catch return error.InvalidCoordinates;
    if (!std.math.isFinite(lat) or !std.math.isFinite(lon) or @abs(lat) > 90 or @abs(lon) > 180) return error.InvalidCoordinates;
    return .{ .lat = lat, .lon = lon };
}

pub const Book = struct {
    version: u8 = 1,
    workflows: []const Rule = &.{},

    pub fn validate(self: Book, env: std.process.Environ) !void {
        if (self.version != 1) return error.UnsupportedVersion;
        if (self.workflows.len > max_rules) return error.TooManyWorkflows;
        for (self.workflows, 0..) |rule, i| {
            try rule.validate(env);
            for (self.workflows[0..i]) |other| {
                if (rule.identifier() == other.identifier()) return error.DuplicateWorkflowName;
                if (rule.trigger == .shortcut and rule.enabled and other.trigger == .shortcut and other.enabled and
                    std.meta.eql(try config.keybinds.parseKeybind(rule.match), try config.keybinds.parseKeybind(other.match)))
                    return error.DuplicateShortcut;
            }
        }
        try self.rejectLaunchCycles(env, &.{});
    }

    // Read the same StartupWMClass aliases used by the picker only in
    // headless validation and listener startup, never on the editor thread.
    pub fn checkLaunchers(self: Book, io: std.Io, env: std.process.Environ) !void {
        for (self.workflows) |rule| {
            if (!rule.automatic() or rule.trigger != .application) continue;
            for (rule.actions) |step| {
                if (step.kind != .launch or !desktopId(step.value)) continue;
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const catalog = try @import("../start_menu/scan.zig").scanAll(arena.allocator(), io, env);
                return self.rejectLaunchCycles(env, catalog.entries);
            }
        }
    }

    // An executable name or desktop ID can identify another app trigger.
    // Reject known cycles independent of startup delay or event ordering.
    fn rejectLaunchCycles(self: Book, env: std.process.Environ, entries: []const @import("../start_menu/applications.zig").AppEntry) !void {
        var edges: [max_rules]u64 = @splat(0);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        for (self.workflows, 0..) |rule, i| {
            if (!rule.automatic() or rule.trigger != .application) continue;
            for (rule.actions) |step| {
                const target = switch (step.kind) {
                    .launch => if (desktopId(step.value))
                        step.value
                    else
                        std.fs.path.basename((try arguments(arena.allocator(), env, step.value))[0]),
                    .music => if (step.value.len == 0) "rediwm-files" else if (std.fs.path.isAbsolute(step.value)) "rediwm-player" else continue,
                    else => continue,
                };
                const desktop = step.kind == .launch and desktopId(step.value);
                const entry = if (desktop) @import("../config_runtime/default_apps.zig").find(entries, target) else null;
                const alias = if (entry) |app| app.startup_wm_class else null;
                for (self.workflows, 0..) |next, j| {
                    if (!next.automatic() or next.trigger != .application) continue;
                    const matches = if (desktop)
                        @import("../placeholder_match.zig").matchesAppId(next.match, alias, target)
                    else
                        eq(next.match, target);
                    if (matches) edges[i] |= @as(u64, 1) << @intCast(j);
                }
            }
        }
        for (0..self.workflows.len) |i| {
            const bit = @as(u64, 1) << @intCast(i);
            for (edges[0..self.workflows.len]) |*reachable| {
                if (reachable.* & bit != 0) reachable.* |= edges[i];
            }
            if (edges[i] & bit != 0) return error.RecursiveWorkflow;
        }
    }

    pub fn automatic(self: Book) bool {
        for (self.workflows) |rule| if (rule.automatic()) return true;
        return false;
    }
};

pub fn statePath(env: std.process.Environ) ![]const u8 {
    return try kit.state.path(a, env, filename) orelse error.NoStateDirectory;
}

pub fn read(io: std.Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file)) catch |err| switch (err) {
        error.FileNotFound => try a.dupe(u8, "{\"workflows\":[]}"),
        else => return err,
    };
}

pub fn openLock(io: std.Io, path: []const u8) !c_int {
    const c = kit.c;
    const parent = std.fs.path.dirname(path) orelse return error.NoStateDirectory;
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, parent, .fromMode(0o700));
    const lock_name = try std.fmt.allocPrintSentinel(a, "{s}.lock", .{path}, 0);
    defer a.free(lock_name);
    const lock = c.open(lock_name, c.O_CREAT | c.O_CLOEXEC | c.O_NOFOLLOW | c.O_RDWR, @as(c_uint, 0o600));
    if (lock < 0) return error.CannotOpenWorkflowLock;
    return lock;
}

pub const Store = struct {
    data: std.json.Parsed(Book),
    original: []u8,

    pub fn load(io: std.Io, env: std.process.Environ, path: []const u8) !Store {
        const bytes = try read(io, path);
        errdefer a.free(bytes);
        var data = try std.json.parseFromSlice(Book, a, bytes, .{});
        errdefer data.deinit();
        try data.value.validate(env);
        return .{ .data = data, .original = bytes };
    }

    pub fn deinit(self: *Store) void {
        self.data.deinit();
        a.free(self.original);
    }

    pub fn save(self: *Store, io: std.Io, env: std.process.Environ, path: []const u8, index: usize, replacement: ?Rule) !void {
        const old = self.data.value.workflows;
        if (index > old.len or (replacement == null and index == old.len)) return error.NoSuchWorkflow;
        var list: std.ArrayList(Rule) = .empty;
        defer list.deinit(a);
        try list.appendSlice(a, old[0..index]);
        if (replacement) |rule| try list.append(a, rule);
        if (index < old.len) try list.appendSlice(a, old[index + 1 ..]);
        const book: Book = .{ .workflows = list.items };
        try book.validate(env);
        const bytes = try std.json.Stringify.valueAlloc(a, book, .{ .whitespace = .indent_2 });
        errdefer a.free(bytes);
        if (bytes.len > max_file) return error.WorkflowsTooLarge;
        var data = try std.json.parseFromSlice(Book, a, bytes, .{});
        errdefer data.deinit();
        // Two open editors must never silently discard each other's edits.
        const c = kit.c;
        const lock = try openLock(io, path);
        defer _ = c.close(lock);
        if (c.flock(lock, c.LOCK_EX | c.LOCK_NB) != 0) return error.WorkflowsChangedOnDisk;
        const current = try read(io, path);
        defer a.free(current);
        if (!eq(current, self.original)) return error.WorkflowsChangedOnDisk;
        const previous = if (index < old.len) old[index] else null;
        const shortcuts = @import("shortcuts.zig");
        try shortcuts.update(io, env, previous, replacement);
        errdefer shortcuts.update(io, env, replacement, previous) catch {};
        try kit.state.write(io, path, bytes);
        self.deinit();
        self.* = .{ .data = data, .original = bytes };
    }
};

test {
    _ = @import("rules_tests.zig");
}
