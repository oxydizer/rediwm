//! Vault-backed service state, owned by the standalone daemon's worker.
//! The bus host must authenticate senders and own the local unlock UI.
const std = @import("std");
const items = @import("vault_items.zig");
const records = @import("vault_records.zig");
const sessions = @import("session_registry.zig");
const handshake = @import("session_handshake.zig");
const cipher = @import("session_cipher.zig");
const prompts = @import("prompt_request.zig");

pub const service_path = "/org/freedesktop/secrets";
pub const collection_path = service_path ++ "/collection/redi_vault";
pub const default_path = service_path ++ "/aliases/default";
pub const session_prefix = service_path ++ "/session/";
pub const prompt_prefix = service_path ++ "/prompt/";
pub const prompt_interface = "org.freedesktop.Secret.Prompt";
pub const PromptCompletion = prompts.Completion;
pub const session_interface = "org.freedesktop.Secret.Session";
pub const service_interface = "org.freedesktop.Secret.Service";
pub const item_interface = "org.freedesktop.Secret.Item";
pub const collection_interface = "org.freedesktop.Secret.Collection";
pub const introspect_interface = "org.freedesktop.DBus.Introspectable";
pub const properties_interface = "org.freedesktop.DBus.Properties";
pub const Change = union(enum) {
    created: u64,
    changed: u64,
    deleted: u64,
    label: u64,
    attributes: u64,
    locked,
    unlocked,
};

const item_prefix = collection_path ++ "/";

const service_xml =
    \\<node>
    \\<interface name="org.freedesktop.DBus.Introspectable">
    \\<method name="Introspect"><arg type="s" direction="out"/></method>
    \\</interface>
    \\<interface name="org.freedesktop.DBus.Properties">
    \\<method name="Get"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
    \\<method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method>
    \\<signal name="PropertiesChanged"><arg type="s"/><arg type="a{sv}"/><arg type="as"/></signal>
    \\</interface>
    \\<interface name="org.freedesktop.Secret.Service">
    \\<method name="ReadAlias"><arg type="s" direction="in"/><arg type="o" direction="out"/></method>
    \\<method name="SearchItems"><arg type="a{ss}" direction="in"/><arg type="ao" direction="out"/><arg type="ao" direction="out"/></method>
    \\<method name="Lock"><arg type="ao" direction="in"/><arg type="ao" direction="out"/><arg type="o" direction="out"/></method>
    \\<method name="Unlock"><arg type="ao" direction="in"/><arg type="ao" direction="out"/><arg type="o" direction="out"/></method>
    \\<method name="OpenSession"><arg type="s" direction="in"/><arg type="v" direction="in"/><arg type="v" direction="out"/><arg type="o" direction="out"/></method>
    \\<method name="GetSecrets"><arg type="ao" direction="in"/><arg type="o" direction="in"/><arg type="a{o(oayays)}" direction="out"/></method>
    \\<property name="Collections" type="ao" access="read"/>
    \\</interface>
    \\</node>
;

const collection_xml =
    \\<node>
    \\<interface name="org.freedesktop.DBus.Introspectable">
    \\<method name="Introspect"><arg type="s" direction="out"/></method>
    \\</interface>
    \\<interface name="org.freedesktop.DBus.Properties">
    \\<method name="Get"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
    \\<method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method>
    \\<signal name="PropertiesChanged"><arg type="s"/><arg type="a{sv}"/><arg type="as"/></signal>
    \\</interface>
    \\<interface name="org.freedesktop.Secret.Collection">
    \\<method name="SearchItems"><arg type="a{ss}" direction="in"/><arg type="ao" direction="out"/></method>
    \\<method name="CreateItem"><arg type="a{sv}" direction="in"/><arg type="(oayays)" direction="in"/><arg type="b" direction="in"/><arg type="o" direction="out"/><arg type="o" direction="out"/></method>
    \\<property name="Label" type="s" access="read"/>
    \\<property name="Locked" type="b" access="read"/>
    \\<property name="Items" type="ao" access="read"/>
    \\<property name="Created" type="t" access="read"/>
    \\<property name="Modified" type="t" access="read"/>
    \\<signal name="ItemCreated"><arg type="o"/></signal>
    \\<signal name="ItemChanged"><arg type="o"/></signal>
    \\<signal name="ItemDeleted"><arg type="o"/></signal>
    \\</interface>
    \\</node>
;

const item_xml =
    \\<node>
    \\<interface name="org.freedesktop.DBus.Introspectable">
    \\<method name="Introspect"><arg type="s" direction="out"/></method>
    \\</interface>
    \\<interface name="org.freedesktop.DBus.Properties">
    \\<method name="Get"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
    \\<method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method>
    \\<signal name="PropertiesChanged"><arg type="s"/><arg type="a{sv}"/><arg type="as"/></signal>
    \\<method name="Set"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/></method>
    \\</interface>
    \\<interface name="org.freedesktop.Secret.Item">
    \\<method name="GetSecret"><arg type="o" direction="in"/><arg type="(oayays)" direction="out"/></method>
    \\<method name="SetSecret"><arg type="(oayays)" direction="in"/></method>
    \\<method name="Delete"><arg type="o" direction="out"/></method>
    \\<property name="Label" type="s" access="readwrite"/>
    \\<property name="Attributes" type="a{ss}" access="readwrite"/>
    \\<property name="Locked" type="b" access="read"/>
    \\<property name="Created" type="t" access="read"/>
    \\<property name="Modified" type="t" access="read"/>
    \\</interface>
    \\</node>
;

const session_xml =
    \\<node>
    \\<interface name="org.freedesktop.DBus.Introspectable">
    \\<method name="Introspect"><arg type="s" direction="out"/></method>
    \\</interface>
    \\<interface name="org.freedesktop.Secret.Session">
    \\<method name="Close"></method>
    \\</interface>
    \\</node>
;

const prompt_xml =
    \\<node>
    \\<interface name="org.freedesktop.DBus.Introspectable">
    \\<method name="Introspect"><arg type="s" direction="out"/></method>
    \\</interface>
    \\<interface name="org.freedesktop.Secret.Prompt">
    \\<method name="Prompt"><arg type="s" direction="in"/></method>
    \\<method name="Dismiss"></method>
    \\<signal name="Completed"><arg type="b"/><arg type="v"/></signal>
    \\</interface>
    \\</node>
;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn StateType(comptime wire: type) type {
    return struct {
        const State = @This();
        store: items.ItemStore,
        sessions: sessions.Registry(wire) = .{},
        // Preserve the stricter offline fixture policy. Negotiating a transport
        // key never authorizes access to locked records.
        negotiate_locked: bool = false,
        change: ?Change = null,
        prompts: prompts.Registry(wire) = .{},
        prompt_to_start: ?u64 = null,
        prompt_completion: ?prompts.Completion = null,

        pub fn init(dir: std.Io.Dir, io: std.Io, allocator: std.mem.Allocator) !State {
            return .{ .store = try items.ItemStore.init(dir, io, allocator) };
        }

        pub fn deinit(self: *State) void {
            self.sessions.clear();
            self.store.deinit();
            self.* = undefined;
        }

        pub fn isLocked(self: *const State) bool {
            return self.store.vault.isLocked();
        }

        /// Only the trusted local prompt may call these. They are NOT
        /// exported as D-Bus methods, and unlock never creates a new vault.
        pub fn initialize(self: *State, password: []const u8) !void {
            try self.store.initialize(password);
        }

        pub fn unlock(self: *State, password: []const u8) !void {
            try self.store.unlock(password);
        }

        pub fn lock(self: *State) void {
            self.sessions.clear();
            if (self.prompts.cancel()) |completion| self.prompt_completion = completion;
            self.store.lock();
        }

        /// Trusted lifecycle boundary. A previously queued start, success
        /// completion, or change may not survive a lock/stop transition.
        /// The adapter reconciles routes and retires its child before any
        /// new public dispatch. No lifecycle event can unlock the store.
        pub fn retireForLifecycle(self: *State) void {
            const was_locked = self.isLocked();
            self.prompt_to_start = null;
            self.prompt_completion = null;
            self.change = null;
            self.lock();
            if (!was_locked) self.change = .locked;
        }

        pub fn retire(self: *State, owner: []const u8) void {
            self.sessions.retire(owner);
            self.prompts.retire(owner);
        }

        fn collection(path: []const u8) bool {
            return eq(path, collection_path) or eq(path, default_path);
        }

        fn paths(out: *wire.Writer, ids: []const u64) !void {
            const array = try out.beginArray(4);
            for (ids) |id| {
                var buf: [128]u8 = undefined;
                try out.objectPath(try std.fmt.bufPrint(&buf, "{s}{d}", .{ item_prefix, id }));
            }
            try out.endArray(array);
        }

        fn match(self: *const State, reader: *wire.Reader, out: *wire.Writer) !void {
            var entries = try reader.array(8);
            var attrs: [records.max_attrs]records.Attribute = undefined;
            var n: usize = 0;
            while (entries.offset < entries.bytes.len) {
                if (n == attrs.len) return error.LimitExceeded;
                try entries.alignTo(8);
                attrs[n] = .{ .name = try entries.string(), .value = try entries.string() };
                n += 1;
            }
            try entries.done();
            try reader.done();
            try records.validateAttributes(attrs[0..n]);
            var ids: [records.max_records]u64 = undefined;
            // All attributes are encrypted at rest. Never return a misleading
            // empty match or cache item IDs/attributes while the vault is locked.
            try paths(out, try self.store.find(attrs[0..n], &ids));
        }

        fn property(self: *const State, path: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            const iface = try reader.string();
            const name = try reader.string();
            try reader.done();
            try self.propertyValue(path, iface, name, out);
        }

        fn propertyValue(self: *const State, path: []const u8, iface: []const u8, name: []const u8, out: *wire.Writer) !void {
            if (eq(path, service_path) and eq(iface, service_interface) and eq(name, "Collections")) {
                try out.variant("ao");
                const array = try out.beginArray(4);
                try out.objectPath(collection_path);
                try out.endArray(array);
                return;
            }
            if (!collection(path) or !eq(iface, collection_interface)) return error.UnknownProperty;
            if (eq(name, "Locked")) {
                try out.variant("b");
                try out.boolean(self.isLocked());
            } else if (eq(name, "Label")) {
                try out.variant("s");
                try out.string("RediWM");
            } else if (eq(name, "Created") or eq(name, "Modified")) {
                const dates = try self.store.collectionDates();
                try out.variant("t");
                try out.uint64(if (eq(name, "Created")) dates.created else dates.modified);
            } else if (eq(name, "Items")) {
                var ids: [records.max_records]u64 = undefined;
                const found = try self.store.find(&.{}, &ids);
                try out.variant("ao");
                try paths(out, found);
            } else return error.UnknownProperty;
        }

        fn getAll(self: *const State, path: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            const iface = try reader.string();
            try reader.done();
            const names: []const []const u8 = if (eq(path, service_path) and eq(iface, service_interface))
                &.{"Collections"}
            else if (collection(path) and eq(iface, collection_interface))
                if (self.isLocked()) &.{ "Label", "Locked" } else &.{ "Label", "Locked", "Items", "Created", "Modified" }
            else
                return error.UnknownProperty;
            const array = try out.beginArray(8);
            for (names) |name| {
                try out.alignTo(8);
                try out.string(name);
                try self.propertyValue(path, iface, name, out);
            }
            try out.endArray(array);
        }

        fn introspect(self: *State, owner: []const u8, path: []const u8, out: *wire.Writer) !void {
            const xml = if (eq(path, service_path))
                service_xml
            else if (collection(path))
                collection_xml
            else if (std.mem.startsWith(u8, path, item_prefix)) blk: {
                _ = try self.store.get(try itemId(path));
                break :blk item_xml;
            } else if (std.mem.startsWith(u8, path, session_prefix)) blk: {
                _ = try self.sessions.lookup(owner, try sessionId(path));
                break :blk session_xml;
            } else if (std.mem.startsWith(u8, path, prompt_prefix)) blk: {
                _ = try self.prompts.check(owner, try promptId(path));
                break :blk prompt_xml;
            } else return error.UnknownMethod;
            try out.string(xml);
        }

        fn lockObjects(self: *State, reader: *wire.Reader, out: *wire.Writer) !void {
            var objects = try reader.array(4);
            var wanted = false;
            var count: usize = 0;
            while (objects.offset < objects.bytes.len) {
                count += 1;
                if (count > records.max_records) return error.LimitExceeded;
                if (!collection(try objects.objectPath())) return error.InvalidArguments;
                wanted = true;
            }
            try objects.done();
            try reader.done();
            // Fully validate and prepare the reply before changing state.
            const array = try out.beginArray(4);
            if (wanted) try out.objectPath(collection_path);
            try out.endArray(array);
            try out.objectPath("/");
            if (wanted) {
                const was_locked = self.isLocked();
                self.lock();
                if (!was_locked) self.change = .locked;
            }
        }

        pub fn promptPath(buf: []u8, id: u64) ![]const u8 {
            return std.fmt.bufPrint(buf, "{s}{d}", .{ prompt_prefix, id });
        }

        fn promptId(path: []const u8) !u64 {
            if (!std.mem.startsWith(u8, path, prompt_prefix)) return error.NoPrompt;
            const suffix = path[prompt_prefix.len..];
            if (suffix.len == 0 or suffix[0] == '0') return error.NoPrompt;
            for (suffix) |char| if (!std.ascii.isDigit(char)) return error.NoPrompt;
            return std.fmt.parseInt(u64, suffix, 10) catch error.NoPrompt;
        }

        fn unlockObjects(self: *State, owner: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            var objects = try reader.array(4);
            var wanted = false;
            var count: usize = 0;
            while (objects.offset < objects.bytes.len) {
                count += 1;
                if (count > records.max_records) return error.LimitExceeded;
                if (!collection(try objects.objectPath())) return error.InvalidArguments;
                wanted = true;
            }
            try objects.done();
            try reader.done();
            const array = try out.beginArray(4);
            if (wanted and !self.isLocked()) try out.objectPath(collection_path);
            try out.endArray(array);
            if (!wanted or !self.isLocked()) {
                try out.objectPath("/");
                return;
            }
            const id = try self.prompts.prospective(owner);
            var buf: [128]u8 = undefined;
            try out.objectPath(try promptPath(&buf, id));
            const offered = try self.prompts.offer(owner);
            std.debug.assert(offered == id);
        }

        /// Only a trusted local worker may report its result. Success
        /// requires the authenticated store to be unlocked already.
        pub fn completeLocalPrompt(self: *State, id: u64, accepted: bool) !void {
            if (accepted and self.isLocked()) return error.VaultLocked;
            self.prompt_completion = try self.prompts.complete(id, accepted);
            if (accepted) self.change = .unlocked;
        }

        pub fn expirePrompt(self: *State) void {
            if (self.prompts.cancel()) |completion| self.prompt_completion = completion;
        }

        pub fn encodePromptCompletion(completion: prompts.Completion, out: *wire.Writer) !void {
            try out.boolean(completion.dismissed);
            try out.variant("ao");
            const array = try out.beginArray(4);
            if (!completion.dismissed) try out.objectPath(collection_path);
            try out.endArray(array);
        }

        pub fn sessionPath(buf: []u8, id: u64) ![]const u8 {
            return std.fmt.bufPrint(buf, "{s}{d}", .{ session_prefix, id });
        }

        fn sessionId(path: []const u8) !u64 {
            if (!std.mem.startsWith(u8, path, session_prefix)) return error.NoSession;
            const suffix = path[session_prefix.len..];
            if (suffix.len == 0 or suffix[0] == '0') return error.NoSession;
            for (suffix) |c| if (!std.ascii.isDigit(c)) return error.NoSession;
            return std.fmt.parseInt(u64, suffix, 10) catch error.NoSession;
        }

        fn openSession(self: *State, owner: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            const algorithm = try reader.string();
            if (!eq(algorithm, handshake.algorithm)) return error.NotSupported;
            if (!eq(try reader.variant(), "ay")) return error.InvalidArguments;
            var bytes = try reader.array(1);
            const peer = try bytes.take(bytes.bytes.len - bytes.offset);
            try bytes.done();
            try reader.done();
            if (peer.len == 0 or peer.len > handshake.public_size) return error.InvalidArguments;
            if (self.isLocked() and !self.negotiate_locked) return error.VaultLocked;
            // Admission and reply construction precede publication. The worker
            // is single-threaded, so the prospective ID cannot change.
            const id = try self.sessions.prospectiveId(owner);
            var negotiated = try handshake.negotiate(peer);
            defer negotiated.deinit();
            try out.variant("ay");
            const array = try out.beginArray(1);
            try out.raw(&negotiated.public);
            try out.endArray(array);
            var buf: [128]u8 = undefined;
            try out.objectPath(try sessionPath(&buf, id));
            const inserted = try self.sessions.insert(owner, negotiated.key);
            std.debug.assert(inserted == id);
        }

        const max_items_per_reply = 32;

        pub fn itemPath(buf: []u8, id: u64) ![]const u8 {
            return std.fmt.bufPrint(buf, "{s}{d}", .{ item_prefix, id });
        }

        pub fn activeItems(self: *const State, ids: *[records.max_records]u64) ![]const u64 {
            if (self.isLocked()) return ids[0..0];
            return self.store.find(&.{}, ids);
        }

        fn itemId(path: []const u8) !u64 {
            if (!std.mem.startsWith(u8, path, item_prefix)) return error.InvalidArguments;
            const suffix = path[item_prefix.len..];
            if (suffix.len == 0 or suffix[0] == '0') return error.InvalidArguments;
            for (suffix) |c| if (!std.ascii.isDigit(c)) return error.InvalidArguments;
            return std.fmt.parseInt(u64, suffix, 10) catch error.InvalidArguments;
        }

        fn writeBytes(out: *wire.Writer, bytes: []const u8) !void {
            const array = try out.beginArray(1);
            try out.raw(bytes);
            try out.endArray(array);
        }

        fn writeSecret(out: *wire.Writer, path: []const u8, key: *const [sessions.key_size]u8, record: records.RecordView) !void {
            var encrypted = try cipher.encrypt(out.allocator, key, record.value);
            defer encrypted.deinit();
            try out.alignTo(8);
            try out.objectPath(path);
            try writeBytes(out, &encrypted.iv);
            try writeBytes(out, encrypted.bytes);
            try out.string(record.content_type);
        }

        fn itemProperty(self: *const State, id: u64, reader: *wire.Reader, out: *wire.Writer) !void {
            if (!eq(try reader.string(), item_interface)) return error.UnknownProperty;
            const name = try reader.string();
            try reader.done();
            const record = try self.store.get(id);
            try itemValue(record, name, out);
        }

        fn itemValue(record: records.RecordView, name: []const u8, out: *wire.Writer) !void {
            if (eq(name, "Label")) {
                try out.variant("s");
                try out.string(record.label);
            } else if (eq(name, "Attributes")) {
                try out.variant("a{ss}");
                const arr = try out.beginArray(8);
                for (record.attributes()) |attr| {
                    try out.alignTo(8);
                    try out.string(attr.name);
                    try out.string(attr.value);
                }
                try out.endArray(arr);
            } else if (eq(name, "Created") or eq(name, "Modified")) {
                try out.variant("t");
                try out.uint64(if (eq(name, "Created")) record.created else record.modified);
            } else if (eq(name, "Locked")) {
                try out.variant("b");
                try out.boolean(false);
            } else return error.UnknownProperty;
        }

        fn itemGetAll(self: *const State, id: u64, reader: *wire.Reader, out: *wire.Writer) !void {
            if (!eq(try reader.string(), item_interface)) return error.UnknownProperty;
            try reader.done();
            const record = try self.store.get(id);
            const array = try out.beginArray(8);
            for ([_][]const u8{ "Label", "Attributes", "Locked", "Created", "Modified" }) |name| {
                try out.alignTo(8);
                try out.string(name);
                try itemValue(record, name, out);
            }
            try out.endArray(array);
        }

        fn setItemProperty(self: *State, id: u64, reader: *wire.Reader) !void {
            const initially_locked = self.isLocked();
            errdefer if (!initially_locked and self.isLocked()) self.sessions.clear();
            if (!eq(try reader.string(), item_interface)) return error.UnknownProperty;
            const name = try reader.string();
            if (eq(name, "Locked") or eq(name, "Created") or eq(name, "Modified")) return error.PropertyReadOnly;
            const variant = try reader.variant();
            const record = try self.store.get(id);
            var item: items.Item = .{
                .label = record.label,
                .attributes = record.attributes(),
                .content_type = record.content_type,
                .value = record.value,
            };
            var attrs: [records.max_attrs]records.Attribute = undefined;
            const change: Change = if (eq(name, "Label")) blk: {
                if (!eq(variant, "s")) return error.InvalidArguments;
                item.label = try reader.string();
                break :blk .{ .label = id };
            } else if (eq(name, "Attributes")) blk: {
                if (!eq(variant, "a{ss}")) return error.InvalidArguments;
                var entries = try reader.array(8);
                var n: usize = 0;
                while (entries.offset < entries.bytes.len) {
                    if (n == attrs.len) return error.LimitExceeded;
                    try entries.alignTo(8);
                    attrs[n] = .{ .name = try entries.string(), .value = try entries.string() };
                    n += 1;
                }
                try entries.done();
                item.attributes = attrs[0..n];
                try records.validateAttributes(item.attributes);
                break :blk .{ .attributes = id };
            } else return error.UnknownProperty;
            try reader.done();
            // Only publish after the authenticated replacement is durable.
            try self.store.replace(id, item);
            self.change = change;
        }

        fn getSecret(self: *State, owner: []const u8, id: u64, reader: *wire.Reader, out: *wire.Writer) !void {
            const path = try reader.objectPath();
            try reader.done();
            const key = try self.sessions.lookup(owner, try sessionId(path));
            const record = try self.store.get(id);
            try writeSecret(out, path, key, record);
        }

        fn setSecret(self: *State, owner: []const u8, id: u64, reader: *wire.Reader) !void {
            const initially_locked = self.isLocked();
            errdefer if (!initially_locked and self.isLocked()) self.sessions.clear();
            try reader.alignTo(8);
            const session_path = try reader.objectPath();
            const iv = try readBytes(reader);
            const ciphertext = try readBytes(reader);
            const content_type = try reader.string();
            try reader.done();
            const key = try self.sessions.lookup(owner, try sessionId(session_path));
            const record = try self.store.get(id);
            var plaintext = try cipher.decrypt(key, iv, ciphertext);
            defer plaintext.deinit();
            try self.store.replace(id, .{
                .label = record.label,
                .attributes = record.attributes(),
                .content_type = content_type,
                .value = plaintext.value(),
            });
            self.change = .{ .changed = id };
        }

        fn deleteItem(self: *State, id: u64, reader: *wire.Reader, out: *wire.Writer) !void {
            const initially_locked = self.isLocked();
            errdefer if (!initially_locked and self.isLocked()) self.sessions.clear();
            try reader.done();
            // Delete and Properties.Set are sessionless. The private user bus
            // is the trust boundary. get() still requires an unlocked vault.
            _ = try self.store.get(id);
            try out.objectPath("/");
            try self.store.delete(id);
            self.change = .{ .deleted = id };
        }

        /// Require a caller-owned encrypted transfer for every secret read.
        fn getSecrets(self: *State, owner: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            var objects = try reader.array(4);
            var ids: [max_items_per_reply]u64 = undefined;
            var count: usize = 0;
            while (objects.offset < objects.bytes.len) {
                if (count == ids.len) return error.LimitExceeded;
                const id = try itemId(try objects.objectPath());
                if (std.mem.indexOfScalar(u64, ids[0..count], id) != null) return error.InvalidArguments;
                ids[count] = id;
                count += 1;
            }
            try objects.done();
            const path = try reader.objectPath();
            try reader.done();
            // Check ownership before accessing any item metadata or content.
            const key = try self.sessions.lookup(owner, try sessionId(path));
            if (self.isLocked()) return error.VaultLocked;

            const map = try out.beginArray(8);
            for (ids[0..count]) |id| {
                const record = self.store.get(id) catch |err| switch (err) {
                    error.NoSuchItem => continue,
                    else => return err,
                };
                var item_path: [128]u8 = undefined;
                try out.alignTo(8);
                try out.objectPath(try itemPath(&item_path, id));
                try writeSecret(out, path, key, record);
            }
            try out.endArray(map);
        }

        fn readBytes(reader: *wire.Reader) ![]const u8 {
            var arr = try reader.array(1);
            const result = try arr.take(arr.bytes.len - arr.offset);
            try arr.done();
            return result;
        }

        /// The legacy encrypted transfer is not an authentication mechanism.
        fn createItem(self: *State, owner: []const u8, reader: *wire.Reader, out: *wire.Writer) !void {
            // A stale or uncertain storage commit can lock the vault. Retire
            // the transport keys as part of that same failure.
            const initially_locked = self.isLocked();
            errdefer if (!initially_locked and self.isLocked()) self.sessions.clear();
            var properties = try reader.array(8);
            var label: ?[]const u8 = null;
            var attrs: [records.max_attrs]records.Attribute = undefined;
            var attr_count: ?usize = null;
            while (properties.offset < properties.bytes.len) {
                try properties.alignTo(8);
                const property_name = try properties.string();
                const variant = try properties.variant();
                if (eq(property_name, "org.freedesktop.Secret.Item.Label")) {
                    if (label != null or !eq(variant, "s")) return error.InvalidArguments;
                    label = try properties.string();
                } else if (eq(property_name, "org.freedesktop.Secret.Item.Attributes")) {
                    if (attr_count != null or !eq(variant, "a{ss}")) return error.InvalidArguments;
                    var entries = try properties.array(8);
                    var n: usize = 0;
                    while (entries.offset < entries.bytes.len) {
                        if (n == attrs.len) return error.LimitExceeded;
                        try entries.alignTo(8);
                        attrs[n] = .{ .name = try entries.string(), .value = try entries.string() };
                        n += 1;
                    }
                    try entries.done();
                    attr_count = n;
                } else return error.InvalidArguments;
            }
            try properties.done();
            const item_label = label orelse return error.InvalidArguments;
            const attributes = attrs[0 .. attr_count orelse return error.InvalidArguments];
            try records.validateAttributes(attributes);
            try reader.alignTo(8);
            const session_path = try reader.objectPath();
            const iv = try readBytes(reader);
            const ciphertext = try readBytes(reader);
            const content_type = try reader.string();
            const replace = try reader.boolean();
            try reader.done();

            // No vault lookup, decryption or writes for a foreign session.
            const key = try self.sessions.lookup(owner, try sessionId(session_path));
            if (self.isLocked()) return error.VaultLocked;
            var plaintext = try cipher.decrypt(key, iv, ciphertext);
            defer plaintext.deinit();
            const existing = if (replace) try self.store.exactReplacement(attributes) else null;
            const id = existing orelse try self.store.prospectiveId();
            // Allocate and encode the success response before durable mutation.
            var path_buf: [128]u8 = undefined;
            try out.objectPath(try std.fmt.bufPrint(&path_buf, "{s}{d}", .{ item_prefix, id }));
            try out.objectPath("/");
            const item: items.Item = .{
                .label = item_label,
                .content_type = content_type,
                .value = plaintext.value(),
                .attributes = attributes,
            };
            if (existing) |target| {
                try self.store.replace(target, item);
                self.change = .{ .changed = target };
            } else {
                const created = try self.store.create(item);
                std.debug.assert(created == id);
                self.change = .{ .created = id };
            }
        }

        /// A fresh reply writer is required. Discard it on any error.
        pub fn handle(self: *State, request: wire.Message, out: *wire.Writer) ![]const u8 {
            self.change = null;
            self.prompt_to_start = null;
            self.prompt_completion = null;
            const owner = request.headers.sender orelse return error.InvalidArguments;
            if (request.kind != .method_call or !wire.validUniqueName(owner)) return error.InvalidArguments;
            const path = request.headers.path orelse return error.InvalidArguments;
            const iface = request.headers.interface orelse return error.InvalidArguments;
            const member = request.headers.member orelse return error.InvalidArguments;
            const sig = request.headers.signature;
            var reader = request.body;

            if (eq(iface, introspect_interface) and eq(member, "Introspect")) {
                if (sig.len != 0) return error.InvalidArguments;
                try reader.done();
                try self.introspect(owner, path, out);
                return "s";
            }
            if ((eq(path, service_path) or collection(path)) and eq(iface, properties_interface) and eq(member, "GetAll")) {
                if (!eq(sig, "s")) return error.InvalidArguments;
                try self.getAll(path, &reader, out);
                return "a{sv}";
            }
            if ((eq(path, service_path) or collection(path)) and eq(iface, properties_interface) and eq(member, "Get")) {
                if (!eq(sig, "ss")) return error.InvalidArguments;
                try self.property(path, &reader, out);
                return "v";
            }
            if (eq(path, service_path) and eq(iface, service_interface)) {
                if (eq(member, "ReadAlias")) {
                    if (!eq(sig, "s")) return error.InvalidArguments;
                    const alias = try reader.string();
                    try reader.done();
                    try out.objectPath(if (eq(alias, "default")) collection_path else "/");
                    return "o";
                }
                if (eq(member, "SearchItems")) {
                    if (!eq(sig, "a{ss}")) return error.InvalidArguments;
                    try self.match(&reader, out);
                    try paths(out, &.{});
                    return "aoao";
                }
                if (eq(member, "Lock")) {
                    if (!eq(sig, "ao")) return error.InvalidArguments;
                    try self.lockObjects(&reader, out);
                    return "aoo";
                }
                if (eq(member, "OpenSession")) {
                    if (!eq(sig, "sv")) return error.InvalidArguments;
                    try self.openSession(owner, &reader, out);
                    return "vo";
                }
                if (eq(member, "GetSecrets")) {
                    if (!eq(sig, "aoo")) return error.InvalidArguments;
                    try self.getSecrets(owner, &reader, out);
                    return "a{o(oayays)}";
                }
                if (eq(member, "Unlock")) {
                    if (!eq(sig, "ao")) return error.InvalidArguments;
                    try self.unlockObjects(owner, &reader, out);
                    return "aoo";
                }
                if (eq(member, "CreateCollection") or eq(member, "SetAlias"))
                    return error.NotSupported;
            }
            if (collection(path) and eq(iface, collection_interface)) {
                if (eq(member, "SearchItems")) {
                    if (!eq(sig, "a{ss}")) return error.InvalidArguments;
                    try self.match(&reader, out);
                    return "ao";
                }
                if (eq(member, "CreateItem")) {
                    if (!eq(sig, "a{sv}(oayays)b")) return error.InvalidArguments;
                    try self.createItem(owner, &reader, out);
                    return "oo";
                }
                if (eq(member, "Delete")) return error.NotSupported;
            }
            if (std.mem.startsWith(u8, path, item_prefix)) {
                const id = try itemId(path);
                if (eq(iface, properties_interface) and eq(member, "Get")) {
                    if (!eq(sig, "ss")) return error.InvalidArguments;
                    try self.itemProperty(id, &reader, out);
                    return "v";
                }
                if (eq(iface, properties_interface) and eq(member, "GetAll")) {
                    if (!eq(sig, "s")) return error.InvalidArguments;
                    try self.itemGetAll(id, &reader, out);
                    return "a{sv}";
                }
                if (eq(iface, properties_interface) and eq(member, "Set")) {
                    if (!eq(sig, "ssv")) return error.InvalidArguments;
                    try self.setItemProperty(id, &reader);
                    return "";
                }
                if (eq(iface, item_interface)) {
                    if (eq(member, "GetSecret")) {
                        if (!eq(sig, "o")) return error.InvalidArguments;
                        try self.getSecret(owner, id, &reader, out);
                        return "(oayays)";
                    }
                    if (eq(member, "SetSecret")) {
                        if (!eq(sig, "(oayays)")) return error.InvalidArguments;
                        try self.setSecret(owner, id, &reader);
                        return "";
                    }
                    if (eq(member, "Delete")) {
                        if (sig.len != 0) return error.InvalidArguments;
                        try self.deleteItem(id, &reader, out);
                        return "o";
                    }
                }
            }
            if (std.mem.startsWith(u8, path, prompt_prefix) and eq(iface, prompt_interface)) {
                const id = try promptId(path);
                if (eq(member, "Prompt")) {
                    if (!eq(sig, "s")) return error.InvalidArguments;
                    const window = try reader.string();
                    try reader.done();
                    if (window.len > 256) return error.InvalidArguments;
                    // A caller-supplied window identifier is not consent.
                    try self.prompts.start(owner, id);
                    self.prompt_to_start = id;
                    return "";
                }
                if (eq(member, "Dismiss")) {
                    if (sig.len != 0) return error.InvalidArguments;
                    try reader.done();
                    self.prompt_completion = try self.prompts.dismiss(owner, id);
                    return "";
                }
            }
            if (std.mem.startsWith(u8, path, session_prefix) and eq(iface, session_interface) and eq(member, "Close")) {
                if (sig.len != 0) return error.InvalidArguments;
                try reader.done();
                try self.sessions.close(owner, try sessionId(path));
                return "";
            }
            return error.UnknownMethod;
        }
    };
}
