//! Wire format of the Files endpoint (architecture §13): newline-delimited
//! JSON, one request or response object per line, as in the deferred IPC
//! contract (§2, §3, §11). Parsing and formatting only; no sockets here, so
//! the rules can be tested on their own.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const version = 1;
/// The longest response line a launcher reads (`claim`), newline excluded.
pub const max_line = 16 * 1024;
/// The longest request line a connection accepts, newline excluded: a
/// `SubmitJob` with `max_sources` long paths. A longer one closes the
/// connection: framing cannot be trusted past it. The buffer grows to it on
/// demand (`RequestLines`).
pub const max_request_line = 256 * 1024;
/// Sources in one `SubmitJob`. A client splits a larger selection.
pub const max_sources = 1024;
/// A client's own name for a job (`SubmitJob` `tag`).
pub const max_tag = @import("io_job_table.zig").client_tag_capacity;
/// A path in a request: what the kernel accepts, and no more.
pub const max_path = 4096;
/// Activation tokens are short; this bounds a hostile one.
pub const max_token = 256;
/// Request ids are the client's own correlation strings.
pub const max_id = 128;

pub const ErrorCode = enum {
    INVALID_REQUEST,
    UNSUPPORTED_VERSION,
    UNKNOWN_COMMAND,
    INVALID_ARGUMENT,
    JOB_NOT_FOUND,
    INVALID_STATE,
    RESOURCE_LIMIT,
    SERVICE_BUSY,
    INTERNAL_ERROR,
    UNSUPPORTED_OPERATION,
    /// The caller may not change files through Files (a sandboxed app).
    NOT_ALLOWED,
};

/// What `SubmitJob` can do. `Hello` lists them; a new one is an addition
/// there, not a new protocol version.
pub const Operation = enum { copy, move, duplicate, trash, delete };

pub const ConflictPolicy = @import("io_service_commands.zig").ConflictPolicy;
const io_job_results = @import("io_job_results.zig");

/// `SubmitJob`, checked: absolute paths without NUL, at most `max_path`;
/// 1 to `max_sources` sources, none repeated; `destination` for copy and
/// move only, and not among the sources; duplicate's sources in one folder.
/// The filesystem is the planner's to check, never the endpoint's.
pub const Submit = struct {
    operation: Operation,
    sources: []const []const u8,
    destination: ?[]const u8 = null,
    mount_id: ?u64 = null,
    conflicts: ConflictPolicy = .ask,
    desktop_notification: bool = false,
    tag: ?[]const u8 = null,
    /// The submitter's XDG activation token (for the user action that caused
    /// the job): a conflict window opened for it is raised with it.
    activation_token: ?[]const u8 = null,
};

/// Which jobs a subscription follows.
pub const Scope = enum {
    /// Every job: the Transfers panel.
    all,
    /// The jobs this connection submitted.
    own,
};

/// `OpenWindow`: a launch of Files handed to the running process.
pub const OpenWindow = struct {
    /// The folder to show: absolute.
    path: []const u8,
    /// A file in it to select, absolute.
    select: ?[]const u8 = null,
    /// Bounded selections in the same folder, for ShowItems with multiple URIs.
    select_many: ?[]const []const u8 = null,
    /// The launcher's XDG activation token, so the new window may take focus.
    activation_token: ?[]const u8 = null,
    /// A job whose window to raise (its conflict asks there); a new window
    /// at `path` when that window has closed.
    job_id: ?u64 = null,
    /// A torrent to open: a `.torrent` file (absolute), shown as a folder,
    /// or a magnet link, which asks where it goes.
    torrent: ?[]const u8 = null,
};

pub const Control = @import("io_service_external.zig").Control;
pub const TorrentControlKind = @import("io_service.zig").TorrentControlKind;

pub const Request = union(enum) {
    /// What this Files supports and its limits.
    hello,
    open_window: OpenWindow,
    /// A snapshot of the jobs in scope, then each change.
    subscribe: Scope,
    submit: Submit,
    /// `PauseJob`, `ResumeJob`, `CancelJob`.
    control: struct { control: Control, job_id: u64 },
    /// Explicit torrent deletion operations.
    torrent_control: struct { control: TorrentControlKind, job_id: u64 },
};

const JobParams = struct { job_id: u64 };

const commands = [_]struct { name: []const u8, control: ?Control }{
    .{ .name = "PauseJob", .control = .pause },
    .{ .name = "ResumeJob", .control = .@"resume" },
    .{ .name = "CancelJob", .control = .cancel },
};

const torrent_commands = [_]struct {
    name: []const u8,
    control: TorrentControlKind,
}{
    .{ .name = "MoveTorrentToTrash", .control = .move_to_trash },
    .{ .name = "DeleteTorrentPermanently", .control = .delete_permanently },
};

/// A parsed request line. `id` and the request's strings point into the
/// parse arena; `deinit` frees them.
pub const Parsed = struct {
    id: []const u8,
    request: Request,
    arena: *std.heap.ArenaAllocator,

    pub fn deinit(self: *Parsed) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
    }
};

/// A line that is not a valid request: the error to answer with, and the
/// request id when it could be read (empty otherwise).
pub const Rejection = struct {
    code: ErrorCode,
    message: []const u8,
    id_buf: [max_id]u8 = undefined,
    id_len: usize = 0,

    pub fn id(self: *const Rejection) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

pub const ParseResult = union(enum) {
    request: Parsed,
    rejected: Rejection,
};

const Envelope = struct {
    version: u32,
    id: []const u8,
    command: []const u8,
    params: std.json.Value = .null,
};

/// Parses one line (without its newline). Never fails on input: a bad line
/// becomes a rejection to answer.
pub fn parse(allocator: Allocator, line: []const u8) error{OutOfMemory}!ParseResult {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(allocator);
    var keep = false;
    defer if (!keep) {
        arena.deinit();
        allocator.destroy(arena);
    };
    const a = arena.allocator();

    const envelope = std.json.parseFromSliceLeaky(Envelope, a, line, .{ .ignore_unknown_fields = true }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .rejected = .{ .code = .INVALID_REQUEST, .message = "Not a request object" } };
    };
    var rejection: Rejection = .{ .code = .INVALID_REQUEST, .message = "" };
    if (envelope.id.len == 0 or envelope.id.len > max_id) {
        rejection.message = "Missing or overlong request id";
        return .{ .rejected = rejection };
    }
    @memcpy(rejection.id_buf[0..envelope.id.len], envelope.id);
    rejection.id_len = envelope.id.len;
    if (envelope.version != version) {
        rejection.code = .UNSUPPORTED_VERSION;
        rejection.message = "Unsupported protocol version";
        return .{ .rejected = rejection };
    }
    if (std.mem.eql(u8, envelope.command, "Hello")) {
        keep = true;
        return .{ .request = .{ .id = envelope.id, .request = .hello, .arena = arena } };
    }
    if (std.mem.eql(u8, envelope.command, "Subscribe")) {
        const SubscribeParams = struct { scope: Scope = .all };
        const params = if (envelope.params == .null) SubscribeParams{} else std.json.parseFromValueLeaky(SubscribeParams, a, envelope.params, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            rejection.code = .INVALID_ARGUMENT;
            rejection.message = "scope is \"all\" or \"own\"";
            return .{ .rejected = rejection };
        };
        keep = true;
        return .{ .request = .{ .id = envelope.id, .request = .{ .subscribe = params.scope }, .arena = arena } };
    }
    const mounted_copy = std.mem.eql(u8, envelope.command, "SubmitMountedCopy");
    if (mounted_copy or std.mem.eql(u8, envelope.command, "SubmitJob")) {
        const submit = parseSubmit(a, envelope.params, &rejection) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Rejected => return .{ .rejected = rejection },
        };
        if (mounted_copy != (submit.mount_id != null) or (mounted_copy and (submit.operation != .copy or submit.conflicts != .rename or submit.mount_id.? == 0))) {
            rejection.code = .INVALID_ARGUMENT;
            rejection.message = "Mounted copies require a mount ID, copy and rename";
            return .{ .rejected = rejection };
        }
        keep = true;
        return .{ .request = .{ .id = envelope.id, .request = .{ .submit = submit }, .arena = arena } };
    }
    for (commands) |command| if (std.mem.eql(u8, envelope.command, command.name)) {
        const params = std.json.parseFromValueLeaky(JobParams, a, envelope.params, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            rejection.code = .INVALID_ARGUMENT;
            rejection.message = "Needs a job_id";
            return .{ .rejected = rejection };
        };
        keep = true;
        return .{ .request = .{ .id = envelope.id, .request = .{ .control = .{ .control = command.control.?, .job_id = params.job_id } }, .arena = arena } };
    };
    for (torrent_commands) |command| if (std.mem.eql(u8, envelope.command, command.name)) {
        const params = std.json.parseFromValueLeaky(JobParams, a, envelope.params, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            rejection.code = .INVALID_ARGUMENT;
            rejection.message = "Needs a job_id";
            return .{ .rejected = rejection };
        };
        keep = true;
        return .{ .request = .{
            .id = envelope.id,
            .request = .{ .torrent_control = .{
                .control = command.control,
                .job_id = params.job_id,
            } },
            .arena = arena,
        } };
    };
    if (!std.mem.eql(u8, envelope.command, "OpenWindow")) {
        rejection.code = .UNKNOWN_COMMAND;
        rejection.message = "Unknown command";
        return .{ .rejected = rejection };
    }
    const open = std.json.parseFromValueLeaky(OpenWindow, a, envelope.params, .{ .ignore_unknown_fields = true }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        rejection.code = .INVALID_ARGUMENT;
        rejection.message = "OpenWindow needs a path";
        return .{ .rejected = rejection };
    };
    if (!validPath(open.path) or (open.select != null and !validPath(open.select.?))) {
        rejection.code = .INVALID_ARGUMENT;
        rejection.message = "Paths must be absolute, without NUL, at most 4096 bytes";
        return .{ .rejected = rejection };
    }
    if (open.select_many) |paths| {
        if (open.select != null or paths.len == 0 or paths.len > 16) {
            rejection.code = .INVALID_ARGUMENT;
            rejection.message = "OpenWindow accepts at most 16 grouped selections";
            return .{ .rejected = rejection };
        }
        for (paths) |path| {
            if (!validPath(path) or !std.mem.eql(u8, std.fs.path.dirname(path) orelse "/", open.path)) {
                rejection.code = .INVALID_ARGUMENT;
                rejection.message = "Every selected path must be in the requested folder";
                return .{ .rejected = rejection };
            }
        }
    }
    if (open.activation_token) |token| if (token.len > max_token or std.mem.indexOfScalar(u8, token, 0) != null) {
        rejection.code = .INVALID_ARGUMENT;
        rejection.message = "Invalid activation token";
        return .{ .rejected = rejection };
    };
    keep = true;
    return .{ .request = .{ .id = envelope.id, .request = .{ .open_window = open }, .arena = arena } };
}

const SubmitParams = struct {
    operation: []const u8,
    sources: []const []const u8,
    destination: ?[]const u8 = null,
    mount_id: ?u64 = null,
    conflicts: ?[]const u8 = null,
    notification_origin: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    activation_token: ?[]const u8 = null,
};

/// Checks a `SubmitJob`'s params; on `error.Rejected`, `rejection` says why.
fn parseSubmit(a: Allocator, value: std.json.Value, rejection: *Rejection) error{ OutOfMemory, Rejected }!Submit {
    rejection.code = .INVALID_ARGUMENT;
    const params = std.json.parseFromValueLeaky(SubmitParams, a, value, .{ .ignore_unknown_fields = true }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        rejection.message = "SubmitJob needs an operation and sources";
        return error.Rejected;
    };
    const operation = std.meta.stringToEnum(Operation, params.operation) orelse {
        rejection.code = .UNSUPPORTED_OPERATION;
        rejection.message = "Unsupported operation";
        return error.Rejected;
    };
    var submit: Submit = .{ .operation = operation, .sources = params.sources, .destination = params.destination, .mount_id = params.mount_id, .tag = params.tag, .activation_token = params.activation_token };
    if (params.notification_origin) |origin| {
        if (!std.mem.eql(u8, origin, "desktop")) {
            rejection.message = "Unsupported notification_origin";
            return error.Rejected;
        }
        submit.desktop_notification = true;
    }
    if (params.activation_token) |token| if (token.len > max_token or std.mem.indexOfScalar(u8, token, 0) != null) {
        rejection.message = "activation_token is at most 256 bytes, without NUL";
        return error.Rejected;
    };
    if (params.sources.len == 0 or params.sources.len > max_sources) {
        rejection.message = "Between 1 and 1024 sources";
        return error.Rejected;
    }
    for (params.sources) |source| if (!validPath(source)) {
        rejection.message = "Paths must be absolute, without NUL, at most 4096 bytes";
        return error.Rejected;
    };
    // Repeats, by sorting a copy: n log n for a thousand paths.
    const sorted = try a.dupe([]const u8, params.sources);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (sorted[1..], sorted[0 .. sorted.len - 1]) |next, previous| if (std.mem.eql(u8, next, previous)) {
        rejection.message = "A source is named twice";
        return error.Rejected;
    };
    switch (operation) {
        .copy, .move => {
            const destination = params.destination orelse {
                rejection.message = "Copy and move need a destination";
                return error.Rejected;
            };
            if (!validPath(destination)) {
                rejection.message = "Paths must be absolute, without NUL, at most 4096 bytes";
                return error.Rejected;
            }
            for (params.sources) |source| if (std.mem.eql(u8, source, destination)) {
                rejection.message = "The destination is one of the sources";
                return error.Rejected;
            };
        },
        .duplicate, .trash, .delete => if (params.destination != null) {
            rejection.message = "Only copy and move take a destination";
            return error.Rejected;
        },
    }
    if (operation == .duplicate) {
        const parent = std.fs.path.dirname(params.sources[0]) orelse {
            rejection.message = "Duplicate needs sources inside a folder";
            return error.Rejected;
        };
        for (params.sources) |source| {
            const other = std.fs.path.dirname(source) orelse "";
            if (!std.mem.eql(u8, other, parent)) {
                rejection.message = "Duplicate needs every source in one folder";
                return error.Rejected;
            }
        }
    }
    if (params.conflicts) |name| {
        if (operation == .trash or operation == .delete) {
            rejection.message = "Trash and delete have no conflicts";
            return error.Rejected;
        }
        submit.conflicts = std.meta.stringToEnum(ConflictPolicy, name) orelse {
            rejection.message = "conflicts is ask, skip, rename or cancel";
            return error.Rejected;
        };
    }
    if (params.tag) |tag| if (tag.len > max_tag) {
        rejection.message = "tag is at most 64 bytes";
        return error.Rejected;
    };
    return submit;
}

fn validPath(path: []const u8) bool {
    return path.len > 0 and path.len <= max_path and path[0] == '/' and
        std.mem.indexOfScalar(u8, path, 0) == null;
}

/// `{"version":1,"id":…,"result":{}}` and a newline.
pub fn formatOk(allocator: Allocator, id: []const u8) ![]u8 {
    return formatLine(allocator, .{ .version = version, .id = id, .result = .{} });
}

/// The answer to `Hello`.
pub fn formatHello(allocator: Allocator, id: []const u8) ![]u8 {
    return formatLine(allocator, .{ .version = version, .id = id, .result = .{
        .protocol = version,
        .operations = std.meta.fieldNames(Operation),
        .conflict_policies = std.meta.fieldNames(ConflictPolicy),
        .limits = .{
            .max_line = max_request_line,
            .max_sources = max_sources,
            .max_path = max_path,
            .max_tag = max_tag,
            .max_live_jobs = @import("io_job_table.zig").max_live_jobs,
        },
    } });
}

/// The answer to an accepted `SubmitJob`: the job's id.
pub fn formatSubmitted(allocator: Allocator, id: []const u8, job_id: u64) ![]u8 {
    return formatLine(allocator, .{ .version = version, .id = id, .result = .{ .job_id = job_id } });
}

pub fn formatDesktopSubmitted(allocator: Allocator, id: []const u8, job_id: u64) ![]u8 {
    return formatLine(allocator, .{ .version = version, .id = id, .result = .{ .job_id = job_id, .notification_origin = "desktop" } });
}

/// `{"version":1,"id":…,"error":{"code":…,"message":…}}` and a newline.
pub fn formatError(allocator: Allocator, id: []const u8, code: ErrorCode, message: []const u8) ![]u8 {
    return formatLine(allocator, .{
        .version = version,
        .id = id,
        .@"error" = .{ .code = @tagName(code), .message = message },
    });
}

const JobRecord = @import("io_job_table.zig").Record;

/// A job as subscribers see it. `rate_history` only in a snapshot: a change
/// carries the current rate, and the panel appends it.
const Job = struct {
    id: u64,
    kind: []const u8,
    state: []const u8,
    label: []const u8,
    source_count: u32,
    completed_bytes: u64,
    total_bytes: u64,
    rate_bytes_per_second: u64,
    completed_items: u64,
    total_items: u64,
    started_at_ms: i64,
    finished_at_ms: i64,
    cancel_requested: bool,
    /// A conflict waits for an answer, given in a Files window.
    conflict: bool,
    /// The mount a stuck task waits on, or empty.
    waiting_for: []const u8,
    /// Where a copy, move or extraction writes; empty when unknown.
    destination: []const u8,
    upload_rate_bytes_per_second: u64,
    uploaded_bytes: u64,
    ratio_limit: u8,
    peers: u32,
    choose_files: bool,
    retryable: ?bool = null,
    download_error: ?[]const u8 = null,
    error_code: u8,
    /// Why it failed or was refused, by name (`io_coordinator_codes.zig`);
    /// absent when it did not.
    @"error": ?[]const u8 = null,
    /// The submitter's own name for the job (`SubmitJob` `tag`).
    tag: ?[]const u8 = null,
    /// Retired: the record is final and the job leaves the list.
    removed: bool,
    revision: u64,
    rate_history: ?[]const u64 = null,
    /// What became of each source, on the final record of a transfer, sent
    /// once and only to the connection that submitted it.
    results: ?[]const io_job_results.Result = null,

    fn of(record: *const JobRecord, history: ?[]const u64, results: ?[]const io_job_results.Result) Job {
        return .{
            .id = record.id,
            .kind = @tagName(record.kind),
            .state = if (record.state == .canceled) "cancelled" else @tagName(record.state),
            .label = record.label(),
            .source_count = record.source_count,
            .completed_bytes = record.completed_bytes,
            .total_bytes = record.total_bytes,
            .rate_bytes_per_second = record.rate_bytes_per_second,
            .completed_items = record.completed_items,
            .total_items = record.total_items,
            .started_at_ms = record.started_at_ms,
            .finished_at_ms = record.finished_at_ms,
            .cancel_requested = record.cancel_requested,
            .conflict = record.pending_conflict != 0,
            .waiting_for = record.waitingFor(),
            .destination = record.destination(),
            .upload_rate_bytes_per_second = record.upload_rate_bytes_per_second,
            .uploaded_bytes = record.uploaded_bytes,
            .ratio_limit = record.ratio_limit,
            .peers = record.peers,
            .choose_files = record.choose_files,
            .retryable = if (record.kind == .download and record.state == .failed) record.retryable else null,
            .download_error = if (record.download_error_len > 0) record.download_error_buf[0..record.download_error_len] else null,
            .error_code = record.error_code,
            .@"error" = errorName(record.error_code),
            .tag = if (record.client_tag_len > 0) record.clientTag() else null,
            .removed = record.removed,
            .revision = record.revision,
            .rate_history = history,
            .results = results,
        };
    }
};

fn errorName(code: u8) ?[]const u8 {
    if (code == 0) return null;
    const RejectionCode = @import("io_coordinator_codes.zig").RejectionCode;
    return if (std.enums.fromInt(RejectionCode, code)) |known| @tagName(known) else "other";
}

pub const Event = enum { snapshot, jobs };

/// `{"version":1,"event":"snapshot"|"jobs","sequence":N,"jobs":[…]}` and a
/// newline. `histories[i]` goes with `records[i]` (snapshot only), and so
/// does `results[i]`.
pub fn formatEvent(allocator: Allocator, event: Event, sequence: u64, records: []const JobRecord, histories: ?[]const []const u64, results: ?[]const ?[]const io_job_results.Result) ![]u8 {
    const jobs = try allocator.alloc(Job, records.len);
    defer allocator.free(jobs);
    for (records, jobs, 0..) |*record, *job, i| job.* = .of(record, if (histories) |h| h[i] else null, if (results) |found| found[i] else null);
    return formatLine(allocator, .{ .version = version, .event = @tagName(event), .sequence = sequence, .jobs = jobs });
}

/// A request line, for the launcher.
pub fn formatOpenWindow(allocator: Allocator, id: []const u8, open: OpenWindow) ![]u8 {
    return formatLine(allocator, .{
        .version = version,
        .id = id,
        .command = "OpenWindow",
        .params = open,
    });
}

fn formatLine(allocator: Allocator, value: anytype) ![]u8 {
    const json = try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
    defer allocator.free(json);
    const line = try allocator.alloc(u8, json.len + 1);
    @memcpy(line[0..json.len], json);
    line[json.len] = '\n';
    return line;
}

/// Whether a response line answers `id` with success.
pub fn isOk(allocator: Allocator, line: []const u8, id: []const u8) bool {
    const Response = struct {
        version: u32,
        id: []const u8,
        result: ?std.json.Value = null,
    };
    const parsed = std.json.parseFromSlice(Response, allocator, line, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    return parsed.value.version == version and std.mem.eql(u8, parsed.value.id, id) and parsed.value.result != null;
}

/// Splits complete request lines off the front of a connection's receive
/// buffer, which grows on demand up to `max_request_line`. A returned line
/// is valid until the next call.
pub const RequestLines = struct {
    buf: std.ArrayList(u8) = .empty,
    /// The line `next` returned, still at the front, dropped on the next call.
    taken: usize = 0,

    pub fn deinit(self: *RequestLines, allocator: Allocator) void {
        self.buf.deinit(allocator);
        self.* = .{};
    }

    /// Room for the next read: at least 4 KiB while under the limit, empty
    /// when a line has overrun it.
    pub fn free(self: *RequestLines, allocator: Allocator) error{OutOfMemory}![]u8 {
        self.dropTaken();
        const limit = max_request_line + 1;
        if (self.buf.items.len >= limit) return &.{};
        const want = @min(self.buf.items.len + 4096, limit);
        try self.buf.ensureTotalCapacity(allocator, want);
        return self.buf.unusedCapacitySlice()[0 .. @min(self.buf.capacity, limit) - self.buf.items.len];
    }

    pub fn commit(self: *RequestLines, count: usize) void {
        self.buf.items.len += count;
    }

    /// The next complete line, without its newline, or null.
    /// `error.TooLong` when the limit is reached without a newline.
    pub fn next(self: *RequestLines) error{TooLong}!?[]const u8 {
        self.dropTaken();
        const end = std.mem.indexOfScalar(u8, self.buf.items, '\n') orelse {
            if (self.buf.items.len > max_request_line) return error.TooLong;
            return null;
        };
        if (end > max_request_line) return error.TooLong;
        self.taken = end + 1;
        return self.buf.items[0..end];
    }

    fn dropTaken(self: *RequestLines) void {
        if (self.taken == 0) return;
        self.buf.replaceRangeAssumeCapacity(0, self.taken, &.{});
        self.taken = 0;
    }
};

/// Splits complete lines off the front of a receive buffer.
pub const Lines = struct {
    buf: [max_line + 1]u8 = undefined,
    len: usize = 0,

    /// Room for the next read; empty when a line has overrun `max_line`.
    pub fn free(self: *Lines) []u8 {
        return self.buf[self.len..];
    }

    pub fn commit(self: *Lines, count: usize) void {
        self.len += count;
    }

    /// The next complete line, without its newline, or null. `error.TooLong`
    /// when the buffer is full and holds no newline.
    pub fn next(self: *Lines, out: *[max_line]u8) error{TooLong}!?[]const u8 {
        const end = std.mem.indexOfScalar(u8, self.buf[0..self.len], '\n') orelse {
            if (self.len >= max_line) return error.TooLong;
            return null;
        };
        if (end > max_line) return error.TooLong;
        @memcpy(out[0..end], self.buf[0..end]);
        const rest = self.len - (end + 1);
        std.mem.copyForwards(u8, self.buf[0..rest], self.buf[end + 1 .. self.len]);
        self.len = rest;
        return out[0..end];
    }
};

test "Desktop notification admission receipt explicitly echoes policy" {
    const allocator = std.testing.allocator;
    const desktop = try formatDesktopSubmitted(allocator, "r1", 42);
    defer allocator.free(desktop);
    const legacy = try formatSubmitted(allocator, "r1", 42);
    defer allocator.free(legacy);
    try std.testing.expect(std.mem.indexOf(u8, desktop, "\"notification_origin\":\"desktop\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy, "notification_origin") == null);
}

test "SubmitJob notification policy is opt-in and rejects unsupported values" {
    const allocator = std.testing.allocator;
    var desktop = try parse(allocator, "{\"version\":1,\"id\":\"r1\",\"command\":\"SubmitJob\",\"params\":{\"operation\":\"delete\",\"sources\":[\"/tmp/example\"],\"notification_origin\":\"desktop\"}}");
    try std.testing.expect(desktop == .request);
    defer desktop.request.deinit();
    try std.testing.expect(desktop.request.request.submit.desktop_notification);
    var legacy = try parse(allocator, "{\"version\":1,\"id\":\"r2\",\"command\":\"SubmitJob\",\"params\":{\"operation\":\"delete\",\"sources\":[\"/tmp/example\"]}}");
    try std.testing.expect(legacy == .request);
    defer legacy.request.deinit();
    try std.testing.expect(!legacy.request.request.submit.desktop_notification);
    var invalid = try parse(allocator, "{\"version\":1,\"id\":\"r3\",\"command\":\"SubmitJob\",\"params\":{\"operation\":\"delete\",\"sources\":[\"/tmp/example\"],\"notification_origin\":\"other\"}}");
    if (invalid == .request) invalid.request.deinit();
    try std.testing.expect(invalid == .rejected);
}
