package harness

// Shared streaming transport for every wire API: one POST, response parsed
// as Server-Sent Events, cancellable via the kernel cancel flag. Wire
// adapters only build (url, headers, body) and interpret events.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import curl "vendor:curl"

Sse_Event_Proc :: proc(user: rawptr, event: string, data: string)

Http_Stream :: struct {
	status:     int,
	err_body:   string, // body of a non-2xx response
	net_err:    string, // transport failure (DNS, TLS, reset, ...)
	cancelled:  bool,
}

@(private = "file")
Transport_State :: struct {
	ctx:      runtime.Context,
	status:   int,
	sse:      Sse_Parser,
	raw:      strings.Builder,
}

http_stream_post :: proc(k: ^Kernel, url: string, headers: []string, body: string, on_event: Sse_Event_Proc, user: rawptr) -> Http_Stream {
	out: Http_Stream
	h := curl.easy_init()
	if h == nil {
		out.net_err = "curl_easy_init failed"
		return out
	}
	defer curl.easy_cleanup(h)

	st := new(Transport_State)
	st.ctx = context
	st.raw = strings.builder_make()
	sse_init(&st.sse, on_event, user)

	hdrs: ^curl.slist
	for hd in headers {
		hdrs = curl.slist_append(hdrs, strings.clone_to_cstring(hd, context.temp_allocator))
	}
	defer curl.slist_free_all(hdrs)

	curl.easy_setopt(h, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(h, .HTTPHEADER, hdrs)
	curl.easy_setopt(h, .POST, c.long(1))
	curl.easy_setopt(h, .POSTFIELDS, strings.clone_to_cstring(body, context.temp_allocator))
	curl.easy_setopt(h, .POSTFIELDSIZE, c.long(len(body)))
	curl.easy_setopt(h, .WRITEFUNCTION, transport_write)
	curl.easy_setopt(h, .WRITEDATA, rawptr(st))
	curl.easy_setopt(h, .HEADERFUNCTION, transport_header)
	curl.easy_setopt(h, .HEADERDATA, rawptr(st))
	curl.easy_setopt(h, .NOPROGRESS, c.long(0))
	curl.easy_setopt(h, .XFERINFOFUNCTION, transport_progress)
	curl.easy_setopt(h, .XFERINFODATA, rawptr(k))
	curl.easy_setopt(h, .CONNECTTIMEOUT, c.long(30))
	curl.easy_setopt(h, .NOSIGNAL, c.long(1))
	curl.easy_setopt(h, .ACCEPT_ENCODING, cstring("")) // let curl negotiate gzip/br

	rc := curl.easy_perform(h)
	if st.status >= 200 && st.status < 300 {
		sse_finish(&st.sse)
	}
	out.status = st.status
	if rc != .E_OK {
		if sync.atomic_load(&k.cancel) {
			out.cancelled = true
		} else {
			out.net_err = fmt.aprintf("network error: %s", curl.easy_strerror(rc))
		}
	}
	if st.status < 200 || st.status >= 300 {
		out.err_body = strings.to_string(st.raw)
	}
	return out
}

// Retry policy shared by all wire APIs (only before any output streamed).
http_retryable :: proc(s: Http_Stream) -> bool {
	if s.cancelled do return false
	if s.net_err != "" do return true
	switch s.status {
	case 408, 409, 425, 429, 500, 502, 503, 504, 529: return true
	}
	return false
}

// Best-effort human message from a provider error body:
// {"error":{"message"}} (Anthropic/OpenAI), [{"error":{...}}] (Gemini), {"message"}.
http_error_message :: proc(s: Http_Stream) -> string {
	if s.cancelled do return "cancelled"
	if s.net_err != "" do return s.net_err
	raw := s.err_body
	msg := raw
	if v, ok := parse_json(raw); ok {
		if arr, is_arr := v.(Json_Array); is_arr && len(arr) > 0 do v = arr[0]
		if e, has := obj_get(v, "error"); has {
			if es, is_s := e.(string); is_s {
				msg = es
			} else {
				msg = obj_str(e, "message", raw)
			}
		} else if m := obj_str(v, "message"); m != "" {
			msg = m
		}
	}
	return fmt.aprintf("HTTP %d: %s", s.status, first_line(strings.trim_space(msg), 400))
}

@(private = "file")
transport_progress :: proc "c" (clientp: rawptr, dltotal, dlnow, ultotal, ulnow: curl.off_t) -> c.int {
	k := (^Kernel)(clientp)
	if k.tick_hook != nil {
		context = runtime.default_context()
		k.tick_hook(k)
	}
	return 1 if sync.atomic_load(&k.cancel) else 0
}

@(private = "file")
transport_header :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, userdata: rawptr) -> c.size_t {
	st := (^Transport_State)(userdata)
	context = st.ctx
	n := int(size * nitems)
	line := string(buffer[:n])
	if strings.has_prefix(line, "HTTP/") {
		// the last status line wins (100-continue, redirects)
		parts := strings.fields(line, context.temp_allocator)
		if len(parts) >= 2 {
			code := 0
			for ch in transmute([]u8)parts[1] {
				if ch < '0' || ch > '9' do break
				code = code * 10 + int(ch - '0')
			}
			st.status = code
		}
	}
	return c.size_t(n)
}

@(private = "file")
transport_write :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	st := (^Transport_State)(outstream)
	context = st.ctx
	n := int(size * nitems)
	if st.status >= 200 && st.status < 300 {
		sse_feed(&st.sse, buffer[:n])
	} else {
		strings.write_bytes(&st.raw, buffer[:n])
	}
	return c.size_t(n)
}

// Plain GET into memory (model registry download).
http_get :: proc(k: ^Kernel, url: string, timeout_s: int) -> (string, string) {
	Get_State :: struct {
		ctx: runtime.Context,
		buf: strings.Builder,
	}
	h := curl.easy_init()
	if h == nil do return "", "curl_easy_init failed"
	defer curl.easy_cleanup(h)
	st := new(Get_State, context.temp_allocator)
	st.ctx = context
	st.buf = strings.builder_make(context.temp_allocator)
	write :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, user: rawptr) -> c.size_t {
		st := (^Get_State)(user)
		context = st.ctx
		n := int(size * nitems)
		strings.write_bytes(&st.buf, buffer[:n])
		return c.size_t(n)
	}
	curl.easy_setopt(h, .URL, strings.clone_to_cstring(url, context.temp_allocator))
	curl.easy_setopt(h, .WRITEFUNCTION, write)
	curl.easy_setopt(h, .WRITEDATA, rawptr(st))
	curl.easy_setopt(h, .TIMEOUT, c.long(timeout_s))
	curl.easy_setopt(h, .NOSIGNAL, c.long(1))
	curl.easy_setopt(h, .FOLLOWLOCATION, c.long(1))
	curl.easy_setopt(h, .ACCEPT_ENCODING, cstring(""))
	curl.easy_setopt(h, .USERAGENT, strings.clone_to_cstring(fmt.tprintf("oi/%s", VERSION), context.temp_allocator))
	rc := curl.easy_perform(h)
	if rc != .E_OK do return "", fmt.tprintf("GET %s: %s", url, curl.easy_strerror(rc))
	code: c.long
	curl.easy_getinfo(h, .RESPONSE_CODE, &code)
	if code != 200 do return "", fmt.tprintf("GET %s: HTTP %d", url, code)
	return strings.clone(strings.to_string(st.buf)), ""
}
