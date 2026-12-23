//! Panels: windows of type _NET_WM_WINDOW_TYPE_DOCK, and override-redirect
//! windows that set a strut. They are never managed as clients; the screen
//! edge they reserve is taken out of each monitor's work area (win_*).

const std = @import("std");

const bar_mod = @import("../bar/bar.zig");
const core = @import("core.zig");
const Monitor = @import("../monitor.zig").Monitor;
const WindowManager = @import("wm.zig").WindowManager;
const xlib = @import("../x11/xlib.zig");

/// Space reserved along one edge of the root window, for the part of that
/// edge between `start` and `end` inclusive.
const Edge = struct {
    size: i32 = 0,
    start: i32 = 0,
    end: i32 = std.math.maxInt(i32),
};

const Strut = struct {
    left: Edge = .{},
    right: Edge = .{},
    top: Edge = .{},
    bottom: Edge = .{},

    fn reserves(self: Strut) bool {
        return self.left.size > 0 or self.right.size > 0 or self.top.size > 0 or self.bottom.size > 0;
    }
};

pub const Dock = struct {
    window: xlib.Window,
    strut: Strut = .{},
};

const Insets = struct { left: i32 = 0, right: i32 = 0, top: i32 = 0, bottom: i32 = 0 };

/// Tracks `win` if it is a panel. True means it must not be managed.
pub fn adopt(win: xlib.Window, override_redirect: bool, wm: *WindowManager) bool {
    if (isDock(win, wm)) return true;
    if (!hasDockType(win, wm) and !(override_redirect and readStrut(win, wm).reserves())) return false;

    wm.docks.append(wm.allocator, .{ .window = win }) catch return false;
    _ = xlib.XSelectInput(wm.display.handle, win, xlib.PropertyChangeMask);
    refresh(&wm.docks.items[wm.docks.items.len - 1], wm);
    return true;
}

pub fn isDock(win: xlib.Window, wm: *WindowManager) bool {
    return find(win, wm) != null;
}

/// Gives back the space of a panel that was unmapped or destroyed.
pub fn release(win: xlib.Window, wm: *WindowManager) bool {
    const index = find(win, wm) orelse return false;
    if (wm.docks.swapRemove(index).strut.reserves()) updateAll(wm);
    return true;
}

pub fn handleProperty(win: xlib.Window, atom: xlib.Atom, wm: *WindowManager) bool {
    const index = find(win, wm) orelse return false;
    if (atom == wm.atoms.net_wm_strut or atom == wm.atoms.net_wm_strut_partial) {
        refresh(&wm.docks.items[index], wm);
    }
    return true;
}

/// Recomputes the monitor's work area: the monitor less struts, less the bar.
/// The bar sits inside the struts, next to a panel on the same edge.
pub fn updateWorkArea(monitor: *Monitor, wm: *WindowManager) void {
    // Asked from the server: Xlib's cached screen size goes stale on hotplug.
    var root: xlib.XWindowAttributes = undefined;
    const known = xlib.XGetWindowAttributes(wm.display.handle, wm.display.root, &root) != 0;
    const in: Insets = if (known) insets(wm.docks.items, monitor, root.width, root.height) else .{};

    monitor.win_x = monitor.mon_x + in.left;
    monitor.win_y = monitor.mon_y + in.top;
    monitor.win_w = monitor.mon_w - in.left - in.right;
    monitor.win_h = monitor.mon_h - in.top - in.bottom;

    if (!monitor.show_bar) return;
    const bar = bar_mod.windowToBar(wm.bars, monitor.bar_win) orelse return;
    // The bar keeps the monitor's full width, so a panel on the left or right
    // edge overlaps its end.
    monitor.win_h -= bar.height;
    if (std.mem.eql(u8, wm.config.bar_position, "top")) {
        _ = xlib.XMoveWindow(wm.display.handle, bar.window, monitor.mon_x, monitor.win_y);
        monitor.win_y += bar.height;
    } else {
        _ = xlib.XMoveWindow(wm.display.handle, bar.window, monitor.mon_x, monitor.win_y + monitor.win_h);
    }
}

fn updateAll(wm: *WindowManager) void {
    var current = wm.monitors;
    while (current) |monitor| : (current = monitor.next) {
        updateWorkArea(monitor, wm);
        core.arrange(monitor, wm);
    }
}

fn refresh(dock: *Dock, wm: *WindowManager) void {
    const old = dock.strut;
    dock.strut = readStrut(dock.window, wm);
    if (std.meta.eql(old, dock.strut)) return;

    // Level with the bar: over tiled windows, under floating and fullscreen.
    if (dock.strut.reserves()) {
        if (wm.bars) |bar| {
            var changes: xlib.XWindowChanges = undefined;
            changes.sibling = bar.window;
            changes.stack_mode = xlib.c.Above;
            _ = xlib.XConfigureWindow(wm.display.handle, dock.window, xlib.c.CWSibling | xlib.c.CWStackMode, &changes);
        } else {
            // Arranging puts the tiled windows below this again.
            _ = xlib.c.XLowerWindow(wm.display.handle, dock.window);
        }
    }
    updateAll(wm);
}

fn find(win: xlib.Window, wm: *WindowManager) ?usize {
    for (wm.docks.items, 0..) |dock, index| {
        if (dock.window == win) return index;
    }
    return null;
}

fn insets(docks: []const Dock, monitor: *const Monitor, root_w: i32, root_h: i32) Insets {
    const m = monitor;
    var in = Insets{};
    for (docks) |dock| {
        const s = dock.strut;
        in.left = @max(in.left, depth(s.left, m.mon_x, m.mon_w, m.mon_y, m.mon_h));
        in.right = @max(in.right, depth(s.right, root_w - m.mon_x - m.mon_w, m.mon_w, m.mon_y, m.mon_h));
        in.top = @max(in.top, depth(s.top, m.mon_y, m.mon_h, m.mon_x, m.mon_w));
        in.bottom = @max(in.bottom, depth(s.bottom, root_h - m.mon_y - m.mon_h, m.mon_h, m.mon_x, m.mon_w));
    }
    // Layouts panic when windows no longer fit, so never let panels on
    // opposite edges squeeze a monitor below a third of its size.
    if (in.left + in.right > @divTrunc(m.mon_w * 2, 3)) {
        in.left = 0;
        in.right = 0;
    }
    if (in.top + in.bottom > @divTrunc(m.mon_h * 2, 3)) {
        in.top = 0;
        in.bottom = 0;
    }
    return in;
}

/// How far `edge` reaches into a monitor `offset` away from that root edge.
/// Struts count from the root window, so a panel on an inner monitor also
/// spans the monitors before it: taking half a monitor or more means the
/// panel is not on this one.
fn depth(edge: Edge, offset: i32, length: i32, cross_start: i32, cross_length: i32) i32 {
    if (edge.start >= cross_start + cross_length or edge.end < cross_start) return 0;
    const reach = edge.size -| offset;
    return if (reach > 0 and reach < @divTrunc(length, 2)) reach else 0;
}

fn hasDockType(win: xlib.Window, wm: *WindowManager) bool {
    var types: [8]c_long = undefined;
    const count = readLongs(win, wm.atoms.net_wm_window_type, xlib.XA_ATOM, &types, wm);
    for (types[0..count]) |value| {
        if (value == @as(c_long, @intCast(wm.atoms.net_wm_window_type_dock))) return true;
    }
    return false;
}

fn readStrut(win: xlib.Window, wm: *WindowManager) Strut {
    var raw: [12]c_long = undefined;
    const partial = readLongs(win, wm.atoms.net_wm_strut_partial, xlib.XA_CARDINAL, &raw, wm) == 12;
    if (!partial and readLongs(win, wm.atoms.net_wm_strut, xlib.XA_CARDINAL, raw[0..4], wm) != 4) return .{};

    var v: [12]i32 = undefined;
    for (raw[0..if (partial) 12 else 4], 0..) |value, i| {
        v[i] = @max(0, std.math.cast(i32, value) orelse 0);
    }
    if (!partial) return .{
        .left = .{ .size = v[0] },
        .right = .{ .size = v[1] },
        .top = .{ .size = v[2] },
        .bottom = .{ .size = v[3] },
    };
    return .{
        .left = .{ .size = v[0], .start = v[4], .end = v[5] },
        .right = .{ .size = v[1], .start = v[6], .end = v[7] },
        .top = .{ .size = v[2], .start = v[8], .end = v[9] },
        .bottom = .{ .size = v[3], .start = v[10], .end = v[11] },
    };
}

/// Reads a 32-bit format property, which Xlib hands over as longs.
fn readLongs(win: xlib.Window, prop: xlib.Atom, prop_type: xlib.Atom, out: []c_long, wm: *WindowManager) usize {
    var actual_type: xlib.Atom = 0;
    var format: c_int = 0;
    var count: c_ulong = 0;
    var bytes_after: c_ulong = 0;
    var data: [*c]u8 = null;
    const result = xlib.XGetWindowProperty(wm.display.handle, win, prop, 0, @intCast(out.len), xlib.False, prop_type, &actual_type, &format, &count, &bytes_after, &data);
    defer if (data != null) {
        _ = xlib.XFree(data);
    };
    if (result != 0 or data == null or format != 32) return 0;
    const n = @min(count, out.len);
    const longs: [*]const c_long = @ptrCast(@alignCast(data));
    @memcpy(out[0..n], longs[0..n]);
    return n;
}

test "struts reserve space only on the monitor they are on" {
    // 1920x1080 left of 2560x1440, tops aligned: root is 4480x1440.
    const small = Monitor{ .mon_w = 1920, .mon_h = 1080 };
    const large = Monitor{ .mon_x = 1920, .mon_w = 2560, .mon_h = 1440 };
    const eql = std.testing.expectEqual;

    const top = [_]Dock{.{ .window = 1, .strut = .{ .top = .{ .size = 24, .start = 1920, .end = 4479 } } }};
    try eql(Insets{}, insets(&top, &small, 4480, 1440));
    try eql(Insets{ .top = 24 }, insets(&top, &large, 4480, 1440));

    // The bottom of the small monitor is 360 above the root's.
    const bottom = [_]Dock{.{ .window = 1, .strut = .{ .bottom = .{ .size = 384, .start = 0, .end = 1919 } } }};
    try eql(Insets{ .bottom = 24 }, insets(&bottom, &small, 4480, 1440));
    try eql(Insets{}, insets(&bottom, &large, 4480, 1440));

    // Left edge of the right monitor: spans all of the left one.
    const inner = [_]Dock{.{ .window = 1, .strut = .{ .left = .{ .size = 1960, .start = 0, .end = 1439 } } }};
    try eql(Insets{}, insets(&inner, &small, 4480, 1440));
    try eql(Insets{ .left = 40 }, insets(&inner, &large, 4480, 1440));

    const squeeze = [_]Dock{.{ .window = 1, .strut = .{ .top = .{ .size = 700 }, .bottom = .{ .size = 700 } } }};
    try eql(Insets{}, insets(&squeeze, &large, 4480, 1440));
}
