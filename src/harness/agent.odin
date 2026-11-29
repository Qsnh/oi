package harness

// The native agent loop. Each step rebuilds the model context from the
// event path (so rewinds, branches and resumes need no extra state), lets
// plugins transform it, streams one model turn, records it, and runs every
// requested tool in parallel through the dispatcher.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

Turn_Result :: struct {
	stop_reason: string, // end_turn | refusal | max_tokens | max_steps | cancelled | error
	err:         string,
	steps:       int,
	tokens_in:   i64,
	tokens_out:  i64,
	cache_read:  i64, // input tokens served from the prompt cache
	cost_usd:    f64,
}

BASE_PROMPT :: `You are oi, a coding agent working in the user's repository through a terminal harness.
Work autonomously: inspect the code, make focused changes, and verify them (build, run, test) before you report back. Prefer the edit tool for changes to existing files. Keep the final reply short: what changed, how you verified it, anything left open.`

// Appends a human message and runs the loop until the model ends its turn.
kernel_prompt :: proc(k: ^Kernel, sid: string, text: string) -> Turn_Result {
	sync.atomic_store(&k.cancel, false)
	delete(k.current_sid)
	k.current_sid = strings.clone(sid)
	plane_announce(k, sid)
	payload := fmt.tprintf(`{{"text":%s}}`, json_quote(text, context.temp_allocator))
	if _, err := event_append(&k.store, sid, "user", payload); err != "" {
		return {stop_reason = "error", err = err}
	}
	session_set_title(&k.store, sid, first_line(text, 80))
	res := run_loop(k, sid)
	emit(k, Update{kind = .Turn_End, session_id = sid, text = res.stop_reason, is_error = res.err != ""})
	return res
}

run_loop :: proc(k: ^Kernel, sid: string) -> Turn_Result {
	outer := context.allocator
	total: Turn_Result
	for step in 0 ..< k.cfg.max_steps {
		if sync.atomic_load(&k.cancel) {
			return {stop_reason = "cancelled", steps = step}
		}
		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {
			return {stop_reason = "error", err = "out of memory"}
		}
		context.allocator = virtual.arena_allocator(&arena)
		defer virtual.arena_destroy(&arena)

		r, done := loop_step(k, sid)
		r.steps = step + 1
		total.tokens_in += r.tokens_in
		total.tokens_out += r.tokens_out
		total.cache_read += r.cache_read
		total.cost_usd += r.cost_usd
		r.tokens_in, r.tokens_out, r.cache_read, r.cost_usd = total.tokens_in, total.tokens_out, total.cache_read, total.cost_usd
		// The result must outlive this step's arena.
		r.stop_reason = strings.clone(r.stop_reason, outer)
		r.err = strings.clone(r.err, outer)
		free_all(context.temp_allocator)
		if done do return r
	}
	total.stop_reason = "max_steps"
	total.steps = k.cfg.max_steps
	return total
}

@(private)
loop_step :: proc(k: ^Kernel, sid: string) -> (Turn_Result, bool) {
	info, ok := session_get(&k.store, sid)
	if !ok do return {stop_reason = "error", err = "session vanished"}, true
	path := event_path(&k.store, info.head)

	if maybe_compact(k, sid, path[:]) {
		info, _ = session_get(&k.store, sid)
		path = event_path(&k.store, info.head)
	}

	messages := build_messages(path[:])
	if k.transform_messages != nil {
		messages = k.transform_messages(k, sid, messages)
	}
	req := Llm_Request{
		system   = system_prompt(k),
		messages = messages,
		tools    = active_tools(k, path[:]),
	}
	res := llm_complete(k, req, Llm_Callbacks{
		user = &Stream_Ctx{k, sid},
		on_text = proc(user: rawptr, s: string) {
			c := (^Stream_Ctx)(user)
			emit(c.k, Update{kind = .Text, session_id = c.sid, text = s})
		},
		on_thinking = proc(user: rawptr, s: string) {
			c := (^Stream_Ctx)(user)
			emit(c.k, Update{kind = .Thinking, session_id = c.sid, text = s})
		},
	})
	if res.err != "" {
		if res.err == "cancelled" do return {stop_reason = "cancelled"}, true
		emit(k, Update{kind = .Error, session_id = sid, text = res.err, is_error = true})
		return {stop_reason = "error", err = res.err}, true
	}

	// Record the assistant turn verbatim (thinking blocks and signatures
	// included: they must be echoed back unchanged).
	msg := make(json.Object)
	msg["content"] = res.content
	msg["stop_reason"] = json.String(res.stop_reason)
	msg["model"] = json.String(res.model)
	msg["id"] = json.String(res.id)
	// provenance: which API/provider/model produced (and may replay) the
	// opaque reasoning artifacts in this turn
	msg["src"] = json.String(model_src(k.model))
	usage := make(json.Object)
	usage["input_tokens"] = json.Integer(res.tokens_in)
	usage["output_tokens"] = json.Integer(res.tokens_out)
	usage["cache_read_input_tokens"] = json.Integer(res.cache_read)
	usage["cache_creation_input_tokens"] = json.Integer(res.cache_write)
	if res.cost_usd > 0 do usage["cost_usd"] = json.Float(res.cost_usd)
	msg["usage"] = usage
	if len(res.invalid_inputs) > 0 {
		inv := make(json.Object)
		for id, raw in res.invalid_inputs do inv[id] = json.String(raw)
		msg["invalid_inputs"] = inv
	}
	if _, err := event_append(&k.store, sid, "assistant", to_json(msg), tokens_in = res.tokens_in, tokens_out = res.tokens_out); err != "" {
		return {stop_reason = "error", err = err}, true
	}

	usage_only := Turn_Result{tokens_in = res.tokens_in, tokens_out = res.tokens_out, cache_read = res.cache_read, cost_usd = res.cost_usd}
	switch res.stop_reason {
	case "refusal":
		emit(k, Update{kind = .Notice, session_id = sid, text = "the model declined this request (stop_reason: refusal)"})
		r := usage_only
		r.stop_reason = "refusal"
		return r, true
	case "pause_turn":
		return usage_only, false // server paused a long turn: send it back to continue
	}

	uses := tool_uses(effective_content(res.content))
	if len(uses) == 0 {
		r := usage_only
		r.stop_reason = res.stop_reason
		return r, true
	}

	// Run every tool_use in parallel; results are recorded in request order
	// so the history is deterministic regardless of completion order.
	slots := make([]Tool_Slot, len(uses))
	remaining := len(uses)
	all_done := false
	for u, i in uses {
		slots[i] = Tool_Slot{id = obj_str(u, "id"), name = obj_str(u, "name"), remaining = &remaining, all_done = &all_done}
		input, _ := obj_get(u, "input")
		if raw, bad := res.invalid_inputs[slots[i].id]; bad {
			slots[i].result = fmt.aprintf(`{{"content":%s,"is_error":true}}`, json_quote(fmt.tprintf("INVALID_JSON: the tool input could not be parsed (%d bytes received). Re-issue the call with valid JSON.", len(raw))))
			slot_done(&slots[i], {})
			continue
		}
		if res.stop_reason == "max_tokens" {
			slots[i].result = fmt.aprintf(`{{"content":"the response hit max_tokens before this tool call was complete; it was not executed. Re-issue it.","is_error":true}}`)
			slot_done(&slots[i], {})
			continue
		}
		start_tool(k, Dispatch_Ctx{sid = sid, origin = .Loop, call_id = slots[i].id}, slots[i].name, input, Cont{slot_cont, &slots[i]})
	}
	if !all_done && !pump_until(k, &all_done) {
		return {stop_reason = "error", err = "tool calls stalled (an awaited promise can never settle)"}, true
	}
	for s in slots {
		v, _ := parse_json(s.result)
		payload := fmt.tprintf(`{{"tool_use_id":%s,"name":%s,"content":%s,"is_error":%v}}`,
			json_quote(s.id, context.temp_allocator), json_quote(s.name, context.temp_allocator),
			json_quote(obj_str(v, "content"), context.temp_allocator), obj_bool(v, "is_error"))
		event_append(&k.store, sid, "tool_result", payload, tainted = true)
	}
	if sync.atomic_load(&k.cancel) {
		r := usage_only
		r.stop_reason = "cancelled"
		return r, true
	}
	return usage_only, false
}

@(private)
Stream_Ctx :: struct {
	k:   ^Kernel,
	sid: string,
}

@(private)
Tool_Slot :: struct {
	id, name:  string,
	result:    string,
	remaining: ^int,
	all_done:  ^bool,
}

@(private)
slot_cont :: proc(user: rawptr, r: Result) {
	s := (^Tool_Slot)(user)
	s.result = strings.clone(r.json)
	slot_done(s, r)
}

@(private)
slot_done :: proc(s: ^Tool_Slot, _: Result) {
	s.remaining^ -= 1
	if s.remaining^ == 0 do s.all_done^ = true
}

// After a server-side fallback, thinking / tool_use blocks that precede the
// last `fallback` block belong to the declined attempt: they are neither
// executed nor echoed back. The fallback block itself stays in place.
effective_content :: proc(content: json.Array) -> json.Array {
	last_fb := -1
	for b, i in content {
		if obj_str(b, "type") == "fallback" do last_fb = i
	}
	if last_fb < 0 do return content
	out := make(json.Array)
	for b, i in content {
		t := obj_str(b, "type")
		if i < last_fb && (t == "thinking" || t == "redacted_thinking" || t == "tool_use" || t == "server_tool_use") {
			continue
		}
		append(&out, b)
	}
	return out
}

tool_uses :: proc(content: json.Array) -> json.Array {
	out := make(json.Array)
	for b in content {
		if obj_str(b, "type") == "tool_use" do append(&out, b)
	}
	return out
}

// ---- context reconstruction -------------------------------------------------------

@(private)
Msg_Builder :: struct {
	msgs:      json.Array,
	pending:   [dynamic]string, // tool_use ids still waiting for a result
	additions: [dynamic]string, // tools activated by tool_search, not yet announced
}

// Announces tools activated since the last model turn as a canonical
// {"role":"system","_tool_additions":[names]} message. It sits after the
// tool results of the turn that called tool_search, i.e. right before the
// next assistant turn (or last). Adapters that support mid-conversation tool
// additions render it; the rest drop it and send the full tool list.
@(private)
mb_flush_additions :: proc(b: ^Msg_Builder) {
	if len(b.additions) == 0 do return
	mb_flush_pending(b)
	names := make(json.Array)
	for n in b.additions do append(&names, json.String(n))
	clear(&b.additions)
	m := make(json.Object)
	m["role"] = json.String("system")
	m["_tool_additions"] = names
	append(&b.msgs, m)
}

@(private)
mb_push :: proc(b: ^Msg_Builder, role: string, blocks: json.Array) {
	if len(blocks) == 0 do return
	if role == "assistant" do mb_flush_additions(b)
	// A user turn may not follow a system message: keep a trailing
	// additions message last by inserting the user content before it.
	if role == "user" {
		if n := len(b.msgs); n > 0 && obj_str(b.msgs[n - 1], "role") == "system" {
			sys := b.msgs[n - 1]
			pop(&b.msgs)
			mb_push(b, role, blocks)
			append(&b.msgs, sys)
			return
		}
	}
	if role != "user" || !all_tool_results(blocks) {
		mb_flush_pending(b)
	}
	if n := len(b.msgs); n > 0 {
		last := b.msgs[n - 1].(json.Object)
		if last["role"].(json.String) == role {
			arr := last["content"].(json.Array)
			for blk in blocks do append(&arr, blk)
			last["content"] = arr
			b.msgs[n - 1] = last
			return
		}
	}
	m := make(json.Object)
	m["role"] = json.String(role)
	m["content"] = blocks
	append(&b.msgs, m)
}

@(private)
all_tool_results :: proc(blocks: json.Array) -> bool {
	for blk in blocks {
		if obj_str(blk, "type") != "tool_result" do return false
	}
	return true
}

// A tool_use without a recorded result (process killed mid-tool, or a
// rewind onto an assistant event) gets a synthetic error result so the
// history stays valid.
@(private)
mb_flush_pending :: proc(b: ^Msg_Builder) {
	if len(b.pending) == 0 do return
	blocks := make(json.Array)
	for id in b.pending {
		blocks_append_result(&blocks, id, "no result was recorded for this call (interrupted)", true)
	}
	clear(&b.pending)
	mb_push(b, "user", blocks)
}

@(private)
blocks_append_result :: proc(blocks: ^json.Array, id, content: string, is_error: bool) {
	o := make(json.Object)
	o["type"] = json.String("tool_result")
	o["tool_use_id"] = json.String(id)
	o["content"] = json.String(content)
	if is_error do o["is_error"] = json.Boolean(true)
	append(blocks, o)
}

text_blocks :: proc(text: string) -> json.Array {
	o := make(json.Object)
	o["type"] = json.String("text")
	o["text"] = json.String(text)
	arr := make(json.Array)
	append(&arr, o)
	return arr
}

build_messages :: proc(path: []Event) -> json.Array {
	b: Msg_Builder
	start := 0
	// The latest compaction replaces everything before its keep_from event.
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i].kind != "compaction" do continue
		v, _ := parse_json(path[i].payload)
		keep := obj_str(v, "keep_from")
		start = i + 1
		if keep != "" {
			for j in 0 ..< i {
				if path[j].id == keep {
					start = j
					break
				}
			}
		}
		mb_push(&b, "user", text_blocks(fmt.aprintf("<conversation-summary>\nThe earlier part of this conversation was compacted. Summary:\n%s\n</conversation-summary>", obj_str(v, "summary"))))
		// events between keep_from and the compaction are replayed below;
		// skip the compaction event itself
		path_after := make([dynamic]Event)
		for j in start ..< len(path) {
			if j != i do append(&path_after, path[j])
		}
		append_events(&b, path_after[:])
		mb_flush_pending(&b)
		mb_flush_additions(&b)
		return b.msgs
	}
	append_events(&b, path[start:])
	mb_flush_pending(&b)
	mb_flush_additions(&b)
	return b.msgs
}

@(private)
append_events :: proc(b: ^Msg_Builder, events: []Event) {
	for ev in events {
		switch ev.kind {
		case "user", "steer":
			v, _ := parse_json(ev.payload)
			mb_push(b, "user", text_blocks(obj_str(v, "text")))
		case "assistant":
			v, _ := parse_json(ev.payload)
			if obj_str(v, "stop_reason") == "refusal" {
				continue // discard declined partial output
			}
			content := effective_content(obj_arr(v, "content"))
			if len(content) == 0 do continue
			mb_push(b, "assistant", content)
			// tag the message with its producer (adapters strip "_" keys)
			last := b.msgs[len(b.msgs) - 1].(json.Object)
			if _, tagged := last["_src"]; !tagged {
				src := obj_str(v, "src")
				if src == "" do src = strings.concatenate({"anthropic-messages|anthropic/", obj_str(v, "model")}) // pre-provenance events
				last["_src"] = json.String(src)
				b.msgs[len(b.msgs) - 1] = last
			}
			for blk in content {
				if obj_str(blk, "type") == "tool_use" do append(&b.pending, obj_str(blk, "id"))
			}
		case "tools_activated":
			v, _ := parse_json(ev.payload)
			for n in obj_arr(v, "names") {
				if s, ok := n.(json.String); ok do append(&b.additions, s)
			}
		case "tool_result":
			v, _ := parse_json(ev.payload)
			id := obj_str(v, "tool_use_id")
			found := false
			for p, i in b.pending {
				if p == id {
					ordered_remove(&b.pending, i)
					found = true
					break
				}
			}
			if !found do continue // orphaned result (rewound past its tool_use)
			blocks := make(json.Array)
			blocks_append_result(&blocks, id, obj_str(v, "content"), obj_bool(v, "is_error"))
			mb_push(b, "user", blocks)
		}
	}
}

// ---- compaction -------------------------------------------------------------------

COMPACT_PROMPT :: `Do not call any tools for this request. Summarize this conversation so it can continue in a fresh context. Include: the user's goals and constraints, decisions made, files read or changed (with paths), commands run and their outcomes, the current state of the work, and the immediate next steps. Be specific and dense; omit pleasantries.`

// Event-sourced compaction: when the last model call's input crossed the
// threshold, append a `compaction` event holding a model-written summary.
// History is never rewritten; build_messages starts from the summary.
maybe_compact :: proc(k: ^Kernel, sid: string, path: []Event) -> bool {
	last_in: i64 = 0
	last_assistant := ""
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i].kind == "compaction" do return false // nothing new since
		if path[i].kind == "assistant" {
			last_in = path[i].tokens_in
			last_assistant = path[i].id
			break
		}
	}
	if last_in < i64(k.cfg.compact_threshold) do return false

	emit(k, Update{kind = .Notice, session_id = sid, text = fmt.tprintf("compacting context (%d input tokens)", last_in)})
	// Same system prompt, tools and history as the loop's own requests, with
	// the instruction appended: the summary call reads the cached prefix
	// instead of paying for the whole conversation again.
	msgs := build_messages(path)
	mb := Msg_Builder{msgs = msgs}
	mb_push(&mb, "user", text_blocks(COMPACT_PROMPT))
	res := llm_complete(k, Llm_Request{purpose = .Compaction, system = system_prompt(k), messages = mb.msgs, tools = active_tools(k, path), max_tokens = 16000}, {})
	if res.err != "" {
		emit(k, Update{kind = .Notice, session_id = sid, text = fmt.tprintf("compaction failed: %s", res.err)})
		return false
	}
	summary := strings.builder_make()
	for blk in res.content {
		if obj_str(blk, "type") == "text" do strings.write_string(&summary, obj_str(blk, "text"))
	}
	payload := fmt.tprintf(`{{"summary":%s,"keep_from":%s,"replaced_tokens":%d}}`,
		json_quote(strings.to_string(summary), context.temp_allocator), json_quote(last_assistant, context.temp_allocator), last_in)
	event_append(&k.store, sid, "compaction", payload, tokens_in = res.tokens_in, tokens_out = res.tokens_out)
	return true
}

// ---- prompt & tool surface ---------------------------------------------------------

system_prompt :: proc(k: ^Kernel) -> string {
	b := strings.builder_make()
	strings.write_string(&b, BASE_PROMPT)
	strings.write_string(&b, "\n\n")
	strings.write_string(&b, TAINT_POLICY)
	if k.meta_enabled {
		strings.write_string(&b, "\n\nOnly a few tools are loaded up front. Call tool_search to discover more (plugin and MCP tools); found tools become callable on your next turn. Use codemode to chain several tool calls, loops, or filtering in one step.")
	}
	// The date is the session's start date, not today's: the system prompt
	// sits at the front of the cached prefix and must not change mid-session.
	t := time.now()
	if info, ok := session_get(&k.store, k.current_sid); ok && info.created_ns > 0 {
		t = time.unix(0, info.created_ns)
	}
	y, mon, d := time.date(t)
	fmt.sbprintf(&b, "\n\n<env>\ncwd: %s\nplatform: %v\ndate: %04d-%02d-%02d\nsandbox: %s, network %s\n", k.cfg.cwd, ODIN_OS, y, int(mon), d, k.cfg.sandbox == .Off ? "off" : sandbox_describe(), k.cfg.network ? "on" : "off")
	// the bash tool runs PowerShell on Windows without Git for Windows
	when ODIN_OS == .Windows do fmt.sbprintf(&b, "shell: %s\n", shell_name())
	strings.write_string(&b, "</env>")

	for p in ([]string{pjoin({config_home_dir(), "AGENTS.md"}, context.temp_allocator), pjoin({k.cfg.cwd, "AGENTS.md"}, context.temp_allocator)}) {
		if data, err := os.read_entire_file(p, context.temp_allocator); err == nil {
			fmt.sbprintf(&b, "\n\n<agents-md path=%q>\n%s\n</agents-md>", p, string(data))
		}
	}
	if k.extra_prompt != nil {
		k.extra_prompt(k, &b)
	}
	return strings.to_string(b)
}

// Turn-1 surface: the four core tools (+ the two meta tools once the
// QuickJS plane is up), plus anything tool_search activated on this path.
active_tools :: proc(k: ^Kernel, path: []Event) -> json.Array {
	core, _ := parse_json(CORE_TOOLS_SCHEMA)
	tools := core.(json.Array)
	if k.extra_tools != nil {
		k.extra_tools(k, path, &tools)
	}
	return tools
}
