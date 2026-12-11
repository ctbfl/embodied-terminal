//! Flatpak's host-side CLI for shell integration. Uses the user's OpenSSH.
const std = @import("std");
const global = @import("global.zig");

pub fn main(init: std.process.Init.Minimal) !u8 {
    try global.initProcess(.{ .tool = init });
    defer global.deinitProcess();

    var args = std.process.Args.Iterator.init(init.args);
    _ = args.skip();
    const action = args.next() orelse return error.MissingAction;
    if (std.mem.eql(u8, action, "+ssh")) return @import("cli/ssh.zig").run(global.alloc());
    if (std.mem.eql(u8, action, "+ssh-cache")) return @import("cli/ssh_cache.zig").run(global.alloc());
    return error.InvalidAction;
}
