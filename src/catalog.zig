//! Model catalog. Three layers, later ones override earlier ones:
//!   1. a built-in snapshot (works offline, covers the main providers);
//!   2. the models.dev registry, cached at ~/.cache/oi/models.json
//!      (`oi models --refresh`, or fetched on first use of an unknown model);
//!   3. user `providers` in config.json (custom/self-hosted endpoints).
//! A model is addressed as "provider/model"; a bare id is looked up across
//! providers, preferring the model's first-party provider.
//!
//! All catalog memory lives in the kernel arena. Registry documents are
//! parsed into a throwaway arena and copied out: the models.dev JSON is
//! several MB and its parsed tree several times that.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("json.zig");
const util = @import("util.zig");
const Kernel = @import("Kernel.zig");
const transport = @import("transport.zig");

pub const WireApi = enum {
    /// POST {base}/messages
    anthropic_messages,
    /// POST {base}/responses
    openai_responses,
    /// POST {base}/chat/completions (OpenAI-compatible)
    openai_completions,
    /// POST {base}/models/{id}:streamGenerateContent?alt=sse
    google_generative,
    unsupported,

    pub fn name(api: WireApi) []const u8 {
        return switch (api) {
            .anthropic_messages => "anthropic-messages",
            .openai_responses => "openai-responses",
            .openai_completions => "openai-completions",
            .google_generative => "google-generative-ai",
            .unsupported => "unsupported",
        };
    }

    pub fn fromName(s: []const u8) WireApi {
        inline for (@typeInfo(WireApi).@"enum".field_names) |f| {
            const api = @field(WireApi, f);
            if (std.mem.eql(u8, s, api.name())) return api;
        }
        const aliases = .{
            .{ "anthropic", WireApi.anthropic_messages },
            .{ "openai", WireApi.openai_responses },
            .{ "responses", WireApi.openai_responses },
            .{ "openai-compatible", WireApi.openai_completions },
            .{ "chat", WireApi.openai_completions },
            .{ "google", WireApi.google_generative },
            .{ "gemini", WireApi.google_generative },
        };
        inline for (aliases) |al| if (std.mem.eql(u8, s, al[0])) return al[1];
        return .unsupported;
    }

    /// models.dev records the AI SDK package each provider needs; that tells
    /// us which wire protocol it speaks.
    pub fn fromNpm(npm: []const u8, has_url: bool) WireApi {
        const map = std.StaticStringMap(WireApi).initComptime(.{
            .{ "@ai-sdk/anthropic", .anthropic_messages },
            .{ "@ai-sdk/openai", .openai_responses },
            .{ "@ai-sdk/google", .google_generative },
            .{ "@ai-sdk/openai-compatible", .openai_completions },
            .{ "@ai-sdk/mistral", .openai_completions },
            .{ "@ai-sdk/deepinfra", .openai_completions },
            .{ "@openrouter/ai-sdk-provider", .openai_completions },
            .{ "@ai-sdk/xai", .openai_completions },
            .{ "@ai-sdk/groq", .openai_completions },
            .{ "@ai-sdk/cerebras", .openai_completions },
            .{ "@ai-sdk/togetherai", .openai_completions },
            .{ "@ai-sdk/deepseek", .openai_completions },
            .{ "@ai-sdk/fireworks", .openai_completions },
        });
        if (map.get(npm)) |api| return api;
        // unknown SDK packages with a plain base URL are almost always OpenAI-compatible
        return if (has_url) .openai_completions else .unsupported;
    }
};

/// USD per million tokens.
pub const Cost = struct {
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,

    fn fromJson(c: json.Value) Cost {
        return .{ .input = json.float(c, "input"), .output = json.float(c, "output"), .cache_read = json.float(c, "cache_read"), .cache_write = json.float(c, "cache_write") };
    }
};

pub const Model = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8 = "",
    api: WireApi = .unsupported,
    base_url: []const u8 = "",
    context_window: u32 = 0,
    max_output: u32 = 0,
    reasoning: bool = false,
    /// Accepted effort values, e.g. {"low","medium","high"}.
    efforts: []const []const u8 = &.{},
    temperature: bool = true,
    images: bool = false,
    cost: Cost = .{},

    /// "provider/model".
    pub fn ref(m: Model, a: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(a, u8, &.{ m.provider, "/", m.id });
    }

    /// Provenance tag on recorded assistant turns: "<api>|<provider>/<model>".
    pub fn src(m: Model, a: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(a, u8, &.{ m.api.name(), "|", m.provider, "/", m.id });
    }

    /// USD cost of one call.
    pub fn costUsd(m: Model, input_uncached: i64, cache_read: i64, cache_write: i64, output: i64) f64 {
        const c = m.cost;
        const f = struct {
            fn f(x: i64) f64 {
                return @floatFromInt(x);
            }
        }.f;
        return (f(input_uncached) * c.input + f(cache_read) * c.cache_read + f(cache_write) * c.cache_write + f(output) * c.output) / 1_000_000;
    }

    /// Clamps the configured effort to what the model accepts ("" = don't send).
    pub fn effort(m: Model, want: []const u8) []const u8 {
        if (!m.reasoning) return "";
        if (m.efforts.len == 0) return want;
        for (m.efforts) |e| if (std.mem.eql(u8, e, want)) return want;
        const order = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };
        const rank = struct {
            fn rank(s: []const u8) i32 {
                for (order, 0..) |o, i| if (std.mem.eql(u8, o, s)) return @intCast(i);
                return -1;
            }
        }.rank;
        const w = rank(want);
        var best: []const u8 = "";
        var best_rank: i32 = -1;
        for (m.efforts) |e| {
            const r = rank(e);
            if (r <= w and r > best_rank) {
                best = e;
                best_rank = r;
            }
        }
        return if (best.len > 0) best else m.efforts[0];
    }
};

/// A credential reference from config: `{"env": "VAR"}` or `{"keychain": "name"}`.
pub const KeyRef = struct {
    env: []const u8 = "",
    keychain: []const u8 = "",
};

pub const Provider = struct {
    id: []const u8,
    name: []const u8,
    api: WireApi = .unsupported,
    base_url: []const u8 = "",
    /// API key env vars, first match wins.
    env: []const []const u8 = &.{},
    /// Explicit {env|keychain} ref from config.
    api_key: KeyRef = .{},
    /// Extra request headers from config.
    headers: std.array_hash_map.String([]const u8) = .empty,
    /// Send Anthropic-style cache_control markers over chat completions
    /// (proxies to Claude).
    cache_control: bool = false,
    models: std.array_hash_map.String(Model) = .empty,
};

pub const Catalog = struct {
    providers: std.array_hash_map.String(*Provider) = .empty,
    /// The models.dev cache has been merged.
    loaded: bool = false,

    pub fn init(cat: *Catalog, a: Allocator) void {
        cat.mergeModelsDevText(a, builtin_snapshot) catch {}; // a valid literal: only OOM fails
    }

    /// The provider entry for `pid`, created on first use.
    pub fn provider(cat: *Catalog, a: Allocator, pid: []const u8) Allocator.Error!*Provider {
        if (cat.providers.get(pid)) |p| return p;
        const p = try a.create(Provider);
        const id = try a.dupe(u8, pid);
        p.* = .{ .id = id, .name = id };
        try cat.providers.put(a, id, p);
        return p;
    }

    pub fn get(cat: *const Catalog, pid: []const u8) ?*Provider {
        return cat.providers.get(pid);
    }

    /// Merges a models.dev-shaped document: {provider: {name, npm, api, env, models: {id: {...}}}}.
    pub fn mergeModelsDev(cat: *Catalog, a: Allocator, doc: json.Value) Allocator.Error!void {
        if (doc != .object) return;
        var it = doc.object.iterator();
        while (it.next()) |e| {
            const pid = e.key_ptr.*;
            const pv = e.value_ptr.*;
            const npm = json.str(pv, "npm");
            var url = json.str(pv, "api");
            const api = WireApi.fromNpm(npm, url.len > 0);
            if (url.len == 0) url = defaultBaseUrl(pid);
            const p = try cat.provider(a, pid);
            if (json.str(pv, "name").len > 0) p.name = try a.dupe(u8, json.str(pv, "name"));
            if (api != .unsupported and p.api == .unsupported) p.api = api;
            if (p.base_url.len == 0) p.base_url = try a.dupe(u8, url);
            if (json.arr(pv, "env").len > 0 and p.env.len == 0) p.env = try strings(a, json.arr(pv, "env"));
            const models = json.get(pv, "models") orelse continue;
            if (models != .object) continue;
            var mit = models.object.iterator();
            while (mit.next()) |me| {
                if (std.mem.eql(u8, json.str(me.value_ptr.*, "status"), "deprecated")) continue;
                const m = try modelFromJson(a, p, me.key_ptr.*, me.value_ptr.*);
                try p.models.put(a, m.id, m);
            }
        }
    }

    /// Parses `text` into a scratch arena, merges it, and frees the parse.
    /// The catalog copies every string it keeps into `a`.
    pub fn mergeModelsDevText(cat: *Catalog, a: Allocator, text: []const u8) (Allocator.Error || error{InvalidRegistry})!void {
        var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer scratch.deinit();
        const v = json.parseOrNull(scratch.allocator(), text) orelse return error.InvalidRegistry;
        try cat.mergeModelsDev(a, v);
    }

    /// User providers from config.json:
    ///   "providers": {"my-vllm": {"api": "openai-completions", "base_url": "http://gpu:8000/v1",
    ///      "api_key": {"env": "VLLM_KEY"}, "headers": {"X-Team": "a"},
    ///      "models": {"qwen3-coder": {"context": 262144, "max_output": 32768, "reasoning": true}}}}
    pub fn applyConfig(cat: *Catalog, a: Allocator, providers: json.Value, diag: *Kernel.Diagnostic) (Allocator.Error || error{InvalidConfig})!void {
        if (providers != .object) return;
        var it = providers.object.iterator();
        while (it.next()) |e| {
            const pid = e.key_ptr.*;
            const pv = e.value_ptr.*;
            const p = try cat.provider(a, pid);
            if (json.str(pv, "name").len > 0) p.name = try a.dupe(u8, json.str(pv, "name"));
            var api_set = false;
            if (json.str(pv, "api").len > 0) {
                p.api = WireApi.fromName(json.str(pv, "api"));
                api_set = true;
                if (p.api == .unsupported) return diag.set("provider {s}: unknown api \"{s}\" (anthropic-messages, openai-responses, openai-completions, google-generative-ai)", .{ pid, json.str(pv, "api") });
            }
            if (p.api == .unsupported) p.api = .openai_completions;
            const old_url = p.base_url;
            if (json.str(pv, "base_url").len > 0) p.base_url = try a.dupe(u8, std.mem.trimEnd(u8, json.str(pv, "base_url"), "/"));
            if (p.base_url.len == 0) return diag.set("provider {s}: base_url is required", .{pid});
            if (json.arr(pv, "env").len > 0) p.env = try strings(a, json.arr(pv, "env"));
            if (json.get(pv, "api_key")) |key| switch (key) {
                .string => return diag.set("provider {s}: api_key must be {{\"env\": \"VAR\"}} or {{\"keychain\": \"name\"}}, not a plaintext value", .{pid}),
                .object => p.api_key = .{ .env = try a.dupe(u8, json.str(key, "env")), .keychain = try a.dupe(u8, json.str(key, "keychain")) },
                else => {},
            };
            if (json.boolean(pv, "cache_control")) p.cache_control = true;
            if (json.get(pv, "headers")) |hv| if (hv == .object) {
                var hit = hv.object.iterator();
                while (hit.next()) |h| if (json.asStr(h.value_ptr.*)) |s| try p.headers.put(a, try a.dupe(u8, h.key_ptr.*), try a.dupe(u8, s));
            };
            // Existing models follow the override. Gateway models routed to
            // their own endpoint/API (OpenCode Zen) keep it unless `api` is set.
            for (p.models.values()) |*m| {
                if (api_set) m.api = p.api;
                if (std.mem.eql(u8, m.base_url, old_url) or api_set) m.base_url = p.base_url;
            }
            const models = json.get(pv, "models") orelse continue;
            if (models != .object) continue;
            var mit = models.object.iterator();
            while (mit.next()) |me| {
                const mv = me.value_ptr.*;
                const mid = try a.dupe(u8, me.key_ptr.*);
                const m: Model = .{
                    .provider = p.id,
                    .id = mid,
                    .name = try a.dupe(u8, json.strOr(mv, "name", mid)),
                    .api = p.api,
                    .base_url = p.base_url,
                    .context_window = @intCast(std.math.clamp(json.intOr(mv, "context", 128000), 0, std.math.maxInt(u32))),
                    .max_output = @intCast(std.math.clamp(json.intOr(mv, "max_output", 16384), 0, std.math.maxInt(u32))),
                    .reasoning = json.boolean(mv, "reasoning"),
                    .images = json.boolean(mv, "images"),
                    .cost = if (json.get(mv, "cost")) |c| Cost.fromJson(c) else .{},
                };
                try p.models.put(a, mid, m);
            }
        }
    }

    /// SDK-style base URL overrides (ANTHROPIC_BASE_URL is given without /v1).
    pub fn applyBaseUrlEnv(cat: *Catalog, a: Allocator, env: *const std.process.Environ.Map) Allocator.Error!void {
        const overrides = .{
            .{ "anthropic", "ANTHROPIC_BASE_URL", "/v1" },
            .{ "openai", "OPENAI_BASE_URL", "" },
            .{ "google", "GOOGLE_GEMINI_BASE_URL", "" },
        };
        inline for (overrides) |o| {
            const v = util.getenv(env, o[1]);
            if (v.len > 0) {
                var url = std.mem.trimEnd(u8, v, "/");
                if (o[2].len > 0 and !std.mem.endsWith(u8, url, o[2])) url = try std.mem.concat(a, u8, &.{ url, o[2] });
                const p = try cat.provider(a, o[0]);
                p.base_url = try a.dupe(u8, url);
                for (p.models.values()) |*m| m.base_url = p.base_url;
            }
        }
    }

    /// Merges the cached models.dev registry if present.
    pub fn loadCache(cat: *Catalog, a: Allocator, io: Io, env: *const std.process.Environ.Map) void {
        if (cat.loaded) return;
        var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer scratch.deinit();
        const p = cachePath(scratch.allocator(), env) catch return;
        const data = util.readFile(scratch.allocator(), io, p, 64 << 20) orelse return;
        cat.mergeModelsDevText(a, data) catch return;
        cat.loaded = true;
    }

    /// "provider/model" or a bare model id. Bare ids prefer first-party providers.
    pub fn resolve(cat: *const Catalog, ref_: []const u8) ?Model {
        if (std.mem.findScalar(u8, ref_, '/')) |i| if (i > 0) {
            const pid = ref_[0..i];
            const mid = ref_[i + 1 ..];
            const p = cat.providers.get(pid) orelse return null;
            if (p.models.get(mid)) |m| return m;
            // Unknown model on a known provider (new release, local server):
            // usable with conservative defaults.
            if (p.api != .unsupported and p.base_url.len > 0) {
                return .{ .provider = p.id, .id = mid, .name = mid, .api = p.api, .base_url = p.base_url, .context_window = 128000, .max_output = 16384 };
            }
            return null;
        };
        for ([_][]const u8{ "anthropic", "openai", "google", "xai", "mistral", "deepseek" }) |pid| {
            if (cat.providers.get(pid)) |p| if (p.models.get(ref_)) |m| return m;
        }
        // then every other provider, in id order
        var best: ?Model = null;
        var best_pid: []const u8 = "";
        for (cat.providers.values()) |p| {
            const m = p.models.get(ref_) orelse continue;
            if (best == null or std.mem.lessThan(u8, p.id, best_pid)) {
                best = m;
                best_pid = p.id;
            }
        }
        return best;
    }

    /// Provider ids in sorted order (allocated in `a`).
    pub fn sortedIds(cat: *const Catalog, a: Allocator) Allocator.Error![][]const u8 {
        const ids = try a.dupe([]const u8, cat.providers.keys());
        std.mem.sort([]const u8, ids, {}, lessStr);
        return ids;
    }
};

pub fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn strings(a: Allocator, xs: []const json.Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (xs) |x| if (json.asStr(x)) |s| try out.append(a, try a.dupe(u8, s));
    return out.toOwnedSlice(a);
}

fn modelFromJson(a: Allocator, p: *Provider, mid_in: []const u8, mv: json.Value) Allocator.Error!Model {
    const mid = try a.dupe(u8, mid_in);
    var m: Model = .{ .provider = p.id, .id = mid, .api = p.api, .base_url = p.base_url };
    m.name = try a.dupe(u8, json.strOr(mv, "name", mid));
    if (json.get(mv, "limit")) |lim| {
        m.context_window = @intCast(std.math.clamp(json.int(lim, "context"), 0, std.math.maxInt(u32)));
        m.max_output = @intCast(std.math.clamp(json.int(lim, "output"), 0, std.math.maxInt(u32)));
    }
    m.reasoning = json.boolean(mv, "reasoning");
    m.temperature = json.boolOr(mv, "temperature", true);
    for (json.arr(mv, "reasoning_options")) |opt| {
        if (!std.mem.eql(u8, json.str(opt, "type"), "effort")) continue;
        m.efforts = try strings(a, json.arr(opt, "values"));
    }
    if (json.get(mv, "modalities")) |mods| {
        for (json.arr(mods, "input")) |x| if (json.asStr(x)) |s| if (std.mem.eql(u8, s, "image")) {
            m.images = true;
        };
    }
    if (json.get(mv, "cost")) |c| m.cost = Cost.fromJson(c);
    // a gateway model may be served over a different wire API (OpenCode Zen)
    if (json.get(mv, "provider")) |pov| {
        const url = json.str(pov, "api");
        const npm = json.str(pov, "npm");
        if (npm.len > 0) {
            const api = WireApi.fromNpm(npm, url.len > 0);
            if (api != .unsupported) m.api = api;
        }
        if (url.len > 0) m.base_url = try a.dupe(u8, url);
    }
    return m;
}

pub fn defaultBaseUrl(pid: []const u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "anthropic", "https://api.anthropic.com/v1" },
        .{ "openai", "https://api.openai.com/v1" },
        .{ "google", "https://generativelanguage.googleapis.com/v1beta" },
        .{ "xai", "https://api.x.ai/v1" },
        .{ "groq", "https://api.groq.com/openai/v1" },
        .{ "mistral", "https://api.mistral.ai/v1" },
        .{ "deepseek", "https://api.deepseek.com" },
        .{ "cerebras", "https://api.cerebras.ai/v1" },
        .{ "codex", "https://chatgpt.com/backend-api/codex" },
        .{ "grok", "https://cli-chat-proxy.grok.com/v1" },
    });
    return map.get(pid) orelse "";
}

pub const models_dev_url = "https://models.dev/api.json";

pub fn cachePath(a: Allocator, env: *const std.process.Environ.Map) Allocator.Error![]u8 {
    return util.join(a, &.{ try util.cacheHome(a, env), "models.json" });
}

/// Age of the models.dev cache in seconds, or null when there is none.
pub fn cacheAgeSeconds(a: Allocator, io: Io, env: *const std.process.Environ.Map) ?i64 {
    const p = cachePath(a, env) catch return null;
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch return null;
    const now = Io.Clock.real.now(io);
    return @divTrunc(now.toSeconds() - st.mtime.toSeconds(), 1);
}

pub const RefreshError = error{ Offline, FetchFailed, InvalidRegistry, WriteFailed, OutOfMemory };

/// Downloads models.dev (OI_MODELS_URL overrides) into the cache and merges it.
pub fn refresh(k: *Kernel) RefreshError!void {
    if (util.getenv(k.env, "OI_OFFLINE").len > 0) return error.Offline;
    const a = k.arena.allocator();
    var url = util.getenv(k.env, "OI_MODELS_URL");
    if (url.len == 0) url = models_dev_url;
    var scratch: std.heap.ArenaAllocator = .init(k.gpa);
    defer scratch.deinit();
    const data = transport.get(k, scratch.allocator(), url, 30) catch return error.FetchFailed;
    // the catalog copies what it keeps: the parse goes with `scratch`
    const v = json.parseOrNull(scratch.allocator(), data) orelse return error.InvalidRegistry;
    const p = try cachePath(scratch.allocator(), k.env);
    util.writeFile(k.io, p, data) catch return error.WriteFailed;
    try k.catalog.mergeModelsDev(a, v);
    k.catalog.loaded = true;
}

const builtin_snapshot =
    \\{
    \\ "anthropic": {"name":"Anthropic","npm":"@ai-sdk/anthropic","env":["ANTHROPIC_API_KEY"],"models":{
    \\   "claude-opus-5-5":   {"name":"Claude Opus 5.5","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":4,"output":20,"cache_read":0.2,"cache_write":5}},
    \\   "claude-fable-5-2":  {"name":"Claude Fable 5.2","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":8,"output":40,"cache_read":0.2,"cache_write":10}},
    \\   "claude-sonnet-5-5": {"name":"Claude Sonnet 5.5","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":2,"output":10,"cache_read":0.1,"cache_write":2.5}},
    \\   "claude-haiku-5-5":  {"name":"Claude Haiku 5.5","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":0.1,"output":0.5,"cache_read":0.01,"cache_write":0.125}}}},
    \\ "openai": {"name":"OpenAI","npm":"@ai-sdk/openai","env":["OPENAI_API_KEY"],"models":{
    \\   "gpt-6.2-sol":  {"name":"GPT-6.2 Sol","limit":{"context":1050000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["none","low","medium","high","xhigh","max"]}],"modalities":{"input":["text","image"]}},
    \\   "gpt-6.1-terra":{"name":"GPT-6.1 Terra","limit":{"context":400000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["none","low","medium","high","xhigh"]}],"modalities":{"input":["text","image"]}}}},
    \\ "google": {"name":"Google","npm":"@ai-sdk/google","env":["GEMINI_API_KEY","GOOGLE_API_KEY","GOOGLE_GENERATIVE_AI_API_KEY"],"models":{
    \\   "gemini-pro-latest":   {"name":"Gemini Pro (latest)","limit":{"context":1048576,"output":65536},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high"]}],"modalities":{"input":["text","image"]}},
    \\   "gemini-flash-latest": {"name":"Gemini Flash (latest)","limit":{"context":1048576,"output":65536},"reasoning":true,"reasoning_options":[{"type":"effort","values":["minimal","low","medium","high"]}],"modalities":{"input":["text","image"]}}}},
    \\ "opencode": {"name":"OpenCode Zen","npm":"@ai-sdk/openai-compatible","api":"https://opencode.ai/inference/openai/v1","env":["OPENCODE_API_KEY"],"models":{
    \\   "claude-opus-5-5": {"name":"Claude Opus 5.5","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"provider":{"npm":"@ai-sdk/anthropic","api":"https://opencode.ai/inference/anthropic/v1"},"cost":{"input":4,"output":20,"cache_read":0.2,"cache_write":5}}}},
    \\ "deepseek": {"name":"DeepSeek","npm":"@ai-sdk/deepseek","api":"https://api.deepseek.com","env":["DEEPSEEK_API_KEY"],"models":{
    \\   "deepseek-flash":  {"name":"DeepSeek V4.1 Flash","limit":{"context":1000000,"output":384000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":0.3,"output":1.2,"cache_read":0.006}},
    \\   "deepseek-v4-pro": {"name":"DeepSeek V4 Pro","limit":{"context":1000000,"output":384000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}],"temperature":false,"modalities":{"input":["text"]},"cost":{"input":1.32,"output":3.96,"cache_read":0.044}}}},
    \\ "codex": {"name":"ChatGPT subscription (Codex)","npm":"@ai-sdk/openai","api":"https://chatgpt.com/backend-api/codex","models":{
    \\   "gpt-6.2-sol":   {"name":"GPT-6.2-Sol","limit":{"context":500000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]}},
    \\   "gpt-6.2-astra": {"name":"GPT-6.2-Astra","limit":{"context":272000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]}},
    \\   "gpt-6.1-terra": {"name":"GPT-6.1 Terra","limit":{"context":500000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]}}}},
    \\ "grok": {"name":"Grok subscription","npm":"@ai-sdk/openai","api":"https://cli-chat-proxy.grok.com/v1","models":{
    \\   "grok-build": {"name":"Grok Build","limit":{"context":256000,"output":64000},"reasoning":true,"modalities":{"input":["text","image"]}}}},
    \\ "openrouter": {"name":"OpenRouter","npm":"@openrouter/ai-sdk-provider","api":"https://openrouter.ai/api/v1","env":["OPENROUTER_API_KEY"],"models":{}},
    \\ "ollama": {"name":"Ollama (local)","npm":"@ai-sdk/openai-compatible","api":"http://127.0.0.1:11434/v1","env":["OLLAMA_API_KEY"],"models":{}},
    \\ "lmstudio": {"name":"LM Studio (local)","npm":"@ai-sdk/openai-compatible","api":"http://127.0.0.1:1234/v1","env":["LMSTUDIO_API_KEY"],"models":{}}
    \\}
;

test "resolve and effort" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var cat: Catalog = .{};
    cat.init(arena.allocator());
    const m = cat.resolve("claude-opus-5-5").?;
    try std.testing.expectEqualStrings("anthropic", m.provider);
    try std.testing.expectEqual(WireApi.anthropic_messages, m.api);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1", m.base_url);
    const z = cat.resolve("opencode/claude-opus-5-5").?;
    try std.testing.expectEqual(WireApi.anthropic_messages, z.api);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/anthropic/v1", z.base_url);
    try std.testing.expectEqualStrings("high", m.effort("high"));
    try std.testing.expectEqualStrings("medium", (Model{ .provider = "x", .id = "y", .reasoning = true, .efforts = &.{ "low", "medium" } }).effort("high"));
    try std.testing.expect(cat.resolve("ollama/qwen") != null);
    try std.testing.expect(cat.resolve("nope/x") == null);
}
