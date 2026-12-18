package diri

// Inline `:skill` expansion in the composer:
// Typing `:query` at the start of input or after whitespace opens the autocomplete picker
// filtered to local skills (`.claude/skills`, `.agents/skills`, `.codex/skills`, `~/.claude/skills`,
// `~/.agents/skills`, `~/.gemini/skills`, `~/.codex/skills`). Choosing a skill strips its
// leading YAML `---...---` frontmatter and expands the body directly into the prompt at the cursor.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

SKILL_SCAN_TTL_MS    :: i64(3000)
SKILL_MAX_ITEMS      :: 128
SKILL_BODY_MAX_BYTES :: 64 * 1024

Local_Skill :: struct {
	name: string,
	desc: string,
	path: string,
}

@(private = "file")
Skill_Cache :: struct {
	cwd:          string,
	at_ms:        i64,
	items:        [dynamic]Local_Skill,
	test_pinned:  bool,
}

@(private = "file")
g_skill_cache: Skill_Cache

skill_name_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.'
}

// Detects `:query` at the start of input or immediately after whitespace.
// Mid-word colons (`foo:bar`, `https://`, `12:30`, `::foo`) do not trigger.
skill_query_at_cursor :: proc(text: string, cursor_byte: int) -> (query: string, start: int, active: bool) {
	pos := clamp(cursor_byte, 0, len(text))
	i := pos
	for i > 0 && skill_name_byte(text[i - 1]) do i -= 1
	if i < 1 || text[i - 1] != ':' do return "", 0, false
	start = i - 1
	if start > 0 && text[start - 1] > ' ' do return "", 0, false
	return text[i:pos], start, true
}

// Strips leading YAML frontmatter (`---` ... `---` or `...`) from a skill markdown file
// and trims surrounding blank lines. Leaves files without valid frontmatter intact.
skill_strip_frontmatter :: proc(raw: string) -> string {
	s := raw
	if strings.has_prefix(s, "\xef\xbb\xbf") do s = s[3:]
	rest := s
	first, ok := strings.split_lines_iterator(&rest)
	if !ok || strings.trim_right_space(first) != "---" {
		return strings.trim_space(s)
	}
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_right_space(line)
		if l == "---" || l == "..." {
			body := strings.trim_left(rest, "\r\n")
			return strings.trim_right_space(body)
		}
	}
	return strings.trim_space(s)
}

@(private = "file")
skill_project_dirs :: proc(cwd, home: string) -> [dynamic]string {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	d := cmd_clean_cwd(cwd)
	for depth := 0; len(d) > 1 && depth < 12; depth += 1 {
		if len(home) > 0 && d == home do break
		append(&out, d)
		if os.exists(fmt.tprintf("%s/.git", d)) do break
		sl := strings.last_index_byte(d, '/')
		if sl <= 0 do break
		d = d[:sl]
	}
	return out
}

@(private = "file")
skill_has_name :: proc(items: []Local_Skill, name: string) -> bool {
	for &it in items do if it.name == name do return true
	return false
}

@(private = "file")
skill_one_line :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if i := strings.index_byte(t, '\n'); i >= 0 do t = strings.trim_space(t[:i])
	return t
}

@(private = "file")
skill_scan_dir :: proc(items: ^[dynamic]Local_Skill, dir: string, allocator: runtime.Allocator) {
	fis, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	slice.sort_by(fis, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	for fi in fis {
		if len(items^) >= SKILL_MAX_ITEMS do return
		if len(fi.name) == 0 || (fi.name[0] == '.' && fi.name != ".system") do continue
		if fi.name == ".system" {
			skill_scan_dir(items, fmt.tprintf("%s/.system", dir), allocator)
			continue
		}
		p := fmt.tprintf("%s/%s/SKILL.md", dir, fi.name)
		name, desc, _, ok := cmd_frontmatter(p)
		if !ok && !os.exists(p) do continue
		n := strings.trim_space(len(name) > 0 ? name : fi.name)
		if len(n) == 0 || skill_has_name(items[:], n) do continue
		valid := true
		for bi in 0 ..< len(n) do if !skill_name_byte(n[bi]) { valid = false; break }
		if !valid do continue
		append(items, Local_Skill{
			name = strings.clone(n, allocator),
			desc = strings.clone(skill_one_line(desc), allocator),
			path = strings.clone(p, allocator),
		})
	}
}

skill_items_destroy :: proc(items: ^[dynamic]Local_Skill, allocator := context.allocator) {
	for &it in items {
		delete(it.name, allocator)
		delete(it.desc, allocator)
		delete(it.path, allocator)
	}
	delete(items^)
	items^ = nil
}

// Discovers local skills in project directories (nearest first) and user skill directories,
// deduplicating by name so project skills override user skills.
skill_discover_in :: proc(cwd, home, claude_dir, codex_home: string, allocator := context.allocator) -> [dynamic]Local_Skill {
	items := make([dynamic]Local_Skill, 0, 16, allocator)
	dirs := skill_project_dirs(cwd, home)
	for d in dirs {
		skill_scan_dir(&items, fmt.tprintf("%s/.claude/skills", d), allocator)
		skill_scan_dir(&items, fmt.tprintf("%s/.agents/skills", d), allocator)
		skill_scan_dir(&items, fmt.tprintf("%s/.codex/skills", d), allocator)
	}
	cl := strings.trim_right(claude_dir, "/")
	if len(cl) == 0 && len(home) > 0 do cl = fmt.tprintf("%s/.claude", home)
	if len(cl) > 0 do skill_scan_dir(&items, fmt.tprintf("%s/skills", cl), allocator)
	if len(home) > 0 {
		skill_scan_dir(&items, fmt.tprintf("%s/.agents/skills", home), allocator)
		skill_scan_dir(&items, fmt.tprintf("%s/.gemini/skills", home), allocator)
	}
	cx := strings.trim_right(codex_home, "/")
	if len(cx) == 0 && len(home) > 0 do cx = fmt.tprintf("%s/.codex", home)
	if len(cx) > 0 do skill_scan_dir(&items, fmt.tprintf("%s/skills", cx), allocator)
	return items
}

@(private = "file")
skill_composer_cwd :: proc(app: ^App_State) -> string {
	if th := app_active_store_thread(app); th != nil {
		if len(th.cwd) > 0 do return th.cwd
	}
	return mention_project_root()
}

skill_local_items :: proc(cwd: string) -> []Local_Skill {
	cw := cmd_clean_cwd(cwd)
	if g_skill_cache.test_pinned {
		return g_skill_cache.items[:]
	}
	now := live_now_ms()
	if g_skill_cache.at_ms > 0 && g_skill_cache.cwd == cw && now - g_skill_cache.at_ms < SKILL_SCAN_TTL_MS {
		return g_skill_cache.items[:]
	}
	heap := runtime.heap_allocator()
	delete(g_skill_cache.cwd, heap)
	skill_items_destroy(&g_skill_cache.items, heap)
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	g_skill_cache.cwd = strings.clone(cw, heap)
	g_skill_cache.items = skill_discover_in(
		cw,
		home,
		os.get_env("CLAUDE_CONFIG_DIR", context.temp_allocator),
		os.get_env("CODEX_HOME", context.temp_allocator),
		heap,
	)
	g_skill_cache.at_ms = now
	return g_skill_cache.items[:]
}

skill_test_set_cache :: proc(items: []Local_Skill) {
	heap := runtime.heap_allocator()
	delete(g_skill_cache.cwd, heap)
	g_skill_cache.cwd = ""
	skill_items_destroy(&g_skill_cache.items, heap)
	g_skill_cache.items = make([dynamic]Local_Skill, 0, len(items), heap)
	for &it in items {
		append(&g_skill_cache.items, Local_Skill{
			name = strings.clone(it.name, heap),
			desc = strings.clone(it.desc, heap),
			path = strings.clone(it.path, heap),
		})
	}
	g_skill_cache.at_ms = live_now_ms()
	g_skill_cache.test_pinned = true
}

skill_test_clear_cache :: proc() {
	heap := runtime.heap_allocator()
	delete(g_skill_cache.cwd, heap)
	skill_items_destroy(&g_skill_cache.items, heap)
	g_skill_cache = {}
}

// Ranks local skills against `query` into `out`: name matches first, then description matches.
skill_build_candidates :: proc(items: []Local_Skill, query: string, out: []Mention_Candidate) -> int {
	Hit :: struct {
		idx, score: int,
	}
	hits := make([dynamic]Hit, 0, len(items), context.temp_allocator)
	for &it, i in items {
		sc := -1
		if s, ok := folder_fuzzy(query, it.name); ok {
			sc = 1000 + s
		} else if len(query) >= 2 {
			if s2, ok2 := folder_fuzzy(query, it.desc, nil, false); ok2 do sc = s2
		}
		if sc < 0 do continue
		append(&hits, Hit{i, len(query) == 0 ? 0 : sc})
	}
	for i in 1 ..< len(hits) {
		key := hits[i]
		j := i - 1
		for j >= 0 && hits[j].score < key.score {
			hits[j + 1] = hits[j]
			j -= 1
		}
		hits[j + 1] = key
	}
	n := min(len(hits), len(out))
	for k in 0 ..< n {
		it := &items[hits[k].idx]
		c := &out[k]
		c^ = Mention_Candidate{payload = Mention_Skill(mention_path_make(it.path)), score = hits[k].score}
		h := strings.concatenate({":", it.name}, context.temp_allocator)
		c.handle_len = min(len(h), len(c.handle_buf))
		copy(c.handle_buf[:c.handle_len], h[:c.handle_len])
		c.subtitle_len = utf8_prefix_len(it.desc, len(c.subtitle_buf))
		copy(c.subtitle_buf[:c.subtitle_len], it.desc[:c.subtitle_len])
	}
	return n
}

// Opens, updates, or closes the popup for a `:query` skill trigger. Returns false when not active.
skill_popup_sync :: proc(st: ^Mention_Popup_State, text: string, cursor_byte: int) -> bool {
	q, start, active := skill_query_at_cursor(text, cursor_byte)
	if !active do return false
	items := skill_local_items(skill_composer_cwd(&g_app))
	cnt := skill_build_candidates(items, q, st.candidates[:])
	if cnt == 0 {
		mention_popup_close(st)
		return true
	}
	if !st.open || string(st.query_buf[:st.query_len]) != q || st.trigger_start != start {
		st.selected = 0
		st.scroll_y = 0
		st.ensure_visible = true
		st.key_nav = false
	}
	st.open = true
	st.trigger_start = start
	st.trigger_end = clamp(cursor_byte, 0, len(text))
	qn := min(len(q), len(st.query_buf))
	if qn > 0 do copy(st.query_buf[:qn], q[:qn])
	st.query_len = qn
	st.candidate_count = cnt
	st.selected = clamp(st.selected, 0, cnt - 1)
	st.open_sp = spring_init(1.0)
	return true
}

// Replaces `cur[s0:s1]` with `body` and returns the new text and cursor offset right after `body`.
skill_expand_text :: proc(cur: string, s0, s1: int, body: string, allocator := context.temp_allocator) -> (out: string, cursor: int) {
	a := clamp(s0, 0, len(cur))
	b := clamp(s1, a, len(cur))
	out = strings.concatenate({cur[:a], body, cur[b:]}, allocator)
	cursor = a + len(body)
	return
}

// Reads the chosen skill's SKILL.md, strips its leading YAML frontmatter, and expands the body
// inline into the composer at the cursor.
skill_apply_expansion :: proc(f: ^Text_Field, st: ^Mention_Popup_State, idx: int) -> bool {
	if f == nil || st == nil || idx < 0 || idx >= st.candidate_count do return false
	sk, ok := &st.candidates[idx].payload.(Mention_Skill)
	if !ok do return false
	path := mention_path(sk)
	if len(path) == 0 {
		mention_popup_close(st)
		return false
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		mention_popup_close(st)
		return false
	}
	raw := string(data)
	if len(raw) > SKILL_BODY_MAX_BYTES {
		raw = raw[:utf8_prefix_len(raw, SKILL_BODY_MAX_BYTES)]
	}
	body := skill_strip_frontmatter(raw)
	if len(body) == 0 {
		mention_popup_close(st)
		return false
	}
	cur := field_str(f)
	s0 := clamp(st.trigger_start, 0, len(cur))
	s1 := clamp(st.trigger_end, s0, len(cur))
	for s1 < len(cur) && skill_name_byte(cur[s1]) do s1 += 1
	expanded, new_cur := skill_expand_text(cur, s0, s1, body, context.temp_allocator)
	n := utf8_prefix_len(expanded, len(f.buf))
	copy(f.buf[:n], expanded[:n])
	f.len = n
	f.cursor = min(n, new_cur)
	f.cursor_active = true
	f.sel_anchor = -1
	f.marked_len = 0
	f.stick_bottom = true
	mention_popup_close(st)
	return true
}
