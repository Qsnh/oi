# oi — design

> A coding agent harness written in Odin. Pi's minimal core and session model,
> fx's native, embeddable, durable shape.

Status: draft v0 · 2026-11-21

---

## 1. Pitch

`oi` is one native binary that runs a coding agent: a model, a short system
prompt, a handful of tools, and an append-only session log. It runs in four
forms that share one core:

- an interactive TUI,
- a one-shot CLI (`oi -p "…"`),
- a long-lived subprocess speaking JSONL over stdio (`oi --mode rpc`),
- a shared library (`liboi`) with a C ABI, for embedding.

Everything else (MCP, permission gates, subagents, custom tools, model routers)
comes from plugins, not from the core.

## 2. What we take from each

| Idea | From | How it shows up in oi |
|---|---|---|
| Minimal core: four default tools (`read`, `bash`, `edit`, `write`), short system prompt | Pi | Same default tool set; `grep`/`find`/`ls` built in but off by default |
| Session = append-only JSONL **tree** (`id`/`parentId`), branches in one file | Pi | Same model (§9) |
| Prompt and tool changes persisted as **system messages that patch named sections** | Pi 1.x | Same; the prompt is replayed from the log, never kept as separate state |
| Compaction entry with `firstKeptEntryId`; `context_edit` to omit or replace earlier context | Pi | Same algorithm (§10) |
| One event stream for every interface; `agent_end` vs `agent_settled` | Pi | Same event names where they fit (§11) |
| Steering and follow-up queues | Pi | Same (§5) |
| Deferred tools + `tool_search`, MCP exposure `direct`/`deferred` | Pi 1.x | Same, phase 4 |
| Codemode: the model writes a script that calls tools; only the script's output reaches the model | Pi 1.x | Optional, phase 5, embedded VM (§8.4) |
| Virtual models (router picks a physical model per request) | Pi 1.x | Plugin hook `route_model` (§12) |
| Small native binary (fx is Zig, ~6 MiB), fast startup, no runtime | fx | Odin, static where possible |
| One engine for terminal, script (`ask --json`), editor (ACP), and app (libfx) | fx | Same four surfaces: TUI, `oi ask --json`, `oi acp`, `liboi` (§11) |
| Durable turns: prompt stored before it is accepted, every step journaled, resume tells the model it was interrupted | fx | Journal + pluggable store with fencing (§9.3) |
| Tools declare `idempotent` / `writes`; idempotent calls run concurrently (up to 16), the rest alone | fx | Same flags drive scheduling **and** crash recovery (§5, §8) |
| Stable `execution_id` per tool call, reused on rerun as an idempotency key | fx | Same (§9.3) |
| Oversized tool results become a preview + handle, read back with `read_tool_result` | fx | Replaces temp files (§8.1) |
| Content-addressed images and blobs (SHA-256), stored once | fx | `blobs/` next to sessions (§9.1) |
| Engine with no built-in tools or prompt; host supplies tools; tools act on a remote sandbox | fx (libfx, AI SDK adapter) | `Workspace` interface: local or host-provided (§8, §11.4) |
| Permission modes `ask` / `auto` (reviewer model) / `full-access`, glob rules | fx | Small rule engine in core, default `full-access` like Pi (§13) |
| Project config cannot set the model or permissions | fx | Same, plus Pi's trust gate (§13) |
| Scrollback UI, not fullscreen | fx | TUI writes to scrollback (§11.6) |
| Gateway as the default provider | fx | Vercel AI Gateway as the default provider; direct providers also built in (§7) |

## 3. Goals and non-goals

**Goals**

1. Startup under 20 ms, idle memory under 20 MB, binary under 5 MB (excluding
   libcurl).
2. Every interface is a thin adapter over the same `agent` + `session` core.
3. The session log is the only source of truth. Kill `oi` at any instant and
   resume without losing completed work.
4. Prompt-cache friendly by construction: context is append-only; changes are
   appended, never edited in place.
5. Extensible from any language without recompiling.

**Non-goals (v1)**

- Windows (design for it, ship Linux and macOS first).
- Interactive approval by default. As in Pi, the default mode is
  `full-access`; `ask` and `auto` are opt-in (§13).
- Tool-specific UIs beyond a generic renderer.
- Multi-prompt concurrency inside one session. One prompt runs at a time per
  session (as in fx); run more sessions for parallelism.

## 4. Architecture

```
            ┌──────────── hosts ────────────────────────────────────┐
            │  tui   │  print/json  │  rpc (stdio JSONL)  │  liboi C ABI │
            └────────┴──────┬───────┴─────────────────────┴─────────────┘
                            │ Command ↓            ↑ Event
                     ┌──────▼──────────────────────────────┐
                     │ runtime   (owns one Session + Agent; │
                     │            event bus, queues, hooks) │
                     └──┬──────────┬───────────┬────────────┘
                        │          │           │
              ┌─────────▼──┐ ┌─────▼─────┐ ┌───▼────────────┐
              │ agent      │ │ session   │ │ ext            │
              │ loop, turn │ │ JSONL tree│ │ plugins, MCP,  │
              │ scheduling │ │ projection│ │ skills, hooks  │
              └──┬──────┬──┘ │ compaction│ └────────────────┘
                 │      │    └───────────┘
          ┌──────▼─┐ ┌──▼────────┐
          │ ai     │ │ tools     │
          │ provs, │ │ read edit │
          │ SSE    │ │ write bash│
          └────────┘ └───────────┘
```

### 4.1 Odin package layout

```
oi/
  src/
    ai/         message types, model catalog, providers, SSE, partial-JSON
    agent/      loop state machine, tool scheduling, cancellation
    session/    JSONL store, tree, projection to model context, compaction
    tools/      read, write, edit, bash, grep, find, ls, tool_search
    runtime/    glue: config, trust, event bus, queues, hooks
    ext/        plugin protocol, MCP client, skills, prompt templates
    host/
      tui/      terminal UI (own small differential renderer)
      cli/      print and json modes
      rpc/      stdio JSONL protocol
      capi/     liboi exports (@export, "c" calling convention)
    cmd/oi/     main.odin
  docs/
  tests/
```

Each package depends only on the ones below it in the diagram. `ai` knows
nothing about sessions; `agent` knows nothing about files on disk.

Build:

```sh
odin build src/cmd/oi -out:oi -o:speed
odin build src/host/capi -build-mode:shared -out:liboi.so -o:speed
```

## 5. Agent loop

The loop is an explicit state machine owned by one thread, not a chain of
callbacks. This keeps cancellation, steering and crash recovery simple to
reason about.

```
Idle ──prompt──▶ Prepare ──▶ Streaming ──▶ Tools ──▶ Between_Turns ──┐
  ▲                 ▲                                     │           │
  │                 └──────── more work (tool results, ───┘           │
  │                           steering)                               │
  └──────────────────────── Settled ◀── no work, no retries ──────────┘
```

One **turn** = one assistant response plus the tool calls it made and their
results.

1. **Prepare**: project the session's active branch to model context (§10),
   check the compaction threshold, apply `context` hooks, pick the model
   (`route_model` hook), emit `turn_start`.
2. **Streaming**: send the request, map provider stream events to
   `message_update` deltas. On `message_end`, append the assistant entry.
3. **Tools**: for each call, assign an `execution_id`, run the permission
   check and `tool_call` hook (may block or rewrite args), journal it (§9.3),
   execute, append the `toolResult` entry. Consecutive `idempotent` calls run
   concurrently (cap 16); a non-idempotent or `writes` call waits for the batch
   and runs alone. Results are appended in call order regardless of finish
   order.
4. **Between turns**: drain the **steering** queue (messages the user typed
   while the agent was working; they go in after the current turn). If there
   are tool results or steering messages, go to Prepare. Otherwise drain the
   **follow-up** queue (messages that wait for the agent to finish).
5. **Settled**: no queued work, no retry pending. Emit `agent_settled` with a
   stop reason.

```odin
Stop_Reason :: enum {
    End_Turn,           // model finished
    Max_Output_Tokens,  // after recovery attempt
    Max_Steps,          // settings.max_agent_steps (0 = unlimited)
    Refused,
    Cancelled,
    Yielded,            // hosted run hit its deadline; resume later (§9.3)
    Error,
}
```

Steering while a reply streams cuts it short at the next block boundary (as
fx's `steer()` does); while a tool runs, it waits for the tool.

Errors:

- Transient provider errors (429, 5xx, connection reset) → exponential backoff,
  up to `retry.max` attempts. Emit `auto_retry_start`/`auto_retry_end`.
- Context overflow, or `stop_reason = .Length` with no tool calls → one
  compact-and-retry, as in Pi.
- Abort → cancel the stream, kill running tool process groups, append
  "Operation aborted" results for calls that never ran, so the log stays
  well-formed. Queued messages go back to the host.

## 6. Odin runtime model

### 6.1 Threads

| Thread | Owns | Talks via |
|---|---|---|
| **loop** (main) | session, agent state machine, event bus | `chan.Chan(Loop_Msg)` inbox |
| **net** | libcurl multi handle, all HTTP streams | posts `Stream_Chunk`, `Stream_Done` to loop inbox |
| **workers** (N = cores, max 8) | blocking tool work: file IO, directory walks, process wait | posts `Tool_Update`, `Tool_Done` |
| **host** | stdin reader (rpc), terminal input (tui) | posts `Command` |

Only the loop thread mutates session or agent state. Everything else sends
messages. That gives one place to reason about ordering, and makes crash
recovery a property of the log rather than of thread timing.

`core:nbio` (new in Odin 2026 Q1) can replace the net thread later, by driving
curl's multi-socket API from the event loop. Start with the dedicated thread
and `curl_multi_poll`; it is simpler and good enough.

### 6.2 Cancellation

A `Cancel_Token` is an atomic flag plus a list of cleanup actions:
`curl_multi_remove_handle` for streams, `kill(-pgid, SIGTERM)` then `SIGKILL`
after 2 s for bash. Every tool receives the token and must check it.

### 6.3 Memory

No GC, so ownership follows the log:

| Allocator | Lifetime | Holds |
|---|---|---|
| `process_arena` | process | config, model catalog, tool registry |
| `session_arena` (`virtual.Arena`, growing) | one loaded session | parsed entries, interned strings |
| `turn_arena` | one turn | request JSON, stream buffers, projected context |
| `context.temp_allocator` | one loop iteration | scratch; `free_all` at the top of each iteration |

Rules:

- An entry is copied into `session_arena` exactly once, when it is appended.
  Everything else borrows it.
- Streaming deltas build in `turn_arena`; `message_end` copies the final
  message into `session_arena`, then `turn_arena` is reset.
- Switching sessions frees the whole `session_arena`. Long sessions can
  rebuild their arena from the log after compaction, which is effectively a
  compacting GC that runs at a point we choose.
- Worker threads get their own arenas per job and return results by copying
  into a message the loop thread owns.

## 7. Providers (`ai` package)

```odin
Api :: enum { Anthropic_Messages, OpenAI_Responses, OpenAI_Chat }

Provider :: struct {
    id:        string,          // "gateway", "anthropic", "openai", "ollama", ...
    api:       Api,
    base_url:  string,
    auth:      Auth,            // env var name, key file, or OAuth token ref
    headers:   map[string]string,
}

Model :: struct {
    provider:        string,
    id:              string,
    api:             Api,
    context_window:  int,
    max_output:      int,
    input:           bit_set[Input_Kind],   // {.Text, .Image}
    reasoning:       bool,
    cost:            Cost,                  // per MTok: input, output, cache_read, cache_write
}
```

- Three wire APIs cover almost every provider. Anything OpenAI-compatible
  (Ollama, llama.cpp, vLLM, OpenRouter) is `OpenAI_Chat` with a `base_url`.
- **Default provider: Vercel AI Gateway** (one key, many models), as in fx.
  Direct `anthropic` and `openai` providers are built in too.
- The model catalog is a `models.json` shipped in the binary
  (`#load("models.json")`), overridable from `~/.oi/models.json`.
- One SSE parser, one incremental JSON parser for tool-call arguments (needed
  to show partial `edit`/`write` calls while they stream).
- Thinking levels: `off | minimal | low | medium | high | xhigh`, mapped per API.
  Thinking blocks from a different model are dropped on replay.
- Prompt caching: Anthropic `cache_control` on the last system block and the
  last two user turns; OpenAI `prompt_cache_key` = session id.
- HTTP: `vendor:curl` (bundled with Odin since 2026 Q1). TLS comes from the
  system libcurl.

Unified stream events (internal; the host sees them inside `message_update`):

```odin
Stream_Event :: union {
    Start, Text_Start, Text_Delta, Text_End,
    Thinking_Start, Thinking_Delta, Thinking_End,
    Tool_Call_Start, Tool_Call_Delta, Tool_Call_End,
    Usage_Update, Done, Error,
}
```

## 8. Tools

```odin
Tool :: struct {
    name:          string,
    description:   string,
    parameters:    json.Value,        // JSON Schema
    idempotent:    bool,              // runs concurrently; rerun after a crash   (fx)
    writes:        bool,              // changes the workspace; permission "edit" class
    exposure:      Exposure,          // .Direct, .Deferred, .Hidden
    execute:       proc(ctx: ^Tool_Ctx, args: json.Value) -> Tool_Result,
    user_data:     rawptr,
}

Tool_Ctx :: struct {
    execution_id: string,            // stable across reruns; use as idempotency key
    session_id:   string,
    ws:           ^Workspace,
    cancel:       ^Cancel_Token,
    update:       proc(ctx: ^Tool_Ctx, partial: Tool_Result),  // tool_execution_update
    alloc:        mem.Allocator,     // job arena
}
```

Built-in tools never touch the OS directly; they go through a `Workspace`:

```odin
Workspace :: struct {
    cwd:        string,
    read_file:  proc(ws: ^Workspace, path: string, alloc: mem.Allocator) -> ([]byte, Error),
    write_file: proc(ws: ^Workspace, path: string, data: []byte) -> Error,   // atomic
    stat:       proc(ws: ^Workspace, path: string) -> (File_Info, Error),
    list_dir:   proc(ws: ^Workspace, path: string, alloc: mem.Allocator) -> ([]File_Info, Error),
    exec:       proc(ws: ^Workspace, req: Exec_Request, ctx: ^Tool_Ctx) -> (Exec_Result, Error),
    user_data:  rawptr,
}
```

`local_workspace()` is the default. An embedder can pass its own (for example,
a remote sandbox that only offers a shell), which is how the AI SDK adapter
drives fx: the engine runs on the host, the file and shell work runs in the
sandbox. With an `exec`-only workspace, file operations fall back to shell
commands (`cat`, `test -e`, atomic write via `mv`).

### 8.1 Built-ins

| Tool | Default | Behaviour |
|---|---|---|
| `read` | on | `path`, optional `offset`/`limit` (lines). Text truncated to 2000 lines / 50 KB with a footer saying how to read more. Images returned as image blocks, resized to the provider limit, stored once by hash. |
| `write` | on | Create or overwrite; creates parent dirs. |
| `edit` | on | `path`, `edits: [{old_text, new_text}]`. Each `old_text` must match exactly once; on failure, report the closest match with line numbers. Applied atomically (write temp file, rename). Returns a unified diff. |
| `bash` | on | Runs in its own process group under `$SHELL -c` (fallback `/bin/sh`). Merges stdout and stderr, streams updates. Optional `timeout` in seconds. |
| `read_tool_result` | auto | `handle`, `offset`, `limit`. Reads the full output of a truncated result. Declared once any result in the session was truncated. |
| `grep`, `find`, `ls` | off | Use `rg`/`fd` when present, otherwise a native walk that respects `.gitignore`. |
| `tool_search` | auto | Turned on when a deferred tool exists. BM25 over name + description; loads matches for the next request and records the load in the log. |
| `subagent` | off | `run` (one-shot) or `message` (named, resumable child), as in fx. The child is a second `Agent` in the same process with its own session file (`parentSession` set), inheriting model, effort and permission limits. |

**Truncation.** Every tool result passes through one limiter: keep the head and
tail up to 2000 lines / 50 KB (Pi's numbers, so Pi-era prompts carry over), and
store the full output as a blob. The result ends with
`[truncated: 812 KB total, handle r_3f9a…; use read_tool_result]`. Blobs live
with the session, so handles still work after resume, unlike temp files.

### 8.2 Edit format

Exact-string replacement, not unified diffs or line numbers: it is what current
models are trained hardest on and it fails loudly. Normalise CRLF and trailing
whitespace only when an exact match fails, and say so in the result.

### 8.3 Process handling for `bash`

- `posix_spawn` with `setpgid`; stdin from `/dev/null`.
- Pipes read on a worker thread; output ring buffer bounded at 1 MiB in memory,
  overflow streamed into the result blob (§8.1).
- Strip ANSI sequences for the model; keep them for the TUI.

### 8.4 Codemode (phase 5)

An optional `codemode` tool: the model writes a script that calls
`tools.<name>(args)` and returns only what matters. Two candidate VMs:

- **QuickJS-ng** via C bindings. Models write JS best, and Pi's codemode
  prompts carry over.
- **Lua 5.4** via `vendor:lua`. Already in Odin's tree, tiny, trivial to
  sandbox.

Recommendation: QuickJS-ng, built with no OS access, hard deadline, output
budget. Decide after phase 3 based on binary size.

## 9. Sessions and durability

### 9.1 File

```
~/.oi/sessions/<cwd-slug>/<timestamp>_<session-id>.jsonl
~/.oi/blobs/<sha256[0:2]>/<sha256>          images, full tool outputs (shared, stored once)
```

Images in entries are `{type:"image", blob:"sha256:…", mime}`, never inline
base64, so session files stay small and a screenshot pasted ten times is
stored once (fx reports a 3× peak-memory drop from this on image-heavy
sessions).

Line 1 is a header; every other line is an entry with `id` (8 hex chars),
`parentId`, `timestamp`. The shape follows Pi's v3 format closely, with our own
`version` and a few added entry types. A one-way importer for Pi sessions is
cheap and worth having.

```odin
Entry :: struct {
    id:        Entry_Id,
    parent:    Entry_Id,       // zero = root
    timestamp: i64,            // unix ms
    variant:   Entry_Variant,
}

Entry_Variant :: union {
    Message_Entry,          // user | assistant | toolResult | system (section patches + tool deltas)
    Tool_Call_Entry,        // write-ahead: a tool is about to run          (oi addition)
    Model_Change,
    Thinking_Level_Change,
    Compaction,             // summary, first_kept, tokens_before, system checkpoint
    Branch_Summary,
    Context_Edit,           // target, replacement (nil = omit from context)
    Custom,                 // plugin state, not in context
    Custom_Message,         // plugin message, in context
    Label,
    Session_Info,           // name, etc.
    Usage,                  // usage not tied to an assistant message
}
```

The **active branch** is the path from the current leaf to the root. Moving
the leaf to an earlier entry and continuing creates a branch in the same file.
`/fork` copies a path into a new file with `parentSession` in the header.

### 9.2 System messages as the prompt

As in Pi 1.x: the first request persists a `system` message with every named
prompt section and every tool declaration. Later changes (a skill index update,
an MCP server connecting, `tool_search` loading a tool) are appended as system
messages that patch sections (`null` removes) and list `tools_added` /
`tools_removed`. Replaying them gives the current prompt. Two benefits:

- the cache prefix never changes when something is added mid-session;
- resume and branch navigation restore exactly what the model saw.

### 9.3 Durability (from fx)

The session log is also the write-ahead journal. Writes go through a store
interface so the same engine runs on a laptop (files) or on a server
(Postgres, a workflow engine) without changes:

```odin
Store :: struct {
    load:   proc(s: ^Store, session: string, alloc: mem.Allocator) -> ([]Record, Cursor, Error),
    // Fails with .Fenced if the store's head is not `expected`: another
    // process owns this session. idempotency_key makes a retried append a no-op.
    append: proc(s: ^Store, session: string, expected: Cursor, idempotency_key: string,
                 data: []byte, barrier: bool) -> (Cursor, Error),
    save_checkpoint: proc(s: ^Store, session: string, at: Cursor, data: []byte) -> Error,  // optional
    user_data: rawptr,
}
```

Built-in stores: `file` (JSONL + `fsync` on barriers, `flock` lease), and
`memory` (tests, ephemeral `--no-session`). `liboi` hosts can supply their own.
Checkpoints (≤ 4 MiB: the projected context + replayed system sections) make
`load` fast for long sessions; the log stays the source of truth.

Journal points (`barrier` = must be durable before continuing):

| Moment | Appended | Barrier |
|---|---|---|
| prompt received, **before** it is acknowledged to the host | `message(user)` | yes |
| assistant `message_end` | `message(assistant)` | yes |
| before a non-idempotent tool runs | `tool_call { execution_id, name, args_hash }` | yes |
| tool finishes | `message(toolResult)` | yes |
| streaming, every N s (opt-in) | `custom{type:"oi.partial"}` with text so far | no |

Resume (`oi --resume <id>`, RPC `resume`, or `oi_open` with a session id)
loads the log and looks at the leaf:

| Leaf state | Action |
|---|---|
| user message, no reply | re-request the turn |
| partial assistant (crash mid-stream) | drop it, re-request; prompt caching makes this cheap |
| tool call, no result, tool `idempotent` | rerun it with the same `execution_id` |
| tool call, `tool_call` entry present, not idempotent | policy `on_ambiguous`: default `report`, which appends a result saying the call may have partly run; `rerun` reruns it with the same `execution_id` |
| tool call, no `tool_call` entry, not idempotent | it never started; run it |

The next request carries a short system note that the turn was interrupted
and resumed, as fx does.

**Hosted runs.** A host with a hard deadline (a serverless function) passes
`deadline`. The loop stops starting new steps once less than
`deadline_reserve` (default 30 s) remains, journals, and settles with
`Stop_Reason.Yielded`. The next invocation resumes. A store lease (renew a
15 s lease every 5 s) plus fenced appends guarantee one writer even if an old
invocation is still alive.

## 10. Context assembly and compaction

### 10.1 System prompt

Short. Sections, each persisted by name:

- `preamble`: who the agent is, tool-use guidelines (about 25 lines).
- `context_files`: `AGENTS.md` (and `CLAUDE.md` as a fallback name) from
  `~/.oi/` and every directory from the git root down to `cwd`.
- `skills`: name + one-line description + path of each `SKILL.md`. The model
  reads the full skill with `read` when it needs it.
- `cwd`, date, platform.
- plugin sections, under the plugin's name.

### 10.2 Projection

`project(session, leaf) -> []Message`:

1. Walk leaf → root, then reverse.
2. If a `Compaction` exists on the path, start from its `system` checkpoint,
   insert its summary as a user message, then continue from `first_kept`.
3. Apply `Context_Edit`s (latest edit per target wins).
4. Map entries to provider messages; drop entries with no context role.

### 10.3 Compaction

Same rules as Pi:

- Trigger when `context_tokens > context_window - reserve_tokens` (default
  reserve 16 384), between turns, before a new prompt, or on overflow. (fx
  uses a flat 80% of usable input; Pi's reserve-based rule keeps more of large
  windows usable, so we use it.)
- Walk back until `keep_recent_tokens` (default 20 000) is reached; cut at a
  user-message boundary, or inside a span if one span is larger than the budget.
- Summarise the cut region with a structured prompt (goal, progress, decisions,
  files read and modified, next steps), passing the previous summary in.
- Append `Compaction { summary, first_kept, tokens_before, system }`.

Token counts: use provider `usage` when available, estimate `bytes / 4`
otherwise.

## 11. Interfaces

### 11.1 Commands (host → runtime)

```odin
Command :: union {
    Prompt          { text: string, images: []Image, mode: Prompt_Mode }, // .Now | .Steer | .Follow_Up
    Abort,
    Set_Model       { provider, id: string },
    Set_Thinking    { level: Thinking_Level },
    Compact         { instructions: string },
    Navigate        { entry: Entry_Id, summarize: bool },
    Fork            { entry: Entry_Id },
    New_Session, Switch_Session { path: string }, Resume { session_id: string, on_ambiguous: Ambiguous_Policy },
    Get_State, Get_Messages,
    Run_Bash        { command: string },        // user `!cmd`, result added to context
    Ext_UI_Response { id: string, value: json.Value },
}
```

### 11.2 Events (runtime → host)

`agent_start`, `agent_end`, `agent_settled`, `turn_start`, `turn_end`,
`message_start`, `message_update`, `message_end`,
`tool_execution_start`, `tool_execution_update`, `tool_execution_end`,
`queue_update`, `compaction_start`, `compaction_end`,
`auto_retry_start`, `auto_retry_end`, `entry_appended`, `extension_ui_request`,
`extension_error`.

The names and shapes follow Pi's JSON event stream, so a client written for
Pi's RPC mode needs few changes to drive `oi`.

### 11.3 Wire format (`--mode rpc`, `--mode json`)

- JSONL, one object per line, split on `\n` only (`U+2028` is valid inside
  JSON strings).
- Commands carry an optional `id`; the `response` repeats it.
- `message_update` carries deltas only, so stream size stays linear.
- stdout is protocol only; logs go to stderr.
- Closing stdin starts an orderly shutdown; a second signal exits at once.

### 11.4 `liboi` (C ABI)

```c
typedef struct oi_runtime oi_runtime;
typedef void (*oi_event_cb)(void *user, const char *event_json, size_t len);

/* Host-supplied tool. Called on a worker thread; reply with oi_tool_done(). */
typedef void (*oi_tool_fn)(void *user, const char *execution_id,
                           const char *args_json, size_t len, void *call);

oi_runtime *oi_open(const char *config_json, oi_event_cb cb, void *user);
int         oi_register_tool(oi_runtime *rt, const char *spec_json, oi_tool_fn fn, void *user);
int         oi_set_workspace(oi_runtime *rt, const oi_workspace_vtable *ws, void *user);
int         oi_set_store(oi_runtime *rt, const oi_store_vtable *store, void *user);
void        oi_tool_done(void *call, const char *result_json, size_t len, int is_error);
int         oi_send(oi_runtime *rt, const char *command_json, size_t len);
void        oi_close(oi_runtime *rt);
```

Commands and events are the same JSON records as RPC mode, without a process
boundary. Events are delivered on the runtime's loop thread; the host copies
what it needs.

`config_json` chooses a preset:

- `"preset": "coding"`: built-in tools, system prompt, AGENTS.md, skills,
  as in the CLI;
- `"preset": "engine"`: no tools and no base prompt; the host passes
  `instructions` (≤ 64 KiB) and registers its tools. This is fx's libfx model
  and what an app or an AI SDK harness adapter wants.

Bindings to write: Bun FFI / N-API (TypeScript), Python ctypes. A WASM build
(as fx ships) is possible later behind the same API, with tools run
sequentially and the `memory` store.

### 11.5 Scripting and editors

- `oi ask --json "…"`: runs to settle, prints **one** JSON object
  (`final_output`, `exit_code`, `session_id`, `usage`, `tool_calls`,
  `resolved_model`); progress on stderr; exit 130 on SIGINT. Borrowed from fx.
- `oi acp`: Agent Client Protocol server over stdio (JSON-RPC) for editors such
  as Zed. A second adapter over the same `Command`/`Event` core, phase 4.

### 11.6 TUI

A small in-house renderer, written for oi rather than as a general library.
Scrollback first, as in fx: finished messages are printed once into the
terminal's normal scrollback; only the live region (streaming message, running
tools, editor, footer) is redrawn.

- raw mode via `core:sys/posix` termios; synchronized output (`CSI ?2026`);
- differential rendering of the live region: each component returns lines,
  compare against the previous frame, rewrite only changed lines;
- editor with history, `@file` completion, image paste, `!cmd`;
- `/model`, `/tree`, `/resume`, `/fork`, `/compact`, `/session`, `/export`.

## 12. Extensibility

Three layers, cheapest first.

1. **Resources** (no code): `AGENTS.md`, skills (`SKILL.md` folders), prompt
   templates (`/name` expands a Markdown file), themes.
2. **Plugins**: a subprocess speaking JSONL on stdio, written in any language.
   On start it sends `register` with tools, slash commands, and the hooks it
   wants. The runtime calls hooks and waits up to a deadline:

   | Hook | Can |
   |---|---|
   | `tool_call` | allow, block with a reason, or rewrite args |
   | `tool_result` | rewrite the result |
   | `context` | add, drop, or replace messages before a request |
   | `before_agent_start` | add system sections or a message |
   | `route_model` | choose the physical model (virtual models) |
   | `session_before_compact` | supply its own summary |
   | `input` | transform or handle editor input |

   Plugin tools run in the plugin process. Plugins can append `Custom` and
   `Custom_Message` entries, and ask the host for UI (select, confirm, input,
   notify) through `extension_ui_request`.

   Compared with Pi's in-process TypeScript extensions, this costs a few
   hundred microseconds per hook and gives crash isolation and any language.
   A thin TypeScript SDK for the protocol keeps Pi extension authors at home.
3. **Static Odin plugins**: packages compiled into a custom build through a
   registry in `src/cmd/oi/plugins.odin`. For people who ship their own
   distribution.

**MCP** is a built-in client (stdio and streamable HTTP), configured in
`mcp.json`. Server tools are `mcp__<server>__<tool>` with exposure `direct`,
`deferred` (reached via `tool_search`) or `hidden`, as in Pi.

**Subagents** are the built-in `subagent` tool (§8.1). A plugin can still spawn
`oi --mode rpc` children when it wants process isolation.

## 13. Trust and safety

- **Project trust** is decided before any project resource loads
  (`.oi/settings.json`, `.oi/plugins`, project `AGENTS.md` and skills).
  Untrusted projects get user-level config only. Decisions persist in
  `~/.oi/trust.json`.
- **Project config is limited** (fx): even in a trusted project,
  `.oi/settings.json` cannot set the model, provider, permission mode or
  rules. Those come from the user or the CLI.
- **Permission modes** (fx's set; Pi's default):

  | Mode | Behaviour |
  |---|---|
  | `full-access` (default) | No checks. Tools run with the process's OS permissions, as in Pi. |
  | `ask` | Rules decide; anything not allowed asks the host (`extension_ui_request`). |
  | `auto` | Rules decide; anything undecided goes to a small reviewer model with the call and recent context; "no" becomes a blocked result the main model sees. |

  Rules are glob maps per class, last match wins, user rules first and then
  CLI flags:

  ```json
  "permission": {
    "bash": { "*": "ask", "git status*": "allow", "git push*": "ask", "rm -rf *": "deny" },
    "edit": { "*": "allow", ".env*": "deny" }
  }
  ```

  The class comes from the tool: `bash` for `exec`, `edit` for `writes`,
  none for read-only tools. MCP tools are `ask` unless their annotations say
  `readOnlyHint`. A `tool_call` plugin hook runs after the rules and can only
  tighten them.
- **Optional sandbox** (`--sandbox`): on Linux, run `bash` children under
  Landlock (filesystem: write only inside `cwd` and `/tmp`) and drop network
  with a seccomp filter; on macOS, `sandbox-exec`. Opt-in; it changes
  behaviour models rely on.
- Secrets: `~/.oi/auth.json` with mode `0600`; keys can also come from env
  vars or a command (`"apiKey": "!op read …"`).

## 14. Configuration

```
~/.oi/
  settings.json     model, thinking, default tools, compaction, retry, theme
  models.json       extra providers and models; overrides
  auth.json         keys and OAuth tokens (0600)
  mcp.json          MCP servers
  AGENTS.md         global instructions
  skills/  prompts/  plugins/  themes/
  sessions/
  trust.json
<project>/.oi/      same layout, loaded only when trusted; project wins
```

Settings merge: built-in defaults → user → project → CLI flags.

## 15. Milestones

| # | Ship | Done when |
|---|---|---|
| M0 | `ai`: gateway + Anthropic + OpenAI-compatible streaming; `oi -p` with no tools | Streams a reply from three providers |
| M1 | Tools, agent loop, JSONL sessions, `--mode json` | Fixes a failing test in a small repo end to end |
| M2 | TUI, `/resume`, `/model` | Usable daily |
| M3 | Branches, `/tree`, compaction, `--mode rpc`, journal + resume, blobs, `read_tool_result` | Survives `kill -9` mid-tool and mid-stream in a test harness |
| M4 | Plugins, MCP, skills, `tool_search`, project trust, permission modes, `subagent`, `oi acp` | A permission-gate plugin and an MCP server work; Zed drives oi |
| M5 | `liboi` (`engine` preset, custom workspace and store), codemode, sandbox, Pi session import | A Bun app embeds oi via FFI with tools running in a remote sandbox |

## 16. Risks and open questions

- **JSON**: `core:encoding/json` does not unmarshal tagged unions; write
  explicit decoders for `Entry_Variant` and `Command` (also faster). Tool-call
  arguments need an incremental parser for partial JSON.
- **libcurl dependency**: dynamic link keeps the binary small but breaks
  "one file anywhere". Option: a static musl build with curl + mbedTLS for
  release artifacts.
- **`core:nbio` maturity**: new in 2026; keep it behind the net-thread
  interface so swapping is local.
- **Plugin latency**: a `tool_call` hook in a slow plugin blocks every tool.
  Hooks get a deadline (default 5 s) and a declared `filter` (tool names) so
  plugins only see what they asked for.
- **Codemode VM**: QuickJS-ng adds about 1 MB and a C toolchain to the build;
  Lua is free but models write it less well.
- **Pi compatibility**: matching Pi's event and session shapes helps adoption
  but ties us to their changes. Keep compatibility at the protocol edge (an
  adapter), not in core types.

## References

- Pi 1.6.0 docs (bundled with the installed `pi`): `how-pi-works.md`,
  `session-format.md`, `json.md`, `rpc.md`, `compaction.md`, `codemode.md`,
  `mcp.md`, `virtual-models.md`, `extensions.md`.
- fx (vercel-labs, Zig, 0.0.x):
  [libfx README](https://raw.githubusercontent.com/vercel-labs/fx/master/sdk/README.md),
  [Vercel docs](https://vercel.com/docs/agent-harnesses/fx),
  [AI SDK harness adapter](https://ai-sdk.dev/providers/ai-sdk-harnesses/fx),
  [Flavio Copes deep dive](https://flaviocopes.com/fx/),
  [InfoQ](https://infoq.com/news/2026/10/vercel-zig-fx-agent).
  fx's edit-tool schema and its on-disk session format are not documented in
  those sources; §8.2 and §9.1 are our own choices.
- [Odin 2026 Q1 newsletter](https://odin-lang.org/news/newsletter-2026-q1/)
  (`core:nbio`, `vendor:curl`).
