#!/usr/bin/env bash
# Platform smoke test for a release binary: one scripted turn that writes,
# runs a shell command and reads back, against the offline mock provider.
#   tests/smoke.sh ./oi [expected-version]
set -eu
OI=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
T=$(mktemp -d "${TMPDIR:-/tmp}/oi-smoke.XXXXXX")
trap 'rm -rf "$T"' EXIT
# Git Bash on Windows: hand native paths to oi.exe
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
N=$(native "$T")
export XDG_DATA_HOME="$N/data" XDG_CONFIG_HOME="$N/config" XDG_CACHE_HOME="$N/cache" OI_DB="$N/oi.db" OI_OFFLINE=1 OI_NO_UPDATE=1
"$OI" --version
if [ -n "${2:-}" ]; then [ "$("$OI" --version)" = "oi $2" ] || { echo "expected version $2"; exit 1; }; fi
mkdir -p "$T/w"
cat > "$T/s.jsonl" <<'S'
{"tool":"write","input":{"path":"hello.txt","content":"hello from oi\n"}}
{"tool":"bash","input":{"command":"echo shell-$((6*7)); cat hello.txt"}}
{"tool":"read","input":{"path":"hello.txt"}}
{"text":"Done."}
S
out=$(cd "$T/w" && OI_MOCK_SCRIPT="$N/s.jsonl" "$OI" --yolo -p "smoke" 2>&1) || { echo "$out"; exit 1; }
grep -q "shell-42" <<<"$out" || { echo "$out"; echo "shell tool failed"; exit 1; }
grep -q "hello from oi" <<<"$out" || { echo "$out"; echo "read/write failed"; exit 1; }
"$OI" sessions >/dev/null
echo "smoke ok"
