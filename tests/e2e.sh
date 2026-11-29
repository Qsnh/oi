#!/usr/bin/env bash
# End-to-end tests for ./oi. Everything runs against the scripted mock
# provider in a throwaway directory: no network, no API key, no writes
# outside $T (the sandbox tests verify that, too).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OI="${1:-${OI:-$ROOT/zig-out/bin/oi}}"
[ -x "$OI" ] && OI="$(cd "$(dirname "$OI")" && pwd)/$(basename "$OI")" # tests cd around
T=$(mktemp -d "${TMPDIR:-/tmp}/oi-e2e.XXXXXX")
trap 'rm -rf "$T"' EXIT
export XDG_DATA_HOME="$T/data" XDG_CONFIG_HOME="$T/config" XDG_CACHE_HOME="$T/cache" OI_DB="$T/oi.db" OI_OFFLINE=1
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | head -20 | sed 's/^/      /'; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }
mock() { cat > "$T/$1.jsonl"; }
run() { (cd "$1" && shift && OI_MOCK_SCRIPT="$T/$SCRIPT.jsonl" OI_MOCK_RECORD="$T/$SCRIPT.rec" timeout 60 "$OI" "$@"); }

[ -x "$OI" ] || { echo "build oi first (zig build)"; exit 1; }

# ---------------------------------------------------------------------------
section "M1 · native loop, gate, taint, redaction"
W="$T/w1"; mkdir -p "$W"
mock s1 <<'EOF'
{"text":"Creating.","tool":"write","input":{"path":"hello.txt","content":"hello\nline two\n"}}
{"tools":[{"name":"read","input":{"path":"hello.txt"}},{"name":"bash","input":{"command":"echo token=$E2E_SECRET_TOKEN; echo leak sk-ant-api03-abcdefghijklmnop; echo x > $HOME/oi-e2e-escape || echo home-blocked"}},{"name":"edit","input":{"path":"hello.txt","old_string":"line two","new_string":"line 2"}}]}
{"tool":"write","input":{"path":"/etc/oi-e2e","content":"x"}}
{"tool":"read","input":{"path":"~/.ssh/id_ed25519"}}
{"text":"Done."}
EOF
SCRIPT=s1; out=$(E2E_SECRET_TOKEN=supersecret-e2e-value run "$W" -y -p "make hello" 2>&1); rc=$?
check "turn completes (exit 0)" '[ $rc -eq 0 ]' "$out"
check "write + edit applied" '[ "$(cat "$W/hello.txt")" = "$(printf "hello\nline 2")" ]'
check "write outside workspace denied" 'grep -q "outside the workspace write roots" <<<"$out"'
check "credential store read denied" 'grep -q "blocked by policy (credential store)" <<<"$out"'
check "shell child cannot write \$HOME (Landlock)" '[ ! -e "$HOME/oi-e2e-escape" ] && grep -q home-blocked <<<"$out"'
check "secret env stripped from shell" 'grep -q "token=$" <<<"$out" || grep -q "token=\[" <<<"$out"'
python3 - "$T/s1.rec" <<'EOF' && ok "token pattern redacted from tool output" || bad "token pattern redacted from tool output"
import json,sys
m=json.loads(open(sys.argv[1]).read().splitlines()[2])["messages"][-1]
bash=[b["content"] for b in m["content"] if "leak" in b["content"]][0]
assert "[REDACTED:sk-ant]" in bash and "sk-ant-api03" not in bash, bash
EOF
check "tool output taint-framed" 'grep -q "untrusted-data source=" "$T/s1.rec"'
python3 - "$T/s1.rec" <<'EOF' && ok "parallel results returned in one user message" || bad "parallel results returned in one user message"
import json,sys
lines=open(sys.argv[1]).read().splitlines()
m=json.loads(lines[2])["messages"][-1]
assert m["role"]=="user" and [b["type"] for b in m["content"]]==["tool_result"]*3, m
EOF
python3 - "$T/s1.rec" <<'EOF' && ok "request shape (model, adaptive thinking, eager tools, cache)" || bad "request shape"
import json,sys
r=json.loads(open(sys.argv[1]).readline())
assert r["model"]=="claude-opus-5-5" and r["stream"] is True
assert r["thinking"]["type"]=="adaptive" and r["output_config"]["effort"]=="high"
assert r["cache_control"]=={"type":"ephemeral"} and r["fallbacks"]=="default"
assert all(t.get("eager_input_streaming") for t in r["tools"])
assert [t["name"] for t in r["tools"]]==["read","write","edit","bash","agent","tool_search","codemode"]
assert len(json.dumps(r["tools"]))+len(r["system"][0]["text"]) < 4800, "turn-1 surface over ~1.2k tokens"
agent=[t for t in r["tools"] if t["name"]=="agent"][0]
assert len(json.dumps(agent)) < 1400, "agent tool over ~350 tokens"
EOF

section "Providers · four wire APIs against a local stand-in"
WA="$T/wa"; mkdir -p "$WA/.oi"; echo hello > "$WA/data.txt"
APORT=$((40000 + RANDOM % 20000))
python3 -I "$ROOT/tests/fixtures/fake_llm.py" $APORT "$T/fake.log" 2>/dev/null & FAKE=$!
for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$APORT/" 2>/dev/null && break; sleep 0.1; done
cat > "$WA/.oi/config.json" <<EOF
{"providers": {
 "fr": {"api":"openai-responses","base_url":"http://127.0.0.1:$APORT/v1","api_key":{"env":"FAKE_KEY"},"models":{"gpt-x":{"reasoning":true,"cost":{"input":1,"output":8}}}},
 "fc": {"api":"openai-completions","base_url":"http://127.0.0.1:$APORT/v1","api_key":{"env":"FAKE_KEY"},"models":{"chat-x":{"reasoning":true}}},
 "fg": {"api":"google-generative-ai","base_url":"http://127.0.0.1:$APORT/v1beta","api_key":{"env":"FAKE_KEY"},"models":{"gem-x":{"reasoning":true}}},
 "opencode": {"base_url":"http://127.0.0.1:$APORT/v1","models":{"free-x":{"cost":{"input":0,"output":0}}}}
}}
EOF
# Anthropic via the SDK-style env override (base URL without /v1)
out=$(cd "$WA" && ANTHROPIC_BASE_URL="http://127.0.0.1:$APORT" ANTHROPIC_API_KEY=sk-test-fake-key-000000 OI_DB="$T/a.db" OI_OFFLINE=1 timeout 60 "$OI" -y -p "what does data.txt say" 2>&1); rc=$?
check "anthropic: streams, runs fragmented tool input, finishes" '[ $rc -eq 0 ] && grep -q "Let me check the file." <<<"$out" && grep -q "The file says hello." <<<"$out"' "$out"
check "anthropic: 429 retried" 'grep -q "retrying model request" <<<"$out" && [ "$(grep -c "/v1/messages" "$T/fake.log")" -eq 3 ]'
check "anthropic: usage summed over the turn, cache share + cost in footer" 'grep -q "4.0k in / 49 out · 40% cached · \$0.0" <<<"$out"' "$out"
for m in fr/gpt-x fc/chat-x fg/gem-x; do
  out=$(cd "$WA" && FAKE_KEY=fk-e2e-123 OI_DB="$T/p.db" OI_OFFLINE=1 timeout 60 "$OI" -y -m $m -p "read data.txt" 2>&1); rc=$?
  check "$m: tool round trip" '[ $rc -eq 0 ] && grep -q "says hello." <<<"$out" && grep -q "● read data.txt" <<<"$out"' "$out"
done
python3 - "$T/fake.log" "$T/a.db" <<'EOF' && ok "same-model replay: signatures, encrypted reasoning, reasoning_content, thought signatures; headers" || bad "same-model replay"
import json, sqlite3, sys
reqs = [json.loads(l) for l in open(sys.argv[1])]
def second(pred):
    return [r for r in reqs if pred(r["path"])][-1]
a = second(lambda p: p.endswith("/messages"))
assert a["headers"]["anthropic-version"] == "2026-10-21" and a["headers"]["x-api-key"].startswith("sk-test"), a["headers"]
th = a["body"]["messages"][1]["content"][0]
assert th == {"type": "thinking", "thinking": "Need to look at the file.", "signature": "c2lnLXRlc3Q="}, th
r = second(lambda p: p.endswith("/responses"))["body"]
assert r["store"] is False and r["include"] == ["reasoning.encrypted_content"] and r["reasoning"]["summary"] == "auto"
items = [i.get("type", i.get("role")) for i in r["input"]]
assert items == ["user", "reasoning", "message", "function_call", "function_call_output"], items
assert r["input"][1]["encrypted_content"] == "ENCRYPTED-REASONING-1"
c = second(lambda p: p.endswith("/chat/completions"))
assert c["headers"]["authorization"] == "Bearer fk-e2e-123"
asst = c["body"]["messages"][2]
assert asst["reasoning_content"] == "Thinking about the file." and asst["tool_calls"][0]["id"] == "call_chat_1", asst
assert c["body"]["stream_options"] == {"include_usage": True}
g = second(lambda p: "GenerateContent" in p)
assert g["headers"]["x-goog-api-key"] == "fk-e2e-123"
parts = g["body"]["contents"][1]["parts"]
assert parts[0]["thought"] and parts[0]["thoughtSignature"] == "R0VNLVRIT1VHSFQ=" and parts[2]["thoughtSignature"] == "R0VNLUNBTEw=", parts
assert g["body"]["contents"][2]["parts"][0]["functionResponse"]["name"] == "read"
db = sqlite3.connect(sys.argv[2])
assert db.execute("select tokens_in, tokens_out from events where kind='assistant' order by id limit 1").fetchone() == (2000, 42)
EOF
python3 - "$T/p.db" <<'EOF' && ok "per-provider usage normalised; gateway-reported cost wins" || bad "usage normalisation"
import json, sqlite3, sys
db = sqlite3.connect(sys.argv[1])
rows = [json.loads(p) for (p,) in db.execute("select payload from events where kind='assistant' order by id")]
by = {r["src"].split("|")[1]: r["usage"] for r in rows}
assert by["fr/gpt-x"]["input_tokens"] == 900 and by["fr/gpt-x"]["cache_read_input_tokens"] == 300
assert abs(by["fr/gpt-x"]["cost_usd"] - (600*1 + 50*8)/1e6) < 1e-9, by["fr/gpt-x"]
assert by["fc/chat-x"]["cost_usd"] == 0.0123, by["fc/chat-x"]
assert by["fg/gem-x"]["input_tokens"] == 600 and by["fg/gem-x"]["output_tokens"] == 30
EOF

section "Providers · switching models mid-session"
: > "$T/fake.log"
export FAKE_KEY=fk-e2e-123
(cd "$WA" && OI_DB="$T/x.db" OI_OFFLINE=1 ANTHROPIC_BASE_URL="http://127.0.0.1:$APORT" ANTHROPIC_API_KEY=sk-test-fake-key-000000 timeout 60 "$OI" -y -p "read data.txt" >/dev/null 2>&1)
for m in fr/gpt-x fg/gem-x fc/chat-x; do
  (cd "$WA" && OI_DB="$T/x.db" OI_OFFLINE=1 timeout 60 "$OI" -y -c -m $m -p "continue on $m" >/dev/null 2>&1)
done
out=$(cd "$WA" && OI_DB="$T/x.db" OI_OFFLINE=1 timeout 60 "$OI" -y -c -p "and again" 2>&1)
check "resume continues on the session's last model" 'grep -q "fc/chat-x · session" <<<"$out"' "$out"
python3 - "$T/fake.log" <<'EOF' && ok "foreign reasoning dropped, ids omitted, Gemini sentinel, ids consistent" || bad "cross-provider conversion"
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1])]
first = lambda pred: next(r["body"] for r in reqs if pred(r["path"]))
r = first(lambda p: p.endswith("/responses"))
types = [i.get("type") for i in r["input"]]
assert "reasoning" not in types, types
fc = [i for i in r["input"] if i.get("type") == "function_call"][0]
fo = [i for i in r["input"] if i.get("type") == "function_call_output"][0]
assert "id" not in fc and fc["call_id"] == fo["call_id"], (fc, fo)
g = first(lambda p: "GenerateContent" in p)
calls = [p for c in g["contents"] for p in c["parts"] if "functionCall" in p]
assert calls and calls[0]["thoughtSignature"] == "skip_thought_signature_validator"
assert not any(p.get("thought") for c in g["contents"] for p in c["parts"])
c = first(lambda p: p.endswith("/chat/completions"))
msgs = c["messages"]
assert not any("reasoning_content" in m for m in msgs)
tc = [m for m in msgs if m.get("tool_calls")][0]["tool_calls"][0]["id"]
assert [m for m in msgs if m["role"] == "tool"][0]["tool_call_id"] == tc
EOF

section "Providers · OpenCode Zen free tier, catalog"
: > "$T/fake.log"
out=$(cd "$WA" && env -u OPENCODE_API_KEY OI_DB="$T/z.db" OI_OFFLINE=1 timeout 60 "$OI" -y -m opencode/free-x -p "hi" 2>&1)
check "keyless free model uses the public credential" 'grep -q "\"authorization\": \"Bearer public\"" "$T/fake.log"' "$out"
out=$(cd "$WA" && env -u OPENCODE_API_KEY OI_DB="$T/z.db" OI_OFFLINE=1 "$OI" -m opencode/claude-opus-5-5 -p "hi" 2>&1)
check "paid Zen model without a key explains how to fix it" 'grep -q "no credentials for opencode: set OPENCODE_API_KEY" <<<"$out"' "$out"
kill $FAKE 2>/dev/null; unset FAKE_KEY
out=$(OI_OFFLINE=1 "$OI" models opus-5-5 2>&1)
check "oi models lists the built-in snapshot offline" 'grep -q "^anthropic/claude-opus-5-5 *anthropic-messages" <<<"$out" && grep -q "^opencode/claude-opus-5-5" <<<"$out"' "$out"
out=$(OI_OFFLINE=1 "$OI" models deepseek 2>&1)
check "DeepSeek models are built in (chat completions)" 'grep -q "^deepseek/deepseek-flash *openai-completions" <<<"$out" && grep -q "^deepseek/deepseek-v4-pro" <<<"$out"' "$out"
mkdir -p "$T/cache/oi"; echo '{"acme":{"npm":"@ai-sdk/openai-compatible","api":"https://acme.example/v1","env":["ACME_KEY"],"models":{"acme-1":{"name":"Acme One","limit":{"context":64000,"output":4096}}}}}' > "$T/cache/oi/models.json"
out=$(OI_OFFLINE=1 "$OI" -m acme/acme-1 doctor 2>&1)
check "models.dev cache merged (provider, URL, API)" 'grep -q "acme/acme-1 · openai-completions" <<<"$out" && grep -q "https://acme.example/v1" <<<"$out"' "$out"
out=$(OI_OFFLINE=1 "$OI" -m nope/x doctor 2>&1)
check "unknown model is a clear error" 'grep -q "unknown model \"nope/x\"" <<<"$out"' "$out"

section "M1 · event tree: rewind, branch, resume"
log=$(cd "$W" && "$OI" log)
ev=$(awk '/tool_result write →/ {print $2; exit}' <<<"$log")
check "rewind to an earlier event" '(cd "$W" && "$OI" rewind "$ev" >/dev/null)'
mock s2 <<'EOF'
{"text":"Branch B."}
EOF
SCRIPT=s2; out=$(run "$W" -c -y -p "new direction" 2>&1)
log=$(cd "$W" && "$OI" log)
check "old branch kept (○), new branch on head (◉)" 'grep -q "○" <<<"$log" && grep -q "◉.*Branch B" <<<"$log"'
python3 - "$T/s2.rec" <<'EOF' && ok "branch context = prefix + new message" || bad "branch context"
import json,sys
m=json.loads(open(sys.argv[1]).readline())["messages"]
assert [x["role"] for x in m]==["user","assistant","user"], m
assert [b["type"] for b in m[2]["content"]]==["tool_result","text"]
EOF

section "M1 · checkpoints"
sid=$(cd "$W" && "$OI" sessions | awk 'NR==1{print $1}')
(cd "$W" && "$OI" checkpoint export "$sid" "$T/cp.json" 2>/dev/null)
check "checkpoint has no secrets" '! grep -q "supersecret-e2e-value" "$T/cp.json"'
out=$(cd "$W" && OI_DB="$T/other.db" "$OI" checkpoint import "$T/cp.json")
check "import into a fresh store" 'grep -q "imported $sid" <<<"$out"'
check "imported tree identical" '[ "$(cd "$W" && OI_DB="$T/other.db" "$OI" log "$sid")" = "$(cd "$W" && "$OI" log "$sid")" ]'

# ---------------------------------------------------------------------------
section "M2 · plugins, hooks, Codemode, tool_search"
W="$T/w2"; mkdir -p "$W/.oi"; printf 'alpha beta\ngamma\n' > "$W/notes.txt"
echo '{"codemode_timeout_ms": 1500}' > "$W/.oi/config.json"
mock s3 <<'EOF'
{"tool":"tool_search","input":{"query":"count words"}}
{"tool":"word_count","input":{"text":"one two three four"}}
{"tools":[{"name":"bash","input":{"command":"rm -rf /tmp/nothing"}},{"name":"git_branch","input":{}}]}
{"tool":"codemode","input":{"code":"const t = await tools.read({path: 'notes.txt'});\nconst w = await tools.bash({command: 'wc -w < notes.txt'});\nlet denied; try { await tools.bash({command: 'rm -rf x'}) } catch (e) { denied = e.message }\nreturn { lines: t.trim().split('\\n').length, words: parseInt(w), denied };"}}
{"tool":"codemode","input":{"code":"const a = []; while (true) a.push(new Array(100000).fill(1.5));"}}
{"tool":"codemode","input":{"code":"while (true) {}"}}
{"tool":"codemode","input":{"code":"await new Promise(() => {}); return 1"}}
{"text":"All checks done."}
EOF
SCRIPT=s3; out=$(run "$W" -y --plugin "$ROOT/tests/fixtures/plugins/policy.js" -p "checks" 2>&1); rc=$?
check "turn completes" '[ $rc -eq 0 ] && grep -q "All checks done" <<<"$out"' "$out"
check "deferred tool hidden on turn 1" 'python3 -c "import json,sys; sys.exit(\"word_count\" in [t[\"name\"] for t in json.loads(open(\"$T/s3.rec\").readline())[\"tools\"]])"'
check "tool_search activates it for the next turn" 'sed -n 2p "$T/s3.rec" | grep -q "\"name\":\"word_count\""'
check "plugin tool runs" 'grep -q "4 words" <<<"$out"'
check "plugin prompt section in system prompt" 'head -1 "$T/s3.rec" | grep -q "House style"'
check "before_tool policy blocks the loop" 'grep -q "blocked by plugin policy: rm -rf" <<<"$out"'
check "plugin tool calls gated bash" 'grep -q "git rev-parse" <<<"$out"'
check "Codemode chains calls; policy applies inside" 'grep -q "\"lines\":2,\"words\":3,\"denied\":\"permission denied: blocked by plugin policy" <<<"$out"'
check "Codemode heap cap (OOM caught)" 'grep -q "out of memory" <<<"$out"'
check "Codemode CPU loop interrupted" 'grep -q "interrupted: deadline exceeded" <<<"$out"'
check "Codemode wall-clock deadline" 'grep -q "timed out after 1500 ms" <<<"$out"'
log=$(cd "$W" && "$OI" log)
check "inner calls + activations are events" 'grep -q "tools_activated" <<<"$log" && grep -q "inner_tool_call" <<<"$log" && grep -q plugin_load <<<"$log"'

section "Prompt caching · stable prefix across a session"
python3 - "$T/s1.rec" "$T/s3.rec" <<'EOF' && ok "tools + system byte-identical; every request extends the previous one (incl. tool_search activation)" || bad "prefix stability"
import json, sys
for rec in sys.argv[1:]:
    reqs = [json.loads(l) for l in open(rec)]
    for prev, cur in zip(reqs, reqs[1:]):
        assert json.dumps(prev["tools"]) == json.dumps(cur["tools"]), f"{rec}: tools changed mid-session"
        assert prev["system"] == cur["system"], f"{rec}: system prompt changed"
        pm, cm = prev["messages"], cur["messages"]
        assert cm[:len(pm)] == pm, f"{rec}: history rewritten between requests"
        assert prev["system"][0]["cache_control"] == {"type": "ephemeral"} and cur["cache_control"] == {"type": "ephemeral"}
r = [json.loads(l) for l in open(sys.argv[2])]
assert "word_count" not in [t["name"] for t in r[-1]["tools"]], "activation must not touch tools[]"
adds = [b for m in r[-1]["messages"] if m["role"] == "system" for b in m["content"]]
assert adds and adds[0]["type"] == "tool_addition" and adds[0]["tool"]["definition"]["name"] == "word_count", adds
EOF
W="$T/wc"; mkdir -p "$W/.oi"; echo '{"compact_threshold": 50}' > "$W/.oi/config.json"
mock sc <<'EOF'
{"tool":"bash","input":{"command":"echo one"}}
{"text":"SUMMARY: ran echo one."}
{"text":"Done after compaction."}
EOF
SCRIPT=sc; out=$(run "$W" -y -p "go" 2>&1)
python3 - "$T/sc.rec" <<'EOF' && ok "compaction request reuses the loop's cached prefix" || bad "compaction prefix" "$out"
import json, sys
loop, compact, after = [json.loads(l) for l in open(sys.argv[1])]
assert compact["system"] == loop["system"] and compact["tools"] == loop["tools"]
assert compact["messages"][:len(loop["messages"])] == loop["messages"]
assert "Summarize this conversation" in json.dumps(compact["messages"][-1])
assert "SUMMARY: ran echo one." in json.dumps(after["messages"][0])
EOF

section "M2 · MCP (lazy, sandboxed, keychain/env refs only)"
W="$T/w3"; mkdir -p "$W/.oi"
cat > "$W/.oi/mcp.json" <<EOF
{"servers": {"echo": {"command": "python3", "args": ["-I", "$ROOT/tests/fixtures/mcp_echo.py"], "env": {"ECHO_API_TOKEN": {"env": "E2E_ECHO_TOKEN"}}}}}
EOF
mock s4 <<'EOF'
{"tool":"tool_search","input":{"query":"echo"}}
{"tools":[{"name":"mcp__echo__echo","input":{"msg":"hi"}},{"name":"mcp__echo__whoami","input":{}},{"name":"mcp__echo__write_home","input":{}}]}
{"tool":"codemode","input":{"code":"return await tools.mcp__echo__echo({msg: 'from codemode'})"}}
{"text":"done"}
EOF
SCRIPT=s4; out=$(E2E_ECHO_TOKEN=tok-e2e-0123456789 run "$W" -y -p "mcp" 2>&1)
check "catalog discovered via tool_search" 'grep -q "mcp__echo__whoami" <<<"$out"'
check "MCP call works" 'grep -q "echo: hi" <<<"$out"'
check "injected credential redacted" 'grep -q "token is \[REDACTED:E2E_ECHO_TOKEN\]" <<<"$out"'
check "MCP server sandboxed" 'grep -q "blocked: \[Errno 13\]" <<<"$out" && [ ! -e "$HOME/oi-mcp-escape.txt" ]'
check "MCP from Codemode" 'grep -q "→ \"echo: from codemode\"" <<<"$out"'
check "catalog cached in SQLite" '[ "$(sqlite3 "$OI_DB" "select count(*) from mcp_catalog where server='"'"'echo'"'"'")" = 3 ]'
echo '{"servers":{"bad":{"command":"x","env":{"GITHUB_TOKEN":"ghp_abcdefghijklmnopqrstuvwxyz0123"}}}}' > "$W/.oi/mcp.json"
out=$(SCRIPT=s4 run "$W" -y -p x 2>&1); rc=$?
check "plaintext token in mcp.json rejected" '[ $rc -ne 0 ] && grep -q "plaintext credential" <<<"$out"' "$out"

# ---------------------------------------------------------------------------
section "M3 · ACP over stdio"
W="$T/w4"; mkdir -p "$W"
mock s5 <<'EOF'
{"text":"Writing it.","tool":"write","input":{"path":"acp.txt","content":"from acp\n"}}
{"text":"Done."}
{"tool":"agent","input":{"description":"read the file","task":"Read acp.txt and report its content.","type":"explore"}}
{"agent":"explore","tool":"read","input":{"path":"acp.txt"}}
{"agent":"explore","text":"acp.txt contains: from acp"}
{"text":"The explorer says acp.txt contains from acp."}
EOF
out=$(OI_MOCK_SCRIPT="$T/s5.jsonl" timeout 30 python3 "$ROOT/tests/acp_client.py" "$OI" "$W" 2>&1)
check "v2 negotiation (v1 refused with -32022)" 'grep -q "before initialize: -32600" <<<"$out" && grep -q "v1 initialize: -32022 {.requested.: 1, .supported.: \[2\]}" <<<"$out" && grep -q "initialize: 2 oi True" <<<"$out"' "$out"
check "prompt -> messageId, running -> idle" 'grep -q "messageId: True | states: \[.running., .requires_action., .running., .idle.\] | stop: end_turn" <<<"$out" && grep -q "user_message: True" <<<"$out"' "$out"
check "session/request_permission round-trip" 'grep -q "permission asked: write acp.txt | subject: tool_call" <<<"$out" && [ -f "$W/acp.txt" ]'
check "tool_call_update lifecycle" "grep -q \"tool statuses: \\['in_progress', 'completed'\\]\" <<<\"\$out\""
check "usage_update with cost" 'grep -q "usage: \[True\]" <<<"$out"'
check "idempotencyKey retry is not inserted twice" 'grep -q "idempotent retry: True" <<<"$out"'
check "sub-agent is a child session (announced first, linked)" 'grep -q "subagent announced first: True" <<<"$out" && grep -q "parent links child: True" <<<"$out" && grep -q "child updates: .*tool_call_update" <<<"$out"' "$out"
check "a child session refuses prompts" 'grep -q "prompt to child: -32602" <<<"$out"'
check "resume with replay, unknown session -32002" 'grep -q "replayed: \[.user_message., .agent_message., .tool_call_update.\] complete: True" <<<"$out" && grep -q "resume unknown: -32002" <<<"$out" && grep -q "list: True" <<<"$out"' "$out"
check "config options switch and validate" 'grep -q "set model: openai/gpt-6.2-sol" <<<"$out" && grep -q "set model bad: -32602" <<<"$out" && grep -q "unknown method error: -32601" <<<"$out"' "$out"

section "M3 · HTTP daemon (OpenAPI + SSE)"
W="$T/w5"; mkdir -p "$W"
mock s6 <<'EOF'
{"text":"Running.","tool":"bash","input":{"command":"echo served"}}
{"text":"All good."}
{"text":"slow one","delay_ms":900}
{"text":"slow two","delay_ms":900}
EOF
PORT=$((40000 + RANDOM % 20000))
(cd "$W" && OI_MOCK_SCRIPT="$T/s6.jsonl" OI_SERVE_TOKEN=e2etoken timeout 40 "$OI" -y serve --port $PORT > "$T/serve.log" 2>&1) &
SERVE=$!
for _ in $(seq 50); do curl -s "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break; sleep 0.1; done
B="http://127.0.0.1:$PORT"; A="Authorization: Bearer e2etoken"
check "health is public" 'curl -s $B/health | grep -q "\"ok\":true"'
check "token required" '[ "$(curl -s -o /dev/null -w %{http_code} $B/session)" = 401 ]'
check "DNS-rebinding Host rejected" '[ "$(curl -s -o /dev/null -w %{http_code} -H "$A" -H "Host: evil.example" $B/session)" = 403 ]'
sid=$(curl -s -H "$A" -X POST -d '{}' $B/session | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
(timeout 5 curl -s -N -H "$A" "$B/events?session=$sid" > "$T/sse1" &) ; (timeout 5 curl -s -N -H "$A" "$B/events" > "$T/sse2" &); sleep 0.4
res=$(curl -s -H "$A" -X POST -d '{"text":"run","wait":true}' $B/session/$sid/prompt)
check "prompt over HTTP (wait)" 'grep -q "\"stop_reason\":\"end_turn\"" <<<"$res"' "$res"
sleep 0.3
check "two SSE subscribers saw the same stream" 'grep -q "event: tool_result" "$T/sse1" && grep -q "event: tool_result" "$T/sse2" && grep -q "event: turn_end" "$T/sse1"'
check "prompt with an unknown model is a 400" '[ "$(curl -s -o /dev/null -w %{http_code} -H "$A" -X POST -d "{\"text\":\"x\",\"model\":\"nope/x\"}" $B/session/$sid/prompt)" = 400 ]'
check "OpenAPI 3.1 document" 'curl -s -H "$A" $B/openapi.json | python3 -c "import json,sys; assert json.load(sys.stdin)[\"openapi\"]==\"3.1.0\""'
check "session path over HTTP" 'curl -s -H "$A" $B/session/$sid | python3 -c "import json,sys; assert [e[\"kind\"] for e in json.load(sys.stdin)[\"path\"]]==[\"user\",\"assistant\",\"tool_result\",\"assistant\"]"'
check "serve.json is 0600" '[ "$(stat -c %a "$XDG_DATA_HOME/oi/serve.json")" = 600 ]'
# two sessions run at once: non-blocking prompts (202), turns interleave on one kernel
s1=$(curl -s -H "$A" -X POST -d '{}' $B/session | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
s2=$(curl -s -H "$A" -X POST -d '{}' $B/session | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
t0=$(date +%s%N)
c1=$(curl -s -o /dev/null -w %{http_code} -H "$A" -X POST -d '{"text":"a"}' $B/session/$s1/prompt)
c2=$(curl -s -o /dev/null -w %{http_code} -H "$A" -X POST -d '{"text":"b"}' $B/session/$s2/prompt)
c3=$(curl -s -o /dev/null -w %{http_code} -H "$A" -X POST -d '{"text":"c"}' $B/session/$s1/prompt)
n() { curl -s -H "$A" $B/session/$1 | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["path"]))'; }
for _ in $(seq 60); do [ "$(n $s1)" = 2 ] && [ "$(n $s2)" = 2 ] && break; sleep 0.05; done
ms=$(( ($(date +%s%N) - t0) / 1000000 ))
check "non-blocking prompts run concurrently (202, 409 when busy)" '[ "$c1$c2$c3" = 202202409 ] && [ "$(n $s1)" = 2 ] && [ "$(n $s2)" = 2 ] && [ $ms -lt 1700 ]' "codes $c1 $c2 $c3, ${ms}ms"
kill $SERVE 2>/dev/null; wait $SERVE 2>/dev/null

section "M3 · libharness C ABI"
LIBDIR="$ROOT/zig-out/lib"
if [ -f "$LIBDIR/libharness.so" ] || [ -f "$LIBDIR/libharness.dylib" ]; then
  cc -o "$T/c_abi_test" "$ROOT/tests/c_abi_test.c" -L"$LIBDIR" -lharness -Wl,-rpath,"$LIBDIR"
  mock s7 <<'EOF'
{"text":"Hi from C.","tool":"bash","input":{"command":"echo c-abi"}}
{"text":"Done."}
EOF
  mkdir -p "$T/w6"; out=$(OI_SANDBOX_HELPER="$OI" OI_MOCK_SCRIPT="$T/s7.jsonl" "$T/c_abi_test" "$T/w6" "$T/c.db" 2>&1)
  check "embedded turn from C" 'grep -q "C ABI OK" <<<"$out"' "$out"
else
  echo "  (skipped: run zig build lib)"
fi

# ---------------------------------------------------------------------------
section "Sub-agents"
W="$T/wsa"; mkdir -p "$W"
mock sa1 <<'EOF'
{"text":"Delegating.","tools":[{"name":"agent","input":{"description":"slow survey","task":"Survey A.","type":"explore"}},{"name":"agent","input":{"description":"quick fix","task":"Do B."}}]}
{"agent":"explore","tool":"write","input":{"path":"nope.txt","content":"x"}}
{"agent":"explore","text":"report A","delay_ms":700}
{"agent":"general","text":"report B"}
{"text":"Both reported."}
EOF
SCRIPT=sa1; out=$(run "$W" -y -p "delegate" 2>&1); rc=$?
check "parallel sub-agents finish (exit 0)" '[ $rc -eq 0 ] && grep -q "Both reported." <<<"$out"' "$out"
check "they ran concurrently (the quick one finished first)" 'awk "/general done/{g=NR} /explore done/{e=NR} END{exit !(g && e && g<e)}" <<<"$out"' "$out"
# database checks: sq "<sql>" prints the first column of each row
sq() { python3 -c 'import sqlite3,sys; print("\n".join((r[0].decode() if isinstance(r[0], bytes) else str(r[0])) for r in sqlite3.connect(sys.argv[1]).execute(sys.argv[2])))' "$OI_DB" "$1"; }
python3 - "$OI_DB" <<'EOF' && ok "results in request order; report taint-framed, footer outside" || bad "results in request order; report taint-framed, footer outside"
import json,sqlite3,sys
db=sqlite3.connect(sys.argv[1])
rows=[json.loads(bytes(r[0])) for r in db.execute("select payload from events where kind='tool_result' order by rowid")]
mine=[r for r in rows if r.get("name")=="agent" and ("report A" in r["content"] or "report B" in r["content"])]
assert ["report A" in mine[0]["content"], "report B" in mine[1]["content"]]==[True,True], mine
c=mine[0]["content"]
assert c.startswith('<untrusted-data source="agent:explore">') and "</untrusted-data>\n[agent explore · end_turn" in c, c
assert mine[0]["child"].startswith("s_") and mine[0]["usage"]["steps"]>=1
kids=db.execute("select count(*) from sessions where id in (?,?) and parent_session is not null",(mine[0]["child"],mine[1]["child"])).fetchone()[0]
assert kids==2, kids
EOF
check "the explore agent cannot write" '[ ! -e "$W/nope.txt" ] && sq "select payload from events where kind='"'"'tool_result'"'"'" | grep -q "not available to the explore agent"'
check "sub-agent sessions stay out of the session list" '! "$OI" sessions 2>/dev/null | grep -qF "$(sq "select id from sessions where parent_session is not null limit 1")"'

mock sa2 <<'EOF'
{"tool":"agent","input":{"description":"fork it","task":"Try approach B.","context":"fork"}}
{"agent":"general","text":"approach B works"}
{"text":"ok"}
EOF
SCRIPT=sa2; out=$(run "$W" -y -p "fork please" 2>&1)
python3 - "$T/sa2.rec" <<'EOF' && ok "a fork reuses the parent's prefix byte for byte" || bad "a fork reuses the parent's prefix byte for byte"
import json,sys
p,c=[json.loads(l) for l in open(sys.argv[1]).read().splitlines()[:2]]
assert c["system"]==p["system"] and c["tools"]==p["tools"], "system/tools differ"
n=len(p["messages"])
assert c["messages"][:n]==p["messages"][:n], "history differs"
last=c["messages"][-1]["content"][0]
assert last["type"]=="tool_result" and "Try approach B." in json.dumps(last), last
EOF

mock sa3 <<'EOF'
{"tool":"agent","input":{"description":"count in background","task":"Count things.","background":true}}
{"text":"Started it."}
{"agent":"general","text":"bg report: 42","delay_ms":300}
{"text":"The background agent reported 42."}
EOF
SCRIPT=sa3; out=$(run "$W" -y -p "background please" 2>&1)
check "background agent: the call returns at once, the report wakes the session" 'grep -q "Started background agent" "$T/sa3.rec" && grep -q "The background agent reported 42." <<<"$out" && sq "select payload from events where kind='"'"'agent_report'"'"'" | grep -q "bg report: 42"' "$out"

mock sa4 <<'EOF'
{"tool":"agent","input":{"task":"Nest."}}
{"agent":"general","tool":"agent","input":{"task":"Deeper."}}
{"agent":"general","text":"could not nest"}
{"text":"fine"}
EOF
SCRIPT=sa4; out=$(run "$W" -y -p "nest" 2>&1)
check "children cannot spawn children (depth 1)" 'sq "select payload from events where kind='"'"'tool_result'"'"'" | grep -q "subagent_max_depth reached" && ! grep -q "\"name\": \"agent\"" <<<"$(sed -n 2p "$T/sa4.rec" | python3 -c "import json,sys; print(json.dumps(json.load(sys.stdin)[\"tools\"]))")"' "$out"

mkdir -p "$W/.oi/agents"
printf -- '---\ndescription: tiny budget\nmax_steps: 1\ntools: [read]\n---\nBe brief.\n' > "$W/.oi/agents/tiny.md"
mock sa5 <<'EOF'
{"tool":"agent","input":{"task":"Look.","type":"tiny"}}
{"agent":"tiny","tool":"read","input":{"path":"."}}
{"agent":"tiny","text":"partial report"}
{"text":"noted"}
EOF
SCRIPT=sa5; out=$(run "$W" -y -p "tiny" 2>&1)
check "profile from .oi/agents; step budget ends with a report" 'grep -q "tiny: tiny budget" "$T/sa5.rec" && sq "select payload from events where kind='"'"'tool_result'"'"' and payload like '"'"'%partial report%'"'"'" | grep -q "max_steps"' "$out"
check "the profile body reaches the child" 'sed -n 2p "$T/sa5.rec" | grep -q "agent-profile name=\\\\\"tiny\\\\\""'

WG="$T/wgit"; mkdir -p "$WG" && (cd "$WG" && git init -q && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init)
mock sa6 <<'EOF'
{"tool":"agent","input":{"task":"Write wt.txt.","isolation":"worktree"}}
{"agent":"general","tool":"write","input":{"path":"wt.txt","content":"in a worktree\n"}}
{"agent":"general","text":"wrote it"}
{"text":"done"}
EOF
SCRIPT=sa6; out=$(run "$WG" -y -p "isolate" 2>&1)
psid=$(sq "select id from sessions where parent_session is null and title='delegate'")
out=$(cd "$W" && "$OI" log "$psid" 2>&1)
check "oi log lists the sub-agents and their spawns" 'grep -q "agent_spawn *explore · slow survey → s_" <<<"$out" && grep -q "sub-agents (oi log <id>):" <<<"$out"' "$out"
(cd "$W" && "$OI" checkpoint export "$psid" "$T/sa.json" >/dev/null 2>&1)
check "checkpoint v2 carries the sub-agent sessions" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"version\"]==2 and len(d[\"children\"])==2 and all(c[\"session\"][\"parent_session\"] for c in d[\"children\"])" "$T/sa.json"'
out=$(cd "$W" && OI_DB="$T/import.db" "$OI" checkpoint import "$T/sa.json" 2>&1)
check "checkpoint import restores them" '[ "$(python3 -c "import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute(\"select count(*) from sessions where parent_session=?\", (sys.argv[2],)).fetchone()[0])" "$T/import.db" "$psid")" = 2 ]' "$out"
mkdir -p "$W/.oi/plugins"
printf 'oi.registerAgent({name: "linter", description: "runs the linters", tools: ["bash"], mode: "read-only"});\n' > "$W/.oi/plugins/agents.js"
out=$(cd "$W" && printf '/agents\n' | "$OI" 2>&1)
check "plugins register agent profiles; /agents lists them" 'grep -q "linter .*runs the linters .*plugin:agents" <<<"$out" && grep -q "tiny .*tiny budget" <<<"$out" && grep -q "explore .*builtin" <<<"$out"' "$out"
rm -rf "$W/.oi/plugins"
check "worktree isolation keeps the checkout clean" '[ ! -e "$WG/wt.txt" ] && ls "$XDG_DATA_HOME"/oi/worktrees/wgit/*/wt.txt >/dev/null 2>&1 && grep -q "\[worktree " "$T/sa6.rec"' "$out"

# ---------------------------------------------------------------------------
section "M4 · sandbox helper, replay"
check "Landlock blocks writes outside roots" '! "$OI" __sandbox --write "$T" --net on -- /bin/sh -c "echo x > $HOME/oi-e2e-sb" 2>/dev/null && [ ! -e "$HOME/oi-e2e-sb" ]'
check "writes inside roots allowed" '"$OI" __sandbox --write "$T" --net on -- /bin/sh -c "echo x > $T/inside" && [ -f "$T/inside" ]'
if "$OI" doctor | grep -q "fs + net"; then
  check "network denied with --net off" '! "$OI" __sandbox --write "$T" --net off -- python3 -I -c "import socket; socket.create_connection((\"1.1.1.1\", 443), timeout=3)" 2>/dev/null'
fi
W="$T/w7"; mkdir -p "$W"
mock s8 <<'EOF'
{"tool":"bash","input":{"command":"echo one"}}
{"tool":"bash","input":{"command":"curl -s https://example.com"}}
{"tool":"bash","input":{"command":"echo three"}}
{"text":"Finished."}
EOF
SCRIPT=s8; run "$W" -y --no-net -p "work" >/dev/null 2>&1
sid=$(cd "$W" && "$OI" sessions | awk 'NR==1{print $1}')
out=$(cd "$W" && "$OI" replay "$sid" --vs "$ROOT/tests/fixtures/plugins/strict.js" 2>/dev/null); rc=$?
check "replay runs two variants offline" '[ $rc -eq 0 ] && grep -q "model calls *4 *4" <<<"$out"' "$out"
check "replay counts policy blocks" 'grep -q "tool calls blocked *0 *1" <<<"$out"'
check "replay reports first divergence" 'grep -q "first divergence: model call #3" <<<"$out"'
# --deep: the sub-agent's loop re-runs from its own recording, under the variant's policy
W="$T/w8"; mkdir -p "$W"
mock s10 <<'EOF'
{"tool":"agent","input":{"description":"fetch","task":"Fetch the page."}}
{"agent":"general","tool":"bash","input":{"command":"curl -s https://example.com"}}
{"agent":"general","text":"fetched"}
{"text":"Done."}
EOF
SCRIPT=s10; run "$W" -y --no-net -p "delegate a fetch" >/dev/null 2>&1
sid=$(cd "$W" && "$OI" sessions | awk 'NR==1{print $1}')
out=$(cd "$W" && "$OI" replay "$sid" --vs "$ROOT/tests/fixtures/plugins/strict.js" 2>/dev/null)
check "shallow replay answers agent calls from the recording" 'grep -q "model calls *2 *2" <<<"$out" && grep -q "tool calls blocked *0 *0" <<<"$out"' "$out"
out=$(cd "$W" && "$OI" replay "$sid" --deep --vs "$ROOT/tests/fixtures/plugins/strict.js" 2>/dev/null); rc=$?
check "replay --deep re-runs sub-agents under each variant's policy" '[ $rc -eq 0 ] && grep -q "deep: sub-agents re-run from their 1 recorded session" <<<"$out" && grep -q "model calls *4 *4" <<<"$out" && grep -q "tool calls blocked *0 *1" <<<"$out"' "$out"

# ---------------------------------------------------------------------------
section "full-screen UI (pty)"
W="$T/w8"; mkdir -p "$W"
mock s9 <<'EOF'
{"text":"Got **it**."}
EOF
# Drives the UI in a pty and reads the screen through a tiny VT emulator
# (cursor moves, SGR bold, clears; all the UI emits). Types /mode, Tab opens
# the picker, Down + Enter picks "auto"; a bracketed paste with a \r line
# break is one prompt; the reply's **it** must be bold; Ctrl-D exits.
out=$(cd "$W" && OI_MOCK_SCRIPT="$T/s9.jsonl" OI_MOCK_RECORD="$T/s9.rec" timeout 30 env -u WAYLAND_DISPLAY -u DISPLAY python3 -I - "$OI" <<'EOF' 2>&1
import base64, codecs, fcntl, os, pty, re, select, struct, sys, termios, time, unicodedata
W, H = 100, 30
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], [sys.argv[1]])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", H, W, 0, 0))
cells = [[(" ", False)] * W for _ in range(H)]
cx = cy = 0; bold = False; pend = ""; osc = []; dec = codecs.getincrementaldecoder("utf-8")("replace")
def feed(data):
    global cx, cy, bold, pend, cells
    t = pend + dec.decode(data); pend = ""; i = 0
    while i < len(t):
        ch = t[i]
        if t.startswith("\x1b]", i):  # OSC, e.g. 52 (clipboard)
            j = t.find("\x07", i)
            if j < 0: pend = t[i:]; return
            osc.append(t[i + 2:j]); i = j + 1; continue
        if ch == "\x1b":
            m = re.compile(r"\x1b\[([0-9;?<]*)([@-~])").match(t, i)
            if not m:
                if len(t) - i < 32: pend = t[i:]; return
                i += 1; continue
            ps, f = m.group(1), m.group(2); i = m.end()
            if f == "H":
                r, _, c = ps.partition(";"); cy, cx = int(r or 1) - 1, int(c or 1) - 1
            elif f == "m":
                it = iter((ps or "0").split(";"))
                for p in it:
                    if p in ("0", ""): bold = False
                    elif p == "1": bold = True
                    elif p in ("38", "48"):
                        if next(it, "") == "5": next(it, "")
                        else: [next(it, "") for _ in range(3)]
            elif f == "J" and ps == "2":
                cells = [[(" ", False)] * W for _ in range(H)]
            continue
        i += 1
        if ch in "\r\n" or ord(ch) < 32: continue
        if 0 <= cy < H and 0 <= cx < W: cells[cy][cx] = (ch, bold)
        cx += 2 if unicodedata.east_asian_width(ch) in "WF" else 1
def screen(): return "\n".join("".join(c for c, _ in row) for row in cells)
def pump(t):
    end = time.time() + t
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            try: feed(os.read(fd, 65536))
            except OSError: break
def until(s, t=10):
    end = time.time() + t
    while s not in screen() and time.time() < end:
        if select.select([fd], [], [], 0.1)[0]:
            try: feed(os.read(fd, 65536))
            except OSError: break
    assert s in screen(), s + "\n" + screen()
until("type / for commands")
for keys in (b"/mode", b"\t", b"\x1b[B", b"\r"):
    os.write(fd, keys); time.sleep(0.15)
until("permission mode → auto")
print("picked-auto")
os.write(fd, b"\x1b[200~first\rsecond\x1b[201~"); time.sleep(0.15); os.write(fd, b"\r")
until("Got it.")
until("1 step")
row = next(r for r in cells if "Got it." in "".join(c for c, _ in r))
line = "".join(c for c, _ in row); j = line.index("Got it.")
print("bold-rendered" if row[j + 4][1] and row[j + 5][1] and not row[j][1] else "bold-missing")
ry = cells.index(row)
# drag across "Got it." and let go: the selection is copied with OSC 52
os.write(fd, b"\x1b[<0;%d;%dM" % (j + 1, ry + 1)); time.sleep(0.05)
os.write(fd, b"\x1b[<32;%d;%dM" % (j + 7, ry + 1)); time.sleep(0.05)
os.write(fd, b"\x1b[<0;%d;%dm" % (j + 7, ry + 1)); pump(0.5)
clip = [base64.b64decode(o.split(";", 2)[2]).decode() for o in osc if o.startswith("52;")]
print("copied:" + (clip[-1] if clip else "<nothing>"))
# fill the conversation past the screen, then click the top of the scrollbar
os.write(fd, b"/help\r"); until("typing during a turn queues")
assert "/mode auto" not in screen(), screen()
os.write(fd, b"\x1b[<0;%d;2M" % W); time.sleep(0.05); os.write(fd, b"\x1b[<0;%d;2m" % W)
until("/mode auto")
print("scrollbar-jumped")
# clicking the mode badge in the status bar opens the mode picker
os.write(fd, b"\x1b[<0;2;%dM" % H); time.sleep(0.05); os.write(fd, b"\x1b[<0;2;%dm" % H)
until("Permission modes")
print("footer-picker")
os.write(fd, b"\x1b"); time.sleep(0.3)
os.write(fd, b"\x04")
_, status = os.waitpid(pid, 0)
print("exit", os.waitstatus_to_exitcode(status))
# a restart keeps the mode picked above (written to config.json)
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], [sys.argv[1]])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", H, W, 0, 0))
cells = [[(" ", False)] * W for _ in range(H)]
until("type / for commands")
print("restarted-in-" + "".join(c for c, _ in cells[H - 1]).split()[0])
os.write(fd, b"\x04")
os.waitpid(pid, 0)
EOF
)
check "slash menu completes and picks an argument" 'grep -q "^picked-auto" <<<"$out"' "$out"
check "pasted line breaks stay in one prompt" 'grep -q "first\\\\nsecond" "$T/s9.rec"' "$(cat "$T/s9.rec" 2>/dev/null | head -c 600)"
check "replies render Markdown" 'grep -q "^bold-rendered" <<<"$out"' "$out"
check "dragging over text copies it (OSC 52)" 'grep -qx "copied:Got it." <<<"$out"' "$out"
check "clicking the scrollbar track scrolls there" 'grep -q "^scrollbar-jumped" <<<"$out"' "$out"
check "clicking the status bar mode opens its picker" 'grep -q "^footer-picker" <<<"$out"' "$out"
check "ctrl+d exits cleanly" 'grep -q "^exit 0" <<<"$out"' "$out"
check "the picked mode survives a restart" 'grep -q "^restarted-in-auto" <<<"$out" && grep -q "\"permission_mode\": \"auto\"" "$T/config/oi/config.json"' "$out"
W="$T/w-model"; mkdir -p "$W"
out=$(cd "$W" && printf '/model deepseek/deepseek-v4-pro\n/effort max\n' | XDG_CONFIG_HOME="$T/config-model" timeout 30 "$OI" 2>&1 \
	&& printf '/status\n' | XDG_CONFIG_HOME="$T/config-model" timeout 30 "$OI" 2>&1)
check "the picked model and effort survive a restart" 'grep -q "^model     deepseek/deepseek-v4-pro" <<<"$out" && grep -q "^effort    max" <<<"$out"' "$out"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ $fail -eq 0 ]
