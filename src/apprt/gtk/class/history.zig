//! Keep recently detached terminal widgets alive until undo-timeout.
//! Only the main thread accesses these stacks. A weak reference must stay
//! at the same address for its entire lifetime, so entries are heap owned.
const std = @import("std");
const glib = @import("glib");
const gtk = @import("gtk");
const adw = @import("adw");
const gobject = @import("gobject");
const Application = @import("application.zig").Application;
const Surface = @import("surface.zig").Surface;
const SplitTree = @import("split_tree.zig").SplitTree;
const Tab = @import("tab.zig").Tab;
const Window = @import("window.zig").Window;
const WeakRef = @import("../weak_ref.zig").WeakRef;
const ext = @import("../ext.zig");

const History = @This();
const Stack = std.ArrayList(*Entry);
past: Stack = .empty,
future: Stack = .empty,
replaying: bool = false,

const Entry = struct {
    timer: c_uint,
    history: *History,
    target: union(enum) {
        split: struct {
            widget: WeakRef(SplitTree) = .empty,
            tree: Surface.Tree,
            focus: ?*Surface,
        },
        pages: struct {
            window: WeakRef(Window) = .empty,
            tabs: []*Tab,
            position: c_int,
            selected: c_int,
            width: c_int,
            height: c_int,
            attached: bool,
        },
    },

    fn destroy(self: *Entry) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        const alloc = Application.default().allocator();
        switch (self.target) {
            .split => |*s| {
                s.widget.deinit();
                s.tree.deinit();
            },
            .pages => |*p| {
                p.window.deinit();
                for (p.tabs) |tab| tab.unref();
                alloc.free(p.tabs);
            },
        }
        alloc.destroy(self);
    }

    fn expire(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Entry = @ptrCast(@alignCast(data.?));
        self.timer = 0;
        for ([_]*Stack{ &self.history.past, &self.history.future }) |stack| {
            for (stack.items, 0..) |entry, i| {
                if (entry == self) {
                    _ = stack.orderedRemove(i);
                    self.destroy();
                    return 0;
                }
            }
        }
        unreachable;
    }

    fn apply(self: *Entry) !bool {
        const app = Application.default();
        switch (self.target) {
            .split => |*s| {
                const widget = s.widget.get() orelse return false;
                defer widget.unref();
                const tree = widget.getTree() orelse return false;
                const current = try tree.clone(app.allocator());
                const focused = widget.getActiveSurface();
                widget.restore(&s.tree, s.focus);
                s.tree.deinit();
                s.tree = current;
                s.focus = focused;
            },
            .pages => |*p| {
                const original = p.window.get();
                defer if (original) |window| window.unref();
                if (p.attached) {
                    const window = original orelse return false;
                    const view = window.getTabView();
                    for (p.tabs) |tab| {
                        if (ext.getAncestor(adw.TabView, tab.as(gtk.Widget)) != view) return false;
                    }
                    for (p.tabs) |tab| {
                        view.closePage(view.getPage(tab.as(gtk.Widget)));
                    }
                } else {
                    for (p.tabs) |tab| if (tab.as(gtk.Widget).getParent() != null) return false;
                    const window = original orelse blk: {
                        const win = Window.new(app, .{});
                        _ = app.as(gobject.Object).bindProperty("config", win.as(gobject.Object), "config", .{});
                        win.as(gtk.Window).setDefaultSize(p.width, p.height);
                        p.window.set(win);
                        break :blk win;
                    };
                    const view = window.getTabView();
                    const start = @min(view.getNPages(), p.position);
                    for (p.tabs, 0..) |tab, i| {
                        _ = window.insertTab(tab, start + @as(c_int, @intCast(i)));
                    }
                    view.setSelectedPage(view.getNthPage(start + p.selected));
                    window.as(gtk.Window).present();
                }
                p.attached = !p.attached;
            },
        }
        return true;
    }
};

pub fn clear(self: *History) void {
    for ([_]*Stack{ &self.past, &self.future }) |stack| {
        while (stack.pop()) |entry| entry.destroy();
        stack.clearAndFree(Application.default().allocator());
    }
}

fn create(self: *History) ?*Entry {
    if (self.replaying) return null;
    const app = Application.default();
    const config = app.getConfig();
    defer config.unref();
    const ms = config.get().@"undo-timeout".asMilliseconds();
    if (ms == 0) return null;
    while (self.future.pop()) |entry| entry.destroy();
    const entry = app.allocator().create(Entry) catch @panic("oom");
    entry.* = .{ .timer = glib.timeoutAdd(ms, Entry.expire, entry), .history = self, .target = undefined };
    self.past.append(app.allocator(), entry) catch @panic("oom");
    return entry;
}

pub fn split(self: *History, widget: *SplitTree, focus: ?*Surface) void {
    const tree = widget.getTree() orelse return;
    const entry = self.create() orelse return;
    entry.target = .{ .split = .{
        .tree = tree.clone(Application.default().allocator()) catch @panic("oom"),
        .focus = focus,
    } };
    entry.target.split.widget.set(widget);
}

pub fn pages(self: *History, window: *Window, page: ?*adw.TabPage, attached: bool) void {
    const view = window.getTabView();
    if (view.getNPages() == 0 or window.isQuickTerminal()) return;
    const start = if (page) |v| view.getPagePosition(v) else 0;
    const count = if (page != null) 1 else view.getNPages();
    const entry = self.create() orelse return;
    const tabs = Application.default().allocator().alloc(*Tab, @intCast(count)) catch @panic("oom");
    for (tabs, 0..) |*tab, i| {
        const child = view.getNthPage(start + @as(c_int, @intCast(i))).getChild();
        tab.* = gobject.ext.cast(Tab, child).?.ref();
    }
    entry.target = .{ .pages = .{
        .tabs = tabs,
        .position = start,
        .selected = if (page != null) 0 else view.getPagePosition(view.getSelectedPage().?),
        .width = window.as(gtk.Widget).getWidth(),
        .height = window.as(gtk.Widget).getHeight(),
        .attached = attached,
    } };
    entry.target.pages.window.set(window);
}

pub fn perform(self: *History, redo: bool) !bool {
    const source = if (redo) &self.future else &self.past;
    const dest = if (redo) &self.past else &self.future;
    self.replaying = true;
    defer self.replaying = false;
    while (source.pop()) |entry| {
        errdefer entry.destroy();
        if (try entry.apply()) {
            try dest.append(Application.default().allocator(), entry);
            return true;
        }
        entry.destroy();
    }
    return false;
}
