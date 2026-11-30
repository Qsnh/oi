//! The few process primitives that differ between POSIX and Windows.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const is_windows = builtin.os.tag == .windows;

/// The environment helper programs inherit (clipboard, keychain, browser,
/// updater): the process environment minus what no child may see, such as
/// the terminal's `OSC7577_TOKEN`. Null: the process environment as is.
/// Shell, MCP and hook children get `Kernel.child_env` instead.
pub var inherited_env: ?*const std.process.Environ.Map = null;

pub fn pid() i64 {
    if (is_windows) return std.os.windows.GetCurrentProcessId();
    return std.c.getpid();
}

/// The argv the bash tool runs `cmd` with. On Windows: Git for Windows'
/// bash when installed (models write bash), else PowerShell.
pub fn shellArgv(a: Allocator, io: Io, env: *const std.process.Environ.Map, cmd: []const u8) Allocator.Error![]const []const u8 {
    if (is_windows) {
        if (findBash(a, io, env)) |bash| return a.dupe([]const u8, &.{ bash, "-c", cmd });
        return a.dupe([]const u8, &.{ "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", cmd });
    }
    if (builtin.os.tag == .linux or builtin.os.tag.isDarwin()) return a.dupe([]const u8, &.{ "/bin/bash", "-c", cmd });
    return a.dupe([]const u8, &.{ "sh", "-c", cmd });
}

pub fn shellName(a: Allocator, io: Io, env: *const std.process.Environ.Map) []const u8 {
    if (!is_windows) return "bash";
    return if (findBash(a, io, env) != null) "bash (Git for Windows)" else "powershell";
}

fn findBash(a: Allocator, io: Io, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("OI_SHELL")) |v| if (v.len > 0) return v;
    // System32\bash.exe is the WSL launcher, which runs in another filesystem.
    var candidates: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, env.get("PATH") orelse "", ';');
    while (it.next()) |dir| {
        if (dir.len == 0 or std.ascii.findIgnoreCase(dir, "system32") != null) continue;
        candidates.append(a, std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, dir, "\\/"), "\\bash.exe" }) catch continue) catch {};
    }
    for ([_][]const u8{ "ProgramFiles", "ProgramW6432", "LOCALAPPDATA" }) |name| {
        const base = env.get(name) orelse continue;
        candidates.append(a, std.mem.concat(a, u8, &.{ base, "\\Git\\bin\\bash.exe" }) catch continue) catch {};
        candidates.append(a, std.mem.concat(a, u8, &.{ base, "\\Programs\\Git\\bin\\bash.exe" }) catch continue) catch {};
    }
    for (candidates.items) |c| {
        Io.Dir.cwd().access(io, c, .{}) catch continue;
        return c;
    }
    return null;
}

/// Stops `child` and its descendants. The sandbox helper makes each child a
/// session leader, so on POSIX the whole process group gets the signal;
/// Windows has no process groups to signal, so taskkill /T ends the tree.
pub fn killTree(a: Allocator, io: Io, child: *std.process.Child) void {
    const id = child.id orelse return;
    if (is_windows) {
        const child_pid = win32.GetProcessId(id);
        const pid_s = std.fmt.allocPrint(a, "{d}", .{child_pid}) catch return;
        if (std.process.run(a, io, .{ .argv = &.{ "taskkill", "/F", "/T", "/PID", pid_s }, .environ_map = inherited_env })) |_| {} else |_| {}
    } else {
        _ = std.c.kill(-id, .KILL);
        _ = std.c.kill(id, .KILL);
    }
}

/// Ignores SIGPIPE so a closed socket or pipe surfaces as an error.
pub fn ignoreSigpipe() void {
    if (is_windows) return;
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &act, null);
}

/// An anonymous pipe: `[0]` reads, `[1]` writes. Both ends are inheritable
/// only when handed to a child.
pub fn pipe() ![2]Io.File {
    if (is_windows) {
        const windows = std.os.windows;
        var rd: windows.HANDLE = undefined;
        var wr: windows.HANDLE = undefined;
        var sa: windows.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = .TRUE };
        if (win32.CreatePipe(&rd, &wr, &sa, 0) == .FALSE) return error.PipeFailed;
        return .{ .{ .handle = rd, .flags = .{ .nonblocking = false } }, .{ .handle = wr, .flags = .{ .nonblocking = false } } };
    }
    var fds: [2]std.c.fd_t = undefined;
    if (builtin.os.tag.isDarwin()) {
        // no pipe2 on macOS
        if (std.c.pipe(&fds) != 0) return error.PipeFailed;
        for (fds) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    } else if (std.c.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
    return .{ .{ .handle = fds[0], .flags = .{ .nonblocking = false } }, .{ .handle = fds[1], .flags = .{ .nonblocking = false } } };
}

/// kernel32 entry points std.os.windows does not declare.
const win32 = if (is_windows) struct {
    const windows = std.os.windows;
    extern "kernel32" fn GetProcessId(process: windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn CreatePipe(r: *windows.HANDLE, w: *windows.HANDLE, sa: ?*windows.SECURITY_ATTRIBUTES, size: u32) callconv(.winapi) windows.BOOL;
} else struct {};
