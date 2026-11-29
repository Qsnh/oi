#+build darwin
package harness

// macOS Seatbelt via /usr/bin/sandbox-exec: allow everything, then deny
// file writes outside the declared roots (and network when disabled).
// NOTE: written against the documented SBPL profile language; not yet
// exercised in CI.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

sandbox_available :: proc() -> bool {
	return os.exists("/usr/bin/sandbox-exec")
}

sandbox_describe :: proc() -> string {
	return sandbox_available() ? "Seatbelt (sandbox-exec)" : "none"
}

sandbox_apply_and_exec :: proc(pol: Sandbox_Policy, cmd: []string) -> string {
	posix.setsid()
	if !sandbox_available() {
		if pol.require do return "sandbox-exec not found and sandbox=require"
		return exec_argv(cmd)
	}
	b := strings.builder_make()
	strings.write_string(&b, "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write*\n")
	for r in pol.write_roots {
		fmt.sbprintf(&b, "  (subpath %q)\n", r)
	}
	strings.write_string(&b, "  (literal \"/dev/null\") (regex #\"^/dev/tty\") (regex #\"^/dev/fd/\"))\n")
	if !pol.network {
		strings.write_string(&b, "(deny network-outbound (remote ip))\n")
	}
	argv := make([dynamic]string)
	append(&argv, "/usr/bin/sandbox-exec", "-p", strings.to_string(b))
	for a in cmd do append(&argv, a)
	return exec_argv(argv[:])
}

@(private)
exec_argv :: proc(cmd: []string) -> string {
	argv := make([]cstring, len(cmd) + 1)
	for a, i in cmd do argv[i] = strings.clone_to_cstring(a)
	posix.execvp(argv[0], raw_data(argv))
	return fmt.tprintf("exec %s failed", cmd[0])
}
