# Platforms and limitations

- **Static binaries.** quickjs-ng and SQLite are compiled in, and TLS is Zig's own, so the Linux (musl) binaries have no dynamic dependencies. macOS and Windows binaries link only the operating system's own libraries.
- **Network control is on/off.** Landlock filters TCP by port, not by host, so there is no hostname allowlist.
- **MCP.** oi declines sampling and elicitation requests, does not open the optional server-initiated GET stream, and has no resource templates or subscriptions. Ctrl+C does not interrupt an MCP request in flight; its timeout does.
- **Rewind.** File changes made by shell commands are not tracked, only those of `write` and `edit`.
- **Images.** Images are sent as they are (at most 5 MB and 8000×8000 pixels); oi does not resize them. Clipboard paste needs `wl-paste` (Wayland) or `xclip` (X11) on Linux.
- **macOS.** The Seatbelt profile has not yet run in CI.
- **Windows.**
  - **Terminal.** The full-screen UI runs in the console's virtual-terminal mode (Windows Terminal, or conhost on Windows 10 and later).
  - **Keychain.** Keys are stored in Credential Manager as `oi:<name>`.
  - **Shell.** The `bash` tool runs Git for Windows' bash when it is installed (or `OI_SHELL`), otherwise PowerShell.
  - **No sandbox.** There is no sandbox backend, so `sandbox=require` refuses to run shell or MCP children, and the `explore` agent gets no shell. Ctrl+Z does not suspend.
  - **Config.** Config and data live under `%USERPROFILE%\.config\oi` and `%USERPROFILE%\.local\share\oi`.
- **Plugins run in-process.** The `PluginRuntime` vtable is the seam for a Wasm or out-of-process backend for untrusted plugins.
- **Sub-agents start from the agent loop only.** Codemode scripts and plugins cannot call the `agent` tool.
- **ACP v2 is a Preview.** oi follows schema `v2.0.0-beta.4` and refuses v1 clients; the spec can still change between beta releases.
- **Live provider APIs.** The four wire adapters are tested end to end against `tests/fixtures/fake_llm.py`, which speaks each API's SSE format (Anthropic events, Responses items, chat-completion chunks, and Gemini candidates with thought signatures), not against the providers' live endpoints.
- **Providers not covered.** Bedrock, Vertex, Azure OpenAI, the Gemini Interactions API, and WebSocket transports. Subscription OAuth flows are left out on purpose (see [Providers](providers.md)).
