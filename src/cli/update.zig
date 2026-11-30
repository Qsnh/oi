//! Self-update from GitHub Releases. Every release carries one binary per
//! platform, checksums.txt (sha256sum format) and latest.json ({"version"}).
//! `oi update` installs the newest release now; interactive sessions also
//! start a detached checker once a day that installs it for the next run,
//! unless auto_update is false in config or OI_NO_UPDATE is set. Local
//! builds (version "dev") never update themselves.

const std = @import("std");
const builtin = @import("builtin");
const oi = @import("oi");
const term = @import("term.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const util = oi.util;
const json = oi.json;

const default_releases_url = "https://github.com/egoist/oi/releases";
const interval_s = 24 * 3600;
const is_windows = builtin.os.tag == .windows;

/// The release asset for this platform, as named by the release workflow.
pub fn assetName() []const u8 {
    const os_name = switch (builtin.os.tag) {
        .windows => "windows",
        .macos => "darwin",
        else => "linux",
    };
    const arch = if (builtin.cpu.arch == .aarch64) "arm64" else "x64";
    return "oi-" ++ os_name ++ "-" ++ arch ++ (if (is_windows) ".exe" else "");
}

fn releasesUrl(env: *const Environ.Map) []const u8 {
    const v = util.getenv(env, "OI_RELEASES_URL");
    return if (v.len > 0) std.mem.trimEnd(u8, v, "/") else default_releases_url;
}

/// Numeric comparison of dotted versions; a leading "v" and any "-suffix"
/// are ignored.
pub fn versionNewer(a: []const u8, b: []const u8) bool {
    const parts = struct {
        fn parts(v: []const u8) [3]u64 {
            var s = if (std.mem.startsWith(u8, v, "v")) v[1..] else v;
            if (std.mem.findAny(u8, s, "-+")) |i| s = s[0..i];
            var out: [3]u64 = .{ 0, 0, 0 };
            var it = std.mem.splitScalar(u8, s, '.');
            var i: usize = 0;
            while (it.next()) |p| : (i += 1) {
                if (i >= 3) break;
                out[i] = std.fmt.parseInt(u64, p, 10) catch 0;
            }
            return out;
        }
    }.parts;
    const pa = parts(a);
    const pb = parts(b);
    for (pa, pb) |x, y| if (x != y) return x > y;
    return false;
}

/// What failed, for the user.
pub const Failure = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn set(f: *Failure, comptime fmt: []const u8, args: anytype) error{Failed} {
        f.len = if (std.fmt.bufPrint(&f.buf, fmt, args)) |s| s.len else |_| f.buf.len;
        return error.Failed;
    }

    pub fn message(f: *const Failure) []const u8 {
        return f.buf[0..f.len];
    }
};

const Updater = struct {
    arena: Allocator,
    io: Io,
    env: *const Environ.Map,
    client: std.http.Client,

    fn init(arena: Allocator, io: Io, env: *const Environ.Map) Updater {
        return .{ .arena = arena, .io = io, .env = env, .client = .{ .allocator = arena, .io = io } };
    }

    fn deinit(u: *Updater) void {
        u.client.deinit();
    }

    fn get(u: *Updater, url: []const u8, fail: *Failure) error{Failed}![]u8 {
        var aw: Io.Writer.Allocating = .init(u.arena);
        const ua = "oi/" ++ oi.version;
        const res = u.client.fetch(.{
            .location = .{ .url = url },
            .response_writer = &aw.writer,
            .headers = .{ .user_agent = .{ .override = ua } },
        }) catch |e| return fail.set("{s}: {s}", .{ url, @errorName(e) });
        if (res.status != .ok) return fail.set("{s}: HTTP {d}", .{ url, @backingInt(res.status) });
        return aw.written();
    }

    fn latestVersion(u: *Updater, fail: *Failure) error{Failed}![]const u8 {
        const url = std.fmt.allocPrint(u.arena, "{s}/latest/download/latest.json", .{releasesUrl(u.env)}) catch return fail.set("out of memory", .{});
        const body = try u.get(url, fail);
        const v = json.parseOrNull(u.arena, body) orelse return fail.set("latest.json has no version", .{});
        const ver = json.str(v, "version");
        if (ver.len == 0) return fail.set("latest.json has no version", .{});
        return if (std.mem.startsWith(u8, ver, "v")) ver[1..] else ver;
    }

    /// Downloads release `ver`, checks its sha256 against checksums.txt and
    /// replaces the running binary. The new binary takes effect on the next run.
    fn install(u: *Updater, ver: []const u8, fail: *Failure) error{Failed}!void {
        const a = u.arena;
        const exe = std.process.executablePathAlloc(u.io, a) catch return fail.set("cannot find the running binary", .{});
        const base = std.fmt.allocPrint(a, "{s}/download/v{s}", .{ releasesUrl(u.env), ver }) catch return fail.set("out of memory", .{});
        const name = assetName();
        const sums = try u.get(std.fmt.allocPrint(a, "{s}/checksums.txt", .{base}) catch return fail.set("out of memory", .{}), fail);
        const want = checksumFor(sums, name) orelse return fail.set("release v{s} has no {s}", .{ ver, name });
        const bin = try u.get(std.fmt.allocPrint(a, "{s}/{s}", .{ base, name }) catch return fail.set("out of memory", .{}), fail);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bin, &digest, .{});
        const got = std.fmt.bytesToHex(digest, .lower);
        if (!std.ascii.eqlIgnoreCase(&got, want)) return fail.set("{s}: checksum mismatch, not installed", .{name});

        const dir = Io.Dir.cwd();
        const tmp = std.fmt.allocPrint(a, "{s}.new", .{exe}) catch return fail.set("out of memory", .{});
        dir.writeFile(u.io, .{ .sub_path = tmp, .data = bin, .flags = .{ .permissions = .executable_file } }) catch |e|
            return fail.set("cannot write {s} ({s}); reinstall with the install script, or with sudo if it lives in a system directory", .{ tmp, @errorName(e) });
        if (is_windows) {
            // A running .exe cannot be replaced, but it can be renamed out of the way.
            const old = std.fmt.allocPrint(a, "{s}.old", .{exe}) catch return fail.set("out of memory", .{});
            dir.deleteFile(u.io, old) catch {};
            dir.rename(exe, dir, old, u.io) catch |e| {
                dir.deleteFile(u.io, tmp) catch {};
                return fail.set("cannot move {s} aside: {s}", .{ exe, @errorName(e) });
            };
        }
        dir.rename(tmp, dir, exe, u.io) catch |e| {
            dir.deleteFile(u.io, tmp) catch {};
            return fail.set("cannot replace {s}: {s}", .{ exe, @errorName(e) });
        };
    }
};

/// The sha256 that checksums.txt lists for `name`.
pub fn checksumFor(sums: []const u8, name: []const u8) ?[]const u8 {
    var want: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, sums, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeAny(u8, line, " \t\r");
        const sum = f.next() orelse continue;
        var file = f.next() orelse continue;
        if (f.next() != null) continue;
        if (std.mem.startsWith(u8, file, "*")) file = file[1..];
        if (std.mem.eql(u8, file, name)) want = sum;
    }
    return want;
}

/// The binary a Windows update moved aside, deleted once it no longer runs.
pub fn cleanup(arena: Allocator, io: Io) void {
    if (!is_windows) return;
    const exe = std.process.executablePathAlloc(io, arena) catch return;
    const old = std.fmt.allocPrint(arena, "{s}.old", .{exe}) catch return;
    Io.Dir.cwd().deleteFile(io, old) catch {};
}

fn print(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stdout().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

/// `oi update [--check]`.
pub fn command(arena: Allocator, io: Io, env: *const Environ.Map, rest: []const []const u8) u8 {
    const check = rest.len > 0 and std.mem.eql(u8, rest[0], "--check");
    var u: Updater = .init(arena, io, env);
    defer u.deinit();
    var fail: Failure = .{};
    const latest = u.latestVersion(&fail) catch {
        std.debug.print("oi update: {s}\n", .{fail.message()});
        return 1;
    };
    const version = oi.version;
    if (std.mem.eql(u8, version, "dev")) {
        print(io, "oi {s} is a local build; the latest release is {s}. Install releases with the install script (see README).\n", .{ version, latest });
        return 0;
    }
    if (!versionNewer(latest, version)) {
        print(io, "oi {s} is up to date\n", .{version});
        return 0;
    }
    if (check) {
        print(io, "oi {s} is available (this is {s}); run: oi update\n", .{ latest, version });
        return 0;
    }
    std.debug.print("updating oi {s} → {s} …\n", .{ version, latest });
    u.install(latest, &fail) catch {
        std.debug.print("oi update: {s}\n", .{fail.message()});
        return 1;
    };
    print(io, "oi updated to {s}\n", .{latest});
    return 0;
}

// ---- background updates ---------------------------------------------------------------

/// Starts the once-a-day check for an interactive session as a detached
/// `oi __update <data dir>` process, so quitting oi, Ctrl+C or closing the
/// terminal never interrupts a download or the binary swap.
pub fn inBackground(arena: Allocator, io: Io, env: *const Environ.Map, cfg: *const oi.config.Config) void {
    if (std.mem.eql(u8, oi.version, "dev") or !cfg.auto_update or util.getenv(env, "OI_NO_UPDATE").len > 0) return;
    const dir = Io.Dir.cwd();
    const stamp = util.join(arena, &.{ cfg.data_dir, "update-check" }) catch return;
    if (dir.statFile(io, stamp, .{})) |st| {
        const age = Io.Clock.real.now(io).toSeconds() - st.mtime.toSeconds();
        if (age < interval_s) return;
    } else |_| {}
    const exe = std.process.executablePathAlloc(io, arena) catch return;
    // Stamped before the child starts, so sessions opened meanwhile do not
    // start a second check; the child removes the stamp if the check fails.
    util.writeFile(io, stamp, oi.version) catch return;
    _ = std.process.spawn(io, .{
        .argv = &.{ exe, "__update", cfg.data_dir },
        .environ_map = oi.platform.inherited_env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch {
        dir.deleteFile(io, stamp) catch {};
    };
}

/// Entry point of the detached checker. A finished update or a failure
/// leaves a note in <data dir>/update-note for the next session to show.
pub fn main(arena: Allocator, io: Io, env: *const Environ.Map, args: []const []const u8) u8 {
    if (args.len != 1) return 2;
    term.detachFromTerminal();
    const data_dir = args[0];
    var u: Updater = .init(arena, io, env);
    defer u.deinit();
    var fail: Failure = .{};
    const latest = u.latestVersion(&fail) catch {
        const stamp = util.join(arena, &.{ data_dir, "update-check" }) catch return 1;
        Io.Dir.cwd().deleteFile(io, stamp) catch {}; // retry next session
        return 1;
    };
    if (!versionNewer(latest, oi.version)) return 0;
    var note = std.fmt.allocPrint(arena, "oi updated to {s}; it takes effect next time you start oi", .{latest}) catch return 1;
    u.install(latest, &fail) catch {
        note = std.fmt.allocPrint(arena, "oi {s} is available, but updating failed: {s}", .{ latest, fail.message() }) catch return 1;
    };
    const path = util.join(arena, &.{ data_dir, "update-note" }) catch return 1;
    util.writeFile(io, path, note) catch {};
    return 0;
}

/// Shows, once, what the last background update did.
pub fn report(arena: Allocator, io: Io, cfg: *const oi.config.Config) void {
    const path = util.join(arena, &.{ cfg.data_dir, "update-note" }) catch return;
    const data = util.readFile(arena, io, path, 64 * 1024) orelse return;
    Io.Dir.cwd().deleteFile(io, path) catch {};
    if (data.len > 0) std.debug.print("\x1b[2m{s}\x1b[0m\n", .{data});
}

test versionNewer {
    try std.testing.expect(versionNewer("1.2.10", "1.2.9"));
    try std.testing.expect(versionNewer("v2.0.0", "1.9.9"));
    try std.testing.expect(!versionNewer("1.2.3-rc1", "1.2.3"));
    try std.testing.expect(!versionNewer("1.2.3", "1.2.3"));
}

test checksumFor {
    const sums = "abc123  oi-linux-x64\nDEF456 *oi-darwin-arm64\n";
    try std.testing.expectEqualStrings("DEF456", checksumFor(sums, "oi-darwin-arm64").?);
    try std.testing.expect(checksumFor(sums, "oi-windows-x64.exe") == null);
}
