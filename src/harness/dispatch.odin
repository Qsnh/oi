package harness

// Tool dispatch. One entry point for every caller (native loop, Codemode
// scripts, plugins): resolve the tool, ask the capability gate, run it on
// the right plane, then redact secrets and taint-frame the output before it
// can re-enter model context.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"

Tool_Kind :: enum {
	Unknown,
	Core,
	Meta,
	Plugin,
	Mcp,
}

Resolved_Tool :: struct {
	kind:        Tool_Kind,
	class:       Tool_Class,
	name:        string,
	plugin_tool: int,    // index into k.registries.tools
	mcp_server:  string,
	mcp_tool:    string,
	taint:       bool,   // output is untrusted evidence
}

Dispatch_Origin :: enum {
	Loop,     // the native agent loop (tool_use from the model)
	Codemode, // an ephemeral Codemode isolate
	Plugin,   // a plugin calling oi.tools.call
}

Dispatch_Ctx :: struct {
	sid:      string,
	origin:   Dispatch_Origin,
	call_id:  string, // tool_use id when origin == .Loop
}

resolve_tool :: proc(k: ^Kernel, name: string) -> Resolved_Tool {
	switch name {
	case "read":  return {kind = .Core, class = .Read, name = name, taint = true}
	case "write", "edit": return {kind = .Core, class = .Write, name = name}
	case "bash":  return {kind = .Core, class = .Shell, name = name, taint = true}
	case "tool_search", "codemode":
		if k.meta_enabled do return {kind = .Meta, class = .Meta, name = name, taint = name == "codemode"}
	}
	if k.resolve_ext != nil {
		if r, ok := k.resolve_ext(k, name); ok do return r
	}
	return {kind = .Unknown, name = name}
}

@(private)
Tool_Pending :: struct {
	k:      ^Kernel,
	dc:     Dispatch_Ctx,
	tool:   Resolved_Tool,
	cont:   Cont,
	source: string,
	ran:    bool, // the tool actually executed (vs. denied / unknown)
}

// Starts a tool call; `cont` receives Result{ok=true, json={"content":..,"is_error":..}}.
// Plugin before_tool hooks run first (they may deny or rewrite the input);
// the capability gate always runs afterwards on whatever input survives.
start_tool :: proc(k: ^Kernel, dc: Dispatch_Ctx, name: string, input: json.Value, cont: Cont) {
	if k.before_tool != nil {
		st := new(Before_State, runtime.heap_allocator())
		st^ = Before_State{k = k, dc = dc, name = name, input = input, cont = cont}
		if k.before_tool(k, dc, name, input, Cont{before_tool_done, st}) do return
		free(st, runtime.heap_allocator())
	}
	start_tool_gated(k, dc, name, input, cont, "")
}

@(private)
Before_State :: struct {
	k:     ^Kernel,
	dc:    Dispatch_Ctx,
	name:  string,
	input: json.Value,
	cont:  Cont,
}

@(private)
before_tool_done :: proc(user: rawptr, r: Result) {
	st := (^Before_State)(user)
	defer free(st, runtime.heap_allocator())
	if !r.ok {
		// a throwing policy hook fails closed
		start_tool_gated(st.k, st.dc, st.name, st.input, st.cont, fmt.tprintf("before_tool hook failed: %s", first_line(r.json, 300)))
		return
	}
	v, _ := parse_json(r.json)
	if reason := obj_str(v, "deny"); reason != "" {
		start_tool_gated(st.k, st.dc, st.name, st.input, st.cont, fmt.tprintf("blocked by plugin policy: %s", reason))
		return
	}
	input, ok := obj_get(v, "input")
	if !ok do input = st.input
	start_tool_gated(st.k, st.dc, st.name, input, st.cont, "")
}

// Starts a tool on the next pump tick. Used by host functions so that tool
// dispatch (and any hook it triggers) never runs re-entrantly inside JS.
defer_start_tool :: proc(k: ^Kernel, dc: Dispatch_Ctx, name: string, input: json.Value, cont: Cont) {
	st := new(Before_State, runtime.heap_allocator())
	st^ = Before_State{k = k, dc = dc, name = name, input = input, cont = cont}
	complete(k, Cont{proc(user: rawptr, _: Result) {
		st := (^Before_State)(user)
		start_tool(st.k, st.dc, st.name, st.input, st.cont)
		free(st, runtime.heap_allocator())
	}, st}, {})
}

@(private)
start_tool_gated :: proc(k: ^Kernel, dc: Dispatch_Ctx, name: string, input: json.Value, cont: Cont, deny_reason: string) {
	tool := resolve_tool(k, name)
	pending := new(Tool_Pending)
	pending^ = Tool_Pending{k = k, dc = dc, tool = tool, cont = cont, source = strings.clone(name)}
	pc := Cont{finish_tool, pending}

	if k.replay != nil {
		// recorded results only; content is already framed as recorded
		complete(k, pc, replay_tool(k, dc, name, deny_reason))
		return
	}
	if tool.kind == .Unknown {
		complete(k, pc, {false, fmt.tprintf("unknown tool %q. Built-in tools: read, write, edit, bash%s", name, k.meta_enabled ? "; use tool_search to discover more" : "")})
		return
	}
	if _, is_obj := input.(json.Object); !is_obj {
		complete(k, pc, {false, "tool input must be a JSON object"})
		return
	}

	g := gate_check(k, tool.class, name, input)
	if deny_reason != "" {
		g = Gate_Result{.Deny, deny_reason, ""}
	}
	if g.decision == .Ask {
		ans := Ask_Answer.No
		if k.asker.fn != nil {
			ans = k.asker.fn(k.asker.user, dc.sid, name, g.summary)
		} else {
			g.reason = "this call needs approval but no interactive client is attached (use --yes or permission_mode=auto)"
		}
		switch ans {
		case .Always:
			k.always_allow[strings.clone(name, runtime.heap_allocator())] = {}
			g.decision = .Allow
		case .Yes:
			g.decision = .Allow
		case .No:
			g.decision = .Deny
			if g.reason == "" do g.reason = "the user denied this call"
		}
	}
	if g.decision == .Deny {
		emit(k, Update{kind = .Tool_Call, session_id = dc.sid, tool_id = dc.call_id, tool_name = name, text = tool_preview(name, input)})
		complete(k, pc, {false, fmt.tprintf("permission denied: %s", g.reason)})
		return
	}

	emit(k, Update{kind = .Tool_Call, session_id = dc.sid, tool_id = dc.call_id, tool_name = name, text = tool_preview(name, input)})
	pending.ran = true

	switch tool.kind {
	case .Core:
		cj := new(Core_Job)
		cj^ = Core_Job{name = tool.name, input = input, cwd = k.cfg.cwd}
		if tool.name == "bash" {
			cmd := obj_str(input, "command")
			timeout := int(obj_int(input, "timeout_ms", i64(k.cfg.bash_timeout_ms)))
			timeout = clamp(timeout, 1000, 30 * 60 * 1000)
			shell := "/bin/bash"
			when ODIN_OS != .Linux && ODIN_OS != .Darwin do shell = "sh"
			cj.bash = Bash_Params{
				cwd        = k.cfg.cwd,
				argv       = sandbox_wrap(k, []string{shell, "-c", cmd}),
				env        = k.child_env,
				timeout_ms = timeout,
				cancel     = &k.cancel,
			}
		}
		spawn_job(k, run_core_job, cj, pc)
	case .Meta, .Plugin, .Mcp:
		if k.start_ext == nil {
			complete(k, pc, {false, "tool plane not available"})
		} else {
			k.start_ext(k, dc, tool, input, pc)
		}
	case .Unknown:
	}
}

tool_preview :: proc(name: string, input: json.Value) -> string {
	switch name {
	case "read", "write", "edit": return obj_str(input, "path")
	case "bash":                  return first_line(obj_str(input, "command"), 200)
	case "codemode":              return first_line(obj_str(input, "code"), 200)
	case "tool_search":           return obj_str(input, "query")
	}
	return first_line(to_json(input, context.temp_allocator), 200)
}

@(private)
Core_Job :: struct {
	name:  string,
	input: json.Value,
	cwd:   string,
	bash:  Bash_Params,
}

@(private)
run_core_job :: proc(job: ^Job) -> Result {
	cj := (^Core_Job)(job.data)
	out: Tool_Output
	switch cj.name {
	case "read":  out = tool_read(cj.cwd, cj.input)
	case "write": out = tool_write(cj.cwd, cj.input)
	case "edit":  out = tool_edit(cj.cwd, cj.input)
	case "bash":  out = tool_bash(cj.bash)
	}
	return {!out.is_error, out.content}
}

// Main-thread post-processing shared by every tool kind.
@(private)
finish_tool :: proc(user: rawptr, r: Result) {
	p := (^Tool_Pending)(user)
	k := p.k
	content := redact(&k.secrets, r.json, context.temp_allocator)
	content = truncate_middle(content, MAX_TOOL_OUTPUT, context.temp_allocator)
	// Only results headed straight back to the model are framed. Codemode
	// scripts and plugins get raw results; their own output is framed as a
	// whole when it reaches the model.
	if p.tool.taint && p.ran && p.dc.origin == .Loop {
		content = taint_wrap(p.source, content, context.temp_allocator)
	}
	is_error := !r.ok
	emit(k, Update{kind = .Tool_Result, session_id = p.dc.sid, tool_id = p.dc.call_id, tool_name = p.source, text = content, is_error = is_error})
	if p.dc.origin != .Loop && p.dc.sid != "" {
		// Inner calls (Codemode / plugins) are still part of the audit trail.
		payload := fmt.tprintf(`{{"name":%s,"origin":%q,"is_error":%v,"content":%s}}`, json_quote(p.source, context.temp_allocator), p.dc.origin == .Codemode ? "codemode" : "plugin", is_error, json_quote(content, context.temp_allocator))
		event_append(&k.store, p.dc.sid, "inner_tool_call", payload, tainted = p.tool.taint)
	}
	out := fmt.tprintf(`{{"content":%s,"is_error":%v}}`, json_quote(content, context.temp_allocator), is_error)
	cont := p.cont
	free(p)
	if cont.fn != nil do cont.fn(cont.user, {true, out})
}
