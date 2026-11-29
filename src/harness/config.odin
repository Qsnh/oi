package harness

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Permission_Mode :: enum {
	Ask,       // reads auto-approved; writes, shell and MCP ask
	Auto,      // everything inside the sandbox policy is approved
	Read_Only, // writes, shell and MCP are denied
}

Sandbox_Mode :: enum {
	Auto,    // use the OS sandbox when the kernel supports it, warn otherwise
	Require, // refuse to run shell/MCP without an OS sandbox
	Off,
}

Config :: struct {
	cwd:               string,
	data_dir:          string,
	db_path:           string,
	provider:          string, // only "mock" is special (tests); otherwise part of `model`
	model:             string, // "provider/model" (bare ids are resolved via the catalog)
	effort:            string, // none|minimal|low|medium|high|xhigh|max, clamped per model
	max_tokens:        int,
	prompt_cache:      string, // "5m" (default) | "1h" | "off"
	providers:         json.Value, // user provider definitions (catalog_apply_config)
	mode:              Permission_Mode,
	sandbox:           Sandbox_Mode,
	network:           bool, // allow outbound TCP from shell/MCP children
	write_roots:       [dynamic]string,
	max_steps:         int,
	compact_threshold: int, // input tokens that trigger compaction
	mock_script:       string,
	bash_timeout_ms:   int,
	codemode_mem_mb:   int,
	codemode_ms:       int,
	plugin_mem_mb:     int,
	plugin_dirs:       [dynamic]string,
	no_plugins:        bool,
	auto_update:       bool, // install new releases in the background
}

// Set by release builds: -define:OI_VERSION=1.2.3. Local builds report "dev"
// and never update themselves.
VERSION :: #config(OI_VERSION, "dev")

DEFAULT_MODEL :: "anthropic/claude-opus-5-5"

config_default :: proc() -> Config {
	cfg := Config{
		model             = DEFAULT_MODEL,
		effort            = "high",
		max_tokens        = 64000,
		prompt_cache      = "5m",
		mode              = .Ask,
		sandbox           = .Auto,
		network           = true,
		auto_update       = true,
		max_steps         = 200,
		compact_threshold = 400_000,
		bash_timeout_ms   = 120_000,
		codemode_mem_mb   = 64,
		codemode_ms       = 60_000,
		plugin_mem_mb     = 128,
	}
	cwd, _ := os.get_working_directory(context.allocator)
	cfg.cwd = cwd
	home := home_dir()
	xdg := os.get_env("XDG_DATA_HOME", context.allocator)
	cfg.data_dir = xdg != "" ? pjoin({xdg, "oi"}) : pjoin({home, ".local", "share", "oi"})
	cfg.db_path = pjoin({cfg.data_dir, "oi.db"})
	return cfg
}

config_home_dir :: proc() -> string {
	xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	if xdg != "" {
		return pjoin({xdg, "oi"})
	}
	return pjoin({home_dir(context.temp_allocator), ".config", "oi"})
}

// Loads ~/.config/oi/config.json then <cwd>/.oi/config.json, then env overrides.
config_load :: proc(cfg: ^Config) -> string {
	for path in ([]string{pjoin({config_home_dir(), "config.json"}), pjoin({cfg.cwd, ".oi", "config.json"})}) {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			continue
		}
		v, ok := parse_json(string(data))
		if !ok {
			return fmt.aprintf("%s: invalid JSON", path)
		}
		if e := config_apply_json(cfg, v); e != "" {
			return fmt.aprintf("%s: %s", path, e)
		}
	}
	if v := os.get_env("OI_PROVIDER", context.allocator); v != "" do cfg.provider = v
	if v := os.get_env("OI_MODEL", context.allocator); v != "" do cfg.model = v
	if v := os.get_env("OI_DB", context.allocator); v != "" do cfg.db_path = v
	if v := os.get_env("OI_MOCK_SCRIPT", context.allocator); v != "" {
		cfg.mock_script = v
		if cfg.provider == "" do cfg.provider = "mock"
	}
	return ""
}

// Sets one top-level string key in the config file that decides it: the
// project's .oi/config.json when it already sets the key, otherwise the
// user's config.json. Other keys are kept; the file is rewritten with sorted
// keys. Returns the file written.
config_set :: proc(cfg: ^Config, key, value: string) -> (path: string, err: string) {
	context.allocator = context.temp_allocator
	project := pjoin({cfg.cwd, ".oi", "config.json"})
	path = pjoin({config_home_dir(), "config.json"})
	if data, e := os.read_entire_file(project, context.temp_allocator); e == nil {
		if v, ok := parse_json(string(data)); ok {
			if _, has := obj_get(v, key); has do path = project
		}
	}
	root := make(json.Object)
	if data, e := os.read_entire_file(path, context.temp_allocator); e == nil {
		v, ok := parse_json(string(data))
		obj, is_obj := v.(json.Object)
		if !ok || !is_obj do return path, fmt.tprintf("%s is not a JSON object; not changing it", path)
		root = obj
	}
	root[key] = json.String(value)
	out, merr := json.marshal(root, {pretty = true, use_spaces = true, spaces = 2, sort_maps_by_key = true})
	if merr != nil do return path, "could not encode the config"
	os.make_directory_all(filepath.dir(path))
	if e := os.write_entire_file(path, fmt.tprintf("%s\n", string(out))); e != nil {
		return path, fmt.tprintf("could not write %s", path)
	}
	return path, ""
}

config_apply_json :: proc(cfg: ^Config, v: json.Value) -> string {
	if _, ok := v.(json.Object); !ok {
		return "config must be an object"
	}
	if s := obj_str(v, "model"); s != "" do cfg.model = s
	// legacy form {"provider": "openai", "model": "gpt-..."}
	if s := obj_str(v, "provider"); s != "" {
		if s == "mock" {
			cfg.provider = s
		} else if !strings.contains(cfg.model, "/") {
			cfg.model = strings.concatenate({s, "/", cfg.model})
		}
	}
	if pv, ok := obj_get(v, "providers"); ok {
		// later files extend earlier ones
		if cfg.providers == nil {
			cfg.providers = json.clone_value(pv)
		} else if dst, is_obj := cfg.providers.(json.Object); is_obj {
			if src, src_obj := pv.(json.Object); src_obj {
				for key, val in src do dst[key] = json.clone_value(val)
				cfg.providers = dst
			}
		}
	}
	if s := obj_str(v, "effort"); s != "" do cfg.effort = s
	if s := obj_str(v, "prompt_cache"); s != "" {
		if s != "5m" && s != "1h" && s != "off" do return fmt.aprintf("prompt_cache must be 5m, 1h or off (got %q)", s)
		cfg.prompt_cache = s
	}
	if n := obj_int(v, "max_tokens"); n > 0 do cfg.max_tokens = int(n)
	if n := obj_int(v, "max_steps"); n > 0 do cfg.max_steps = int(n)
	if n := obj_int(v, "compact_threshold"); n > 0 do cfg.compact_threshold = int(n)
	if n := obj_int(v, "bash_timeout_ms"); n > 0 do cfg.bash_timeout_ms = int(n)
	if n := obj_int(v, "codemode_mem_mb"); n > 0 do cfg.codemode_mem_mb = int(n)
	if n := obj_int(v, "codemode_timeout_ms"); n > 0 do cfg.codemode_ms = int(n)
	if _, ok := obj_get(v, "network"); ok do cfg.network = obj_bool(v, "network")
	if _, ok := obj_get(v, "auto_update"); ok do cfg.auto_update = obj_bool(v, "auto_update")
	if s := obj_str(v, "permission_mode"); s != "" {
		m, ok := parse_mode(s)
		if !ok do return fmt.aprintf("unknown permission_mode %q", s)
		cfg.mode = m
	}
	if s := obj_str(v, "sandbox"); s != "" {
		switch s {
		case "auto":    cfg.sandbox = .Auto
		case "require": cfg.sandbox = .Require
		case "off":     cfg.sandbox = .Off
		case:           return fmt.aprintf("unknown sandbox mode %q", s)
		}
	}
	for r in obj_arr(v, "write_roots") {
		if s, ok := r.(json.String); ok {
			append(&cfg.write_roots, strings.clone(s))
		}
	}
	return ""
}

parse_mode :: proc(s: string) -> (Permission_Mode, bool) {
	switch s {
	case "ask":       return .Ask, true
	case "auto":      return .Auto, true
	case "read-only", "readonly", "read_only": return .Read_Only, true
	}
	return .Ask, false
}
