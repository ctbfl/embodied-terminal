//! Optional session restoration. Store only the layout and local working
//! directories. Commands, SSH credentials, labels and terminal output are
//! deliberately excluded.
const std = @import("std");
const glib = @import("glib");
const gtk = @import("gtk");
const gobject = @import("gobject");
const global = @import("../../../global.zig");
const application_id = @import("../build/info.zig").application_id;
const Application = @import("application.zig").Application;
const Surface = @import("surface.zig").Surface;
const Tab = @import("tab.zig").Tab;
const Window = @import("window.zig").Window;

const Allocator = std.mem.Allocator;
const Node = union(enum) {
    directory: ?[:0]const u8,
    split: struct { layout: Surface.Tree.Split.Layout, ratio: f32, left: u16, right: u16 },
};

const Page = struct {
    nodes: []Node,
    focus: usize,

    fn validate(self: Page, visited: []bool, index: usize, depth: usize) !void {
        if (index >= self.nodes.len or visited[index] or depth > 64) return error.InvalidLayout;
        visited[index] = true;
        switch (self.nodes[index]) {
            .directory => |path| if (path) |p| {
                if (!std.fs.path.isAbsolute(p) or std.mem.indexOfScalar(u8, p, 0) != null) return error.InvalidDirectory;
            },
            .split => |s| {
                if (!(s.ratio > 0 and s.ratio < 1)) return error.InvalidRatio;
                try self.validate(visited, s.left, depth + 1);
                try self.validate(visited, s.right, depth + 1);
            },
        }
    }

    fn restore(self: Page, app: *Application) !*Tab {
        const tab = Tab.new(null, .none);
        const widget = tab.getSplitTree();
        var tree: Surface.Tree = .{
            .arena = .init(app.allocator()),
            .nodes = &.{},
            .zoomed = null,
        };
        const nodes = try tree.arena.allocator().alloc(Surface.Tree.Node, self.nodes.len);
        tree.nodes = nodes;
        defer tree.deinit();
        for (self.nodes, nodes) |saved, *node| {
            node.* = switch (saved) {
                .directory => |cwd| blk: {
                    var overrides = @import("Overrides.zig").none;
                    if (cwd) |path| {
                        if (glib.fileTest(path.ptr, .{ .is_dir = true }) != 0) overrides.working_directory = path;
                    }
                    const surface = Surface.new(overrides).refSink();
                    surface.bindIsSplit(widget);
                    break :blk .{ .leaf = surface };
                },
                .split => |s| .{ .split = .{
                    .layout = s.layout,
                    .ratio = @floatCast(s.ratio),
                    .left = @fromBackingInt(s.left),
                    .right = @fromBackingInt(s.right),
                } },
            };
        }
        widget.restore(&tree, nodes[self.focus].leaf);
        return tab;
    }
};

const Frame = struct {
    width: c_int,
    height: c_int,
    maximized: bool,
    selected: c_int,
    pages: []Page,
};

fn filename(alloc: Allocator) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(alloc, "{s}/" ++ application_id ++ "-layout.json", .{glib.getUserStateDir()}, 0);
}

pub fn save(app: *Application) !void {
    var arena: std.heap.ArenaAllocator = .init(app.allocator());
    defer arena.deinit();
    const alloc = arena.allocator();
    var frames: std.ArrayList(Frame) = .empty;
    var item: ?*glib.List = app.as(gtk.Application).getWindows();
    while (item) |link| : (item = link.f_next) {
        const window = gobject.ext.cast(Window, @as(*gtk.Window, @ptrCast(@alignCast(link.f_data orelse continue)))) orelse continue;
        if (window.isQuickTerminal()) continue;
        const view = window.getTabView();
        const selected = view.getSelectedPage() orelse continue;
        const pages = try alloc.alloc(Page, @intCast(view.getNPages()));
        for (pages, 0..) |*page, i| {
            const tab = gobject.ext.cast(Tab, view.getNthPage(@intCast(i)).getChild()).?;
            const tree = tab.getSurfaceTree() orelse return error.EmptyTab;
            const nodes = try alloc.alloc(Node, tree.nodes.len);
            var focus: usize = 0;
            for (nodes, tree.nodes, 0..) |*node, source, j| {
                node.* = switch (source) {
                    .leaf => |surface| blk: {
                        if (surface == tab.getActiveSurface() or tree.nodes[focus] != .leaf) focus = j;
                        break :blk .{ .directory = surface.getPwd() };
                    },
                    .split => |s| .{ .split = .{
                        .layout = s.layout,
                        .ratio = s.ratio,
                        .left = @backingInt(s.left),
                        .right = @backingInt(s.right),
                    } },
                };
            }
            page.* = .{ .nodes = nodes, .focus = focus };
        }
        try frames.append(alloc, .{
            .width = window.as(gtk.Widget).getWidth(),
            .height = window.as(gtk.Widget).getHeight(),
            .maximized = window.as(gtk.Window).isMaximized() != 0,
            .selected = view.getPagePosition(selected),
            .pages = pages,
        });
    }
    if (frames.items.len == 0) return;
    const json = try std.json.Stringify.valueAlloc(alloc, frames.items, .{});
    if (glib.mkdirWithParents(glib.getUserStateDir(), 0o700) != 0) return error.StateDirectoryUnavailable;
    const path = try filename(alloc);
    if (glib.fileSetContentsFull(path.ptr, json.ptr, @intCast(json.len), .{ .consistent = true }, 0o600, null) == 0)
        return error.WriteLayoutFailed;
}

pub fn restore(app: *Application) !bool {
    var arena: std.heap.ArenaAllocator = .init(app.allocator());
    defer arena.deinit();
    const alloc = arena.allocator();
    const json = std.Io.Dir.cwd().readFileAlloc(global.io(), try filename(alloc), alloc, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    const frames = try std.json.parseFromSliceLeaky([]Frame, alloc, json, .{});
    var count: usize = 0;
    for (frames) |frame| {
        if (frame.selected < 0 or frame.selected >= frame.pages.len or frame.width < 1 or frame.height < 1 or
            frame.width > 32768 or frame.height > 32768) return error.InvalidWindow;
        for (frame.pages) |page| {
            count += page.nodes.len;
            if (count > 512 or page.focus >= page.nodes.len or page.nodes[page.focus] != .directory) return error.InvalidPage;
            const visited = try alloc.alloc(bool, page.nodes.len);
            @memset(visited, false);
            try page.validate(visited, 0, 0);
            if (std.mem.indexOfScalar(bool, visited, false) != null) return error.UnreachableNode;
        }
    }
    var i = frames.len;
    while (i > 0) {
        i -= 1;
        const frame = frames[i];
        const win = Window.new(app, .{});
        _ = app.as(gobject.Object).bindProperty("config", win.as(gobject.Object), "config", .{});
        win.as(gtk.Window).setDefaultSize(frame.width, frame.height);
        if (frame.maximized) win.as(gtk.Window).maximize();
        for (frame.pages, 0..) |page, index| {
            _ = win.insertTab(try page.restore(app), @intCast(index));
        }
        const view = win.getTabView();
        view.setSelectedPage(view.getNthPage(frame.selected));
        win.as(gtk.Window).present();
    }
    return frames.len > 0;
}
