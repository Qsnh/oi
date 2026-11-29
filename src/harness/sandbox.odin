package harness

// OS sandbox plane. Shell commands and stdio MCP servers never run directly:
// the kernel re-executes its own binary as `oi __sandbox <policy> -- cmd...`.
// That helper confines itself (Landlock on Linux; sandbox-exec on macOS) and
// then execs the real command, so the restriction is inherited by every
// descendant while the kernel process itself stays unrestricted.

import "core:fmt"
import "core:os"
import "core:strings"

Sandbox_Policy :: struct {
	write_roots: [dynamic]string,
	network:     bool,
	require:     bool,
}

sandbox_policy_for :: proc(k: ^Kernel, allocator := context.allocator) -> Sandbox_Policy {
	context.allocator = allocator
	p := Sandbox_Policy{network = k.cfg.network, require = k.cfg.sandbox == .Require}
	append(&p.write_roots, canonical_path(k.cfg.cwd, k.cfg.cwd))
	for r in k.cfg.write_roots {
		append(&p.write_roots, canonical_path(k.cfg.cwd, r))
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	append(&p.write_roots, canonical_path("/", tmp != "" ? tmp : "/tmp"))
	return p
}

// Builds the argv that runs `argv` inside the sandbox.
sandbox_wrap :: proc(k: ^Kernel, argv: []string, allocator := context.allocator) -> []string {
	if k.cfg.sandbox == .Off || k.self_exe == "" || (ODIN_OS != .Linux && ODIN_OS != .Darwin && k.cfg.sandbox != .Require) {
		return argv
	}
	pol := sandbox_policy_for(k, context.temp_allocator)
	out := make([dynamic]string, allocator)
	append(&out, k.self_exe, "__sandbox")
	for r in pol.write_roots {
		append(&out, "--write", strings.clone(r, allocator))
	}
	append(&out, "--net", pol.network ? "on" : "off")
	if pol.require do append(&out, "--require")
	append(&out, "--")
	for a in argv do append(&out, a)
	return out[:]
}

// Entry point of the `oi __sandbox` helper. Never returns on success.
sandbox_main :: proc(args: []string) -> int {
	pol: Sandbox_Policy
	i := 0
	for i < len(args) {
		a := args[i]
		if a == "--" {
			i += 1
			break
		}
		switch a {
		case "--write":
			if i + 1 < len(args) do append(&pol.write_roots, args[i + 1])
			i += 2
		case "--net":
			pol.network = i + 1 < len(args) && args[i + 1] == "on"
			i += 2
		case "--require":
			pol.require = true
			i += 1
		case:
			fmt.eprintfln("oi __sandbox: unknown flag %s", a)
			return 2
		}
	}
	cmd := args[i:]
	if len(cmd) == 0 {
		fmt.eprintln("oi __sandbox: missing command")
		return 2
	}
	if err := sandbox_apply_and_exec(pol, cmd); err != "" {
		fmt.eprintfln("oi sandbox: %s", err)
		return 126
	}
	return 127
}
