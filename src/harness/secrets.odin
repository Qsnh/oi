package harness

// Secret discipline:
//  * credentials come from the OS keychain or from named env refs, never from
//    plaintext config;
//  * every known secret value is scrubbed from tool output before it is
//    logged or shown to the model;
//  * secret env vars are stripped from the environment of shell and MCP
//    children unless a server explicitly references them.

import "base:runtime"
import "core:os"
import "core:strings"

Secret :: struct {
	name:  string,
	value: string,
}

Secret_Set :: struct {
	items: [dynamic]Secret,
}

SECRET_NAME_MARKERS :: []string{"KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH", "COOKIE", "SESSION"}

is_secret_name :: proc(name: string) -> bool {
	up := strings.to_upper(name, context.temp_allocator)
	for m in SECRET_NAME_MARKERS {
		if strings.contains(up, m) {
			return true
		}
	}
	return false
}

// Heuristic for values that are obviously credentials even under an
// innocuous name ("sk-...", "ghp_...", long high-entropy strings).
looks_like_secret_value :: proc(v: string) -> bool {
	prefixes := []string{"sk-", "sk_", "ghp_", "gho_", "ghs_", "github_pat_", "xox", "AKIA", "glpat-", "AIza", "eyJ"}
	for p in prefixes {
		if strings.has_prefix(v, p) && len(v) >= 16 {
			return true
		}
	}
	if len(v) >= 32 && !strings.contains_any(v, " /\\") {
		classes := 0
		has_l, has_u, has_d := false, false, false
		for c in transmute([]u8)v {
			switch c {
			case 'a'..='z': has_l = true
			case 'A'..='Z': has_u = true
			case '0'..='9': has_d = true
			}
		}
		if has_l do classes += 1
		if has_u do classes += 1
		if has_d do classes += 1
		return classes == 3
	}
	return false
}

secrets_add :: proc(s: ^Secret_Set, name, value: string) {
	if len(value) < 8 {
		return
	}
	for it in s.items {
		if it.value == value do return
	}
	heap := runtime.heap_allocator()
	if s.items == nil do s.items = make([dynamic]Secret, heap)
	append(&s.items, Secret{strings.clone(name, heap), strings.clone(value, heap)})
}

// Collects secret-looking variables from the process environment.
secrets_from_env :: proc(s: ^Secret_Set) {
	env, _ := os.environ(context.temp_allocator)
	for kv in env {
		eq := strings.index_byte(kv, '=')
		if eq <= 0 do continue
		name, value := kv[:eq], kv[eq + 1:]
		if is_secret_name(name) || looks_like_secret_value(value) {
			secrets_add(s, name, value)
		}
	}
}

// Well-known credential formats are scrubbed even when the value is not a
// tracked secret (e.g. a token printed from a file the agent just read).
TOKEN_PATTERNS :: []string{"sk-ant-", "sk-proj-", "ghp_", "gho_", "ghs_", "ghu_", "github_pat_", "glpat-", "xoxb-", "xoxp-", "AKIA", "AIza"}

@(private)
is_token_char :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

redact_patterns :: proc(text: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	i := 0
	outer: for i < len(text) {
		if i == 0 || !is_token_char(text[i - 1]) {
			for p in TOKEN_PATTERNS {
				if strings.has_prefix(text[i:], p) {
					j := i + len(p)
					for j < len(text) && is_token_char(text[j]) do j += 1
					if j - i - len(p) >= 12 {
						strings.write_string(&b, "[REDACTED:")
						strings.write_string(&b, strings.trim_right(p, "-_"))
						strings.write_string(&b, "]")
						i = j
						continue outer
					}
				}
			}
		}
		strings.write_byte(&b, text[i])
		i += 1
	}
	return strings.to_string(b)
}

// Replaces every known secret value with a [REDACTED:NAME] marker, then
// scrubs well-known token formats.
redact :: proc(s: ^Secret_Set, text: string, allocator := context.allocator) -> string {
	out := redact_patterns(text, context.temp_allocator)
	owned := false
	for it in s.items {
		if !strings.contains(out, it.value) do continue
		repl := strings.concatenate({"[REDACTED:", it.name, "]"}, context.temp_allocator)
		next, _ := strings.replace_all(out, it.value, repl, allocator)
		if owned do delete(out, allocator)
		out = next
		owned = true
	}
	return out if owned else strings.clone(out, allocator)
}

// Child-process environment with secret variables removed.
scrubbed_env :: proc(allocator := context.allocator) -> []string {
	env, _ := os.environ(context.temp_allocator)
	out := make([dynamic]string, 0, len(env), allocator)
	for kv in env {
		eq := strings.index_byte(kv, '=')
		if eq <= 0 do continue
		if is_secret_name(kv[:eq]) || looks_like_secret_value(kv[eq + 1:]) {
			continue
		}
		append(&out, strings.clone(kv, allocator))
	}
	return out[:]
}

// ---- OS keychain ----------------------------------------------------------------
// Linux: libsecret's `secret-tool`; macOS: `security`. Items live under
// service "oi" with the given account name. Windows: Credential Manager
// (secrets_windows.odin).

keychain_get :: proc(name: string, allocator := context.allocator) -> (string, bool) {
	when ODIN_OS == .Windows do return win_keychain_get(name, allocator)
	cmd: []string
	when ODIN_OS == .Darwin {
		cmd = {"security", "find-generic-password", "-s", "oi", "-a", name, "-w"}
	} else {
		cmd = {"secret-tool", "lookup", "service", "oi", "account", name}
	}
	state, stdout, _, err := os.process_exec(os.Process_Desc{command = cmd}, context.temp_allocator)
	if err != nil || !state.success {
		return "", false
	}
	v := strings.trim_right(string(stdout), "\r\n")
	if v == "" {
		return "", false
	}
	return strings.clone(v, allocator), true
}

keychain_set :: proc(name, value: string) -> bool {
	when ODIN_OS == .Windows do return win_keychain_set(name, value)
	when ODIN_OS == .Darwin {
		state, _, _, err := os.process_exec(os.Process_Desc{command = {"security", "add-generic-password", "-U", "-s", "oi", "-a", name, "-w", value}}, context.temp_allocator)
		return err == nil && state.success
	} else {
		r, w, perr := os.pipe()
		if perr != nil do return false
		p, err := os.process_start(os.Process_Desc{command = {"secret-tool", "store", "--label", strings.concatenate({"oi: ", name}, context.temp_allocator), "service", "oi", "account", name}, stdin = r})
		os.close(r)
		if err != nil {
			os.close(w)
			return false
		}
		os.write(w, transmute([]u8)value)
		os.close(w)
		state, _ := os.process_wait(p)
		return state.success
	}
}

keychain_delete :: proc(name: string) -> bool {
	when ODIN_OS == .Windows do return win_keychain_delete(name)
	cmd: []string
	when ODIN_OS == .Darwin {
		cmd = {"security", "delete-generic-password", "-s", "oi", "-a", name}
	} else {
		cmd = {"secret-tool", "clear", "service", "oi", "account", name}
	}
	state, _, _, err := os.process_exec(os.Process_Desc{command = cmd}, context.temp_allocator)
	return err == nil && state.success
}

// Account names stored under service "oi", from one keychain query. Linux
// and Windows only: macOS has no cheap listing, so callers there check names one by one.
keychain_accounts :: proc(allocator := context.allocator) -> [dynamic]string {
	when ODIN_OS == .Windows do return win_keychain_accounts(allocator)
	out := make([dynamic]string, allocator)
	when ODIN_OS != .Darwin {
		state, stdout, stderr, err := os.process_exec(os.Process_Desc{command = {"secret-tool", "search", "--all", "service", "oi"}}, context.temp_allocator)
		if err != nil || !state.success do return out
		// secret-tool prints attributes to stderr and secrets to stdout
		_ = stdout
		for line in strings.split_lines(string(stderr), context.temp_allocator) {
			if strings.has_prefix(line, "attribute.account = ") {
				append(&out, strings.clone(strings.trim_space(line[len("attribute.account = "):]), allocator))
			}
		}
	}
	return out
}
