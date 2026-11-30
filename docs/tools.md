# Tools

| Tool | What it does |
| --- | --- |
| `read` | read a text file, a directory listing, or an image |
| `write`, `edit` | create or overwrite a file; replace an exact string. Both can be [rewound](rewind.md) |
| `bash` | run a command (in the sandbox when it's on; `write_paths` names other directories it writes to); `run_in_background` for dev servers and watchers |
| `bash_output`, `bash_kill` | read a background shell's output; stop it |
| `grep` | regex search over file contents, respecting `.gitignore` |
| `glob` | find files by glob, newest first, respecting `.gitignore` |
| `web_fetch` | fetch a URL as Markdown, text or an image |
| `web_search` | search the web |
| `agent` | start a [sub-agent](subagents.md) |
| `tool_search`, `codemode` | find more tools; run a script that chains tool calls (see [Codemode](codemode.md)) |

`grep` and `glob` are built in, so they work the same everywhere without `rg`. They skip `.git` and credential stores.

## Web

`web_fetch` and `web_search` are off with `network: false` or `--no-net`. `web_fetch` refuses local and private addresses unless a `web_fetch(domain:...)` rule allows the host.

`web_search` uses the `web_search` backend from config, otherwise the first of `BRAVE_API_KEY`, `TAVILY_API_KEY` or `EXA_API_KEY` that is set, otherwise DuckDuckGo.
