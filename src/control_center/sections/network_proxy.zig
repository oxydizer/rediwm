//! The Proxy card: Off, Manual (HTTP, HTTPS, SOCKS and a bypass list) or an
//! automatic configuration script. Applying stores the setting in GSettings
//! (what GTK/GIO apps and Firefox's "system proxy" read) and updates the
//! environment of apps RediWM starts from then on. It is per user and never
//! needs authentication.

const i18n = @import("i18n");
const std = @import("std");
const panel = @import("../panel.zig");
const proxy = @import("../../network/proxy.zig");
const gsettings = @import("../../network/proxy_gsettings.zig");
const ui = @import("ui");
const W = ui.layout.Widget;
const Allocator = std.mem.Allocator;
const widgets = @import("network_ui.zig");
const fields = @import("network_fields.zig");
const text = widgets.text;
const group = widgets.group;
const card = widgets.card;
const action = widgets.action;

pub const Field = enum { http_host, http_port, https_host, https_port, socks_host, socks_port, ignore, pac };

pub const State = struct {
    loaded: bool = false,
    available: bool = true,
    mode: usize = 0,
    problem: []const u8 = "",
    message: []const u8 = "",
    fields: fields.Slots(Field) = .{},

    pub fn capture(state: *State) void {
        state.fields.capture();
    }
    pub fn deinit(state: *State) void {
        state.fields.release();
    }
};

fn modeLabels() []const []const u8 {
    return panel.translatedLabels(&.{ i18n.msg("Off"), i18n.msg("Manual"), i18n.msg("Automatic") });
}

fn fill(cc: *panel.ControlCenter) void {
    const state = &cc.network.proxy;
    const config = cc.server.proxy_store.forEdit(cc.server);
    state.fields.release();
    state.available = gsettings.available();
    state.mode = @intFromEnum(config.mode);
    var port: [8]u8 = undefined;
    const pairs = [_]struct { host: Field, port: Field, endpoint: proxy.Endpoint }{
        .{ .host = .http_host, .port = .http_port, .endpoint = config.http },
        .{ .host = .https_host, .port = .https_port, .endpoint = config.https },
        .{ .host = .socks_host, .port = .socks_port, .endpoint = config.socks },
    };
    for (pairs) |pair| {
        state.fields.set(cc, pair.host, pair.endpoint.host.slice(), i18n.tr("proxy.example.com"));
        state.fields.set(cc, pair.port, if (pair.endpoint.port == 0) "" else std.fmt.bufPrint(&port, "{d}", .{pair.endpoint.port}) catch "", i18n.tr("8080"));
    }
    state.fields.set(cc, .ignore, config.ignore.slice(), i18n.tr("localhost, 127.0.0.0/8, ::1"));
    state.fields.set(cc, .pac, config.pac.slice(), i18n.tr("http://wpad.example.com/wpad.dat"));
    state.loaded = true;
}

fn endpointRow(state: *State, a: Allocator, host: Field, port: Field, name: []const u8, title: []const u8) !W {
    var host_name: [32]u8 = undefined;
    var port_name: [32]u8 = undefined;
    var row = try group(a, .row, &.{
        try state.fields.input(a, host, try a.dupe(u8, std.fmt.bufPrint(&host_name, "proxy_{s}_host", .{name}) catch name), title),
        try state.fields.input(a, port, try a.dupe(u8, std.fmt.bufPrint(&port_name, "proxy_{s}_port", .{name}) catch name), i18n.tr("Port")),
    });
    row.@"align" = .start;
    row.children[0].width = .{ .flex = 4 };
    row.children[1].width = .{ .flex = 1 };
    return row;
}

pub fn build(cc: *panel.ControlCenter, a: Allocator) !W {
    const state = &cc.network.proxy;
    if (!state.loaded) fill(cc);
    var items: std.ArrayList(W) = .empty;
    try items.append(a, text(i18n.tr("Proxy"), 20, false));
    try items.append(a, text(i18n.tr("Apps that follow the system proxy use this. A manual proxy is also given to apps started from RediWM."), 12, true));
    if (!state.available) {
        try items.append(a, text(i18n.tr("System proxy settings need the gsettings-desktop-schemas package."), 12, true));
        var unavailable = try card(a, items.items);
        unavailable.name = "proxy_card";
        return unavailable;
    }
    const mode = fields.labeled(a, i18n.tr("Proxy"), .{ .name = "proxy_mode", .kind = .{ .select = .{ .labels = modeLabels(), .selected = state.mode, .owner = cc, .on_change = modeChanged } }, .width = .{ .percent = 1 }, .height = .{ .fixed = 34 } });
    try items.append(a, try mode);
    if (state.mode == @intFromEnum(proxy.Mode.manual)) {
        try items.append(a, try endpointRow(state, a, .http_host, .http_port, "http", i18n.tr("HTTP proxy")));
        try items.append(a, try endpointRow(state, a, .https_host, .https_port, "https", i18n.tr("HTTPS proxy")));
        try items.append(a, try endpointRow(state, a, .socks_host, .socks_port, "socks", i18n.tr("SOCKS host")));
        try items.append(a, try state.fields.input(a, .ignore, "proxy_ignore", i18n.tr("Bypass the proxy for")));
    } else if (state.mode == @intFromEnum(proxy.Mode.auto)) {
        try items.append(a, try state.fields.input(a, .pac, "proxy_pac", i18n.tr("Configuration URL")));
    }
    const message = if (state.problem.len != 0) state.problem else state.message;
    if (message.len != 0) try items.append(a, text(message, 12, true));
    var apply = action(cc, "proxy_apply", i18n.tr("Apply"), 0, applyClicked, false);
    apply.kind.button.variant = .primary;
    apply.width = .auto;
    var row = try group(a, .row, &.{apply});
    row.justify = .end;
    try items.append(a, row);
    var result = try card(a, items.items);
    result.name = "proxy_card";
    return result;
}

fn owner(raw: ?*anyopaque) *panel.ControlCenter {
    return @ptrCast(@alignCast(raw.?));
}

fn modeChanged(raw: ?*anyopaque, _: usize, index: usize) void {
    const cc = owner(raw);
    const state = &cc.network.proxy;
    state.fields.capture();
    state.mode = index;
    state.problem = "";
    state.message = "";
    cc.refresh();
}

fn endpoint(state: *const State, host: Field, port: Field, out: *proxy.Endpoint, label: []const u8) ?[]const u8 {
    const h = std.mem.trim(u8, state.fields.value(host), " ");
    const port_text = std.mem.trim(u8, state.fields.value(port), " ");
    out.* = .{};
    // The schema's default port is filled in even when there is no host: no host, no proxy.
    if (h.len == 0) return null;
    if (!proxy.validHost(h)) return label;
    out.port = proxy.parsePort(port_text) orelse return label;
    out.host.set(h);
    return null;
}

fn applyClicked(raw: ?*anyopaque, _: usize) void {
    const cc = owner(raw);
    const state = &cc.network.proxy;
    var config = cc.server.proxy_store.forEdit(cc.server).*;
    state.problem = "";
    state.message = "";
    config.mode = @enumFromInt(state.mode);
    switch (config.mode) {
        .off => {},
        .manual => {
            if (endpoint(state, .http_host, .http_port, &config.http, i18n.tr("Check the HTTP proxy host and port (1–65535).")) orelse
                endpoint(state, .https_host, .https_port, &config.https, i18n.tr("Check the HTTPS proxy host and port (1–65535).")) orelse
                endpoint(state, .socks_host, .socks_port, &config.socks, i18n.tr("Check the SOCKS host and port (1–65535).")) orelse
                (if (!config.http.set() and !config.https.set() and !config.socks.set()) i18n.tr("Enter at least one proxy.") else null)) |problem|
            {
                state.problem = problem;
                return cc.refresh();
            }
            config.ignore = .{};
            var entries = proxy.ignoreEntries(state.fields.value(.ignore));
            while (entries.next()) |entry| {
                if (entry.len > 64) {
                    state.problem = i18n.tr("Each bypass entry must be at most 64 characters.");
                    return cc.refresh();
                }
                @import("../../network/manager_props.zig").append(&config.ignore, entry);
            }
        },
        .auto => {
            const url = std.mem.trim(u8, state.fields.value(.pac), " ");
            if (!proxy.validPac(url)) {
                state.problem = i18n.tr("Enter an http://, https:// or file:// address.");
                return cc.refresh();
            }
            config.pac.set(url);
        },
    }
    cc.server.proxy_store.save(cc.server, config);
    cc.refresh();
}

/// Report only the final applied value, after GSettings has finished.
pub fn saved(cc: *panel.ControlCenter, config: proxy.Config, ok: bool) void {
    const state = &cc.network.proxy;
    if (!ok) {
        state.problem = i18n.tr("Could not save the proxy settings.");
        state.message = "";
    } else {
        state.problem = "";
        state.message = if (config.mode == .manual) i18n.tr("Applied. Apps you start from now on use this proxy.") else i18n.tr("Applied.");
    }
    cc.refresh();
}
