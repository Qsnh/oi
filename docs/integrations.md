# Integrations

oi can be driven by other programs in three ways. All of them share sessions, approvals and sub-agents with the terminal UI.

## ACP (`oi rpc`)

`oi rpc` speaks [ACP v2](https://agentclientprotocol.com/protocol/v2/overview) (schema `v2.0.0-beta.4`) over stdio, for editors and other clients. v1 clients are refused.

- **Methods:** `initialize`, `session/new`, `session/list`, `session/resume`, `session/close`, `session/prompt`, `session/cancel`, `session/set_config_option` (`model`, `mode`, `effort`) and `$/cancel_request`.
- **Extensions:** `_oi/tree`, `_oi/rewind`, `_oi/models`, `_oi/checkpoint/export` and `_oi/checkpoint/import`.
- **Prompts** accept text, images and resources. Slash commands are advertised as `availableCommands`.
- **Approvals** arrive as `session/request_permission`, with the diff for file changes.
- **Sub-agents** are ACP child sessions, announced with `subagent_update`. A child only accepts `session/cancel`.
- **Titles** arrive as `session_info_update`: the first line of the first message right away, then a short title written by a small model (see `titles` in [Configuration](configuration.md)).

## HTTP (`oi serve`)

`oi serve --port 4096` runs a local HTTP API with server-sent events. The full spec is at `GET /openapi.json`.

- **Auth:** it listens on 127.0.0.1 only. Every route except `/health` needs `Authorization: Bearer <token>`. The token changes each start and is written to `<data>/serve.json`.
- **Prompts:** `POST /session/{id}/prompt` returns `202` and runs the turn in the background. Pass `"wait": true` to get the result instead. Sessions run in parallel; a busy session answers `409`.
- **Events:** `GET /events` streams updates to any number of clients, so a terminal and an editor can watch the same session. `?session=` filters to one session and its sub-agents. A `title` event carries a session's new title.
- **Other routes:** `POST /session/{id}/rewind`, `POST /session/{id}/cancel`, `GET /session/{id}/children` and `GET /commands`. Approvals are answered with `POST /permission/{id}`.

## C library (`liboi`)

`zig build lib` builds `liboi` and `oi.h`. Link with `-loi` on Linux and macOS. The main calls are `oi_open`, `oi_session_new`, `oi_prompt` (with an update callback), `oi_cancel`, `oi_set_approval` and `oi_close`. See `include/oi.h` and `tests/c_abi_test.c`.

Set `OI_SANDBOX_HELPER=/path/to/oi` so shell and MCP children are still sandboxed when oi is embedded.
