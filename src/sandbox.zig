//! OS sandbox plane. Shell commands and stdio MCP servers never run
//! directly: the kernel re-executes its own binary as
//! `oi __sandbox <policy> -- cmd...`. That helper confines itself (Landlock
//! on Linux, sandbox-exec on macOS) and then execs the real command, so the
//! restriction is inherited by every descendant while the kernel process
//! itself stays unrestricted.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const util = @import("util.zig");
const gate = @import("gate.zig");
const Kernel = @import("Kernel.zig");
const Scope = @import("Scope.zig");

const os_tag = builtin.os.tag;

pub const Policy = struct {
    write_roots: []const []const u8,
    network: bool,
    require: bool,
};

/// The sandbox policy for a command run in scope `s`: its write roots, the
/// temp dir and `extra` (canonical paths the gate approved for this one
/// call), and its network setting.
pub fn policyFor(k: *Kernel, a: Allocator, s: *const Scope, extra: []const []const u8) Allocator.Error!Policy {
    var roots: std.ArrayList([]const u8) = .empty;
    try roots.appendSlice(a, try s.writeRoots(a));
    try roots.append(a, try gate.canonicalPath(a, k.io, k.env, "/", util.tempDir(k.env)));
    try roots.appendSlice(a, extra);
    return .{ .write_roots = roots.items, .network = s.network(), .require = k.cfg.sandbox == .require };
}

/// The argv that runs `argv` inside the sandbox (or `argv` itself when the
/// sandbox is off or there is no helper). `extra` widens the write roots
/// for this command only.
pub fn wrap(k: *Kernel, a: Allocator, s: *const Scope, argv: []const []const u8, extra: []const []const u8) Allocator.Error![]const []const u8 {
    if (!enabled(k, s)) return argv;
    const pol = try policyFor(k, a, s, extra);
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &.{ k.self_exe, "__sandbox" });
    for (pol.write_roots) |r| try out.appendSlice(a, &.{ "--write", r });
    try out.appendSlice(a, &.{ "--net", if (pol.network) "on" else "off" });
    if (pol.require) try out.append(a, "--require");
    try out.append(a, "--");
    try out.appendSlice(a, argv);
    return out.items;
}

/// True when commands run in scope `s` go through the helper: always with
/// `sandbox` on, and with it off whenever the scope is confined (network
/// off, or a sub-agent with its own write roots, read-only included),
/// since only the OS sandbox can hold a shell to those limits.
pub fn enabled(k: *const Kernel, s: *const Scope) bool {
    if (k.self_exe.len == 0) return false;
    if (os_tag != .linux and !os_tag.isDarwin() and k.cfg.sandbox != .require) return false;
    return k.cfg.sandbox != .off or !s.network() or s.rootsNarrowed();
}

pub fn available() bool {
    return switch (os_tag) {
        .linux => landlock.abi() >= 1,
        .macos => seatbelt.present(),
        else => false,
    };
}

/// A one-line description for the system prompt and `oi doctor`.
pub fn describe(buf: []u8) []const u8 {
    return switch (os_tag) {
        .linux => blk: {
            const abi = landlock.abi();
            if (abi == 0) break :blk "none (Landlock unavailable)";
            break :blk std.fmt.bufPrint(buf, "Landlock ABI v{d}{s}", .{ abi, if (abi >= 4) " (fs + net)" else " (fs only)" }) catch "Landlock";
        },
        .macos => if (seatbelt.present()) "Seatbelt (sandbox-exec)" else "none",
        else => "none (unsupported OS)",
    };
}

/// Entry point of the `oi __sandbox` helper. Returns an exit code only on
/// failure: on success the process image is replaced.
pub fn main(a: Allocator, io: Io, args: []const []const u8) u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    var pol: Policy = .{ .write_roots = &.{}, .network = false, .require = false };
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "--write")) {
            if (i + 1 < args.len) roots.append(a, args[i + 1]) catch return 1;
            i += 2;
        } else if (std.mem.eql(u8, arg, "--net")) {
            pol.network = i + 1 < args.len and std.mem.eql(u8, args[i + 1], "on");
            i += 2;
        } else if (std.mem.eql(u8, arg, "--require")) {
            pol.require = true;
            i += 1;
        } else {
            std.debug.print("oi __sandbox: unknown flag {s}\n", .{arg});
            return 2;
        }
    }
    pol.write_roots = roots.items;
    const cmd = args[i..];
    if (cmd.len == 0) {
        std.debug.print("oi __sandbox: missing command\n", .{});
        return 2;
    }
    const err = switch (os_tag) {
        .linux => landlock.applyAndExec(a, io, pol, cmd),
        .macos => seatbelt.applyAndExec(a, io, pol, cmd),
        else => if (pol.require) "no OS sandbox on this platform and sandbox=require" else execArgv(a, io, cmd),
    };
    std.debug.print("oi sandbox: {s}\n", .{err});
    return 126;
}

/// Replaces this process with `cmd` (PATH lookup); returns a message on failure.
fn execArgv(a: Allocator, io: Io, cmd: []const []const u8) []const u8 {
    const err = std.process.replace(io, .{ .argv = cmd });
    return std.fmt.allocPrint(a, "exec {s} failed: {s}", .{ cmd[0], @errorName(err) }) catch "exec failed";
}

// ---- Linux: Landlock --------------------------------------------------------------
// Reads stay unrestricted; every write-class right is handled by the ruleset
// and granted only beneath the declared roots (plus /dev for terminals and
// /dev/null). With network off (ABI >= 4) every TCP bind/connect is denied.
// The helper also calls setsid() so the kernel can kill the whole process
// group on timeout.

const landlock = if (os_tag == .linux) struct {
    const linux = std.os.linux;

    const create_ruleset_version = 1;
    const rule_path_beneath = 1;

    const fs_write_file: u64 = 1 << 1;
    const fs_remove_dir: u64 = 1 << 4;
    const fs_remove_file: u64 = 1 << 5;
    const fs_make_char: u64 = 1 << 6;
    const fs_make_dir: u64 = 1 << 7;
    const fs_make_reg: u64 = 1 << 8;
    const fs_make_sock: u64 = 1 << 9;
    const fs_make_fifo: u64 = 1 << 10;
    const fs_make_block: u64 = 1 << 11;
    const fs_make_sym: u64 = 1 << 12;
    const fs_refer: u64 = 1 << 13; // ABI 2
    const fs_truncate: u64 = 1 << 14; // ABI 3
    const net_bind_tcp: u64 = 1 << 0; // ABI 4
    const net_connect_tcp: u64 = 1 << 1;

    const RulesetAttr = extern struct {
        handled_access_fs: u64,
        handled_access_net: u64,
    };

    const PathBeneathAttr = extern struct {
        allowed_access: u64 align(1),
        parent_fd: i32 align(1),
    };

    fn abi() u32 {
        const r = linux.syscall3(.landlock_create_ruleset, 0, 0, create_ruleset_version);
        const signed: isize = @bitCast(r);
        return if (signed > 0) @intCast(signed) else 0;
    }

    fn applyAndExec(a: Allocator, io: Io, pol: Policy, cmd: []const []const u8) []const u8 {
        _ = std.c.setsid();
        const v = abi();
        if (v == 0) {
            if (pol.require) return "Landlock is not available and sandbox=require";
        } else if (restrict(a, pol, v)) |err| {
            if (pol.require) return err;
            std.debug.print("oi sandbox: warning: {s}; continuing unconfined\n", .{err});
        }
        return execArgv(a, io, cmd);
    }

    /// Returns an error message, or null on success.
    fn restrict(a: Allocator, pol: Policy, v: u32) ?[]const u8 {
        var write_rights = fs_write_file | fs_remove_dir | fs_remove_file | fs_make_char | fs_make_dir |
            fs_make_reg | fs_make_sock | fs_make_fifo | fs_make_block | fs_make_sym;
        if (v >= 2) write_rights |= fs_refer;
        if (v >= 3) write_rights |= fs_truncate;

        var attr: RulesetAttr = .{ .handled_access_fs = write_rights, .handled_access_net = 0 };
        // ABI 1-3 only know handled_access_fs
        var attr_size: usize = @sizeOf(u64);
        if (v >= 4) {
            attr_size = @sizeOf(RulesetAttr);
            if (!pol.network) attr.handled_access_net = net_bind_tcp | net_connect_tcp;
        }
        const rfd_raw = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), attr_size, 0);
        const rfd: isize = @bitCast(rfd_raw);
        if (rfd < 0) return std.fmt.allocPrint(a, "landlock_create_ruleset: errno {d}", .{-rfd}) catch "landlock_create_ruleset failed";
        defer _ = linux.close(@intCast(rfd));

        for (pol.write_roots) |root| addRule(a, rfd, root, write_rights);
        // Terminals, /dev/null, /dev/shm.
        addRule(a, rfd, "/dev", fs_write_file | (if (v >= 3) fs_truncate else 0));
        addRule(a, rfd, "/dev/shm", write_rights);

        const PR_SET_NO_NEW_PRIVS = 38;
        if (linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return "prctl(PR_SET_NO_NEW_PRIVS) failed";
        const r: isize = @bitCast(linux.syscall2(.landlock_restrict_self, @intCast(rfd), 0));
        if (r < 0) return std.fmt.allocPrint(a, "landlock_restrict_self: errno {d}", .{-r}) catch "landlock_restrict_self failed";
        return null;
    }

    fn addRule(a: Allocator, rfd: isize, path: []const u8, rights: u64) void {
        const z = a.dupeSentinel(u8, path, 0) catch return;
        const fd = std.c.open(z.ptr, .{ .CLOEXEC = true, .PATH = true });
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        const pb: PathBeneathAttr = .{ .allowed_access = rights, .parent_fd = fd };
        _ = linux.syscall4(.landlock_add_rule, @intCast(rfd), rule_path_beneath, @intFromPtr(&pb), 0);
    }
} else struct {
    fn abi() u32 {
        return 0;
    }
};

// ---- macOS: Seatbelt ----------------------------------------------------------------
// /usr/bin/sandbox-exec: allow everything, then deny file writes outside the
// declared roots (and network when disabled). Written against the documented
// SBPL profile language; not yet exercised in CI.

const seatbelt = struct {
    fn present() bool {
        if (!os_tag.isDarwin()) return false;
        return std.c.access("/usr/bin/sandbox-exec", 1) == 0;
    }

    fn applyAndExec(a: Allocator, io: Io, pol: Policy, cmd: []const []const u8) []const u8 {
        _ = std.c.setsid();
        if (!present()) {
            if (pol.require) return "sandbox-exec not found and sandbox=require";
            return execArgv(a, io, cmd);
        }
        var b: std.ArrayList(u8) = .empty;
        b.appendSlice(a, "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write*\n") catch return "out of memory";
        for (pol.write_roots) |r| b.print(a, "  (subpath \"{s}\")\n", .{r}) catch return "out of memory";
        b.appendSlice(a, "  (literal \"/dev/null\") (regex #\"^/dev/tty\") (regex #\"^/dev/fd/\"))\n") catch return "out of memory";
        if (!pol.network) b.appendSlice(a, "(deny network-outbound (remote ip))\n") catch return "out of memory";
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, &.{ "/usr/bin/sandbox-exec", "-p", b.items }) catch return "out of memory";
        argv.appendSlice(a, cmd) catch return "out of memory";
        return execArgv(a, io, argv.items);
    }
};
