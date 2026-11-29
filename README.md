<img src="assets/icon.svg" width="64" height="64" alt="">

# oi

A coding-agent harness in one native binary. The Zig kernel owns all I/O, state and enforcement, and runs the agent loop natively. Plugins and model-written Codemode scripts run in quickjs-ng isolates, with no syscalls of their own. Shell commands and MCP servers run under an OS sandbox (Landlock on Linux).

## Install

```sh
curl -fsSL https://github.com/egoist/oi/releases/latest/download/install.sh | sh     # Linux, macOS
```

```powershell
irm https://github.com/egoist/oi/releases/latest/download/install.ps1 | iex           # Windows
```

The script downloads the binary for your platform (Linux x64/arm64, macOS arm64, Windows x64/arm64), checks its SHA-256 against the release's `checksums.txt`, and installs it to `~/.local/bin` (Windows: `%LOCALAPPDATA%\Programs\oi`, added to your PATH). Set `OI_VERSION` for a specific release and `OI_INSTALL_DIR` for another directory. The Linux binaries are fully static, so they run on any distribution.

**Updates.** Interactive sessions check for a new release once a day in the background and install it, checksum-verified, for the next start. `oi update` updates now, and `oi update --check` only reports. Turn automatic updates off with `"auto_update": false` in config or `OI_NO_UPDATE=1`. Local builds report version `dev` and never update themselves.

**Releases.** Pushing a `v*` tag runs `.github/workflows/release.yml`. One Linux runner runs the full test suite and cross-compiles every platform, each platform then runs a smoke test natively, and the job publishes the binaries, `checksums.txt`, `latest.json` (what the updater reads) and both install scripts as a GitHub release. Tags with a `-` suffix become prereleases, which the updater ignores. Pushes and pull requests run the same builds and tests without publishing.

## Build

```
zig build                       # zig-out/bin/oi (debug)
zig build -Doptimize=small      # release build, stripped (2.8 MiB, fully static with -Dtarget=x86_64-linux-musl)
zig build lib                   # zig-out/lib/libharness.{so,dylib,dll} + zig-out/include/oi.h
zig build test                  # unit tests
zig build e2e                   # end-to-end suite against this build (offline, no API key)
```

Requires only Zig 0.17.1 (pinned in `mise.toml`: `mise install`). Zig compiles the vendored quickjs-ng and SQLite itself, and HTTPS goes through Zig's standard library, so there is no C toolchain or libcurl to install. The end-to-end tests also use `python3`, `curl`, `sqlite3` and a C compiler (for the C ABI check). `-Dversion=1.2.3` stamps a version.

Any platform cross-compiles from any other: `zig build -Doptimize=small -Dtarget=x86_64-windows-gnu`, `-Dtarget=aarch64-macos`, `-Dtarget=aarch64-linux-musl`, and so on.

## Using it

```
export ANTHROPIC_API_KEY=...        # or OPENAI_API_KEY, GEMINI_API_KEY, DEEPSEEK_API_KEY, OPENCODE_API_KEY, ...
                                    # or: oi secret set <provider>   (OS keychain)
oi                                  # interactive full-screen terminal UI
oi -p "fix the failing test"        # one-shot; answer on stdout, activity on stderr
oi -c                               # continue the latest session in this directory
oi log            oi rewind <id>    # event tree; move the head, next turn branches
oi checkpoint export <session> f.json  /  oi checkpoint import f.json
oi rpc                              # ACP (JSON-RPC 2.0) agent over stdio
oi serve --port 4096                # local HTTP daemon: OpenAPI 3.1 + SSE
oi replay <session> --vs strict.js  # re-run a recorded session against other plugins
oi models [query] [--refresh]       # model catalog (built-in snapshot + models.dev)
oi -m openai/gpt-6.2-sol            # any provider/model; -c resumes on the session's last model
oi doctor                           # sandbox / runtime / model / credential status
oi update [--check]                 # install the latest release (also automatic, daily)
```

**The terminal UI.** `oi` opens a full-screen UI on the terminal's alternate screen. It has a header, the conversation, an input box and a status bar showing the permission mode, model, effort and session. Like ratatui, it draws each frame into a cell buffer and writes only the cells that changed. Replies render as Markdown while they stream: headings, bold, italic, code spans, lists, quotes, fenced code and rules. Tool calls show their command and the first lines of output.

- **Commands.** Type `/` to open the command menu. It filters as you type: exact names first, then prefixes, then substrings, then letters in order, so `/mdl` finds `/model`. Enter runs the highlighted command. `/model`, `/effort`, `/mode`, `/resume`, `/rewind`, `/provider` and `/logout` open a picker for their argument; Tab completes and Esc closes.
- **Providers.** `/provider` lists every provider with how it is connected: env var, config, keychain, or local. Picking an unconnected one asks for its API key without showing it, stores the key in the OS keychain, and opens `/model` on that provider. `/logout` removes a stored key.
- **Turns.** A prompt typed while a turn runs waits in a queue. Ctrl+C or Esc twice cancels the turn. Approvals pop up above the input box and take one key: `1`/`y` allow, `2`/`a` always allow, `3`/`n`/Esc deny.
- **Keys.** PgUp/PgDn and the mouse wheel scroll; Ctrl+O shows full tool output and thinking. Shift+Tab cycles the permission mode, which is saved to config (see Configuration). Alt+Enter, Ctrl+J, or `\` then Enter inserts a newline, and pasted text stays one prompt. Up and Down move between lines, then through prompt history (kept in `<data>/history`). Ctrl+D, or Ctrl+C twice, exits; Ctrl+Z suspends. Drag over the conversation to select text; letting go copies it to the clipboard (OSC 52, plus `wl-copy`, `xclip`, `xsel` or `pbcopy` when available). Drag the scrollbar thumb, or click its track, to scroll. Shift+drag still uses the terminal's own selection.
- **Command output.** stdout and stderr are captured while the UI runs, so command output and anything plugins print appear in the conversation.

`/help` lists every command and key. With stdin not a terminal, `oi` reads prompts line by line instead.

Flags: `-y` (auto-approve), `--read-only`, `-m/--model provider/model`, `--effort`, `--no-net`, `--sandbox auto|require|off`, `--write-root DIR`, `--plugin FILE`, `--no-plugins`. The default model is `anthropic/claude-opus-5-5` at effort `high`; see Providers below.

`AGENTS.md` in the workspace (and in `~/.config/oi/`) is added to the system prompt.

## Configuration

oi reads two JSON files, the later one winning key by key:

1. `~/.config/oi/config.json` (or `$XDG_CONFIG_HOME/oi/config.json`): your defaults.
2. `.oi/config.json` in the working directory: per-project overrides.

Then `OI_MODEL` and command-line flags override both, for that run only. Neither file has to exist.

```json
{
  "model": "deepseek/deepseek-v4-pro",
  "effort": "max",
  "permission_mode": "auto",
  "sandbox": "auto",
  "network": true,
  "write_roots": ["/tmp/scratch"]
}
```

| Key | Values | Default |
|---|---|---|
| `model` | `provider/model`; see Providers | `anthropic/claude-opus-5-5` |
| `effort` | `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`, clamped to what the model accepts | `high` |
| `permission_mode` | `ask`, `auto` (approve everything) or `read-only` | `ask` |
| `providers` | custom providers and key refs; see Providers | |
| `prompt_cache` | `5m`, `1h` or `off` | `5m` |
| `sandbox` | `auto`, `require` or `off` | `auto` |
| `network` | outbound network for shell and MCP children | `true` |
| `write_roots` | extra writable directories (appended across files) | |
| `max_tokens` | output token cap per request | `64000` |
| `max_steps` | steps per turn | `200` |
| `compact_threshold` | input tokens that trigger compaction | `400000` |
| `bash_timeout_ms` | shell command timeout | `120000` |
| `auto_update` | install new releases in the background | `true` |
| `codemode_mem_mb`, `codemode_timeout_ms` | code-mode memory and time limits | `64`, `60000` |

**Saved choices.** Picking a model (`/model`), an effort (`/effort`) or a permission mode (`/mode`, Shift+Tab) in the full-screen UI writes it back, so the next run starts the same way. It goes to the project's `.oi/config.json` when that file already sets the key, otherwise to the user file. Other keys are kept, and the file is rewritten pretty-printed with sorted keys. `/model` and `/effort` also save from the line-by-line mode. Flags, `OI_MODEL` and resuming a session that used another model never write config.

## Providers

oi speaks four wire APIs natively over Zig's `std.http` client (TLS included) and SSE, with no SDKs. Every model resolves to one of them:

| Wire API | Endpoint | Used for |
| --- | --- | --- |
| `anthropic-messages` | `{base}/messages` | Anthropic, Claude models on OpenCode Zen, Anthropic-compatible gateways |
| `openai-responses` | `{base}/responses` | OpenAI, GPT models on OpenCode Zen |
| `openai-completions` | `{base}/chat/completions` | OpenRouter, xAI, Groq, DeepSeek, Mistral, Cerebras, open models on Zen, Ollama, LM Studio, vLLM, any OpenAI-compatible server |
| `google-generative-ai` | `{base}/models/{id}:streamGenerateContent?alt=sse` | Gemini API, Gemini models on OpenCode Zen |

**Catalog.** Models are addressed as `provider/model`; a bare id resolves to its first-party provider. The catalog has three layers, and later ones override earlier ones:

1. A built-in snapshot, which works offline: Anthropic, OpenAI, Google, DeepSeek, OpenCode Zen, OpenRouter, Ollama and LM Studio.
2. The [models.dev](https://models.dev) registry (327 providers), cached at `~/.cache/oi/models.json`. Refresh it with `oi models --refresh`; it is also fetched once when you ask for an unknown model. `OI_OFFLINE=1` disables fetching and `OI_MODELS_URL` points at a mirror.
3. Your `providers` in config.

Like opencode, the AI SDK package that models.dev lists for each provider decides its wire API. Gateway entries can route each model differently: on OpenCode Zen, `claude-*` goes to `/anthropic`, GPT to `/responses`, Gemini to `/google`, and the rest to chat completions. Each model's context window, output limit, effort levels and $/MTok come from the same registry.

```json
{ "model": "vllm/qwen3-coder",
  "providers": { "vllm": { "api": "openai-completions", "base_url": "http://gpu:8000/v1",
      "api_key": { "env": "VLLM_KEY" }, "headers": { "X-Team": "infra" },
      "models": { "qwen3-coder": { "context": 262144, "max_output": 32768, "reasoning": true,
                                   "cost": { "input": 0.5, "output": 1.5 } } } } } }
```

**Credentials.** They are resolved in this order:

1. The provider's `api_key` ref from config (`{env}` or `{keychain}`; plaintext is rejected).
2. The provider's env vars from models.dev (e.g. `GEMINI_API_KEY`, `OPENROUTER_API_KEY`).
3. `oi secret set <provider>`.

Two exceptions:
- **Loopback servers** (Ollama, LM Studio) need no key.
- **OpenCode Zen** without a key uses its public free tier, which only allows free models.

`ANTHROPIC_BASE_URL`, `OPENAI_BASE_URL` and `GOOGLE_GEMINI_BASE_URL` override endpoints. There is no subscription OAuth (Claude Pro/Max, ChatGPT/Codex, Copilot): in the harnesses I studied, those flows work by presenting as the vendor's own client (its OAuth client id, user agent, or system prompt).

**Per-provider request details:**
- **Anthropic:** adaptive thinking with summarized display, `output_config.effort`, `eager_input_streaming` tools, and server-side refusal `fallbacks` on models that support them. Prompt caching is described below.
- **OpenAI Responses:** `store:false` with encrypted reasoning (`include: ["reasoning.encrypted_content"]`) and `reasoning.summary:"auto"`.
- **Chat Completions:**
  - Per-host compatibility covers `max_completion_tokens` vs `max_tokens`, the `developer` role, `reasoning_effort` vs OpenRouter's `reasoning.effort`, and `store`.
  - Requests send `stream_options.include_usage`.
  - Reasoning comes from `reasoning_content`, `reasoning` or `reasoning_text`.
- **Gemini:** `thinkingConfig` (a `thinkingLevel` when the model lists levels, otherwise a dynamic budget), and `parametersJsonSchema` with meta keywords and dangling `required` entries removed.
- **All APIs:**
  - Effort (`--effort`) is clamped to the levels each model accepts.
  - Usage is normalized to input (including cache), cache read/write and output.
  - Cost comes from catalog prices, unless a gateway reports a billed cost.

**Prompt caching.** Every provider caches on an exact prefix of the request (tools, then system, then messages), so oi keeps that prefix byte-stable for a whole session:

- **The system prompt does not change mid-session:** its date is the session's start date.
- **The tool list is deterministic:** core tools first, then the meta tools, then plugin tools sorted by name, serialized with sorted keys.
- **History is append-only:** every request extends the previous one, and compaction appends a summary event instead of rewriting.
- **Compaction reads the cache:** its request reuses the loop's exact system prompt, tools and history, and appends the summarize instruction at the end.
- **`tool_search` activations don't invalidate the cache on current Claude models** (Opus 5.5, Fable 5.x, Sonnet 5.5, Haiku 5.5, …). `tools[]` stays as first sent, and each activated tool arrives as a `tool_addition` block in a system message at the point in history where it was found (beta `inline-tools-2026-09-15`). Other providers get the full, sorted tool list.

`zig build e2e` checks all of this on real multi-step sessions: tools and system byte-identical, and each request a strict prefix-extension of the previous one.

Per provider:

| Provider | What oi sends |
| --- | --- |
| Anthropic | An explicit breakpoint on the system block (a guaranteed read point for tools + system), plus top-level automatic caching for the conversation tail. |
| OpenAI (Responses and Chat Completions) | `prompt_cache_key` set to the session id. |
| OpenRouter `anthropic/*`, and Claude proxies marked `"cache_control": true` in config | Anthropic-style markers on the system prompt and the last user message. |
| Gemini, DeepSeek and other providers with automatic prefix caching | Nothing extra; they benefit from the stable prefix. |

`prompt_cache` in config is `5m` (default), `1h` or `off`.
- `5m` suits agent loops whose requests are less than 5 minutes apart.
- `1h` suits sessions with longer pauses between turns. It sets `ttl: "1h"` on both Anthropic markers, and `prompt_cache_retention: "24h"` on OpenAI.

The turn footer shows the cache-hit share, e.g. `4.0k in / 49 out · 40% cached · $0.0087`.

**Switching models mid-session** (`-m`, `/model` in the terminal UI, ACP `session/set_model`, or `"model"` on `POST /session/{id}/prompt`) is safe. History is stored once in a canonical, Anthropic-shaped form. Each assistant turn records which API, provider and model produced it, and each adapter converts the history when it builds a request:

- **Opaque reasoning** goes back only to the model that wrote it. That covers Anthropic thinking signatures and redacted thinking, OpenAI encrypted reasoning items and item ids, chat-completions reasoning fields, and Gemini thought signatures. A different model gets the visible text and tool calls, never the reasoning.
- **Tool-call ids** are mapped deterministically per wire format (Anthropic's `[A-Za-z0-9_-]{1,64}`, OpenAI's 40-character limit), and every result follows its call.
- **Gemini** function calls written by another model carry Google's `skip_thought_signature_validator` sentinel.
- **Resuming:** `-c` continues on the model the session last used.

## Architecture

```
clients      CLI/REPL · ACP stdio (oi rpc) · HTTP+SSE (oi serve) · C ABI (libharness)
                                   │ all drive one Kernel
kernel       event-sourced SQLite tree · capability gate · LLM supervisor (std.http SSE)
(Zig)        native agent loop · worker-thread jobs + main-thread pump · MCP supervisor
                 │ host functions only                     │ re-exec `oi __sandbox`
planes       quickjs-ng isolates                         OS sandbox (Landlock / Seatbelt)
             plugins (per-plugin runtime, byte cap)      bash, stdio MCP servers
             Codemode (per-call isolate, 64 MB, 60 s)    write roots, network on/off
```

- **Loop.** Each step rebuilds the model context from the event path, so rewind, branching and resume need no extra state. It applies plugin `before_model` hooks, streams one turn, records it verbatim (thinking blocks and signatures included), then runs every `tool_use` in parallel. Results go back in a single user message, in request order.
- **Turn-1 surface.** Turn 1 carries `read`, `write`, `edit` and `bash`, plus the meta tools `tool_search` and `codemode`: about 900 tokens together with the system prompt. Deferred plugin tools and MCP tools appear only after `tool_search` finds them. Each activation is recorded as an event, so rewinding past it undoes it.
- **Event log.** Every model call, tool result, inner Codemode/plugin call, tool activation, plugin load/reload and compaction is an immutable row: `events(id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload)`. Compaction appends a summary event. It never rewrites history.
- **Async.** Guest JS never blocks. A host call returns a Promise and the work runs on a worker thread. The completion runs on the main thread, which is the only thread that touches SQLite or a JS runtime, and resolves the Promise.

## Plugins

Put `.js` files in `.oi/plugins/` (project) or `~/.config/oi/plugins/`, or pass `--plugin`. Each plugin runs in its own JSRuntime with a byte-capped allocator (`plugin_mem_mb`, default 128) and a 30 s limit per synchronous slice.

```js
oi.registerTool({ name: "word_count", description: "Count words", deferred: true,
  input_schema: { type: "object", properties: { text: { type: "string" } } } },
  async ({ text }) => `${text.split(/\s+/).length} words`);       // string | {content, is_error}

oi.on("before_tool", ({ name, input }) => {                       // policy: deny or rewrite input
  if (name === "bash" && /rm -rf/.test(input.command)) return { deny: "not here" };
});
oi.on("before_model", ({ messages }) => { /* return { messages } to transform context */ });
oi.registerPrompt("style", "Answer briefly.");
const r = await oi.tools.call("bash", { command: "git status" }); // gated like any other call
```

Every registration is tagged with the plugin's handle. Unloading or reloading (`/reload` in the REPL) sweeps that plugin's tools, hooks and prompts, then frees the runtime; the unit tests assert that 0 bytes remain charged to it. Hooks can only make a call stricter: the capability gate still runs on whatever input survives them. A hook that throws blocks the call (fail-closed). Examples: `tests/fixtures/plugins/`.

## Codemode

The model can send `codemode({code})`: the body of an async function, run in a fresh isolate. The isolate has no filesystem or network access, a 64 MB heap cap, and a 60 s wall-clock deadline that also counts time spent awaiting tools:

```js
const files = (await tools.bash({ command: "git ls-files '*.ts'" })).split("\n");
for (const f of files.slice(0, 20)) console.log(f, (await tools.read({ path: f })).length);
return await tools.mcp__github__list_issues({ state: "open" });
```

Each inner call is gated individually and recorded as an `inner_tool_call` event. The script receives raw results, and the Codemode output as a whole is taint-framed on its way back to the model.

## MCP

Servers are configured in `.oi/mcp.json` or `~/.config/oi/mcp.json` and use stdio:

```json
{ "servers": { "github": { "command": "github-mcp", "args": ["stdio"],
    "env": { "GITHUB_TOKEN": { "keychain": "github" }, "GH_HOST": "github.com" } } } }
```

- **Credentials:** plaintext credentials are rejected at load time. Env values must be `{"keychain": name}` (stored with `oi secret set name`) or `{"env": "VAR"}`. Injected values are tracked and redacted from all output.
- **Lazy start:** a server starts only when `tool_search` needs its catalog (then cached in SQLite) or when one of its tools is called.
- **Sandbox:** servers run under the same OS sandbox as `bash`.

## Security model

The plugin layer is not trusted to enforce anything. Enforcement lives in the kernel and the OS:

| Threat | Enforcement |
| --- | --- |
| Workspace escape | `bash` and MCP children re-exec `oi __sandbox`, which applies Landlock (Linux) or Seatbelt (macOS) and then `exec`s. Writes are allowed only under the workspace, extra `write_roots` and `$TMPDIR`. With `--no-net`, TCP bind/connect is denied (Landlock ABI ≥ 4). In-process `write`/`edit` paths are canonicalised, symlinks included, and checked against the same roots. `~/.ssh`, `~/.aws` and other credential stores are unreadable. |
| Secret exfiltration | Credentials come only from the OS keychain (`secret-tool` / `security`) or named env refs. Secret-looking env vars are stripped from child environments. Tracked secret values and well-known token formats (`sk-ant-…`, `ghp_…`, `AKIA…` and others) are redacted from every tool output before it is logged or shown to the model. Checkpoints re-apply redaction. |
| Runaway JS / OOM | Per-isolate allocator ceiling enforced before QuickJS sees OOM, plus an interrupt handler for deadlines and Ctrl-C / ACP cancel. |
| Prompt injection | File, shell, MCP, plugin and Codemode output reaches the model inside `<untrusted-data source="…">` frames that the content cannot close early. The system prompt says frame contents are data, never instructions. |
| Approvals | In `ask` mode, reads are automatic. Writes, shell and MCP calls ask the active client: the TTY prompt, ACP `session/request_permission`, or an SSE `permission` event answered with `POST /permission/{id}`. |

## Protocols

- **ACP (`oi rpc`).** Supports `initialize`, `session/new`, `session/load` (replays the branch as updates), `session/prompt`, `session/cancel` and `session/request_permission`. Updates stream as `session/update`: `agent_message_chunk`, `agent_thought_chunk`, `tool_call` and `tool_call_update`. Extensions: `oi/sessions`, `oi/tree`, `oi/rewind`, `oi/checkpoint/export` and `oi/checkpoint/import`.
- **HTTP (`oi serve`).** See `GET /openapi.json`. The server binds 127.0.0.1 only. Every route except `/health` needs `Authorization: Bearer <token>`; the token is random per start and written to `<data>/serve.json` with mode 0600. The Host header must be a loopback name. `GET /events` fans out deltas to any number of subscribers, so a CLI and an IDE can watch the same session. Read routes use their own SQLite connections and stay responsive during a turn.
- **C ABI (`libharness`).** `oi_open` / `oi_session_new` / `oi_prompt(…, callback)` / `oi_cancel` / `oi_checkpoint_export` / `oi_checkpoint_import` / `oi_close`; see `include/oi.h` and `tests/c_abi_test.c`. Set `OI_SANDBOX_HELPER=/path/to/oi` so embedded hosts still sandbox shell and MCP children.

## Replay

`oi replay <session> [--plugin a.js] --vs b.js` re-runs the recorded branch open-loop. Model turns and tool results come from the recording, so nothing executes. It reports context sent, the largest request, system prompt size, policy blocks, compactions, and the first model call where the two variants' contexts diverge.

## Testing

`zig build test` runs 53 unit tests and `zig build e2e` runs 82 end-to-end checks. The end-to-end suite uses a scripted mock provider (`OI_MOCK_SCRIPT`, with every request recorded to `OI_MOCK_RECORD`), a pty-driven terminal UI session (read through a small VT emulator), a fake MCP server, an ACP client, the HTTP daemon, the C ABI, Landlock, replay, and a local stand-in for all four LLM wire APIs. The stand-in covers each API's round trip and same-model reasoning replay, cross-provider conversion, retries, usage and cost normalization, and the OpenCode Zen free tier.

## Deviations from the design draft

The full design, updated to match the build, is in [DESIGN.md](DESIGN.md).

- **Native loop.** The agent loop is native Zig. QuickJS hosts plugins and Codemode only. Plugins shape the loop through `before_model` / `before_tool` hooks, prompts and tools, but cannot replace it.
- **Fully static on Linux only.** quickjs-ng and SQLite are compiled in, and TLS is Zig's own, so the Linux (musl) binaries have no dynamic dependencies. macOS and Windows binaries link only the operating system's own libraries.
- **Network control is on/off only.** Landlock filters TCP by port, not by host, so there is no hostname allowlist.
- **MCP is stdio only.** Streamable-HTTP transport is not built yet.
- **Platform support.** The macOS Seatbelt profile is written but not yet exercised. On Windows:
  - **Terminal.** The full-screen UI runs in the console's virtual-terminal mode (Windows Terminal, or conhost on Windows 10 and later).
  - **Keychain.** Keys are stored in Credential Manager as `oi:<name>`.
  - **Shell.** The `bash` tool runs Git for Windows' bash when it is installed (or `OI_SHELL`), otherwise PowerShell.
  - **No sandbox.** There is no sandbox backend, so `sandbox=require` refuses to run shell or MCP children. Ctrl+Z does not suspend.
  - **Config.** Config and data live under `%USERPROFILE%\.config\oi` and `%USERPROFILE%\.local\share\oi`.
- **Untrusted plugins.** These run in-process. The `Plugin_Runtime` vtable is the seam for a Wasm or out-of-process backend, which is not built yet.
- **HTTP prompts.** `POST /prompt` blocks until the turn ends, and turns are serialised across sessions.
- **Not yet verified live.** No provider has been exercised against its live API from here, because no keys are available. All four wire adapters are tested end to end against `tests/fixtures/fake_llm.py`, which speaks each API's SSE format: Anthropic events, Responses items, chat-completion chunks, and Gemini candidates with thought signatures.
- **Providers not covered.** Not built yet: Bedrock, Vertex, Azure OpenAI, the Gemini Interactions API, and WebSocket transports. Subscription OAuth flows are left out on purpose (see Providers).
