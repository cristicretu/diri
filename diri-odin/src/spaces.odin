package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"

// ── Spaces: whose work the sidebar shows ─────────────────────────────────────
// A space is a set of projects: a client's, or your own. The sidebar lists one space at a time and
// slides sideways to the next. The switcher appears when the second space is made,
// from ⌘K ("New space: Acme") or a project's menu ("Move to new space"). It is named after the owner of
// the project's git remote, brings that owner's other projects along, and gets the ones added later too.
// A space whose last project leaves is gone.
//
// The first space holds every project that is in no other, and ordinary sessions without a project.
// Each space also has a direct chat, including the implicit first one (space_chat.odin).
//
// The slide. The list is laid out and drawn once, for `shown`. The page beside it is the quads of the
// page being left, kept as it was last drawn (`snap`) and moved. So a slide costs one layout a frame,
// like any other, and one copy of a page while it lasts.
//
// Accounts are shared by every space. Its name, colour, icon and theme are changed in spaces_edit.odin. A
// space with a theme of its own shows it while it is open; the window goes from one to the other with the
// slide (theme_current).
//
// The phone shows them too and can change them (phone_spaces.odin). Which one is open is each device's own.
//
// ~/.diri-odin/spaces.json: {"version":1,"open":1,"spaces":[{"id":"9f3c01aa","name":"Personal","last":"t-1"},
//   {"id":"07d2e41b","name":"Acme","owner":"github.com/acme","last":"t-9","color":"blue","icon":"cart","theme":"nord",
//    "projects":["/path"]}]}   A theme the person made is "theme_id" instead.

SPACES_MAX      :: 6
SPACES_H        :: f32(34) // their row in the footer
SPACES_ITEM_W   :: f32(26) // one that is not open: its mark
SPACES_GAP      :: f32(3) // from there to its name
SPACES_NAME_PAD :: SPACES_GAP + 7
SPACES_MARK     :: f32(16)
SPACES_TIME     :: f32(0.30)
SPACES_PROJECT  :: f32(0.18) // a release goes where this many more seconds would have taken it
SPACES_RUBBER   :: f32(0.22)
SPACES_NEAR     :: f32(12) // points: a page this close has arrived

Space :: struct {
	id:      [8]u8, // stays the same when it is renamed or moved
	name:    [64]u8,
	name_n:  int,
	owner:   [160]u8, // "github.com/acme"
	owner_n: int,
	last:    [64]u8, // the session it was left with
	last_n:  int,
	scroll:  f32, // and how its list was: how far down, and narrowed to which project
	scope:   [256]u8,
	scope_n: int,
	color:   u8, // 1 + a PS_COLORS
	icon:    u8, // 1 + a PS_GLYPHS, 0 = first letter, SPACE_DIRI_ICON = Diri mark
	theme:   u8, // 0 = the app's, 1 + a Theme_Preset, SPACE_THEME_MADE = `theme_id`, SPACE_THEME_SKIN = `skin`
	theme_id:   [24]u8,
	theme_id_n: int,
	skin:    Skin_Id,
	skin_id:   [64]u8, // .Plugin: whose
	skin_id_n: int,
}

SPACE_THEME_MADE :: 255
SPACE_THEME_SKIN :: 254

Spaces_Hand :: enum u8 {
	None,
	Deciding,
	Swiping,
}

Spaces_State :: struct {
	list:   [SPACES_MAX]Space,
	n:      int, // 0 = off, else 2 or more
	of:     map[string]u8, // project folder -> its space; keys owned. Every project seen is in it
	grp:    [MAX_GROUPS]u8, // the same by group index
	grp_fp: u64,
	cur:    int, // the open space
	shown:  int, // the one the sidebar lists: `cur`, or its neighbour while one is pulled in
	base:   int, // the one `snap` is of
	dir:    int, // `shown` stands right (1) or left (-1) of `base`; 0 = there is only `shown`
	off:    Spring, // where `base` stands, in pages
	go:     int, // 1 + the space to go to once the page being left is kept
	go_sel: bool,
	cull:   bool,
	vis:    bool, // the sidebar is on screen
	page_w: f32,
	// The kept page
	snap:   [dynamic]Quad,
	want:   bool,
	have:   bool,
	snap_th:  Theme, // and what it was drawn with
	// The fingers
	hand:   Spaces_Hand,
	ate:    bool,
	acc_x:  f32,
	acc_y:  f32,
	raw:    f32, // points
	past:   bool, // over the middle
	led:    bool, // the fingers are on a chat, which says how far the page has come (sidebar_swipe.odin)
	near:   bool, // and that it is about the space: the one beside this shows
	row_q:  [3]i32, // that chat's quads as drawn: its gap's from, its own from, to
	row_home: [dynamic]Quad, // it at rest, at `row_r`
	row_r:    Rect,
	snap_row: [3]i32, // the same in the kept page, where it is at rest
	travel: f32,
	vel:    Pointer_Velocity,
	writing, write_again: bool,
	unsaved: bool, // read from a file without ids: they are not in it yet
	asked:   [dynamic]string, // from the phone, while the list was moving; owned
	// A project in hand (spaces_drag.odin)
	tray:   Spring, // 0..1: the row shows what it can be dropped on
	aim:    int, // what it is over: 1 + a space, SPACES_NEW, 0 = none
	lit:    [SPACES_MAX + 1]f32, // 0..1 each, the last is the new one
	carry:  Spring, // 0..1: a chip at the pointer instead of the project in the list
	chip:   Rect,
	chip_g: int,
	fly:    Spring, // let go: 0..1 on its way into the space
	fly_to: int, // 1 + that space
	was_y:  [MAX_GROUPS]f32, // where the projects stood, for the rest to close up
	was_on: bool,
	// The ones ⌘K offers to make
	offer:    [SPACES_OFFERS]Space_Offer,
	offer_n:  int,
	offer_of: [MAX_GROUPS]i16, // 1 + the one a project would go with, 0 = none
	offer_fp: u64,
	offer_at: f64,
}

SPACES_OFFERS :: 32

Space_Offer :: struct {
	grp:    int, // the first of its projects in the sidebar
	more:   int, // how many come along
	name:   [64]u8,
	name_n: int,
}

g_spaces: Spaces_State

Spaces_Str :: enum u8 {
	Move_New,
	Move_To,
	Move_It, // the project, the space
	New,
	New_Word,
	Go,
	Edit,
	Name, // of an empty name field
	App_Theme,
	Merge,
	Left,
	Right,
	Unread, // what a swipe on a chat does; room for a word
	Read,
}

@(rodata)
SPACES_STRINGS := [Locale][Spaces_Str]string{
	.EN = {.Move_New = "Move to new space", .Move_To = "Move to %s", .Move_It = "Move %s to %s", .New = "New space: %s", .New_Word = "New space", .Go = "Go to %s", .Edit = "Edit space", .Name = "Name", .App_Theme = "Same as the app", .Merge = "Merge into %s", .Left = "Move left", .Right = "Move right", .Unread = "Unread", .Read = "Read"},
	.ES = {.Move_New = "Mover a un espacio nuevo", .Move_To = "Mover a %s", .Move_It = "Mover %s a %s", .New = "Espacio nuevo: %s", .New_Word = "Espacio nuevo", .Go = "Ir a %s", .Edit = "Editar espacio", .Name = "Nombre", .App_Theme = "Igual que la app", .Merge = "Unir a %s", .Left = "Mover a la izquierda", .Right = "Mover a la derecha", .Unread = "No leído", .Read = "Leído"},
	.ZH = {.Move_New = "移到新空间", .Move_To = "移到 %s", .Move_It = "将 %s 移到 %s", .New = "新空间：%s", .New_Word = "新空间", .Go = "前往 %s", .Edit = "编辑空间", .Name = "名称", .App_Theme = "与应用相同", .Merge = "合并到 %s", .Left = "左移", .Right = "右移", .Unread = "未读", .Read = "已读"},
	.JA = {.Move_New = "新しいスペースに移動", .Move_To = "%s に移動", .Move_It = "%s を %s に移動", .New = "新しいスペース：%s", .New_Word = "新しいスペース", .Go = "%s を開く", .Edit = "スペースを編集", .Name = "名前", .App_Theme = "アプリと同じ", .Merge = "%s に統合", .Left = "左へ移動", .Right = "右へ移動", .Unread = "未読", .Read = "既読"},
	.KO = {.Move_New = "새 공간으로 이동", .Move_To = "%s(으)로 이동", .Move_It = "%s을(를) %s(으)로 이동", .New = "새 공간: %s", .New_Word = "새 공간", .Go = "%s 열기", .Edit = "공간 편집", .Name = "이름", .App_Theme = "앱과 동일", .Merge = "%s에 합치기", .Left = "왼쪽으로 이동", .Right = "오른쪽으로 이동", .Unread = "안 읽음", .Read = "읽음"},
}

spaces_on :: #force_inline proc() -> bool {return g_spaces.n >= 2}

spaces_moving :: proc() -> bool {
	s := &g_spaces
	return spaces_on() && (s.hand == .Swiping || s.dir != 0 || s.off.value != 0 || s.go > 0)
}

spaces_name :: proc(k: int) -> string {
	return string(g_spaces.list[k].name[:g_spaces.list[k].name_n])
}

@(private = "file")
sp_put :: proc(buf: []u8, n: ^int, v: string) {
	k := min(len(v), len(buf))
	for k > 0 && k < len(v) && (v[k] & 0xC0) == 0x80 do k -= 1 // never half a letter
	copy(buf[:k], v[:k])
	n^ = k
}

@(private = "file")
sp_new_id :: proc() -> (id: [8]u8) {
	for {
		copy(id[:], fmt.tprintf("%08x", rand.uint32()))
		key := string(id[:])
		if key != SPACE_PERSONAL && space_chat_index(key) < 0 && !os.exists(space_chat_path(key)) do return
	}
}

sp_rename :: proc(k: int, name: string) {
	sp_put(g_spaces.list[k].name[:], &g_spaces.list[k].name_n, name)
}

// ── Themes ──────────────────────────────────────────────────────────────────

spaces_theme_of :: proc(k: int) -> Theme_Pick {
	sp := &g_spaces.list[k]
	switch sp.theme {
	case 0:
	case SPACE_THEME_MADE:
		if i := themes_find(string(sp.theme_id[:sp.theme_id_n])); i >= 0 do return {own = true, custom = i}
	case SPACE_THEME_SKIN:
		if sp.skin != .Plugin do return {own = true, custom = -1, skinned = true, skin = sp.skin}
		if slot, ok := skin_plugin_find(string(sp.skin_id[:sp.skin_id_n])); ok do return {own = true, custom = -1, skinned = true, skin = .Plugin, slot = slot}
	case:
		return {own = true, preset = Theme_Preset(sp.theme - 1), custom = -1}
	}
	return {} // also when the one it had was deleted, or its skin's plugin
}

spaces_theme_open :: proc() -> Theme_Pick {
	return spaces_on() ? spaces_theme_of(g_spaces.cur) : {}
}

// The themes of the two pages side by side and how far the window is from the first to the second.
spaces_themes :: proc() -> (a, b: Theme_Pick, t: f32) {
	s := &g_spaces
	if !spaces_on() do return {}, {}, 1
	b = spaces_theme_of(s.shown)
	if s.dir == 0 do return b, b, 1
	return spaces_theme_of(s.base), b, sp_level(s.shown)
}

spaces_theme_set :: proc(k: int, p: Theme_Pick) {
	sp := &g_spaces.list[k]
	sp.theme, sp.theme_id_n, sp.skin, sp.skin_id_n = 0, 0, .Default, 0
	if p.skinned {
		sp.theme, sp.skin = SPACE_THEME_SKIN, p.skin
		if p.skin == .Plugin do if e := skin_plugin_at(p.slot); e != nil do sp_put(sp.skin_id[:], &sp.skin_id_n, e.plugin_id)
	} else if p.own && p.custom >= 0 && p.custom < g_themes.count {
		it := &g_themes.items[p.custom]
		sp.theme = SPACE_THEME_MADE
		sp.theme_id_n = copy(sp.theme_id[:], it.id[:it.id_len])
	} else if p.own {
		sp.theme = 1 + u8(p.preset)
	}
	spaces_save()
	diri_os_request_render()
}

// A theme picked in Settings goes to the open space if it has one of its own.
spaces_theme_pick :: proc(p: Theme_Pick) -> bool {
	if !spaces_theme_open().own do return false
	spaces_theme_set(g_spaces.cur, p)
	return true
}

// The same for a skin.
spaces_skin_pick :: proc(app: ^App_State, id: Skin_Id, slot: u16) -> bool {
	at := spaces_theme_open()
	if !at.own do return false
	slot := id == .Plugin ? slot : 0
	mine := themes_app_skin(app)
	if id == mine.id && slot == mine.slot do spaces_theme_set(g_spaces.cur, {})
	else if at.skinned || id != .Default do spaces_theme_set(g_spaces.cur, {own = true, custom = -1, skinned = true, skin = id, slot = slot})
	return true
}

// ── Which space ─────────────────────────────────────────────────────────────

spaces_of_group :: proc(grp: int) -> int {
	if grp < -2 do return max(0, space_draft_index(grp))
	if !spaces_on() || grp < 0 || grp >= MAX_GROUPS do return 0
	return int(g_spaces.grp[grp])
}

// A helper is where the session that started it is.
spaces_of_agent :: proc(app: ^App_State, idx: int) -> int {
	root := sp_agent_root(app, idx)
	if row_kind(&app.agents[root]) == .Diff && app.agents[root].group < 0 {
		if k := space_folder_index(diff_view_cwd()); k >= 0 do return k
	}
	if id := space_row_id(&app.agents[root]); len(id) > 0 do return max(0, space_chat_index(id))
	return spaces_of_group(app.agents[root].group)
}

// Whether session `idx` is one of the open space's.
spaces_here :: proc(app: ^App_State, idx: int) -> bool {
	return !spaces_on() || spaces_of_agent(app, idx) == g_spaces.cur
}

// Whether the open space has no project but `grp`.
spaces_ends_without :: proc(app: ^App_State, grp: int) -> bool {
	for g in 0 ..< app.group_count do if g != grp && spaces_of_group(g) == g_spaces.cur do return false
	return true
}

@(private = "file")
sp_agent_group :: proc(app: ^App_State, idx: int) -> int {
	a := &app.agents[sp_agent_root(app, idx)]
	if k := space_chat_index(space_row_id(a)); k >= 0 do return space_chat_draft(k)
	return a.group
}

@(private = "file")
sp_agent_root :: proc(app: ^App_State, idx: int) -> int {
	i := idx
	for _ in 0 ..< 8 {
		a := &app.agents[i]
		if a.parent_id_len == 0 do break
		p := find_agent_idx_by_id(app, string(a.parent_id_buf[:a.parent_id_len]))
		if p < 0 || p == i do break
		i = p
	}
	return i
}

// Whether the sidebar's list has project `grp` (-1 = sessions without one).
spaces_lists :: proc(grp: int) -> bool {
	return !spaces_on() || spaces_of_group(grp) == g_spaces.shown
}

// "github.com/acme" for a project whose origin is there. Two small files at most.
spaces_owner :: proc(path: string) -> string {
	_, common, ok := checkout_resolve_git_dirs(path, context.temp_allocator)
	if !ok do return ""
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/config", common), context.temp_allocator)
	if err != nil || len(data) > 1 << 20 do return ""
	return spaces_owner_in(string(data))
}

spaces_owner_in :: proc(config: string) -> string {
	rest, origin := config, false
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_space(line)
		if strings.has_prefix(l, "[") {
			origin = l == `[remote "origin"]`
			continue
		}
		if !origin || !strings.has_prefix(l, "url") do continue
		eq := strings.index_byte(l, '=')
		if eq < 0 do continue
		r, ok := forge_parse_remote(l[eq + 1:], context.temp_allocator)
		if !ok do return ""
		sl := strings.index_byte(r.repo_path, '/')
		if sl <= 0 do return ""
		return fmt.tprintf("%s/%s", r.host, strings.to_lower(r.repo_path[:sl], context.temp_allocator))
	}
	return ""
}

@(private = "file")
sp_set :: proc(key: string, k: int) {
	context.allocator = runtime.heap_allocator()
	s := &g_spaces
	if s.of == nil do s.of = make(map[string]u8)
	if key in s.of do s.of[key] = u8(k)
	else do s.of[strings.clone(key)] = u8(k)
}

// Groups move, come and go: finds each one's space again. A project not seen before goes to its owner's.
@(private = "file")
sp_sync :: proc(app: ^App_State) {
	s := &g_spaces
	fp := u64(app.group_count) + 1
	for g in 0 ..< app.group_count do fp = fp * 0x100000001b3 ~ text_hash(sbg_group_key(app, g))
	if fp == s.grp_fp do return
	s.grp_fp = fp
	fresh := false
	for g in 0 ..< min(app.group_count, MAX_GROUPS) {
		key := sbg_group_key(app, g)
		k, seen := s.of[key]
		if !seen {
			if own := spaces_owner(key); len(own) > 0 do for j in 1 ..< s.n do if string(s.list[j].owner[:s.list[j].owner_n]) == own do k = u8(j)
			sp_set(key, int(k))
			fresh = true
		}
		s.grp[g] = int(k) < s.n ? k : 0
	}
	sbg_mark_dirty(app, false)
	if fresh do spaces_save()
}

// ── Making, filling and ending them ─────────────────────────────────────────

spaces_ctx_items :: proc(app: ^App_State, grp: int, out: []Ctx_Menu_Item, n: ^int) {
	s := &g_spaces
	words := SPACES_STRINGS[app.locale]
	at := spaces_of_group(grp)
	if spaces_on() do for k in 0 ..< s.n {
		if k == at || n^ >= len(out) do continue
		out[n^] = Ctx_Menu_Item{.Move_To_Space, fmt.tprintf(words[.Move_To], spaces_name(k)), false, k}
		n^ += 1
	}
	if s.n >= SPACES_MAX || n^ >= len(out) || sp_alone(app, grp) do return
	out[n^] = Ctx_Menu_Item{.Move_To_Space, words[.Move_New], false, -1}
	n^ += 1
}

// Its own menu.
spaces_own_ctx_items :: proc(app: ^App_State, k: int, out: []Ctx_Menu_Item, n: ^int) {
	if !spaces_on() || k < 0 || k >= g_spaces.n do return
	words := SPACES_STRINGS[app.locale]
	put :: proc(out: []Ctx_Menu_Item, n: ^int, act: Ctx_Action, label: string, k: int) {
		out[n^] = Ctx_Menu_Item{act, label, false, k}
		n^ += 1
	}
	put(out, n, .Space_New_Session, tr(app.locale, .Ctx_New_Session), k)
	put(out, n, .Space_Edit, words[.Edit], k)
	space_chat_menu(app, k, out, n, edit = false)
	if k > 0 do put(out, n, .Space_Left, words[.Left], k)
	if k < g_spaces.n - 1 do put(out, n, .Space_Right, words[.Right], k)
	put(out, n, .Space_Merge, fmt.tprintf(words[.Merge], spaces_name(sp_beside(k))), k)
}

spaces_ctx_run :: proc(app: ^App_State, act: Ctx_Action, k: int) {
	s := &g_spaces
	if k < 0 || k >= max(1, s.n) || spaces_moving() do return
	if !spaces_on() && act != .Space_Edit do return
	#partial switch act {
	case .Space_Edit:
		spaces_edit_ask(k)
	case .Space_New_Session:
		grp := -1
		sp := &s.list[k]
		if i := find_agent_idx_by_id(app, string(sp.last[:sp.last_n])); i >= 0 && spaces_of_agent(app, i) == k do grp = sp_agent_group(app, i)
		for g in 0 ..< app.group_count do if grp < 0 && spaces_of_group(g) == k do grp = g
		start_new_chat_home(app, grp)
	case .Space_Left, .Space_Right:
		to := k + (act == .Space_Left ? -1 : 1)
		if to < 0 || to >= s.n do return
		sp_swap(k, to)
		sp_stay(app)
	case .Space_Merge:
		sp_take_out(app, k, sp_beside(k))
	}
}

@(private = "file")
sp_swap :: proc(k, to: int) {
	s := &g_spaces
	s.list[k], s.list[to] = s.list[to], s.list[k]
	for _, &v in s.of do v = int(v) == k ? u8(to) : int(v) == to ? u8(k) : v
	s.cur = s.cur == k ? to : s.cur == to ? k : s.cur
}

// Where the projects of space `k` go when it ends.
@(private = "file")
sp_beside :: proc(k: int) -> int {
	return k > 0 ? k - 1 : 1
}

// After the spaces themselves changed: the open one shows, with no slide.
@(private = "file")
sp_stay :: proc(app: ^App_State) {
	s := &g_spaces
	s.shown, s.base, s.grp_fp = s.cur, s.cur, 0
	sbg_mark_dirty(app, false)
	spaces_save()
	diri_os_request_render()
}

@(private = "file")
sp_take_out :: proc(app: ^App_State, k, to: int) {
	sp_drop(k, to)
	sp_stay(app)
}

@(private = "file")
sp_drop :: proc(k, to: int) {
	s := &g_spaces
	heir := &s.list[to]
	if gone := &s.list[k]; heir.owner_n == 0 && to > 0 do sp_put(heir.owner[:], &heir.owner_n, string(gone.owner[:gone.owner_n]))
	if s.cur == k do s.cur = to
	for _, &v in s.of {
		if int(v) == k do v = u8(to)
		if int(v) > k do v -= 1
	}
	if s.cur > k do s.cur -= 1
	for j in k ..< s.n - 1 do s.list[j] = s.list[j + 1]
	s.n -= 1
	if s.n < 2 {
		s.n, s.cur = 0, 0
		clear(&s.snap)
	}
}

// On its own in its space: a new one would be the same.
sp_alone :: proc(app: ^App_State, grp: int) -> bool {
	at := spaces_of_group(grp)
	for g in 0 ..< app.group_count do if g != grp && spaces_of_group(g) == at do return false
	return true
}

@(private = "file")
sp_put_name :: proc(buf: []u8, n: ^int, label, own: string) {
	sp_put(buf, n, len(own) > 0 ? own[strings.index_byte(own, '/') + 1:] : label)
	if c := buf[0]; c >= 'a' && c <= 'z' do buf[0] = c - 32
}

// The first colour no space before `n` has.
@(private = "file")
sp_free_color :: proc(n: int) -> u8 {
	next: for c in SPACES_COLORS {
		for sp in g_spaces.list[:n] do if int(sp.color) == 1 + c do continue next
		return u8(1 + c)
	}
	return u8(1 + SPACES_COLORS[n])
}

@(private = "file")
sp_leave_open :: proc(app: ^App_State, k: int) {
	if app.active_agent >= 0 && app.active_agent < app.agent_count do sp_put(g_spaces.list[k].last[:], &g_spaces.list[k].last_n, agent_id(&app.agents[app.active_agent]))
}

@(private = "file")
sp_projects :: proc(app: ^App_State) -> (keys, labels: []string) {
	n := min(app.group_count, MAX_GROUPS)
	keys, labels = make([]string, n, context.temp_allocator), make([]string, n, context.temp_allocator)
	for g in 0 ..< n do keys[g], labels[g] = sbg_group_key(app, g), group_label(&app.groups[g], app.locale)
	return
}

@(private = "file")
sp_of_key :: proc(key: string) -> int {
	k := int(g_spaces.of[key] or_else 0)
	return k < g_spaces.n ? k : 0
}

// A space for project `at` and its owner's others in the same space, after the ones there are; -1 when
// there is no room for one.
@(private = "file")
sp_make :: proc(keys, labels: []string, at: int) -> int {
	s := &g_spaces
	if s.n >= SPACES_MAX do return -1
	from := sp_of_key(keys[at])
	if s.n == 0 {
		// Promote the actual space, including any edits or a previous merge's survivor.
		sp_ensure_first()
		// As before, leave old membership, navigation and theme state behind.
		first := &s.list[0]
		identity := Space{id = first.id, name = first.name, name_n = first.name_n, icon = first.icon, color = first.color}
		first^ = identity
		s.n, s.cur, s.shown, s.base = 1, 0, 0, 0
		// The phone can reorder before the first desktop frame has run sp_sync.
		// Record the original membership now so a swap moves both sets of projects.
		for key in keys do sp_set(key, 0)
	}
	to := s.n
	s.n += 1
	sp := &s.list[to]
	sp^ = {id = sp_new_id()}
	sp.color = sp_free_color(to)
	own := spaces_owner(keys[at])
	if len(own) > 0 {
		same := make([]bool, len(keys), context.temp_allocator)
		rest := false
		for key, g in keys do if g != at && sp_of_key(key) == from {
			same[g] = spaces_owner(key) == own
			rest ||= !same[g]
		}
		if rest {
			sp_put(sp.owner[:], &sp.owner_n, own)
			for y, g in same do if y do sp_set(keys[g], to)
		} else {
			own = "" // all of them are that owner's: only this one goes
		}
	}
	sp_put_name(sp.name[:], &sp.name_n, labels[at], own)
	sp_set(keys[at], to)
	return to
}

// Moves project `grp` to space `to`; -1 makes one for it and its owner's other projects, and opens it.
spaces_move :: proc(app: ^App_State, grp, to: int) {
	s := &g_spaces
	if grp < 0 || grp >= app.group_count || to >= max(s.n, 1) do return
	key := sbg_group_key(app, grp)
	to := to
	if to < 0 {
		first := s.n == 0
		keys, labels := sp_projects(app)
		to = sp_make(keys, labels, grp)
		if to < 0 do return
		space_chats_init()
		if first do sp_leave_open(app, 0)
		if app.active_agent >= 0 && app.active_agent < app.agent_count { // in it already: stay there
			if g := sp_agent_group(app, app.active_agent); g >= 0 && int(s.of[sbg_group_key(app, g)] or_else 0) == to do sp_leave_open(app, to)
		}
		spaces_go(app, to)
	} else {
		left := spaces_of_group(grp)
		sp_set(key, to)
		alone := left > 0
		for g in 0 ..< app.group_count do if g != grp && spaces_of_group(g) == left do alone = false
		if alone && s.cur == left do spaces_go(app, to)
	}
	s.grp_fp = 0
	s.cull = true
	spaces_save()
}

// ── ⌘K ───────────────────────────────────────────────────────────────────────

// The spaces there could be: one for each owner, and one for each project without. Looked up again when
// the projects change, and twice a minute.
sp_offers :: proc(app: ^App_State) {
	s := &g_spaces
	n := min(app.group_count, MAX_GROUPS)
	fp := u64(n) * 31 + u64(s.n) + 1
	for g in 0 ..< n do fp = fp * 0x100000001b3 ~ text_hash(sbg_group_key(app, g)) ~ u64(spaces_of_group(g))
	if fp == s.offer_fp && abs(app.elapsed_sec - s.offer_at) < 30 do return
	s.offer_fp, s.offer_at, s.offer_n = fp, app.elapsed_sec, 0
	s.offer_of = {}
	owners := make([]string, n, context.temp_allocator)
	for g in 0 ..< n do owners[g] = spaces_owner(sbg_group_key(app, g))
	next: for g in 0 ..< n {
		if s.offer_n >= len(s.offer) do break
		at, own := spaces_of_group(g), owners[g]
		in_space, same := 0, 0
		for o in 0 ..< n do if spaces_of_group(o) == at {
			in_space += 1
			same += int(len(own) > 0 && owners[o] == own)
		}
		if in_space < 2 do continue
		if same == in_space do own, same = "", 0
		if same > 0 do for o in 0 ..< g do if owners[o] == own && spaces_of_group(o) == at {
			s.offer_of[g] = s.offer_of[o]
			continue next
		}
		of := &s.offer[s.offer_n]
		of^ = {grp = g, more = max(same - 1, 0)}
		sp_put_name(of.name[:], &of.name_n, group_label(&app.groups[g], app.locale), own)
		s.offer_n += 1
		s.offer_of[g] = i16(s.offer_n)
	}
}

// With nothing typed: the other spaces, and in the first one a new one for the project you are in.
spaces_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	s := &g_spaces
	n := n_in
	if privacy_mode_active() do return n
	words := SPACES_STRINGS[app.locale]
	put :: proc(out: ^[48]Cmd_Entry, n: ^int, query, label, side: string, grp, to: int) {
		if n^ >= len(out) || !contains_ci(label, query) do return
		out[n^] = Cmd_Entry{kind = .Space, agent_idx = grp, label = label, shortcut = side, search_idx = to}
		n^ += 1
	}
	here := app.new_chat_group
	if app.active_agent >= 0 && app.active_agent < app.agent_count do here = sp_agent_group(app, app.active_agent)
	if here >= min(app.group_count, MAX_GROUPS) do here = -1

	if spaces_on() do for k in 0 ..< s.n do if k != s.cur {
		put(out, &n, query, fmt.tprintf(words[.Go], spaces_name(k)), keys_label(sp_key(k)), -1, k)
	}
	typed := len(strings.trim_space(query)) > 0
	if typed do put(out, &n, query, words[.Edit], spaces_name(s.cur), -1, SPACE_EDIT)
	if typed do for word, i in SPACE_CHAT_WORDS[app.locale][:3] do put(out, &n, query, word, spaces_name(s.cur), -1, -3-i)
	if typed && spaces_on() && here >= 0 do for k in 0 ..< s.n do if k != spaces_of_group(here) {
		put(out, &n, query, fmt.tprintf(words[.Move_It], group_label(&app.groups[here], app.locale), spaces_name(k)), "", here, k)
	}
	if s.n >= SPACES_MAX || (!typed && spaces_on() && s.cur > 0) do return n
	sp_offers(app)
	mine := here >= 0 ? int(s.offer_of[here]) - 1 : -1
	for pass in 0 ..< 2 do for &of, i in s.offer[:s.offer_n] {
		if (i == mine) != (pass == 0) || (pass == 1 && !typed) do continue
		if spaces_on() && spaces_of_group(of.grp) != s.cur do continue
		name, first := string(of.name[:of.name_n]), group_label(&app.groups[of.grp], app.locale)
		side := of.more > 0 ? fmt.tprintf("%s +%d", first, of.more) : strings.equal_fold(first, name) ? "" : first
		put(out, &n, query, fmt.tprintf(words[.New], name), side, of.grp, -1)
	}
	return n
}

SPACE_EDIT :: -2

spaces_cmd_execute :: proc(app: ^App_State, e: Cmd_Entry) {
	if e.search_idx <= -3 do space_chat_action(app, SPACE_CHAT_ACTIONS[-3-e.search_idx], g_spaces.cur)
	else if e.search_idx == SPACE_EDIT do spaces_edit_ask(g_spaces.cur)
	else if e.agent_idx >= 0 do spaces_move(app, e.agent_idx, e.search_idx)
	else do spaces_go(app, e.search_idx)
}

spaces_cmd_icon :: proc(dl: ^Draw_List, e: Cmd_Entry, cx, cy: f32, col: Color, th: ^Theme) {
	if k := e.search_idx == SPACE_EDIT ? g_spaces.cur : e.search_idx; k >= 0 && k < max(1, g_spaces.n) do sp_mark(dl, k, cx, cy, 1, th)
	else do draw_plus_icon(dl, cx, cy, col, 3.8)
}

// Project `key` was removed.
spaces_project_gone :: proc(key: string) {
	s := &g_spaces
	if !(key in s.of) do return
	k, _ := delete_key(&s.of, key)
	delete(k, runtime.heap_allocator())
	s.grp_fp, s.cull = 0, true
	spaces_save()
}

// Takes out the spaces nothing is in. Only while the sidebar is still.
@(private = "file")
sp_cull :: proc(app: ^App_State) {
	s := &g_spaces
	s.cull = false
	for k := s.n - 1; k > 0; k -= 1 {
		used := k == s.cur
		for g in 0 ..< app.group_count do used ||= spaces_of_group(g) == k
		if used do continue
		sp_take_out(app, k, 0)
		if s.n == 0 do break
	}
}

// ── Going there ─────────────────────────────────────────────────────────────

// `sel`: open the session the space was left with. The page being left is kept first, as it is now, so
// the move starts with the next frame.
spaces_go :: proc(app: ^App_State, k: int, sel := true) {
	s := &g_spaces
	if !spaces_on() || k < 0 || k >= s.n || s.hand == .Swiping do return
	if k == s.cur && s.go == 0 do return
	s.go, s.go_sel, s.want, s.have = k + 1, sel, true, false
	if k != s.cur && !sb_swipe_reduce_motion() && !themes_same_skin(spaces_theme_of(s.cur), spaces_theme_of(k)) do spaces_fade_ask()
	diri_os_request_render()
}

// Its key: ⌃1 is the first one's.
sp_key :: proc(k: int) -> Key_Cmd {
	return Key_Cmd(int(Key_Cmd.Space_1) + k)
}

// True when the key was theirs; without spaces it is the terminal's.
spaces_key :: proc(app: ^App_State, cmd: Key_Cmd, repeat: bool) -> bool {
	if !spaces_on() do return false
	k := int(cmd) - int(Key_Cmd.Space_1)
	if cmd == .Space_Next || cmd == .Space_Previous {
		if !repeat do spaces_step(app, cmd == .Space_Next ? 1 : -1)
	} else if k < g_spaces.n {
		spaces_go(app, k)
	}
	return true
}

// Whether Settings lists it.
spaces_key_shown :: proc(cmd: Key_Cmd) -> bool {
	#partial switch cmd {
	case .Space_Next, .Space_Previous: return spaces_on()
	case .Space_1 ..= .Space_6:        return int(cmd) - int(Key_Cmd.Space_1) < g_spaces.n
	}
	return true
}

spaces_step :: proc(app: ^App_State, by: int) {
	s := &g_spaces
	if !spaces_on() do return
	at := s.go > 0 ? s.go - 1 : s.cur
	spaces_go(app, clamp(at + by, 0, s.n - 1))
}

@(private = "file")
sp_show :: proc(app: ^App_State, k: int) {
	s := &g_spaces
	if s.shown == k do return
	was, sp := &s.list[s.shown], &s.list[k]
	was.scroll, was.scope, was.scope_n = app.sidebar_scroll.offset, app.sbg.scope_path, app.sbg.scope_len
	s.shown = k
	app.sidebar_scroll.offset, app.sbg.scope_path, app.sbg.scope_len = sp.scroll, sp.scope, sp.scope_n
	scroll_area_still(&app.sidebar_scroll)
	app.sb_anchor.n = 0
	app.sbg.up.sorted = false
	sbg_mark_dirty(app, false)
}

@(private = "file")
sp_open_last :: proc(app: ^App_State) {
	s := &g_spaces
	sp := &s.list[s.cur]
	if sp.last_n > 0 {
		if i := find_agent_idx_by_id(app, string(sp.last[:sp.last_n])); i >= 0 && spaces_of_agent(app, i) == s.cur && !sbg_closed_now(app, i) {
			select_agent(app, i)
			return
		}
	}
	newest := -1
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if a.archived || a.parent_id_len > 0 || row_dup_hidden(a) || (newest >= 0 && a.sort_ts <= app.agents[newest].sort_ts) do continue
		if spaces_of_agent(app, i) == s.cur && !sbg_closed_now(app, i) do newest = i
	}
	if newest >= 0 {
		select_agent(app, newest)
		return
	}
	for g in 0 ..< app.group_count do if spaces_of_group(g) == s.cur {
		start_new_chat_home(app, g)
		return
	}
	start_new_chat_home(app, -1)
}

// The open space is another one now: what it was left with opens, and the page that was open goes with the list.
// One that is open already, since it was picked by name or came along in the move, stays where it is.
@(private = "file")
sp_enter :: proc(app: ^App_State, open, slides, alone: bool) {
	was := [2]int{app.active_agent, app.new_chat_group}
	if open do sp_open_last(app)
	now := [2]int{app.active_agent, app.new_chat_group}
	if slides && (now[0] != was[0] || (now[0] < 0 && now[1] != was[1])) do spaces_pane_leave(g_spaces.cur, alone)
	else do spaces_pane_stay()
	spaces_save()
}

// Once a frame, before the sidebar is laid out. Returns whether another frame is needed.
spaces_frame :: proc(app: ^App_State, page_w, dt: f32, visible: bool) -> bool {
	fading := themes_fade_step(dt) // themes.odin
	tray := spaces_tray_step(app, dt) // spaces_drag.odin
	pane := spaces_pane_step(dt) // spaces_pane.odin
	if len(g_spaces.asked) > 0 && !spaces_moving() do sp_asked(app)
	return sp_frame(app, page_w, dt, visible) || tray || fading || pane
}

@(private = "file")
sp_frame :: proc(app: ^App_State, page_w, dt: f32, visible: bool) -> bool {
	s := &g_spaces
	if !spaces_on() do return false
	s.vis, s.page_w = visible, max(page_w, 1)
	sp_sync(app)

	// The open session is always in the open space: opening one from elsewhere goes to its space.
	if s.hand != .Swiping && s.go == 0 {
		k := s.cur
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			k = spaces_of_agent(app, app.active_agent)
			if id := agent_id(&app.agents[app.active_agent]); k == s.cur && len(id) > 0 {
				if sp := &s.list[k]; string(sp.last[:sp.last_n]) != id {
					sp_put(sp.last[:], &sp.last_n, id)
					spaces_save()
				}
			}
			// The last one here can close or end on its own: the new-session view that is left is this space's.
			if k == s.cur && spaces_of_group(app.new_chat_group) != k do app.new_chat_group = sp_agent_group(app, app.active_agent)
		} else if app.new_chat_group >= 0 || app.new_chat_group < -2 {
			k = spaces_of_group(app.new_chat_group)
		}
		if k != s.cur do spaces_go(app, k, sel = false)
	}

	reduced := sb_swipe_reduce_motion()
	still := !visible || reduced
	if s.go > 0 && (reduced || (still ? spaces_pane_kept() : s.have)) {
		k := s.go - 1
		s.go = 0
		other := k != s.cur && !themes_same_skin(spaces_theme_of(s.cur), spaces_theme_of(k))
		if other do still = true
		if still {
			s.want = false
			sp_show(app, k)
			s.base, s.dir, s.off = k, 0, {}
		} else if k == s.shown {
			s.want = false
		} else {
			// The list moves on from where it is, also in the middle of a slide.
			at := s.off.value + f32(s.dir)
			dir := k > s.shown ? 1 : -1
			vel := s.off.vel
			s.base = s.shown
			sp_show(app, k)
			s.dir = dir
			s.off = Spring{value = at, target = -f32(dir), vel = vel}
		}
		s.cur = k
		sp_enter(app, s.go_sel, !other && !reduced, still)
	}

	if s.hand == .Swiping {
		x := clamp(s.raw / s.page_w, -1, 1)
		to := s.base + (x < 0 ? 1 : -1)
		if s.led && !s.near {
			sp_show(app, s.base)
			s.dir = 0
		} else if x == 0 {
		} else if to < 0 || to >= s.n {
			sp_show(app, s.base)
			s.dir = 0
			if !s.led do x *= SPACES_RUBBER
		} else if s.have {
			sp_show(app, to)
			s.dir = x < 0 ? 1 : -1
		}
		s.off = Spring{value = x, target = x}
		return true
	}
	if s.go > 0 && s.dir != 0 && s.off.target == s.off.value do return true // held for the picture it fades from
	if s.dir != 0 || s.off.value != 0 {
		if spring_step(&s.off, dt, SPACES_TIME, eps = 0.5 / s.page_w) do return true
		if s.dir != 0 && s.off.target == 0 do sp_show(app, s.base)
		s.base, s.dir, s.off = s.shown, 0, {}
		return true
	}
	if s.go > 0 do return true
	if s.cull do sp_cull(app)
	for k in 0 ..< s.n do if k != s.cur && !themes_same_skin(spaces_theme_of(s.cur), spaces_theme_of(k)) {
		wave_prepare() // ready before it is needed
		break
	}
	return false
}

// ── The fingers ─────────────────────────────────────────────────────────────
// Sideways anywhere in the sidebar but on a session's row, which has a swipe of its own (sidebar_swipe.odin).
// A page still on its way can be caught anywhere. On a row the swipe is about the chat first: that one leads
// the page (spaces_led) and says where it goes (spaces_let_go).

// Whether there is a space `by` places from the one the fingers are in.
spaces_beside :: proc(by: int) -> bool {
	s := &g_spaces
	at := (s.dir != 0 ? s.base : s.shown) + by
	return spaces_on() && at >= 0 && at < s.n
}

// A swipe on a chat with nothing to do that way: it is the page's from the start, as beside one.
spaces_take :: proc(raw, travel: f32, vel: Pointer_Velocity) {
	s := &g_spaces
	s.hand, s.ate, s.past, s.raw, s.travel, s.vel = .Swiping, true, false, raw, travel, vel
	s.base, s.want, s.have = s.shown, true, false
}

// The fingers on a chat have brought the page `x` points. `near`: far enough for the one beside it to show.
// `drawing`: this frame's list is laid out already, so which one it is waits for the next (sp_frame).
spaces_led :: proc(app: ^App_State, x: f32, near: bool, drawing := false) {
	s := &g_spaces
	if s.hand != .Swiping {
		if x == 0 do return
		s.hand, s.led, s.base = .Swiping, true, s.shown
	}
	if near && !s.near do s.want, s.have = true, false
	if !near && s.dir != 0 && !drawing { // back with the chat: at once, since letting go now acts on it
		sp_show(app, s.base)
		s.dir = 0
	}
	s.raw, s.near = x, near
}

// They left: to the space `by` places from here, or back with 0. `vel` in points a second.
spaces_let_go :: proc(app: ^App_State, by: int, vel: f32) {
	s := &g_spaces
	led := s.hand == .Swiping
	s.hand, s.near = .None, false
	v := vel / max(s.page_w, 1)
	s.off.target = 0
	switch {
	case by == 0:
		s.off.vel = 0
		if led do sp_land(app, s.base)
	case !spaces_beside(by): // the last one: it gives a little
		if s.off.value == 0 do s.off.value = f32(-by) * 0.001
		s.off.vel = v * SPACES_RUBBER * SPACES_RUBBER
	case s.dir == by:
		s.off.vel, s.off.target = v, -f32(by)
		sp_land(app, s.shown)
	case: // before the one beside this was drawn
		s.off.target, s.off.vel = s.off.value, v
		spaces_go(app, s.shown + by)
	}
}

// The space the page comes to rest in is the open one.
@(private = "file")
sp_land :: proc(app: ^App_State, to: int) {
	s := &g_spaces
	if to != s.cur {
		if themes_same_skin(spaces_theme_of(s.cur), spaces_theme_of(to)) {
			s.cur = to
			sp_enter(app, true, true, false)
		} else {
			spaces_go(app, to) // the whole window fades to it, from where the fingers left it
			s.off.target, s.off.vel = s.off.value, 0
		}
	}
	spaces_pane_forget()
}

// A page that is all but there has arrived: its chats take a swipe of their own again.
@(private = "file")
sp_arrived :: proc() {
	s := &g_spaces
	if s.dir == 0 || s.go > 0 || s.off.target != -f32(s.dir) || abs(s.off.target - s.off.value) * s.page_w > SPACES_NEAR do return
	s.off.value, s.off.target = s.off.value + f32(s.dir), 0
	s.base, s.dir = s.shown, 0
}

spaces_keep_row :: proc(quads: []Quad, r: Rect) {
	s := &g_spaces
	if s.row_home.allocator.procedure == nil do s.row_home.allocator = runtime.heap_allocator()
	clear(&s.row_home)
	append(&s.row_home, ..quads)
	s.row_r = r
}

spaces_swipe_event :: proc(app: ^App_State, sg: ^Sidebar_Geom, ev: Event, list_ok: bool) -> bool {
	s := &g_spaces
	if !spaces_on() || s.led && Scroll_Phase(ev.phase) != .Began do return false
	switch Scroll_Phase(ev.phase) {
	case .None, .Notch:
		return false
	case .Momentum:
		return s.ate
	case .Began:
		if s.led && s.hand == .Swiping do s.off.target = 0 // the last one never ended
		s.hand, s.ate, s.led, s.near, s.acc_x, s.acc_y, s.travel = .None, false, false, false, 0, 0, 0
		sp_arrived()
		vel_reset(&s.vel)
		if !list_ok || !rect_contains(sg.bounds, ev.x, ev.y) || sb_drag_active(&app.sb_drag) || sbu_moving(app) || s.go > 0 do return false
		if s.dir == 0 do for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .Agent && rect_contains(sg.rows[ri].r, ev.x, ev.y) && sbg_list_hit(sg, ev.x, ev.y) do return false
		s.hand = .Deciding
		fallthrough
	case .Changed:
		if s.hand == .None do return false
		s.travel += ev.dx
		vel_push(&s.vel, s.travel, 0, event_time(ev))
		if s.hand == .Deciding {
			s.acc_x += ev.dx
			s.acc_y += ev.dy
			switch sb_swipe_decide(s.acc_x, s.acc_y, true) {
			case .Idle, .Deciding:
				return false
			case .Scrolling:
				s.hand = .None
				return false
			case .Swiping:
			}
			s.hand, s.ate = .Swiping, true
			s.raw = s.off.value * s.page_w + s.acc_x
			if s.dir == 0 do s.base, s.want, s.have = s.shown, true, false
			s.past = abs(s.off.value) > 0.5
		} else {
			s.raw = clamp(s.raw + ev.dx, -s.page_w, s.page_w)
		}
		if past := s.dir != 0 && abs(s.raw) > s.page_w * 0.5; past != s.past {
			s.past = past
			haptic(.Alignment)
		}
		return true
	case .Ended, .Cancelled:
		was := s.hand
		s.hand = .None
		if was != .Swiping do return false
		v: f32
		if Scroll_Phase(ev.phase) == .Ended do v, _ = vel_at(&s.vel, event_time(ev))
		s.off.vel = v / s.page_w
		s.off.target = 0
		to := s.base
		if s.dir != 0 && (s.off.value + s.off.vel * SPACES_PROJECT) * f32(-s.dir) > 0.5 {
			s.off.target = -f32(s.dir)
			to = s.shown
		}
		if s.dir == 0 do s.off.vel = 0
		sp_land(app, to)
		return true
	}
	return false
}

// ── Drawing ─────────────────────────────────────────────────────────────────

@(private = "file")
sp_slide :: proc(q: ^Quad, dx: f32, page: Rect) -> bool {
	q.x += dx
	x0, x1 := page.x, page.x + page.w
	if q.clip_w > 0 && q.clip_h > 0 {
		x0 = max(x0, q.clip_x + dx)
		x1 = min(x1, q.clip_x + q.clip_w + dx)
	} else {
		q.clip_y, q.clip_h = page.y, page.h
	}
	q.clip_x, q.clip_w = x0, x1 - x0
	return x1 > x0
}

sp_ink_start :: proc(was, now: ^Theme) -> bool {
	a, b := theme_inks(was), theme_inks(now)
	for c, i in a do if c^ != b[i]^ do return true
	return was.surfaces != now.surfaces
}

// A kept quad in the colours the window has now. What isn't one of the theme's (a project's tile) stays.
sp_reink :: proc(q: ^Quad, was_th, now_th: ^Theme) {
	was, now := theme_inks(was_th), theme_inks(now_th)
	near :: #force_inline proc(r, g, b: f32, c: ^Color) -> bool {return abs(r - c[0]) + abs(g - c[1]) + abs(b - c[2]) < 0.004}
	ground := false
	if q.a > 0 && q.kind == 0 do for &c, i in was_th.surfaces do if near(q.r, q.g, q.b, &c) {
		q.r, q.g, q.b = now_th.surfaces[i][0], now_th.surfaces[i][1], now_th.surfaces[i][2]
		ground = true
		break
	}
	if q.a > 0 && !ground do for c, i in was do if near(q.r, q.g, q.b, c) {
		q.r, q.g, q.b = now[i][0], now[i][1], now[i][2]
		break
	}
	if q.border_a > 0 do for c, i in was do if near(q.border_r, q.border_g, q.border_b, c) {
		q.border_r, q.border_g, q.border_b = now[i][0], now[i][1], now[i][2]
		break
	}
}

// After the list, whose quads start at `q0`: moves it to where its page stands and draws the one beside it.
// Search and New stay above the sliding space identity and its list.
spaces_draw_page :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, q0: i32, th: ^Theme) {
	s := &g_spaces
	defer s.row_q = {}
	defer clear(&s.row_home)
	if !spaces_on() || (!s.want && s.dir == 0 && s.off.value == 0) do return
	page := sg.bounds
	line := f32(-1e6)
	for ri in 0 ..< sg.row_count do if sg.rows[ri].kind == .New_Chat do line = sg.rows[ri].r.y + sg.rows[ri].r.h + 2
	q1 := dl.count

	next: [dynamic]Quad
	if s.want {
		next = make([dynamic]Quad, 0, int(q1 - q0), runtime.heap_allocator())
		if row := s.row_q; row[2] > row[0] && len(s.row_home) > 0 {
			append(&next, ..dl.quads[q0:row[1]])
			append(&next, ..s.row_home[:])
			append(&next, ..dl.quads[row[2]:q1])
		} else {
			append(&next, ..dl.quads[q0:q1])
		}
	}
	if s.dir != 0 || s.off.value != 0 {
		dx := (s.off.value + f32(s.dir)) * page.w
		for i in q0 ..< q1 {
			q := &dl.quads[i]
			if q.y + q.h * 0.5 < line do continue
			if !sp_slide(q, dx, page) do q.a, q.border_a = 0, 0
		}
		same := !sp_ink_start(&s.snap_th, th)
		row := app.sb_swipe.shown_idx >= 0 ? app.sb_swipe.off.value : 0 // the chat it began with goes home on its page
		if s.dir != 0 do for q, qi in s.snap {
			if dl.count >= dl.cap do break
			c := q
			if i := i32(qi); i >= s.snap_row[0] && i < s.snap_row[2] {
				if i < s.snap_row[1] do continue // the word as it was: it is drawn as it is, below
				c.x += row
				r := s.row_r
				x0, x1 := max(c.clip_x + row, r.x), min(c.clip_x + c.clip_w + row, r.x + r.w)
				if x1 <= x0 do continue
				c.clip_x, c.clip_w = x0, x1 - x0
			}
			if !same do sp_reink(&c, &s.snap_th, th)
			if c.y + c.h * 0.5 < line || !sp_slide(&c, s.off.value * page.w, page) do continue
			dl.quads[dl.count] = c
			dl.count += 1
		}
		if s.dir != 0 && s.snap_row[2] > 0 {
			q := dl.count
			sb_swipe_draw_gap(dl, app, s.row_r, row, th, size_metrics(app.size_tier))
			for i in q ..< dl.count do if !sp_slide(&dl.quads[i], s.off.value * page.w, page) do dl.quads[i].a, dl.quads[i].border_a = 0, 0
		}
	}
	if s.want {
		delete(s.snap)
		s.snap, s.want, s.have = next, false, true
		s.snap_th = th^
		s.snap_row = {}
		if s.row_q[2] > s.row_q[0] && len(s.row_home) > 0 do s.snap_row = {s.row_q[0] - q0, s.row_q[1] - q0, s.row_q[1] - q0 + i32(len(s.row_home))}
		diri_os_request_render()
	}
}

// How open space `k` is, from 0 to 1: it goes with the page.
@(private = "file")
sp_level :: proc(k: int) -> f32 {
	s := &g_spaces
	if s.dir == 0 do return k == s.shown ? 1 : 0
	t := clamp(-s.off.value * f32(s.dir), 0, 1)
	return k == s.shown ? t : k == s.base ? 1 - t : 0
}

SPACES_PT :: f32(12)
@(rodata)
SPACES_COLORS := [SPACES_MAX]int{0, 6, 2, 4, 9, 5} // of PS_COLORS: gray for the first, then ones far apart

// How much of its name each shows: the open one's, and while a project is in hand all of them, if there is room.
@(private = "file")
sp_name_level :: proc(k: int, wide: bool) -> f32 {
	return wide ? max(sp_level(k), clamp(g_spaces.tray.value, 0, 1)) : sp_level(k)
}

@(private = "file")
sp_wide :: proc(w: f32, new_word: f32 = 0) -> bool {
	s := &g_spaces
	if s.tray.value <= 0 do return false
	need := SPACES_ITEM_W + new_word // the new one, at least its plus
	for k in 0 ..< s.n do need += SPACES_ITEM_W + measure_text(spaces_name(k), SPACES_PT, .Medium) + SPACES_NAME_PAD
	return need <= w
}

spaces_item_rects :: proc(sg: ^Sidebar_Geom) -> (out: [SPACES_MAX]Rect) {
	s := &g_spaces
	r := sg.spaces_r
	if r.w <= 0 do return
	wide := sp_wide(r.w)
	room := r.w - (f32(s.n) + clamp(s.tray.value, 0, 1)) * SPACES_ITEM_W
	x := r.x
	for k in 0 ..< s.n {
		w := SPACES_ITEM_W + min(measure_text(spaces_name(k), SPACES_PT, .Medium) + SPACES_NAME_PAD, max(room, 0)) * sp_name_level(k, wide)
		out[k] = Rect{x, r.y + 3, w, r.h - 6}
		x += w
	}
	return
}

// After the last one, while a project is in hand: a space there is not yet.
spaces_new_rect :: proc(sg: ^Sidebar_Geom) -> Rect {
	r := sg.spaces_r
	if r.w <= 0 do return {}
	x := r.x
	if g_spaces.n > 0 {
		last := spaces_item_rects(sg)[g_spaces.n - 1]
		x = last.x + last.w
	}
	return Rect{x, r.y + 3, max(0, r.x + r.w - x), r.h - 6}
}

// In the footer, where "Today" is without them; the cost keeps the right end while there is room for it,
// whichever space is open. Called by compute_sidebar_geom_in_box once the footer's other parts are placed.
spaces_layout :: proc(sg: ^Sidebar_Geom, inner_x: f32, cost_w: f32) {
	s := &g_spaces
	if (!spaces_on() && s.tray.value <= 0) || privacy_mode_active() do return
	right := (sg.mem_r.w > 0 ? sg.mem_r.x : sg.settings_r.x) - 4 - g_un.entry_w * g_un.usage_taken
	sg.spaces_r = Rect{inner_x + 2, sg.usage_r.y - 3, max(0, right - inner_x - 2), SPACES_H}
	if !spaces_on() do return
	name: f32
	for k in 0 ..< s.n do name = max(name, measure_text(spaces_name(k), SPACES_PT, .Medium) + SPACES_NAME_PAD)
	w := cost_w + 16
	if f32(s.n) * SPACES_ITEM_W + name + w > sg.spaces_r.w do w = 0
	sg.usage_r.x, sg.usage_r.w = right - w, w
}

// Today's cost makes way for the names, and for a new one, while a project is in hand.
spaces_cost_alpha :: proc() -> f32 {
	return clamp(1 - g_spaces.tray.value * 2, 0, 1)
}

spaces_mouse_down :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	if sg.spaces_r.w <= 0 || !rect_contains(sg.spaces_r, x, y) do return false
	for r, k in spaces_item_rects(sg) do if r.w > 0 && rect_contains(r, x, y) {
		if k == sp_still() do spaces_edit_open(app, sg, k)
		else do spaces_go(app, k)
		return true
	}
	return false
}

// The open space, -1 while it is on its way.
@(private = "file")
sp_still :: proc() -> int {
	return spaces_moving() ? -1 : g_spaces.cur
}

// Its menu (spaces_own_ctx_items) is then opened like any other.
spaces_right_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	if !spaces_on() || spaces_moving() || sg.spaces_r.w <= 0 do return false
	for r, k in spaces_item_rects(sg) do if r.w > 0 && rect_contains(r, x, y) {
		app.ctx_menu = Ctx_Menu_State{target_kind = .Space, target_idx = k, pos_x = x, pos_y = y}
		return true
	}
	return false
}

// What a space that is not open has to say: 1 = finished, 2 = needs you.
@(private = "file")
sp_calls :: proc(app: ^App_State) -> (out: [SPACES_MAX]u8) {
	for i in 0 ..< app.agent_count {
		lv := u8(0)
		#partial switch resolve_agent_status(&app.agents[i]) {
		case .Pending_Approval, .Awaiting_Input, .Plan_Ready, .Failed: lv = 2
		case .Completed: lv = 1
		}
		if lv == 0 || row_dup_hidden(&app.agents[i]) || sbg_closed_now(app, i) do continue
		k := spaces_of_agent(app, i)
		out[k] = max(out[k], lv)
	}
	return
}

// The platform image atlas resolves paths. Materialize the bundled mark once
// at startup and ask the atlas for its current coordinates on each draw.
@(private = "file")
g_space_mark_path: [4096]u8

@(private = "file")
sp_load_mark :: proc() {
	when ODIN_TEST do if len(g_test_data_dir) == 0 do return
	png :: #load("../../website/favicon-96.png", string)
	path := fmt.tprintf("%s/diri-mark-v1.png", diri_data_dir(context.temp_allocator))
	if len(path) >= len(g_space_mark_path) do return
	copy(g_space_mark_path[:], path)
	g_space_mark_path[len(path)] = 0
	if !os.exists(path) do _ = diri_atomic_write_file(cstring(&g_space_mark_path[0]), raw_data(png), i32(len(png)))
}

sp_mark :: proc(dl: ^Draw_List, k: int, cx, cy, al: f32, th: ^Theme, size := SPACES_MARK) -> Rect {
	m := Rect{cx - size * 0.5, cy - size * 0.5, size, size}
	color, icon := spaces_edit_look(k)
	if icon == SPACE_DIRI_ICON {
		uv: [4]f32
		if diri_os_image_slot(cstring(&g_space_mark_path[0]), nil, nil, &uv[0], &uv[1], &uv[2], &uv[3]) == 1 {
			edge := th.text
			edge[3] = (th.dark ? 0.18 : 0.08) * al
			draw_image_rect(dl, m, uv[0], uv[1], uv[2], uv[3], size * 0.22, edge, 0.5, al)
			return m
		}
		icon = 0 // letter while uploading
	}
	pc := PS_COLORS[color - 1]
	draw_rect(dl, m, rgba_hex(th.dark ? pc.dark : pc.light, al), size * 0.5)
	if icon > 0 {
		draw_ui_icon(dl, UI_Icon(PS_GLYPH_BASE + i32(icon) - 1), cx, cy, size * 0.66, Color{1, 1, 1, al})
		return m
	}
	pt := 9 * size / SPACES_MARK
	name := spaces_name(k)
	ln := min(1, len(name))
	for ln < len(name) && ln < 4 && (name[ln] & 0xC0) == 0x80 do ln += 1
	lw := measure_text(name[:ln], pt, .Semibold)
	draw_text_centered_y(dl, name[:ln], cx - lw * 0.5, m, pt, Color{1, 1, 1, al}, .Semibold)
	return m
}

spaces_draw :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, mx, my: f32, blocked: bool) {
	if sg.spaces_r.w <= 0 do return
	s := &g_spaces
	calls := sp_calls(app)
	wide := sp_wide(sg.spaces_r.w)
	tray := clamp(s.tray.value, 0, 1)
	for r, k in spaces_item_rects(sg) {
		if k >= g_spaces.n do break
		lv := sp_level(k)
		edited := spaces_edit_of() == k
		hov := !blocked && rect_contains(r, mx, my) || edited
		if hov && !skin_draw_hover_row(dl, r, r.h * 0.5, th) do draw_rect(dl, r, th.hover_fill, r.h * 0.5)
		cx, cy := r.x + SPACES_ITEM_W * 0.5 + 1, r.y + r.h * 0.5
		lit, nm := s.lit[k], sp_name_level(k, wide)
		sp_light(dl, r, lit, th)
		m := sp_mark(dl, k, cx, cy, 0.5 + 0.5 * max(lv, hov ? 0.7 : 0, lit, wide ? 0.6 * tray : 0), th, SPACES_MARK * (1 + 0.2 * lit))
		name := spaces_name(k)
		if calls[k] > 0 && lv < 0.99 {
			c := calls[k] == 2 ? th.status_waiting : th.status_active
			c[3] *= 1 - lv
			draw_rect(dl, Rect{m.x + m.w - 4, m.y - 2, 7, 7}, c, 3.5)
		}
		if nm > 0.01 {
			old := clip_push(dl, r)
			// Uncovered as its place opens; cut short only when there is no room for all of it.
			room := sg.spaces_r.w - (f32(s.n) + tray) * SPACES_ITEM_W
			draw_text_ellipsized(dl, name, r.x + SPACES_ITEM_W + SPACES_GAP, r, max(0, min(room, measure_text(name, SPACES_PT, .Medium) + 1)), SPACES_PT, dim(max(lv, lit) > 0.5 ? th.text : th.text_secondary, nm), .Medium)
			dl.clip = old
		}
		tip(r, lv < 0.5 ? name : SPACES_STRINGS[app.locale][.Edit], lv < 0.5 ? keys_symbols(sp_key(k)) : "", 970 + k, blocked || edited || tray > 0 || s.fly_to > 0 || spaces_moving())
	}
	if tray > 0.01 && spaces_can_new(app, app.sb_drag.kind == .Group ? app.sb_drag.src_idx : -1) {
		r, lit := spaces_new_rect(sg), s.lit[SPACES_MAX]
		word := SPACES_STRINGS[app.locale][.New_Word]
		w := measure_text(word, SPACES_PT, .Medium)
		named := s.n == 0 || sp_wide(sg.spaces_r.w, w + SPACES_NAME_PAD)
		old := clip_push(dl, sg.spaces_r)
		sp_light(dl, Rect{r.x, r.y, named ? SPACES_ITEM_W + w + SPACES_NAME_PAD : SPACES_ITEM_W, r.h}, lit, th)
		col := dim(lit > 0.5 ? th.text : th.text_secondary, clamp(tray * 2 - 1, 0, 1)) // once the cost is out of the way
		draw_plus_icon(dl, r.x + SPACES_ITEM_W * 0.5 + 1, r.y + r.h * 0.5, col, 3.8 * (1 + 0.2 * lit))
		if named do draw_text_ellipsized(dl, word, r.x + SPACES_ITEM_W + SPACES_GAP, r, max(0, r.w - SPACES_ITEM_W), SPACES_PT, col, .Medium)
		dl.clip = old
	}
}

@(private = "file")
sp_light :: proc(dl: ^Draw_List, r: Rect, lit: f32, th: ^Theme) {
	if lit <= 0.01 || skin_draw_hover_row(dl, r, r.h * 0.5, th, lit) do return
	fill := th.active_fill
	fill[3] *= lit
	draw_rect(dl, r, fill, r.h * 0.5)
}

// ── From the phone ──────────────────────────────────────────────────────────

Space_Look :: struct {
	theme: u8,
	skin:  Skin_Id,
	id:    string, // a theme the person made, or a skin's plugin
}

// "theme:nord", "made:<id>", "skin:blades-05", "plugin:<id>"; "" = the app's.
space_look_parse :: proc(look: string) -> (out: Space_Look, ok: bool) {
	if len(look) == 0 do return {}, true
	colon := strings.index_byte(look, ':')
	if colon < 0 do return
	kind, id := look[:colon], look[colon + 1:]
	switch kind {
	case "theme":
		for key, p in SPACE_THEMES do if key == id do return {theme = 1 + u8(p)}, true
	case "made":
		if len(id) > 0 && len(id) <= len(Space{}.theme_id) do return {theme = SPACE_THEME_MADE, id = id}, true
	case "skin":
		if sk, known := skin_parse_name(id); known do return {theme = SPACE_THEME_SKIN, skin = sk}, true
	case "plugin":
		if len(id) > 0 && len(id) <= len(Space{}.skin_id) do return {theme = SPACE_THEME_SKIN, skin = .Plugin, id = id}, true
	}
	return
}

space_look_theme_id :: proc(p: Theme_Preset) -> string {return fmt.tprintf("theme:%s", SPACE_THEMES[p])}
space_look_skin_id :: proc(id: Skin_Id) -> string {return fmt.tprintf("skin:%s", sp_skin_key(id))}

// One change to the spaces, as phone_spaces.odin checked and wrote it. True when it did something.
@(private = "file")
sp_change :: proc(o: json.Object, keys, labels: []string) -> bool {
	s := &g_spaces
	k := -1
	if id := json_obj_str(o, "id"); len(id) > 0 do for i in 0 ..< s.n do if string(s.list[i].id[:]) == id do k = i
	at := -1
	if p := json_obj_str(o, "project"); len(p) > 0 do for key, i in keys do if strings.trim_right(key, "/") == p do at = i
	switch json_obj_str(o, "do") {
	case "edit":
		if k < 0 do return false
		sp := &s.list[k]
		if name := strings.trim_space(json_obj_str(o, "name")); len(name) > 0 do sp_rename(k, name)
		if c := project_style_color_id(json_obj_str(o, "color")); c > 0 do sp.color = c
		if v, has := o["icon"].(json.String); has do sp.icon = space_icon_id(v)
		if v, has := o["look"].(json.String); has do if look, ok := space_look_parse(v); ok {
			sp.theme, sp.theme_id_n, sp.skin, sp.skin_id_n = look.theme, 0, look.skin, 0
			if look.theme == SPACE_THEME_MADE do sp_put(sp.theme_id[:], &sp.theme_id_n, look.id)
			else do sp_put(sp.skin_id[:], &sp.skin_id_n, look.id)
		}
	case "place":
		to := json_obj_int(o, "to", -1)
		if k < 0 || to < 0 || to >= s.n do return false
		for i := k; i != to; i += to > i ? 1 : -1 do sp_swap(i, i + (to > i ? 1 : -1))
	case "merge":
		if k < 0 do return false
		sp_drop(k, sp_beside(k))
	case "move":
		if k < 0 || at < 0 do return false
		sp_set(keys[at], k)
	case "new":
		if at < 0 do return false
		to := sp_make(keys, labels, at)
		if to < 0 do return false
		if id := json_obj_str(o, "new_id"); space_id_valid(id) && space_chat_index(id) < 0 && !os.exists(space_chat_path(id)) do copy(s.list[to].id[:], id)
	case:
		return false
	}
	return true
}

// In the running app: now, or when the list is still.
spaces_ask :: proc(app: ^App_State, line: string) {
	context.allocator = runtime.heap_allocator()
	append(&g_spaces.asked, strings.clone(line))
	if !spaces_moving() do sp_asked(app)
	diri_os_request_render()
}

@(private = "file")
sp_asked :: proc(app: ^App_State) {
	s := &g_spaces
	lines := s.asked
	s.asked = {}
	defer delete(lines)
	for line in lines {
		defer delete(line, runtime.heap_allocator())
		v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if err != nil do continue
		o, _ := v.(json.Object)
		first := s.n == 0
		keys, labels := sp_projects(app)
		if !sp_change(o, keys, labels) do continue
		if json_obj_str(o, "do") == "new" do space_chats_init()
		if first && s.n > 0 do sp_leave_open(app, 0)
		s.cull = true
		sp_stay(app)
	}
}

// With the app closed: what spaces.json says after the change, "" when it can't be made.
spaces_change_text :: proc(data: []u8, o: json.Object, keys, labels: []string) -> string {
	if len(data) > 0 do spaces_parse(data)
	defer spaces_reset()
	if !sp_change(o, keys, labels) do return ""
	if json_obj_str(o, "do") == "new" do space_chats_init()
	for k := g_spaces.n - 1; k > 0; k -= 1 {
		used := false
		for key in keys do used ||= sp_of_key(key) == k
		if !used do sp_drop(k, 0)
	}
	return spaces_json()
}

// ── The file ────────────────────────────────────────────────────────────────

@(private = "file")
sp_path :: proc() -> string {
	return fmt.tprintf("%s/spaces.json", diri_data_dir(context.temp_allocator))
}

@(private = "file", rodata)
SPACE_THEMES := [Theme_Preset]string{
	.Neutral = "neutral", .Rose_Pine = "rose-pine", .Catppuccin = "catppuccin", .Tokyo_Night = "tokyo-night", .Nord = "nord", .Gruvbox = "gruvbox",
}

// "blades-05", which skin_parse_name reads.
@(private = "file")
sp_skin_key :: proc(id: Skin_Id) -> string {
	key, _ := strings.replace_all(strings.to_lower(skin_name(id), context.temp_allocator), " ", "-", context.temp_allocator)
	return key
}

spaces_json :: proc(allocator := context.temp_allocator) -> string {
	s := &g_spaces
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, `{{"version":1,"open":%d`, s.cur)
	if s.n == 0 {
		sp_ensure_first()
		fmt.sbprintf(&b, `,"implicit_id":"%s","implicit_space":`, space_chat_id(0))
		sp_write_implicit(&b, &s.list[0])
	}
	strings.write_string(&b, `,"spaces":[`)
	for k in 0 ..< s.n {
		sp := &s.list[k]
		if k > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","name":`, string(sp.id[:]))
		json_write_str(&b, spaces_name(k))
		if sp.owner_n > 0 {
			strings.write_string(&b, `,"owner":`)
			json_write_str(&b, string(sp.owner[:sp.owner_n]))
		}
		if sp.last_n > 0 {
			strings.write_string(&b, `,"last":`)
			json_write_str(&b, string(sp.last[:sp.last_n]))
		}
		sp_write_mark(&b, sp)
		if sp.theme == SPACE_THEME_MADE {
			strings.write_string(&b, `,"theme_id":`)
			json_write_str(&b, string(sp.theme_id[:sp.theme_id_n]))
		} else if sp.theme == SPACE_THEME_SKIN {
			strings.write_string(&b, sp.skin == .Plugin ? `,"skin_plugin":` : `,"skin":`)
			json_write_str(&b, sp.skin == .Plugin ? string(sp.skin_id[:sp.skin_id_n]) : sp_skin_key(sp.skin))
		} else if sp.theme > 0 {
			strings.write_string(&b, `,"theme":`)
			json_write_str(&b, SPACE_THEMES[Theme_Preset(sp.theme - 1)])
		}
		strings.write_string(&b, `,"projects":[`)
		keys := make([dynamic]string, context.temp_allocator)
		for key, v in s.of do if int(v) == k do append(&keys, key)
		slice.sort(keys[:])
		for key, i in keys {
			if i > 0 do strings.write_byte(&b, ',')
			json_write_str(&b, key)
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}\n")
	return strings.to_string(b)
}

// A single space still owns its identity. Keep the old empty array and
// implicit_id for readers that do not know about implicit_space.
SPACE_DIRI_ICON :: u8(255)

space_icon_id :: proc(key: string) -> u8 {
	return key == "diri" ? SPACE_DIRI_ICON : project_style_glyph_id(key)
}

@(private = "file")
sp_write_mark :: proc(b: ^strings.Builder, sp: ^Space) {
	strings.write_string(b, `,"color":`)
	json_write_str(b, PS_COLORS[max(sp.color, 1) - 1].name)
	if sp.icon > 0 {
		strings.write_string(b, `,"icon":`)
		json_write_str(b, sp.icon == SPACE_DIRI_ICON ? "diri" : PS_GLYPHS[sp.icon - 1])
	}
}

sp_write_implicit :: proc(b: ^strings.Builder, sp: ^Space) {
	fmt.sbprintf(b, `{{"id":"%s","name":`, string(sp.id[:]))
	json_write_str(b, string(sp.name[:sp.name_n]))
	sp_write_mark(b, sp)
	strings.write_string(b, `,"projects":[]}`)
}

// Shared by the GUI and the phone gateway. An explicit name (including
// "Personal" or "Diri") never selects an icon. Only a fresh identity does.
sp_implicit :: proc(sp: ^Space, root: json.Object, list: json.Array) {
	o, _ := root["implicit_space"].(json.Object)
	id := json_obj_str(root, "implicit_id", SPACE_PERSONAL)
	if len(list) == 1 {
		o, _ = list[0].(json.Object)
		id = json_obj_str(o, "id", id)
	}
	if !space_id_valid(id) do id = SPACE_PERSONAL
	sp^ = {color = project_style_color_id(json_obj_str(o, "color")), icon = space_icon_id(json_obj_str(o, "icon"))}
	if sp.color == 0 do sp.color = u8(1 + SPACES_COLORS[0])
	copy(sp.id[:], id)
	name := json_obj_str(o, "name")
	if len(name) == 0 {
		// An older merge could leave only a non-default id. Keep its old
		// fallback rather than rebranding a user-created space.
		name = id == SPACE_PERSONAL ? "Diri" : "Personal"
		if id == SPACE_PERSONAL && !("icon" in o) do sp.icon = SPACE_DIRI_ICON
	}
	sp_put(sp.name[:], &sp.name_n, name)
}

@(private = "file")
sp_ensure_first :: proc() {
	if g_spaces.n == 0 && g_spaces.list[0].id[0] == 0 do sp_implicit(&g_spaces.list[0], nil, nil)
}

spaces_reset :: proc() {
	s := &g_spaces
	for key in s.of do delete(key, runtime.heap_allocator())
	delete(s.of)
	delete(s.snap)
	delete(s.row_home)
	for line in s.asked do delete(line, runtime.heap_allocator())
	delete(s.asked)
	s^ = {}
	sp_implicit(&s.list[0], nil, nil)
	spaces_pane_reset()
}

spaces_parse :: proc(data: []u8) {
	spaces_reset()
	s := &g_spaces
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return
	o, ok := v.(json.Object)
	if !ok do return
	list, lok := o["spaces"].(json.Array)
	if !lok || len(list) < 2 {
		sp_implicit(&s.list[0], o, list)
		return
	}
	for item in list {
		so, sok := item.(json.Object)
		if !sok || s.n >= SPACES_MAX do continue
		sp := &s.list[s.n]
		name, _ := so["name"].(json.String)
		if len(name) == 0 do continue
		sp^ = {}
		id := json_obj_str(so, "id")
		unique := space_id_valid(id)
		for &prev in s.list[:s.n] do if string(prev.id[:]) == id do unique = false
		if unique do copy(sp.id[:], id)
		else do sp.id, s.unsaved = sp_new_id(), true
		sp_put(sp.name[:], &sp.name_n, name)
		if own, has := so["owner"].(json.String); has do sp_put(sp.owner[:], &sp.owner_n, own)
		if last, has := so["last"].(json.String); has do sp_put(sp.last[:], &sp.last_n, last)
		sp.color = project_style_color_id(json_obj_str(so, "color"))
		if sp.color == 0 do sp.color = sp_free_color(s.n)
		sp.icon = space_icon_id(json_obj_str(so, "icon"))
		if name := json_obj_str(so, "theme"); len(name) > 0 do for id, p in SPACE_THEMES do if id == name do sp.theme = 1 + u8(p)
		if id := json_obj_str(so, "theme_id"); len(id) > 0 && len(id) <= len(sp.theme_id) {
			sp.theme = SPACE_THEME_MADE
			sp_put(sp.theme_id[:], &sp.theme_id_n, id)
		}
		if id, is := skin_parse_name(json_obj_str(so, "skin")); is do sp.theme, sp.skin = SPACE_THEME_SKIN, id
		if id := json_obj_str(so, "skin_plugin"); len(id) > 0 && len(id) <= len(sp.skin_id) {
			sp.theme, sp.skin = SPACE_THEME_SKIN, .Plugin
			sp_put(sp.skin_id[:], &sp.skin_id_n, id)
		}
		if ps, has := so["projects"].(json.Array); has do for p in ps do if key, is := p.(json.String); is && len(key) > 0 do sp_set(key, s.n)
		s.n += 1
	}
	if s.n < 2 {
		spaces_reset()
		return
	}
	#partial switch n in o["open"] {
	case json.Integer: s.cur = clamp(int(n), 0, s.n - 1)
	case json.Float: s.cur = clamp(int(n), 0, s.n - 1)
	}
	s.shown, s.base = s.cur, s.cur
}

spaces_load :: proc() {
	sp_ensure_first()
	defer sp_load_mark()
	defer space_chats_init()
	path := sp_path()
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > 1 << 20 do return
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr == nil do spaces_parse(data)
	if g_spaces.unsaved do spaces_save()
}

spaces_save :: proc() {
	when ODIN_TEST do return
	s := &g_spaces
	if s.writing {
		s.write_again = true
		return
	}
	s.writing = true
	context.allocator = runtime.heap_allocator()
	body := new(string)
	body^ = strings.clone(spaces_json())
	diri_os_dispatch_async_bg(sp_write_work, sp_write_done, body)
}

@(private = "file")
sp_write_work :: proc "c" (ud: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	body := (^string)(ud)
	diri_posix_mkdir_0700(strings.clone_to_cstring(diri_data_dir(context.temp_allocator), context.temp_allocator))
	_ = diri_atomic_write_file(strings.clone_to_cstring(sp_path(), context.temp_allocator), raw_data(body^), i32(len(body^)))
}

@(private = "file")
sp_write_done :: proc "c" (ud: rawptr) {
	context = runtime.default_context()
	body := (^string)(ud)
	delete(body^, runtime.heap_allocator())
	free(body, runtime.heap_allocator())
	g_spaces.writing = false
	if g_spaces.write_again {
		g_spaces.write_again = false
		spaces_save()
	}
}
