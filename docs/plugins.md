# Plugins

Plugins are JavaScript files in `.oi/plugins/` or `~/.config/oi/plugins/`, or passed with `--plugin`. They can add tools, hooks, prompts, commands and agent profiles:

```js
oi.registerTool({ name: "word_count", description: "Count words", deferred: true,
  input_schema: { type: "object", properties: { text: { type: "string" } } } },
  async ({ text }) => `${text.split(/\s+/).length} words`);       // string | {content, is_error}

oi.on("before_tool", ({ name, input }) => {                       // deny or rewrite a call
  if (name === "bash" && /rm -rf/.test(input.command)) return { deny: "not here" };
});
oi.on("before_model", ({ messages }) => { /* return { messages } to transform context */ });
oi.on("after_tool", ({ name, content }) => name === "bash" ? { append: "remember to run the tests" } : undefined);
oi.registerPrompt("style", "Answer briefly.");
oi.registerCommand({ name: "fix-issue", argument_hint: "<number>", prompt: "Fix GitHub issue #$1 and add a test." });
const r = await oi.tools.call("bash", { command: "git status" }); // approved like any other call
```

- **Hooks:** the [hook events](hooks.md) plus `before_model`. Plugin hooks run before shell hooks.
- **Safety:** hooks can only make a call stricter, and a hook that throws blocks the call. Each plugin runs in its own runtime, capped at `plugin_mem_mb` (default 128).
- **Reloading:** `/reload` unloads each plugin and everything it registered, then loads it again.

More examples are in `tests/fixtures/plugins/`.

## Replay

Test a plugin change against a real session without running anything:

```sh
oi replay <session> --plugin a.js --vs b.js
```

oi feeds the recorded model replies and tool results through both plugin sets and reports how the context differs: size, policy blocks, compactions and where the two first diverge. `--deep` replays sub-agents too.
