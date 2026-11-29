package harness

// `oi replay`: open-loop re-execution of a recorded session against
// different plugin sets. Model turns come from the recording (in order) and
// loop tool calls are answered with their recorded results, so nothing
// touches the network or the filesystem. What varies is everything the
// harness controls: system prompt sections, before_model transforms,
// before_tool policy, compaction. Each variant runs in an in-memory store.

import "base:runtime"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:strings"

Replay_State :: struct {
	assistants:   [dynamic]json.Value,       // recorded assistant payloads, in order
	results:      map[string]string,         // tool_use_id -> recorded tool_result payload JSON
	next:         int,
	// metrics
	calls:        int,
	req_bytes:    int,
	max_bytes:    int,
	system_bytes: int,
	blocked:      int,
	compactions:  int,
	hashes:       [dynamic]string,           // per model call: hash of the messages sent
}

Replay_Metrics :: struct {
	label:  string,
	state:  ^Replay_State,
	err:    string,
	turns:  int,
}

replay_main :: proc(k: ^Kernel, sid: string, plugins_a, plugins_b: []string, has_vs: bool) -> int {
	info, ok := session_get(&k.store, sid)
	if !ok {
		fmt.eprintln("oi replay: no such session")
		return 1
	}
	path := event_path(&k.store, info.head)
	n_users := 0
	recorded_in: i64 = 0
	n_assist := 0
	for ev in path {
		if ev.kind == "user" do n_users += 1
		if ev.kind == "assistant" {
			n_assist += 1
			recorded_in += ev.tokens_in
		}
	}
	if n_users == 0 {
		fmt.eprintln("oi replay: the session has no user turns on its current branch")
		return 1
	}
	fmt.printfln("replaying %s: %d user turn%s, %d model calls on the recorded branch", info.id, n_users, n_users == 1 ? "" : "s", n_assist)

	a := replay_run(k, path[:], plugins_a, len(plugins_a) == 0 && !has_vs ? "configured plugins" : label_for(plugins_a))
	results := make([dynamic]Replay_Metrics)
	append(&results, a)
	if has_vs {
		append(&results, replay_run(k, path[:], plugins_b, label_for(plugins_b)))
	}

	fmt.println()
	fmt.printf("%-26s", "")
	for r in results do fmt.printf("  %-24s", first_line(r.label, 24))
	fmt.println()
	row :: proc(name: string, results: []Replay_Metrics, f: proc(m: Replay_Metrics) -> string) {
		fmt.printf("%-26s", name)
		for r in results do fmt.printf("  %-24s", f(r))
		fmt.println()
	}
	row("model calls", results[:], proc(m: Replay_Metrics) -> string { return fmt.tprint(m.state.calls) })
	row("context sent (≈tokens)", results[:], proc(m: Replay_Metrics) -> string { return fmt.tprint(approx_tokens(m.state.req_bytes)) })
	row("largest request (≈tok)", results[:], proc(m: Replay_Metrics) -> string { return fmt.tprint(approx_tokens(m.state.max_bytes)) })
	row("system prompt (≈tokens)", results[:], proc(m: Replay_Metrics) -> string { return fmt.tprint(approx_tokens(m.state.system_bytes)) })
	row("tool calls blocked", results[:], proc(m: Replay_Metrics) -> string { return fmt.tprint(m.state.blocked) })
	row("compactions", results[:], proc(m: Replay_Metrics) -> string { return fmt.tprint(m.state.compactions) })
	row("status", results[:], proc(m: Replay_Metrics) -> string { return m.err == "" ? "ok" : first_line(m.err, 24) })
	if recorded_in > 0 {
		fmt.printfln("%-26s  %d (from usage on the recorded branch)", "recorded input tokens", recorded_in)
	}
	if has_vs {
		ha, hb := results[0].state.hashes, results[1].state.hashes
		div := -1
		for i in 0 ..< min(len(ha), len(hb)) {
			if ha[i] != hb[i] {
				div = i
				break
			}
		}
		if div < 0 && len(ha) != len(hb) do div = min(len(ha), len(hb))
		if div < 0 {
			fmt.println("\ncontexts identical at every model call")
		} else {
			fmt.printfln("\nfirst divergence: model call #%d (the two variants sent different context from there on)", div + 1)
		}
	}
	for r in results do if r.err != "" do return 1
	return 0
}

@(private)
label_for :: proc(files: []string) -> string {
	if len(files) == 0 do return "no plugins"
	names := make([dynamic]string, context.temp_allocator)
	for f in files do append(&names, filepath.base(f))
	return strings.join(names[:], "+")
}

@(private)
replay_run :: proc(base: ^Kernel, path: []Event, plugins: []string, label: string) -> Replay_Metrics {
	cfg := base.cfg
	cfg.db_path = ":memory:"
	cfg.provider = "" // never contacted: the replay provider answers first
	cfg.mode = .Auto
	clear_plugins := make([dynamic]string)
	if len(plugins) > 0 {
		cfg.no_plugins = true // only the files given for this variant
	}
	cfg.plugin_dirs = clear_plugins
	m := Replay_Metrics{label = label}
	k, err := kernel_open(cfg)
	if err != "" {
		m.err = err
		m.state = new(Replay_State)
		return m
	}
	defer kernel_close(k)
	// Replay state outlives every loop step: heap-backed containers only.
	heap := runtime.heap_allocator()
	st := new(Replay_State, heap)
	st.assistants = make([dynamic]json.Value, heap)
	st.results = make(map[string]string, heap)
	st.hashes = make([dynamic]string, heap)
	m.state = st
	k.replay = st
	for ev in path {
		switch ev.kind {
		case "assistant":
			v, _ := parse_json(ev.payload)
			append(&st.assistants, v)
		case "tool_result":
			v, _ := parse_json(ev.payload)
			st.results[strings.clone(obj_str(v, "tool_use_id"))] = strings.clone(ev.payload)
		}
	}
	if e := plane_start(k); e != "" {
		m.err = e
		return m
	}
	for f in plugins {
		if e := plane_load_file(k, f); e != "" {
			m.err = e
			return m
		}
	}
	sid, _ := session_create(&k.store, cfg.cwd)
	for ev in path {
		if ev.kind != "user" do continue
		v, _ := parse_json(ev.payload)
		m.turns += 1
		res := kernel_prompt(k, sid, obj_str(v, "text"))
		if res.err != "" {
			m.err = res.err
			break
		}
	}
	return m
}

// Model side of a replay: the next recorded assistant turn.
replay_complete :: proc(k: ^Kernel, req: Llm_Request) -> Llm_Result {
	st := k.replay
	res: Llm_Result
	adapter, _ := wire_adapter(k.model.api)
	if k.model.api == .Unsupported do adapter, _ = wire_adapter(.Anthropic_Messages)
	body := adapter.build(k, k.model, Credential{value = "replay"}, req).body
	res.request_bytes = len(body)
	if req.purpose == .Compaction {
		st.compactions += 1
		append(&res.content, text_blocks("[replay: synthetic compaction summary]")[0])
		res.stop_reason = "end_turn"
		return res
	}
	st.calls += 1
	st.req_bytes += len(body)
	st.max_bytes = max(st.max_bytes, len(body))
	st.system_bytes = max(st.system_bytes, len(req.system))
	digest := hash.hash_string(.SHA256, to_json(json.Value(req.messages), context.temp_allocator), context.temp_allocator)
	append(&st.hashes, strings.clone(string(hex.encode(digest[:8], context.temp_allocator)), runtime.heap_allocator()))
	if st.next >= len(st.assistants) {
		res.err = "replay: the variant made more model calls than were recorded"
		return res
	}
	v := st.assistants[st.next]
	st.next += 1
	res.content = obj_arr(v, "content")
	res.stop_reason = obj_str(v, "stop_reason")
	res.model = obj_str(v, "model")
	res.tokens_in = i64(approx_tokens(len(body)))
	return res
}

// Tool side of a replay: the recorded result, after policy hooks have run.
replay_tool :: proc(k: ^Kernel, dc: Dispatch_Ctx, name: string, deny_reason: string) -> Result {
	st := k.replay
	if deny_reason != "" {
		st.blocked += 1
		return {false, fmt.tprintf("permission denied: %s", deny_reason)}
	}
	if dc.origin != .Loop {
		return {false, "replay: inner tool calls are not re-executed"}
	}
	payload, ok := st.results[dc.call_id]
	if !ok do return {false, "replay: no recorded result for this call"}
	v, _ := parse_json(payload, context.temp_allocator)
	return {!obj_bool(v, "is_error"), obj_str(v, "content")}
}
