# Permission rules

Rules under `permissions` in config allow, ask or deny tool calls ahead of time:

```json
{ "permissions": {
    "allow": ["bash(git status *)", "bash(zig build *)", "edit(src/**)", "web_fetch(domain:docs.rs)", "mcp__github__*"],
    "ask":   ["bash(git push *)"],
    "deny":  ["read(.env)", "bash(rm -rf *)", "web_search"] } }
```

A rule is `tool` or `tool(pattern)`. The tool name may use `*`.

- **Shell:** `bash(git status *)` matches the command; it also matches plain `git status`. Chained commands (`&&`, `||`, `;`, `|`) are allowed only if every part is, and denied if any part is. Commands with `$(...)`, backticks or `<(...)` are never auto-allowed.
- **Files:** `read(...)`, `write(...)` and `edit(...)` take path globs. `edit` covers `write`; `read` covers `grep` and `glob`.
- **Web:** `web_fetch(domain:host)` matches the host and its subdomains.

Deny beats ask, and ask beats allow. Rules never loosen `read-only` mode, the write roots or the sandbox.

**"Always allow"** in an approval prompt saves a rule for this project: the program and subcommand for shell commands, the directory for file tools, the host for `web_fetch`. It isn't offered for commands that a prefix rule can't safely cover, such as redirects to files, `python -c`, `sudo` or `xargs`.
