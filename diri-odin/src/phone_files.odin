package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// Files, media and outputs for a session: lets the phone play videos (with HTTP Range), render
// local HTML pages with their assets, zoom images, view PDFs and inspect code/text outputs.
//
//   GET /api/session/<id>/files?q=&limit=500   workspace file listing (git or bounded walk)
//   GET /api/session/<id>/file?path=<path>     file bytes with MIME type & HTTP Range (206)
//   GET /api/session/<id>/file/info?path=...   lightweight metadata probe
//   Both take &message=<id>, the message the path was tapped in.

PHONE_FILE_MAX        :: i64(256 << 20) // 256 MB cap for streamed media
PHONE_FILE_INLINE_MAX :: i64(8 << 20)   // 8 MB in-memory cap when not streaming to a socket
PHONE_FILES_MAX       :: 2000
PHONE_STREAM_CHUNK    :: 64 * 1024

phone_file_mime :: proc(path: string) -> string {
	buf: [16]u8
	low, ok := file_ext_lower(path, buf[:])
	if !ok do return "application/octet-stream"
	switch low {
	// Images
	case "png":        return "image/png"
	case "jpg", "jpeg":return "image/jpeg"
	case "gif":        return "image/gif"
	case "webp":       return "image/webp"
	case "heic":       return "image/heic"
	case "svg":        return "image/svg+xml"
	case "ico":        return "image/x-icon"
	case "bmp":        return "image/bmp"
	case "avif":       return "image/avif"
	// Video
	case "mp4":        return "video/mp4"
	case "mov":        return "video/quicktime"
	case "m4v":        return "video/x-m4v"
	case "webm":       return "video/webm"
	case "mkv":        return "video/x-matroska"
	// Audio
	case "mp3":        return "audio/mpeg"
	case "m4a":        return "audio/mp4"
	case "wav":        return "audio/wav"
	case "aac":        return "audio/aac"
	case "ogg":        return "audio/ogg"
	case "flac":       return "audio/flac"
	// Web & Documents
	case "html", "htm":return "text/html; charset=utf-8"
	case "css":        return "text/css; charset=utf-8"
	case "js", "mjs", "cjs": return "application/javascript; charset=utf-8"
	case "json", "map":return "application/json; charset=utf-8"
	case "xml":        return "application/xml; charset=utf-8"
	case "wasm":       return "application/wasm"
	case "pdf":        return "application/pdf"
	case "woff":       return "font/woff"
	case "woff2":      return "font/woff2"
	case "ttf":        return "font/ttf"
	case "otf":        return "font/otf"
	case "md", "markdown", "mdx": return "text/markdown; charset=utf-8"
	case "csv":        return "text/csv; charset=utf-8"
	// Code & text
	case "txt", "log", "out", "err", "diff", "patch", "env", "ini", "cfg", "conf",
	     "yaml", "yml", "toml", "sh", "bash", "zsh", "fish", "ps1", "bat",
	     "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm", "metal", "shader", "glsl", "wgsl",
	     "odin", "swift", "rs", "go", "py", "rb", "ts", "tsx", "jsx", "java", "kt", "kts",
	     "cs", "php", "lua", "zig", "sql", "graphql", "gql", "proto", "lean", "makefile",
	     "dockerfile", "plist", "xcconfig", "pbxproj", "gitignore", "gitattributes":
		return "text/plain; charset=utf-8"
	}
	return "application/octet-stream"
}

phone_file_kind :: proc(path: string) -> string {
	buf: [16]u8
	low, ok := file_ext_lower(path, buf[:])
	if !ok {
		base := att_base_name(path)
		for b in FILE_LINK_BARE_NAMES do if base == b do return "code"
		return "binary"
	}
	switch low {
	case "mp4", "mov", "m4v", "webm", "mkv":
		return "video"
	case "mp3", "m4a", "wav", "aac", "ogg", "flac":
		return "audio"
	case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "ico", "bmp", "avif":
		return "image"
	case "html", "htm":
		return "html"
	case "pdf":
		return "pdf"
	case "md", "markdown", "mdx":
		return "markdown"
	case "txt", "log", "out", "err", "csv":
		return "text"
	case "diff", "patch", "json", "yaml", "yml", "toml", "xml", "css", "js", "mjs", "cjs",
	     "ts", "tsx", "jsx", "swift", "odin", "rs", "go", "py", "rb", "c", "h", "cc", "cpp",
	     "cxx", "hpp", "m", "mm", "metal", "shader", "glsl", "wgsl", "sh", "bash", "zsh",
	     "fish", "ps1", "java", "kt", "cs", "php", "lua", "zig", "sql", "graphql", "proto",
	     "lean", "ini", "cfg", "conf", "env", "plist":
		return "code"
	}
	return "binary"
}

@(private = "file")
phone_is_regular :: proc(p: string) -> bool {
	if len(p) == 0 || strings.index_byte(p, 0) >= 0 do return false
	fi, err := os.stat(p, context.temp_allocator)
	return err == nil && fi.type == .Regular
}

// A step's picture in Diri's own folder. Its name may have dots in it; its path may not climb out.
phone_is_kept_media :: proc(p: string) -> bool {
	return step_media_is_kept(p) && !strings.contains(path_own(p), "/../") && phone_is_regular(p)
}

// Resolves a path asked for by the phone for a session: relative to the session's cwd, git top,
// unique repo suffix, an absolute / ~/ regular file (e.g. /tmp/recording.mp4, ~/Desktop/a.html), or
// in a folder named beside it in the chat (phone_file_beside). `msg_id`: the message it was tapped in,
// "" from an app that doesn't say. `why`: what to tell the person when it isn't found.
phone_file_resolve :: proc(id: string, surface: Phone_Surface, raw_path: string, msg_id := "") -> (abs: string, why: string, ok: bool) {
	why = "no such file"
	if len(raw_path) == 0 || len(raw_path) > 4096 || strings.index_byte(raw_path, 0) >= 0 do return
	p := strings.trim_space(raw_path)
	p = strings.trim_prefix(p, FILE_LINK_SCHEME)
	if strings.has_prefix(p, "file://") {
		p = p[len("file://"):]
		if len(p) > 2 && p[0] == '/' && path_drive_len(p[1:]) == 2 do p = p[1:]
	}
	// Strip line/column suffix if a caller passed `src/foo.swift:42` or `foo.swift#L42`.
	if ref, rok := file_ref_parse(p, true); rok && (ref.line > 0 || ref.col > 0) && !phone_is_regular(p) {
		p = ref.path
	}
	try_path :: proc(cand, cwd: string) -> string {
		s := path_own(cand)
		if strings.has_prefix(s, "~/") {
			home := os.get_env("HOME", context.temp_allocator)
			full := fmt.tprintf("%s/%s", strings.trim_right(home, "/"), s[2:])
			return phone_is_regular(full) ? full : ""
		}
		if path_abs(s) {
			if phone_is_regular(s) do return s
			// "/src/x.ts" in a chat sometimes means repo-relative.
			if len(s) > 1 && s[0] == '/' do s = s[1:]
			else do return ""
		}
		for strings.has_prefix(s, "./") do s = s[2:]
		if len(s) == 0 do return ""
		b := strings.trim_right(path_own(cwd), "/")
		if len(b) > 0 {
			joined := fmt.tprintf("%s/%s", b, s)
			if phone_is_regular(joined) do return joined
		}
		top := ""
		if len(b) > 0 {
			if t, tok := cp_git(b, {"rev-parse", "--show-toplevel"}); tok do top = t
		}
		if len(top) > 0 {
			joined := fmt.tprintf("%s/%s", strings.trim_right(path_own(top), "/"), s)
			if phone_is_regular(joined) do return joined
			if strings.has_prefix(s, "a/") || strings.has_prefix(s, "b/") {
				ab := fmt.tprintf("%s/%s", strings.trim_right(path_own(top), "/"), s[2:])
				if phone_is_regular(ab) do return ab
			}
			// Unique suffix in repository
			out, _ := cp_git(top, {"ls-files", "-z", "--cached", "--others", "--exclude-standard"})
			hit := ""
			rest := out
			for q in strings.split_iterator(&rest, "\x00") {
				if q == s || (strings.has_suffix(q, s) && len(q) > len(s) && q[len(q) - len(s) - 1] == '/') {
					if len(hit) > 0 { hit = ""; break }
					hit = q
				}
			}
			if len(hit) > 0 {
				full := fmt.tprintf("%s/%s", strings.trim_right(path_own(top), "/"), hit)
				if phone_is_regular(full) do return full
			}
		}
		return ""
	}

	if phone_is_kept_media(p) do return p, "", true // a step's picture is here, wherever the session runs
	cwd, host := phone_session_dir(id, surface)
	if len(host) > 0 do return "", "Files on a host aren't available on the phone yet.", false
	if found := try_path(p, cwd); len(found) > 0 do return found, "", true
	dec, dok := phone_percent_decode(p, false)
	if !dok do dec = p
	if dec != p {
		if found := try_path(dec, cwd); len(found) > 0 do return found, "", true
	}
	if path_abs(path_own(p)) || strings.has_prefix(p, "~/") do return "", "There is no file at that path.", false
	if surface == .Chat {
		if found := phone_file_beside(id, msg_id, p, cwd); len(found) > 0 do return found, "", true
		if dec != p {
			if found := phone_file_beside(id, msg_id, dec, cwd); len(found) > 0 do return found, "", true
		}
	}
	if len(cwd) > 0 {
		in_chat := surface == .Chat ? " and the folders named with it in the chat" : ""
		why = fmt.tprintf("Diri looked in %s%s.", ctx_short_path(cwd), in_chat)
	}
	return "", why, false
}

PHONE_BESIDE_MAX :: 8 // messages naming the file that are read for folders

@(private = "file")
Beside :: struct {
	id, msg_id, name: string,
	texts:            strings.Builder, // heap; the messages to read, first the best, each ended by 0
}

// An agent often names a folder once and then lists what is in it: "Files are in `~/out/`: `a.png`,
// `b.png`". Looks for `name` in the folders named by the message it was tapped in, else by the newest
// ones naming it, and by the prompt each of those answers.
@(private = "file")
phone_file_beside :: proc(id, msg_id, name, cwd: string) -> string {
	q := Beside{id = id, msg_id = msg_id, name = name, texts = strings.builder_make()}
	defer strings.builder_destroy(&q.texts)
	_ = phone_on_main(&q, proc(d: ^Daemon, q: ^Beside) {
		ti := store_find_thread(&d.state, q.id)
		if ti < 0 do return
		msgs := d.state.threads[ti].messages[:]
		add :: proc(q: ^Beside, msgs: []Store_Message, i: int) {
			strings.write_string(&q.texts, msgs[i].text)
			strings.write_byte(&q.texts, 0)
			if msgs[i].from_user do return
			#reverse for &m in msgs[:i] do if m.from_user {
				strings.write_string(&q.texts, m.text)
				strings.write_byte(&q.texts, 0)
				return
			}
		}
		tapped := -1
		if len(q.msg_id) > 0 do #reverse for &m, i in msgs do if phone_msg_id(&m, i) == q.msg_id {
			tapped = i
			add(q, msgs, i)
			break
		}
		n := 0
		#reverse for &m, i in msgs {
			if n >= PHONE_BESIDE_MAX do break
			if i == tapped || !strings.contains(m.text, q.name) do continue
			add(q, msgs, i)
			n += 1
		}
	})
	rest := strings.to_string(q.texts)
	for text in strings.split_iterator(&rest, "\x00") {
		if found := phone_file_in_named_folders(text, name, cwd); len(found) > 0 do return found
	}
	return ""
}

// The file `name` in the first folder `text` names that has it: "" when none does. A folder counts as
// written (`~/out/`, `/tmp/x`, `../shots`), or as the place of a file named whole (`/tmp/x/a.png`).
phone_file_in_named_folders :: proc(text, name, cwd: string) -> string {
	look :: proc(word, name, cwd: string) -> string {
		w := strings.trim_space(word)
		w = strings.trim_prefix(w, "file://")
		if ref, ok := file_ref_parse(w, true); ok do w = ref.path // without ":42"
		w = path_own(strings.trim_right(w, ".,;:!?"))
		if len(w) < 2 || len(w) > 1024 || strings.index_byte(w, '/') < 0 || strings.contains(w, "://") do return ""
		if strings.has_prefix(w, "~/") {
			w = fmt.tprintf("%s/%s", strings.trim_right(os.get_env("HOME", context.temp_allocator), "/"), w[2:])
		} else if !path_abs(w) {
			if len(cwd) == 0 do return ""
			w = fmt.tprintf("%s/%s", strings.trim_right(path_own(cwd), "/"), w)
		}
		if full := fmt.tprintf("%s/%s", strings.trim_right(w, "/"), name); phone_is_regular(full) do return full
		if phone_is_regular(w) {
			if full := fmt.tprintf("%s/%s", w[:strings.last_index_byte(w, '/')], name); phone_is_regular(full) do return full
		}
		return ""
	}
	name := path_own(name)
	for strings.has_prefix(name, "./") do name = name[2:]
	if len(name) == 0 do return ""
	rest := text
	code := false
	for part in strings.split_iterator(&rest, "`") {
		// Inline code can hold a folder with spaces in its name, so it is tried whole first.
		if code && strings.index_byte(part, '\n') < 0 {
			if found := look(part, name, cwd); len(found) > 0 do return found
		}
		code = !code
		words := part
		for len(words) > 0 {
			end := strings.index_any(words, " \t\r\n\"'<>()[]*|,")
			word := end < 0 ? words : words[:end]
			words = end < 0 ? "" : words[end + 1:]
			if found := look(word, name, cwd); len(found) > 0 do return found
		}
	}
	return ""
}

// Parses an HTTP `Range` header ("bytes=start-end", "bytes=start-", "bytes=-suffix").
phone_parse_range :: proc(hdr: string, total: i64) -> (start, end: i64, has_range, valid: bool) {
	if len(hdr) == 0 do return 0, total > 0 ? total - 1 : 0, false, true
	has_range = true
	if total <= 0 || !strings.has_prefix(hdr, "bytes=") do return 0, 0, true, false
	spec := strings.trim_space(hdr[len("bytes="):])
	// Multi-range not needed; take single range only.
	if strings.index_byte(spec, ',') >= 0 do return 0, 0, true, false
	dash := strings.index_byte(spec, '-')
	if dash < 0 do return 0, 0, true, false
	a := strings.trim_space(spec[:dash])
	b := strings.trim_space(spec[dash + 1:])
	if len(a) == 0 {
		// Suffix range: last N bytes.
		n, ok := strconv.parse_i64(b)
		if !ok || n <= 0 do return 0, 0, true, false
		if n >= total do return 0, total - 1, true, true
		return total - n, total - 1, true, true
	}
	s, sok := strconv.parse_i64(a)
	if !sok || s < 0 || s >= total do return 0, 0, true, false
	if len(b) == 0 do return s, total - 1, true, true
	e, eok := strconv.parse_i64(b)
	if !eok || e < s do return 0, 0, true, false
	return s, min(e, total - 1), true, true
}

// Sends a regular file on disk, supporting HTTP Range (206) and chunked socket streaming for large
// media (e.g. MP4 recordings) so the gateway never holds large videos in RAM.
phone_send_file :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, abs_path: string) {
	fi, err := os.stat(abs_path, context.temp_allocator)
	if err != nil || fi.type != .Regular {
		phone_error(res, 404, "no such file")
		return
	}
	if fi.size > PHONE_FILE_MAX {
		phone_error(res, 413, "file is too large to preview")
		return
	}
	ctype := phone_file_mime(abs_path)
	kind := phone_file_kind(abs_path)
	total := fi.size
	range_hdr := r != nil ? phone_header(r, "range") : ""
	start, end, has_range, range_ok := phone_parse_range(range_hdr, total)
	if has_range && !range_ok {
		res.status = 416
		res.extra = fmt.tprintf("Content-Range: bytes */%d\r\nAccept-Ranges: bytes\r\n", total)
		phone_error(res, 416, "range not satisfiable")
		return
	}
	span := total == 0 ? i64(0) : (end - start + 1)
	status := has_range ? 206 : 200
	extra := strings.builder_make(context.temp_allocator)
	strings.write_string(&extra, "Accept-Ranges: bytes\r\n")
	fmt.sbprintf(&extra, "X-Diri-File-Kind: %s\r\nX-Diri-File-Size: %d\r\n", kind, total)
	// An agent often writes a new video over the old one: this is how the phone tells them apart.
	fmt.sbprintf(&extra, "ETag: \"%x-%x\"\r\n", time.to_unix_nanoseconds(fi.modification_time), total)
	if has_range {
		fmt.sbprintf(&extra, "Content-Range: bytes %d-%d/%d\r\n", start, end, total)
	}
	head_only := r != nil && r.method == .Head

	// Stream directly to socket for larger bodies so big MP4s don't bloat temp_allocator.
	if c != nil && c.fd > 0 && !head_only && span > 256 * 1024 {
		f, oerr := os.open(abs_path)
		if oerr != nil {
			phone_error(res, 404, "couldn't open file")
			return
		}
		defer os.close(f)
		if start > 0 {
			if _, serr := os.seek(f, start, .Start); serr != nil {
				phone_error(res, 500, "couldn't seek file")
				return
			}
		}
		res.stream = true
		head := fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n%s%s\r\n",
			status, phone_reason(status), ctype, span, PHONE_SECURITY_HEADERS, strings.to_string(extra))
		if !phone_send_all(c.fd, head) do return
		buf: [PHONE_STREAM_CHUNK]u8 = ---
		left := span
		for left > 0 {
			want := int(min(left, i64(len(buf))))
			n, rerr := os.read(f, buf[:want])
			if n <= 0 || (rerr != nil && rerr != .EOF) do return
			if !phone_send_all(c.fd, string(buf[:n])) do return
			left -= i64(n)
		}
		return
	}

	// Inline response (small files, HEAD, or in-process tests where c == nil).
	if span > PHONE_FILE_INLINE_MAX {
		phone_error(res, 413, "file is too large for an inline request; use a Range header")
		return
	}
	res.status = status
	res.ctype = ctype
	res.extra = strings.to_string(extra)
	if head_only || span == 0 do return
	f, oerr := os.open(abs_path)
	if oerr != nil {
		phone_error(res, 404, "couldn't open file")
		return
	}
	defer os.close(f)
	if start > 0 {
		if _, serr := os.seek(f, start, .Start); serr != nil {
			phone_error(res, 500, "couldn't seek file")
			return
		}
	}
	res.body = make([dynamic]u8, int(span), context.temp_allocator)
	got := 0
	for got < int(span) {
		n, rerr := os.read(f, res.body[got:int(span)])
		if n <= 0 || (rerr != nil && rerr != .EOF) do break
		got += n
	}
	resize(&res.body, got)
}

phone_file_get :: proc(c: ^Phone_Conn, r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	path, has := phone_query(r, "path")
	if !has || len(path) == 0 {
		phone_error(res, 400, "missing path")
		return
	}
	msg_id, _ := phone_query(r, "message")
	abs, why, ok := phone_file_resolve(id, surface, path, msg_id)
	if !ok {
		phone_error(res, 404, why)
		return
	}
	phone_send_file(c, r, res, abs)
}

phone_file_info :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	path, has := phone_query(r, "path")
	if !has || len(path) == 0 {
		phone_error(res, 400, "missing path")
		return
	}
	msg_id, _ := phone_query(r, "message")
	abs, why, ok := phone_file_resolve(id, surface, path, msg_id)
	if !ok {
		phone_error(res, 404, why)
		return
	}
	fi, err := os.stat(abs, context.temp_allocator)
	if err != nil || fi.type != .Regular {
		phone_error(res, 404, "no such file")
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"path":`)
	phone_json_str(&sb, abs)
	strings.write_string(&sb, `,"name":`)
	phone_json_str(&sb, att_base_name(abs))
	fmt.sbprintf(&sb, `,"size":%d,"mime":`, fi.size)
	phone_json_str(&sb, phone_file_mime(abs))
	strings.write_string(&sb, `,"kind":`)
	phone_json_str(&sb, phone_file_kind(abs))
	strings.write_byte(&sb, '}')
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
phone_walk_skip :: proc(name: string) -> bool {
	switch name {
	case ".git", "node_modules", ".build", "DerivedData", "target", ".next", ".turbo", "__pycache__", ".venv", "venv":
		return true
	}
	return false
}

@(private = "file")
phone_walk_dir :: proc(root, rel: string, out: ^[dynamic]string, limit: int) {
	if len(out) >= limit do return
	dir := len(rel) == 0 ? root : fmt.tprintf("%s/%s", root, rel)
	entries, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil do return
	for e in entries {
		if len(out) >= limit do return
		if len(e.name) == 0 || e.name == "." || e.name == ".." do continue
		if e.type == .Directory {
			if phone_walk_skip(e.name) do continue
			sub := len(rel) == 0 ? e.name : fmt.tprintf("%s/%s", rel, e.name)
			phone_walk_dir(root, sub, out, limit)
		} else if e.type == .Regular {
			p := len(rel) == 0 ? e.name : fmt.tprintf("%s/%s", rel, e.name)
			append(out, p)
		}
	}
}

phone_session_files :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	cwd, host := phone_session_dir(id, surface)
	if len(host) > 0 {
		phone_error(res, 404, "files on a host aren't available on the phone yet")
		return
	}
	if len(cwd) == 0 {
		phone_error(res, 404, "no folder for this session")
		return
	}
	q_raw, _ := phone_query(r, "q")
	q := strings.to_lower(strings.trim_space(q_raw), context.temp_allocator)
	limit := 500
	if lv, has := phone_query(r, "limit"); has {
		if n, ok := phone_parse_uint(lv, PHONE_FILES_MAX); ok do limit = clamp(n, 1, PHONE_FILES_MAX)
	}

	root := strings.trim_right(path_own(cwd), "/")
	is_git := false
	if top, ok := cp_git(root, {"rev-parse", "--show-toplevel"}); ok && len(top) > 0 {
		root = strings.trim_right(path_own(top), "/")
		is_git = true
	}

	paths := make([dynamic]string, 0, 256, context.temp_allocator)
	statuses := make(map[string]string, 64, context.temp_allocator)
	if is_git {
		if st, ok := cp_git(root, {"status", "--porcelain", "-z"}); ok {
			rest := st
			for entry in strings.split_iterator(&rest, "\x00") {
				if len(entry) < 4 do continue
				xy := entry[:2]
				p := entry[3:]
				if xy[0] == 'R' || xy[0] == 'C' {
					_, _ = strings.split_iterator(&rest, "\x00")
				}
				switch {
				case xy == "??": statuses[p] = "untracked"
				case xy[0] == 'A' || xy[1] == 'A': statuses[p] = "added"
				case xy[0] == 'D' || xy[1] == 'D': statuses[p] = "deleted"
				case xy[0] == 'R' || xy[1] == 'R': statuses[p] = "renamed"
				case: statuses[p] = "modified"
				}
			}
		}
		if out, ok := cp_git(root, {"ls-files", "-z", "--cached", "--others", "--exclude-standard"}); ok {
			rest := out
			for p in strings.split_iterator(&rest, "\x00") {
				if len(p) == 0 || p[len(p) - 1] == '/' do continue
				if len(q) > 0 && !strings.contains(strings.to_lower(p, context.temp_allocator), q) do continue
				append(&paths, p)
				if len(paths) > limit do break
			}
		}
	} else {
		all := make([dynamic]string, 0, 256, context.temp_allocator)
		phone_walk_dir(root, "", &all, PHONE_FILES_MAX)
		slice.sort(all[:])
		for p in all {
			if len(q) > 0 && !strings.contains(strings.to_lower(p, context.temp_allocator), q) do continue
			append(&paths, p)
			if len(paths) > limit do break
		}
	}

	truncated := len(paths) > limit
	count := min(len(paths), limit)
	sb := strings.builder_make(0, 8192, context.temp_allocator)
	strings.write_string(&sb, `{"root":`)
	phone_json_str(&sb, root)
	strings.write_string(&sb, `,"files":[`)
	for i in 0 ..< count {
		p := paths[i]
		if i > 0 do strings.write_byte(&sb, ',')
		full := fmt.tprintf("%s/%s", root, p)
		sz: i64 = 0
		if fi, serr := os.stat(full, context.temp_allocator); serr == nil && fi.type == .Regular do sz = fi.size
		strings.write_string(&sb, `{"path":`)
		phone_json_str(&sb, p)
		strings.write_string(&sb, `,"name":`)
		phone_json_str(&sb, att_base_name(p))
		fmt.sbprintf(&sb, `,"size":%d,"kind":`, sz)
		phone_json_str(&sb, phone_file_kind(p))
		if st, has_st := statuses[p]; has_st {
			strings.write_string(&sb, `,"status":`)
			phone_json_str(&sb, st)
		}
		strings.write_byte(&sb, '}')
	}
	fmt.sbprintf(&sb, `],"truncated":%v}`, truncated)
	phone_ok(res, strings.to_string(sb))
}
