# Hooks

Hooks run shell commands, or [plugin](plugins.md) handlers, at points in the agent loop:

```json
{ "hooks": {
    "after_tool": [{ "matcher": "write|edit", "command": "zig fmt \"$OI_FILE\"" }],
    "stop":       [{ "command": "zig build test >/dev/null 2>&1 || { echo 'the tests fail: fix them' >&2; exit 2; }", "timeout_ms": 300000 }],
    "notification": [{ "command": "notify-send oi \"$OI_MESSAGE\"" }] } }
```

| Event | When | Can answer |
| --- | --- | --- |
| `session_start` | a session's first turn | `context` |
| `user_prompt` | before the model sees a message | `block`, `context` |
| `before_tool` | before a tool call is approved | `deny`, `input` (rewritten) |
| `after_tool` | after a tool runs | `content` (replace), `append` |
| `stop` | the agent is about to finish | `continue` (keep working, up to 8 times per turn) |
| `notification` | an approval is waiting, or a turn ended | nothing |

`matcher` is a regex matched against the tool name.

## Input and output

A hook gets the event as JSON on stdin, plus `OI_HOOK_EVENT`, `OI_SESSION_ID`, `OI_TOOL_NAME`, `OI_FILE` and `OI_MESSAGE`.

- **Exit `0`:** a JSON object on stdout is the answer. For `session_start` and `user_prompt`, plain text becomes `context`.
- **Exit `2`:** stderr is the message. It denies the tool, blocks the prompt, appends to the tool result, or sends the agent back to work.
- **Any other exit:** reported and ignored.

Hooks run in the sandbox and time out after `timeout_ms` (default 60 s).

## Trust

Hooks in your own config run as written. Hooks from a repository's `.oi/config.json` ask for approval first, unless one of your own `hook(<command>)` rules allows them or you chose `auto` mode yourself (in your own config, with `-y`, or in the UI); the default `auto` mode doesn't count. The repository's own rules and `permission_mode` can't approve them.
