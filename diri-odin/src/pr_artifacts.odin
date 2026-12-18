package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// GITHUB PR ARTIFACTS VIEWER
//
// Fetches PR commit artifacts on demand via `gh api` when the user opens the PR popover
// (cached 60 s per PR URL + head SHA, zero background polling, all network & extraction
// off the main thread).
//
//   - Only shown in the PR popover when at least one artifact exists (never "(0)").
//   - Markdown artifacts render cleanly via Diri's native Markdown renderer (words_md.odin).
//   - HTML artifacts display syntax-highlighted source in the viewer and can be opened safely
//     in the system browser via a private 0600 cache file (no raw HTML execution inside Diri).
// ═════════════════════════════════════════════════════════════════════════════

PR_ARTIFACTS_TTL_SECS    :: i64(60)
PR_ARTIFACTS_MAX         :: 16
PR_ARTIFACTS_CACHE_CAP   :: 8
PR_ARTIFACT_MAX_BYTES    :: 512 * 1024

Pr_Artifact_Kind :: enum u8 {
	Other,
	Markdown,
	Html,
}

Pr_Artifact :: struct {
	id:               i64,
	name_buf:         [128]u8,
	name_len:         int,
	size_bytes:       i64,
	kind:             Pr_Artifact_Kind,
	download_url_buf: [256]u8,
	download_url_len: int,
}

pr_artifact_name :: proc(a: ^Pr_Artifact) -> string {
	return string(a.name_buf[:a.name_len])
}

pr_artifact_download_url :: proc(a: ^Pr_Artifact) -> string {
	return string(a.download_url_buf[:a.download_url_len])
}

pr_artifact_classify_kind :: proc(name: string) -> Pr_Artifact_Kind {
	low := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	if strings.has_suffix(low, ".md") || strings.has_suffix(low, ".markdown") || strings.contains(low, "markdown") {
		return .Markdown
	}
	if strings.has_suffix(low, ".html") || strings.has_suffix(low, ".htm") || strings.contains(low, "html") {
		return .Html
	}
	return .Other
}

pr_artifact_format_size :: proc(bytes: i64, buf: []u8) -> string {
	if bytes <= 0 do return ""
	if bytes < 1024 do return fmt.bprintf(buf, "%d B", bytes)
	if bytes < 1024 * 1024 do return fmt.bprintf(buf, "%d KB", max(i64(1), (bytes + 512) / 1024))
	return fmt.bprintf(buf, "%.1f MB", f64(bytes) / (1024.0 * 1024.0))
}

// Parses "https://github.com/<owner>/<repo>/pull/<number>" -> (owner, repo, number, ok).
pr_url_parse_owner_repo :: proc(url: string) -> (owner, repo: string, number: int, ok: bool) {
	s := strings.trim_space(url)
	k := strings.index(s, "github.com/")
	if k < 0 do return "", "", 0, false
	rest := s[k + len("github.com/"):]
	// owner/repo/pull/N
	s1 := strings.index_byte(rest, '/')
	if s1 <= 0 do return "", "", 0, false
	owner = rest[:s1]
	rest = rest[s1 + 1:]
	s2 := strings.index_byte(rest, '/')
	if s2 <= 0 do return "", "", 0, false
	repo = rest[:s2]
	rest = rest[s2 + 1:]
	if !strings.has_prefix(rest, "pull/") do return "", "", 0, false
	num_s := rest[len("pull/"):]
	end := 0
	for end < len(num_s) && num_s[end] >= '0' && num_s[end] <= '9' do end += 1
	if end == 0 do return "", "", 0, false
	n, nok := strconv.parse_int(num_s[:end])
	if !nok || n <= 0 do return "", "", 0, false
	// Reject suspicious path characters in owner/repo before interpolating into gh api paths.
	for part in ([2]string{owner, repo}) {
		if part == "." || part == ".." do return "", "", 0, false
		for ch in transmute([]u8)part {
			valid := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.'
			if !valid do return "", "", 0, false
		}
	}
	return owner, repo, n, true
}

// Sanitizes an artifact filename for local cache storage (no path separators or traversal).
pr_artifact_safe_filename :: proc(id: i64, raw_name: string, ext: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 96, allocator)
	fmt.sbprintf(&sb, "%d-", id)
	base := raw_name
	if sl := strings.last_index_any(base, "/\\"); sl >= 0 do base = base[sl + 1:]
	written := 0
	for ch in transmute([]u8)base {
		if written >= 64 do break
		ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.'
		if ok {
			strings.write_byte(&sb, ch)
			written += 1
		} else {
			strings.write_byte(&sb, '_')
			written += 1
		}
	}
	if written == 0 do strings.write_string(&sb, "artifact")
	s := strings.to_string(sb)
	if len(ext) > 0 && !strings.has_suffix(strings.to_lower(s, context.temp_allocator), ext) {
		strings.write_string(&sb, ext)
		s = strings.to_string(sb)
	}
	return s
}

// Parses GitHub REST `GET /repos/{owner}/{repo}/actions/artifacts` JSON.
// Filters out expired artifacts and (when `head_sha` or `head_branch` is provided) matches the PR's
// workflow run so unrelated commits' artifacts are excluded.
pr_artifacts_parse_json :: proc(js, head_sha, head_branch: string, out: []Pr_Artifact) -> int {
	if len(js) == 0 || len(out) == 0 do return 0
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return 0
	root, is_o := val.(json.Object)
	if !is_o do return 0
	av, has := root["artifacts"]
	if !has do return 0
	arr, is_a := av.(json.Array)
	if !is_a do return 0

	n := 0
	for item in arr {
		if n >= len(out) do break
		ao, ok := item.(json.Object)
		if !ok do continue
		if json_obj_bool(ao, "expired", false) do continue
		id := json_obj_i64(ao, "id", 0)
		name := json_obj_str(ao, "name", "")
		if id <= 0 || len(name) == 0 do continue

		if len(head_sha) > 0 || len(head_branch) > 0 {
			matched := false
			if wv, has_w := ao["workflow_run"]; has_w {
				if wo, is_wo := wv.(json.Object); is_wo {
					run_sha := json_obj_str(wo, "head_sha", "")
					run_br := json_obj_str(wo, "head_branch", "")
					if len(head_sha) > 0 && len(run_sha) > 0 {
						matched = strings.equal_fold(run_sha, head_sha)
					} else if len(head_branch) > 0 && len(run_br) > 0 {
						matched = run_br == head_branch
					}
				}
			}
			if !matched do continue
		}

		dst := &out[n]
		dst^ = {}
		dst.id = id
		ws_set(dst.name_buf[:], &dst.name_len, name)
		dst.size_bytes = json_obj_i64(ao, "size_in_bytes", 0)
		dst.kind = pr_artifact_classify_kind(name)
		ws_set(dst.download_url_buf[:], &dst.download_url_len, json_obj_str(ao, "archive_download_url", ""))
		n += 1
	}
	return n
}

// ── 60 s per-(PR URL, head SHA) Cache (no background polling) ────────────────

Pr_Artifacts_Cache_Entry :: struct {
	used:       bool,
	pr_url_buf: [256]u8,
	pr_url_len: int,
	sha_buf:    [48]u8,
	sha_len:    int,
	fetched_at: i64,
	items:      [PR_ARTIFACTS_MAX]Pr_Artifact,
	count:      int,
}

Pr_Artifacts_Cache :: struct {
	entries: [PR_ARTIFACTS_CACHE_CAP]Pr_Artifacts_Cache_Entry,
}

g_pr_art_cache: Pr_Artifacts_Cache

pr_artifacts_cache_lookup :: proc(c: ^Pr_Artifacts_Cache, pr_url, sha: string, now: i64) -> (items: []Pr_Artifact, fresh: bool) {
	if len(pr_url) == 0 do return nil, false
	for &e in c.entries {
		if !e.used do continue
		if string(e.pr_url_buf[:e.pr_url_len]) != pr_url do continue
		if string(e.sha_buf[:e.sha_len]) != sha do continue
		if now - e.fetched_at < PR_ARTIFACTS_TTL_SECS {
			return e.items[:e.count], true
		}
		return e.items[:e.count], false
	}
	return nil, false
}

pr_artifacts_cache_store :: proc(c: ^Pr_Artifacts_Cache, pr_url, sha: string, items: []Pr_Artifact, now: i64) {
	if len(pr_url) == 0 do return
	slot := -1
	oldest := 0
	for &e, i in c.entries {
		if e.used && string(e.pr_url_buf[:e.pr_url_len]) == pr_url && string(e.sha_buf[:e.sha_len]) == sha {
			slot = i
			break
		}
		if slot < 0 && !e.used do slot = i
		if e.used && c.entries[oldest].used && e.fetched_at < c.entries[oldest].fetched_at do oldest = i
	}
	if slot < 0 do slot = oldest
	e := &c.entries[slot]
	e^ = {used = true, fetched_at = now}
	ws_set(e.pr_url_buf[:], &e.pr_url_len, pr_url)
	ws_set(e.sha_buf[:], &e.sha_len, sha)
	e.count = min(len(items), PR_ARTIFACTS_MAX)
	for i in 0 ..< e.count do e.items[i] = items[i]
}

// ── On-demand list fetcher (off main thread) ─────────────────────────────────

Pr_Artifacts_List_Job :: struct {
	in_flight: bool,
	pr_url:    string, // heap
	sha:       string, // heap
	branch:    string, // heap
	items:     [PR_ARTIFACTS_MAX]Pr_Artifact,
	count:     int,
	ok:        bool,
}

g_pr_art_list_job: Pr_Artifacts_List_Job
g_pr_art_expanded: bool // whether the Artifacts section in the PR popover is expanded

// Returns cached artifacts for the current PR (empty slice when none). Never blocks.
pr_artifacts_for_pr :: proc(wi: ^Workspace_Inspect_State) -> []Pr_Artifact {
	if !wi.has_pr || wi.pr_url_len == 0 do return nil
	url := string(wi.pr_url_buf[:wi.pr_url_len])
	sha := string(wi.pr_head_oid_buf[:wi.pr_head_oid_len])
	items, _ := pr_artifacts_cache_lookup(&g_pr_art_cache, url, sha, diri_now_unix())
	return items
}

// Called ONLY when the user opens the PR popover: fetches commit artifacts off the main thread
// if the 60 s cache for this (PR URL, SHA) is empty or stale.
pr_artifacts_request_on_open :: proc(wi: ^Workspace_Inspect_State) {
	if !wi.has_pr || wi.pr_url_len == 0 do return
	if g_pr_art_list_job.in_flight do return
	url := string(wi.pr_url_buf[:wi.pr_url_len])
	sha := string(wi.pr_head_oid_buf[:wi.pr_head_oid_len])
	if _, fresh := pr_artifacts_cache_lookup(&g_pr_art_cache, url, sha, diri_now_unix()); fresh do return
	if _, _, _, ok := pr_url_parse_owner_repo(url); !ok do return

	h := runtime.heap_allocator()
	delete(g_pr_art_list_job.pr_url, h)
	delete(g_pr_art_list_job.sha, h)
	delete(g_pr_art_list_job.branch, h)
	g_pr_art_list_job = Pr_Artifacts_List_Job{
		in_flight = true,
		pr_url    = strings.clone(url, h),
		sha       = strings.clone(sha, h),
		branch    = strings.clone(string(wi.branch_buf[:wi.branch_len]), h),
	}
	diri_os_dispatch_async_bg(pr_art_list_work, pr_art_list_done, nil)
}

@(private = "file")
pr_art_list_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_art_list_job
	gh := workspace_find_bin("gh")
	if len(gh) == 0 do return
	owner, repo, _, ok := pr_url_parse_owner_repo(j.pr_url)
	if !ok do return
	endpoint := fmt.tprintf("repos/%s/%s/actions/artifacts?per_page=30", owner, repo)
	if js, rok := ws_run("", {gh, "api", endpoint}); rok && len(js) > 2 {
		j.count = pr_artifacts_parse_json(js, j.sha, j.branch, j.items[:])
		j.ok = true
	}
}

@(private = "file")
pr_art_list_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_art_list_job
	if j.ok {
		pr_artifacts_cache_store(&g_pr_art_cache, j.pr_url, j.sha, j.items[:j.count], diri_now_unix())
	}
	h := runtime.heap_allocator()
	delete(j.pr_url, h); delete(j.sha, h); delete(j.branch, h)
	j^ = {}
	diri_os_request_render()
}

// ── Artifact content viewer modal (Markdown rendered, HTML source + Open in browser) ──

ID_PR_ARTIFACT_MODAL :: Widget_Id(126)

Pr_Artifact_Viewer :: struct {
	open:            bool,
	loading:         bool,
	artifact_id:     i64,
	pr_url_buf:      [256]u8,
	pr_url_len:      int,
	name_buf:        [128]u8,
	name_len:        int,
	entry_name_buf:  [128]u8, // inner filename inside zip when known
	entry_name_len:  int,
	size_bytes:      i64,
	kind:            Pr_Artifact_Kind,
	content:         string, // heap UTF-8 payload
	err_buf:         [160]u8,
	err_len:         int,
	scroll:          Scroll_Area,
	// Geometry of last drawn frame
	modal_r:         Rect,
	body_r:          Rect,
	close_r:         Rect,
	open_browser_r:  Rect,
}

g_pr_art_viewer: Pr_Artifact_Viewer

@(private = "file")
Pr_Artifact_Fetch_Job :: struct {
	in_flight:   bool,
	artifact_id: i64,
	pr_url:      string, // heap
	name:        string, // heap
	entry_name:  string, // heap
	content:     string, // heap
	kind:        Pr_Artifact_Kind,
	err_msg:     string, // heap
	ok:          bool,
}

@(private = "file")
g_pr_art_fetch_job: Pr_Artifact_Fetch_Job

pr_artifact_viewer_open :: proc(app: ^App_State, pr_url: string, art: ^Pr_Artifact, width, height: f32) {
	v := &g_pr_art_viewer
	h := runtime.heap_allocator()
	same := v.artifact_id == art.id && len(v.content) > 0 && v.err_len == 0
	if !same {
		delete(v.content, h)
		v.content = ""
		v.entry_name_len = 0
		v.err_len = 0
		v.scroll = {}
	}
	v.open = true
	v.artifact_id = art.id
	ws_set(v.pr_url_buf[:], &v.pr_url_len, pr_url)
	ws_set(v.name_buf[:], &v.name_len, pr_artifact_name(art))
	v.size_bytes = art.size_bytes
	v.kind = art.kind

	mw := min(760.0, max(440.0, width - 96.0))
	mh := min(620.0, max(340.0, height - 96.0))
	v.modal_r = Rect{(width - mw) * 0.5, (height - mh) * 0.5, mw, mh}

	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id         = ID_PR_ARTIFACT_MODAL,
		kind       = .Modal,
		bounds     = v.modal_r,
		trap_focus = true,
	}) {
		trigger_overlay_entrance(app)
	}

	if !same && !g_pr_art_fetch_job.in_flight {
		v.loading = true
		delete(g_pr_art_fetch_job.pr_url, h)
		delete(g_pr_art_fetch_job.name, h)
		delete(g_pr_art_fetch_job.entry_name, h)
		delete(g_pr_art_fetch_job.content, h)
		delete(g_pr_art_fetch_job.err_msg, h)
		g_pr_art_fetch_job = Pr_Artifact_Fetch_Job{
			in_flight   = true,
			artifact_id = art.id,
			pr_url      = strings.clone(pr_url, h),
			name        = strings.clone(pr_artifact_name(art), h),
			kind        = art.kind,
		}
		diri_os_dispatch_async_bg(pr_art_fetch_work, pr_art_fetch_done, nil)
	}
}

@(private = "file")
pr_art_pick_zip_entry :: proc(list_out: string) -> string {
	best_md, best_html, first_txt := "", "", ""
	rest := list_out
	for ln in strings.split_lines_iterator(&rest) {
		name := strings.trim_space(ln)
		if len(name) == 0 || strings.has_suffix(name, "/") do continue
		low := strings.to_lower(name, context.temp_allocator)
		if len(best_md) == 0 && (strings.has_suffix(low, ".md") || strings.has_suffix(low, ".markdown")) do best_md = name
		if len(best_html) == 0 && (strings.has_suffix(low, ".html") || strings.has_suffix(low, ".htm")) do best_html = name
		if len(first_txt) == 0 do first_txt = name
	}
	if len(best_md) > 0 do return best_md
	if len(best_html) > 0 do return best_html
	return first_txt
}

@(private = "file")
pr_art_fetch_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_art_fetch_job
	h := runtime.heap_allocator()
	gh := workspace_find_bin("gh")
	if len(gh) == 0 {
		j.err_msg = strings.clone("GitHub CLI not found", h)
		return
	}
	owner, repo, _, ok := pr_url_parse_owner_repo(j.pr_url)
	if !ok {
		j.err_msg = strings.clone("Invalid pull request URL", h)
		return
	}
	endpoint := fmt.tprintf("repos/%s/%s/actions/artifacts/%d/zip", owner, repo, j.artifact_id)
	st, stdout, _, err := proc_exec(os.Process_Desc{command = {gh, "api", endpoint}}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 || len(stdout) == 0 {
		j.err_msg = strings.clone("Couldn't download artifact", h)
		return
	}

	// GitHub Actions artifacts arrive as a zip archive (PK\x03\x04). Extract the primary file safely.
	is_zip := len(stdout) >= 4 && stdout[0] == 'P' && stdout[1] == 'K' && stdout[2] == 3 && stdout[3] == 4
	payload := stdout
	entry := j.name
	if is_zip {
		tmp_dir := fmt.tprintf("%s/cache/pr-artifacts", diri_ensure_data_dir())
		_ = os.make_directory_all(tmp_dir)
		zip_path := fmt.tprintf("%s/dl-%d-%d.zip", tmp_dir, os.get_pid(), j.artifact_id)
		if os.write_entire_file(zip_path, stdout, os.Permissions{.Read_User, .Write_User}) != nil {
			j.err_msg = strings.clone("Couldn't save temporary artifact archive", h)
			return
		}
		defer os.remove(zip_path)
		tar_bin := workspace_find_bin("tar")
		if len(tar_bin) > 0 {
			if list_out, lok := ws_run("", {tar_bin, "-tf", zip_path}); lok {
				if picked := pr_art_pick_zip_entry(list_out); len(picked) > 0 {
					entry = picked
					est, eout, _, eerr := proc_exec(os.Process_Desc{command = {tar_bin, "-xOf", zip_path, picked}}, context.temp_allocator)
					if eerr == nil && est.exited && est.exit_code == 0 {
						payload = eout
					}
				}
			}
		} else if unzip_bin := workspace_find_bin("unzip"); len(unzip_bin) > 0 {
			if list_out, lok := ws_run("", {unzip_bin, "-Z1", zip_path}); lok {
				if picked := pr_art_pick_zip_entry(list_out); len(picked) > 0 {
					entry = picked
					est, eout, _, eerr := proc_exec(os.Process_Desc{command = {unzip_bin, "-p", zip_path, picked}}, context.temp_allocator)
					if eerr == nil && est.exited && est.exit_code == 0 {
						payload = eout
					}
				}
			}
		}
	}

	if len(payload) > PR_ARTIFACT_MAX_BYTES do payload = payload[:PR_ARTIFACT_MAX_BYTES]
	j.entry_name = strings.clone(entry, h)
	if ek := pr_artifact_classify_kind(entry); ek != .Other do j.kind = ek
	j.content = strings.clone(string(payload), h)
	j.ok = true
}

@(private = "file")
pr_art_fetch_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_art_fetch_job
	v := &g_pr_art_viewer
	h := runtime.heap_allocator()
	if v.artifact_id == j.artifact_id {
		v.loading = false
		if j.ok {
			delete(v.content, h)
			v.content = strings.clone(j.content, h)
			ws_set(v.entry_name_buf[:], &v.entry_name_len, j.entry_name)
			v.kind = j.kind
			v.err_len = 0
		} else {
			ws_set(v.err_buf[:], &v.err_len, j.err_msg)
		}
	}
	delete(j.pr_url, h); delete(j.name, h); delete(j.entry_name, h); delete(j.content, h); delete(j.err_msg, h)
	j^ = {}
	diri_os_request_render()
}

// Writes the HTML artifact to a private 0600 cache file and opens it in the system browser.
pr_artifact_open_html_in_browser :: proc(v: ^Pr_Artifact_Viewer) -> bool {
	if len(v.content) == 0 do return false
	cache_dir := fmt.tprintf("%s/cache/pr-artifacts", diri_ensure_data_dir())
	_ = os.make_directory_all(cache_dir)
	raw_name := v.entry_name_len > 0 ? string(v.entry_name_buf[:v.entry_name_len]) : string(v.name_buf[:v.name_len])
	safe := pr_artifact_safe_filename(v.artifact_id, raw_name, ".html", context.temp_allocator)
	out_path := fmt.tprintf("%s/%s", cache_dir, safe)
	if os.write_entire_file(out_path, transmute([]u8)v.content, os.Permissions{.Read_User, .Write_User}) != nil {
		return false
	}
	return file_open_external(out_path)
}

pr_artifact_viewer_scroll :: proc(dy: f32) -> bool {
	v := &g_pr_art_viewer
	if !v.open do return false
	max_off := max(f32(0), v.scroll.content_h - v.body_r.h)
	v.scroll.offset = clamp(v.scroll.offset - dy, 0, max_off)
	return true
}

pr_artifact_viewer_click :: proc(app: ^App_State, x, y: f32) -> bool {
	v := &g_pr_art_viewer
	if !v.open do return false
	if rect_contains(v.close_r, x, y) {
		v.open = false
		behavior_dismiss_top(&app.beh)
		return true
	}
	if v.open_browser_r.w > 0 && rect_contains(v.open_browser_r, x, y) {
		_ = pr_artifact_open_html_in_browser(v)
		return true
	}
	return rect_contains(v.modal_r, x, y)
}

pr_artifact_viewer_draw :: proc(dl: ^Draw_List, app: ^App_State, width, height: f32, sc: f32, th: ^Theme, mx, my: f32) {
	v := &g_pr_art_viewer
	mw := min(760.0, max(440.0, width - 96.0))
	mh := min(620.0, max(340.0, height - 96.0))
	v.modal_r = Rect{(width - mw) * 0.5, (height - mh) * 0.5, mw, mh}
	behavior_set_overlay_bounds(&app.beh, ID_PR_ARTIFACT_MODAL, v.modal_r)

	mr := rect_scale_center(v.modal_r, sc)
	draw_rect(dl, Rect{0, 0, width, height}, Color{0, 0, 0, th.dark ? 0.44 : 0.22}, 0)
	draw_surface(dl, mr, 4, 14.0, th, 2)

	old := clip_push(dl, mr)
	defer dl.clip = old

	// Header bar
	hdr_h :: f32(46)
	hdr_r := Rect{mr.x, mr.y, mr.w, hdr_h}
	draw_rect(dl, Rect{mr.x, mr.y + hdr_h - 1, mr.w, 1}, th.border)

	v.close_r = Rect{mr.x + mr.w - 36, mr.y + 9, 28, 28}
	close_hov := rect_contains(v.close_r, mx, my)
	if close_hov do draw_rect(dl, v.close_r, th.hover_fill, 7.0)
	draw_ui_icon(dl, .X_Close, v.close_r.x + 14, v.close_r.y + 14, 13.0, close_hov ? th.text : th.text_muted)

	v.open_browser_r = {}
	right_edge := v.close_r.x - 8
	if v.kind == .Html && !v.loading && len(v.content) > 0 {
		btn_lbl := "Open in browser"
		bw := measure_text(btn_lbl, 12.0, .Medium) + 28.0
		v.open_browser_r = Rect{right_edge - bw, mr.y + 9, bw, 28}
		bhov := rect_contains(v.open_browser_r, mx, my)
		fill := bhov ? th.hover_fill : th.surfaces[3]
		draw_rect(dl, v.open_browser_r, fill, 7.0, th.border, 1.0)
		draw_ui_icon(dl, .Link_External_01, v.open_browser_r.x + 12, v.open_browser_r.y + 14, 12.0, bhov ? th.text : th.text_secondary)
		draw_text_centered_y(dl, btn_lbl, v.open_browser_r.x + 22, v.open_browser_r, 12.0, bhov ? th.text : th.text_secondary, .Medium)
		right_edge = v.open_browser_r.x - 10
	}

	title := v.entry_name_len > 0 ? string(v.entry_name_buf[:v.entry_name_len]) : string(v.name_buf[:v.name_len])
	icon := v.kind == .Html ? UI_Icon.Code_Brackets : UI_Icon.File_06
	draw_ui_icon(dl, icon, mr.x + 22, mr.y + hdr_h * 0.5, 14.0, th.text_muted)
	sz_buf: [32]u8
	sz_str := pr_artifact_format_size(v.size_bytes, sz_buf[:])
	title_max := right_edge - (mr.x + 36) - (len(sz_str) > 0 ? measure_text(sz_str, 11.5, .Regular) + 14 : 0)
	tw := draw_text_ellipsized(dl, title, mr.x + 36, hdr_r, max(60, title_max), 13.0, th.text, .Medium)
	if len(sz_str) > 0 {
		draw_text_centered_y(dl, sz_str, mr.x + 36 + tw + 10, hdr_r, 11.5, th.text_muted, .Regular)
	}

	// Body area
	v.body_r = Rect{mr.x + 16, mr.y + hdr_h + 12, mr.w - 32, mr.h - hdr_h - 24}
	body_old := clip_push(dl, v.body_r)
	defer dl.clip = body_old

	if v.loading {
		draw_text_center(dl, "Loading artifact…", v.body_r, 12.5, th.text_muted, .Regular)
		v.scroll.content_h = v.body_r.h
		return
	}
	if v.err_len > 0 {
		draw_text_center(dl, string(v.err_buf[:v.err_len]), v.body_r, 12.5, rgba_hex(0xEF4444), .Regular)
		v.scroll.content_h = v.body_r.h
		return
	}
	if len(v.content) == 0 {
		draw_text_center(dl, "Artifact is empty", v.body_r, 12.5, th.text_muted, .Regular)
		v.scroll.content_h = v.body_r.h
		return
	}

	if v.kind == .Markdown {
		sm := size_metrics(app.size_tier)
		content_y := v.body_r.y - v.scroll.offset
		h := words_layout_or_draw_whole(
			dl, v.content, false,
			v.body_r.x + 4, content_y, v.body_r.w - 8,
			sm, th, false, "Copy", "Copied", mx, my, false,
		)
		v.scroll.content_h = h + 16
	} else {
		// HTML / plain text source with syntax highlighting and line numbers.
		dc := diff_colors(th)
		lang := v.kind == .Html ? Syn_Lang.Html : syn_lang_for_path(title)
		line_h :: f32(20)
		pt :: f32(12)
		gutter_w :: f32(42)
		st := Syn_State.None
		spans := make([dynamic]Syn_Span, 0, 32, context.temp_allocator)
		rest := v.content
		ln_no := 0
		y := v.body_r.y - v.scroll.offset
		for line in strings.split_lines_iterator(&rest) {
			ln_no += 1
			clear(&spans)
			st = syn_tokenize_line(lang, line, st, &spans)
			if y + line_h >= v.body_r.y && y <= v.body_r.y + v.body_r.h {
				lr := Rect{v.body_r.x, y, v.body_r.w, line_h}
				nbuf: [16]u8
				nstr := fmt.bprintf(nbuf[:], "%d", ln_no)
				draw_text_right(dl, nstr, Rect{lr.x, lr.y, gutter_w - 8, lr.h}, 0, 11.0, th.text_muted, .Mono)
				cx := lr.x + gutter_w
				pos := 0
				for sp in spans {
					s0 := min(int(sp.start), len(line))
					s1 := min(int(sp.start + sp.len), len(line))
					if s0 > pos {
						cx += draw_text_centered_y(dl, line[pos:s0], cx, lr, pt, th.text, .Mono)
					}
					if s1 > s0 {
						col := dv_class_color(&dc, th, sp.class, th.text)
						cx += draw_text_centered_y(dl, line[s0:s1], cx, lr, pt, col, .Mono)
					}
					pos = s1
				}
				if pos < len(line) {
					draw_text_centered_y(dl, line[pos:], cx, lr, pt, th.text, .Mono)
				}
			}
			y += line_h
		}
		v.scroll.content_h = f32(ln_no) * line_h + 16
	}
	max_off := max(f32(0), v.scroll.content_h - v.body_r.h)
	v.scroll.offset = clamp(v.scroll.offset, 0, max_off)
}
