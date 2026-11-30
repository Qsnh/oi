<img src="assets/icon.svg" width="64" height="64" alt="">

# oi

A coding agent in one native binary. It works with any model, runs shell commands in an OS sandbox, and can rewind any change, files included.

## Install

```sh
curl -fsSL https://github.com/egoist/oi/releases/latest/download/install.sh | sh     # Linux, macOS
```

```powershell
irm https://github.com/egoist/oi/releases/latest/download/install.ps1 | iex           # Windows
```

The binary is checksum-verified and updates itself daily (`oi update` to update now).

## Quick start

```sh
export ANTHROPIC_API_KEY=...    # or any provider's key, or: oi secret set <provider>
oi                              # full-screen terminal UI
oi -p "fix the failing test"    # one-shot; answer on stdout
oi -c                           # continue the latest session in this directory
oi -m openai/gpt-6.2-sol        # any provider/model
```

## Features

- **Any model.** Anthropic, OpenAI, Gemini, DeepSeek, OpenRouter, Ollama, LM Studio, and every provider on [models.dev](https://models.dev). Switch mid-session.
- **Sandboxed shell.** Commands run under Landlock (Linux) or Seatbelt (macOS): writes stay in the workspace, and credential stores are unreadable.
- **Approvals.** File changes show their diff first; permission rules allow, ask or deny ahead of time.
- **Rewind.** Move back to any point in a session and the files follow. The next prompt starts a new branch.
- **Sub-agents.** Delegate tasks to agents that run in parallel, in the background, or in their own git worktree.
- **Extensible.** MCP servers, skills, custom commands, hooks and JavaScript plugins.
- **Embeddable.** ACP over stdio for editors, a local HTTP API, and a C library.

## Documentation

- [Getting started](docs/getting-started.md): install, the terminal UI, scripting
- [Configuration](docs/configuration.md) · [Providers](docs/providers.md) · [Permission rules](docs/permissions.md)
- [Prompts, commands and skills](docs/prompts.md) · [Tools](docs/tools.md) · [Rewind](docs/rewind.md)
- [Sub-agents](docs/subagents.md) · [Codemode](docs/codemode.md) · [MCP](docs/mcp.md) · [Hooks](docs/hooks.md) · [Plugins](docs/plugins.md)
- [Integrations](docs/integrations.md): ACP, HTTP, C ABI
- [Security model](docs/security.md) · [Architecture](docs/architecture.md) · [Platforms and limitations](docs/platforms.md)
- [Development](docs/development.md): building, testing, releases · [Design](DESIGN.md)

## Build

```sh
zig build -Doptimize=small      # needs only Zig 0.17.1 (mise install)
```
