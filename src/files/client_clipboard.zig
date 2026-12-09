//! Clipboard: publishing and receiving copied files and text.

const std = @import("std");
const wl = @import("wayland").client.wl;
const c = @import("c_gfx");
const app_mod = @import("app.zig");
const transfer = @import("transfer.zig");
const search = @import("app_search.zig");
const max_sends = @import("client_lifecycle.zig").max_sends;
const clipboard_mod = @import("clipboard.zig");
const a = std.heap.c_allocator;
const main = @import("main.zig");
const ClipboardSource = main.ClipboardSource;
const Client = @import("Client.zig");
const ReceiveKind = enum { files, text, torrent_prefill };

fn releaseSource(clip: *ClipboardSource) void {
    if (clip.staging_lease) |*lease| lease.deinit();
    a.free(clip.uris);
    a.free(clip.gnome);
    a.destroy(clip);
}

pub fn clipboardEvent(source: *wl.DataSource, event: wl.DataSource.Event, clip: *ClipboardSource) void {
    switch (event) {
        .action => |ev| {
            if (clip.client.drag_source == clip) {
                if (clip.client.drag_icon) |*icon| {
                    icon.update(clip.client, ev.dnd_action.copy) catch {};
                }
            }
        },
        .send => |ev| {
            const mime = std.mem.span(ev.mime_type);
            const data = if (std.mem.eql(u8, mime, "x-special/gnome-copied-files")) clip.gnome else clip.uris;
            if (clip.client.sends.items.len >= max_sends) {
                _ = c.close(ev.fd);
                return;
            }
            var send = transfer.Send.init(ev.fd, data, app_mod.nowMs()) catch return;
            clip.client.sends.append(a, send) catch send.deinit();
        },
        .dnd_drop_performed => {
            if (clip.client.drag_source == clip) clip.client.clearDragIcon();
        },
        .cancelled, .dnd_finished => {
            if (clip.client.drag_source == clip) {
                clip.client.clearDragIcon();
                clip.client.drag_source = null;
            }
            if (clip.client.clipboard_source == clip) {
                clip.client.clipboard_source = null;
                clip.client.app.clearClipboard();
                clip.client.app.clipboard_cut = false;
                clip.client.app.clipboard_text.clearRetainingCapacity();
                clip.client.app.invalidate();
            }
            source.destroy();
            releaseSource(clip);
        },
        else => {},
    }
}

pub fn destroyClipboardSource(self: *Client) void {
    if (self.clipboard_source) |clip| {
        self.clipboard_source = null;
        clip.proxy.destroy();
        releaseSource(clip);
    }
}

pub fn destroyDragSource(self: *Client) void {
    if (self.drag_source) |clip| {
        self.drag_source = null;
        clip.proxy.destroy();
        releaseSource(clip);
    }
}

pub fn publishClipboard(self: *Client) !void {
    const manager = self.data_manager orelse return;
    const device = self.data_device orelse return;
    if (!self.app.clipboard_is_text and self.app.clipboard_paths.items.len == 0) {
        device.setSelection(null, self.input_serial);
        self.destroyClipboardSource();
        return;
    }
    const source = try manager.createDataSource();
    errdefer source.destroy();
    const clip = try a.create(ClipboardSource);
    errdefer a.destroy(clip);
    const mode: clipboard_mod.ClipboardMode = if (self.app.clipboard_cut) .cut else .copy;
    const uris = if (self.app.clipboard_is_text) try a.dupe(u8, self.app.clipboard_text.items) else try clipboard_mod.encodeUriList(a, self.app.clipboard_paths.items);
    errdefer a.free(uris);
    const gnome = if (self.app.clipboard_is_text) try a.dupe(u8, "") else try clipboard_mod.encodeGnomeCopiedFiles(a, mode, self.app.clipboard_paths.items);
    clip.* = .{ .client = self, .proxy = source, .uris = uris, .gnome = gnome, .text = self.app.clipboard_is_text };
    source.setListener(*ClipboardSource, clipboardEvent, clip);
    if (clip.text) {
        source.offer("text/plain;charset=utf-8");
        source.offer("text/plain");
    } else {
        source.offer("text/uri-list");
        source.offer("x-special/gnome-copied-files");
    }
    clip.staging_lease = clipboard_mod.takeStagingLease(&self.app.clipboard_staging_lease);
    device.setSelection(source, self.input_serial);
    self.destroyClipboardSource();
    self.clipboard_source = clip;
}

pub fn cancelReceive(self: *Client) void {
    if (self.receiving) |*receive| receive.deinit();
    self.receiving = null;
    self.receiving_torrent_prefill = false;
}

pub fn receiveClipboard(self: *Client) void {
    const receive = if (self.receiving) |*receiving| receiving else return;
    const prefill = self.receiving_torrent_prefill;
    if (prefill and (!self.focused or receive.revision != self.app.edit_revision)) {
        self.cancelReceive();
        return;
    }
    if (app_mod.nowMs() - receive.started > transfer.timeout_ms) {
        if (!prefill) self.app.setStatusNotice(@import("i18n").tr("Clipboard transfer timed out"), true);
        self.cancelReceive();
        return;
    }
    const done = receive.read() catch {
        if (!prefill) self.app.setStatusNotice(@import("i18n").tr("Clipboard transfer failed or exceeded 1 MiB"), true);
        self.cancelReceive();
        return;
    };
    if (!done) return;
    defer self.cancelReceive();
    if (prefill) {
        self.app.prefillTorrent(receive.bytes.items);
    } else if (receive.text) {
        if (receive.revision == self.app.edit_revision) self.app.pasteText(receive.bytes.items);
    } else {
        if (receive.search_destination) |target| {
            if (!target.current(&self.app, receive.directory)) return search.interactionChanged(&self.app);
        }
        // A delayed reply must not paste into a folder navigated to meanwhile.
        if (receive.folder_navigation) |navigation| {
            if (navigation != self.app.navigation_count) return;
        } else if (!receive.folder_paste and !std.mem.eql(u8, receive.directory, self.app.history.current)) return;
        const decoded = clipboard_mod.decodeUris(a, receive.bytes.items) catch {
            self.app.setStatusNotice(@import("i18n").tr("Invalid file clipboard"), true);
            return;
        };
        defer decoded.deinit(a);
        self.app.executePasteExternal(decoded.mode, decoded.paths, if (receive.folder_paste) receive.directory else null);
    }
}

/// Called from the triggering pointer event while its seat serial is current.
pub fn syncPrimary(self: *Client) void {
    const terminal = &self.app.terminal;
    if (terminal.primary_copy_requested) {
        terminal.primary_copy_requested = false;
        const session = terminal.session orelse return;
        const selection = terminal.selection orelse return;
        const bytes = @import("terminal/paint.zig").selectionText(a, session, selection) catch return;
        defer a.free(bytes);
        if (bytes.len > 0) {
            self.primary.publish(bytes, self.input_serial) catch {};
        } else self.primary.clear(self.input_serial);
    }
    if (terminal.primary_paste_requested) {
        terminal.primary_paste_requested = false;
        self.primary_paste_revision = self.app.edit_revision;
        if (self.primary.paste() catch null) |own| pastePrimary(self, own);
    }
}

pub fn drainPrimary(self: *Client) void {
    if (self.primary.dispatch()) |value| {
        var received = value;
        defer received.deinit();
        pastePrimary(self, received.bytes.items);
    }
}

fn pastePrimary(self: *Client, bytes: []const u8) void {
    const revision = self.primary_paste_revision;
    self.primary_paste_revision = null;
    if (self.focused and revision == self.app.edit_revision and self.app.focus == .terminal and
        self.app.terminal.visible and self.app.dialog == null and self.app.menu == null)
        self.app.pasteText(bytes);
}

pub fn handleClipboard(self: *Client) !void {
    if (self.app.clipboard_revision != self.clipboard_revision) {
        try self.publishClipboard();
        self.clipboard_revision = self.app.clipboard_revision;
    }
    const requested_folder = self.app.paste_folder_requested;
    const search_destination = self.app.paste_search_destination;
    const bookmark = self.app.paste_bookmark_requested;
    const prefill = self.focused and self.app.torrent_prefill_revision == self.app.edit_revision;
    self.app.torrent_prefill_revision = null;
    if (!self.app.paste_requested and !self.app.text_paste_requested and requested_folder == null and !prefill) return;
    self.app.paste_folder_requested = null;
    self.app.paste_search_destination = null;
    self.app.paste_bookmark_requested = false;
    defer if (requested_folder) |path| self.app.allocator.free(path);
    const kind: ReceiveKind = if (self.app.text_paste_requested)
        .text
    else if (self.app.paste_requested or requested_folder != null)
        .files
    else
        .torrent_prefill;
    const folder = if (kind == .files and !self.app.paste_requested) requested_folder else null;
    self.app.paste_requested = false;
    self.app.text_paste_requested = false;
    self.cancelReceive();
    if (folder) |directory| {
        if (search_destination) |target| {
            if (!target.current(&self.app, directory)) return search.interactionChanged(&self.app);
        }
    }
    if (self.clipboard_source) |clip| {
        switch (kind) {
            .files => if (!clip.text) self.app.executePasteLocal(folder),
            .text => if (clip.text) self.app.pasteText(clip.uris),
            .torrent_prefill => self.app.prefillTorrent(clip.uris),
        }
        return;
    }
    const offer = self.selection_offer orelse return;
    const mime: [:0]const u8 = if (kind == .files)
        (if (offer.gnome) "x-special/gnome-copied-files" else if (offer.uri) "text/uri-list" else return)
    else if (offer.utf8)
        "text/plain;charset=utf-8"
    else if (offer.text)
        "text/plain"
    else if (kind == .torrent_prefill and offer.uri)
        "text/uri-list"
    else
        return;
    const result = requestReceive(self, offer, mime, kind, folder, bookmark, search_destination);
    if (kind == .torrent_prefill) result catch {} else try result;
}

fn requestReceive(self: *Client, offer: *main.Offer, mime: [:0]const u8, kind: ReceiveKind, folder: ?[]const u8, bookmark: bool, search_destination: ?search.TargetStamp) !void {
    var fds: [2]c_int = undefined;
    if (c.pipe2(&fds, c.O_CLOEXEC) != 0) return error.PipeFailed;
    defer _ = c.close(fds[1]);
    errdefer _ = c.close(fds[0]);
    if (c.fcntl(fds[0], c.F_SETFL, @as(c_int, c.O_NONBLOCK)) < 0) return error.NonblockingFailed;
    const directory = try a.dupe(u8, folder orelse self.app.history.current);
    self.receiving = .{
        .fd = fds[0],
        .text = kind != .files,
        .revision = self.app.edit_revision,
        .directory = directory,
        .folder_paste = folder != null,
        .folder_navigation = if (folder != null and !bookmark) self.app.navigation_count else null,
        .search_destination = if (folder != null) search_destination else null,
        .started = app_mod.nowMs(),
    };
    self.receiving_torrent_prefill = kind == .torrent_prefill;
    offer.proxy.receive(mime, fds[1]);
    // The main loop flushes this request before polling the receive pipe.
}
