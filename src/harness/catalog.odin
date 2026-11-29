package harness

// Model catalog. Three layers, later ones override earlier ones:
//   1. a built-in snapshot (works offline, covers the main providers);
//   2. the models.dev registry, cached at ~/.cache/oi/models.json
//      (`oi models --refresh`, or fetched on first use of an unknown model);
//   3. user `providers` in config.json (custom/self-hosted endpoints).
// A model is addressed as "provider/model"; a bare id is looked up across
// providers, preferring the model's first-party provider.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

Wire_Api :: enum {
	Anthropic_Messages, // POST {base}/messages
	Openai_Responses,   // POST {base}/responses
	Openai_Completions, // POST {base}/chat/completions (OpenAI-compatible)
	Google_Generative,  // POST {base}/models/{id}:streamGenerateContent?alt=sse
	Unsupported,
}

WIRE_API_NAMES := [Wire_Api]string{
	.Anthropic_Messages = "anthropic-messages",
	.Openai_Responses   = "openai-responses",
	.Openai_Completions = "openai-completions",
	.Google_Generative  = "google-generative-ai",
	.Unsupported        = "unsupported",
}

Model_Cost :: struct {
	input, output, cache_read, cache_write: f64, // USD per million tokens
}

Model_Info :: struct {
	provider:    string,
	id:          string,
	name:        string,
	api:         Wire_Api,
	base_url:    string,
	context_window: int,
	max_output:  int,
	reasoning:   bool,
	efforts:     []string, // accepted effort values, e.g. {"low","medium","high"}
	temperature: bool,
	images:      bool,
	cost:        Model_Cost,
}

Provider_Info :: struct {
	id:       string,
	name:     string,
	api:      Wire_Api,
	base_url: string,
	env:      []string,          // API key env vars, first match wins
	api_key:  Mcp_Env,           // explicit {env|keychain} ref from config
	headers:  map[string]string, // extra request headers from config
	cache_control: bool,         // send Anthropic-style cache_control markers over chat completions (proxies to Claude)
	models:   map[string]Model_Info,
}

Catalog :: struct {
	providers: map[string]^Provider_Info,
	loaded:    bool, // models.dev cache merged
}

MODELS_DEV_URL :: "https://models.dev/api.json"

wire_api_from_name :: proc(s: string) -> Wire_Api {
	for name, api in WIRE_API_NAMES do if name == s do return api
	switch s {
	case "anthropic":                    return .Anthropic_Messages
	case "openai", "responses":          return .Openai_Responses
	case "openai-compatible", "chat":    return .Openai_Completions
	case "google", "gemini":             return .Google_Generative
	}
	return .Unsupported
}

// models.dev records the AI SDK package each provider needs; that tells us
// which wire protocol it speaks.
wire_api_from_npm :: proc(npm: string, has_url: bool) -> Wire_Api {
	switch npm {
	case "@ai-sdk/anthropic":                          return .Anthropic_Messages
	case "@ai-sdk/openai":                             return .Openai_Responses
	case "@ai-sdk/google":                             return .Google_Generative
	case "@ai-sdk/openai-compatible", "@ai-sdk/mistral", "@ai-sdk/deepinfra",
	     "@openrouter/ai-sdk-provider", "@ai-sdk/xai", "@ai-sdk/groq",
	     "@ai-sdk/cerebras", "@ai-sdk/togetherai", "@ai-sdk/deepseek", "@ai-sdk/fireworks":
		return .Openai_Completions
	}
	// unknown SDK packages with a plain base URL are almost always OpenAI-compatible
	return has_url ? .Openai_Completions : .Unsupported
}

default_base_url :: proc(provider: string, api: Wire_Api) -> string {
	switch provider {
	case "anthropic": return "https://api.anthropic.com/v1"
	case "openai":    return "https://api.openai.com/v1"
	case "google":    return "https://generativelanguage.googleapis.com/v1beta"
	case "xai":       return "https://api.x.ai/v1"
	case "groq":      return "https://api.groq.com/openai/v1"
	case "mistral":   return "https://api.mistral.ai/v1"
	case "deepseek":  return "https://api.deepseek.com"
	case "cerebras":  return "https://api.cerebras.ai/v1"
	}
	return ""
}

// ---- built-in snapshot ------------------------------------------------------------

@(private = "file")
BUILTIN :: `{
 "anthropic": {"name":"Anthropic","npm":"@ai-sdk/anthropic","env":["ANTHROPIC_API_KEY"],"models":{
   "claude-opus-5-5":   {"name":"Claude Opus 5.5","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":4,"output":20,"cache_read":0.2,"cache_write":5}},
   "claude-fable-5-2":  {"name":"Claude Fable 5.2","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":8,"output":40,"cache_read":0.2,"cache_write":10}},
   "claude-sonnet-5-5": {"name":"Claude Sonnet 5.5","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":2,"output":10,"cache_read":0.1,"cache_write":2.5}},
   "claude-haiku-5-5":  {"name":"Claude Haiku 5.5","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":0.1,"output":0.5,"cache_read":0.01,"cache_write":0.125}}}},
 "openai": {"name":"OpenAI","npm":"@ai-sdk/openai","env":["OPENAI_API_KEY"],"models":{
   "gpt-6.2-sol":  {"name":"GPT-6.2 Sol","limit":{"context":1050000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["none","low","medium","high","xhigh","max"]}],"modalities":{"input":["text","image"]}},
   "gpt-6.1-terra":{"name":"GPT-6.1 Terra","limit":{"context":400000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["none","low","medium","high","xhigh"]}],"modalities":{"input":["text","image"]}}}},
 "google": {"name":"Google","npm":"@ai-sdk/google","env":["GEMINI_API_KEY","GOOGLE_API_KEY","GOOGLE_GENERATIVE_AI_API_KEY"],"models":{
   "gemini-pro-latest":   {"name":"Gemini Pro (latest)","limit":{"context":1048576,"output":65536},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high"]}],"modalities":{"input":["text","image"]}},
   "gemini-flash-latest": {"name":"Gemini Flash (latest)","limit":{"context":1048576,"output":65536},"reasoning":true,"reasoning_options":[{"type":"effort","values":["minimal","low","medium","high"]}],"modalities":{"input":["text","image"]}}}},
 "opencode": {"name":"OpenCode Zen","npm":"@ai-sdk/openai-compatible","api":"https://opencode.ai/inference/openai/v1","env":["OPENCODE_API_KEY"],"models":{
   "claude-opus-5-5": {"name":"Claude Opus 5.5","limit":{"context":1000000,"output":128000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh","max"]}],"temperature":false,"provider":{"npm":"@ai-sdk/anthropic","api":"https://opencode.ai/inference/anthropic/v1"},"cost":{"input":4,"output":20,"cache_read":0.2,"cache_write":5}}}},
 "deepseek": {"name":"DeepSeek","npm":"@ai-sdk/deepseek","api":"https://api.deepseek.com","env":["DEEPSEEK_API_KEY"],"models":{
   "deepseek-flash":  {"name":"DeepSeek V4.1 Flash","limit":{"context":1000000,"output":384000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}],"temperature":false,"modalities":{"input":["text","image"]},"cost":{"input":0.3,"output":1.2,"cache_read":0.006}},
   "deepseek-v4-pro": {"name":"DeepSeek V4 Pro","limit":{"context":1000000,"output":384000},"reasoning":true,"reasoning_options":[{"type":"effort","values":["low","high","max"]}],"temperature":false,"modalities":{"input":["text"]},"cost":{"input":1.32,"output":3.96,"cache_read":0.044}}}},
 "openrouter": {"name":"OpenRouter","npm":"@openrouter/ai-sdk-provider","api":"https://openrouter.ai/api/v1","env":["OPENROUTER_API_KEY"],"models":{}},
 "ollama": {"name":"Ollama (local)","npm":"@ai-sdk/openai-compatible","api":"http://127.0.0.1:11434/v1","env":["OLLAMA_API_KEY"],"models":{}},
 "lmstudio": {"name":"LM Studio (local)","npm":"@ai-sdk/openai-compatible","api":"http://127.0.0.1:1234/v1","env":["LMSTUDIO_API_KEY"],"models":{}}
}`

catalog_init :: proc(cat: ^Catalog) {
	context.allocator = runtime.heap_allocator()
	cat.providers = make(map[string]^Provider_Info)
	v, ok := parse_json(BUILTIN)
	assert(ok, "built-in catalog is valid JSON")
	catalog_merge_models_dev(cat, v)
}

// Merges a models.dev-shaped document: {provider: {name, npm, api, env, models: {id: {...}}}}.
catalog_merge_models_dev :: proc(cat: ^Catalog, doc: json.Value) {
	context.allocator = runtime.heap_allocator()
	root, ok := doc.(json.Object)
	if !ok do return
	for pid, pv in root {
		npm := obj_str(pv, "npm")
		url := obj_str(pv, "api")
		api := wire_api_from_npm(npm, url != "")
		if url == "" do url = default_base_url(pid, api)
		p := catalog_provider(cat, pid)
		if n := obj_str(pv, "name"); n != "" do p.name = strings.clone(n)
		if api != .Unsupported && p.api == .Unsupported do p.api = api
		if p.base_url == "" do p.base_url = strings.clone(url)
		if env := obj_arr(pv, "env"); len(env) > 0 && len(p.env) == 0 {
			list := make([dynamic]string)
			for e in env do if s, is_s := e.(json.String); is_s do append(&list, strings.clone(s))
			p.env = list[:]
		}
		models, _ := obj_get(pv, "models")
		mo, _ := models.(json.Object)
		for mid, mv in mo {
			if obj_str(mv, "status") == "deprecated" do continue
			m := model_from_json(p, mid, mv)
			p.models[m.id] = m
		}
	}
}

@(private = "file")
model_from_json :: proc(p: ^Provider_Info, mid: string, mv: json.Value) -> Model_Info {
	m := Model_Info{provider = p.id, id = strings.clone(mid), api = p.api, base_url = p.base_url}
	m.name = strings.clone(obj_str(mv, "name", mid))
	if lim, ok := obj_get(mv, "limit"); ok {
		m.context_window = int(obj_int(lim, "context"))
		m.max_output = int(obj_int(lim, "output"))
	}
	m.reasoning = obj_bool(mv, "reasoning")
	m.temperature = obj_bool(mv, "temperature", true)
	for opt in obj_arr(mv, "reasoning_options") {
		if obj_str(opt, "type") != "effort" do continue
		list := make([dynamic]string)
		for e in obj_arr(opt, "values") do if s, ok := e.(json.String); ok do append(&list, strings.clone(s))
		m.efforts = list[:]
	}
	if mods, ok := obj_get(mv, "modalities"); ok {
		for x in obj_arr(mods, "input") do if s, is_s := x.(json.String); is_s && s == "image" do m.images = true
	}
	if c, ok := obj_get(mv, "cost"); ok {
		m.cost = Model_Cost{num(c, "input"), num(c, "output"), num(c, "cache_read"), num(c, "cache_write")}
	}
	// a gateway model may be served over a different wire API (OpenCode Zen)
	if pov, ok := obj_get(mv, "provider"); ok {
		url := obj_str(pov, "api")
		if npm := obj_str(pov, "npm"); npm != "" {
			if a := wire_api_from_npm(npm, url != ""); a != .Unsupported do m.api = a
		}
		if url != "" do m.base_url = strings.clone(url)
	}
	return m
}

@(private = "file")
num :: proc(v: json.Value, key: string) -> f64 {
	r, ok := obj_get(v, key)
	if !ok do return 0
	#partial switch x in r {
	case json.Integer: return f64(x)
	case json.Float:   return x
	}
	return 0
}

catalog_provider :: proc(cat: ^Catalog, pid: string) -> ^Provider_Info {
	if p, ok := cat.providers[pid]; ok do return p
	context.allocator = runtime.heap_allocator()
	p := new(Provider_Info)
	p.id = strings.clone(pid)
	p.name = p.id
	p.api = .Unsupported
	p.models = make(map[string]Model_Info)
	p.headers = make(map[string]string)
	cat.providers[p.id] = p
	return p
}

// User providers from config.json:
//   "providers": {"my-vllm": {"api": "openai-completions", "base_url": "http://gpu:8000/v1",
//      "api_key": {"env": "VLLM_KEY"}, "headers": {"X-Team": "a"},
//      "models": {"qwen3-coder": {"context": 262144, "max_output": 32768, "reasoning": true}}}}
catalog_apply_config :: proc(cat: ^Catalog, providers: json.Value) -> string {
	context.allocator = runtime.heap_allocator()
	obj, ok := providers.(json.Object)
	if !ok do return ""
	for pid, pv in obj {
		p := catalog_provider(cat, pid)
		if s := obj_str(pv, "name"); s != "" do p.name = strings.clone(s)
		api_set := false
		if s := obj_str(pv, "api"); s != "" {
			p.api = wire_api_from_name(s)
			api_set = true
			if p.api == .Unsupported do return fmt.aprintf("provider %s: unknown api %q (anthropic-messages, openai-responses, openai-completions, google-generative-ai)", pid, s)
		}
		if p.api == .Unsupported do p.api = .Openai_Completions
		old_url := p.base_url
		if s := obj_str(pv, "base_url"); s != "" do p.base_url = strings.clone(strings.trim_right(s, "/"))
		if p.base_url == "" do return fmt.aprintf("provider %s: base_url is required", pid)
		if env := obj_arr(pv, "env"); len(env) > 0 {
			list := make([dynamic]string)
			for e in env do if s, is_s := e.(json.String); is_s do append(&list, strings.clone(s))
			p.env = list[:]
		}
		if key, has := obj_get(pv, "api_key"); has {
			#partial switch x in key {
			case json.String:
				return fmt.aprintf(`provider %s: api_key must be {"env": "VAR"} or {"keychain": "name"}, not a plaintext value`, pid)
			case json.Object:
				p.api_key = Mcp_Env{name = "api_key", env = strings.clone(obj_str(key, "env")), keychain = strings.clone(obj_str(key, "keychain"))}
			}
		}
		if obj_bool(pv, "cache_control") do p.cache_control = true
		if hv, has := obj_get(pv, "headers"); has {
			ho, _ := hv.(json.Object)
			for hk, hval in ho do if s, is_s := hval.(json.String); is_s do p.headers[strings.clone(hk)] = strings.clone(s)
		}
		// Existing models follow the override. Gateway models routed to their
		// own endpoint/API (OpenCode Zen) keep it unless `api` is set.
		for id, &m in p.models {
			_ = id
			if api_set do m.api = p.api
			if m.base_url == old_url || api_set do m.base_url = p.base_url
		}
		models, _ := obj_get(pv, "models")
		mo, _ := models.(json.Object)
		for mid, mv in mo {
			m := Model_Info{provider = p.id, id = strings.clone(mid), api = p.api, base_url = p.base_url, temperature = true}
			m.name = strings.clone(obj_str(mv, "name", mid))
			m.context_window = int(obj_int(mv, "context", 128000))
			m.max_output = int(obj_int(mv, "max_output", 16384))
			m.reasoning = obj_bool(mv, "reasoning")
			m.images = obj_bool(mv, "images")
			if c, has := obj_get(mv, "cost"); has {
				m.cost = Model_Cost{num(c, "input"), num(c, "output"), num(c, "cache_read"), num(c, "cache_write")}
			}
			p.models[m.id] = m
		}
	}
	return ""
}

catalog_cache_path :: proc(allocator := context.allocator) -> string {
	xdg := os.get_env("XDG_CACHE_HOME", context.temp_allocator)
	base := xdg != "" ? xdg : pjoin({os.get_env("HOME", context.temp_allocator), ".cache"}, context.temp_allocator)
	return pjoin({base, "oi", "models.json"}, allocator)
}

// Merges the cached models.dev registry if present.
catalog_load_cache :: proc(cat: ^Catalog) -> bool {
	if cat.loaded do return true
	data, err := os.read_entire_file(catalog_cache_path(context.temp_allocator), context.temp_allocator)
	if err != nil do return false
	v, ok := parse_json(string(data), context.temp_allocator)
	if !ok do return false
	catalog_merge_models_dev(cat, v)
	cat.loaded = true
	return true
}

catalog_cache_age :: proc() -> (time.Duration, bool) {
	fi, err := os.stat(catalog_cache_path(context.temp_allocator), context.temp_allocator)
	if err != nil do return 0, false
	return time.since(fi.modification_time), true
}

// Downloads models.dev (OI_MODELS_URL overrides) into the cache and merges it.
catalog_refresh :: proc(k: ^Kernel) -> string {
	if os.get_env("OI_OFFLINE", context.temp_allocator) != "" do return "OI_OFFLINE is set"
	url := os.get_env("OI_MODELS_URL", context.temp_allocator)
	if url == "" do url = MODELS_DEV_URL
	data, err := http_get(k, url, 30)
	if err != "" do return err
	v, ok := parse_json(data, context.temp_allocator)
	if !ok do return "the model registry returned invalid JSON"
	path := catalog_cache_path(context.temp_allocator)
	os.make_directory_all(dir_of(path))
	if e := os.write_entire_file(path, transmute([]u8)data); e != nil do return fmt.aprintf("cannot write %s: %v", path, e)
	catalog_merge_models_dev(&k.catalog, v)
	k.catalog.loaded = true
	return ""
}

dir_of :: proc(path: string) -> string {
	if i := strings.last_index_byte(path, '/'); i > 0 do return path[:i]
	return "."
}

// "provider/model" or a bare model id. Bare ids prefer first-party providers.
catalog_resolve :: proc(cat: ^Catalog, ref: string) -> (Model_Info, bool) {
	if i := strings.index_byte(ref, '/'); i > 0 {
		pid, mid := ref[:i], ref[i + 1:]
		if p, ok := cat.providers[pid]; ok {
			if m, found := p.models[mid]; found do return m, true
			// unknown model on a known provider (new release, local server):
			// usable with conservative defaults
			if p.api != .Unsupported && p.base_url != "" {
				return Model_Info{provider = p.id, id = mid, name = mid, api = p.api, base_url = p.base_url, context_window = 128000, max_output = 16384, temperature = true}, true
			}
		}
		return {}, false
	}
	for pid in ([]string{"anthropic", "openai", "google", "xai", "mistral", "deepseek"}) {
		if p, ok := cat.providers[pid]; ok {
			if m, found := p.models[ref]; found do return m, true
		}
	}
	ids := make([dynamic]string, context.temp_allocator)
	for pid in cat.providers do append(&ids, pid)
	slice.sort(ids[:])
	for pid in ids {
		if m, found := cat.providers[pid].models[ref]; found do return m, true
	}
	return {}, false
}

model_ref :: proc(m: Model_Info, allocator := context.allocator) -> string {
	return strings.concatenate({m.provider, "/", m.id}, allocator)
}

// USD cost of one call.
model_cost_usd :: proc(m: Model_Info, input_uncached, cache_read, cache_write, output: i64) -> f64 {
	c := m.cost
	return (f64(input_uncached) * c.input + f64(cache_read) * c.cache_read + f64(cache_write) * c.cache_write + f64(output) * c.output) / 1_000_000
}

// Clamps the configured effort to what the model accepts ("" = don't send).
model_effort :: proc(m: Model_Info, want: string) -> string {
	if !m.reasoning do return ""
	if len(m.efforts) == 0 do return want
	for e in m.efforts do if e == want do return want
	order := []string{"none", "minimal", "low", "medium", "high", "xhigh", "max"}
	rank :: proc(order: []string, s: string) -> int {
		for o, i in order do if o == s do return i
		return -1
	}
	w := rank(order, want)
	best := ""
	best_rank := -1
	for e in m.efforts {
		r := rank(order, e)
		if r <= w && r > best_rank {
			best = e
			best_rank = r
		}
	}
	if best == "" do best = m.efforts[0]
	return best
}
