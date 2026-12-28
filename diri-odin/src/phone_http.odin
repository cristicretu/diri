package diri

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// HTTP/1.1 for the phone gateway: parsing and replies only, no sockets and no Diri state. Anything
// on the tailnet can send bytes here, so everything read has a limit and everything odd is a 400.

PHONE_HEAD_MAX    :: 32 * 1024
PHONE_HEADERS_MAX :: 64
PHONE_BODY_MAX    :: 1 << 20
PHONE_UPLOAD_MAX  :: 12 << 20
PHONE_SEGS_MAX    :: 8

Phone_Method :: enum u8 {
	Get,
	Head,
	Post,
	Put,
	Delete,
	Other,
}

Phone_Header :: struct {
	name:  string,
	value: string,
}

// Strings point into the head buffer or the temp allocator: valid for one request.
Phone_Request :: struct {
	method:       Phone_Method,
	segs:         [PHONE_SEGS_MAX]string, // percent-decoded path segments
	seg_count:    int,
	query:        string, // raw, after '?'
	headers:      [PHONE_HEADERS_MAX]Phone_Header,
	header_count: int,
	body_len:     int,
	keep_alive:   bool,
	body:         []u8,
}

// Length of the request head including the blank line, 0 when it has not all arrived.
phone_head_end :: proc(buf: []u8) -> int {
	i := strings.index(string(buf), "\r\n\r\n")
	return i < 0 ? 0 : i + 4
}

@(private = "file")
is_token :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		case:
			return false
		}
	}
	return true
}

// Parses one head (ending in the blank line). `status` is the reply to give when it is not ok.
phone_parse_head :: proc(head: string, r: ^Phone_Request) -> (status: int, ok: bool) {
	r^ = {}
	for i in 0 ..< len(head) { // no bare CR, LF or control bytes hiding a second request
		switch head[i] {
		case '\r':
			if i + 1 >= len(head) || head[i + 1] != '\n' do return 400, false
		case '\n':
			if i == 0 || head[i - 1] != '\r' do return 400, false
		case '\t':
		case 0 ..< 0x20, 0x7f:
			return 400, false
		}
	}
	rest := head
	line := strings.split_iterator(&rest, "\r\n") or_else ""
	sp1 := strings.index_byte(line, ' ')
	sp2 := strings.last_index_byte(line, ' ')
	if sp1 <= 0 || sp2 <= sp1 + 1 do return 400, false
	target := line[sp1 + 1:sp2]
	if strings.index_byte(target, ' ') >= 0 || target[0] != '/' do return 400, false
	switch line[sp2 + 1:] {
	case "HTTP/1.1": r.keep_alive = true
	case "HTTP/1.0": r.keep_alive = false
	case: return 400, false
	}
	switch line[:sp1] {
	case "GET":    r.method = .Get
	case "HEAD":   r.method = .Head
	case "POST":   r.method = .Post
	case "PUT":    r.method = .Put
	case "DELETE": r.method = .Delete
	case:
		if !is_token(line[:sp1]) do return 400, false
		r.method = .Other
	}
	lengths := 0
	for hl in strings.split_iterator(&rest, "\r\n") {
		if len(hl) == 0 do break
		if r.header_count == PHONE_HEADERS_MAX do return 400, false
		c := strings.index_byte(hl, ':')
		if c <= 0 || !is_token(hl[:c]) do return 400, false // folded lines and "Name :" end up here too
		h := Phone_Header{hl[:c], strings.trim(hl[c + 1:], " \t")}
		if strings.equal_fold(h.name, "transfer-encoding") do return 400, false
		if strings.equal_fold(h.name, "content-length") {
			lengths += 1
			n, n_ok := phone_parse_uint(h.value, PHONE_UPLOAD_MAX * 4)
			if !n_ok || (lengths > 1 && n != r.body_len) do return 400, false
			r.body_len = n
		}
		r.headers[r.header_count] = h
		r.header_count += 1
	}
	conn := phone_header(r, "connection")
	if strings.contains(strings.to_lower(conn, context.temp_allocator), "close") do r.keep_alive = false

	path := target
	if q := strings.index_byte(target, '?'); q >= 0 {
		path, r.query = target[:q], target[q + 1:]
	}
	for raw in strings.split_iterator(&path, "/") {
		if len(raw) == 0 do continue
		seg, seg_ok := phone_percent_decode(raw, false)
		if !seg_ok || strings.index_byte(seg, 0) >= 0 do return 400, false
		if r.seg_count == PHONE_SEGS_MAX do return 404, false
		r.segs[r.seg_count] = seg
		r.seg_count += 1
	}
	return 200, true
}

// First header of that name, as 1.0 reads it.
phone_header :: proc(r: ^Phone_Request, name: string) -> string {
	for h in r.headers[:r.header_count] do if strings.equal_fold(h.name, name) do return h.value
	return ""
}

phone_parse_uint :: proc(s: string, limit: int) -> (int, bool) {
	if len(s) == 0 || len(s) > 18 do return 0, false
	n := 0
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' do return 0, false
		n = n * 10 + int(s[i] - '0')
	}
	return n, n <= limit
}

phone_percent_decode :: proc(s: string, plus_is_space: bool, allocator := context.temp_allocator) -> (string, bool) {
	if strings.index_byte(s, '%') < 0 && !(plus_is_space && strings.index_byte(s, '+') >= 0) {
		return s, utf8.valid_string(s)
	}
	out := make([dynamic]u8, 0, len(s), allocator)
	hex :: proc(b: u8) -> int {
		switch b {
		case '0' ..= '9': return int(b - '0')
		case 'a' ..= 'f': return int(b - 'a') + 10
		case 'A' ..= 'F': return int(b - 'A') + 10
		}
		return -1
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' {
			if i + 2 >= len(s) do return "", false
			h, l := hex(s[i + 1]), hex(s[i + 2])
			if h < 0 || l < 0 do return "", false
			append(&out, u8(h << 4 | l))
			i += 2
		} else if plus_is_space && s[i] == '+' {
			append(&out, ' ')
		} else {
			append(&out, s[i])
		}
	}
	return string(out[:]), utf8.valid_string(string(out[:]))
}

phone_query :: proc(r: ^Phone_Request, key: string) -> (string, bool) {
	q := r.query
	for pair in strings.split_iterator(&q, "&") {
		eq := strings.index_byte(pair, '=')
		k := eq < 0 ? pair : pair[:eq]
		if k != key do continue
		return phone_percent_decode(eq < 0 ? "" : pair[eq + 1:], true)
	}
	return "", false
}

// ── Replies ──────────────────────────────────────────────────────────────────

Phone_Response :: struct {
	status: int,
	ctype:  string, // "" = JSON
	body:   [dynamic]u8, // temp allocator
	extra:  string, // whole header lines, each ending \r\n
	stream: bool, // the handler already wrote to the socket; the connection ends
}

phone_reason :: proc(status: int) -> string {
	switch status {
	case 200: return "OK"
	case 202: return "Accepted"
	case 206: return "Partial Content"
	case 303: return "See Other"
	case 400: return "Bad Request"
	case 401: return "Unauthorized"
	case 403: return "Forbidden"
	case 404: return "Not Found"
	case 405: return "Method Not Allowed"
	case 409: return "Conflict"
	case 413: return "Payload Too Large"
	case 416: return "Range Not Satisfiable"
	case 500: return "Internal Server Error"
	case 502: return "Bad Gateway"
	case 503: return "Service Unavailable"
	}
	return "Error"
}

PHONE_SECURITY_HEADERS :: "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'\r\n"

phone_response_head :: proc(res: ^Phone_Response, keep: bool, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: %s\r\n%s%s\r\n",
		res.status, phone_reason(res.status), len(res.ctype) > 0 ? res.ctype : "application/json; charset=utf-8",
		len(res.body), keep ? "keep-alive" : "close", PHONE_SECURITY_HEADERS, res.extra, allocator = allocator)
}

phone_error :: proc(res: ^Phone_Response, status: int, msg: string, code := "") {
	res.status = status
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"error":`)
	phone_json_str(&sb, msg)
	if len(code) > 0 {
		strings.write_string(&sb, `,"code":`)
		phone_json_str(&sb, code)
	}
	strings.write_byte(&sb, '}')
	res.body = sb.buf
}

phone_ok :: proc(res: ^Phone_Response, body := `{"ok":true}`) {
	res.status = 200
	res.body = make([dynamic]u8, 0, len(body), context.temp_allocator)
	append(&res.body, body)
}

// A JSON string that is always valid UTF-8: one bad byte from a program's title would otherwise
// make the phone drop the whole list.
phone_json_str :: proc(sb: ^strings.Builder, s: string) {
	if utf8.valid_string(s) {
		json_write_str(sb, s)
		return
	}
	json_write_str(sb, strings.to_valid_utf8(s, "�", context.temp_allocator))
}

// At most `n` bytes of `s`, cut at a character.
phone_clip :: proc(s: string, n: int) -> string {
	if len(s) <= n do return s
	e := n
	for e > 0 && (s[e] & 0xC0) == 0x80 do e -= 1
	return s[:e]
}

// One SSE frame. `data` is JSON, so it never holds a newline.
phone_sse_frame :: proc(sb: ^strings.Builder, event, data: string) {
	strings.write_string(sb, "event: ")
	strings.write_string(sb, event)
	strings.write_string(sb, "\ndata: ")
	strings.write_string(sb, data)
	strings.write_string(sb, "\n\n")
}
