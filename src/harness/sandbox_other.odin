#+build !linux
#+build !darwin
package harness

// No OS sandbox backend yet (Windows AppContainer / Job Objects are future
// work). sandbox=require refuses to run shell and MCP children here.

sandbox_available :: proc() -> bool { return false }

sandbox_describe :: proc() -> string { return "none (unsupported OS)" }

sandbox_apply_and_exec :: proc(pol: Sandbox_Policy, cmd: []string) -> string {
	return "the OS sandbox helper is not supported on this platform"
}
