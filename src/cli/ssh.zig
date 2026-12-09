const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const cli_args = @import("args.zig");
const diagnostics = @import("diagnostics.zig");
const Action = @import("ghostty.zig").Action;
const DiskCache = @import("ssh_cache.zig").DiskCache;
const ssh_session = @import("ssh_session.zig");
const internal_os = @import("../os/main.zig");
const terminfopkg = @import("../terminfo/main.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.ssh);

const usage =
    \\Usage: ghostty +ssh [flags] [--] <ssh args...>
    \\
    \\Flags:
    \\  --forward-env[=bool]  Send Ghostty env vars to the remote. Default: true.
    \\  --terminfo[=bool]     Install Ghostty terminfo on first connect. Default: true.
    \\  --cache[=bool]        Use the terminfo install cache. Default: true.
    \\  --mouse-cleanup[=bool]  Reset terminal input modes after a disconnect.
    \\  --reconnect           Keep a remote tmux session and reattach after a drop.
    \\  --session=<name>      Choose the remote tmux session name with --reconnect.
    \\  --ssh=<path>          Path to the ssh binary. Default: first `ssh` on PATH.
    \\  --verbose             Print +ssh status lines to stderr.
    \\  --help                Show full help.
    \\
    \\ssh flags and the destination go after +ssh's own flags (or after `--`).
    \\
;

pub const Options = struct {
    /// Set by the CLI parser for deinit.
    _arena: ?ArenaAllocator = null,

    /// Send `COLORTERM`, `TERM_PROGRAM`, and `TERM_PROGRAM_VERSION` to
    /// the remote host. Maps to the `ssh-env` shell integration feature.
    @"forward-env": bool = true,

    /// Install Ghostty's terminfo on the remote host and use
    /// `xterm-ghostty` as `TERM` when it's available. Maps to the
    /// `ssh-terminfo` shell integration feature.
    terminfo: bool = true,

    /// When false, both cache read and write are bypassed.
    cache: bool = true,

    @"mouse-cleanup": bool = true,

    reconnect: bool = false,

    session: ?[]const u8 = null,

    /// The wrapped `ssh` binary.
    /// `/`-containing values are treated as paths; otherwise resolved via PATH.
    ssh: []const u8 = "ssh",

    /// When true, print verbose output to stderr.
    verbose: bool = false,

    /// Arguments passed through to `ssh` verbatim. Populated by
    /// `parseManuallyHook` when we reach the first non-flag argument (or
    /// an explicit `--`).
    _ssh_args: std.ArrayList([]const u8) = .empty,

    /// Enables arg parsing diagnostics so unknown flags become
    /// diagnostics rather than fatal errors.
    _diagnostics: diagnostics.DiagnosticList = .{},

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }

    /// Enables `-h` and `--help` to work.
    pub fn help(_: Options) !void {
        return Action.help_error;
    }

    /// Manual parse hook. For each argument:
    ///   - If it's a literal `--`, consume everything after it as ssh
    ///     args and stop parsing.
    ///   - If it doesn't start with `--`, this is the start of the ssh
    ///     argv. Consume this arg and everything after as ssh args and
    ///     stop parsing.
    ///   - Otherwise (a `--foo` arg), return true so the generic parser
    ///     handles it as one of our own flags.
    pub fn parseManuallyHook(
        self: *Options,
        alloc: Allocator,
        arg: []const u8,
        iter: anytype,
    ) Allocator.Error!bool {
        if (std.mem.eql(u8, arg, "--")) {
            while (iter.next()) |rest| {
                try self._ssh_args.append(alloc, try alloc.dupe(u8, rest));
            }
            return false;
        }

        if (!std.mem.startsWith(u8, arg, "--")) {
            try self._ssh_args.append(alloc, try alloc.dupe(u8, arg));
            while (iter.next()) |rest| {
                try self._ssh_args.append(alloc, try alloc.dupe(u8, rest));
            }
            return false;
        }

        return true;
    }
};

/// Wrap `ssh` to automatically configure Ghostty terminal integration on
/// remote hosts.
///
/// Any arguments that aren't recognized as `+ssh` flags are passed to
/// the real `ssh` binary unchanged. You can use `--` as an explicit
/// disambiguator if needed, though it's almost never required: `ssh`
/// has no long flags, and `+ssh` defines no short flags, so there's
/// nothing to collide.
///
/// This is typically called via Ghostty's shell integration. When
/// `shell-integration-features` includes an SSH feature,
/// each shell defines an `ssh` function that runs:
///
///     ghostty +ssh <flags> -- "$@"
///
/// You can also run `ghostty +ssh` directly, or alias it yourself (e.g.
/// `alias ssh='ghostty +ssh --'`) if you prefer not to use the shell
/// integration.
///
/// Before it starts `ssh`, `+ssh` can do two pieces of setup. Both are
/// on by default, and each has its own flag:
///
///   1. **Forward Ghostty's environment** (`--forward-env`). Asks `ssh` to
///      send `COLORTERM`, `TERM_PROGRAM`, and `TERM_PROGRAM_VERSION` to the
///      remote host using `SendEnv`. Programs on the remote host can use
///      these to tell that they're running inside Ghostty. The remote
///      server only accepts them if its `sshd_config` allows them:
///
///          AcceptEnv COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION
///
///   2. **Install Ghostty's terminfo** (`--terminfo`). The first time you
///      open a remote terminal on a host, `+ssh` copies its terminfo entry and
///      compiles it with `tic`. This teaches programs on the remote host
///      how to use the `xterm-ghostty` terminal type. Successful installs
///      are cached (see `ghostty +ssh-cache`), so later connections to the
///      same host skip this step. The install and login share a connection.
///
/// When the local terminal advertises `xterm-ghostty`, either flag also
/// enables adapting `TERM` for the remote terminal session:
///
///   * `xterm-ghostty` if the terminfo entry was just installed, or if the
///     host is already in the cache.
///
///   * `xterm-256color` in every other case. This includes
///     `--terminfo=false` and installs that fail, for example because the
///     remote host has no `tic`. A failed install prints a warning, and the
///     connection continues. Almost every system knows `xterm-256color`,
///     so it's a safe fallback.
///
/// `+ssh` sets `TERM` in the environment of the `ssh` process instead of
/// passing `-o SetEnv=TERM=...`. `ssh` always sends `TERM` when it opens a
/// remote terminal, so the server doesn't need to allow it with
/// `AcceptEnv`. This also keeps any `SetEnv` lines in your `~/.ssh/config`
/// working. `ssh` only uses the first `SetEnv` it finds, so a `SetEnv` on
/// the command line would quietly replace yours.
///
/// Other terminal types, including a user-configured `term` or one supplied
/// by a terminal multiplexer, are passed through to SSH.
///
/// Flags:
///
///   * `--forward-env=<bool>`: Send `COLORTERM`, `TERM_PROGRAM`, and
///     `TERM_PROGRAM_VERSION` to the remote host. Default: `true`.
///
///   * `--terminfo=<bool>`: Install Ghostty's terminfo on the first
///     connection to each host, and use `xterm-ghostty` as `TERM` when it's
///     available. Default: `true`.
///
///   * `--cache=<bool>`: Use the terminfo install cache. Default: `true`.
///     When `false`, both the cache read (skip-if-installed) and the
///     cache write (record-on-success) are bypassed, and every
///     connection performs the install. To one-shot reinstall a single
///     host while keeping the cache in use, prefer `ghostty +ssh-cache
///     --remove=<host>` followed by a normal connection.
///
///   * `--ssh=<path>`: Path to the `ssh` binary to execute. Default: the
///     first `ssh` found on `PATH`.
///   * `--mouse-cleanup=<bool>`: Reset mouse and keyboard modes when an
///     interactive SSH connection breaks. Default: `true`.
///   * `--reconnect`: Run or attach to a remote tmux session. Pass a single
///     SSH destination and configure connection options in `~/.ssh/config`.
///     Requires tmux on the remote host and non-interactive authentication
///     for automatic retries. Press Ctrl+C while waiting to cancel retries.
///   * `--session=<name>`: Choose a session to reuse with `--reconnect`.
///     If omitted, a fresh name is generated for the pane.
///
///   * `--verbose`: Print +ssh status lines to stderr, and surface
///     remote stderr during the terminfo install.
///
/// Examples:
///
///     # Basic invocation using defaults:
///     ghostty +ssh user@example.com
///
///     # Forward Ghostty env vars but skip the terminfo install.
///     # The remote session uses TERM=xterm-256color:
///     ghostty +ssh --terminfo=false user@example.com
///
///     # Install terminfo but don't send any extra env vars:
///     ghostty +ssh --forward-env=false user@example.com
///
///     # SetEnv lines in your ssh config still apply. With this entry in
///     # ~/.ssh/config:
///     #
///     #   Host dev
///     #       SetEnv EDITOR=vim
///     #
///     # ssh still sends EDITOR=vim, along with the TERM chosen by +ssh:
///     ghostty +ssh dev
///
///     # `ssh` flags (short-form `-p`, etc.) pass through unchanged:
///     ghostty +ssh -p 2222 -i ~/.ssh/id_ed25519 user@example.com
///
///     # Use `--` explicitly if your ssh args might collide with our flags:
///     ghostty +ssh -- --some-rare-ssh-arg user@example.com
///
/// Pass `--verbose` to see what `+ssh` is doing. For cache inspection
/// and management, see `ghostty +ssh-cache`.
///
/// Available since: 1.4.0
pub fn run(alloc_gpa: Allocator) !u8 {
    var opts: Options = .{};
    defer opts.deinit();

    {
        var iter = try cli_args.argsIterator(alloc_gpa, global.args());
        defer iter.deinit();
        try cli_args.parse(Options, alloc_gpa, &opts, &iter);
    }

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file: std.Io.File = .stderr();
    var stderr_writer = stderr_file.writer(global.io(), &stderr_buffer);
    const stderr = &stderr_writer.interface;

    // Any diagnostic from the arg parser is an unknown flag or bad
    // value. Reject loudly — silently forwarding `--typo` to ssh would
    // produce confusing downstream errors.
    if (!opts._diagnostics.empty()) {
        for (opts._diagnostics.items()) |diag| {
            if (diag.key.len > 0) {
                stderr.print(
                    "Error: unknown flag `--{s}`.\n",
                    .{diag.key},
                ) catch {};
            } else {
                stderr.print("Error: {s}\n", .{diag.message}) catch {};
            }
        }
        stderr.print("\n{s}", .{usage}) catch {};
        stderr.flush() catch {};
        return 2;
    }

    const result = runInner(alloc_gpa, &opts, stderr);

    stderr.flush() catch {};
    return result;
}

fn runInner(
    gpa: Allocator,
    opts: *const Options,
    stderr: *std.Io.Writer,
) !u8 {
    var arena = ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    if (opts._ssh_args.items.len == 0) {
        try stderr.print("Error: no ssh arguments provided.\n\n{s}", .{usage});
        return 2;
    }

    const has_tty = if (comptime builtin.os.tag == .windows) false else std.c.isatty(0) == 1;
    const interactive = has_tty and std.c.isatty(1) == 1 and std.c.isatty(2) == 1;
    const destination = ssh_session.interactiveDestination(opts._ssh_args.items);
    if (opts.reconnect and (!interactive or destination == null)) {
        try stderr.writeAll("Error: --reconnect requires a terminal and one SSH alias or user@host. Set connection options in ~/.ssh/config.\n");
        return 2;
    }
    if (opts.session) |name| {
        if (!opts.reconnect or !sessionNameValid(name)) {
            try stderr.writeAll("Error: --session requires --reconnect and a name of up to 64 letters, digits, hyphens or underscores.\n");
            return 2;
        }
    }

    const inherited_term: ?[]const u8 = global.environ().getAlloc(alloc, "TERM") catch |err| switch (err) {
        error.EnvironmentVariableMissing => null,
        else => return err,
    };
    const adapt_term = shouldAdaptTerminalType(inherited_term);
    const login = if (interactive and !opts.reconnect) ssh_session.transferInvocation(opts._ssh_args.items) else null;
    const invocation = if (adapt_term and opts.terminfo) ssh_session.splitInvocation(opts._ssh_args.items) else null;
    const config = if (invocation != null or (login != null and ssh_session.isEnabled()))
        sshConfig(alloc, opts.ssh, opts._ssh_args.items)
    else
        null;
    const env_opts: []const []const u8 = if (opts.@"forward-env") &.{
        "-o", "SendEnv=COLORTERM",
        "-o", "SendEnv=TERM_PROGRAM",
        "-o", "SendEnv=TERM_PROGRAM_VERSION",
    } else &.{};
    const pane = if (interactive and !opts.reconnect)
        try ssh_session.start(alloc, opts.ssh, env_opts, opts._ssh_args.items, login, config)
    else
        ssh_session.Session{};
    defer pane.deinit();

    const terminfo_login = if (invocation != null and config != null)
        invocation.?.terminfoLogin(config.?, has_tty)
    else
        null;
    var master: ?TerminfoMaster = null;
    defer if (master) |m| m.close(opts.ssh);
    const session: struct {
        term: []const u8 = "xterm-256color",
        to_cache: ?struct { cache: DiskCache, dest: []const u8 } = null,
    } = session: {
        const target = terminfo_login orelse break :session .{};
        const dest = parseDestination(alloc, config.?);
        const cache: ?DiskCache = if (opts.cache and dest != null) cache: {
            const path = DiskCache.defaultPath(alloc, "ghostty") catch |err| {
                verbosePrint(opts, stderr, "terminfo cache unavailable: {t}", .{err});
                break :cache null;
            };
            break :cache .{ .path = path };
        } else null;

        if (cache) |c| {
            const cached = c.contains(alloc, dest.?, terminfopkg.version) catch |err| cached: {
                verbosePrint(opts, stderr, "could not read terminfo cache: {t}", .{err});
                break :cached false;
            };
            if (cached) break :session .{ .term = "xterm-ghostty" };
        }

        master = try TerminfoMaster.init(alloc, pane.controlSocket());
        if (master == null) {
            warnTerminfoFallback(stderr);
            break :session .{};
        }
        const code = try master.?.authenticate(alloc, opts.ssh, env_opts, target);
        if (code != 0) return code;

        installRemoteTerminfo(alloc, opts, stderr, master.?.socket) catch |err| {
            verbosePrint(opts, stderr, "terminfo install failed: {t}", .{err});
            warnTerminfoFallback(stderr);
            break :session .{};
        };
        break :session .{
            .term = "xterm-ghostty",
            .to_cache = if (cache) |c| .{ .cache = c, .dest = dest.? } else null,
        };
    };

    // OpenSSH sends TERM whenever a remote PTY is allocated. Set it in
    // the client environment to preserve any user SetEnv directives.
    var environ_map: ?std.process.Environ.Map = if (adapt_term and (opts.@"forward-env" or terminfo_login != null))
        try global.environMap()
    else
        null;
    defer if (environ_map) |*m| m.deinit();
    if (environ_map) |*m| try m.put("TERM", session.term);

    const mux_opts: []const []const u8 = if (master) |m|
        &.{ "-o", "ControlMaster=no", "-S", m.socket }
    else
        &.{};
    const child_env = if (environ_map) |*m| m else null;
    const exit_code = if (opts.reconnect)
        try reconnectSession(alloc, opts, stderr, env_opts, mux_opts, destination.?, child_env)
    else plain: {
        const argv = if (pane.argv()) |managed_argv|
            try std.mem.concat(alloc, []const u8, &.{ managed_argv[0..1], mux_opts, managed_argv[1..] })
        else
            try std.mem.concat(alloc, []const u8, &.{ &.{opts.ssh}, mux_opts, env_opts, opts._ssh_args.items });
        verbosePrint(opts, stderr, "exec: {f}", .{Joined{ .items = argv }});
        const code = childExec(argv, child_env) catch |err| {
            try stderr.print("Error: failed to run {s}: {t}\n", .{ opts.ssh, err });
            break :plain 1;
        };
        if (interactive and opts.@"mouse-cleanup" and code >= 128) resetInputModes();
        break :plain code;
    };
    verbosePrint(opts, stderr, "exit: {d}", .{exit_code});

    // Attempt to cache (if needed) on a successful ssh execution.
    if (exit_code == 0) if (session.to_cache) |entry| {
        if (entry.cache.add(
            alloc,
            entry.dest,
            terminfopkg.version,
            std.Io.Timestamp.now(global.io(), .real).toSeconds(),
        )) |_| {
            verbosePrint(opts, stderr, "cache: wrote {s}", .{entry.dest});
        } else |err| {
            if (DiskCache.isFailure(err)) {
                warnPrint(
                    stderr,
                    "unable to add '{s}' to the cache '{s}': {t}",
                    .{ entry.dest, entry.cache.path, err },
                );
            } else {
                verbosePrint(
                    opts,
                    stderr,
                    "cache: skipped {s}: {t}",
                    .{ entry.dest, err },
                );
            }
        }
    };

    return exit_code;
}

fn sessionNameValid(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

fn resetInputModes() void {
    // Clear the kitty keyboard stack on both screens and restore the local
    // shell's normal screen and cursor. Preserve scrollback and the history.
    std.Io.File.stdout().writeStreamingAll(global.io(), reset_input_modes) catch {};
}

const reset_input_modes = "\x1b[<255u\x1b[=0;1u\x1b[?1049l\x1b[<255u\x1b[=0;1u" ++
    "\x1b[?9;1000;1002;1003;1004;1005;1006;1015;1016l\x1b[?25h";

test "SSH disconnect clears mouse and kitty keyboard modes without clearing the primary screen" {
    const testing = std.testing;
    const terminal = @import("../terminal/main.zig");
    var state: terminal.Terminal = try .init(testing.io, testing.allocator, .{ .cols = 80, .rows = 24 });
    defer state.deinit(testing.allocator);
    var stream: terminal.TerminalStream = .init(.{ .allocator = testing.allocator, .handler = .init(&state) });
    defer stream.deinit();

    stream.nextSlice("retained text\x1b[=5;1u\x1b[>1u\x1b[?1049h\x1b[>1u\x1b[?1003;1006h\x1b[?25l");
    try testing.expectEqual(.any, state.flags.mouse_event);
    try testing.expectEqual(.alternate, state.screens.active_key);
    try testing.expect(state.screens.active.kitty_keyboard.current().int() != 0);

    stream.nextSlice(reset_input_modes);
    try testing.expectEqual(.none, state.flags.mouse_event);
    try testing.expectEqual(.x10, state.flags.mouse_format);
    try testing.expectEqual(.primary, state.screens.active_key);
    try testing.expectEqual(0, state.screens.active.kitty_keyboard.current().int());
    try testing.expect(state.modes.get(.cursor_visible));
    const text = try state.plainString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("retained text", text);
}

fn reconnectSession(
    alloc: Allocator,
    opts: *const Options,
    stderr: *std.Io.Writer,
    env_opts: []const []const u8,
    mux_opts: []const []const u8,
    destination: []const u8,
    child_env: ?*const std.process.Environ.Map,
) !u8 {
    var random: [8]u8 = undefined;
    std.Io.random(global.io(), &random);
    const name = opts.session orelse try alloc.print("ghostty-{x}", .{&random});
    const exact_name = try alloc.print("={s}", .{name});
    // Create or find the session once. A later retry only attaches, so a
    // deliberately closed or lost remote session cannot silently start afresh.
    const create = try alloc.print(
        "command -v tmux >/dev/null || {{ echo 'Ghostty reconnect requires tmux on the server.' >&2; exit 127; }}; " ++
            "tmux has-session -t '{s}' 2>/dev/null || exec tmux new-session -Ad -s '{s}'",
        .{ exact_name, name },
    );
    const attach = try alloc.print("exec tmux attach-session -t '{s}'", .{exact_name});
    const base = try std.mem.concat(alloc, []const u8, &.{
        &.{ opts.ssh, "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3" },
        env_opts,
    });
    const create_argv = try std.mem.concat(alloc, []const u8, &.{ base, mux_opts, &.{ "-T", "--", destination, create } });
    const attach_argv = try std.mem.concat(alloc, []const u8, &.{ base, mux_opts, &.{ "-tt", "--", destination, attach } });
    const retry_argv = try std.mem.concat(alloc, []const u8, &.{
        base, &.{ "-o", "BatchMode=yes", "-tt", "--", destination, attach },
    });

    const initial = try childExec(create_argv, child_env);
    if (initial != 0) return initial;
    try stderr.print("Ghostty remote session: {s}\n", .{name});
    try stderr.flush();

    var next_argv = attach_argv;
    var delay: i64 = 2;
    while (true) {
        const started = std.Io.Timestamp.now(global.io(), .awake);
        const status = active: {
            const pane = try ssh_session.registerReconnect(alloc, destination);
            defer pane.deinit();
            break :active try childExec(next_argv, child_env);
        };
        if (status != 255) return status;
        if (opts.@"mouse-cleanup") resetInputModes();
        if (started.durationTo(std.Io.Timestamp.now(global.io(), .awake)).toSeconds() >= 15) delay = 2;
        try stderr.print("SSH disconnected from {s}; retrying in {d}s (Ctrl+C to stop).\n", .{ destination, delay });
        try stderr.flush();
        try std.Io.sleep(global.io(), .fromSeconds(delay), .awake);
        delay = @min(delay * 2, 15);
        next_argv = retry_argv;
    }
}

/// Log to `.ssh` and, if `--verbose`, also print to stderr.
fn verbosePrint(
    opts: *const Options,
    stderr: *std.Io.Writer,
    comptime fmt: []const u8,
    args: anytype,
) void {
    log.debug(fmt, args);
    if (!opts.verbose) return;
    stderr.print("+ssh: " ++ fmt ++ "\n", args) catch return;
    stderr.flush() catch return;
}

/// Log a warning and also print a `Warning: <msg>` line to stderr.
fn warnPrint(
    stderr: *std.Io.Writer,
    comptime fmt: []const u8,
    args: anytype,
) void {
    log.warn(fmt, args);
    stderr.print("Warning: " ++ fmt ++ "\n", args) catch return;
    stderr.flush() catch return;
}

/// Space-joined items, formattable as `{f}`.
const Joined = struct {
    items: []const []const u8,

    pub fn format(self: Joined, writer: *std.Io.Writer) !void {
        for (self.items, 0..) |a, i| {
            if (i > 0) try writer.writeByte(' ');
            try writer.writeAll(a);
        }
    }

    test {
        const testing = std.testing;
        var buf: [128]u8 = undefined;
        {
            var w: std.Io.Writer = .fixed(&buf);
            try w.print("{f}", .{Joined{ .items = &.{} }});
            try testing.expectEqualStrings("", buf[0..w.end]);
        }
        {
            var w: std.Io.Writer = .fixed(&buf);
            try w.print("{f}", .{Joined{ .items = &.{"only"} }});
            try testing.expectEqualStrings("only", buf[0..w.end]);
        }
        {
            var w: std.Io.Writer = .fixed(&buf);
            try w.print("{f}", .{Joined{ .items = &.{ "a", "b", "c" } }});
            try testing.expectEqualStrings("a b c", buf[0..w.end]);
        }
    }
};

fn checkExit(term: std.process.Child.Term, label: []const u8) error{ChildFailed}!void {
    switch (term) {
        .exited => |rc| if (rc != 0) {
            log.warn("{s} exited with non-zero status: {d}", .{ label, rc });
            return error.ChildFailed;
        },
        else => {
            log.warn("{s} terminated abnormally: {}", .{ label, term });
            return error.ChildFailed;
        },
    }
}

fn sshConfig(
    alloc: Allocator,
    ssh: []const u8,
    args: []const []const u8,
) ?[]const u8 {
    const argv = std.mem.concat(alloc, []const u8, &.{
        &.{ ssh, "-G" },
        args,
    }) catch return null;
    const result = std.process.run(
        alloc,
        global.io(),
        .{ .argv = argv },
    ) catch |err| {
        log.warn("ssh -G spawn failed: {}", .{err});
        return null;
    };
    checkExit(result.term, "ssh -G") catch return null;
    return result.stdout;
}

/// Parse `ssh -G` output for `user`, `hostname` and `port` and return the
/// formatted `user@hostname`, or `user@hostname:port` when the port isn't
/// the default 22 (`user@[hostname]:port` for an IPv6 address), so that
/// different sshd instances behind one address are cached separately.
/// Returns null if user or hostname is missing or formatting fails.
fn parseDestination(alloc: Allocator, stdout: []const u8) ?[]const u8 {
    var user: []const u8 = "";
    var host: []const u8 = "";
    var port: []const u8 = "";
    var it = std.mem.tokenizeScalar(u8, stdout, '\n');
    while (it.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const key = line[0..space];
        const value = line[space + 1 ..];
        if (std.mem.eql(u8, key, "user")) {
            user = value;
        } else if (std.mem.eql(u8, key, "hostname")) {
            host = value;
        } else if (std.mem.eql(u8, key, "port")) {
            port = value;
        }
        if (user.len > 0 and host.len > 0 and port.len > 0) break;
    }

    if (user.len == 0) {
        log.warn("ssh -G output missing user", .{});
        return null;
    }
    if (host.len == 0) {
        log.warn("ssh -G output missing hostname", .{});
        return null;
    }

    if (port.len == 0 or std.mem.eql(u8, port, "22")) {
        return alloc.print("{s}@{s}", .{ user, host }) catch null;
    }

    if (std.mem.indexOfScalar(u8, host, ':') != null) {
        return alloc.print("{s}@[{s}]:{s}", .{ user, host, port }) catch null;
    }
    return alloc.print("{s}@{s}:{s}", .{ user, host, port }) catch null;
}

const TerminfoMaster = struct {
    socket: []const u8,
    directory: ?[]const u8 = null,

    fn init(alloc: Allocator, pane_socket: ?[]const u8) !?TerminfoMaster {
        if (pane_socket) |socket| return .{ .socket = socket };
        // OpenSSH needs room for its temporary suffix in sockaddr_un.
        const directory = try internal_os.randomTmpPath(alloc, "gssh-");
        const socket = try std.fs.path.join(alloc, &.{ directory, "s" });
        if (socket.len > 80) return null;
        std.Io.Dir.cwd().createDir(global.io(), directory, .fromMode(0o700)) catch return null;
        return .{ .socket = socket, .directory = directory };
    }

    fn authenticate(
        self: TerminfoMaster,
        alloc: Allocator,
        ssh: []const u8,
        env_opts: []const []const u8,
        login: ssh_session.Invocation,
    ) !u8 {
        const argv = try std.mem.concat(alloc, []const u8, &.{
            &.{ ssh, "-fN", "-o", "ControlMaster=yes", "-o", "ControlPersist=60", "-o", "RemoteCommand=none", "-o", "ClearAllForwardings=yes", "-S", self.socket },
            env_opts,
            login.options,
            &.{ "-T", "--", login.destination },
        });
        return childExec(argv, null);
    }

    fn close(self: TerminfoMaster, ssh: []const u8) void {
        if (std.process.spawn(global.io(), .{
            .argv = &.{ ssh, "-F", "/dev/null", "-S", self.socket, "-O", "exit", "--", "localhost" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        })) |process| {
            var child = process;
            _ = child.wait(global.io()) catch {};
        } else |_| {}
        if (self.directory) |directory| std.Io.Dir.cwd().deleteTree(global.io(), directory) catch {};
    }
};

fn warnTerminfoFallback(stderr: *std.Io.Writer) void {
    stderr.writeAll("Could not install Ghostty terminfo. Continuing with TERM=xterm-256color.\n") catch return;
    stderr.flush() catch {};
}

/// Use the authenticated master for the install, without requesting a PTY.
/// A dead socket must fail here instead of starting another SSH connection.
fn installRemoteTerminfo(
    alloc: Allocator,
    opts: *const Options,
    stderr: *std.Io.Writer,
    socket: []const u8,
) !void {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    try terminfopkg.ghostty.encode(&buf.writer);
    const terminfo = buf.written();

    const remote_script =
        \\command -v tic >/dev/null 2>&1 || exit 1
        \\mkdir -p "$HOME/.terminfo" && tic -x -o "$HOME/.terminfo" - && printf '\nGhostty terminfo installed\n'
    ;
    const argv = &.{ opts.ssh, "-F", "/dev/null", "-S", socket, "-o", "ProxyCommand=false", "-T", "--", "localhost", remote_script };
    verbosePrint(opts, stderr, "exec: {f}", .{Joined{ .items = argv }});

    var child = std.process.spawn(global.io(), .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = if (opts.verbose) .inherit else .ignore,
    }) catch |err| {
        log.warn("terminfo install spawn failed: {}", .{err});
        return error.InstallFailed;
    };
    defer child.kill(global.io());

    if (child.stdin) |stdin| {
        stdin.writeStreamingAll(global.io(), terminfo) catch {};
        stdin.close(global.io());
        child.stdin = null;
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_reader = child.stdout.?.readerStreaming(global.io(), &stdout_buffer);
    var installed = false;
    while (try stdout_reader.interface.takeDelimiter('\n')) |line| {
        if (std.mem.eql(u8, line, "Ghostty terminfo installed")) installed = true;
    }
    const term = child.wait(global.io()) catch |err| {
        log.warn("terminfo install wait failed: {}", .{err});
        return error.InstallFailed;
    };
    checkExit(term, "terminfo install") catch return error.InstallFailed;
    if (!installed) return error.InstallFailed;
}

/// Run `argv` with the terminal's stdin, stdout, and stderr, and wait for
/// it to exit. When `environ_map` is null, the child inherits our
/// environment. Otherwise, it replaces the environment entirely.
///
/// Returns the child's exit code, or `128 + signum` if a signal killed it,
/// matching shell convention.
fn childExec(
    argv: []const []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !u8 {
    var child = try std.process.spawn(global.io(), .{
        .argv = argv,
        .environ_map = environ_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });

    const term = try child.wait(global.io());
    return switch (term) {
        .exited => |rc| rc,
        .signal => |sig| @as(u8, 128) + @as(u8, @intCast(@min(@backingInt(sig), 127))),
        .stopped, .unknown => 1,
    };
}

fn shouldAdaptTerminalType(term: ?[]const u8) bool {
    return std.mem.eql(u8, term orelse "xterm-ghostty", "xterm-ghostty");
}

test "SSH preserves explicitly configured terminal types" {
    const testing = std.testing;
    try testing.expect(shouldAdaptTerminalType(null));
    try testing.expect(shouldAdaptTerminalType("xterm-ghostty"));
    try testing.expect(!shouldAdaptTerminalType("xterm-256color"));
    try testing.expect(!shouldAdaptTerminalType("tmux-256color"));
    try testing.expect(!shouldAdaptTerminalType("screen-256color"));
}

fn parseTestArgs(alloc: Allocator, opts: *Options, line: []const u8) !void {
    var iter = try std.process.Args.IteratorGeneral(.{}).init(alloc, line);
    defer iter.deinit();
    try cli_args.parse(Options, alloc, opts, &iter);
}

test "parseManuallyHook: bare destination starts ssh args" {
    const testing = std.testing;
    var opts: Options = .{};
    defer opts.deinit();
    try parseTestArgs(testing.allocator, &opts, "--terminfo=false user@example.com");
    try testing.expectEqual(false, opts.terminfo);
    try testing.expectEqual(true, opts.@"forward-env");
    try testing.expectEqual(@as(usize, 1), opts._ssh_args.items.len);
    try testing.expectEqualStrings("user@example.com", opts._ssh_args.items[0]);
}

test "parseManuallyHook: short ssh flags pass through verbatim" {
    const testing = std.testing;
    var opts: Options = .{};
    defer opts.deinit();
    try parseTestArgs(testing.allocator, &opts, "-p 2222 user@example.com");
    try testing.expectEqual(@as(usize, 3), opts._ssh_args.items.len);
    try testing.expectEqualStrings("-p", opts._ssh_args.items[0]);
    try testing.expectEqualStrings("2222", opts._ssh_args.items[1]);
    try testing.expectEqualStrings("user@example.com", opts._ssh_args.items[2]);
}

test "parseManuallyHook: explicit -- separator" {
    const testing = std.testing;
    var opts: Options = .{};
    defer opts.deinit();
    try parseTestArgs(
        testing.allocator,
        &opts,
        "--verbose -- --some-rare-ssh-arg user@example.com",
    );
    try testing.expectEqual(true, opts.verbose);
    try testing.expectEqual(@as(usize, 2), opts._ssh_args.items.len);
    try testing.expectEqualStrings("--some-rare-ssh-arg", opts._ssh_args.items[0]);
    try testing.expectEqualStrings("user@example.com", opts._ssh_args.items[1]);
}

test "parseDestination: typical ssh -G output" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout =
        \\user alice
        \\hostname example.com
        \\port 22
        \\identityfile ~/.ssh/id_ed25519
        \\
    ;
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@example.com", result.?);
}

test "parseDestination: hostname before user" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout =
        \\hostname example.com
        \\port 22
        \\user alice
        \\
    ;
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@example.com", result.?);
}

test "parseDestination: missing hostname returns null" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "user alice\nport 22\n";
    try testing.expectEqual(@as(?[]const u8, null), parseDestination(arena.allocator(), stdout));
}

test "parseDestination: missing user returns null" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "hostname example.com\nport 22\n";
    try testing.expectEqual(@as(?[]const u8, null), parseDestination(arena.allocator(), stdout));
}

test "parseDestination: empty input returns null" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(?[]const u8, null), parseDestination(arena.allocator(), ""));
}

test "parseDestination: IPv6 hostname" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "user alice\nhostname ::1\n";
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@::1", result.?);
}

test "parseDestination: non-default port" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout =
        \\user alice
        \\hostname example.com
        \\port 2222
        \\
    ;
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@example.com:2222", result.?);
}

test "parseDestination: port before hostname" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "port 2222\nuser alice\nhostname example.com\n";
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@example.com:2222", result.?);
}

test "parseDestination: IPv6 hostname with non-default port" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stdout = "user alice\nhostname ::1\nport 2222\n";
    const result = parseDestination(arena.allocator(), stdout);
    try testing.expectEqualStrings("alice@[::1]:2222", result.?);
}

test "parseDestination: result is a valid cache key" {
    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const outputs = [_][]const u8{
        "user alice\nhostname example.com\nport 22\n",
        "user alice\nhostname example.com\nport 2222\n",
        "user alice\nhostname 2001:db8::1\nport 22\n",
        "user alice\nhostname 2001:db8::1\nport 2222\n",
    };
    for (outputs) |stdout| {
        const result = parseDestination(arena.allocator(), stdout).?;
        try testing.expect(DiskCache.isValidCacheKey(result));
    }
}
