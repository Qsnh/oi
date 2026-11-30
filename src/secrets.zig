//! Secret discipline:
//!  * credentials come from the OS keychain (or, on a machine without one,
//!    its 0600 stand-in file) or from named env refs, never from plaintext
//!    config;
//!  * every known secret value is scrubbed from tool output before it is
//!    logged or shown to the model;
//!  * secret env vars are stripped from the environment of shell and MCP
//!    children unless a server explicitly references them.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const platform = @import("platform.zig");

pub const Secret = struct {
    name: []const u8,
    value: []const u8,
};

/// Tracked secret values. Appended from any thread that resolves a
/// credential; read on the main thread when redacting.
pub const Set = struct {
    mu: Io.Mutex = .init,
    items: std.ArrayList(Secret) = .empty,

    /// Tracks a value (strings are copied into `a`). Short values are
    /// ignored: redacting them would mangle ordinary output.
    pub fn add(s: *Set, a: Allocator, io: Io, name: []const u8, value: []const u8) void {
        if (value.len < 8) return;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        for (s.items.items) |it| if (std.mem.eql(u8, it.value, value)) return;
        const n = a.dupe(u8, name) catch return;
        const v = a.dupe(u8, value) catch return;
        s.items.append(a, .{ .name = n, .value = v }) catch {};
    }
};

const name_markers = [_][]const u8{ "KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH", "COOKIE", "SESSION" };

pub fn isSecretName(name: []const u8) bool {
    var buf: [256]u8 = undefined;
    const up = std.ascii.upperString(buf[0..@min(name.len, buf.len)], name[0..@min(name.len, buf.len)]);
    for (name_markers) |m| if (std.mem.find(u8, up, m) != null) return true;
    return false;
}

/// Values that are obviously credentials even under an innocuous name
/// ("sk-...", "ghp_...", long mixed-case alphanumerics).
pub fn looksLikeSecretValue(v: []const u8) bool {
    const prefixes = [_][]const u8{ "sk-", "sk_", "ghp_", "gho_", "ghs_", "github_pat_", "xox", "AKIA", "glpat-", "AIza", "eyJ" };
    for (prefixes) |p| if (std.mem.startsWith(u8, v, p) and v.len >= 16) return true;
    if (v.len >= 32 and std.mem.findAny(u8, v, " /\\") == null) {
        var lower = false;
        var upper = false;
        var digit = false;
        for (v) |c| switch (c) {
            'a'...'z' => lower = true,
            'A'...'Z' => upper = true,
            '0'...'9' => digit = true,
            else => {},
        };
        return lower and upper and digit;
    }
    return false;
}

/// Tracks secret-looking variables of the process environment.
pub fn fromEnv(s: *Set, a: Allocator, env: *const Environ.Map) !void {
    var it = env.iterator();
    while (it.next()) |e| {
        if (isSecretName(e.key_ptr.*) or looksLikeSecretValue(e.value_ptr.*)) {
            const v = e.value_ptr.*;
            if (v.len < 8) continue;
            const dup = for (s.items.items) |x| {
                if (std.mem.eql(u8, x.value, v)) break true;
            } else false;
            if (!dup) try s.items.append(a, .{ .name = try a.dupe(u8, e.key_ptr.*), .value = try a.dupe(u8, v) });
        }
    }
}

/// Fills `out` with the process environment minus secret variables.
pub fn scrubbedEnv(out: *Environ.Map, env: *const Environ.Map) !void {
    var it = env.iterator();
    while (it.next()) |e| {
        if (isSecretName(e.key_ptr.*) or looksLikeSecretValue(e.value_ptr.*)) continue;
        try out.put(e.key_ptr.*, e.value_ptr.*);
    }
}

/// Well-known credential formats are scrubbed even when the value is not a
/// tracked secret (e.g. a token printed from a file the agent just read).
const token_patterns = [_][]const u8{ "sk-ant-", "sk-proj-", "ghp_", "gho_", "ghs_", "ghu_", "github_pat_", "glpat-", "xoxb-", "xoxp-", "AKIA", "AIza" };

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

pub fn redactPatterns(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var copied: usize = 0;
    outer: while (i < text.len) {
        if (i == 0 or !isTokenChar(text[i - 1])) {
            for (token_patterns) |p| {
                if (!std.mem.startsWith(u8, text[i..], p)) continue;
                var j = i + p.len;
                while (j < text.len and isTokenChar(text[j])) j += 1;
                if (j - i - p.len >= 12) {
                    try out.appendSlice(a, text[copied..i]);
                    try out.print(a, "[REDACTED:{s}]", .{std.mem.trimEnd(u8, p, "-_")});
                    i = j;
                    copied = j;
                    continue :outer;
                }
            }
        }
        i += 1;
    }
    if (copied == 0) return text;
    try out.appendSlice(a, text[copied..]);
    return out.toOwnedSlice(a);
}

/// Replaces every tracked secret with a [REDACTED:NAME] marker, then
/// scrubs well-known token formats. Main thread.
pub fn redact(s: *Set, a: Allocator, io: Io, text: []const u8) Allocator.Error![]const u8 {
    var out = try redactPatterns(a, text);
    s.mu.lockUncancelable(io);
    defer s.mu.unlock(io);
    for (s.items.items) |it| {
        if (std.mem.find(u8, out, it.value) == null) continue;
        const repl = try std.fmt.allocPrint(a, "[REDACTED:{s}]", .{it.name});
        out = try std.mem.replaceOwned(u8, a, out, it.value, repl);
    }
    return out;
}

// ---- OS keychain ------------------------------------------------------------------
// Linux: libsecret's `secret-tool`; macOS: `security`; Windows: Credential
// Manager (generic credentials named "oi:<account>"). Items live under
// service "oi" with the given account name.
//
// A machine without a keychain (a container, a VM, a headless server with
// no secret service) still has to keep a key: an item the OS keychain does
// not take goes to <data dir>/secrets.json, a 0600 file. An item in that
// file wins over the keychain, so it is dropped once the keychain takes
// the item.

const is_windows = builtin.os.tag == .windows;
const is_darwin = builtin.os.tag.isDarwin();

/// The stored value, allocated in `a`; null when absent or unavailable.
pub fn keychainGet(a: Allocator, io: Io, name: []const u8) ?[]const u8 {
    if (file_store.override()) |p| return file_store.get(a, io, p, name);
    if (file_store.fallback(a)) |p| if (file_store.get(a, io, p, name)) |v| return v;
    return os.get(a, io, name);
}

pub fn keychainSet(a: Allocator, io: Io, name: []const u8, value: []const u8) bool {
    if (file_store.override()) |p| return file_store.set(a, io, p, name, value);
    const fb = file_store.fallback(a);
    if (os.set(a, io, name, value)) {
        if (fb) |p| _ = file_store.set(a, io, p, name, null);
        return true;
    }
    return if (fb) |p| file_store.set(a, io, p, name, value) else false;
}

pub fn keychainDelete(a: Allocator, io: Io, name: []const u8) bool {
    if (file_store.override()) |p| return file_store.set(a, io, p, name, null);
    const in_file = if (file_store.fallback(a)) |p| file_store.set(a, io, p, name, null) else false;
    return os.delete(a, io, name) or in_file;
}

/// Account names stored under service "oi". The OS keychain is listed on
/// Linux and Windows only: macOS has no cheap listing, so callers there
/// check names one by one.
pub fn keychainAccounts(a: Allocator, io: Io) []const []const u8 {
    if (file_store.override()) |p| return file_store.accounts(a, io, p);
    const in_os = os.accounts(a, io);
    const in_file = if (file_store.fallback(a)) |p| file_store.accounts(a, io, p) else return in_os;
    if (in_file.len == 0) return in_os;
    var out: std.ArrayList([]const u8) = .empty;
    out.appendSlice(a, in_file) catch return in_os;
    for (in_os) |x| {
        for (in_file) |y| {
            if (std.mem.eql(u8, x, y)) break;
        } else out.append(a, x) catch break;
    }
    return out.items;
}

/// Where item `name` is kept, for messages: "the OS keychain", or the path
/// of the file that stands in for it.
pub fn storeOf(a: Allocator, io: Io, name: []const u8) []const u8 {
    if (file_store.override()) |p| return p;
    if (file_store.fallback(a)) |p| if (file_store.get(a, io, p, name) != null) return p;
    return "the OS keychain";
}

/// The files that may hold stored secrets, as the process environment
/// names them: OI_KEYCHAIN_FILE and the fallback file.
pub fn storeFiles(a: Allocator, env: *const Environ.Map) [2]?[]const u8 {
    const override = env.get("OI_KEYCHAIN_FILE") orelse "";
    return .{
        if (override.len > 0) override else null,
        fallbackPath(a, env.get("XDG_DATA_HOME") orelse "", env.get(if (is_windows) "USERPROFILE" else "HOME") orelse ""),
    };
}

/// <data dir>/secrets.json, the data dir being config.zig's: $XDG_DATA_HOME/oi,
/// else ~/.local/share/oi.
fn fallbackPath(a: Allocator, xdg_data_home: []const u8, home: []const u8) ?[]const u8 {
    if (xdg_data_home.len > 0) return std.fs.path.join(a, &.{ xdg_data_home, "oi", "secrets.json" }) catch null;
    if (home.len == 0) return null;
    return std.fs.path.join(a, &.{ home, ".local", "share", "oi", "secrets.json" }) catch null;
}

const os = struct {
    fn get(a: Allocator, io: Io, name: []const u8) ?[]const u8 {
        if (is_windows) return win.get(a, name);
        const argv: []const []const u8 = if (is_darwin)
            &.{ "security", "find-generic-password", "-s", "oi", "-a", name, "-w" }
        else
            &.{ "secret-tool", "lookup", "service", "oi", "account", name };
        const r = std.process.run(a, io, .{ .argv = argv, .environ_map = platform.inherited_env }) catch return null;
        if (!(r.term == .exited and r.term.exited == 0)) return null;
        const v = std.mem.trimEnd(u8, r.stdout, "\r\n");
        return if (v.len > 0) v else null;
    }

    fn set(a: Allocator, io: Io, name: []const u8, value: []const u8) bool {
        if (is_windows) return win.set(a, name, value);
        if (is_darwin) {
            const r = std.process.run(a, io, .{ .argv = &.{ "security", "add-generic-password", "-U", "-s", "oi", "-a", name, "-w", value }, .environ_map = platform.inherited_env }) catch return false;
            return r.term == .exited and r.term.exited == 0;
        }
        const label = std.fmt.allocPrint(a, "oi: {s}", .{name}) catch return false;
        var child = std.process.spawn(io, .{
            .argv = &.{ "secret-tool", "store", "--label", label, "service", "oi", "account", name },
            .environ_map = platform.inherited_env,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return false;
        if (child.stdin) |f| {
            var w = f.writerStreaming(io, &.{});
            w.interface.writeAll(value) catch {};
            f.close(io);
            child.stdin = null;
        }
        const term = child.wait(io) catch return false;
        return term == .exited and term.exited == 0;
    }

    fn delete(a: Allocator, io: Io, name: []const u8) bool {
        if (is_windows) return win.delete(a, name);
        const argv: []const []const u8 = if (is_darwin)
            &.{ "security", "delete-generic-password", "-s", "oi", "-a", name }
        else
            &.{ "secret-tool", "clear", "service", "oi", "account", name };
        const r = std.process.run(a, io, .{ .argv = argv, .environ_map = platform.inherited_env }) catch return false;
        return r.term == .exited and r.term.exited == 0;
    }

    fn accounts(a: Allocator, io: Io) []const []const u8 {
        if (is_windows) return win.accounts(a);
        if (is_darwin) return &.{};
        const r = std.process.run(a, io, .{ .argv = &.{ "secret-tool", "search", "--all", "service", "oi" }, .environ_map = platform.inherited_env }) catch return &.{};
        if (!(r.term == .exited and r.term.exited == 0)) return &.{};
        // secret-tool prints attributes to stderr and secrets to stdout
        var out: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, r.stderr, '\n');
        const marker = "attribute.account = ";
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, marker)) {
                out.append(a, std.mem.trim(u8, line[marker.len..], " \t\r")) catch break;
            }
        }
        return out.items;
    }
};

/// A 0600 JSON file ({"name": "value"}) holding keychain items.
const file_store = struct {
    /// OI_KEYCHAIN_FILE=<path>: this file replaces the OS keychain, for
    /// tests and for machines that should never use one.
    fn override() ?[]const u8 {
        return envVar("OI_KEYCHAIN_FILE");
    }

    /// The file that takes the items the OS keychain does not.
    fn fallback(a: Allocator) ?[]const u8 {
        return fallbackPath(a, envVar("XDG_DATA_HOME") orelse "", envVar(if (is_windows) "USERPROFILE" else "HOME") orelse "");
    }

    fn envVar(name: [*:0]const u8) ?[]const u8 {
        const s = std.mem.span(std.c.getenv(name) orelse return null);
        return if (s.len > 0) s else null;
    }

    fn load(a: Allocator, io: Io, p: []const u8) ?std.json.ObjectMap {
        const data = Io.Dir.cwd().readFileAlloc(io, p, a, .limited(4 << 20)) catch return null;
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{ .allocate = .alloc_always }) catch return null;
        return if (v == .object) v.object else null;
    }

    fn get(a: Allocator, io: Io, p: []const u8, name: []const u8) ?[]const u8 {
        const m = load(a, io, p) orelse return null;
        const v = m.get(name) orelse return null;
        return if (v == .string and v.string.len > 0) v.string else null;
    }

    /// Stores (or, with a null value, deletes) one item. The file is
    /// replaced by a rename, so a reader never sees half of it.
    fn set(a: Allocator, io: Io, p: []const u8, name: []const u8, value: ?[]const u8) bool {
        var m: std.json.ObjectMap = load(a, io, p) orelse .empty;
        if (value) |v| {
            m.put(a, name, .{ .string = v }) catch return false;
        } else if (!m.orderedRemove(name)) return false;
        const text = std.json.Stringify.valueAlloc(a, std.json.Value{ .object = m }, .{}) catch return false;
        const cwd = Io.Dir.cwd();
        if (std.fs.path.dirname(p)) |dir| cwd.createDirPath(io, dir) catch {};
        const tmp = std.fmt.allocPrint(a, "{s}.{d}.tmp", .{ p, platform.pid() }) catch return false;
        const perms: Io.File.Permissions = if (is_windows) .default_file else .fromMode(0o600);
        {
            var f = cwd.createFile(io, tmp, .{ .permissions = perms }) catch return false;
            defer f.close(io);
            // a leftover file keeps its mode on open; tighten it
            if (!is_windows) f.setPermissions(io, perms) catch {};
            f.writeStreamingAll(io, text) catch {
                cwd.deleteFile(io, tmp) catch {};
                return false;
            };
        }
        cwd.rename(tmp, cwd, p, io) catch {
            cwd.deleteFile(io, tmp) catch {};
            return false;
        };
        return true;
    }

    fn accounts(a: Allocator, io: Io, p: []const u8) []const []const u8 {
        const m = load(a, io, p) orelse return &.{};
        return m.keys();
    }
};

const win = if (is_windows) struct {
    const windows = std.os.windows;
    const CREDENTIALW = extern struct {
        Flags: u32,
        Type: u32,
        TargetName: ?[*:0]u16,
        Comment: ?[*:0]u16,
        LastWritten: windows.FILETIME,
        CredentialBlobSize: u32,
        CredentialBlob: ?[*]u8,
        Persist: u32,
        AttributeCount: u32,
        Attributes: ?*anyopaque,
        TargetAlias: ?[*:0]u16,
        UserName: ?[*:0]u16,
    };
    const CRED_TYPE_GENERIC = 1;
    const CRED_PERSIST_LOCAL_MACHINE = 2;
    extern "advapi32" fn CredWriteW(cred: *const CREDENTIALW, flags: u32) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn CredReadW(target: [*:0]const u16, typ: u32, flags: u32, cred: **CREDENTIALW) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn CredDeleteW(target: [*:0]const u16, typ: u32, flags: u32) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn CredEnumerateW(filter: ?[*:0]const u16, flags: u32, count: *u32, creds: *[*]*CREDENTIALW) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn CredFree(buffer: *anyopaque) callconv(.winapi) void;

    fn target(a: Allocator, name: []const u8) ?[:0]u16 {
        const t = std.fmt.allocPrint(a, "oi:{s}", .{name}) catch return null;
        return std.unicode.utf8ToUtf16LeAllocZ(a, t) catch null;
    }

    fn get(a: Allocator, name: []const u8) ?[]const u8 {
        const t = target(a, name) orelse return null;
        var cred: *CREDENTIALW = undefined;
        if (CredReadW(t, CRED_TYPE_GENERIC, 0, &cred) == .FALSE) return null;
        defer CredFree(cred);
        const blob = cred.CredentialBlob orelse return null;
        if (cred.CredentialBlobSize == 0) return null;
        return a.dupe(u8, blob[0..cred.CredentialBlobSize]) catch null;
    }

    fn set(a: Allocator, name: []const u8, value: []const u8) bool {
        const t = target(a, name) orelse return false;
        const user = std.unicode.utf8ToUtf16LeAllocZ(a, name) catch return false;
        const cred: CREDENTIALW = .{
            .Flags = 0,
            .Type = CRED_TYPE_GENERIC,
            .TargetName = t,
            .Comment = null,
            .LastWritten = std.mem.zeroes(windows.FILETIME),
            .CredentialBlobSize = @intCast(value.len),
            .CredentialBlob = @constCast(value.ptr),
            .Persist = CRED_PERSIST_LOCAL_MACHINE,
            .AttributeCount = 0,
            .Attributes = null,
            .TargetAlias = null,
            .UserName = user,
        };
        return CredWriteW(&cred, 0) != .FALSE;
    }

    fn delete(a: Allocator, name: []const u8) bool {
        const t = target(a, name) orelse return false;
        return CredDeleteW(t, CRED_TYPE_GENERIC, 0) != .FALSE;
    }

    fn accounts(a: Allocator) []const []const u8 {
        var count: u32 = 0;
        var creds: [*]*CREDENTIALW = undefined;
        const filter = std.unicode.utf8ToUtf16LeAllocZ(a, "oi:*") catch return &.{};
        if (CredEnumerateW(filter, 0, &count, &creds) == .FALSE) return &.{};
        defer CredFree(@ptrCast(creds));
        var out: std.ArrayList([]const u8) = .empty;
        for (creds[0..count]) |c| {
            const tn = c.TargetName orelse continue;
            const t = std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(tn)) catch continue;
            if (std.mem.startsWith(u8, t, "oi:")) out.append(a, t[3..]) catch break;
        }
        return out.items;
    }
} else struct {};

test redactPatterns {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("leak [REDACTED:sk-ant] ok", try redactPatterns(a, "leak sk-ant-api03-abcdefghijklmnop ok"));
    try std.testing.expectEqualStrings("short sk-ant-abc", try redactPatterns(a, "short sk-ant-abc"));
    try std.testing.expect(isSecretName("GITHUB_TOKEN"));
    try std.testing.expect(!isSecretName("PATH"));
    try std.testing.expect(looksLikeSecretValue("ghp_0123456789abcdefABCD"));
}
