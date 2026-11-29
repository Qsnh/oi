//! Configuration: defaults, then ~/.config/oi/config.json, then
//! <cwd>/.oi/config.json (later files win key by key), then OI_* env vars.
//! Command-line flags are applied by the caller on top.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");

pub const PermissionMode = enum {
    /// Reads auto-approved; writes, shell and MCP ask.
    ask,
    /// Everything inside the sandbox policy is approved.
    auto,
    /// Writes, shell and MCP are denied.
    read_only,

    pub fn parse(s: []const u8) ?PermissionMode {
        if (std.mem.eql(u8, s, "ask")) return .ask;
        if (std.mem.eql(u8, s, "auto")) return .auto;
        inline for (.{ "read-only", "readonly", "read_only" }) |n| if (std.mem.eql(u8, s, n)) return .read_only;
        return null;
    }

    pub fn name(m: PermissionMode) []const u8 {
        return switch (m) {
            .ask => "ask",
            .auto => "auto",
            .read_only => "read-only",
        };
    }

    /// Shift+Tab order.
    pub fn next(m: PermissionMode) PermissionMode {
        return switch (m) {
            .ask => .auto,
            .auto => .read_only,
            .read_only => .ask,
        };
    }
};

pub const SandboxMode = enum {
    /// Use the OS sandbox when the kernel supports it, warn otherwise.
    auto,
    /// Refuse to run shell/MCP without an OS sandbox.
    require,
    off,

    pub fn parse(s: []const u8) ?SandboxMode {
        return std.meta.stringToEnum(SandboxMode, s);
    }
};

pub const PromptCache = enum {
    @"5m",
    @"1h",
    off,
};

pub const default_model = "anthropic/claude-opus-5-5";
pub const effort_levels = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };

pub const Config = struct {
    cwd: []const u8,
    data_dir: []const u8,
    db_path: []const u8,
    /// Only "mock" is special (tests); otherwise part of `model`.
    provider: []const u8 = "",
    /// "provider/model"; bare ids resolve through the catalog.
    model: []const u8 = default_model,
    /// none|minimal|low|medium|high|xhigh|max, clamped per model.
    effort: []const u8 = "high",
    max_tokens: u32 = 64000,
    prompt_cache: PromptCache = .@"5m",
    /// User provider definitions (catalog.applyConfig).
    providers: ?json.Value = null,
    mode: PermissionMode = .ask,
    sandbox: SandboxMode = .auto,
    /// Outbound TCP from shell/MCP children.
    network: bool = true,
    write_roots: std.ArrayList([]const u8) = .empty,
    max_steps: u32 = 200,
    /// Input tokens that trigger compaction.
    compact_threshold: i64 = 400_000,
    mock_script: []const u8 = "",
    bash_timeout_ms: u32 = 120_000,
    codemode_mem_mb: u32 = 64,
    codemode_ms: u32 = 60_000,
    plugin_mem_mb: u32 = 128,
    plugin_files: std.ArrayList([]const u8) = .empty,
    no_plugins: bool = false,
    /// Install new releases in the background.
    auto_update: bool = true,
    /// The `agent` tool: on, explicit (only when the user asks), or off.
    subagents: Subagents = .on,
    /// Running sub-agents across the whole kernel; more wait in a queue.
    subagent_max_parallel: u32 = 6,
    /// How deep agents may nest (1 = children cannot spawn children).
    subagent_max_depth: u8 = 1,
    /// Stop a root turn (and its sub-agents) once its estimated cost
    /// crosses this many USD (0 = no budget).
    budget_usd: f64 = 0,
};

pub const Subagents = enum {
    on,
    /// Offered, but described as "only when the user asks for it".
    explicit,
    off,
};

/// Defaults for this process: cwd, data dir and database path.
pub fn defaults(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Config {
    const cwd = try std.process.currentPathAlloc(io, arena);
    const data_dir = if (env.get("XDG_DATA_HOME")) |x| (if (x.len > 0) try util.join(arena, &.{ x, "oi" }) else null) else null;
    const dd = data_dir orelse try util.join(arena, &.{ util.homeDir(env), ".local", "share", "oi" });
    return .{
        .cwd = cwd,
        .data_dir = dd,
        .db_path = try util.join(arena, &.{ dd, "oi.db" }),
    };
}

/// A configuration problem: which file and what is wrong with it.
pub const Diagnostic = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    pub fn set(d: *Diagnostic, comptime fmt: []const u8, args: anytype) error{InvalidConfig} {
        d.len = if (std.fmt.bufPrint(&d.buf, fmt, args)) |s| s.len else |_| d.buf.len;
        return error.InvalidConfig;
    }

    pub fn message(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }
};

pub const LoadError = error{ InvalidConfig, OutOfMemory };

/// Applies the user and project config files, then env overrides.
pub fn load(cfg: *Config, arena: Allocator, io: Io, env: *const std.process.Environ.Map, diag: *Diagnostic) LoadError!void {
    const files = [_][]const u8{
        try util.join(arena, &.{ try util.configHome(arena, env), "config.json" }),
        try util.join(arena, &.{ cfg.cwd, ".oi", "config.json" }),
    };
    for (files) |p| {
        const data = util.readFile(arena, io, p, 4 << 20) orelse continue;
        const v = json.parseOrNull(arena, data) orelse return diag.set("{s}: invalid JSON", .{p});
        applyJson(cfg, arena, v, diag) catch |e| switch (e) {
            error.InvalidConfig => {
                var inner: [512]u8 = undefined;
                const m = inner[0..diag.len];
                @memcpy(m, diag.message());
                return diag.set("{s}: {s}", .{ p, m });
            },
            else => |x| return x,
        };
    }
    if (env.get("OI_PROVIDER")) |v| if (v.len > 0) {
        cfg.provider = v;
    };
    if (env.get("OI_MODEL")) |v| if (v.len > 0) {
        cfg.model = v;
    };
    if (env.get("OI_DB")) |v| if (v.len > 0) {
        cfg.db_path = v;
    };
    if (env.get("OI_MOCK_SCRIPT")) |v| if (v.len > 0) {
        cfg.mock_script = v;
        if (cfg.provider.len == 0) cfg.provider = "mock";
    };
}

/// Applies one config document. Strings are borrowed from `v` (arena-owned).
pub fn applyJson(cfg: *Config, arena: Allocator, v: json.Value, diag: *Diagnostic) LoadError!void {
    if (v != .object) return diag.set("config must be an object", .{});
    if (json.str(v, "model").len > 0) cfg.model = json.str(v, "model");
    // legacy form {"provider": "openai", "model": "gpt-..."}
    const prov = json.str(v, "provider");
    if (prov.len > 0) {
        if (std.mem.eql(u8, prov, "mock")) {
            cfg.provider = prov;
        } else if (std.mem.findScalar(u8, cfg.model, '/') == null) {
            cfg.model = try std.mem.concat(arena, u8, &.{ prov, "/", cfg.model });
        }
    }
    if (json.get(v, "providers")) |pv| {
        // later files extend earlier ones
        if (cfg.providers) |*dst| {
            if (dst.* == .object and pv == .object) {
                var it = pv.object.iterator();
                while (it.next()) |e| try dst.object.put(arena, e.key_ptr.*, e.value_ptr.*);
            }
        } else cfg.providers = pv;
    }
    if (json.str(v, "effort").len > 0) cfg.effort = json.str(v, "effort");
    if (json.str(v, "prompt_cache").len > 0) {
        const s = json.str(v, "prompt_cache");
        cfg.prompt_cache = std.meta.stringToEnum(PromptCache, s) orelse
            return diag.set("prompt_cache must be 5m, 1h or off (got \"{s}\")", .{s});
    }
    inline for (.{
        .{ "max_tokens", "max_tokens" },
        .{ "max_steps", "max_steps" },
        .{ "compact_threshold", "compact_threshold" },
        .{ "bash_timeout_ms", "bash_timeout_ms" },
        .{ "codemode_mem_mb", "codemode_mem_mb" },
        .{ "codemode_timeout_ms", "codemode_ms" },
        .{ "plugin_mem_mb", "plugin_mem_mb" },
        .{ "subagent_max_parallel", "subagent_max_parallel" },
        .{ "subagent_max_depth", "subagent_max_depth" },
    }) |pair| {
        const n = json.int(v, pair[0]);
        if (n > 0) @field(cfg, pair[1]) = std.math.cast(@TypeOf(@field(cfg, pair[1])), n) orelse @field(cfg, pair[1]);
    }
    if (json.get(v, "network") != null) cfg.network = json.boolean(v, "network");
    if (json.get(v, "budget_usd")) |b| switch (b) {
        .float => |f| cfg.budget_usd = f,
        .integer => |n| cfg.budget_usd = @floatFromInt(n),
        else => return diag.set("budget_usd must be a number", .{}),
    };
    if (json.get(v, "subagents")) |sv| switch (sv) {
        .bool => |on| cfg.subagents = if (on) .on else .off,
        .string => |str| cfg.subagents = std.meta.stringToEnum(Subagents, str) orelse
            return diag.set("subagents must be true, false or \"explicit\" (got \"{s}\")", .{str}),
        else => return diag.set("subagents must be true, false or \"explicit\"", .{}),
    };
    if (json.get(v, "auto_update") != null) cfg.auto_update = json.boolean(v, "auto_update");
    if (json.str(v, "permission_mode").len > 0) {
        const s = json.str(v, "permission_mode");
        cfg.mode = PermissionMode.parse(s) orelse return diag.set("unknown permission_mode \"{s}\"", .{s});
    }
    if (json.str(v, "sandbox").len > 0) {
        const s = json.str(v, "sandbox");
        cfg.sandbox = SandboxMode.parse(s) orelse return diag.set("unknown sandbox mode \"{s}\"", .{s});
    }
    for (json.arr(v, "write_roots")) |r| {
        if (json.asStr(r)) |s| try cfg.write_roots.append(arena, s);
    }
}

pub const SetError = error{ NotAnObject, WriteFailed, OutOfMemory };

/// Saves one top-level string setting to the file that decides it: the
/// project's .oi/config.json when it already sets the key, otherwise the
/// user's config.json. Other keys are kept; the file is rewritten
/// pretty-printed with sorted keys. Returns the path written.
pub fn set(arena: Allocator, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, key: []const u8, value: []const u8) SetError![]const u8 {
    const project = try util.join(arena, &.{ cwd, ".oi", "config.json" });
    var target = try util.join(arena, &.{ try util.configHome(arena, env), "config.json" });
    if (util.readFile(arena, io, project, 4 << 20)) |data| {
        if (json.parseOrNull(arena, data)) |v| {
            if (json.get(v, key) != null) target = project;
        }
    }
    var root = json.emptyObject();
    if (util.readFile(arena, io, target, 4 << 20)) |data| {
        const v = json.parseOrNull(arena, data) orelse return error.NotAnObject;
        if (v != .object) return error.NotAnObject;
        root = v;
    }
    try root.object.put(arena, key, .{ .string = value });
    const out = try json.stringifyOpts(arena, root, .{ .pretty = true });
    const text = try std.mem.concat(arena, u8, &.{ out, "\n" });
    util.writeFile(io, target, text) catch return error.WriteFailed;
    return target;
}

test applyJson {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: Config = .{ .cwd = "/w", .data_dir = "/d", .db_path = "/d/oi.db" };
    var diag: Diagnostic = .{};
    try applyJson(&cfg, a, try json.parse(a, "{\"model\":\"gpt-x\",\"provider\":\"openai\",\"permission_mode\":\"read-only\",\"max_steps\":5,\"codemode_timeout_ms\":1000,\"write_roots\":[\"/tmp/x\"]}"), &diag);
    try std.testing.expectEqualStrings("openai/gpt-x", cfg.model);
    try std.testing.expectEqual(PermissionMode.read_only, cfg.mode);
    try std.testing.expectEqual(@as(u32, 5), cfg.max_steps);
    try std.testing.expectEqual(@as(u32, 1000), cfg.codemode_ms);
    try std.testing.expectEqual(@as(usize, 1), cfg.write_roots.items.len);
    try std.testing.expectError(error.InvalidConfig, applyJson(&cfg, a, try json.parse(a, "{\"sandbox\":\"maybe\"}"), &diag));
    try std.testing.expectEqualStrings("unknown sandbox mode \"maybe\"", diag.message());
}
