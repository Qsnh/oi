# Codemode

With `codemode`, the model runs a JavaScript snippet that chains tool calls, instead of making one call per step:

```js
const files = (await tools.bash({ command: "git ls-files '*.ts'" })).split("\n");
for (const f of files.slice(0, 20)) console.log(f, (await tools.read({ path: f })).length);
return await tools.mcp__github__list_issues({ state: "open" });
```

- Each script runs in a fresh isolate with no filesystem or network access of its own.
- Every tool call inside it is approved and recorded like a normal call.
- Limits: 64 MB of memory and 60 s in total (`codemode_mem_mb`, `codemode_timeout_ms`).
