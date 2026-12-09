//! Recursive-search lifecycle and progressive result projection for Files.
const std = @import("std");
const fold = @import("ui").fold;
const tr = @import("i18n").tr;
const App = @import("app.zig").App;
const search_worker = @import("search_worker.zig");
const search_validation = @import("search_validation.zig");

pub const initial_result_limit: usize = 512;
pub const additional_result_limit: usize = 512;
pub const max_result_memory_bytes: usize = 64 * 1024 * 1024;
/// Conservative charge per live hash entry, covering slot over-allocation,
/// transient old/new table overlap during growth, and control storage.
pub const result_index_charge: usize = 512;

/// Identity for a deferred action whose owner already retains the path.
pub const TargetStamp = struct {
    session: u64,
    generation: u64,
    navigation: u32,
    incarnation: @import("app_model.zig").SearchIncarnation,

    pub fn fromRow(app: *const App, row: @import("app_model.zig").ViewItem) ?TargetStamp {
        return .{
            .session = row.search_session,
            .generation = row.search_generation,
            .navigation = app.navigation_count,
            .incarnation = row.search_incarnation orelse return null,
        };
    }

    pub fn current(self: TargetStamp, app: *const App, path: []const u8) bool {
        return self.navigation == app.navigation_count and
            targetCurrent(app, self.session, self.generation, path, self.incarnation);
    }
};

/// Validate a projected row against the current authoritative search state.
pub fn projectedRowCurrent(self: *const App, row: *const @import("app_model.zig").ViewItem) bool {
    const expected = row.search_incarnation orelse return !self.recursive_search_active;
    return targetCurrent(self, row.search_session, row.search_generation, row.path, expected);
}

pub fn targetCurrent(self: *const App, session: u64, generation: u64, path: []const u8, expected: @import("app_model.zig").SearchIncarnation) bool {
    if (!self.recursive_search_active or session != self.search_session_id or
        generation != self.recursive_generation) return false;
    const indexed = self.recursive_result_index.get(path) orelse return false;
    if (indexed.position >= self.recursive_results.items.len or !indexed.parent_identity_valid) return false;
    const item = self.recursive_results.items[indexed.position];
    if (!std.mem.eql(u8, path, item.path) or indexed.device != item.device_id or
        indexed.inode != item.inode_id or indexed.ctime_sec != item.ctime_sec or
        indexed.ctime_nsec != item.ctime_nsec or indexed.birthtime_valid != item.birthtime_valid or
        indexed.birthtime_sec != item.birthtime_sec or indexed.birthtime_nsec != item.birthtime_nsec) return false;
    return std.meta.eql(expected, @import("app_model.zig").SearchIncarnation.fromResult(item));
}

/// Reject the complete selection if any intended row is no longer current.
/// This is an in-memory fence, not worker-side filesystem authorization.
pub fn selectedRowsCurrent(self: *const App) bool {
    for (self.items.items) |*row| {
        if (row.selected and !projectedRowCurrent(self, row)) return false;
    }
    return true;
}

pub fn interactionChanged(self: *App) void {
    self.setStatusNotice(tr("Search results changed. Select the items again and retry."), true);
}

pub fn rangeCurrent(self: *const App, first: usize, last: usize) bool {
    if (!self.recursive_search_active) return true;
    if (@max(first, last) >= self.items.items.len) return false;
    for (self.items.items[@min(first, last)..@max(first, last) + 1]) |*row| {
        if (!projectedRowCurrent(self, row)) return false;
    }
    return true;
}

pub fn sync(self: *App) void {
    const recursive_scope = if (self.search_scope) |store|
        store.get() == .recursive
    else
        false;
    const root = self.history.current;
    const eligible = recursive_scope and self.search_visible and
        self.search.text.items.len != 0 and self.chooser == null and
        !self.isRecent() and self.history.archive_len == 0 and
        !self.history.torrent and self.transfer_browse_root == null and
        !@import("app_torrent_browse.zig").active(self) and
        std.fs.path.isAbsolute(root) and self.search_engine != null and
        self.search_session_id != 0;

    if (!eligible) {
        if (self.recursive_search_active or self.recursive_results.items.len != 0) {
            if (self.search_engine) |engine| {
                if (self.search_session_id != 0) engine.cancel(self.search_session_id);
            }
            self.validation_obligations.cancelSession(self.allocator, self.search_session_id);
            clearResults(self);
            clearIdentity(self);
            self.recursive_search_active = false;
            self.recursive_search_running = false;
            self.recursive_search_dirty = false;
            self.recursive_search_truncated = false;
            self.recursive_search_failed = false;
            self.recursive_search_paused = false;
            self.loading = false;
            self.scan_notice_shown = false;
            if (self.snapshot != null or @import("app_torrent_browse.zig").active(self)) {
                self.rebuildView();
            } else {
                self.cancelDrag();
                self.dismissMenu();
                self.view_revision +%= 1;
                self.last_click_index = null;
                self.last_open_index = null;
                self.items.clearRetainingCapacity();
                self.invalidate();
            }
        }
        return;
    }

    if (self.recursive_search_active and
        self.recursive_query != null and self.recursive_root != null and
        std.mem.eql(u8, self.recursive_query.?, self.search.text.items) and
        std.mem.eql(u8, self.recursive_root.?, root))
    {
        return;
    }

    const engine = self.search_engine.?;

    // Invalidate the previous generation before allocating replacement
    // state. If either allocation fails, the old query must not continue
    // publishing results for text that is no longer in the search field.
    engine.cancel(self.search_session_id);
    self.validation_obligations.cancelSession(self.allocator, self.search_session_id);
    clearResults(self);
    clearIdentity(self);
    self.recursive_search_active = false;
    self.recursive_search_running = false;
    self.recursive_search_dirty = false;
    self.recursive_search_truncated = false;
    self.recursive_search_failed = false;
    self.recursive_search_paused = false;
    self.recursive_result_limit = initial_result_limit;
    self.recursive_result_bytes = 0;
    self.recursive_result_reserved_slots = 0;
    self.recursive_next_projection_count = 32;
    self.loading = false;
    self.scan_notice_shown = false;

    const query = self.allocator.dupe(u8, self.search.text.items) catch {
        self.setStatusNotice(tr("Could not start recursive search"), true);
        rebuildCurrentListing(self);
        return;
    };
    const owned_root = self.allocator.dupe(u8, root) catch {
        self.allocator.free(query);
        self.setStatusNotice(tr("Could not start recursive search"), true);
        rebuildCurrentListing(self);
        return;
    };

    const generation = engine.start(self.search_session_id, root) catch {
        self.allocator.free(query);
        self.allocator.free(owned_root);
        self.loading = false;
        self.setStatusNotice(tr("Could not start recursive search"), true);
        rebuildCurrentListing(self);
        return;
    };

    self.recursive_query = query;
    self.recursive_root = owned_root;
    self.recursive_generation = generation;
    self.recursive_search_active = true;
    self.recursive_search_running = true;
    self.loading = true;
    self.loading_since = @import("app_draw.zig").nowMs();
    self.scan_notice_shown = false;
    self.recursive_search_dirty = true;
    if (self.selection_band == null and self.drag_origin == null and
        !self.wheel_glide.active())
    {
        self.recursive_search_dirty = false;
        self.rebuildView();
    }
}

pub fn acceptResult(self: *App, result: search_worker.Result) void {
    var owned = result;
    defer owned.deinit();

    if (!self.recursive_search_active or
        owned.lease.id != self.search_session_id or
        owned.lease.generation != self.recursive_generation)
        return;

    if (owned.failed) self.recursive_search_failed = true;
    if (owned.truncated) self.recursive_search_truncated = true;
    const directory = owned.directory_path orelse return;
    const root = self.recursive_root orelse return;
    const query = self.recursive_query orelse return;
    if (owned.batch.entries.items.len != 0 and !owned.directory_identity_valid) {
        self.recursive_search_failed = true;
        return;
    }
    const parent_device_id = owned.directory_device_id;
    const parent_inode_id = owned.directory_inode_id;
    const parent_ctime_sec = owned.directory_ctime_sec;
    const parent_ctime_nsec = owned.directory_ctime_nsec;
    const parent_revision = owned.revision;

    if (!std.mem.eql(u8, directory, root) and !removalMatches(root, true, directory)) {
        self.recursive_search_failed = true;
        return;
    }
    pruneBatchReplacements(self, directory, owned.batch.entries.items);
    // Locally detected replacements require successful scheduler repair
    // before retiring descendants. Collect only those successful repairs.
    var local_replacements: ReplacementNames = .{};
    var added = false;
    for (owned.batch.entries.items) |entry| {
        if (entry.kind == .unavailable) {
            // Metadata lookup can race with deletion or fail because of
            // permissions. The entry cannot be matched or traversed safely,
            // so report a partial search instead of silently claiming success.
            self.recursive_search_failed = true;
            continue;
        }
        const device_id = entry.metadata.device_id orelse {
            self.recursive_search_failed = true;
            continue;
        };
        const inode_id = entry.metadata.inode_id orelse {
            self.recursive_search_failed = true;
            continue;
        };
        const relative_dir = if (std.mem.eql(u8, directory, root))
            ""
        else if (std.mem.eql(u8, root, "/"))
            directory[1..]
        else if (directory.len > root.len and
            std.mem.startsWith(u8, directory, root) and
            directory[root.len] == '/')
            directory[root.len + 1 ..]
        else
            continue;

        const matches_query = fold.contains(entry.name, query, .{ .turkish = @import("i18n").isTurkish() });
        if (!matches_query and !entry.identity_replaced) continue;

        const separator: []const u8 = if (std.mem.endsWith(u8, directory, "/")) "" else "/";
        const path = std.fmt.allocPrintSentinel(
            self.allocator,
            "{s}{s}{s}",
            .{ directory, separator, entry.name },
            0,
        ) catch {
            self.recursive_search_failed = true;
            continue;
        };

        // The scheduler detects directory identity changes for every
        // traversed directory, including names that do not match the query.
        // Descendant matches are therefore pruned before query filtering.
        if (!matches_query) {
            freeSentinel(self.allocator, path);
            continue;
        }

        if (self.recursive_result_index.get(path)) |existing| {
            if (existing.position >= self.recursive_results.items.len) {
                freeSentinel(self.allocator, path);
                self.recursive_search_failed = true;
                continue;
            }
            const item = &self.recursive_results.items[existing.position];
            const same_path = std.mem.eql(u8, item.path, path);
            freeSentinel(self.allocator, path);
            if (!same_path or item.device_id != existing.device or item.inode_id != existing.inode or
                item.ctime_sec != existing.ctime_sec or item.ctime_nsec != existing.ctime_nsec or
                item.birthtime_sec != existing.birthtime_sec or item.birthtime_nsec != existing.birthtime_nsec or
                item.birthtime_valid != existing.birthtime_valid or
                existing.parent_identity_valid != owned.directory_identity_valid or
                !sameParentIncarnation(existing, owned)) {
                self.recursive_search_failed = true;
                continue;
            }
            if (!entry.identity_replaced and sameIncarnation(existing, entry.metadata) and
                existing.parent_identity_valid and
                sameParentIncarnation(existing, owned))
            {
                const next_bytes: i64 = @intCast(@min(
                    entry.metadata.size,
                    @as(u64, @intCast(std.math.maxInt(i64))),
                ));
                if (item.bytes != next_bytes or item.mtime != entry.metadata.mtime_sec or
                    item.mode != entry.metadata.mode or item.is_dir != (entry.kind == .directory) or
                    item.is_symlink != entry.is_symlink or item.ctime_sec != entry.metadata.ctime_sec or
                    item.ctime_nsec != entry.metadata.ctime_nsec or
                    item.birthtime_sec != entry.metadata.birthtime_sec or
                    item.birthtime_nsec != entry.metadata.birthtime_nsec or
                    item.birthtime_valid != entry.metadata.birthtime_valid)
                {
                    item.bytes = next_bytes;
                    item.mtime = entry.metadata.mtime_sec;
                    item.mode = @intCast(entry.metadata.mode);
                    item.is_dir = entry.kind == .directory;
                    item.is_symlink = entry.is_symlink;
                    item.ctime_sec = entry.metadata.ctime_sec;
                    item.ctime_nsec = entry.metadata.ctime_nsec;
                    item.birthtime_sec = entry.metadata.birthtime_sec;
                    item.birthtime_nsec = entry.metadata.birthtime_nsec;
                    item.birthtime_valid = entry.metadata.birthtime_valid;
                    self.recursive_search_dirty = true;
                }
                if (self.recursive_result_index.getPtr(item.path)) |indexed| {
                    indexed.ctime_sec = entry.metadata.ctime_sec;
                    indexed.ctime_nsec = entry.metadata.ctime_nsec;
                    indexed.birthtime_sec = entry.metadata.birthtime_sec;
                    indexed.birthtime_nsec = entry.metadata.birthtime_nsec;
                    indexed.birthtime_valid = entry.metadata.birthtime_valid;
                    indexed.parent_ctime_sec = parent_ctime_sec;
                    indexed.parent_ctime_nsec = parent_ctime_nsec;
                    indexed.parent_birthtime_sec = owned.directory_birthtime_sec;
                    indexed.parent_birthtime_nsec = owned.directory_birthtime_nsec;
                    indexed.parent_birthtime_valid = owned.directory_birthtime_valid;
                    indexed.parent_revision = parent_revision;
                } else {
                    self.recursive_search_failed = true;
                }
            } else {
                // The current directory batch has freshly resolved this
                // namespace entry without following symlinks. Replace the
                // identity and metadata in place: the path allocation and
                // index key remain valid, and result ordering is unchanged.
                //
                // Device/inode plus birth time identify an incarnation when
                // STATX_BTIME is available. ctime is the conservative fallback
                // on filesystems without birth-time support. Clear the
                // projected row's identity-dependent UI state before rebuilding
                // so selection/focus cannot follow the old object to the new one.
                const item_mut = &self.recursive_results.items[existing.position];
                const result_path = item_mut.path;
                const old_directory = item_mut.is_dir and !item_mut.is_symlink;
                const new_directory = entry.kind == .directory and !entry.is_symlink;
                if ((old_directory or new_directory) and !entry.identity_replaced) {
                    const engine = self.search_engine orelse {
                        self.recursive_search_failed = true;
                        continue;
                    };
                    const child_depth = std.math.add(usize, owned.depth, 1) catch {
                        self.recursive_search_failed = true;
                        continue;
                    };
                    if (old_directory) {
                        if (new_directory) {
                            engine.replaceDirectory(self.search_session_id, item_mut.path, child_depth) catch {
                                self.recursive_search_failed = true;
                                continue;
                            };
                        } else {
                            _ = engine.invalidateSubtree(self.search_session_id, item_mut.path) catch {
                                self.recursive_search_failed = true;
                                continue;
                            };
                        }
                        if (!local_replacements.insert(entry.name)) {
                            // The scheduler repair already succeeded. Retire
                            // this scope immediately if recording it fails.
                            pruneReplacementChild(self, directory, entry.name);
                        }
                    } else {
                        engine.enqueueDirectory(self.search_session_id, item_mut.path, child_depth) catch {
                            self.recursive_search_failed = true;
                            continue;
                        };
                    }
                }
                clearProjectedIdentity(self, result_path);
                const replacement = self.recursive_result_index.get(result_path) orelse {
                    self.recursive_search_failed = true;
                    continue;
                };
                if (replacement.position >= self.recursive_results.items.len) {
                    self.recursive_search_failed = true;
                    continue;
                }
                const replacement_item = &self.recursive_results.items[replacement.position];
                replacement_item.device_id = device_id;
                replacement_item.inode_id = inode_id;
                replacement_item.ctime_sec = entry.metadata.ctime_sec;
                replacement_item.ctime_nsec = entry.metadata.ctime_nsec;
                replacement_item.birthtime_sec = entry.metadata.birthtime_sec;
                replacement_item.birthtime_nsec = entry.metadata.birthtime_nsec;
                replacement_item.birthtime_valid = entry.metadata.birthtime_valid;
                replacement_item.bytes = @intCast(@min(
                    entry.metadata.size,
                    @as(u64, @intCast(std.math.maxInt(i64))),
                ));
                replacement_item.mtime = entry.metadata.mtime_sec;
                replacement_item.mode = @intCast(entry.metadata.mode);
                replacement_item.is_dir = entry.kind == .directory;
                replacement_item.is_symlink = entry.is_symlink;
                replacement_item.is_broken = false;
                if (self.recursive_result_index.getPtr(result_path)) |indexed| {
                    indexed.device = device_id;
                    indexed.inode = inode_id;
                    indexed.ctime_sec = entry.metadata.ctime_sec;
                    indexed.ctime_nsec = entry.metadata.ctime_nsec;
                    indexed.birthtime_sec = entry.metadata.birthtime_sec;
                    indexed.birthtime_nsec = entry.metadata.birthtime_nsec;
                    indexed.birthtime_valid = entry.metadata.birthtime_valid;
                    indexed.parent_identity_valid = owned.directory_identity_valid;
                    indexed.parent_device_id = parent_device_id;
                    indexed.parent_inode_id = parent_inode_id;
                    indexed.parent_ctime_sec = parent_ctime_sec;
                    indexed.parent_ctime_nsec = parent_ctime_nsec;
                    indexed.parent_birthtime_sec = owned.directory_birthtime_sec;
                    indexed.parent_birthtime_nsec = owned.directory_birthtime_nsec;
                    indexed.parent_birthtime_valid = owned.directory_birthtime_valid;
                    indexed.parent_revision = parent_revision;
                } else {
                    // The result/index pair was already inconsistent. Do not
                    // publish further assumptions about this result.
                    self.recursive_search_failed = true;
                    continue;
                }
                self.recursive_search_dirty = true;
            }
            continue;
        }

        const label = if (relative_dir.len == 0)
            self.allocator.dupe(u8, entry.name) catch {
                freeSentinel(self.allocator, path);
                self.recursive_search_failed = true;
                continue;
            }
        else
            std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ relative_dir, entry.name }) catch {
                freeSentinel(self.allocator, path);
                self.recursive_search_failed = true;
                continue;
            };
        const name = self.allocator.dupe(u8, entry.name) catch {
            self.allocator.free(label);
            freeSentinel(self.allocator, path);
            self.recursive_search_failed = true;
            continue;
        };

        admitResult(self, entry, device_id, inode_id, parent_device_id, parent_inode_id, parent_ctime_sec, parent_ctime_nsec, owned.directory_birthtime_sec, owned.directory_birthtime_nsec, owned.directory_birthtime_valid, parent_revision, name, label, path) catch |err| {
            self.allocator.free(name);
            self.allocator.free(label);
            freeSentinel(self.allocator, path);
            if (err == error.ResultMemoryLimit) {
                self.recursive_search_truncated = true;
                self.search_engine.?.cancel(self.search_session_id);
                self.recursive_search_running = false;
                self.recursive_search_paused = false;
                self.loading = false;
                break;
            }
            self.recursive_search_failed = true;
            continue;
        };
        added = true;
    }

    // Run even when admission stopped at a safety limit. Successful
    // scheduler repairs must not leave descendants of retired incarnations.
    if (local_replacements.count != 0)
        compactReplacementChildren(self, directory, &local_replacements, null);

    if (added) {
        if (self.recursive_results.items.len >= self.recursive_next_projection_count) {
            self.loading = false;
            self.scan_notice_shown = false;
            self.recursive_search_dirty = true;
        }
        if (!self.recursive_search_paused and self.recursive_search_running and
            self.recursive_results.items.len >= self.recursive_result_limit)
        {
            self.search_engine.?.pauseSession(self.search_session_id) catch return;
            self.recursive_search_paused = true;
        }
    }
}

/// Schedule validation after process-owned mutation delivery. This cursor
/// belongs to the window, not the producer or the shared search engine. Do
/// not treat a deletion report as confirmed removal.
pub fn reconcileMutations(self: *App, revision: u64) bool {
    if (!self.recursive_search_active) {
        self.mutation_reconcile_revision = revision;
        self.mutation_reconcile_generation = 0;
        self.mutation_reconcile_cursor = 0;
        return false;
    }

    if (self.mutation_reconcile_generation != self.recursive_generation) {
        // A restarted session must validate retained notifications even if
        // its first visible batch arrives after the prior reconciliation.
        self.mutation_reconcile_generation = self.recursive_generation;
        self.mutation_reconcile_cursor = 0;
    }
    if (self.mutation_reconcile_revision != revision) {
        self.mutation_reconcile_revision = revision;
        self.mutation_reconcile_cursor = 0;
        // Outstanding obligations move to the new revision instead of being
        // dropped: each still needs a fresh observation.
        self.validation_obligations.supersedeRevision(self.search_session_id, self.recursive_generation, revision);
    }
    if (revision == 0) {
        self.mutation_reconcile_cursor = self.recursive_results.items.len;
        return false;
    }

    const per_turn = 8;
    var attempts: usize = 0;
    while (self.mutation_reconcile_cursor < self.recursive_results.items.len and attempts < per_turn) {
        attempts += 1;
        const item = self.recursive_results.items[self.mutation_reconcile_cursor];
        validateRecursiveResult(self, item.path) catch |err| {
            if (err == error.ValidationQueueFull) return false;
            // Work limits and transient failures cannot safely retire a
            // pending invalidation. Preserve explicit incomplete status.
            self.recursive_search_failed = true;
            self.mutation_reconcile_cursor += 1;
            continue;
        };
        self.mutation_reconcile_cursor += 1;
    }
    const scan_pending = self.mutation_reconcile_cursor < self.recursive_results.items.len;
    const retries = retryValidationObligations(self, per_turn - attempts);
    return scan_pending or retries == .budget_spent;
}

const RetryProgress = enum { idle, saturated, budget_spent };

/// Re-admits reserved obligations (rejected observations, refused or failed
/// admissions, superseded revisions), round-robin through the obligation
/// store and independent of the visible-result cursor. Bounded by `budget`
/// admissions per turn; validation saturation ends the turn without asking
/// the event loop to spin, since the completion that frees budget wakes it.
fn retryValidationObligations(self: *App, budget: usize) RetryProgress {
    const obligations = &self.validation_obligations;
    // At most one pick per obligation per turn: the round-robin cursor visits
    // each retryable entry once before revisiting any.
    const limit = @min(budget, obligations.retryableCount(self.search_session_id, self.recursive_generation));
    var used: usize = 0;
    while (used < limit) {
        const retry = obligations.nextRetry(self.search_session_id, self.recursive_generation) orelse return .idle;
        used += 1;
        const key = switch (retry) {
            .ready => |ready| ready,
            .exhausted => {
                // Still owned, never resolved: report incomplete status.
                self.recursive_search_failed = true;
                continue;
            },
        };
        // The key borrows store memory; admission may reserve, so copy first.
        var path_buffer: [search_validation.max_validation_path_bytes]u8 = undefined;
        const path = path_buffer[0..key.path.len];
        @memcpy(path, key.path);
        const admitted = switch (key.kind) {
            .indexed => if (self.recursive_result_index.contains(path))
                validateRecursiveResult(self, path)
            else
                validateTraversedDirectory(self, path),
            .traversed_directory => validateTraversedDirectory(self, path),
        };
        admitted catch |err| switch (err) {
            error.ValidationQueueFull => return .saturated,
            // The obligation stays reserved; its retry budget bounds repeats.
            else => self.recursive_search_failed = true,
        };
    }
    // Ask for another turn only if work remains that this turn could not
    // reach; obligations already retried this turn wait for completions or
    // the next turn of the loop, never a non-blocking spin on their own.
    return if (limit == budget and obligations.hasRetryable(self.search_session_id, self.recursive_generation)) .budget_spent else .idle;
}

/// Queue bounded asynchronous validation for one indexed result.
/// This performs no filesystem I/O and is intended for uncertain mutation scopes.
pub fn validateRecursiveResult(self: *App, path: []const u8) !void {
    const engine = self.search_engine orelse return error.SearchEngineUnavailable;
    const indexed = self.recursive_result_index.get(path) orelse return error.UnknownSearchResult;
    if (!indexed.parent_identity_valid) return error.MissingParentIdentity;
    if (indexed.position >= self.recursive_results.items.len) return error.SearchIndexCorrupt;
    const item = self.recursive_results.items[indexed.position];
    const expected: search_validation.Identity = .{
        .device = indexed.device,
        .inode = indexed.inode,
        .ctime_sec = indexed.ctime_sec,
        .ctime_nsec = indexed.ctime_nsec,
        .birthtime_sec = indexed.birthtime_sec,
        .birthtime_nsec = indexed.birthtime_nsec,
        .birthtime_valid = indexed.birthtime_valid,
    };
    const expected_parent: search_validation.Identity = .{
        .device = indexed.parent_device_id,
        .inode = indexed.parent_inode_id,
        .ctime_sec = indexed.parent_ctime_sec,
        .ctime_nsec = indexed.parent_ctime_nsec,
        .birthtime_sec = indexed.parent_birthtime_sec,
        .birthtime_nsec = indexed.parent_birthtime_nsec,
        .birthtime_valid = indexed.parent_birthtime_valid,
    };
    const target_revision = if (item.is_dir and !item.is_symlink) blk: {
        const lease = engine.leases.get(self.search_session_id) orelse return error.UnknownSearchSession;
        break :blk engine.scheduler.revisionForPath(lease, item.path) orelse return error.UnknownDirectoryRevision;
    } else null;
    const obligation: @import("search_validation_obligations.zig").Key = .{
        .session_id = self.search_session_id,
        .generation = self.recursive_generation,
        .mutation_revision = self.mutation_reconcile_revision,
        .parent_revision = indexed.parent_revision,
        .target_revision = target_revision,
        .path = item.path,
        .kind = .indexed,
    };
    try self.validation_obligations.reserve(self.allocator, obligation);
    const attempt_id = try engine.admitValidationPathAtMutationRevision(
        self.search_session_id,
        item.path,
        expected,
        item.is_dir and !item.is_symlink,
        expected_parent,
        indexed.parent_ctime_sec,
        indexed.parent_ctime_nsec,
        indexed.parent_revision,
        target_revision,
        self.mutation_reconcile_revision,
    );
    _ = self.validation_obligations.markSubmittedAttempt(obligation, attempt_id);
}

/// Queue validation for a visible result or a traversed directory whose
/// name does not match the active query.
pub fn validateRecursivePath(self: *App, path: []const u8) !void {
    if (self.recursive_result_index.contains(path)) {
        return self.validateRecursiveResult(path);
    }
    return validateTraversedDirectory(self, path);
}

/// Admit a traversed directory's own namespace observation under the
/// `traversed_directory` obligation kind, even if the path is also a result.
fn validateTraversedDirectory(self: *App, path: []const u8) !void {
    const engine = self.search_engine orelse return error.SearchEngineUnavailable;
    const lease = engine.leases.get(self.search_session_id) orelse return error.UnknownSearchSession;
    const parent = std.fs.path.dirname(path) orelse return error.InvalidValidationPath;
    const obligation: @import("search_validation_obligations.zig").Key = .{
        .session_id = self.search_session_id,
        .generation = self.recursive_generation,
        .mutation_revision = self.mutation_reconcile_revision,
        .parent_revision = engine.scheduler.revisionForPath(lease, parent) orelse return error.UnknownParentDirectory,
        .target_revision = engine.scheduler.revisionForPath(lease, path) orelse return error.UnknownDirectoryRevision,
        .path = path,
        .kind = .traversed_directory,
    };
    try self.validation_obligations.reserve(self.allocator, obligation);
    const attempt_id = try engine.admitDirectoryPathAtMutationRevision(self.search_session_id, path, self.mutation_reconcile_revision);
    _ = self.validation_obligations.markSubmittedAttempt(obligation, attempt_id);
}

const ObservationDisposition = enum { applied, rejected };

/// Consumes one delivered validation observation; ownership ends here.
/// Only an observation that was applied without failure resolves the
/// obligations bound to its exact attempt. Any rejection (stale evidence,
/// cancelled or superseded outcome, failed reconciliation) returns them to
/// `reserved`, so a rejected observation never silently removes work.
/// Batch 2B replaces direct projection here with prepared publication.
pub fn acceptValidationResult(self: *App, result: search_validation.Result) void {
    var owned = result;
    defer owned.deinit();

    // Failure is sticky window state; observe only what this application adds.
    const failed_before = self.recursive_search_failed;
    const generation_before = self.recursive_generation;
    self.recursive_search_failed = false;
    const applied = applyValidationObservation(self, &owned);
    const failed = self.recursive_search_failed;
    // A root restart starts a new generation with fresh status and has
    // already cancelled this session's obligations: nothing is left to bind.
    if (self.recursive_generation != generation_before) return;
    self.recursive_search_failed = failed_before or failed;
    const disposition: ObservationDisposition = if (failed) .rejected else applied;
    switch (disposition) {
        .applied => _ = self.validation_obligations.resolveAttemptId(self.allocator, owned.attempt_id),
        .rejected => _ = self.validation_obligations.retryAttemptId(owned.attempt_id),
    }
}

/// Applies an asynchronous namespace validation only if the indexed
/// target and parent still describe the exact observation that was submitted.
fn applyValidationObservation(self: *App, owned: *const search_validation.Result) ObservationDisposition {
    if (!self.recursive_search_active or
        owned.lease.id != self.search_session_id or
        owned.lease.generation != self.recursive_generation or
        owned.mutation_revision != self.mutation_reconcile_revision)
        return .rejected;

    // Root and parent replacement scopes affect more than the individual
    // target row. Reconcile them even if that row was pruned after validation
    // was submitted.
    switch (owned.outcome) {
        .absent => |evidence| {
            if (evidence.parent == null) {
                reconcileAbsentParent(self, owned.parent_path);
                return .applied;
            }
        },
        .replaced => |replacement| switch (replacement.scope) {
            .root => {
                if (replacement.observed) |_| {
                    restartRecursiveRoot(self);
                } else {
                    markRecursiveRootUnavailable(self);
                }
                return .applied;
            },
            .parent => {
                if (replacement.observed) |observed| {
                    reconcileReplacedParent(self, owned.parent_path, observed);
                } else {
                    // ENOTDIR means the old parent no longer resolves as a
                    // directory. Retire its subtree and recover from above.
                    reconcileAbsentParent(self, owned.parent_path);
                }
                return .applied;
            },
            .entry => {},
        },
        else => {},
    }

    const indexed_opt = self.recursive_result_index.get(owned.path);
    if (indexed_opt == null) {
        if (!owned.expected_is_directory) return .rejected;
        const engine = self.search_engine orelse {
            self.recursive_search_failed = true;
            return .rejected;
        };
        switch (owned.outcome) {
            .absent => |evidence| {
                if (evidence.parent == null) {
                    reconcileAbsentParent(self, owned.parent_path);
                    return .applied;
                }
                _ = engine.invalidateSubtree(self.search_session_id, owned.path) catch {
                    self.recursive_search_failed = true;
                    return .rejected;
                };
                _ = pruneConfirmedRemoval(self, owned.path, true);
                _ = engine.reopenDirectory(self.search_session_id, owned.parent_path) catch {
                    self.recursive_search_failed = true;
                };
            },
            .present => |observation| {
                if (observation.target_changed) {
                    _ = engine.reopenDirectory(self.search_session_id, owned.path) catch {
                        self.recursive_search_failed = true;
                    };
                }
                if (observation.parent_changed) {
                    _ = engine.reopenDirectory(self.search_session_id, owned.parent_path) catch {
                        self.recursive_search_failed = true;
                    };
                }
            },
            .replaced => |replacement| {
                if (replacement.scope != .entry or replacement.observation == null) {
                    self.recursive_search_failed = true;
                    return .rejected;
                }
                const observation = replacement.observation.?;
                const mode_type = observation.mode & @import("c_gfx").S_IFMT;
                if (mode_type == @import("c_gfx").S_IFDIR) {
                    engine.replaceDirectoryUnderParent(
                        self.search_session_id,
                        owned.path,
                        owned.parent_path,
                    ) catch {
                        self.recursive_search_failed = true;
                        return .rejected;
                    };
                } else {
                    _ = engine.invalidateSubtree(self.search_session_id, owned.path) catch {
                        self.recursive_search_failed = true;
                        return .rejected;
                    };
                }
                _ = pruneDescendants(self, owned.path);
                if (observation.parent_changed) {
                    _ = engine.reopenDirectory(self.search_session_id, owned.parent_path) catch {
                        self.recursive_search_failed = true;
                    };
                }
            },
            .inaccessible, .transient_failure => {
                self.recursive_search_failed = true;
                return .rejected;
            },
            .cancelled, .superseded => return .rejected,
        }
        return .applied;
    }
    const indexed = indexed_opt.?;
    if (indexed.device != owned.expected.device or indexed.inode != owned.expected.inode or
        indexed.ctime_sec != owned.expected.ctime_sec or indexed.ctime_nsec != owned.expected.ctime_nsec or
        indexed.birthtime_sec != owned.expected.birthtime_sec or
        indexed.birthtime_nsec != owned.expected.birthtime_nsec or
        indexed.birthtime_valid != owned.expected.birthtime_valid or
        !indexed.parent_identity_valid or
        indexed.parent_device_id != owned.expected_parent.device or
        indexed.parent_inode_id != owned.expected_parent.inode or
        indexed.parent_ctime_sec != owned.expected_parent.ctime_sec or
        indexed.parent_ctime_nsec != owned.expected_parent.ctime_nsec or
        indexed.parent_birthtime_sec != owned.expected_parent.birthtime_sec or
        indexed.parent_birthtime_nsec != owned.expected_parent.birthtime_nsec or
        indexed.parent_birthtime_valid != owned.expected_parent.birthtime_valid or
        indexed.parent_revision != owned.parent_revision or
        indexed.position >= self.recursive_results.items.len)
        return .rejected;

    const current = self.recursive_results.items[indexed.position];
    if (!std.mem.eql(u8, current.path, owned.path) or
        (current.is_dir and !current.is_symlink) != owned.expected_is_directory)
        return .rejected;

    const engine = self.search_engine;
    switch (owned.outcome) {
        .absent => |evidence| {
            if (evidence.parent == null) {
                reconcileAbsentParent(self, owned.parent_path);
                return .applied;
            }
            if (owned.expected_is_directory) {
                if (engine) |active| {
                    _ = active.invalidateSubtree(self.search_session_id, owned.path) catch {
                        self.recursive_search_failed = true;
                        return .rejected;
                    };
                } else {
                    self.recursive_search_failed = true;
                    return .rejected;
                }
            }
            _ = pruneConfirmedRemoval(self, owned.path, owned.expected_is_directory);
            if (engine) |active| {
                _ = active.reopenDirectory(self.search_session_id, owned.parent_path) catch {
                    self.recursive_search_failed = true;
                };
            }
        },
        .present => |observation| {
            const item = &self.recursive_results.items[indexed.position];
            item.bytes = @intCast(@min(observation.size, @as(u64, @intCast(std.math.maxInt(i64)))));
            item.mtime = observation.mtime_sec;
            item.mode = @intCast(observation.mode);
            item.ctime_sec = observation.identity.ctime_sec;
            item.ctime_nsec = observation.identity.ctime_nsec;
            item.birthtime_sec = observation.identity.birthtime_sec;
            item.birthtime_nsec = observation.identity.birthtime_nsec;
            item.birthtime_valid = observation.identity.birthtime_valid;
            if (self.recursive_result_index.getPtr(owned.path)) |entry| {
                entry.ctime_sec = observation.identity.ctime_sec;
                entry.ctime_nsec = observation.identity.ctime_nsec;
                entry.birthtime_sec = observation.identity.birthtime_sec;
                entry.birthtime_nsec = observation.identity.birthtime_nsec;
                entry.birthtime_valid = observation.identity.birthtime_valid;
                entry.parent_ctime_sec = observation.parent.ctime_sec;
                entry.parent_ctime_nsec = observation.parent.ctime_nsec;
                entry.parent_birthtime_sec = observation.parent.birthtime_sec;
                entry.parent_birthtime_nsec = observation.parent.birthtime_nsec;
                entry.parent_birthtime_valid = observation.parent.birthtime_valid;
            }
            self.recursive_search_dirty = true;
            if (observation.target_changed and owned.expected_is_directory) {
                if (engine) |active| {
                    _ = active.reopenDirectory(self.search_session_id, owned.path) catch {
                        self.recursive_search_failed = true;
                        return .rejected;
                    };
                }
            }
            if (observation.parent_changed) {
                if (engine) |active| {
                    _ = active.reopenDirectory(self.search_session_id, owned.parent_path) catch {
                        self.recursive_search_failed = true;
                        return .rejected;
                    };
                    refreshResultParentRevision(self, active, owned.path, owned.parent_path);
                }
            }
        },
        .replaced => |replacement| {
            switch (replacement.scope) {
                .root => {
                    if (replacement.observed) |_| {
                        restartRecursiveRoot(self);
                    } else {
                        markRecursiveRootUnavailable(self);
                    }
                    return .applied;
                },
                .parent => {
                    const observed = replacement.observed orelse {
                        self.recursive_search_failed = true;
                        return .rejected;
                    };
                    reconcileReplacedParent(self, owned.parent_path, observed);
                    return .applied;
                },
                .entry => {},
            }
            if (replacement.observation == null) {
                self.recursive_search_failed = true;
                return .rejected;
            }
            const observation = replacement.observation.?;
            const old_directory = owned.expected_is_directory;
            const mode_type = observation.mode & @import("c_gfx").S_IFMT;
            const new_directory = mode_type == @import("c_gfx").S_IFDIR;
            if (old_directory or new_directory) {
                const active = engine orelse {
                    self.recursive_search_failed = true;
                    return .rejected;
                };
                if (old_directory) {
                    if (new_directory) {
                        active.replaceDirectoryUnderParent(
                            self.search_session_id,
                            owned.path,
                            owned.parent_path,
                        ) catch {
                            self.recursive_search_failed = true;
                            return .rejected;
                        };
                    } else {
                        _ = active.invalidateSubtree(self.search_session_id, owned.path) catch {
                            self.recursive_search_failed = true;
                            return .rejected;
                        };
                    }
                    _ = pruneDescendants(self, owned.path);
                } else {
                    active.enqueueDirectoryUnderParent(
                        self.search_session_id,
                        owned.path,
                        owned.parent_path,
                    ) catch {
                        self.recursive_search_failed = true;
                        return .rejected;
                    };
                }
            }
            clearProjectedIdentity(self, owned.path);
            const current_index = self.recursive_result_index.get(owned.path) orelse {
                self.recursive_search_failed = true;
                return .rejected;
            };
            if (current_index.position >= self.recursive_results.items.len) {
                self.recursive_search_failed = true;
                return .rejected;
            }
            const item = &self.recursive_results.items[current_index.position];
            item.device_id = observation.identity.device;
            item.inode_id = observation.identity.inode;
            item.ctime_sec = observation.identity.ctime_sec;
            item.ctime_nsec = observation.identity.ctime_nsec;
            item.birthtime_sec = observation.identity.birthtime_sec;
            item.birthtime_nsec = observation.identity.birthtime_nsec;
            item.birthtime_valid = observation.identity.birthtime_valid;
            item.bytes = @intCast(@min(observation.size, @as(u64, @intCast(std.math.maxInt(i64)))));
            item.mtime = observation.mtime_sec;
            item.mode = @intCast(observation.mode);
            item.is_dir = new_directory;
            item.is_symlink = mode_type == @import("c_gfx").S_IFLNK;
            item.is_broken = false;
            if (self.recursive_result_index.getPtr(owned.path)) |entry| {
                entry.device = observation.identity.device;
                entry.inode = observation.identity.inode;
                entry.ctime_sec = observation.identity.ctime_sec;
                entry.ctime_nsec = observation.identity.ctime_nsec;
                entry.birthtime_sec = observation.identity.birthtime_sec;
                entry.birthtime_nsec = observation.identity.birthtime_nsec;
                entry.birthtime_valid = observation.identity.birthtime_valid;
                entry.parent_device_id = observation.parent.device;
                entry.parent_inode_id = observation.parent.inode;
                entry.parent_ctime_sec = observation.parent.ctime_sec;
                entry.parent_ctime_nsec = observation.parent.ctime_nsec;
                entry.parent_birthtime_sec = observation.parent.birthtime_sec;
                entry.parent_birthtime_nsec = observation.parent.birthtime_nsec;
                entry.parent_birthtime_valid = observation.parent.birthtime_valid;
            }
            self.recursive_search_dirty = true;
            if (observation.parent_changed) {
                if (engine) |active| {
                    _ = active.reopenDirectory(self.search_session_id, owned.parent_path) catch {
                        self.recursive_search_failed = true;
                        return .rejected;
                    };
                    refreshResultParentRevision(self, active, owned.path, owned.parent_path);
                }
            }
        },
        .inaccessible, .transient_failure => {
            self.recursive_search_failed = true;
            return .rejected;
        },
        .cancelled, .superseded => return .rejected,
    }
    return .applied;
}

fn refreshResultParentRevision(
    self: *App,
    engine: *@import("search_engine.zig").Engine,
    result_path: []const u8,
    parent_path: []const u8,
) void {
    const revision = engine.revisionForPath(self.search_session_id, parent_path) orelse {
        self.recursive_search_failed = true;
        return;
    };
    if (self.recursive_result_index.getPtr(result_path)) |indexed| {
        indexed.parent_revision = revision;
    } else {
        self.recursive_search_failed = true;
    }
}

/// A validated root replacement starts a fresh generation. The query and
/// root spelling stay intact, but no result from the previous root incarnation
/// may survive into the new projection.
fn restartRecursiveRoot(self: *App) void {
    const engine = self.search_engine orelse {
        markRecursiveRootUnavailable(self);
        return;
    };
    const root = self.recursive_root orelse {
        markRecursiveRootUnavailable(self);
        return;
    };

    self.validation_obligations.cancelSession(self.allocator, self.search_session_id);
    clearResults(self);
    self.recursive_search_running = false;
    self.recursive_search_paused = false;
    self.recursive_search_truncated = false;
    self.recursive_search_failed = false;
    self.recursive_result_limit = initial_result_limit;
    self.recursive_result_bytes = 0;
    self.recursive_result_reserved_slots = 0;
    self.recursive_next_projection_count = 32;

    const generation = engine.start(self.search_session_id, root) catch {
        markRecursiveRootUnavailable(self);
        return;
    };
    self.recursive_generation = generation;
    self.recursive_search_active = true;
    self.recursive_search_running = true;
    self.loading = true;
    self.loading_since = @import("app_draw.zig").nowMs();
    self.scan_notice_shown = false;
    self.recursive_search_dirty = true;
    if (self.selection_band == null and self.drag_origin == null and
        !self.wheel_glide.active())
    {
        self.recursive_search_dirty = false;
        self.rebuildView();
    }
}

/// A root that no longer resolves is not an empty successful search. Retire
/// all old results and traversal while preserving the user's query and path.
fn markRecursiveRootUnavailable(self: *App) void {
    if (self.search_engine) |engine| engine.cancel(self.search_session_id);
    self.validation_obligations.cancelSession(self.allocator, self.search_session_id);
    clearResults(self);
    self.recursive_search_running = false;
    self.recursive_search_paused = false;
    self.recursive_search_truncated = false;
    self.recursive_search_failed = true;
    self.loading = false;
    self.scan_notice_shown = false;
    self.recursive_search_dirty = true;
    self.setStatusNotice(tr("Search location is no longer available"), true);
    if (self.selection_band == null and self.drag_origin == null and
        !self.wheel_glide.active())
    {
        self.recursive_search_dirty = false;
        self.rebuildView();
    }
}

/// The validated target's parent directory itself is absent. Retire the
/// whole vanished namespace subtree, then reopen its surviving grandparent
/// so the search can discover the current sibling set without a root rescan.
fn reconcileAbsentParent(self: *App, parent_path: []const u8) void {
    const engine = self.search_engine orelse {
        self.recursive_search_failed = true;
        return;
    };
    const grandparent = std.fs.path.dirname(parent_path) orelse {
        self.recursive_search_failed = true;
        return;
    };
    _ = engine.invalidateSubtree(self.search_session_id, parent_path) catch {
        self.recursive_search_failed = true;
        return;
    };
    _ = pruneConfirmedRemoval(self, parent_path, true);
    _ = engine.reopenDirectory(self.search_session_id, grandparent) catch {
        self.recursive_search_failed = true;
    };
}

/// A parent replacement invalidates only that directory's descendants. The
/// replacement is rescheduled beneath its still-current parent; any matching
/// row for the directory itself is retained but loses old identity-bound UI
/// state.
fn reconcileReplacedParent(
    self: *App,
    parent_path: []const u8,
    observed: search_validation.Identity,
) void {
    const root = self.recursive_root orelse {
        self.recursive_search_failed = true;
        return;
    };
    if (std.mem.eql(u8, parent_path, root)) {
        restartRecursiveRoot(self);
        return;
    }
    const grandparent = std.fs.path.dirname(parent_path) orelse {
        self.recursive_search_failed = true;
        return;
    };
    const engine = self.search_engine orelse {
        self.recursive_search_failed = true;
        return;
    };
    engine.replaceDirectoryUnderParent(
        self.search_session_id,
        parent_path,
        grandparent,
    ) catch {
        self.recursive_search_failed = true;
        return;
    };

    _ = pruneDescendants(self, parent_path);
    if (self.recursive_result_index.get(parent_path)) |indexed| {
        if (indexed.position >= self.recursive_results.items.len) {
            self.recursive_search_failed = true;
            return;
        }
        clearProjectedIdentity(self, parent_path);
        const item = &self.recursive_results.items[indexed.position];
        item.device_id = observed.device;
        item.inode_id = observed.inode;
        item.ctime_sec = observed.ctime_sec;
        item.ctime_nsec = observed.ctime_nsec;
        item.birthtime_sec = observed.birthtime_sec;
        item.birthtime_nsec = observed.birthtime_nsec;
        item.birthtime_valid = observed.birthtime_valid;
        item.is_dir = true;
        item.is_symlink = false;
        item.is_broken = false;
        if (self.recursive_result_index.getPtr(parent_path)) |entry| {
            entry.device = observed.device;
            entry.inode = observed.inode;
            entry.ctime_sec = observed.ctime_sec;
            entry.ctime_nsec = observed.ctime_nsec;
            entry.birthtime_sec = observed.birthtime_sec;
            entry.birthtime_nsec = observed.birthtime_nsec;
            entry.birthtime_valid = observed.birthtime_valid;
        }
    }
    self.recursive_search_dirty = true;
}

pub fn finish(self: *App) void {
    if (!self.recursive_search_active) return;
    if (!self.recursive_search_running and !self.recursive_search_truncated) return;
    self.recursive_search_running = false;
    self.recursive_search_paused = false;
    self.loading = false;
    self.scan_notice_shown = false;
    if (self.recursive_search_truncated) {
        self.setStatusNotice(tr("Search reached a safety limit; results may be incomplete"), true);
    } else if (self.recursive_search_failed) {
        self.setStatusNotice(tr("Some folders could not be searched"), true);
    }
    self.recursive_search_dirty = true;
    self.invalidate();
}

pub fn deinit(self: *App) void {
    self.validation_obligations.deinit(self.allocator);
    if (self.search_engine) |engine| {
        if (self.search_session_id != 0) engine.closeSession(self.search_session_id);
    }
    clearResults(self);
    self.recursive_results.deinit(self.allocator);
    clearIdentity(self);
    self.recursive_search_active = false;
    self.recursive_search_running = false;
    self.recursive_search_paused = false;
}

/// Resume recursive traversal when the user approaches the end of the
/// currently projected results. The engine retains queued directories and
/// open worker continuations while paused.
pub fn requestMoreIfNearEnd(self: *App) void {
    if (!self.recursive_search_active or !self.recursive_search_running or
        !self.recursive_search_paused)
        return;

    const viewport = @max(1, self.contentBottom() - self.viewTop());
    const lookahead = @max(viewport * 2, self.rowHeight() * 32);
    if (self.maxScroll() - self.scroll_y > lookahead) return;

    self.recursive_result_limit = self.recursive_results.items.len + additional_result_limit;
    self.recursive_search_paused = false;
    if (self.search_engine) |engine| engine.resumeSession(self.search_session_id);
}

fn rebuildCurrentListing(self: *App) void {
    if (self.snapshot != null) {
        self.rebuildView();
    } else {
        self.cancelDrag();
        self.dismissMenu();
        self.view_revision +%= 1;
        self.last_click_index = null;
        self.last_open_index = null;
        self.items.clearRetainingCapacity();
        self.invalidate();
    }
}

const Item = @import("worker.zig").Item;

/// Preserve the existing logical memory charge, including its three-byte
/// string overhead. Insertion and removal must use the same calculation.
fn resultCharge(name_len: usize, label_len: usize, path_len: usize) usize {
    // ArrayList growth can temporarily retain old and new allocations; charge
    // three Item slots per live result to cover both capacities at peak.
    return 3 * @sizeOf(Item) + name_len + label_len + path_len + 3;
}

fn resultPayloadCharge(name_len: usize, label_len: usize, path_len: usize) usize {
    return name_len + label_len + path_len + 3;
}

/// Transactionally admits a fully allocated candidate. On error, ownership
/// remains with the caller and neither the result array nor index gains an
/// entry. Capacity changes are harmless; logical state and accounting do not
/// change until both reservations have succeeded.
fn admitResult(
    self: *App,
    entry: @import("io_discovery.zig").SearchEntry,
    device_id: u64,
    inode_id: u64,
    parent_device_id: u64,
    parent_inode_id: u64,
    parent_ctime_sec: i64,
    parent_ctime_nsec: i64,
    parent_birthtime_sec: i64,
    parent_birthtime_nsec: i64,
    parent_birthtime_valid: bool,
    parent_revision: u64,
    name: []u8,
    label: []u8,
    path: [:0]u8,
) !void {
    const payload = resultPayloadCharge(name.len, label.len, path.len);
    const needed = self.recursive_results.items.len + 1;
    const additional_slots = needed -| self.recursive_result_reserved_slots;
    const reservation = additional_slots * (3 * @sizeOf(Item) + result_index_charge);
    if (payload +| reservation > max_result_memory_bytes -| self.recursive_result_bytes)
        return error.ResultMemoryLimit;

    // Keep the reservation even if either allocation fails: the first
    // allocation may already have grown before the second fails.
    self.recursive_result_reserved_slots += additional_slots;
    self.recursive_result_bytes += reservation;
    try self.recursive_results.ensureUnusedCapacity(self.allocator, 1);
    try self.recursive_result_index.ensureTotalCapacity(
        self.allocator,
        self.recursive_result_index.count() + 1,
    );

    const position = self.recursive_results.items.len;
    self.recursive_results.appendAssumeCapacity(.{
        .name = name,
        .label = label,
        .path = path,
        .is_dir = entry.kind == .directory,
        .is_symlink = entry.is_symlink,
        .is_broken = false,
        .bytes = @intCast(@min(
            entry.metadata.size,
            @as(u64, @intCast(std.math.maxInt(i64))),
        )),
        .mtime = entry.metadata.mtime_sec,
        .mode = @intCast(entry.metadata.mode),
        .icon_name = "",
        .device_id = device_id,
        .inode_id = inode_id,
        .ctime_sec = entry.metadata.ctime_sec,
        .ctime_nsec = entry.metadata.ctime_nsec,
        .birthtime_sec = entry.metadata.birthtime_sec,
        .birthtime_nsec = entry.metadata.birthtime_nsec,
        .birthtime_valid = entry.metadata.birthtime_valid,
    });
    self.recursive_result_index.putAssumeCapacity(path, .{
        .position = position,
        .device = device_id,
        .inode = inode_id,
        .ctime_sec = entry.metadata.ctime_sec,
        .ctime_nsec = entry.metadata.ctime_nsec,
        .birthtime_sec = entry.metadata.birthtime_sec,
        .birthtime_nsec = entry.metadata.birthtime_nsec,
        .birthtime_valid = entry.metadata.birthtime_valid,
        .parent_identity_valid = true,
        .parent_device_id = parent_device_id,
        .parent_inode_id = parent_inode_id,
        .parent_ctime_sec = parent_ctime_sec,
        .parent_ctime_nsec = parent_ctime_nsec,
        .parent_birthtime_sec = parent_birthtime_sec,
        .parent_birthtime_nsec = parent_birthtime_nsec,
        .parent_birthtime_valid = parent_birthtime_valid,
        .parent_revision = parent_revision,
    });
    self.recursive_result_bytes += payload;

}

/// Removing a row is itself an accepted publication for that path: an
/// indexed obligation whose row is gone has nothing left to reconcile. An
/// in-flight attempt for it then matches no obligation when it completes.
/// Traversed-directory obligations are unaffected; they follow the scheduler.
fn resolveRemovedRowObligations(self: *App, path: []const u8) void {
    _ = self.validation_obligations.resolvePath(
        self.allocator,
        self.search_session_id,
        self.recursive_generation,
        path,
        .indexed,
    );
}

fn freeResult(allocator: std.mem.Allocator, item: Item) void {
    allocator.free(item.name);
    allocator.free(item.label);
    freeSentinel(allocator, item.path);
}

/// Match already-resolved absolute namespace paths, not filesystem objects.
/// Callers must resolve ambiguous aliases separately. Do not collapse dot
/// components or follow symlinks here.
pub fn removalMatches(scope: []const u8, recursive: bool, path: []const u8) bool {
    if (scope.len == 0 or scope[0] != '/' or path.len == 0 or path[0] != '/') return false;
    const trimmed = std.mem.trimEnd(u8, scope, "/");
    const root = if (trimmed.len == 0) "/" else trimmed;
    if (std.mem.eql(u8, root, path)) return true;
    if (!recursive) return false;
    if (std.mem.eql(u8, root, "/")) return true;
    return path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == '/';
}

/// Pure result-collection operation. The future consumer must establish
/// confirmed removal and publication ordering before calling this function.
/// Stable single-pass compaction; no allocations or repeated orderedRemove.
pub fn pruneConfirmedRemoval(self: *App, scope: []const u8, recursive: bool) usize {
    var kept: usize = 0;
    var removed_before_cursor: usize = 0;
    const items = self.recursive_results.items;
    for (items, 0..) |item, position| {
        if (removalMatches(scope, recursive, item.path)) {
            if (position < self.mutation_reconcile_cursor)
                removed_before_cursor += 1;
            const indexed = self.recursive_result_index.fetchRemove(item.path);
            resolveRemovedRowObligations(self, item.path);
            self.recursive_result_bytes -= resultPayloadCharge(item.name.len, item.label.len, item.path.len);
            if (indexed == null) {
                self.recursive_search_failed = true;
            }
            freeResult(self.allocator, item);
        } else {
            items[kept] = item;
            if (self.recursive_result_index.getPtr(item.path)) |indexed| {
                indexed.position = kept;
            } else {
                self.recursive_search_failed = true;
            }
            kept += 1;
        }
    }
    const removed = items.len - kept;
    self.recursive_results.items.len = kept;
    self.mutation_reconcile_cursor -= @min(self.mutation_reconcile_cursor, removed_before_cursor);
    if (removed != 0) self.recursive_search_dirty = true;
    return removed;
}

pub const ResultIndexEntry = struct {
    position: usize,
    device: u64,
    inode: u64,
    ctime_sec: i64 = 0,
    ctime_nsec: i64 = 0,
    birthtime_sec: i64 = 0,
    birthtime_nsec: i64 = 0,
    birthtime_valid: bool = false,
    parent_identity_valid: bool = false,
    parent_device_id: u64 = 0,
    parent_inode_id: u64 = 0,
    parent_ctime_sec: i64 = 0,
    parent_ctime_nsec: i64 = 0,
    parent_birthtime_sec: i64 = 0,
    parent_birthtime_nsec: i64 = 0,
    parent_birthtime_valid: bool = false,
    parent_revision: u64 = 0,
};

fn sameIncarnation(indexed: ResultIndexEntry, metadata: @import("io_tree.zig").Metadata) bool {
    const device = metadata.device_id orelse return false;
    const inode = metadata.inode_id orelse return false;
    if (indexed.device != device or indexed.inode != inode) return false;
    if (indexed.birthtime_valid != metadata.birthtime_valid) return false;
    if (indexed.birthtime_valid) {
        return indexed.birthtime_sec == metadata.birthtime_sec and
            indexed.birthtime_nsec == metadata.birthtime_nsec;
    }
    // On filesystems without birth-time support, retain the conservative
    // ctime fallback to avoid treating rapid inode reuse as continuity.
    return indexed.ctime_sec == metadata.ctime_sec and
        indexed.ctime_nsec == metadata.ctime_nsec;
}

fn sameParentIncarnation(indexed: ResultIndexEntry, result: search_worker.Result) bool {
    if (indexed.parent_device_id != result.directory_device_id or
        indexed.parent_inode_id != result.directory_inode_id)
        return false;
    if (indexed.parent_birthtime_valid != result.directory_birthtime_valid) return false;
    if (indexed.parent_birthtime_valid) {
        return indexed.parent_birthtime_sec == result.directory_birthtime_sec and
            indexed.parent_birthtime_nsec == result.directory_birthtime_nsec;
    }
    return indexed.parent_ctime_sec == result.directory_ctime_sec and
        indexed.parent_ctime_nsec == result.directory_ctime_nsec;
}

fn resultIndexConsistent(self: *const App) bool {
    if (self.recursive_result_index.count() != self.recursive_results.items.len) return false;
    for (self.recursive_results.items, 0..) |item, position| {
        const indexed = self.recursive_result_index.get(item.path) orelse return false;
        if (indexed.position != position or indexed.device != item.device_id or indexed.inode != item.inode_id or
            indexed.ctime_sec != item.ctime_sec or indexed.ctime_nsec != item.ctime_nsec or
            indexed.birthtime_sec != item.birthtime_sec or indexed.birthtime_nsec != item.birthtime_nsec or
            indexed.birthtime_valid != item.birthtime_valid or !indexed.parent_identity_valid)
            return false;
    }
    // Verify borrowed-key ownership in one map pass. A nested scan per result
    // would turn this invariant checker quadratic on large result sets.
    var iterator = self.recursive_result_index.iterator();
    while (iterator.next()) |entry| {
        const position = entry.value_ptr.position;
        if (position >= self.recursive_results.items.len) return false;
        const path = self.recursive_results.items[position].path;
        if (!std.mem.eql(u8, entry.key_ptr.*, path) or
            @intFromPtr(entry.key_ptr.*.ptr) != @intFromPtr(path.ptr))
            return false;
    }
    return true;
}

/// Return the direct child component only for strict descendants of that
/// child. A replacement row itself is not retired.
fn descendantChild(parent: []const u8, path: []const u8) ?[]const u8 {
    if (!removalMatches(parent, true, path) or std.mem.eql(u8, parent, path)) return null;
    const trimmed = std.mem.trimEnd(u8, parent, "/");
    const offset = trimmed.len + 1;
    if (offset >= path.len) return null;
    const relative = path[offset..];
    const slash = std.mem.indexOfScalar(u8, relative, '/') orelse return null;
    if (slash == 0) return null;
    return relative[0..slash];
}

/// Fixed open-addressed set of borrowed names. Normal worker batches
/// occupy at most half the slots; no heap allocation or rehash is needed.
const ReplacementNames = struct {
    const capacity = std.math.ceilPowerOfTwo(usize, search_worker.batch_size * 2) catch unreachable;
    slots: [capacity]?[]const u8 = @splat(null),
    count: usize = 0,

    fn insert(self: *ReplacementNames, name: []const u8) bool {
        var index: usize = @intCast(std.hash.Wyhash.hash(0, name) & (capacity - 1));
        for (0..capacity) |_| {
            if (self.slots[index]) |existing| {
                if (std.mem.eql(u8, existing, name)) return true;
            } else {
                self.slots[index] = name;
                self.count += 1;
                return true;
            }
            index = (index + 1) & (capacity - 1);
        }
        return false;
    }

    fn contains(self: *const ReplacementNames, name: []const u8) bool {
        var index: usize = @intCast(std.hash.Wyhash.hash(0, name) & (capacity - 1));
        for (0..capacity) |_| {
            const existing = self.slots[index] orelse return false;
            if (std.mem.eql(u8, existing, name)) return true;
            index = (index + 1) & (capacity - 1);
        }
        return false;
    }
};

/// All replacement entries in a worker batch share the same parent.
/// Borrow names for this callback only; compact the result array once.
fn pruneBatchReplacements(self: *App, parent: []const u8, entries: []const @import("io_discovery.zig").SearchEntry) void {
    var names: ReplacementNames = .{};
    for (entries) |entry| {
        if (!entry.identity_replaced or entry.kind == .unavailable or
            entry.metadata.device_id == null or entry.metadata.inode_id == null) continue;
        if (!names.insert(entry.name)) {
            // Defensive fallback for oversized synthetic batches.
            pruneReplacementChild(self, parent, entry.name);
        }
    }
    if (names.count == 0) return;
    compactReplacementChildren(self, parent, &names, null);
}

fn pruneReplacementChild(self: *App, parent: []const u8, name: []const u8) void {
    compactReplacementChildren(self, parent, null, name);
}

fn compactReplacementChildren(self: *App, parent: []const u8, names: ?*const ReplacementNames, single: ?[]const u8) void {
    var kept: usize = 0;
    var removed_before_cursor: usize = 0;
    const items = self.recursive_results.items;
    for (items, 0..) |item, position| {
        const child = descendantChild(parent, item.path);
        const remove = if (child) |name|
            if (names) |map| map.contains(name) else std.mem.eql(u8, name, single.?)
        else false;
        if (remove) {
            if (position < self.mutation_reconcile_cursor) removed_before_cursor += 1;
            const indexed = self.recursive_result_index.fetchRemove(item.path);
            resolveRemovedRowObligations(self, item.path);
            self.recursive_result_bytes -= resultPayloadCharge(item.name.len, item.label.len, item.path.len);
            if (indexed == null) self.recursive_search_failed = true;
            freeResult(self.allocator, item);
        } else {
            items[kept] = item;
            if (self.recursive_result_index.getPtr(item.path)) |indexed| {
                indexed.position = kept;
            } else {
                self.recursive_search_failed = true;
            }
            kept += 1;
        }
    }
    if (kept != items.len) self.recursive_search_dirty = true;
    self.recursive_results.items.len = kept;
    self.mutation_reconcile_cursor -= @min(self.mutation_reconcile_cursor, removed_before_cursor);
}

test "replacement batch child matching preserves rows and sibling boundaries" {
    try std.testing.expectEqualStrings("a", descendantChild("/root", "/root/a/needle").?);
    try std.testing.expectEqualStrings("ab", descendantChild("/root", "/root/ab/needle").?);
    try std.testing.expectEqualStrings("a", descendantChild("/", "/a/needle").?);
    try std.testing.expectEqualStrings("a", descendantChild("/root/", "/root/a/needle").?);
    try std.testing.expect(descendantChild("/root", "/root/a") == null);
    try std.testing.expect(descendantChild("/root", "/rooted/a/needle") == null);
}

/// Remove only descendants of a replaced directory, retaining the
/// replacement row itself. Stable compaction keeps the persistent index
/// positions synchronized without rebuilding the hash map.
fn pruneDescendants(self: *App, directory: []const u8) usize {
    var kept: usize = 0;
    var removed_before_cursor: usize = 0;
    const items = self.recursive_results.items;
    for (items, 0..) |item, position| {
        const descendant = !std.mem.eql(u8, directory, item.path) and
            removalMatches(directory, true, item.path);
        if (descendant) {
            if (position < self.mutation_reconcile_cursor) removed_before_cursor += 1;
            const indexed = self.recursive_result_index.fetchRemove(item.path);
            resolveRemovedRowObligations(self, item.path);
            self.recursive_result_bytes -= resultPayloadCharge(item.name.len, item.label.len, item.path.len);
            if (indexed == null) {
                self.recursive_search_failed = true;
            }
            freeResult(self.allocator, item);
        } else {
            items[kept] = item;
            if (self.recursive_result_index.getPtr(item.path)) |indexed| {
                indexed.position = kept;
            } else {
                self.recursive_search_failed = true;
            }
            kept += 1;
        }
    }
    const removed = items.len - kept;
    self.recursive_results.items.len = kept;
    self.mutation_reconcile_cursor -= @min(self.mutation_reconcile_cursor, removed_before_cursor);
    if (removed != 0) self.recursive_search_dirty = true;
    return removed;
}

/// Drop UI state associated with a path before its filesystem identity is
/// replaced. The next projection rebuild must not carry selection, focus,
/// anchor or click state from the old object to its replacement.
fn clearProjectedIdentity(self: *App, path: []const u8) void {
    var invalidated_index: ?usize = null;
    for (self.items.items, 0..) |*item, index| {
        if (!std.mem.eql(u8, item.path, path)) continue;
        const was_selected = item.selected;
        if (self.menu == .file and was_selected) {
            self.dismissMenu();
            interactionChanged(self);
        }
        if (self.search_pressed_index == index or (was_selected and self.search_pressed_index != null)) {
            self.cancelDrag();
            self.last_click_index = null;
            interactionChanged(self);
        }
        // Keep the band's original selection from restoring a retired row.
        if (self.selection_band != null and was_selected) {
            @import("app_pointer.zig").restoreSelectionBand(self);
            self.cancelDrag();
            interactionChanged(self);
        }
        item.selected = false;
        item.selected_before_band = false;
        item.selection_fill = .{};
        item.selection_border = .{};
        invalidated_index = index;
        break;
    }
    if (invalidated_index) |index| {
        if (self.focused_index == index) self.focused_index = null;
        if (self.selection_anchor == index) self.selection_anchor = null;
        if (self.last_click_index == index) self.last_click_index = null;
        if (self.last_open_index == index) self.last_open_index = null;
    }
}

fn clearResults(self: *App) void {
    // Release borrowed keys before releasing their backing strings.
    self.recursive_result_index.deinit(self.allocator);
    self.recursive_result_index = .empty;
    for (self.recursive_results.items) |item| freeResult(self.allocator, item);
    self.recursive_results.deinit(self.allocator);
    self.recursive_results = .empty;
    self.recursive_result_bytes = 0;
    self.recursive_result_reserved_slots = 0;
}

/// allocPrintSentinel allocates one byte beyond the visible slice length.
/// Preserve that allocation size when freeing paths stored as []const u8.
fn freeSentinel(allocator: std.mem.Allocator, value: []const u8) void {
    allocator.free(value.ptr[0 .. value.len + 1]);
}

fn clearIdentity(self: *App) void {
    if (self.recursive_query) |query| self.allocator.free(query);
    if (self.recursive_root) |root| self.allocator.free(root);
    self.recursive_query = null;
    self.recursive_root = null;
    self.recursive_generation = 0;
}

test "recursive search includes hidden entries and reports unavailable metadata" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();

    var app: App = undefined;
    app.mutation_reconcile_cursor = 0;
    app.validation_obligations = .{};
    defer app.validation_obligations.deinit(allocator);
    app.search_session_id = 1;
    app.recursive_generation = 1;
    app.allocator = allocator;
    app.search_session_id = session_id;
    app.recursive_generation = lease.generation;
    app.recursive_search_active = true;
    app.recursive_search_running = true;
    app.recursive_search_paused = false;
    app.recursive_search_failed = false;
    app.recursive_search_truncated = false;
    app.recursive_search_dirty = false;
    app.recursive_result_limit = initial_result_limit;
    app.recursive_result_bytes = 0;
    app.recursive_result_reserved_slots = 0;
    app.recursive_next_projection_count = 2;
    app.loading = true;
    app.scan_notice_shown = true;
    app.show_hidden = false;
    app.recursive_results = .empty;
    app.recursive_result_index = .empty;
    app.recursive_query = try allocator.dupe(u8, "needle");
    app.recursive_root = try allocator.dupe(u8, "/root");

    defer {
        clearResults(&app);
        app.recursive_results.deinit(allocator);
        clearIdentity(&app);
    }

    const discovery = @import("io_discovery.zig");
    var batch: discovery.SearchBatch = .{ .allocator = allocator };
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, ".needle-file"),
        .kind = .other,
        .metadata = .{ .device_id = 1, .inode_id = 2 },
    });
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "needle-child"),
        .kind = .other,
        .metadata = .{ .device_id = 1, .inode_id = 3 },
    });
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "needle-unavailable"),
        .kind = .unavailable,
    });

    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = batch,
        .directory_path = try allocator.dupeSentinel(u8, "/root/.hidden", 0),
        .directory_device_id = 1,
        .directory_inode_id = 1,
        .directory_identity_valid = true,
    });

    try std.testing.expectEqual(@as(usize, 2), app.recursive_results.items.len);
    try std.testing.expectEqualStrings(".hidden/.needle-file", app.recursive_results.items[0].label);
    try std.testing.expectEqualStrings(".hidden/needle-child", app.recursive_results.items[1].label);
    try std.testing.expect(app.recursive_search_dirty);
    try std.testing.expect(app.recursive_search_failed);
}

test "recursive search matches entry names, not containing directory names" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();

    var app: App = undefined;
    app.mutation_reconcile_cursor = 0;
    app.validation_obligations = .{};
    defer app.validation_obligations.deinit(allocator);
    app.search_session_id = 1;
    app.recursive_generation = 1;
    app.allocator = allocator;
    app.search_session_id = session_id;
    app.recursive_generation = lease.generation;
    app.recursive_search_active = true;
    app.recursive_search_running = true;
    app.recursive_search_paused = false;
    app.recursive_search_failed = false;
    app.recursive_search_truncated = false;
    app.recursive_search_dirty = false;
    app.recursive_result_limit = initial_result_limit;
    app.recursive_result_bytes = 0;
    app.recursive_result_reserved_slots = 0;
    app.recursive_next_projection_count = 32;
    app.recursive_results = .empty;
    app.recursive_result_index = .empty;
    app.recursive_query = try allocator.dupe(u8, "needle");
    app.recursive_root = try allocator.dupe(u8, "/root");

    defer {
        clearResults(&app);
        app.recursive_results.deinit(allocator);
        clearIdentity(&app);
    }

    const discovery = @import("io_discovery.zig");
    var batch: discovery.SearchBatch = .{ .allocator = allocator };
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "ordinary-file.txt"),
        .kind = .other,
        .metadata = .{ .device_id = 1, .inode_id = 2 },
    });

    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = batch,
        .directory_path = try allocator.dupeSentinel(u8, "/root/needle-folder", 0),
        .directory_device_id = 1,
        .directory_inode_id = 1,
        .directory_identity_valid = true,
    });

    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
    try std.testing.expect(!app.recursive_search_dirty);
    try std.testing.expect(!app.recursive_search_failed);
}

test "recursive search retains more than five thousand matches within its memory budget" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();

    var app: App = undefined;
    app.mutation_reconcile_cursor = 0;
    app.validation_obligations = .{};
    defer app.validation_obligations.deinit(allocator);
    app.search_session_id = 1;
    app.recursive_generation = 1;
    app.allocator = allocator;
    app.search_session_id = session_id;
    app.recursive_generation = lease.generation;
    app.recursive_search_active = true;
    app.recursive_search_running = false;
    app.recursive_search_paused = false;
    app.recursive_search_failed = false;
    app.recursive_search_truncated = false;
    app.recursive_search_dirty = false;
    app.recursive_result_limit = initial_result_limit;
    app.recursive_result_bytes = 0;
    app.recursive_result_reserved_slots = 0;
    app.recursive_next_projection_count = 32;
    app.loading = true;
    app.scan_notice_shown = true;
    app.recursive_results = .empty;
    app.recursive_result_index = .empty;
    app.recursive_query = try allocator.dupe(u8, "needle");
    app.recursive_root = try allocator.dupe(u8, "/root");

    defer {
        clearResults(&app);
        app.recursive_results.deinit(allocator);
        clearIdentity(&app);
    }

    var batch: @import("io_discovery.zig").SearchBatch = .{ .allocator = allocator };
    // Ownership moves into acceptResult, including on admission failure.
    for (0..5001) |index| {
        const name = try std.fmt.allocPrint(allocator, "needle-{d}.txt", .{index});
        batch.entries.append(allocator, .{
            .name = name,
            .kind = .other,
            .metadata = .{ .device_id = 1, .inode_id = @as(u64, @intCast(index + 1)) },
        }) catch |err| {
            allocator.free(name);
            return err;
        };
    }

    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = batch,
        .directory_path = try allocator.dupeSentinel(u8, "/root", 0),
        .directory_device_id = 1,
        .directory_inode_id = 1,
        .directory_identity_valid = true,
    });

    try std.testing.expectEqual(@as(usize, 5001), app.recursive_results.items.len);
    try std.testing.expect(app.recursive_result_bytes < max_result_memory_bytes);
    try std.testing.expect(!app.recursive_search_truncated);
    try std.testing.expect(app.recursive_search_dirty);
}

test "confirmed removal matches component boundaries and exact entries" {
    try std.testing.expect(removalMatches("/root/a", true, "/root/a"));
    try std.testing.expect(removalMatches("/root/a/", true, "/root/a/child"));
    try std.testing.expect(!removalMatches("/root/a", true, "/root/ab"));
    try std.testing.expect(!removalMatches("/root/a", false, "/root/a/child"));
    try std.testing.expect(removalMatches("/", true, "/root/a"));
    try std.testing.expect(!removalMatches("/", false, "/root/a"));
    try std.testing.expect(!removalMatches("", true, "/root/a"));
    try std.testing.expect(!removalMatches("root", true, "/root/a"));
    try std.testing.expect(!removalMatches("/", true, "relative"));
}

test "confirmed removal compacts owned results and preserves exact accounting" {
    const allocator = std.testing.allocator;
    var app: App = undefined;
    app.mutation_reconcile_cursor = 0;
    app.validation_obligations = .{};
    defer app.validation_obligations.deinit(allocator);
    app.search_session_id = 1;
    app.recursive_generation = 1;
    app.allocator = allocator;
    app.recursive_results = .empty;
    app.recursive_result_index = .empty;
    app.recursive_result_bytes = 0;
    app.recursive_result_reserved_slots = 0;
    app.recursive_search_dirty = false;
    app.recursive_search_failed = false;
    defer {
        clearResults(&app);
        app.recursive_results.deinit(allocator);
    }

    const paths = [_][]const u8{ "/root/keep", "/root/a", "/root/a/child", "/root/ab", "/root/a/deep/file" };
    for (paths) |path| {
        const name = try allocator.dupe(u8, std.fs.path.basename(path));
        errdefer allocator.free(name);
        const label = try allocator.dupe(u8, path[6..]);
        errdefer allocator.free(label);
        const owned_path = try allocator.dupeSentinel(u8, path, 0);
        errdefer allocator.free(owned_path);
        try app.recursive_results.append(allocator, .{
            .name = name,
            .label = label,
            .path = owned_path,
            .is_dir = false,
            .is_symlink = false,
            .is_broken = false,
            .bytes = 0,
            .mtime = 0,
            .mode = 0,
            .icon_name = "",
        });
        try app.recursive_result_index.put(allocator, owned_path, .{ .position = app.recursive_results.items.len - 1, .device = 1, .inode = @intCast(app.recursive_results.items.len) });
        app.recursive_result_bytes += resultCharge(name.len, label.len, owned_path.len) + result_index_charge;
        app.recursive_result_reserved_slots += 1;
    }
    // Indexed obligations on removed rows are satisfied by the removal; the
    // kept row's and a traversed-directory obligation are untouched.
    const Key = @import("search_validation_obligations.zig").Key;
    const obligation_paths = [_][]const u8{ "/root/a/child", "/root/keep" };
    for (obligation_paths) |path| try app.validation_obligations.reserve(allocator, Key{
        .session_id = 1, .generation = 1, .mutation_revision = 1, .parent_revision = 1,
        .path = path, .kind = .indexed,
    });
    try app.validation_obligations.reserve(allocator, .{
        .session_id = 1, .generation = 1, .mutation_revision = 1, .parent_revision = 1,
        .target_revision = 1, .path = "/root/a", .kind = .traversed_directory,
    });
    try std.testing.expectEqual(@as(usize, 0), pruneConfirmedRemoval(&app, "/root/missing", true));
    try std.testing.expect(!app.recursive_search_dirty);
    try std.testing.expectEqual(@as(usize, 3), pruneConfirmedRemoval(&app, "/root/a", true));
    try std.testing.expectEqual(@as(usize, 2), app.validation_obligations.count);
    try std.testing.expectEqual(@as(usize, 0), app.validation_obligations.resolvePath(allocator, 1, 1, "/root/a/child", .indexed));
    try std.testing.expect(app.recursive_search_dirty);
    try std.testing.expectEqual(@as(usize, 2), app.recursive_results.items.len);
    try std.testing.expectEqualStrings("/root/keep", app.recursive_results.items[0].path);
    try std.testing.expectEqualStrings("/root/ab", app.recursive_results.items[1].path);
    const retained = paths.len * (3 * @sizeOf(Item) + result_index_charge);
    var expected: usize = retained;
    for (app.recursive_results.items) |item| expected += resultPayloadCharge(item.name.len, item.label.len, item.path.len);
    try std.testing.expectEqual(expected, app.recursive_result_bytes);
    try std.testing.expectEqual(@as(usize, 2), pruneConfirmedRemoval(&app, "/", true));
    try std.testing.expectEqual(retained, app.recursive_result_bytes);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
}


test "recursive result descendant pruning preserves index positions and accounting" {
    const allocator = std.testing.allocator;
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .recursive_search_active = true,
    };
    defer app.items_arena.deinit();
    defer app.recursive_results.deinit(allocator);
    defer clearResults(&app);
    defer app.search.text.deinit(allocator);

    const paths = [_][]const u8{
        "/root/dir",
        "/root/dir/child.txt",
        "/root/sibling.txt",
        "/root/dir2/child.txt",
    };
    for (paths, 0..) |path, position| {
        const name = try allocator.dupe(u8, std.fs.path.basename(path));
        const label = try allocator.dupe(u8, std.fs.path.basename(path));
        const owned_path = try allocator.dupeSentinel(u8, path, 0);
        try app.recursive_results.append(allocator, .{
            .name = name,
            .label = label,
            .path = owned_path,
            .is_dir = position == 0,
            .is_symlink = false,
            .is_broken = false,
            .bytes = 0,
            .mtime = 0,
            .icon_name = "",
            .device_id = 1,
            .inode_id = @intCast(position + 1),
        });
        try app.recursive_result_index.put(allocator, owned_path, .{
            .position = position,
            .device = 1,
            .inode = @intCast(position + 1),
            .parent_identity_valid = true,
            .parent_device_id = 2,
            .parent_inode_id = 3,
            .parent_ctime_sec = 4,
            .parent_ctime_nsec = 5,
        });
        app.recursive_result_bytes += resultCharge(name.len, label.len, owned_path.len) + result_index_charge;
        app.recursive_result_reserved_slots += 1;
    }

    app.mutation_reconcile_cursor = 2;
    try std.testing.expectEqual(@as(usize, 1), pruneDescendants(&app, "/root/dir"));
    try std.testing.expectEqual(@as(usize, 1), app.mutation_reconcile_cursor);
    try std.testing.expectEqual(@as(usize, 3), app.recursive_results.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.recursive_result_index.count());

    for (app.recursive_results.items, 0..) |item, position| {
        const indexed = app.recursive_result_index.get(item.path) orelse return error.MissingIndexEntry;
        try std.testing.expectEqual(position, indexed.position);
    }
    try std.testing.expect(app.recursive_result_index.get("/root/dir") != null);
    try std.testing.expect(app.recursive_result_index.get("/root/sibling.txt") != null);
    try std.testing.expect(app.recursive_result_index.get("/root/dir2/child.txt") != null);
    try std.testing.expect(app.recursive_result_index.get("/root/dir/child.txt") == null);

    // A missing replacement must not change the cursor.
    compactReplacementChildren(&app, "/root", null, "missing");
    try std.testing.expectEqual(@as(usize, 1), app.mutation_reconcile_cursor);

    var expected_bytes: usize = paths.len * (3 * @sizeOf(Item) + result_index_charge);
    for (app.recursive_results.items) |item| {
        expected_bytes += resultPayloadCharge(item.name.len, item.label.len, item.path.len);
    }
    try std.testing.expectEqual(expected_bytes, app.recursive_result_bytes);
    try std.testing.expect(resultIndexConsistent(&app));

    try std.testing.expectEqual(@as(usize, 1), pruneConfirmedRemoval(&app, "/root/sibling.txt", false));
    try std.testing.expect(resultIndexConsistent(&app));
    try std.testing.expectEqual(@as(usize, 2), app.recursive_results.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.recursive_result_index.count());
    expected_bytes = paths.len * (3 * @sizeOf(Item) + result_index_charge);
    for (app.recursive_results.items) |item| {
        expected_bytes += resultPayloadCharge(item.name.len, item.label.len, item.path.len);
    }
    try std.testing.expectEqual(expected_bytes, app.recursive_result_bytes);

    clearResults(&app);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.capacity);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_result_index.count());
    try std.testing.expectEqual(@as(usize, 0), app.recursive_result_bytes);
}


test "recursive result storage reservation is reused across repeated pruning" {
    const allocator = std.testing.allocator;
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .recursive_search_active = true,
    };
    defer app.items_arena.deinit();
    defer clearResults(&app);
    const retained = 3 * @sizeOf(Item) + result_index_charge;
    const entry: @import("io_discovery.zig").SearchEntry = .{
        .name = undefined,
        .kind = .other,
        .metadata = .{ .size = 12, .device_id = 4, .inode_id = 9 },
    };
    for (0..1024) |_| {
        const name = try allocator.dupe(u8, "needle.txt");
        const label = try allocator.dupe(u8, "needle.txt");
        const path = try allocator.dupeSentinel(u8, "/root/needle.txt", 0);
        admitResult(&app, entry, 4, 9, 11, 12, 13, 14, 0, 0, false, 0, name, label, path) catch |err| {
            allocator.free(name);
            allocator.free(label);
            freeSentinel(allocator, path);
            return err;
        };
        try std.testing.expectEqual(retained + resultPayloadCharge(name.len, label.len, path.len), app.recursive_result_bytes);
        try std.testing.expectEqual(@as(usize, 1), pruneConfirmedRemoval(&app, "/root/needle.txt", false));
        try std.testing.expectEqual(retained, app.recursive_result_bytes);
        try std.testing.expectEqual(@as(usize, 1), app.recursive_result_reserved_slots);
        try std.testing.expect(resultIndexConsistent(&app));
    }
    clearResults(&app);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_result_bytes);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_result_reserved_slots);
}

test "recursive result admission rolls back both structures on reservation failures" {
    var induced: usize = 0;
    for (0..2) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const allocator = failing.allocator();
        var app = App{
            .allocator = allocator,
            .io = undefined,
            .environ = undefined,
            .theme_cfg = undefined,
            .worker = undefined,
            .history = .{ .allocator = allocator, .current = "/" },
            .home_dir = "/",
            .items_arena = std.heap.ArenaAllocator.init(allocator),
            .recursive_search_active = true,
        };
        defer app.items_arena.deinit();
        defer app.recursive_results.deinit(allocator);
        defer clearResults(&app);
        defer app.search.text.deinit(allocator);

        const name = try allocator.dupe(u8, "needle.txt");
        const label = try allocator.dupe(u8, "needle.txt");
        const path = try allocator.dupeSentinel(u8, "/root/needle.txt", 0);
        const entry: @import("io_discovery.zig").SearchEntry = .{
            .name = undefined,
            .kind = .other,
            .metadata = .{ .size = 12, .device_id = 4, .inode_id = 9 },
        };

        failing.fail_index = failing.alloc_index + offset;
        failing.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expectError(
            error.OutOfMemory,
            admitResult(&app, entry, 4, 9, 11, 12, 13, 14, 0, 0, false, 0, name, label, path),
        );
        try std.testing.expect(failing.has_induced_failure);
        induced += 1;
        try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.recursive_result_index.count());
        try std.testing.expectEqual(
            3 * @sizeOf(Item) + result_index_charge,
            app.recursive_result_bytes,
        );

        allocator.free(name);
        allocator.free(label);
        freeSentinel(allocator, path);
    }
    try std.testing.expectEqual(@as(usize, 2), induced);
}


test "recursive result candidate string allocation failures leave admission empty" {
    for (0..3) |failure_point| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const allocator = failing.allocator();
        var app = App{
            .allocator = allocator,
            .io = undefined,
            .environ = undefined,
            .theme_cfg = undefined,
            .worker = undefined,
            .history = .{ .allocator = allocator, .current = "/" },
            .home_dir = "/",
            .items_arena = std.heap.ArenaAllocator.init(allocator),
            .recursive_search_active = true,
        };
        defer app.items_arena.deinit();
        defer app.recursive_results.deinit(allocator);
        defer clearResults(&app);
        defer app.search.text.deinit(allocator);

        var path: ?[:0]u8 = null;
        var label: ?[]u8 = null;
        switch (failure_point) {
            0 => {},
            1 => path = try allocator.dupeSentinel(u8, "/root/needle.txt", 0),
            2 => {
                path = try allocator.dupeSentinel(u8, "/root/needle.txt", 0);
                label = try allocator.dupe(u8, "nested/needle.txt");
            },
            else => unreachable,
        }
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = std.math.maxInt(usize);
        switch (failure_point) {
            0 => try std.testing.expectError(
                error.OutOfMemory,
                allocator.dupeSentinel(u8, "/root/needle.txt", 0),
            ),
            1 => try std.testing.expectError(
                error.OutOfMemory,
                allocator.dupe(u8, "nested/needle.txt"),
            ),
            2 => try std.testing.expectError(
                error.OutOfMemory,
                allocator.dupe(u8, "needle.txt"),
            ),
            else => unreachable,
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.recursive_result_index.count());
        try std.testing.expectEqual(@as(usize, 0), app.recursive_result_bytes);
        if (label) |owned| allocator.free(owned);
        if (path) |owned| allocator.free(owned);
    }
}


test "replayed parent batches update indexed results without duplicating them" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();

    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .search_session_id = session_id,
        .recursive_generation = lease.generation,
        .recursive_search_active = true,
        .recursive_root = try allocator.dupe(u8, "/root"),
        .recursive_query = try allocator.dupe(u8, "needle"),
    };
    defer app.items_arena.deinit();
    defer app.recursive_results.deinit(allocator);
    defer clearResults(&app);
    defer app.search.text.deinit(allocator);
    defer allocator.free(app.recursive_root.?);
    defer allocator.free(app.recursive_query.?);

    const name = try allocator.dupe(u8, "needle.txt");
    const label = try allocator.dupe(u8, "needle.txt");
    const path = try allocator.dupeSentinel(u8, "/root/needle.txt", 0);
    try app.recursive_results.append(allocator, .{
        .name = name,
        .label = label,
        .path = path,
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 1,
        .mtime = 1,
        .icon_name = "",
        .device_id = 4,
        .inode_id = 9,
        .birthtime_sec = 100,
        .birthtime_nsec = 5,
        .birthtime_valid = true,
    });
    try app.recursive_result_index.put(allocator, path, .{
        .position = 0,
        .device = 4,
        .inode = 9,
        .birthtime_sec = 100,
        .birthtime_nsec = 5,
        .birthtime_valid = true,
        .parent_identity_valid = true,
        .parent_device_id = 11,
        .parent_inode_id = 12,
        .parent_ctime_sec = 13,
        .parent_ctime_nsec = 14,
    });
    app.recursive_result_bytes = resultCharge(name.len, label.len, path.len) + result_index_charge;
    app.recursive_result_reserved_slots = 1;

    for (0..2) |batch_index| {
        var batch: @import("io_discovery.zig").SearchBatch = .{ .allocator = allocator };
        try batch.entries.append(allocator, .{
            .name = try allocator.dupe(u8, "needle.txt"),
            .kind = .other,
            .metadata = .{ .size = 12, .mode = 0o100644, .device_id = 4, .inode_id = 9, .mtime_sec = 8, .ctime_sec = if (batch_index == 0) 0 else 3, .birthtime_sec = 100, .birthtime_nsec = 5, .birthtime_valid = true },
        });
        acceptResult(&app, .{
            .allocator = allocator,
            .lease = lease.retain(),
            .batch = batch,
            .directory_path = try allocator.dupeSentinel(u8, "/root", 0),
            .directory_device_id = 11,
            .directory_inode_id = 12,
            .directory_ctime_sec = 13,
            .directory_ctime_nsec = 14,
            .directory_identity_valid = true,
            .complete = true,
        });
    }

    try std.testing.expectEqual(@as(usize, 1), app.recursive_results.items.len);
    try std.testing.expectEqual(@as(i64, 12), app.recursive_results.items[0].bytes);
    try std.testing.expectEqual(@as(i64, 8), app.recursive_results.items[0].mtime);
    try std.testing.expectEqual(@as(i64, 3), app.recursive_results.items[0].ctime_sec);
    try std.testing.expectEqual(@as(i64, 100), app.recursive_results.items[0].birthtime_sec);
    try std.testing.expect(app.recursive_results.items[0].birthtime_valid);
    try std.testing.expect(resultIndexConsistent(&app));
    const indexed = app.recursive_result_index.get("/root/needle.txt").?;
    try std.testing.expect(indexed.parent_identity_valid);
    try std.testing.expectEqual(@as(u64, 11), indexed.parent_device_id);
    try std.testing.expectEqual(@as(u64, 12), indexed.parent_inode_id);
}


test "directory-to-file identity replacement prunes descendants and repairs the result index" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();

    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .search_session_id = session_id,
        .recursive_generation = lease.generation,
        .recursive_search_active = true,
        .recursive_root = try allocator.dupe(u8, "/root"),
        .recursive_query = try allocator.dupe(u8, "needle"),
    };
    defer app.items_arena.deinit();
    defer app.items.deinit(allocator);
    defer app.recursive_results.deinit(allocator);
    defer clearResults(&app);
    defer app.search.text.deinit(allocator);
    defer allocator.free(app.recursive_root.?);
    defer allocator.free(app.recursive_query.?);

    try app.items.append(allocator, .{
        .name = "needle",
        .path = "/root/needle",
        .is_dir = true,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 0,
        .mtime = 1,
        .icon_name = "",
        .selected = true,
    });
    app.focused_index = 0;
    app.selection_anchor = 0;
    app.last_click_index = 0;
    app.last_open_index = 0;
    app.search_pressed_index = 0;
    app.drag_origin = .{ .x = 10, .y = 10 };
    app.collapse_on_release = 0;
    app.menu = .file;
    defer if (app.status_notice) |notice| allocator.free(notice);

    const directory_name = try allocator.dupe(u8, "needle");
    const directory_label = try allocator.dupe(u8, "needle");
    const directory_path = try allocator.dupeSentinel(u8, "/root/needle", 0);
    try app.recursive_results.append(allocator, .{
        .name = directory_name,
        .label = directory_label,
        .path = directory_path,
        .is_dir = true,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 0,
        .mtime = 1,
        .icon_name = "",
        .device_id = 4,
        .inode_id = 9,
        .ctime_sec = 1,
        .ctime_nsec = 2,
    });
    try app.recursive_result_index.put(allocator, directory_path, .{
        .position = 0,
        .device = 4,
        .inode = 9,
        .ctime_sec = 1,
        .ctime_nsec = 2,
        .parent_identity_valid = true,
        .parent_device_id = 11,
        .parent_inode_id = 12,
        .parent_ctime_sec = 13,
        .parent_ctime_nsec = 14,
        .parent_revision = 17,
    });
    app.recursive_result_bytes += resultCharge(directory_name.len, directory_label.len, directory_path.len) + result_index_charge;
    app.recursive_result_reserved_slots += 1;

    const child_name = try allocator.dupe(u8, "needle-child.txt");
    const child_label = try allocator.dupe(u8, "needle/needle-child.txt");
    const child_path = try allocator.dupeSentinel(u8, "/root/needle/needle-child.txt", 0);
    try app.recursive_results.append(allocator, .{
        .name = child_name,
        .label = child_label,
        .path = child_path,
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 7,
        .mtime = 3,
        .icon_name = "",
        .device_id = 4,
        .inode_id = 10,
        .ctime_sec = 3,
        .ctime_nsec = 4,
    });
    try app.recursive_result_index.put(allocator, child_path, .{
        .position = 1,
        .device = 4,
        .inode = 10,
        .ctime_sec = 3,
        .ctime_nsec = 4,
        .parent_identity_valid = true,
        .parent_device_id = 4,
        .parent_inode_id = 9,
        .parent_ctime_sec = 1,
        .parent_ctime_nsec = 2,
        .parent_revision = 18,
    });
    app.recursive_result_bytes += resultCharge(child_name.len, child_label.len, child_path.len) + result_index_charge;
    app.recursive_result_reserved_slots += 1;

    app.items.items[0].search_session = session_id;
    app.items.items[0].search_generation = lease.generation;
    app.items.items[0].search_incarnation = @import("app_model.zig").SearchIncarnation.fromResult(app.recursive_results.items[0]);
    app.openRenameDialog();
    defer app.closeDialog();
    try std.testing.expect(app.dialog.?.search_targets != null);

    var batch: @import("io_discovery.zig").SearchBatch = .{ .allocator = allocator };
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "needle"),
        .kind = .other,
        .metadata = .{
            .size = 23,
            .mode = 0o100644,
            .device_id = 5,
            .inode_id = 99,
            .mtime_sec = 8,
            .ctime_sec = 9,
            .ctime_nsec = 10,
        },
        .identity_replaced = true,
    });

    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = batch,
        .directory_path = try allocator.dupeSentinel(u8, "/root", 0),
        .directory_device_id = 11,
        .directory_inode_id = 12,
        .directory_ctime_sec = 13,
        .directory_ctime_nsec = 14,
        .directory_identity_valid = true,
        .revision = 17,
        .depth = 0,
        .complete = true,
    });

    try std.testing.expect(!app.items.items[0].selected);
    try std.testing.expect(app.focused_index == null);
    try std.testing.expect(app.selection_anchor == null);
    try std.testing.expect(app.last_click_index == null);
    try std.testing.expect(app.last_open_index == null);
    try std.testing.expect(app.search_pressed_index == null);
    try std.testing.expect(app.drag_origin == null and app.collapse_on_release == null);
    try std.testing.expect(app.menu == null);
    try std.testing.expect(app.status_notice != null);
    try std.testing.expectEqual(@as(usize, 1), app.recursive_results.items.len);
    const replacement = app.recursive_results.items[0];
    try std.testing.expectEqualStrings("/root/needle", replacement.path);
    try std.testing.expect(!replacement.is_dir);
    try std.testing.expectEqual(@as(u64, 5), replacement.device_id);
    try std.testing.expectEqual(@as(u64, 99), replacement.inode_id);
    try std.testing.expectEqual(@as(i64, 9), replacement.ctime_sec);
    try std.testing.expectEqual(@as(i64, 10), replacement.ctime_nsec);
    try std.testing.expectEqual(@as(i64, 23), replacement.bytes);
    try std.testing.expect(app.recursive_result_index.get("/root/needle/needle-child.txt") == null);
    try std.testing.expectEqual(@as(usize, 1), app.recursive_result_index.count());
    try std.testing.expect(resultIndexConsistent(&app));
    try std.testing.expectEqual(
        2 * (3 * @sizeOf(Item) + result_index_charge) + resultPayloadCharge(replacement.name.len, replacement.label.len, replacement.path.len),
        app.recursive_result_bytes,
    );

    app.confirmDialog();
    try std.testing.expect(app.dialog == null);
    try std.testing.expectEqualStrings(tr("Search results changed. Select the items again and retry."), app.status_notice.?);

    // The first target survives. Losing the second must reject the entire
    // confirmation before it can reach the deletion service.
    app.dialog = .{ .kind = .trash_confirm, .title = "Delete" };
    try app.dialog.?.deletion.add(replacement.path, replacement.name, false, 23, null);
    try app.dialog.?.deletion.add("/root/needle/needle-child.txt", "needle-child.txt", false, 7, null);
    app.dialog.?.search_targets = .{
        .session = session_id,
        .generation = lease.generation,
        .incarnations = try allocator.dupe(@import("app_model.zig").SearchIncarnation, &.{
            @import("app_model.zig").SearchIncarnation.fromResult(replacement),
            .{ .device = 4, .inode = 10, .seconds = 3, .nanoseconds = 4, .birthtime_valid = false },
        }),
    };
    try std.testing.expect(targetCurrent(&app, session_id, lease.generation, replacement.path, app.dialog.?.search_targets.?.incarnations[0]));
    app.confirmDialog();
    try std.testing.expect(app.dialog == null);
    try std.testing.expectEqualStrings(tr("Search results changed. Select the items again and retry."), app.status_notice.?);
}

test "unavailable recursive root clears stale results but preserves the query" {
    const allocator = std.testing.allocator;
    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/root" },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .recursive_search_active = true,
        .recursive_search_running = true,
        .loading = true,
        .recursive_root = try allocator.dupe(u8, "/root"),
        .recursive_query = try allocator.dupe(u8, "needle"),
    };
    defer app.items_arena.deinit();
    defer if (app.status_notice) |notice| allocator.free(notice);
    defer app.recursive_results.deinit(allocator);
    defer clearResults(&app);
    defer app.search.text.deinit(allocator);
    defer allocator.free(app.recursive_root.?);
    defer allocator.free(app.recursive_query.?);

    const name = try allocator.dupe(u8, "needle.txt");
    const label = try allocator.dupe(u8, "needle.txt");
    const path = try allocator.dupeSentinel(u8, "/root/needle.txt", 0);
    try app.recursive_results.append(allocator, .{
        .name = name,
        .label = label,
        .path = path,
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 1,
        .mtime = 1,
        .icon_name = "",
        .device_id = 4,
        .inode_id = 9,
    });
    try app.recursive_result_index.put(allocator, path, .{
        .position = 0,
        .device = 4,
        .inode = 9,
    });
    app.recursive_result_bytes = resultCharge(name.len, label.len, path.len) + result_index_charge;
    app.recursive_result_reserved_slots = 1;

    markRecursiveRootUnavailable(&app);

    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_result_index.count());
    try std.testing.expectEqual(@as(usize, 0), app.recursive_result_bytes);
    try std.testing.expect(app.recursive_search_active);
    try std.testing.expect(!app.recursive_search_running);
    try std.testing.expect(app.recursive_search_failed);
    try std.testing.expect(!app.loading);
    // Without an active drag or selection, the empty projection is rebuilt immediately.
    try std.testing.expect(!app.recursive_search_dirty);
    try std.testing.expectEqualStrings("needle", app.recursive_query.?);
    try std.testing.expectEqualStrings("/root", app.recursive_root.?);
}


test "nonmatching replaced directories still prune their matching descendants" {
    const allocator = std.testing.allocator;
    var service = @import("search_sessions.zig").Service.init(allocator);
    defer service.deinit();
    const session_id = try service.createSession();
    var lease = try service.begin(session_id);
    defer lease.release();

    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = "/" },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .search_session_id = session_id,
        .recursive_generation = lease.generation,
        .recursive_search_active = true,
        .recursive_root = try allocator.dupe(u8, "/root"),
        .recursive_query = try allocator.dupe(u8, "needle"),
    };
    defer app.items_arena.deinit();
    defer app.recursive_results.deinit(allocator);
    defer clearResults(&app);
    defer app.search.text.deinit(allocator);
    defer allocator.free(app.recursive_root.?);
    defer allocator.free(app.recursive_query.?);

    const name = try allocator.dupe(u8, "needle.txt");
    const label = try allocator.dupe(u8, "hidden-dir/needle.txt");
    const path = try allocator.dupeSentinel(u8, "/root/hidden-dir/needle.txt", 0);
    try app.recursive_results.append(allocator, .{
        .name = name,
        .label = label,
        .path = path,
        .is_dir = false,
        .is_symlink = false,
        .is_broken = false,
        .bytes = 1,
        .mtime = 1,
        .icon_name = "",
        .device_id = 2,
        .inode_id = 3,
        .ctime_sec = 4,
        .ctime_nsec = 5,
    });
    try app.recursive_result_index.put(allocator, path, .{
        .position = 0,
        .device = 2,
        .inode = 3,
        .ctime_sec = 4,
        .ctime_nsec = 5,
        .parent_identity_valid = true,
        .parent_device_id = 2,
        .parent_inode_id = 2,
        .parent_ctime_sec = 1,
        .parent_ctime_nsec = 1,
    });
    app.recursive_result_bytes = resultCharge(name.len, label.len, path.len) + result_index_charge;
    app.recursive_result_reserved_slots = 1;

    var batch: @import("io_discovery.zig").SearchBatch = .{ .allocator = allocator };
    try batch.entries.append(allocator, .{
        .name = try allocator.dupe(u8, "hidden-dir"),
        .kind = .directory,
        .metadata = .{ .size = 0, .device_id = 2, .inode_id = 2, .ctime_sec = 7, .ctime_nsec = 8 },
        .identity_replaced = true,
    });
    acceptResult(&app, .{
        .allocator = allocator,
        .lease = lease.retain(),
        .batch = batch,
        .directory_path = try allocator.dupeSentinel(u8, "/root", 0),
        .directory_device_id = 1,
        .directory_inode_id = 1,
        .directory_ctime_sec = 1,
        .directory_ctime_nsec = 1,
        .directory_identity_valid = true,
        .revision = 1,
        .complete = true,
    });

    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_result_index.count());
    try std.testing.expectEqual(3 * @sizeOf(Item) + result_index_charge, app.recursive_result_bytes);
    try std.testing.expect(app.recursive_search_dirty);
}

test "validated recursive root replacement starts a fresh generation" {
    const allocator = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);

    var engine = try @import("search_engine.zig").Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    const old_generation = try engine.start(session_id, root);

    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = root },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .search_engine = &engine,
        .search_session_id = session_id,
        .recursive_generation = old_generation,
        .recursive_search_active = true,
        .recursive_search_running = true,
        .loading = true,
        .recursive_root = try allocator.dupe(u8, root),
        .recursive_query = try allocator.dupe(u8, "needle"),
    };
    defer app.items_arena.deinit();
    defer app.items.deinit(allocator);
    defer app.recursive_results.deinit(allocator);
    defer clearResults(&app);
    defer app.search.text.deinit(allocator);
    defer allocator.free(app.recursive_root.?);
    defer allocator.free(app.recursive_query.?);

    restartRecursiveRoot(&app);

    try std.testing.expect(app.recursive_search_active);
    try std.testing.expect(app.recursive_search_running);
    try std.testing.expect(app.loading);
    try std.testing.expect(app.recursive_generation > old_generation);
    try std.testing.expectEqualStrings("needle", app.recursive_query.?);
    try std.testing.expectEqualStrings(root, app.recursive_root.?);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_results.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.recursive_result_index.count());
}

test "replacement names fit a full worker batch without allocation" {
    var names: ReplacementNames = .{};
    var storage: [search_worker.batch_size][32]u8 = undefined;
    for (&storage, 0..) |*buffer, i| {
        const name = try std.fmt.bufPrint(buffer, "child-{d}", .{i});
        try std.testing.expect(names.insert(name));
        try std.testing.expect(names.insert(name));
    }
    try std.testing.expectEqual(search_worker.batch_size, names.count);
    for (0..search_worker.batch_size) |i| {
        var buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "child-{d}", .{i});
        try std.testing.expect(names.contains(name));
    }
    try std.testing.expect(!names.contains("child-absent"));
}

test "mutation reconciliation retains an independent revision for each window" {
    var first: App = undefined;
    first.recursive_search_active = false;
    first.mutation_reconcile_revision = 0;
    first.mutation_reconcile_generation = 0;
    first.mutation_reconcile_cursor = 0;
    var second: App = undefined;
    second.recursive_search_active = false;
    second.mutation_reconcile_revision = 0;
    second.mutation_reconcile_generation = 0;
    second.mutation_reconcile_cursor = 0;

    try std.testing.expect(!reconcileMutations(&first, 12));
    try std.testing.expectEqual(@as(u64, 12), first.mutation_reconcile_revision);
    try std.testing.expectEqual(@as(u64, 0), second.mutation_reconcile_revision);
    try std.testing.expect(!reconcileMutations(&second, 12));
    first.mutation_reconcile_cursor = 4;
    try std.testing.expect(!reconcileMutations(&first, 14));
    try std.testing.expectEqual(@as(usize, 0), first.mutation_reconcile_cursor);
    try std.testing.expectEqual(@as(u64, 12), second.mutation_reconcile_revision);

    // A worker can append a row after a mutation report was retained and
    // the previous result count was already reconciled. The appended position
    // becomes pending without replaying the filesystem operation.
    // A new generation must not inherit the previous generation's cursor.
    // The same retained revision can still need validating when results arrive.
    var third: App = undefined;
    third.recursive_search_active = true;
    third.recursive_generation = 5;
    third.mutation_reconcile_revision = 14;
    third.mutation_reconcile_generation = 4;
    third.mutation_reconcile_cursor = 5;
    third.recursive_results = .empty;
    third.search_session_id = 3;
    third.validation_obligations = .{};
    try std.testing.expect(!reconcileMutations(&third, 14));
    try std.testing.expectEqual(@as(u64, 5), third.mutation_reconcile_generation);
    try std.testing.expectEqual(@as(usize, 0), third.mutation_reconcile_cursor);
}

test "obligation retries are bounded, parked when spent and never spin the event loop" {
    const allocator = std.testing.allocator;
    var app: App = undefined;
    app.allocator = allocator;
    app.search_engine = null;
    app.search_session_id = 9;
    app.recursive_generation = 2;
    app.recursive_search_active = true;
    app.recursive_search_failed = false;
    app.mutation_reconcile_revision = 4;
    app.mutation_reconcile_generation = 2;
    app.mutation_reconcile_cursor = 0;
    app.recursive_results = .empty;
    app.recursive_result_index = .empty;
    app.validation_obligations = .{};
    defer app.validation_obligations.deinit(allocator);
    try app.validation_obligations.reserve(allocator, .{
        .session_id = 9, .generation = 2, .mutation_revision = 4, .parent_revision = 1,
        .target_revision = 1, .path = "/root/dir", .kind = .traversed_directory,
    });

    // Admission keeps failing (no engine). Each turn retries the obligation
    // once and never asks the event loop for a non-blocking turn.
    const obligations = @import("search_validation_obligations.zig");
    for (0..obligations.max_retries) |_| {
        app.recursive_search_failed = false;
        try std.testing.expect(!reconcileMutations(&app, 4));
        try std.testing.expect(app.recursive_search_failed);
    }
    try std.testing.expectEqual(obligations.max_retries, app.validation_obligations.entries[0].?.retries);
    app.recursive_search_failed = false;
    try std.testing.expect(!reconcileMutations(&app, 4));
    try std.testing.expect(app.recursive_search_failed);
    try std.testing.expect(app.validation_obligations.entries[0].?.exhausted);
    // Parked, still owned, never resolved; quiet afterwards.
    try std.testing.expectEqual(@as(usize, 1), app.validation_obligations.count);
    app.recursive_search_failed = false;
    try std.testing.expect(!reconcileMutations(&app, 4));
    try std.testing.expect(!app.recursive_search_failed);
    // A new mutation revision makes it schedulable again with a fresh budget.
    _ = reconcileMutations(&app, 5);
    const revived = app.validation_obligations.entries[0].?;
    try std.testing.expectEqual(@as(u64, 5), revived.key.mutation_revision);
    try std.testing.expect(!revived.exhausted);
    try std.testing.expectEqual(@as(u8, 1), revived.retries);
}

fn discardTraversalForTest(_: ?*anyopaque, result: search_worker.Result) void {
    var owned = result;
    owned.deinit();
}

fn deliverValidationForTest(raw: ?*anyopaque, result: search_validation.Result) void {
    const app: *App = @ptrCast(@alignCast(raw.?));
    acceptValidationResult(app, result);
}

test "superseded observation keeps its obligation until a retried attempt is published" {
    const allocator = std.testing.allocator;
    const c_api = @import("c_gfx");
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const directory = try std.fmt.allocPrintSentinel(allocator, "{s}/dir", .{root}, 0);
    defer allocator.free(directory);
    if (c_api.mkdir(directory, 0o700) != 0) return error.DirectoryCreateFailed;

    const Engine = @import("search_engine.zig").Engine;
    var engine = try Engine.init(allocator);
    defer engine.deinit();
    const session_id = try engine.createSession();
    const generation = try engine.start(session_id, root);
    const monotonicNs = @import("platform").clock.monotonicNs;
    var started = monotonicNs();
    while (!engine.sessionIsIdle(session_id)) {
        _ = engine.drainResults(16, null, discardTraversalForTest);
        try engine.pump();
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.SearchTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }

    var app = App{
        .allocator = allocator,
        .io = undefined,
        .environ = undefined,
        .theme_cfg = undefined,
        .worker = undefined,
        .history = .{ .allocator = allocator, .current = root },
        .home_dir = "/",
        .items_arena = std.heap.ArenaAllocator.init(allocator),
        .search_engine = &engine,
        .search_session_id = session_id,
        .recursive_generation = generation,
        .recursive_search_active = true,
        .mutation_reconcile_revision = 7,
        .mutation_reconcile_generation = generation,
    };
    defer app.items_arena.deinit();
    defer app.items.deinit(allocator);
    defer app.recursive_results.deinit(allocator);
    defer clearResults(&app);
    defer app.search.text.deinit(allocator);
    defer app.validation_obligations.deinit(allocator);

    try validateTraversedDirectory(&app, directory);
    const first_attempt = app.validation_obligations.entries[0].?.attempt_id;
    try std.testing.expect(first_attempt != 0);

    // A newer mutation revision supersedes the submitted observation. The
    // obligation moves to revision 8 and the same turn re-admits it.
    _ = reconcileMutations(&app, 8);
    const entry = app.validation_obligations.entries[0].?;
    try std.testing.expectEqual(@as(u64, 8), entry.key.mutation_revision);
    try std.testing.expect(entry.attempt_id > first_attempt);

    // The late revision-7 observation is rejected and cannot resolve or
    // reset the rebound obligation; the revision-8 observation resolves it.
    started = monotonicNs();
    while (app.validation_obligations.count != 0) {
        _ = reconcileMutations(&app, 8);
        _ = engine.drainValidationResults(16, @ptrCast(&app), deliverValidationForTest);
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.ValidationTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    try std.testing.expect(!app.recursive_search_failed);
    while (engine.hasRetainedValidationObservations() or !engine.sessionIsIdle(session_id)) {
        _ = engine.drainValidationResults(16, @ptrCast(&app), deliverValidationForTest);
        if (monotonicNs() - started > 10 * std.time.ns_per_s) return error.ValidationTimedOut;
        var delay: c_api.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 1_000_000 };
        _ = c_api.nanosleep(&delay, null);
    }
    try std.testing.expectEqual(@as(usize, 0), app.validation_obligations.count);
}
