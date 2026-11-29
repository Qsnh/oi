package harness

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private = "file")
test_catalog :: proc() -> Catalog {
	cat: Catalog
	catalog_init(&cat)
	doc, _ := parse_json(`{
	  "opencode": {"name":"OpenCode","npm":"@ai-sdk/openai-compatible","api":"https://opencode.ai/inference/openai/v1","env":["OPENCODE_API_KEY"],"models":{
	    "gpt-z":    {"name":"GPT Z","reasoning":true,"limit":{"context":400000,"output":64000},"provider":{"npm":"@ai-sdk/openai","api":"https://opencode.ai/inference/openai/v1"}},
	    "gem-z":    {"name":"Gem Z","provider":{"npm":"@ai-sdk/google","api":"https://opencode.ai/inference/google/v1beta"}},
	    "free-z":   {"name":"Free","cost":{"input":0,"output":0}},
	    "old-z":    {"name":"Old","status":"deprecated"}}},
	  "groq": {"npm":"@ai-sdk/groq","env":["GROQ_API_KEY"],"models":{"llama-z":{"limit":{"context":131072,"output":8192}}}},
	  "weird": {"npm":"@someone/custom-sdk","models":{"x":{}}}
	}`)
	catalog_merge_models_dev(&cat, doc)
	return cat
}

@(test)
test_catalog_resolution :: proc(t: ^testing.T) {
	cat := test_catalog()
	m, ok := catalog_resolve(&cat, "anthropic/claude-opus-5-5")
	testing.expect(t, ok)
	testing.expect_value(t, m.api, Wire_Api.Anthropic_Messages)
	testing.expect_value(t, m.base_url, "https://api.anthropic.com/v1")
	testing.expect_value(t, m.cost.input, 4.0)

	// bare ids prefer the first-party provider
	b, bok := catalog_resolve(&cat, "claude-opus-5-5")
	testing.expect(t, bok)
	testing.expect_value(t, b.provider, "anthropic")

	// a gateway model is routed per model (OpenCode Zen)
	z, _ := catalog_resolve(&cat, "opencode/gpt-z")
	testing.expect_value(t, z.api, Wire_Api.Openai_Responses)
	testing.expect_value(t, z.context_window, 400000)
	g, _ := catalog_resolve(&cat, "opencode/gem-z")
	testing.expect_value(t, g.api, Wire_Api.Google_Generative)
	testing.expect_value(t, g.base_url, "https://opencode.ai/inference/google/v1beta")
	f, _ := catalog_resolve(&cat, "opencode/free-z")
	testing.expect_value(t, f.api, Wire_Api.Openai_Completions)

	// npm package -> wire API; unknown SDK without a URL is unsupported
	q, _ := catalog_resolve(&cat, "groq/llama-z")
	testing.expect_value(t, q.api, Wire_Api.Openai_Completions)
	testing.expect_value(t, q.base_url, "https://api.groq.com/openai/v1")
	w, _ := catalog_resolve(&cat, "weird/x")
	testing.expect_value(t, w.api, Wire_Api.Unsupported)

	_, dep := catalog_resolve(&cat, "opencode/old-z")
	testing.expect(t, dep) // deprecated entries are skipped, but the id still resolves with defaults
	_, missing := catalog_resolve(&cat, "nope/x")
	testing.expect(t, !missing)
}

@(test)
test_catalog_user_providers :: proc(t: ^testing.T) {
	cat := test_catalog()
	cfg, _ := parse_json(`{"vllm": {"api":"openai-completions","base_url":"http://gpu:8000/v1/","api_key":{"env":"VLLM_KEY"},"headers":{"X-Team":"a"},
	  "models":{"qwen":{"context":262144,"max_output":32768,"reasoning":true,"cost":{"input":0.5,"output":1}}}}}`)
	testing.expect_value(t, catalog_apply_config(&cat, cfg), "")
	m, ok := catalog_resolve(&cat, "vllm/qwen")
	testing.expect(t, ok)
	testing.expect_value(t, m.base_url, "http://gpu:8000/v1")
	testing.expect_value(t, m.context_window, 262144)
	testing.expect(t, m.reasoning)
	p := cat.providers["vllm"]
	testing.expect_value(t, p.api_key.env, "VLLM_KEY")
	testing.expect_value(t, p.headers["X-Team"], "a")

	plain, _ := parse_json(`{"bad": {"api":"openai-completions","base_url":"http://x/v1","api_key":"sk-plaintext"}}`)
	testing.expect(t, catalog_apply_config(&cat, plain) != "")
	unknown, _ := parse_json(`{"bad2": {"api":"soap","base_url":"http://x"}}`)
	testing.expect(t, catalog_apply_config(&cat, unknown) != "")
}

@(test)
test_effort_and_cost :: proc(t: ^testing.T) {
	m := Model_Info{reasoning = true, efforts = []string{"low", "medium", "high"}}
	testing.expect_value(t, model_effort(m, "high"), "high")
	testing.expect_value(t, model_effort(m, "max"), "high")     // clamp down
	testing.expect_value(t, model_effort(m, "minimal"), "low")  // nothing lower: lowest offered
	g := Model_Info{reasoning = true, efforts = []string{"minimal", "low", "medium", "high"}}
	testing.expect_value(t, model_effort(g, "xhigh"), "high")
	testing.expect_value(t, model_effort(Model_Info{reasoning = false}, "high"), "")
	c := Model_Info{cost = {input = 4, output = 20, cache_read = 0.2, cache_write = 5}}
	usd := model_cost_usd(c, 1_000_000, 1_000_000, 0, 100_000)
	testing.expect(t, usd > 6.19 && usd < 6.21)
}

@(private = "file")
src_of :: proc(m: Model_Info) -> string {
	return model_src(m)
}

@(private = "file")
history :: proc(producer: Model_Info) -> json.Array {
	text := strings.concatenate({`[
	  {"role":"user","content":[{"type":"text","text":"hi"}]},
	  {"role":"assistant","_src":"`, src_of(producer), `","content":[
	     {"type":"thinking","thinking":"plan","signature":"SIG","_gemini_sig":"GSIG","_openai_item":{"type":"reasoning","id":"rs_1","encrypted_content":"ENC"}},
	     {"type":"text","text":"ok","_openai_id":"msg_1","_gemini_sig":"TSIG"},
	     {"type":"tool_use","id":"call|weird/id-with-a-very-long-suffix-that-exceeds-forty-characters","name":"read","input":{"path":"a"},"_openai_id":"fc_1"}]},
	  {"role":"user","content":[{"type":"tool_result","tool_use_id":"call|weird/id-with-a-very-long-suffix-that-exceeds-forty-characters","content":"data"}]}
	]`})
	v, _ := parse_json(text)
	return v.(json.Array)
}

ANTH :: Model_Info{provider = "anthropic", id = "claude-x", api = .Anthropic_Messages}
RESP :: Model_Info{provider = "openai", id = "gpt-x", api = .Openai_Responses}
GEMI :: Model_Info{provider = "google", id = "gem-x", api = .Google_Generative}

@(test)
test_anthropic_conversion :: proc(t: ^testing.T) {
	same := anthropic_messages(history(ANTH), ANTH)
	blocks := obj_arr(same[1], "content")
	testing.expect_value(t, obj_str(blocks[0], "type"), "thinking")
	testing.expect_value(t, obj_str(blocks[0], "signature"), "SIG")
	_, leaked := obj_get(blocks[0], "_openai_item")
	testing.expect(t, !leaked) // private annotations never go on the wire
	_, src_leaked := obj_get(same[1], "_src")
	testing.expect(t, !src_leaked)
	id := obj_str(blocks[2], "id")
	testing.expect(t, !strings.contains(id, "|") && !strings.contains(id, "/") && len(id) <= 64)
	res := obj_arr(same[2], "content")
	testing.expect_value(t, obj_str(res[0], "tool_use_id"), id) // results map to the same id

	other := anthropic_messages(history(RESP), ANTH)
	ob := obj_arr(other[1], "content")
	testing.expect_value(t, len(ob), 2) // foreign thinking dropped
	testing.expect_value(t, obj_str(ob[0], "type"), "text")
}

@(test)
test_responses_conversion :: proc(t: ^testing.T) {
	same := responses_input(history(RESP), RESP)
	types := make([dynamic]string, context.temp_allocator)
	for it in same do append(&types, obj_str(it, "type") != "" ? obj_str(it, "type") : obj_str(it, "role"))
	testing.expect_value(t, strings.join(types[:], ",", context.temp_allocator), "user,reasoning,message,function_call,function_call_output")
	testing.expect_value(t, obj_str(same[1], "encrypted_content"), "ENC")
	testing.expect_value(t, obj_str(same[3], "id"), "fc_1")
	testing.expect_value(t, obj_str(same[3], "call_id"), obj_str(same[4], "call_id"))

	other := responses_input(history(ANTH), RESP)
	testing.expect_value(t, len(other), 4) // no reasoning item
	_, has_id := obj_get(other[2], "id")
	testing.expect(t, !has_id) // foreign item ids are omitted
}

@(test)
test_completions_conversion :: proc(t: ^testing.T) {
	c := Completions_Compat{max_tokens_field = "max_completion_tokens", tool_id_max = 40}
	out := make(json.Array)
	completions_messages(&out, history(ANTH), RESP, c)
	testing.expect_value(t, len(out), 3)
	calls := obj_arr(out[1], "tool_calls")
	id := obj_str(calls[0], "id")
	testing.expect(t, len(id) <= 40)
	testing.expect_value(t, obj_str(out[2], "tool_call_id"), id)
	_, rc := obj_get(out[1], "reasoning_content")
	testing.expect(t, !rc)
	testing.expect_value(t, openai_tool_id("call|x", 40), "call_x")
	testing.expect_value(t, openai_tool_id(strings.repeat("a", 80, context.temp_allocator), 40), openai_tool_id(strings.repeat("a", 80, context.temp_allocator), 40))
}

@(test)
test_gemini_conversion :: proc(t: ^testing.T) {
	same := gemini_contents(history(GEMI), GEMI)
	parts := obj_arr(same[1], "parts")
	testing.expect_value(t, len(parts), 3)
	testing.expect(t, obj_bool(parts[0], "thought"))
	testing.expect_value(t, obj_str(parts[0], "thoughtSignature"), "GSIG")
	testing.expect_value(t, obj_str(parts[2], "thoughtSignature"), GEMINI_SKIP_SIGNATURE) // the call itself carried none
	fr := obj_arr(same[2], "parts")
	resp, _ := obj_get(fr[0], "functionResponse")
	testing.expect_value(t, obj_str(resp, "name"), "read") // name recovered from the call

	other := gemini_contents(history(ANTH), GEMI)
	op := obj_arr(other[1], "parts")
	testing.expect_value(t, len(op), 2) // thinking dropped
	_, sig := obj_get(op[0], "thoughtSignature")
	testing.expect(t, !sig) // foreign text signature dropped
	testing.expect_value(t, obj_str(other[1], "role"), "model")

	schema, _ := parse_json(`{"$schema":"x","type":"object","properties":{"a":{"type":"string"}},"required":["a","ghost"]}`)
	clean := gemini_clean_schema(schema)
	_, has_meta := obj_get(clean, "$schema")
	testing.expect(t, !has_meta)
	testing.expect_value(t, len(obj_arr(clean, "required")), 1)
}
