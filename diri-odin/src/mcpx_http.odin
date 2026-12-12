package diri

// Requests to MCP servers and OAuth endpoints (mcpx_*.odin, docs/mcp-proxy.md). One blocking call
// per request on the caller's thread, never the daemon loop's: the platform library sends it
// (diri_http_stream: NSURLSession, libcurl, WinHTTP) and hands back the head, then the body as it
// arrives. A text/event-stream body is cut into events as it comes, so a caller can stop reading
// once it has the one message it waits for.
//
// Nothing here logs: bodies carry tool arguments and tokens.

import "base:runtime"
import "core:mem/virtual"
import "core:strings"

Http_Head_Fn :: #type proc "c" (ctx: rawptr, status: i32, headers: cstring)
Http_Chunk_Fn :: #type proc "c" (ctx: rawptr, data: [^]u8, len: i32) -> i32

MCPX_BODY_MAX :: 32 << 20

Mcpx_Sse_Event :: struct {
	event: string,
	data:  string,
	id:    string,
}

// Called for each event of a streamed body. False stops reading.
Mcpx_Sse_Fn :: #type proc(user: rawptr, ev: Mcpx_Sse_Event) -> bool

Mcpx_Sse_Parser :: struct {
	line:  [dynamic]u8,
	event: [dynamic]u8,
	data:  [dynamic]u8,
	id:    [dynamic]u8,
	has:   bool,
}

mcpx_sse_destroy :: proc(p: ^Mcpx_Sse_Parser) {
	delete(p.line)
	delete(p.event)
	delete(p.data)
	delete(p.id)
	p^ = {}
}

// Feeds bytes; calls `fn` per complete event. False when `fn` asked to stop.
mcpx_sse_feed :: proc(p: ^Mcpx_Sse_Parser, chunk: []u8, fn: Mcpx_Sse_Fn, user: rawptr) -> bool {
	for b in chunk {
		if b != '\n' {
			append(&p.line, b)
			continue
		}
		line := string(p.line[:])
		if len(line) > 0 && line[len(line) - 1] == '\r' do line = line[:len(line) - 1]
		if len(line) == 0 {
			if p.has {
				ev := Mcpx_Sse_Event{event = string(p.event[:]), data = string(p.data[:]), id = string(p.id[:])}
				keep := fn(user, ev)
				clear(&p.event)
				clear(&p.data)
				p.has = false
				if !keep {
					clear(&p.line)
					return false
				}
			}
		} else if line[0] != ':' {
			field, value := line, ""
			if c := strings.index_byte(line, ':'); c >= 0 {
				field = line[:c]
				value = line[c + 1:]
				if len(value) > 0 && value[0] == ' ' do value = value[1:]
			}
			switch field {
			case "event":
				clear(&p.event)
				append(&p.event, value)
				p.has = true
			case "data":
				if len(p.data) > 0 do append(&p.data, '\n')
				append(&p.data, value)
				p.has = true
			case "id":
				clear(&p.id)
				append(&p.id, value)
			}
		}
		clear(&p.line)
	}
	return true
}

Mcpx_Http_Resp :: struct {
	status:  int,    // -1: nothing answered
	headers: string, // "name: value\n" lines, names lowercased
	body:    string, // empty when the body was read as events
	sse:     bool,
}

// The callbacks allocate with the heap allocator whatever thread they run on; so does this.
mcpx_http_resp_destroy :: proc(r: ^Mcpx_Http_Resp) {
	delete(r.headers, runtime.heap_allocator())
	delete(r.body, runtime.heap_allocator())
	r^ = {}
}

// A response header, "" when absent.
mcpx_header :: proc(headers, name: string) -> string {
	rest := headers
	for line in strings.split_lines_iterator(&rest) {
		c := strings.index_byte(line, ':')
		if c <= 0 do continue
		if strings.equal_fold(line[:c], name) do return strings.trim_space(line[c + 1:])
	}
	return ""
}

@(private = "file")
Http_Ctx :: struct {
	resp:   ^Mcpx_Http_Resp,
	body:   [dynamic]u8,
	sse:    Mcpx_Sse_Parser,
	on_sse: Mcpx_Sse_Fn,
	user:   rawptr,
	cancel: ^bool,
	over:   bool,
	arena:  virtual.Arena, // the callbacks' temp memory: they may run on a system thread
}

@(private = "file")
http_on_head :: proc "c" (ctx: rawptr, status: i32, headers: cstring) {
	context = runtime.default_context()
	c := (^Http_Ctx)(ctx)
	context.temp_allocator = virtual.arena_allocator(&c.arena)
	defer virtual.arena_free_all(&c.arena)
	c.resp.status = int(status)
	c.resp.headers = strings.clone(string(headers))
	ct := mcpx_header(c.resp.headers, "content-type")
	c.resp.sse = c.on_sse != nil && strings.has_prefix(strings.to_lower(ct, context.temp_allocator), "text/event-stream")
}

@(private = "file")
http_on_chunk :: proc "c" (ctx: rawptr, data: [^]u8, n: i32) -> i32 {
	context = runtime.default_context()
	c := (^Http_Ctx)(ctx)
	context.temp_allocator = virtual.arena_allocator(&c.arena)
	defer virtual.arena_free_all(&c.arena)
	if c.cancel != nil && c.cancel^ do return 0
	if n <= 0 do return 1
	if c.resp.sse {
		return mcpx_sse_feed(&c.sse, data[:n], c.on_sse, c.user) ? 1 : 0
	}
	if len(c.body) + int(n) > MCPX_BODY_MAX {
		c.over = true
		return 0
	}
	append(&c.body, ..data[:n])
	return 1
}

// One request. `headers` are "Name: value" lines. With `on_sse`, an event-stream body goes to it
// event by event instead of into `body`. `cancel` (optional) stops reading at the next chunk.
mcpx_http :: proc(method, url: string, headers: []string, body: string, idle_s := 60, on_sse: Mcpx_Sse_Fn = nil, user: rawptr = nil, cancel: ^bool = nil) -> (resp: Mcpx_Http_Resp) {
	resp.status = -1
	when !NATIVE_PLATFORM do return
	hb := strings.builder_make(context.temp_allocator)
	for h in headers {
		if strings.contains_any(h, "\r\n") do continue // a value can't add a header of its own
		strings.write_string(&hb, h)
		strings.write_string(&hb, "\r\n")
	}
	c := Http_Ctx{resp = &resp, on_sse = on_sse, user = user, cancel = cancel}
	_ = virtual.arena_init_growing(&c.arena)
	defer virtual.arena_destroy(&c.arena)
	defer mcpx_sse_destroy(&c.sse)
	status := diri_http_stream(
		strings.clone_to_cstring(method, context.temp_allocator),
		strings.clone_to_cstring(url, context.temp_allocator),
		strings.clone_to_cstring(strings.to_string(hb), context.temp_allocator),
		raw_data(body),
		i32(len(body)),
		i32(idle_s),
		http_on_head,
		http_on_chunk,
		&c,
	)
	if status < 0 && resp.status <= 0 do resp.status = -1
	if c.over {
		delete(c.body)
		resp.status = -1
		return
	}
	resp.body = string(c.body[:])
	return
}

// application/x-www-form-urlencoded value.
mcpx_form_escape :: proc(sb: ^strings.Builder, s: string) {
	HEX := "0123456789ABCDEF"
	for i in 0 ..< len(s) {
		b := s[i]
		switch b {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '.', '_', '~':
			strings.write_byte(sb, b)
		case:
			strings.write_byte(sb, '%')
			strings.write_byte(sb, HEX[b >> 4])
			strings.write_byte(sb, HEX[b & 15])
		}
	}
}

// "k=v&k=v" from pairs (k0, v0, k1, v1, …); empty values are left out.
mcpx_form :: proc(pairs: ..string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for i := 0; i + 1 < len(pairs); i += 2 {
		if len(pairs[i + 1]) == 0 do continue
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '&')
		mcpx_form_escape(&sb, pairs[i])
		strings.write_byte(&sb, '=')
		mcpx_form_escape(&sb, pairs[i + 1])
	}
	return strings.to_string(sb)
}
