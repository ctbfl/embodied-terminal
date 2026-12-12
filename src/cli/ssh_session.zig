//! Per-pane SSH registration and connection reuse for desktop terminals.
const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");

const Allocator = std.mem.Allocator;

pub const Session = struct {
    managed: ?ManagedSession = null,
    registration: ?[]const u8 = null,

    pub fn argv(self: Session) ?[]const []const u8 {
        if (self.registration == null) return null;
        return if (self.managed) |managed| managed.argv else null;
    }

    pub fn controlSocket(self: Session) ?[]const u8 {
        if (self.registration == null) return null;
        const managed = self.managed orelse return null;
        return if (managed.relay_target == null) managed.socket else null;
    }

    pub fn deinit(self: Session) void {
        if (self.registration) |path| unregisterDestination(path);
        if (self.managed) |managed| std.Io.Dir.cwd().deleteTree(global.io(), managed.socket_dir) catch {};
    }
};

pub fn isEnabled() bool {
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return false;
    return global.environ().getPosix("GHOSTTY_SSH_SESSION_DIR") != null;
}

pub fn start(
    alloc: Allocator,
    ssh: []const u8,
    env_opts: []const []const u8,
    args: []const []const u8,
    invocation: ?Invocation,
    config: ?[]const u8,
) !Session {
    if (!isEnabled()) return .{};
    const machine = sshMachine(args) orelse return .{};
    const id = try newSSHSessionID(alloc);
    const managed = if (config) |resolved|
        if (invocation) |login| try prepareManagedSession(alloc, ssh, env_opts, login, id, resolved) else null
    else
        null;
    return .{
        .managed = managed,
        .registration = registerDestination(alloc, machine, if (invocation) |login| login.destination else null, id, managed),
    };
}

pub fn registerReconnect(alloc: Allocator, destination: []const u8) !Session {
    if (!isEnabled()) return .{};
    const id = try newSSHSessionID(alloc);
    return .{ .registration = registerDestination(alloc, displayHost(destination).?, destination, id, null) };
}

/// Keep the host as typed, before OpenSSH expands it through ~/.ssh/config.
pub fn sshMachine(args: []const []const u8) ?[]const u8 {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (!std.mem.startsWith(u8, arg, "-")) return displayHost(arg);
        if (std.mem.eql(u8, arg, "--")) {
            return if (index + 1 < args.len) displayHost(args[index + 1]) else null;
        }
        if (arg.len < 2) return null;
        for (arg[1..], 2..) |flag, value_offset| {
            switch (flag) {
                // These modes do not open a terminal session on the target.
                'f', 'G', 'N', 'O', 'Q', 's', 'V', 'W' => return null,
                'B', 'b', 'c', 'D', 'E', 'e', 'F', 'I', 'i', 'J', 'L', 'l', 'm', 'o', 'P', 'p', 'R', 'S', 'w' => {
                    if (value_offset == arg.len) index += 1;
                    break;
                },
                '4', '6', 'A', 'a', 'C', 'g', 'K', 'k', 'M', 'n', 'q', 'T', 't', 'v', 'X', 'x', 'Y', 'y' => {},
                else => return null,
            }
        }
    }
    return null;
}

fn displayHost(destination: []const u8) ?[]const u8 {
    var host = if (std.mem.lastIndexOfScalar(u8, destination, '@')) |at| destination[at + 1 ..] else destination;
    if (host.len == 0 or host.len > 253) return null;
    if (host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    if (std.mem.indexOfScalar(u8, host, ':') != null) {
        _ = std.Io.net.Ip6Address.parse(host, 0) catch return null;
        return host;
    }
    return interactiveDestination(&.{host});
}

test "SSH pane machine preserves the alias or address as typed" {
    const testing = std.testing;
    try testing.expectEqualStrings("workstation", sshMachine(&.{"workstation"}).?);
    try testing.expectEqualStrings("Workstation", sshMachine(&.{ "-p", "2222", "dev@Workstation" }).?);
    try testing.expectEqualStrings("192.0.2.10", sshMachine(&.{ "-vp2222", "192.0.2.10" }).?);
    try testing.expectEqualStrings("2001:DB8::1", sshMachine(&.{ "-6", "--", "dev@[2001:DB8::1]" }).?);
    try testing.expectEqualStrings("::1", sshMachine(&.{"::1"}).?);
    try testing.expectEqualStrings("workstation", sshMachine(&.{ "-J", "jump", "-t", "workstation", "zsh" }).?);
    try testing.expectEqual(null, sshMachine(&.{ "-vN", "workstation" }));
    try testing.expectEqual(null, sshMachine(&.{ "-O", "exit", "workstation" }));
    try testing.expectEqual(null, sshMachine(&.{ "-p", "2222" }));
}

pub fn interactiveDestination(args: []const []const u8) ?[]const u8 {
    if (args.len != 1) return null;
    const destination = args[0];
    if (destination.len == 0 or destination.len > 253 or std.mem.count(u8, destination, "@") > 1) return null;
    var parts = std.mem.splitScalar(u8, destination, '@');
    while (parts.next()) |part| {
        if (part.len == 0 or !std.ascii.isAlphanumeric(part[0])) return null;
        for (part) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return null;
        }
    }
    return destination;
}

fn newSSHSessionID(alloc: Allocator) Allocator.Error![]const u8 {
    var bytes: [16]u8 = undefined;
    std.Io.random(global.io(), &bytes);
    return alloc.print("{x}", .{&bytes});
}

const ManagedSession = struct {
    argv: []const []const u8,
    socket_dir: []const u8,
    socket: []const u8,
    relay_target: ?[]const u8,
};

pub const Invocation = struct {
    options: []const []const u8,
    destination: []const u8,
};

/// Recognize a login without a trailing remote shell command. Keep the
/// connection options so the terminal and the control socket take the same route.
pub fn transferInvocation(args: []const []const u8) ?Invocation {
    const split = splitInvocation(args) orelse return null;
    const target = interactiveDestination(split.target_and_command) orelse return null;
    return .{ .options = split.options, .destination = target };
}

pub const SplitInvocation = struct {
    options: []const []const u8,
    target_and_command: []const []const u8,

    /// Leave configured RemoteCommand sessions intact, including delegated logins.
    pub fn terminfoLogin(self: SplitInvocation, config: []const u8, has_tty: bool) ?Invocation {
        if (self.target_and_command.len == 0) return null;
        var tty = false;
        var stdin_null = false;
        var forced_tty = false;
        var lines = std.mem.tokenizeScalar(u8, config, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "remotecommand ") and !std.mem.eql(u8, line, "remotecommand none")) return null;
            if (std.mem.startsWith(u8, line, "sessiontype ") and !std.mem.eql(u8, line, "sessiontype default")) return null;
            if (std.mem.eql(u8, line, "forkafterauthentication yes")) return null;
            if (std.mem.eql(u8, line, "stdinnull yes")) stdin_null = true;
            if (std.mem.eql(u8, line, "requesttty force")) forced_tty = true;
            if (std.mem.eql(u8, line, "requesttty true") or std.mem.eql(u8, line, "requesttty yes")) tty = true;
            if (std.mem.eql(u8, line, "requesttty auto")) tty = self.target_and_command.len == 1;
        }
        if (!forced_tty and !(tty and has_tty and !stdin_null)) return null;
        return .{ .options = self.options, .destination = self.target_and_command[0] };
    }
};

pub fn splitInvocation(args: []const []const u8) ?SplitInvocation {
    var index: usize = 0;
    while (index < args.len and std.mem.startsWith(u8, args[index], "-")) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) {
            return .{ .options = args[0..index], .target_and_command = args[index + 1 ..] };
        }
        if (arg.len < 2) return null;
        for (arg[1..], 2..) |flag, value_start| {
            switch (flag) {
                '4', '6', 'A', 'a', 'C', 'K', 'k', 'q', 't', 'v', 'X', 'x', 'Y' => continue,
                'B', 'b', 'c', 'F', 'i', 'J', 'l', 'm', 'o', 'p' => {
                    const value = if (value_start < arg.len) arg[value_start..] else value: {
                        index += 1;
                        if (index >= args.len) return null;
                        break :value args[index];
                    };
                    if (value.len == 0 or value[0] == '-') return null;
                    if (flag == 'o' and !safeConnectionOption(value)) return null;
                    break;
                },
                else => return null,
            }
        }
    }
    return .{ .options = args[0..index], .target_and_command = args[index..] };
}

fn safeConnectionOption(option: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, option, "= \t");
    const key = parts.next() orelse return false;
    if (parts.next() == null) return false;
    const allowed = [_][]const u8{
        "BatchMode",           "ConnectTimeout",      "HostKeyAlias",          "HostName",  "IdentitiesOnly",
        "IdentityAgent",       "IdentityFile",        "Port",                  "ProxyJump", "RequestTTY",
        "ServerAliveCountMax", "ServerAliveInterval", "StrictHostKeyChecking", "User",      "UserKnownHostsFile",
    };
    for (allowed) |item| if (std.ascii.eqlIgnoreCase(key, item)) return true;
    return false;
}

fn prepareManagedSession(
    alloc: Allocator,
    ssh: []const u8,
    env_opts: []const []const u8,
    login: Invocation,
    id: []const u8,
    config: []const u8,
) !?ManagedSession {
    const route = try managedRoute(alloc, config) orelse return null;
    // A short socket path in a private directory keeps this terminal tied to
    // its own OpenSSH master, including when an alias is load balanced.
    const socket_dir = try alloc.print("/tmp/embodied-ssh-{s}", .{id});
    const socket = try alloc.print("{s}/s", .{socket_dir});
    const bootstrap = try alloc.print(
        \\exec /bin/sh -c 'printf "\033]7;ghostty-ssh-cwd://%s@%s\007" "$1" "$$"; exec "${{SHELL:-/bin/sh}}" -l' embodied {s}
    , .{id});
    // The gateway can share a filesystem with this machine (including
    // a loopback jump). Keep the two Linux control sockets distinct.
    const command = if (route.relay) |inner| relay: {
        const inner_dir = if (builtin.os.tag == .linux)
            try alloc.print("{s}-relay", .{socket_dir})
        else
            socket_dir;
        break :relay try relayCommand(alloc, inner_dir, bootstrap, inner);
    } else bootstrap;
    const argv = try std.mem.concat(alloc, []const u8, &.{
        &.{ssh},
        env_opts,
        &.{ "-tt", "-o", "RemoteCommand=none", "-o", "ControlMaster=yes", "-o", "ControlPersist=no", "-S", socket },
        login.options,
        &.{ "--", login.destination, command },
    });
    std.Io.Dir.cwd().createDir(global.io(), socket_dir, .fromMode(0o700)) catch return null;
    return .{ .argv = argv, .socket_dir = socket_dir, .socket = socket, .relay_target = if (route.relay) |inner| inner.destination else null };
}

fn relayCommand(alloc: Allocator, socket_dir: []const u8, bootstrap: []const u8, login: Invocation) ![]const u8 {
    const script =
        \\dir=$1; bootstrap=$2; target=$3; shift 3
        \\effective=$(ssh -G "$@" -- "$target" 2>/dev/null) || exec ssh "$@" -- "$target"
        \\remote=$(printf '%s\n' "$effective" | sed -n 's/^remotecommand //p')
        \\case "$remote" in ''|none) ;; *) exec ssh "$@" -- "$target";; esac
        \\if printf '%s\n' "$effective" | grep -Eq '^(requesttty (false|no)|sessiontype (none|subsystem))$'; then exec ssh "$@" -- "$target"; fi
        \\mkdir -m 700 -- "$dir" || exec ssh "$@" -- "$target"
        \\trap 'rm -f -- "$dir/s"; rmdir -- "$dir"' EXIT
        \\ssh -tt -o BatchMode=yes -o ControlMaster=yes -o ControlPersist=no -S "$dir/s" "$@" -- "$target" "$bootstrap"
    ;
    var command: std.Io.Writer.Allocating = .init(alloc);
    errdefer command.deinit();
    try command.writer.writeAll("exec /bin/sh -c");
    for ([_][]const u8{ script, "embodied", socket_dir, bootstrap, login.destination }) |word| {
        try appendShellArgument(alloc, &command.writer, word);
    }
    for (login.options) |word| try appendShellArgument(alloc, &command.writer, word);
    return command.toOwnedSlice();
}

fn appendShellArgument(alloc: Allocator, writer: *std.Io.Writer, word: []const u8) !void {
    const quoted = try std.mem.replaceOwned(u8, alloc, word, "'", "'\\''");
    defer alloc.free(quoted);
    try writer.print(" '{s}'", .{quoted});
}

const ManagedRoute = struct { relay: ?Invocation = null };

fn managedRoute(alloc: Allocator, config: []const u8) Allocator.Error!?ManagedRoute {
    var remote_command: ?[]const u8 = null;
    var lines = std.mem.tokenizeScalar(u8, config, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "requesttty false") or
            std.mem.eql(u8, line, "requesttty no") or
            std.mem.eql(u8, line, "sessiontype none") or
            std.mem.eql(u8, line, "sessiontype subsystem"))
            return null;
        if (std.mem.startsWith(u8, line, "remotecommand ")) remote_command = line["remotecommand ".len..];
    }
    const command = remote_command orelse return .{};
    if (std.mem.eql(u8, command, "none")) return .{};

    // Support literal, standalone SSH commands. Anything requiring shell
    // evaluation keeps the normal terminal login without a transfer route.
    var words = std.mem.tokenizeAny(u8, command, " \t");
    var program = words.next() orelse return null;
    if (std.mem.eql(u8, program, "exec")) program = words.next() orelse return null;
    if (!std.mem.eql(u8, program, "ssh") and !std.mem.eql(u8, program, "/usr/bin/ssh")) return null;
    var args: std.ArrayList([]const u8) = .empty;
    errdefer args.deinit(alloc);
    while (words.next()) |word| {
        for (word) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._@:/=-,+", ch) == null) {
                args.deinit(alloc);
                return null;
            }
        }
        try args.append(alloc, word);
    }
    const login = transferInvocation(args.items) orelse {
        args.deinit(alloc);
        return null;
    };
    return .{ .relay = login };
}

/// Only the local wrapper can publish the display host and file preview target.
fn registerDestination(
    alloc: Allocator,
    host: []const u8,
    preview_destination: ?[]const u8,
    id: []const u8,
    managed: ?ManagedSession,
) ?[]const u8 {
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return null;
    const directory = global.environ().getPosix("GHOSTTY_SSH_SESSION_DIR") orelse return null;
    if (!std.fs.path.isAbsolute(directory)) return null;
    std.Io.Dir.cwd().createDir(global.io(), directory, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return null,
    };
    const path = alloc.print("{s}/{d}", .{ directory, std.c.getpid() }) catch return null;
    // A background wrapper may become foreground later. Keep its transfer
    // registration, but do not let it replace the current pane's badge.
    const badge = if (builtin.os.tag == .linux) badge: {
        const linux = std.os.linux;
        var fg: linux.pid_t = undefined;
        if (linux.tcgetpgrp(0, &fg) != 0 or fg <= 0 or
            linux.getpgid(0) != @as(usize, @intCast(fg))) break :badge "";
        break :badge host;
    } else host;
    const data = if (managed) |m|
        alloc.print("{s}\n{s}\n{s}\n{s}", .{ badge, preview_destination orelse "", id, m.relay_target orelse "" }) catch return null
    else
        alloc.print("{s}\n{s}\n{s}", .{ badge, preview_destination orelse "", id }) catch return null;
    std.Io.Dir.cwd().writeFile(global.io(), .{ .sub_path = path, .data = data }) catch return null;
    return path;
}

fn unregisterDestination(path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(global.io(), path) catch {};
}

test "SSH pane routes detect standard and delegated logins" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const direct = try managedRoute(alloc, "requesttty auto\nproxyjump gateway\n");
    try testing.expect(direct != null and direct.?.relay == null);
    const relay = try managedRoute(alloc, "remotecommand exec ssh -o StrictHostKeyChecking=yes -tt -p 2222 compute\n");
    try testing.expectEqualStrings("compute", relay.?.relay.?.destination);
    try testing.expectEqualStrings("-p", relay.?.relay.?.options[3]);
    try testing.expect((try managedRoute(alloc, "remotecommand ssh compute; ssh other\n")) == null);
    try testing.expect((try managedRoute(alloc, "remotecommand ssh $target\n")) == null);
    try testing.expect((try managedRoute(alloc, "remotecommand ssh compute sh -l\n")) == null);
    try testing.expect((try managedRoute(alloc, "remotecommand ssh -oRemoteCommand=sh compute\n")) == null);
    try testing.expect((try managedRoute(alloc, "requesttty false\n")) == null);
}

test "SSH pane keeps explicit connection flags for standard logins" {
    const testing = std.testing;
    const login = transferInvocation(&.{ "-J", "gateway", "-p2222", "--", "user@compute" }).?;
    try testing.expectEqualStrings("user@compute", login.destination);
    try testing.expectEqualStrings("-p2222", login.options[2]);
    try testing.expect(transferInvocation(&.{ "-N", "compute" }) == null);
    try testing.expect(transferInvocation(&.{ "compute", "hostname" }) == null);
}

test "SSH terminfo only prepares a remote PTY and strips the user's command" {
    const testing = std.testing;
    const login = splitInvocation(&.{ "-J", "gateway", "-p2222", "compute" }).?;
    const prepared = login.terminfoLogin("requesttty auto\nsessiontype default\n", true).?;
    try testing.expectEqualStrings("compute", prepared.destination);
    try testing.expectEqualStrings("gateway", prepared.options[1]);
    try testing.expect(login.terminfoLogin("requesttty auto\n", false) == null);
    try testing.expect(login.terminfoLogin("requesttty false\n", true) == null);
    try testing.expect(login.terminfoLogin("requesttty auto\nstdinnull yes\n", true) == null);
    try testing.expect(login.terminfoLogin("requesttty auto\nsessiontype none\n", true) == null);
    try testing.expect(login.terminfoLogin("requesttty force\nremotecommand ssh other\n", true) == null);
    try testing.expect(splitInvocation(&.{ "-N", "compute" }) == null);
    try testing.expect(splitInvocation(&.{ "-O", "exit", "compute" }) == null);

    const command = splitInvocation(&.{ "-t", "compute", "hostname" }).?;
    try testing.expect(command.terminfoLogin("requesttty auto\n", true) == null);
    try testing.expectEqualStrings("compute", command.terminfoLogin("requesttty true\n", true).?.destination);
    const forced = command.terminfoLogin("requesttty force\n", false).?;
    try testing.expectEqualStrings("compute", forced.destination);
    try testing.expectEqual(@as(usize, 1), forced.options.len);
}
