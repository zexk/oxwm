//! Tag state on the root window, for panels and pagers.
//!
//! EWMH knows one current desktop, while every monitor here has its own view
//! and can show several tags. _NET_CURRENT_DESKTOP and _NET_WM_DESKTOP carry
//! the closest match; _OXWM_TAGS has the full state, five cardinals for each
//! monitor: x, y, then bitmasks of the viewed, occupied and urgent tags.

const std = @import("std");

const core = @import("core.zig");
const Client = @import("../client.zig").Client;
const Monitor = @import("../monitor.zig").Monitor;
const WindowManager = @import("wm.zig").WindowManager;
const xlib = @import("../x11/xlib.zig");

const fields = 5;
const max_monitors = 16;
const all_desktops: u32 = 0xffffffff;

/// What was last written, so unchanged state costs no property events.
pub const Published = struct {
    current: ?u32 = null,
    tags: [max_monitors * fields]c_long = undefined,
    len: usize = 0,
};

/// The tag count and names, which only change with the config.
pub fn publishNames(wm: *WindowManager) void {
    const tags = wm.config.tags[0..wm.config.tag_count];
    setCardinals(wm.display.root, wm.atoms.net_number_of_desktops, &.{@intCast(tags.len)}, wm);

    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(wm.allocator);
    for (tags) |tag| {
        names.appendSlice(wm.allocator, tag) catch return;
        names.append(wm.allocator, 0) catch return;
    }
    _ = xlib.XChangeProperty(wm.display.handle, wm.display.root, wm.atoms.net_desktop_names, wm.atoms.utf8_string, 8, xlib.PropModeReplace, names.items.ptr, @intCast(names.items.len));
}

/// Writes whatever changed. Run once per event loop pass, so nothing that
/// touches tags has to remember to call it.
pub fn publish(wm: *WindowManager) void {
    const all_tags = tagMask(wm);
    var state: [max_monitors * fields]c_long = undefined;
    var len: usize = 0;

    var current = wm.monitors;
    while (current) |monitor| : (current = monitor.next) {
        const viewed = monitor.tagset[monitor.sel_tags] & all_tags;
        var occupied: u32 = 0;
        var urgent: u32 = 0;
        var iter = monitor.clients;
        while (iter) |client| : (iter = client.next) {
            occupied |= client.tags & all_tags;
            if (client.is_urgent) urgent |= client.tags & all_tags;

            const desktop = clientDesktop(client.tags & all_tags, viewed, all_tags);
            if (client.published_desktop != desktop) {
                client.published_desktop = desktop;
                setCardinals(client.window, wm.atoms.net_wm_desktop, &.{@intCast(desktop)}, wm);
            }
        }
        if (len + fields <= state.len) {
            state[len..][0..fields].* = .{ monitor.mon_x, monitor.mon_y, viewed, occupied, urgent };
            len += fields;
        }
    }

    const last = &wm.published;
    if (!std.mem.eql(c_long, state[0..len], last.tags[0..last.len])) {
        last.tags = state;
        last.len = len;
        setCardinals(wm.display.root, wm.atoms.oxwm_tags, state[0..len], wm);
    }

    const selected = wm.selected_monitor orelse return;
    const viewed = selected.tagset[selected.sel_tags] & all_tags;
    if (viewed == 0) return;
    const desktop: u32 = @ctz(viewed);
    if (last.current != desktop) {
        last.current = desktop;
        setCardinals(wm.display.root, wm.atoms.net_current_desktop, &.{@intCast(desktop)}, wm);
    }
}

/// A _NET_CURRENT_DESKTOP request: views tag data[0]. data[2] is ours, the
/// monitor to do it on counted from 1 in _OXWM_TAGS order; other senders
/// leave it 0, meaning the selected monitor.
pub fn handleViewRequest(event: *xlib.XClientMessageEvent, wm: *WindowManager) void {
    const desktop = event.data.l[0];
    if (desktop < 0 or desktop >= wm.config.tag_count) return;

    const number = event.data.l[2];
    if (number > 0) {
        var monitor = wm.monitors;
        var i: c_long = 1;
        while (i < number and monitor != null) : (i += 1) monitor = monitor.?.next;
        selectMonitor(monitor orelse return, wm);
    }
    core.view(@as(u32, 1) << @intCast(desktop), wm);
}

fn selectMonitor(monitor: *Monitor, wm: *WindowManager) void {
    const selected = wm.selected_monitor;
    if (monitor == selected) return;
    if (selected) |old| core.unfocusClient(old.sel, true, wm);
    wm.selected_monitor = monitor;
    core.focus(null, wm);
}

fn tagMask(wm: *WindowManager) u32 {
    return (@as(u32, 1) << @intCast(wm.config.tag_count)) - 1;
}

/// The lowest tag of the client, preferring one that is on screen.
fn clientDesktop(tags: u32, viewed: u32, all_tags: u32) u32 {
    if (tags == 0 or tags == all_tags) return all_desktops;
    return @ctz(if (tags & viewed != 0) tags & viewed else tags);
}

fn setCardinals(win: xlib.Window, prop: xlib.Atom, values: []const c_long, wm: *WindowManager) void {
    _ = xlib.XChangeProperty(wm.display.handle, win, prop, xlib.XA_CARDINAL, 32, xlib.PropModeReplace, @ptrCast(values.ptr), @intCast(values.len));
}
