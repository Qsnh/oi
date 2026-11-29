package harness

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private = "file")
cache_kernel :: proc(t: ^testing.T) -> ^Kernel {
	cfg := config_default()
	cfg.db_path = ":memory:"
	cfg.no_plugins = true
	k, err := kernel_open(cfg)
	testing.expect_value(t, err, "")
	return k
}

@(private = "file")
two_tools :: proc() -> json.Array {
	v, _ := parse_json(`[
	  {"name":"read","description":"r","input_schema":{"type":"object"}},
	  {"name":"word_count","description":"w","input_schema":{"type":"object"},"_deferred":true}]`)
	return v.(json.Array)
}

@(private = "file")
with_addition :: proc() -> json.Array {
	v, _ := parse_json(`[
	  {"role":"user","content":[{"type":"text","text":"hi"}]},
	  {"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"tool_search","input":{}}]},
	  {"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"found"}]},
	  {"role":"system","_tool_additions":["word_count"]}]`)
	return v.(json.Array)
}

@(private = "file")
build_body :: proc(k: ^Kernel, m: Model_Info, req: Llm_Request) -> (json.Value, Wire_Request) {
	w := anthropic_build(k, m, Credential{value = "x"}, req)
	v, _ := parse_json(w.body)
	return v, w
}

@(test)
test_anthropic_breakpoints :: proc(t: ^testing.T) {
	k := cache_kernel(t)
	defer kernel_close(k)
	m, _ := catalog_resolve(&k.catalog, "anthropic/claude-opus-5-5")
	req := Llm_Request{system = "S", messages = with_addition(), tools = two_tools()}

	v, _ := build_body(k, m, req)
	sys := obj_arr(v, "system")
	sc, has := obj_get(sys[0], "cache_control")
	testing.expect(t, has)
	testing.expect_value(t, obj_str(sc, "type"), "ephemeral")
	_, ttl := obj_get(sc, "ttl")
	testing.expect(t, !ttl)
	top, has_top := obj_get(v, "cache_control")
	testing.expect(t, has_top)
	testing.expect_value(t, obj_str(top, "type"), "ephemeral")

	k.cfg.prompt_cache = "1h" // both markers carry the same TTL (ordering rule)
	v1, _ := build_body(k, m, req)
	s1 := obj_arr(v1, "system")
	sc1, _ := obj_get(s1[0], "cache_control")
	top1, _ := obj_get(v1, "cache_control")
	testing.expect_value(t, obj_str(sc1, "ttl"), "1h")
	testing.expect_value(t, obj_str(top1, "ttl"), "1h")

	k.cfg.prompt_cache = "off"
	v2, _ := build_body(k, m, req)
	_, top2 := obj_get(v2, "cache_control")
	_, sys2 := obj_get(obj_arr(v2, "system")[0], "cache_control")
	testing.expect(t, !top2 && !sys2)
}

@(test)
test_inline_tool_additions :: proc(t: ^testing.T) {
	k := cache_kernel(t)
	defer kernel_close(k)
	req := Llm_Request{system = "S", messages = with_addition(), tools = two_tools()}

	// supported model: tools[] frozen, activation rendered in place
	m, _ := catalog_resolve(&k.catalog, "anthropic/claude-opus-5-5")
	v, w := build_body(k, m, req)
	tools := obj_arr(v, "tools")
	testing.expect_value(t, len(tools), 1)
	testing.expect_value(t, obj_str(tools[0], "name"), "read")
	_, leak := obj_get(tools[0], "_deferred")
	testing.expect(t, !leak)
	msgs := obj_arr(v, "messages")
	testing.expect_value(t, len(msgs), 4)
	testing.expect_value(t, obj_str(msgs[3], "role"), "system")
	add := obj_arr(msgs[3], "content")[0]
	testing.expect_value(t, obj_str(add, "type"), "tool_addition")
	tool, _ := obj_get(add, "tool")
	testing.expect_value(t, obj_str(tool, "type"), "tool_definition")
	def, _ := obj_get(tool, "definition")
	testing.expect_value(t, obj_str(def, "name"), "word_count")
	beta := ""
	for h in w.headers do if strings.has_prefix(h, "anthropic-beta:") do beta = h
	testing.expect(t, strings.contains(beta, INLINE_TOOLS_BETA))

	// other Anthropic-format endpoints: full tool list, no system message
	z := Model_Info{provider = "opencode", id = "claude-opus-5-5", api = .Anthropic_Messages, base_url = "https://x/v1", reasoning = true}
	v2, w2 := build_body(k, z, req)
	testing.expect_value(t, len(obj_arr(v2, "tools")), 2)
	testing.expect_value(t, len(obj_arr(v2, "messages")), 3)
	for h in w2.headers do testing.expect(t, !strings.contains(h, INLINE_TOOLS_BETA))
}

@(private = "file")
ev2 :: proc(kind, payload: string) -> Event {
	return Event{id = new_id("e_"), kind = kind, payload = payload}
}

@(test)
test_additions_placement :: proc(t: ^testing.T) {
	path := []Event{
		ev2("user", `{"text":"hi"}`),
		ev2("assistant", `{"src":"anthropic-messages|anthropic/claude-opus-5-5","content":[{"type":"tool_use","id":"t1","name":"tool_search","input":{}}]}`),
		ev2("tools_activated", `{"names":["word_count"]}`), // recorded mid-dispatch
		ev2("tool_result", `{"tool_use_id":"t1","content":"found"}`),
		ev2("assistant", `{"src":"anthropic-messages|anthropic/claude-opus-5-5","content":[{"type":"text","text":"done"}]}`),
	}
	msgs := build_messages(path)
	roles := make([dynamic]string, context.temp_allocator)
	for m in msgs do append(&roles, obj_str(m, "role"))
	testing.expect_value(t, strings.join(roles[:], ",", context.temp_allocator), "user,assistant,user,system,assistant")

	// trailing additions stay last even when user content is appended after
	tail := build_messages(path[:4])
	mb := Msg_Builder{msgs = tail}
	mb_push(&mb, "user", text_blocks("summarize"))
	r2 := make([dynamic]string, context.temp_allocator)
	for m in mb.msgs do append(&r2, obj_str(m, "role"))
	testing.expect_value(t, strings.join(r2[:], ",", context.temp_allocator), "user,assistant,user,system")
	testing.expect_value(t, len(obj_arr(mb.msgs[2], "content")), 2) // tool_result + summarize text merged
}

@(test)
test_completions_cache_hints :: proc(t: ^testing.T) {
	k := cache_kernel(t)
	defer kernel_close(k)
	k.current_sid = "s_session"
	msgs, _ := parse_json(`[{"role":"user","content":[{"type":"text","text":"hi"}]}]`)
	req := Llm_Request{system = "S", messages = msgs.(json.Array)}

	or := Model_Info{provider = "openrouter", id = "anthropic/claude-opus-5-5", api = .Openai_Completions, base_url = "https://openrouter.ai/api/v1"}
	v, _ := parse_json(completions_build(k, or, Credential{value = "x"}, req).body)
	ms := obj_arr(v, "messages")
	sys_parts := obj_arr(ms[0], "content")
	_, marked := obj_get(sys_parts[0], "cache_control")
	testing.expect(t, marked)
	user_parts := obj_arr(ms[1], "content")
	_, umarked := obj_get(user_parts[0], "cache_control")
	testing.expect(t, umarked)

	other := Model_Info{provider = "openrouter", id = "qwen/qwen3", api = .Openai_Completions, base_url = "https://openrouter.ai/api/v1"}
	v2, _ := parse_json(completions_build(k, other, Credential{value = "x"}, req).body)
	_, is_str := obj_get(obj_arr(v2, "messages")[0], "content")
	testing.expect(t, is_str && obj_str(obj_arr(v2, "messages")[0], "content") == "S") // untouched

	oa := Model_Info{provider = "openai", id = "gpt-x", api = .Openai_Completions, base_url = "https://api.openai.com/v1"}
	v3, _ := parse_json(completions_build(k, oa, Credential{value = "x"}, req).body)
	testing.expect_value(t, obj_str(v3, "prompt_cache_key"), "s_session")
}
