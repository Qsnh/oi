# Providers

Models are named `provider/model`, such as `anthropic/claude-opus-5-5` or `openai/gpt-6.2-sol`. A bare model id resolves to its first-party provider. Run `oi models [query]` to search the catalog.

Anthropic, OpenAI, Google, DeepSeek, OpenCode Zen, OpenRouter, Ollama and LM Studio are built in and work offline. Every other provider on [models.dev](https://models.dev) works too: oi fetches the registry when needed and caches it. `oi models --refresh` updates the cache, and `OI_OFFLINE=1` turns fetching off.

## API keys

Run `/provider` in the UI, or `oi secret set <provider>`. The key is stored in your OS keychain.

oi also reads each provider's usual environment variable, such as `GEMINI_API_KEY`. A key set in config wins over the environment, which wins over the keychain.

- Ollama and LM Studio on localhost need no key.
- OpenCode Zen without a key uses its free tier, which only allows free models.
- Subscription logins (Claude Pro/Max, ChatGPT, Copilot) are not supported.

## Custom providers

Add any OpenAI-, Anthropic- or Gemini-compatible server under `providers` in config:

```json
{ "model": "vllm/qwen3-coder",
  "providers": { "vllm": { "api": "openai-completions", "base_url": "http://gpu:8000/v1",
      "api_key": { "env": "VLLM_KEY" }, "headers": { "X-Team": "infra" },
      "models": { "qwen3-coder": { "context": 262144, "max_output": 32768, "reasoning": true,
                                   "cost": { "input": 0.5, "output": 1.5 } } } } } }
```

- `api` is `anthropic-messages`, `openai-responses`, `openai-completions` or `google-generative-ai`.
- `api_key` is `{"env": "VAR"}` or `{"keychain": "name"}`. Plaintext keys are rejected.
- `"cache_control": true` turns on prompt caching for a Claude proxy.

`ANTHROPIC_BASE_URL`, `OPENAI_BASE_URL` and `GOOGLE_GEMINI_BASE_URL` override the built-in endpoints.

## Switching models

Switch any time with `/model` or `-m`, even mid-session. History carries over; one model's hidden reasoning is never sent to another. `oi -c` resumes on the model the session last used.

Effort (`/effort`, `--effort`) is clamped to the levels each model supports.

## Prompt caching

oi keeps the start of every request identical for the whole session, so each provider can cache it. The turn footer shows how much was cached:

```
4.0k in / 49 out · 40% cached · $0.0087
```

Set `prompt_cache` to `5m` (default), `1h` for sessions with long pauses between turns, or `off`.
