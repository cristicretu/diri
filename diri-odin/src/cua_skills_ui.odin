package diri

// Settings › Computer use: "Learned tasks" lists saved App Skills from
// `~/.diri-odin/app-skills/<bundle-id>/skills/*.json` (schema v1, shared with
// Diri 1.0/2.0 and `diri-cua` `cua_skills`) by app, each removable on hover.
// Draws nothing when no skills are stored.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "../sysport/posix"
import "core:testing"
import "core:time"

Cua_Skill_Item :: struct {
	bundle_id: string,
	app_name:  string,
	name:      string,
	goal:      string,
	status:    string, // "verified" | "unverified" | "broken"
	version:   int,
	runs:      int,
}

Cua_Skills_UI :: struct {
	items:       [dynamic]Cua_Skill_Item,
	last_scan:   time.Tick,
	has_scanned: bool,
	x_r:         [64]Rect,
	x_idx:       [64]int,
	x_n:         int,
}

g_cua_skills_ui: Cua_Skills_UI

@(private = "file")
cua_skills_root :: proc(allocator := context.temp_allocator) -> string {
	if env := os.get_env("DIRI_CUA_SKILLS_DIR", context.temp_allocator); len(env) > 0 {
		return strings.clone(env, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/.diri-odin/app-skills", home, allocator = allocator)
}

@(private = "file")
cua_skills_clear_items :: proc(u: ^Cua_Skills_UI) {
	for it in u.items {
		delete(it.bundle_id)
		delete(it.app_name)
		delete(it.name)
		delete(it.goal)
		delete(it.status)
	}
	clear(&u.items)
}

@(private = "file")
cua_skills_valid_id :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 255 || s[0] == '.' || strings.contains(s, "..") do return false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_'
		if !ok do return false
	}
	return true
}

@(private = "file")
cua_skills_valid_skill_name :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 64 do return false
	if s[0] < 'a' || s[0] > 'z' do return false
	for i := 1; i < len(s); i += 1 {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') do return false
	}
	return true
}

@(private = "file")
cua_skills_jint :: proc(obj: json.Object, key: string, def := 0) -> int {
	v, ok := obj[key]
	if !ok do return def
	#partial switch x in v {
	case json.Integer: return int(x)
	case json.Float:   return int(x)
	}
	return def
}

@(private = "file")
cua_skills_is_symlink :: proc(path: string) -> bool {
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return false
	return posix.S_ISLNK(st.st_mode)
}

cua_skills_ui_scan :: proc(u: ^Cua_Skills_UI, root: string) {
	cua_skills_clear_items(u)
	u.last_scan = time.tick_now()
	u.has_scanned = true
	if len(root) == 0 || cua_skills_is_symlink(root) do return

	d := posix.opendir(strings.clone_to_cstring(root, context.temp_allocator))
	if d == nil do return
	defer posix.closedir(d)

	bundles := make([dynamic]string, 0, 8, context.temp_allocator)
	for {
		ent := posix.readdir(d)
		if ent == nil do break
		bid := string(cstring(&ent.d_name[0]))
		if !cua_skills_valid_id(bid) do continue
		full := fmt.tprintf("%s/%s", root, bid)
		st: posix.stat_t
		if posix.lstat(strings.clone_to_cstring(full, context.temp_allocator), &st) == .OK && posix.S_ISDIR(st.st_mode) {
			append(&bundles, strings.clone(bid, context.temp_allocator))
		}
	}
	slice.sort(bundles[:])

	for bid in bundles {
		app_name := bid
		if ab, aerr := os.read_entire_file(fmt.tprintf("%s/%s/app.json", root, bid), context.temp_allocator); aerr == nil {
			if av, perr := json.parse(ab, allocator = context.temp_allocator); perr == .None {
				if ao, ok := av.(json.Object); ok {
					if nm := json_obj_str(ao, "name", ""); len(nm) > 0 do app_name = nm
				}
			}
		}
		sdir := fmt.tprintf("%s/%s/skills", root, bid)
		if cua_skills_is_symlink(sdir) do continue
		sd := posix.opendir(strings.clone_to_cstring(sdir, context.temp_allocator))
		if sd == nil do continue
		names := make([dynamic]string, 0, 8, context.temp_allocator)
		for {
			ent := posix.readdir(sd)
			if ent == nil do break
			fn := string(cstring(&ent.d_name[0]))
			if !strings.has_suffix(fn, ".json") do continue
			stem := fn[:len(fn) - 5]
			if cua_skills_valid_skill_name(stem) do append(&names, strings.clone(stem, context.temp_allocator))
		}
		posix.closedir(sd)
		slice.sort(names[:])

		for nm in names {
			bytes, rerr := os.read_entire_file(fmt.tprintf("%s/%s.json", sdir, nm), context.temp_allocator)
			if rerr != nil do continue
			val, perr := json.parse(bytes, allocator = context.temp_allocator)
			if perr != .None do continue
			obj, ok := val.(json.Object)
			if !ok do continue
			ver := cua_skills_jint(obj, "version", 1)
			runs := 0
			if sv, has_s := obj["stats"]; has_s {
				if so, ok_s := sv.(json.Object); ok_s do runs = cua_skills_jint(so, "runs", 0)
			}
			append(&u.items, Cua_Skill_Item{
				bundle_id = strings.clone(bid),
				app_name  = strings.clone(app_name),
				name      = strings.clone(nm),
				goal      = strings.clone(json_obj_str(obj, "goal", "")),
				status    = strings.clone(json_obj_str(obj, "status", "unverified")),
				version   = max(1, ver),
				runs      = max(0, runs),
			})
		}
	}
}

@(private = "file")
cua_skills_rm_tree :: proc(path: string) {
	if cua_skills_is_symlink(path) {
		_ = posix.unlink(strings.clone_to_cstring(path, context.temp_allocator))
		return
	}
	d := posix.opendir(strings.clone_to_cstring(path, context.temp_allocator))
	if d == nil {
		_ = posix.unlink(strings.clone_to_cstring(path, context.temp_allocator))
		return
	}
	for {
		ent := posix.readdir(d)
		if ent == nil do break
		nm := string(cstring(&ent.d_name[0]))
		if nm == "." || nm == ".." do continue
		child := fmt.tprintf("%s/%s", path, nm)
		st: posix.stat_t
		if posix.lstat(strings.clone_to_cstring(child, context.temp_allocator), &st) == .OK && posix.S_ISDIR(st.st_mode) {
			cua_skills_rm_tree(child)
		} else {
			_ = posix.unlink(strings.clone_to_cstring(child, context.temp_allocator))
		}
	}
	posix.closedir(d)
	_ = posix.rmdir(strings.clone_to_cstring(path, context.temp_allocator))
}

cua_skills_delete_one :: proc(root, bundle_id, name: string) {
	if !cua_skills_valid_id(bundle_id) || !cua_skills_valid_skill_name(name) do return
	sdir := fmt.tprintf("%s/%s/skills", root, bundle_id)
	if cua_skills_is_symlink(sdir) do return
	_ = posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s.json", sdir, name), context.temp_allocator))

	// Remove archived versions `<name>.v*.json` and check if any other skill remains.
	d := posix.opendir(strings.clone_to_cstring(sdir, context.temp_allocator))
	remaining := 0
	if d != nil {
		prefix := fmt.tprintf("%s.v", name)
		for {
			ent := posix.readdir(d)
			if ent == nil do break
			fn := string(cstring(&ent.d_name[0]))
			if strings.has_prefix(fn, prefix) && strings.has_suffix(fn, ".json") {
				_ = posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s/%s", sdir, fn), context.temp_allocator))
			} else if strings.has_suffix(fn, ".json") && cua_skills_valid_skill_name(fn[:len(fn) - 5]) {
				remaining += 1
			}
		}
		posix.closedir(d)
	}
	if remaining == 0 {
		cua_skills_rm_tree(fmt.tprintf("%s/%s", root, bundle_id))
	}
}

@(private = "file")
cua_skills_title :: proc(loc: Locale) -> string {
	switch loc {
	case .EN: return "Learned tasks"
	case .ES: return "Tareas aprendidas"
	case .ZH: return "已学会的任务"
	case .JA: return "学習済みのタスク"
	case .KO: return "학습된 작업"
	}
	return ""
}

// Only what is out of the ordinary: a task that works says nothing.
@(private = "file")
cua_skill_state :: proc(status: string, loc: Locale) -> string {
	switch status {
	case "verified": return ""
	case "broken":
		switch loc {
		case .EN: return "Not working"
		case .ES: return "No funciona"
		case .ZH: return "无法使用"
		case .JA: return "動作しません"
		case .KO: return "작동하지 않음"
		}
	}
	switch loc {
	case .EN: return "Not tested"
	case .ES: return "Sin probar"
	case .ZH: return "未测试"
	case .JA: return "未テスト"
	case .KO: return "테스트되지 않음"
	}
	return ""
}

cua_skills_settings_hide :: proc() {g_cua_skills_ui.x_n = 0}

// Draws nothing when nothing was learned. Returns where the page ends.
cua_skills_settings_draw :: proc(dl: ^Draw_List, px, y, pw: f32, loc: Locale, th: ^Theme, mx, my: f32, live: bool) -> (end: f32) {
	u := &g_cua_skills_ui
	u.x_n = 0
	if !u.has_scanned || time.duration_seconds(time.tick_since(u.last_scan)) >= 2.0 {
		cua_skills_ui_scan(u, cua_skills_root())
	}
	if len(u.items) == 0 do return y

	draw_rect(dl, Rect{px, y - 15, pw, 1}, th.border)
	draw_text_ellipsized(dl, cua_skills_title(loc), px, Rect{px, y, pw, 20}, pw, 13.5, th.text, .Regular)
	cy := y + 28
	last_bid := ""
	for &it, i in u.items {
		if u.x_n >= len(u.x_r) {
			draw_text_ellipsized(dl, fmt.tprintf("+%d", len(u.items) - i), px, Rect{px, cy, pw, 24}, pw, 12.0, th.text_muted, .Regular)
			cy += 24
			break
		}
		if it.bundle_id != last_bid {
			last_bid = it.bundle_id
			draw_text_ellipsized(dl, it.app_name, px, Rect{px, cy + 4, pw, 18}, pw, 12.0, th.text_muted, .Regular)
			cy += 24
		}
		row := Rect{px - 8, cy, pw + 16, 28}
		hov := live && rect_contains(row, mx, my)
		if hov do draw_rect(dl, row, th.hover_fill, 8.0)
		right := pw - (hov ? f32(28) : 0)
		if state := cua_skill_state(it.status, loc); len(state) > 0 {
			draw_text_right(dl, state, Rect{px, cy, right, 28}, 0, 12.0, th.text_muted, .Regular)
			right -= measure_text(state, 12.0, .Regular) + 16
		}
		name, _ := strings.replace_all(it.name, "_", " ", context.temp_allocator)
		if len(name) > 0 do name = strings.concatenate({strings.to_upper(name[:1], context.temp_allocator), name[1:]}, context.temp_allocator)
		draw_text_ellipsized(dl, name, px, row, right, 13.0, th.text_secondary, .Regular)
		xr := Rect{row.x + row.w - 30, row.y + 3, 22, 22}
		if hov {
			xh := rect_contains(xr, mx, my)
			if xh do draw_rect(dl, xr, th.active_fill, 6.0)
			draw_ui_icon(dl, .X_Close, xr.x + 11, xr.y + 11, 11.0, xh ? th.text : th.text_muted)
			tip(xr, "Remove", "", 160 + i, !live)
			if !xh && len(it.goal) > 0 do tip(Rect{row.x, row.y, row.w - 34, row.h}, it.goal, "", 240 + i, !live)
		}
		u.x_r[u.x_n] = xr
		u.x_idx[u.x_n] = i
		u.x_n += 1
		cy += 28
	}
	return cy + 20
}

cua_skills_settings_click :: proc(mx, my: f32) -> bool {
	u := &g_cua_skills_ui
	for k in 0 ..< u.x_n {
		if !rect_contains(u.x_r[k], mx, my) do continue
		idx := u.x_idx[k]
		if idx >= 0 && idx < len(u.items) {
			root := cua_skills_root()
			cua_skills_delete_one(root, u.items[idx].bundle_id, u.items[idx].name)
			cua_skills_ui_scan(u, root)
		}
		return true
	}
	return false
}

@(test)
test_cua_skills_ui_scan_and_delete :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/diri-odin-skills-ui-test-%d", os.get_pid())
	cua_skills_rm_tree(root)
	defer cua_skills_rm_tree(root)

	_ = posix.mkdir(strings.clone_to_cstring(root, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	app_dir := fmt.tprintf("%s/com.apple.weather", root)
	sk_dir := fmt.tprintf("%s/skills", app_dir)
	_ = posix.mkdir(strings.clone_to_cstring(app_dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	_ = posix.mkdir(strings.clone_to_cstring(sk_dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	_ = os.write_entire_file(fmt.tprintf("%s/app.json", app_dir), transmute([]u8)string(`{"bundle_id":"com.apple.weather","name":"Weather"}`))
	_ = os.write_entire_file(fmt.tprintf("%s/check_city.json", sk_dir), transmute([]u8)string(`{"name":"check_city","goal":"Search a city in Weather","status":"verified","version":2,"stats":{"runs":5}}`))
	_ = os.write_entire_file(fmt.tprintf("%s/check_city.v1.json", sk_dir), transmute([]u8)string(`{"name":"check_city","version":1}`))

	u: Cua_Skills_UI
	defer {
		cua_skills_clear_items(&u)
		delete(u.items)
	}
	cua_skills_ui_scan(&u, root)
	testing.expect_value(t, len(u.items), 1)
	testing.expect_value(t, u.items[0].app_name, "Weather")
	testing.expect_value(t, u.items[0].name, "check_city")
	testing.expect_value(t, u.items[0].status, "verified")
	testing.expect_value(t, u.items[0].version, 2)
	testing.expect_value(t, u.items[0].runs, 5)

	cua_skills_delete_one(root, "com.apple.weather", "check_city")
	cua_skills_ui_scan(&u, root)
	testing.expect_value(t, len(u.items), 0)
}
