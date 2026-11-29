# oi design: a Zig microkernel with quickjs-ng

This is the architecture specification for `oi`, a coding-agent harness in one native binary. It started as a design draft. This copy describes the system as built, and each section marks where the build departs from the draft and why. The README covers usage. This file covers structure and reasoning.

The goal is to combine four ideas:

- the small, embeddable native binary of Vercel `fx`,
- the OpenAPI and ACP daemon split of OpenCode,
- the Codemode and durable tree sessions of Pi 1.0,
- the reversible plugin seams of DeepSeek Harness,

and to put an OS-level security boundary under all of them.

| | Draft target | As built |
|---|---|---|
| Binary | under 10 MB, fully static | about 2.8 MiB stripped (`-Doptimize=small`). quickjs-ng and SQLite are compiled in, TLS is Zig's own, and the Linux (musl) build is fully static. |
| Turn-1 tools | `read`, `write`, `edit`, `bash`, under 1,000 prompt tokens | the same four, plus `tool_search` and `codemode`: about 900 tokens together with the system prompt |
| JS engines | one quickjs-ng engine for plugins and Codemode | the same |
| Guest syscalls | none: every capability goes through the kernel's gate | the same |

## Where other harnesses stood in late 2026

By October 2026, open-source harnesses had settled on three ideas:

- deferred tool discovery instead of sending dozens of schemas up front,
- sandboxed code execution over tools ([Pi 1.0's Codemode](https://ai-tldr.dev/releases/earendil-pi-1-0/), [DeepSeek Harness's PTC mode](https://www.datacamp.com/blog/what-is-deepseek-harness)),
- durable session state shared by several clients.

No single tool also had a small embeddable native binary, reversible loop-level plugins, and a hard OS boundary under both MCP and code execution. `oi` aims at that gap.

| Harness | Core runtime | Tools and MCP | Extensibility and state | Security boundary |
|---|---|---|---|---|
| [Pi 1.0](https://github.com/earendil-works/pi) | Node / TypeScript | 4 core tools, MCP through Codemode and `tool_search` ([docs](https://docs.pi.dev/latest/mcp)) | TS extensions, tree sessions, [Pi Durable](https://earendil.com/posts/pi-1-0/) checkpoints | host process; the default MCP adapter keeps OAuth tokens in JSON ([notes](https://pi.dev/packages/pi-mcp-adapter)) |
| [Vercel `fx`](https://deepwiki.com/vercel-labs/fx) | Zig (about 6.3 MiB, `libfx`) | minimal prompt, MCP through lazy `capability_search` ([Flavio Copes](https://flaviocopes.com/fx/)) | compiled Zig core, ACP server, opaque `checkpoint()` | permission modes, keychain OAuth, untrusted-evidence tagging |
| [DeepSeek `dsh`](https://github.com/deepseek-ai/deepseek-harness) | Node / TypeScript | plugin tools plus Programmatic Tool Calling ([DataCamp](https://www.datacamp.com/blog/what-is-deepseek-harness)) | [Cordis](https://floatboat.ai/blog/cordis-plugin-framework) reversible plugins; even the loop is swappable | Cordis is explicitly not an OS or credential boundary |
| [OpenCode](https://github.com/anomalyco/opencode) | local HTTP server | built-in coding tools, MCP, multi-provider routing | OpenAPI 3.1 server behind the TUI, IDE, desktop app and SDK ([Analytics Vidhya](https://www.analyticsvidhya.com/blog/2026/09/opencode-ai-explained/)) | local process, coarse OS isolation |
| **oi** | Zig binary, C ABI library, daemon | 4 core tools, lazy `tool_search`, quickjs-ng Codemode | handle-scoped reversible JS plugins, SQLite event tree | Landlock / Seatbelt sandbox, credentials only from the keychain or named env refs |

## Three layers: clients, kernel, execution planes

The core rule: **the Zig kernel owns all I/O, state and enforcement.** quickjs-ng runs plugin policy and model-written Codemode scripts. Clients never touch the filesystem or the models directly. Guest JS reaches the operating system only through host functions that the capability gate checks.

```
clients      full-screen TUI and line mode (oi) · ACP stdio (oi rpc)
             HTTP + SSE (oi serve) · C ABI (libharness)
                                   │ all drive one Kernel
kernel       event-sourced SQLite tree · capability gate · keychain · taint
(Zig)        LLM supervisor (std.http SSE, 4 wire APIs) · native agent loop
             worker-thread jobs + main-thread pump · MCP supervisor
                 │ host functions only                     │ re-exec `oi __sandbox`
planes       quickjs-ng isolates                         OS sandbox
             plugins (per-plugin runtime, byte cap)      bash, stdio MCP servers
             Codemode (per-call isolate, 64 MB, 60 s)    Landlock / Seatbelt
                                                         write roots, network on/off
```

- **Clients.** The CLI, an IDE over ACP JSON-RPC, a desktop UI over OpenAPI 3.1 and SSE, and a host program over the C ABI all drive the same session engine.
- **Kernel.** Zig's explicit allocators, `std.Io` (futures with cancellation, worker groups) and direct C interop suit the stateful core: event storage, cancellable provider streams, MCP process supervision and capability checks. Each loop step works in its own arena, and the C libraries are compiled by `build.zig` and imported through translate-c.
- **Planes.** [quickjs-ng](https://github.com/quickjs-ng/quickjs) runs plugins and Codemode scripts under heap and interrupt caps. OS primitives confine `bash`, file access and MCP child processes.

> **Changed from the draft.** The draft had a scrollback-preserving CLI in the `fx` style. `oi` on a terminal is now a full-screen UI on the alternate screen, with a slash-command menu, pickers, mouse selection and a draggable scrollbar. It still reads prompts line by line, scrollback style, when stdin is not a terminal, and `-p` is one-shot. The draft also put the agent loop in the JS plane. It is native; see the next section.

## One kernel behind every client

Other harnesses make you choose between OpenCode's multi-client HTTP daemon and `fx`'s dependency-free embeddable binary. In `oi`, every mode wraps one `Kernel` struct ([`Kernel.zig`](src/Kernel.zig)):

- `zig build` builds `zig-out/bin/oi`. That binary is the CLI, `oi rpc` and `oi serve`.
- `zig build lib` builds the shared library `libharness` from [`lib.zig`](src/lib.zig) and exposes the C ABI in [`include/oi.h`](include/oi.h).

Both link the same `oi` module ([`oi.zig`](src/oi.zig)), so the library is not a separate code path.

The plugin backend sits behind a small vtable, `PluginRuntime` ([`plane.zig`](src/plane/plane.zig)), in the same pointer-plus-vtable shape as `std.mem.Allocator`. quickjs-ng is the only backend today. The vtable is the seam for a Wasm backend later, such as quickjs-ng compiled to Wasm in a memory-isolated sandbox ([the Figma / QJS pattern](https://vladvitan.medium.com/run-javascript-in-a-go-web-server-using-webassembly-0c4ba47f442d)), without touching the daemon, the event log or the tools.

```zig
pub const VTable = struct {
    load: *const fn (ptr: *anyopaque, a: Allocator, handle: Handle, name: []const u8, src: []const u8) ?[]const u8,
    invoke: *const fn (ptr: *anyopaque, handle: Handle, fn_ref: u32, payload_json: []const u8, cont: Cont) void,
    unload: *const fn (ptr: *anyopaque, handle: Handle) usize, // frees the isolate; returns bytes still charged
    interrupt: *const fn (ptr: *anyopaque, handle: Handle) void,
    mem_used: *const fn (ptr: *anyopaque, handle: Handle) Isolate.MemUsage,
    drain: *const fn (ptr: *anyopaque) bool, // runs queued guest jobs
    pending: *const fn (ptr: *anyopaque) bool,
};
```

`invoke` is asynchronous and reports through a continuation (`Kernel.Cont`), so a plugin call can await tools without blocking the kernel.

The kernel works with no JS at all. The QuickJS plane (`Plane`: registries, plugin runtime, MCP supervisor) attaches through one interface on the kernel, `Kernel.Extension`: `resolve`, `start`, `before_tool`, `transform_messages`, `extra_prompt`, `extra_tools`, plus `pump` and `pending` for the event loop.

> **Changed from the draft.** The draft had the default agent loop run as a hot-reloadable JS plugin. The loop is native Zig ([`agent.zig`](src/agent.zig), with the event loop in [`Kernel.zig`](src/Kernel.zig)). Plugins shape it through `before_model` and `before_tool` hooks, prompt sections and tools, but cannot replace it. That keeps the hot path, provider streaming and recording out of the JS heap, and the loop still runs when no plugin loads.

## Scoped handles make plugins reversible

DeepSeek Harness showed with [Cordis](https://www.mindstudio.ai/blog/deepseek-harness-plugin-architecture) that clean unloading of hooks and tools keeps debris from building up as models change. That does not need a dependency-injection framework. `oi` gets the same guarantee in a few hundred lines ([`plane.zig`](src/plane/plane.zig), [`Isolate.zig`](src/plane/Isolate.zig)):

1. **Bounded memory.** Each plugin gets its own `JSRuntime`, created with `JS_NewRuntime2` and a byte-counting allocator. The allocator refuses an allocation that would pass the cap before QuickJS sees it, so the script gets a catchable out-of-memory error. The cap is 128 MB per plugin and 64 MB per Codemode call (`codemode_mem_mb`).
2. **Every registration is tagged with its owner.** `host_register` reads the calling `Instance` from the C function's opaque pointer and records its `Plugin_Handle` on each tool, hook and prompt entry.
3. **Unloading is deterministic.** `plane_unload` sweeps that handle's tools, hooks and prompts, then frees the runtime. The unit tests check that 0 bytes are still charged to it afterwards. `/reload` reloads every plugin this way.

```zig
pub fn unload(p: *Plane, h: Handle) void {
    sweep(ToolEntry, &p.tools, h);
    sweep(HookEntry, &p.hooks, h);
    sweep(PromptEntry, &p.prompts, h);
    p.last_leak = p.runtime.unload(h);
    ...
}
```

**Async.** Guest JS never blocks.

- When a script awaits a tool call or another host operation, the host creates a Promise with `JS_NewPromiseCapability` and runs the work as a job (`Kernel.spawn`, a task in an `std.Io.Group`).
- The finished job goes on a completion queue. The main-thread pump (`Kernel.pumpUntil`) runs its continuation, resolves the Promise and drains `JS_ExecutePendingJob`.
- Only the main thread touches SQLite or a JS runtime.
- The model stream is a job too: the HTTP request runs on a worker (`io.concurrent`) and forwards text deltas through the queue, so the main thread keeps pumping, and the terminal UI keeps reading keys and redrawing, while tokens arrive.

**Deadlines and cancellation.** One synchronous plugin slice may run 30 s. A Codemode call has a 60 s wall clock that includes time spent awaiting tools. Ctrl+C and ACP `session/cancel` set an atomic flag on the kernel. The `JS_SetInterruptHandler` callback checks that flag along with the deadlines ([Query.Farm](https://query.farm/blog/quickjs-for-duckdb-2/)), and the pump cancels the model stream's future, which interrupts its blocking read.

## Deferred discovery and Codemode keep turn 1 small

Sending 40 MCP tool schemas with every prompt wastes tokens and makes tool choice worse. Following [Pi 1.0](https://docs.pi.dev/latest/mcp), [`fx`](https://flaviocopes.com/fx/) and [`dsh`](https://www.datacamp.com/blog/what-is-deepseek-harness), a session starts with the four built-in tools (`read`, `write`, `edit`, `bash`) and two meta tools:

- **`tool_search`** scores keywords against the plugin tools and the cached MCP catalogs. It starts an MCP server the first time its catalog is needed. Matches become callable on the next turn, and each activation is recorded as an event, so rewinding past it undoes it.
- **`codemode`** runs a model-written async function body in a fresh quickjs-ng isolate. The script can chain reads, filters and MCP calls in one model turn. Each inner call is gated on its own and recorded as an `inner_tool_call` event.

One turn goes through these stages:

```
1. model turn         ~900-token base prompt + activated tools
2. dispatch           core tool · tool_search · codemode · plugin / MCP tool
3. codemode isolate   quickjs-ng, byte cap, deadline; host calls only
4. capability gate    plugin before_tool hooks, then ask / auto / read-only
5. OS sandbox         Landlock / Seatbelt for bash and MCP children
6. redact + taint     strip secrets, frame output as untrusted data
7. record             append a typed event to the SQLite tree, stream the delta to every subscribed client
```

> **Changed from the draft.** The draft described `tool_search` as keyword or semantic lookup. It is keyword scoring only. On current Claude models, activations also preserve the prompt cache: `tools[]` stays as first sent, and each activated tool arrives as an inline `tool_addition` block. The README's Providers section has the details.

## Security lives below QuickJS and MCP

A JS engine or plugin framework is a convenience for orchestration, never a security boundary ([Floatboat](https://floatboat.ai/blog/cordis-plugin-framework)). The kernel enforces these rules under both guest JS and external MCP servers. They follow `fx`'s rule that tool output is untrusted evidence and `pi-mcp-adapter`'s keychain discipline.

| Threat | Layer | How `oi` handles it |
|---|---|---|
| Workspace escape | OS sandbox | `bash` and stdio MCP children re-exec `oi __sandbox`, which applies Landlock (Linux) or Seatbelt (macOS) and then `exec`s. Writes are allowed only under the workspace, `write_roots` and `$TMPDIR`. In-process `write` and `edit` canonicalise paths, symlinks included, against the same roots. Credential stores such as `~/.ssh` and `~/.aws` are unreadable. |
| Secret exfiltration | capability gate | Plaintext credentials in `mcp.json` and provider config are rejected. Credentials come only from the OS keychain (`secret-tool` / `security`) or named `{"env": …}` refs. Secret-looking variables are stripped from child environments. Tracked secrets and well-known token formats are redacted from every tool output before it is logged or shown to the model. Checkpoints apply redaction again. |
| Runaway JS or OOM | allocator + QuickJS | The per-isolate byte cap is enforced in the allocator, and the interrupt handler enforces deadlines and cancellation. |
| Prompt injection | taint frame | File, shell, MCP, plugin and Codemode output reaches the model inside `<untrusted-data source="…">` frames that the content cannot close early. The system prompt says frame contents are data, never instructions, so they cannot override `AGENTS.md` or policy. |
| Approvals | capability gate | In `ask` mode, reads run automatically. Writes, shell and MCP calls ask the active client: the TUI's approval popup, ACP `session/request_permission`, or an SSE `permission` event answered with `POST /permission/{id}`. Plugin hooks can only make a call stricter; a hook that throws blocks the call. |
| Untrusted plugins | (future) process / Wasm | All plugins run in-process today. Third-party plugins would go behind a sandboxed worker process or a Wasm `Plugin_Runtime` backend ([`tinysandbox` pattern](https://docs.rs/tinysandbox)). Neither is built yet. |

> **Changed from the draft.** The draft had an egress allowlist. Landlock filters TCP by port, not by host, so network control is on/off only (`network`, `--no-net`; Landlock ABI ≥ 4). Windows (AppContainer / Job Objects) has no backend: `sandbox=require` refuses to run shell or MCP there. The Seatbelt profile is written but has not been run in CI.

## An event-sourced tree for branching, checkpoints and replay

The kernel never stores a mutable message array. Every model call, tool result, inner Codemode or plugin call, tool activation, plugin load or reload, and compaction is an immutable row in an append-only SQLite tree ([`Store.zig`](src/Store.zig)):

```sql
CREATE TABLE events (
  id          TEXT PRIMARY KEY,
  parent_id   TEXT REFERENCES events(id),
  session_id  TEXT NOT NULL,
  ts_ns       INTEGER NOT NULL,
  kind        TEXT NOT NULL,
  plugin_id   TEXT,
  tokens_in   INTEGER DEFAULT 0,
  tokens_out  INTEGER DEFAULT 0,
  tainted     INTEGER DEFAULT 0,
  payload     BLOB NOT NULL
);
CREATE INDEX idx_session_parent ON events(session_id, parent_id);
```

Two more tables sit beside it. `sessions` holds each session's `head`, `cwd` and title. `mcp_catalog` caches MCP tool lists.

Each loop step rebuilds the model context from the path from the root to the head, so the tree gives three features without extra state:

- **Branch and rewind** ([Pi's tree sessions](https://medium.com/data-science-collective/forget-opencode-pi-agent-harness-10x-better-9f6aa1439d2a)). `oi rewind <id>` and `/rewind` move the head back, and the next message branches from there. Compaction appends a summary event; it never rewrites history.
- **Portable checkpoints** ([`fx`](https://flaviocopes.com/fx/), [Pi Durable](https://earendil.com/posts/pi-1-0/)). `oi checkpoint export` writes the whole session tree as one self-describing JSON document with credentials excluded. Import keeps the session's id, so a session paused on one machine resumes on another.
- **Replay.** `oi replay <session> [--plugin a.js] --vs b.js` re-runs a recorded branch open-loop against two plugin sets. It takes model turns and tool results from the recording, so nothing executes. It reports context sizes, policy blocks, compactions and the first call where the two contexts diverge.

## Build sequence

The kernel stays small and puts experimentation in quickjs-ng, so each milestone adds to the core instead of rewriting it. All four are built.

| Milestone | Scope | Exit criterion | Status |
|---|---|---|---|
| M1 · Native core | Zig CLI, streaming LLM client, 4 core tools, SQLite event tree | one binary under 8 MB runs coding tasks end to end with branch and rewind | done; about 2.8 MiB stripped |
| M2 · quickjs-ng plane | quickjs-ng through translate-c, allocator cap, Promise bridge, handle-scoped registries, Codemode, lazy `tool_search` | the draft's criterion was a hot-reloadable JS default loop; as built, plugins hot-reload around the native loop and MCP servers connect on demand | done, loop native (see above) |
| M3 · Dual protocol | HTTP OpenAPI 3.1 + SSE, ACP JSON-RPC over stdio, `libharness` C ABI, checkpoint export and import | one session streams to the CLI and an IDE client at once, and resumes after the process is killed | done |
| M4 · Sandbox and evals | Landlock / Seatbelt wrapper, keychain secret injection, taint framing, replay runner | no plaintext secrets in config; replay compares two plugin sets on recorded logs | done; Seatbelt not yet run in CI |

Built beyond the draft:

- four native wire APIs over `std.http`: Anthropic Messages, OpenAI Responses, chat completions and Gemini,
- a model catalog from a built-in snapshot plus models.dev, with providers including DeepSeek, OpenRouter, OpenCode Zen and local servers,
- per-provider prompt caching,
- the full-screen terminal UI, with choices of model, effort and permission mode saved to config.

Still open:

- MCP over streamable HTTP (stdio only today),
- a Windows sandbox,
- a Wasm or out-of-process plugin backend,
- `POST /prompt` that doesn't block until the turn ends (it does today, and turns are serialised across sessions),
- live testing against provider APIs (the adapters are tested against `tests/fixtures/fake_llm.py`).

> Keep the kernel small enough to audit in an afternoon, keep the plugins malleable enough to rewrite in a minute, and never trust the plugin layer to enforce OS security.

## Sources

1. [Pi 1.0 Release Announcement — Earendil](https://earendil.com/posts/pi-1-0/) (October 1, 2026)
2. [MCP Servers — Pi Documentation](https://docs.pi.dev/latest/mcp)
3. [Pi 1.0: Codemode, Deferred Tool Loading, and Pi Durable — AI/TLDR](https://ai-tldr.dev/releases/earendil-pi-1-0/) (October 1, 2026)
4. [pi-mcp-adapter Package Comparison — Pi Package Catalog](https://pi.dev/packages/pi-mcp-adapter) (November 4, 2026)
5. [How to use Vercel's fx coding agent — Flavio Copes](https://flaviocopes.com/fx/) (November 1, 2026)
6. [vercel-labs/fx Architecture — DeepWiki](https://deepwiki.com/vercel-labs/fx)
7. [DeepSeek Harness Architecture — GitHub](https://github.com/deepseek-ai/deepseek-harness/blob/master/docs/architecture.md)
8. [DeepSeek Harness Explained: Cordis & PTC Mode — DataCamp](https://www.datacamp.com/blog/what-is-deepseek-harness) (September 8, 2026)
9. [Cordis Plugin Framework: Services and Security Boundaries — Floatboat](https://floatboat.ai/blog/cordis-plugin-framework) (August 13, 2026)
10. [OpenCode Client-Server & OpenAPI 3.1 Architecture — Analytics Vidhya](https://www.analyticsvidhya.com/blog/2026/09/opencode-ai-explained/) (September 3, 2026)
11. [QuickJS, the Next Generation (quickjs-ng) — GitHub](https://github.com/quickjs-ng/quickjs)
12. [QuickJS Memory Limits & Interrupt Handlers — Query.Farm](https://query.farm/blog/quickjs-for-duckdb-2/) (November 11, 2026)
13. [Running QuickJS-NG inside WebAssembly — Vlad Vitan](https://vladvitan.medium.com/run-javascript-in-a-go-web-server-using-webassembly-0c4ba47f442d) (November 24, 2025)
14. [tinysandbox: VFS + Wasmtime JS Isolation — Docs.rs](https://docs.rs/tinysandbox)
