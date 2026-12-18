package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// PUBLISHED ARTIFACTS & PREVIEW REGISTRY (~/.diri-odin/artifacts.json)
//
// Additive persistent artifact registry shared across:
//   - Local CLI (`artifact publish|list|remove`, `preview list`)
//   - Sidebar / Workspace Inspector (`workspace_collect_session_artifacts`)
//   - Phone / Remote HTTP API (`/api/session/<id>/artifacts`, `/api/artifacts/<id>`)
// ═════════════════════════════════════════════════════════════════════════════

ARTIFACTS_SCHEMA_VERSION :: 1
ARTIFACTS_FILE_NAME      :: "artifacts.json"
ARTIFACTS_MAX_STORED     :: 256
ARTIFACTS_MAX_READ_BYTES :: 256 * 1024

Published_Artifact :: struct {
	id:              string,
	session_id:      string,
	team_id:         string,
	kind:            string, // "file", "url", "markdown", "html", "preview", "diff"
	title:           string,
	path:            string,
	url:             string,
	content_preview: string,
	mime_type:       string,
	cwd:             string,
	created_at:      i64,
}

Artifact_Store :: struct {
	path:     string,
	loaded:   bool,
	next_seq: i64,
	items:    [dynamic]Published_Artifact,
}

g_artifacts_store: Artifact_Store

published_artifact_destroy :: proc(a: ^Published_Artifact) {
	delete(a.id)
	delete(a.session_id)
	delete(a.team_id)
	delete(a.kind)
	delete(a.title)
	delete(a.path)
	delete(a.url)
	delete(a.content_preview)
	delete(a.mime_type)
	delete(a.cwd)
	a^ = {}
}

artifact_store_destroy :: proc(s: ^Artifact_Store) {
	delete(s.path)
	for &it in s.items do published_artifact_destroy(&it)
	delete(s.items)
	s^ = {}
}

artifact_default_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/%s", diri_ensure_data_dir(), ARTIFACTS_FILE_NAME, allocator = allocator)
}

artifact_kind_normalize :: proc(raw: string, path, url: string) -> (string, bool) {
	k := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
	if len(k) == 0 {
		if len(url) > 0 {
			low := strings.to_lower(url, context.temp_allocator)
			if strings.contains(low, "localhost:") || strings.contains(low, "127.0.0.1:") || strings.contains(low, ".vercel.app") {
				return "preview", true
			}
			return "url", true
		}
		lowp := strings.to_lower(path, context.temp_allocator)
		if strings.has_suffix(lowp, ".html") || strings.has_suffix(lowp, ".htm") do return "html", true
		if strings.has_suffix(lowp, ".md") || strings.has_suffix(lowp, ".markdown") do return "markdown", true
		if strings.has_suffix(lowp, ".diff") || strings.has_suffix(lowp, ".patch") do return "diff", true
		return "file", true
	}
	switch k {
	case "file", "url", "markdown", "html", "preview", "diff":
		return k, true
	}
	return "", false
}

artifact_infer_mime :: proc(kind, path: string) -> string {
	switch kind {
	case "html":     return "text/html; charset=utf-8"
	case "markdown": return "text/markdown; charset=utf-8"
	case "diff":     return "text/x-diff; charset=utf-8"
	case "url", "preview": return "text/uri-list"
	}
	low := strings.to_lower(path, context.temp_allocator)
	switch {
	case strings.has_suffix(low, ".json"): return "application/json; charset=utf-8"
	case strings.has_suffix(low, ".html"), strings.has_suffix(low, ".htm"): return "text/html; charset=utf-8"
	case strings.has_suffix(low, ".md"):   return "text/markdown; charset=utf-8"
	case strings.has_suffix(low, ".png"):  return "image/png"
	case strings.has_suffix(low, ".jpg"), strings.has_suffix(low, ".jpeg"): return "image/jpeg"
	case strings.has_suffix(low, ".svg"):  return "image/svg+xml"
	}
	return "text/plain; charset=utf-8"
}

artifact_write_json :: proc(sb: ^strings.Builder, a: ^Published_Artifact) {
	strings.write_string(sb, `{"id":`)
	json_write_str(sb, a.id)
	strings.write_string(sb, `,"session_id":`)
	json_write_str(sb, a.session_id)
	if len(a.team_id) > 0 {
		strings.write_string(sb, `,"team_id":`)
		json_write_str(sb, a.team_id)
	}
	strings.write_string(sb, `,"kind":`)
	json_write_str(sb, a.kind)
	strings.write_string(sb, `,"title":`)
	json_write_str(sb, a.title)
	if len(a.path) > 0 {
		strings.write_string(sb, `,"path":`)
		json_write_str(sb, a.path)
	}
	if len(a.url) > 0 {
		strings.write_string(sb, `,"url":`)
		json_write_str(sb, a.url)
	}
	if len(a.content_preview) > 0 {
		strings.write_string(sb, `,"content_preview":`)
		json_write_str(sb, a.content_preview)
	}
	strings.write_string(sb, `,"mime_type":`)
	json_write_str(sb, len(a.mime_type) > 0 ? a.mime_type : "text/plain; charset=utf-8")
	if len(a.cwd) > 0 {
		strings.write_string(sb, `,"cwd":`)
		json_write_str(sb, a.cwd)
	}
	fmt.sbprintf(sb, `,"created_at":%d}`, a.created_at)
}

artifact_store_save :: proc(s: ^Artifact_Store) -> bool {
	if len(s.path) == 0 do s.path = artifact_default_path()
	if sl := strings.last_index_byte(s.path, '/'); sl > 0 {
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(s.path[:sl], context.temp_allocator))
	}
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"artifacts":[`, ARTIFACTS_SCHEMA_VERSION)
	for &it, i in s.items {
		if i > 0 do strings.write_byte(&sb, ',')
		artifact_write_json(&sb, &it)
	}
	strings.write_string(&sb, "]}\n")
	payload := strings.to_string(sb)
	bytes := transmute([]u8)payload
	return diri_atomic_write_file(strings.clone_to_cstring(s.path, context.temp_allocator), raw_data(bytes), i32(len(bytes))) == 0
}

artifact_store_load :: proc(s: ^Artifact_Store, path: string) {
	s.loaded = true
	if len(path) == 0 do return
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return
	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	arr, has_a := root["artifacts"].(json.Array)
	if !has_a do return

	for &it in s.items do published_artifact_destroy(&it)
	clear(&s.items)

	for item in arr {
		ao := item.(json.Object) or_continue
		id := json_obj_str(ao, "id", "")
		if len(id) == 0 do continue
		append(&s.items, Published_Artifact{
			id              = strings.clone(id),
			session_id      = strings.clone(json_obj_str(ao, "session_id", "")),
			team_id         = strings.clone(json_obj_str(ao, "team_id", "")),
			kind            = strings.clone(json_obj_str(ao, "kind", "file")),
			title           = strings.clone(json_obj_str(ao, "title", id)),
			path            = strings.clone(json_obj_str(ao, "path", "")),
			url             = strings.clone(json_obj_str(ao, "url", "")),
			content_preview = strings.clone(json_obj_str(ao, "content_preview", "")),
			mime_type       = strings.clone(json_obj_str(ao, "mime_type", "text/plain; charset=utf-8")),
			cwd             = strings.clone(json_obj_str(ao, "cwd", "")),
			created_at      = json_obj_i64(ao, "created_at", 0),
		})
	}
}

artifact_store_ensure_loaded :: proc(s: ^Artifact_Store) {
	if s.loaded do return
	if len(s.path) == 0 do s.path = artifact_default_path()
	artifact_store_load(s, s.path)
}

artifact_publish :: proc(
	s: ^Artifact_Store,
	session_id, team_id, kind_raw, title, path, url, content, cwd: string,
) -> (idx: int, err: string) {
	artifact_store_ensure_loaded(s)
	clean_title := strings.trim_space(title)
	clean_path := strings.trim_space(path)
	clean_url := strings.trim_space(url)
	clean_content := strings.trim_space(content)
	if len(clean_path) == 0 && len(clean_url) == 0 && len(clean_content) == 0 {
		return -1, "Provide path, url, or content to publish an artifact"
	}
	if len(clean_path) > 0 && strings.contains(clean_path, "..") {
		return -1, "Artifact path must not contain '..'"
	}
	kind, kok := artifact_kind_normalize(kind_raw, clean_path, clean_url)
	if !kok do return -1, "Unknown artifact kind (use file, url, markdown, html, preview, or diff)"

	if len(clean_title) == 0 {
		if len(clean_path) > 0 {
			clean_title = clean_path
			if sl := strings.last_index_byte(clean_path, '/'); sl >= 0 && sl + 1 < len(clean_path) {
				clean_title = clean_path[sl + 1:]
			}
		} else if len(clean_url) > 0 {
			clean_title = clean_url
		} else {
			clean_title = "Artifact"
		}
	}

	preview := clip_utf8(clean_content, 4096)
	if len(preview) == 0 && len(clean_path) > 0 && os.exists(clean_path) {
		if raw, rerr := os.read_entire_file_from_path(clean_path, context.temp_allocator); rerr == nil && len(raw) > 0 {
			preview = clip_utf8(string(raw), 1024)
		}
	}

	now := diri_now_unix()
	s.next_seq += 1
	a := Published_Artifact{
		id              = fmt.aprintf("art-%d-%d", now, s.next_seq),
		session_id      = strings.clone(strings.trim_space(session_id)),
		team_id         = strings.clone(strings.trim_space(team_id)),
		kind            = strings.clone(kind),
		title           = strings.clone(clean_title),
		path            = strings.clone(clean_path),
		url             = strings.clone(clean_url),
		content_preview = strings.clone(preview),
		mime_type       = strings.clone(artifact_infer_mime(kind, clean_path)),
		cwd             = strings.clone(strings.trim_space(cwd)),
		created_at      = now,
	}
	inject_at(&s.items, 0, a)
	for len(s.items) > ARTIFACTS_MAX_STORED {
		published_artifact_destroy(&s.items[len(s.items) - 1])
		pop(&s.items)
	}
	_ = artifact_store_save(s)
	hooks_ext_emit("artifact.published", fmt.tprintf(`{{"id":%q,"session_id":%q,"kind":%q}}`, s.items[0].id, s.items[0].session_id, s.items[0].kind))
	return 0, ""
}

artifact_find :: proc(s: ^Artifact_Store, id: string) -> int {
	for &it, i in s.items do if it.id == id do return i
	return -1
}

artifact_remove :: proc(s: ^Artifact_Store, id: string) -> bool {
	artifact_store_ensure_loaded(s)
	idx := artifact_find(s, id)
	if idx < 0 do return false
	published_artifact_destroy(&s.items[idx])
	ordered_remove(&s.items, idx)
	_ = artifact_store_save(s)
	return true
}

// Safely reads previewable artifact content (for CLI / Phone / Remote preview).
artifact_read_content :: proc(a: ^Published_Artifact, allocator := context.temp_allocator) -> (body: string, mime: string, ok: bool) {
	if a == nil do return "", "", false
	mime = len(a.mime_type) > 0 ? a.mime_type : "text/plain; charset=utf-8"
	if len(a.path) > 0 {
		if strings.contains(a.path, "..") do return "", "", false
		st, serr := os.stat(a.path, context.temp_allocator)
		if serr != nil || st.type != .Regular do return "", "", false
		raw, rerr := os.read_entire_file_from_path(a.path, context.temp_allocator)
		if rerr != nil do return "", "", false
		n := min(len(raw), ARTIFACTS_MAX_READ_BYTES)
		return strings.clone(string(raw[:n]), allocator), mime, true
	}
	if len(a.content_preview) > 0 {
		return strings.clone(a.content_preview, allocator), mime, true
	}
	if len(a.url) > 0 {
		return strings.clone(a.url, allocator), "text/uri-list", true
	}
	return "", "", false
}

// Appends published artifacts for `session_id` into the Workspace Inspector's Captured_Artifact list.
artifacts_append_for_session :: proc(session_id: string, out: ^[MAX_CAPTURED_ARTIFACTS]Captured_Artifact, count: ^int) {
	if len(session_id) == 0 || count^ >= MAX_CAPTURED_ARTIFACTS do return
	artifact_store_ensure_loaded(&g_artifacts_store)
	for &it in g_artifacts_store.items {
		if count^ >= MAX_CAPTURED_ARTIFACTS do break
		if it.session_id != session_id do continue
		target := len(it.url) > 0 ? it.url : (len(it.path) > 0 ? fmt.tprintf("file://%s", it.path) : "")
		if len(target) == 0 do continue
		dup := false
		for i in 0 ..< count^ do if artifact_url(&out[i]) == target { dup = true; break }
		if dup do continue
		a := &out[count^]
		a^ = Captured_Artifact{kind = (it.kind == "preview" || it.kind == "html") ? .Preview : .Link}
		un := min(len(target), len(a.url_buf))
		copy(a.url_buf[:un], target[:un])
		a.url_len = un
		ln := min(len(it.title), len(a.label_buf))
		copy(a.label_buf[:ln], it.title[:ln])
		a.label_len = ln
		count^ += 1
	}
}

// ── Daemon op handler for artifacts ──────────────────────────────────────────

artifact_daemon_handle_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> (handled: bool, reply: string) {
	switch op {
	case "artifact_publish":
		sid := json_obj_str(obj, "session_id", "")
		tid := json_obj_str(obj, "team_id", "")
		kind := json_obj_str(obj, "kind", "")
		title := json_obj_str(obj, "title", "")
		path := json_obj_str(obj, "path", "")
		url := json_obj_str(obj, "url", "")
		content := json_obj_str(obj, "content", "")
		cwd := json_obj_str(obj, "cwd", "")
		if len(cwd) == 0 && len(sid) > 0 {
			if ti := store_find_thread(&d.state, sid); ti >= 0 do cwd = d.state.threads[ti].cwd
		}
		if len(tid) == 0 && len(sid) > 0 {
			if ti := store_find_thread(&d.state, sid); ti >= 0 do tid = d.state.threads[ti].team_id
		}
		idx, err := artifact_publish(&d.artifacts, sid, tid, kind, title, path, url, content, cwd)
		if len(err) > 0 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"error":`)
			json_write_str(&sb, err)
			strings.write_byte(&sb, '}')
			out := strings.to_string(sb)
			if client_fd >= 0 do daemon_send_line(client_fd, out)
			return true, out
		}
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"artifact":`)
		artifact_write_json(&sb, &d.artifacts.items[idx])
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "artifact_list":
		artifact_store_ensure_loaded(&d.artifacts)
		sid := json_obj_str(obj, "session_id", "")
		tid := json_obj_str(obj, "team_id", "")
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"version":1,"artifacts":[`)
		emitted := 0
		for &it in d.artifacts.items {
			if len(sid) > 0 && it.session_id != sid do continue
			if len(tid) > 0 && it.team_id != tid do continue
			if emitted > 0 do strings.write_byte(&sb, ',')
			artifact_write_json(&sb, &it)
			emitted += 1
		}
		fmt.sbprintf(&sb, `],"count":%d}`, emitted)
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "artifact_remove":
		id := json_obj_str(obj, "id", "")
		ok := artifact_remove(&d.artifacts, id)
		out := ok ? fmt.tprintf(`{{"ev":"mcp_result","ok":true,"id":%q}}`, id) : fmt.tprintf(`{{"ev":"mcp_result","ok":false,"error":"No such artifact: %s"}}`, id)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out
	}
	return false, ""
}
