package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// ── Unified Surface & Agent Launcher System (Dia-Style Launchpad + '+' Picker) ─
// Auto-detects installed TUI CLIs on PATH, remembers MRU launcher order in
// ~/.diri-odin/launchers.mru, and scales cleanly across GUI Chat, TUI Agents,
// Terminal, Notes, Browser, and Files without cluttering the sidebar.

Launcher_Kind :: enum {
	Gui_Chat,
	Tui_Agent,
	Terminal,
	Notes,
	Browser,
	Phone,
	Files,
	More_Agents,
}

Launcher_Item :: struct {
	kind:      Launcher_Kind,
	tui_agent: Tui_Agent_Kind,
	id:        string,
	label:     string,
	installed: bool,
	soon:      bool,
	mru_rank:  int, // 0 = most recent, 999 = never used
}

MAX_MRU_LAUNCHERS :: 12
MAX_PICKER_ITEMS  :: 16

Launcher_Registry :: struct {
	scanned:       bool,
	tui_installed: [Tui_Agent_Kind]bool,
	mru_ids:       [MAX_MRU_LAUNCHERS][32]u8,
	mru_lens:      [MAX_MRU_LAUNCHERS]int,
	mru_count:     int,
}

Tui_Cli_Spec :: struct {
	agent: Tui_Agent_Kind,
	id:    string,
	label: string,
	bin1:  string,
	bin2:  string,
}

TUI_CLI_SPECS := [7]Tui_Cli_Spec{
	{.Claude, "tui:claude", "Claude Code", "claude", ""},
	{.Codex, "tui:codex", "Codex", "codex", ""},
	{.Pi, "tui:pi", "Pi", "pi", ""},
	{.Gemini, "tui:gemini", "Gemini", "gemini", "agy"},
	{.OpenCode, "tui:opencode", "OpenCode", "opencode", ""},
	{.Cursor, "tui:cursor", "Grok Build", "grok", "cursor-agent"},
	{.Amp, "tui:amp", "Amp", "amp", ""},
}

launcher_mru_path :: proc(allocator := context.temp_allocator) -> string {
	home := os.get_env("HOME", allocator)
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/.diri-odin/launchers.mru", home, allocator = allocator)
}

launcher_bin_exists_cached :: proc(bin: string, std_dirs: []string, path_env: string) -> bool {
	if len(bin) == 0 do return false
	for d in std_dirs {
		if len(bin_in_dir(d, bin)) > 0 do return true
	}
	rem := path_env
	if len(rem) > 0 {
		for dir in strings.split_iterator(&rem, PATH_SEP) {
			if len(bin_in_dir(dir, bin)) > 0 do return true
		}
	}
	return false
}

launcher_bin_exists :: proc(bin: string) -> bool {
	if len(bin) == 0 do return false
	home := os.get_env("HOME", context.temp_allocator)
	std_dirs := [6]string{
		"/opt/homebrew/bin",
		"/usr/local/bin",
		"/usr/bin",
		fmt.tprintf("%s/.local/bin", home),
		fmt.tprintf("%s/.bun/bin", home),
		fmt.tprintf("%s/.cargo/bin", home),
	}
	path_env := os.get_env("PATH", context.temp_allocator)
	return launcher_bin_exists_cached(bin, std_dirs[:], path_env)
}

launchers_load_mru :: proc(reg: ^Launcher_Registry) {
	path := launcher_mru_path(context.temp_allocator)
	if len(path) == 0 || !os.exists(path) do return
	raw, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	reg.mru_count = 0
	s := string(raw)
	for line in strings.split_lines_iterator(&s) {
		t := strings.trim_space(line)
		if len(t) == 0 || reg.mru_count >= MAX_MRU_LAUNCHERS do continue
		n := min(len(t), len(reg.mru_ids[reg.mru_count]))
		copy(reg.mru_ids[reg.mru_count][:n], t[:n])
		reg.mru_lens[reg.mru_count] = n
		reg.mru_count += 1
	}
}

launchers_save_mru :: proc(reg: ^Launcher_Registry) {
	path := launcher_mru_path(context.temp_allocator)
	if len(path) == 0 do return
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	for i in 0 ..< reg.mru_count {
		if reg.mru_lens[i] > 0 {
			strings.write_string(&sb, string(reg.mru_ids[i][:reg.mru_lens[i]]))
			strings.write_byte(&sb, '\n')
		}
	}
	_ = os.write_entire_file(path, transmute([]u8)strings.to_string(sb))
}

launchers_detect_binaries :: proc(out_installed: ^[Tui_Agent_Kind]bool) {
	home := os.get_env("HOME", context.temp_allocator)
	std_dirs := [6]string{
		"/opt/homebrew/bin",
		"/usr/local/bin",
		"/usr/bin",
		fmt.tprintf("%s/.local/bin", home),
		fmt.tprintf("%s/.bun/bin", home),
		fmt.tprintf("%s/.cargo/bin", home),
	}
	path_env := os.get_env("PATH", context.temp_allocator)
	for sp in TUI_CLI_SPECS {
		inst := launcher_bin_exists_cached(sp.bin1, std_dirs[:], path_env) ||
			(len(sp.bin2) > 0 && launcher_bin_exists_cached(sp.bin2, std_dirs[:], path_env))
		out_installed[sp.agent] = inst
	}
}

launchers_detect_and_init :: proc(reg: ^Launcher_Registry) {
	if reg.scanned do return
	reg.scanned = true
	launchers_detect_binaries(&reg.tui_installed)
	launchers_load_mru(reg)
}

launcher_mru_rank :: proc(reg: ^Launcher_Registry, id: string) -> int {
	for i in 0 ..< reg.mru_count {
		if string(reg.mru_ids[i][:reg.mru_lens[i]]) == id do return i
	}
	return 999
}

launchers_record_use :: proc(reg: ^Launcher_Registry, id: string, persist: bool = true) {
	if len(id) == 0 do return
	// Shift existing entries down, removing duplicate of `id`
	existing := -1
	for i in 0 ..< reg.mru_count {
		if string(reg.mru_ids[i][:reg.mru_lens[i]]) == id {
			existing = i
			break
		}
	}
	if existing == 0 do return
	if existing > 0 {
		for i := existing; i > 0; i -= 1 {
			reg.mru_ids[i] = reg.mru_ids[i - 1]
			reg.mru_lens[i] = reg.mru_lens[i - 1]
		}
	} else {
		new_cnt := min(reg.mru_count + 1, MAX_MRU_LAUNCHERS)
		for i := new_cnt - 1; i > 0; i -= 1 {
			reg.mru_ids[i] = reg.mru_ids[i - 1]
			reg.mru_lens[i] = reg.mru_lens[i - 1]
		}
		reg.mru_count = new_cnt
	}
	n := min(len(id), len(reg.mru_ids[0]))
	copy(reg.mru_ids[0][:n], id[:n])
	reg.mru_lens[0] = n
	if persist do launchers_save_mru(reg)
}

launcher_sort_by_mru :: proc(items: []Launcher_Item) {
	// Insertion sort preserves catalog order for equal ranks (stable!)
	for i := 1; i < len(items); i += 1 {
		key := items[i]
		j := i - 1
		for j >= 0 && items[j].mru_rank > key.mru_rank {
			items[j + 1] = items[j]
			j -= 1
		}
		items[j + 1] = key
	}
}

launchers_build_tui_lists :: proc(
	reg: ^Launcher_Registry,
	installed_out: ^[8]Launcher_Item,
	more_out: ^[8]Launcher_Item,
) -> (installed_cnt: int, more_cnt: int) {
	for sp in TUI_CLI_SPECS {
		it := Launcher_Item{
			kind      = .Tui_Agent,
			tui_agent = sp.agent,
			id        = sp.id,
			label     = sp.label,
			installed = reg.tui_installed[sp.agent],
			mru_rank  = launcher_mru_rank(reg, sp.id),
		}
		if it.installed {
			if installed_cnt < len(installed_out) {
				installed_out[installed_cnt] = it
				installed_cnt += 1
			}
		} else {
			if more_cnt < len(more_out) {
				more_out[more_cnt] = it
				more_cnt += 1
			}
		}
	}
	launcher_sort_by_mru(installed_out[:installed_cnt])
	launcher_sort_by_mru(more_out[:more_cnt])
	return
}

// Build project '+' quick picker popover items: New Chat -> installed TUI agents (MRU) -> Terminal -> Notes/Browser/Files!
launchers_build_project_picker :: proc(
	reg: ^Launcher_Registry,
	loc: Locale,
	out: ^[MAX_PICKER_ITEMS]Launcher_Item,
) -> int {
	n := 0
	out[n] = Launcher_Item{kind = .Gui_Chat, id = "gui:chat", label = tr(loc, .Launch_Chat), installed = true}
	n += 1

	inst: [8]Launcher_Item
	more: [8]Launcher_Item
	inst_n, _ := launchers_build_tui_lists(reg, &inst, &more)
	for i in 0 ..< min(inst_n, 5) {
		if n < len(out) {
			out[n] = inst[i]
			n += 1
		}
	}

	tools := [5]Launcher_Item{
		{kind = .Terminal, id = "tool:terminal", label = tr(loc, .Terminal_Row), installed = true},
		{kind = .Notes, id = "tool:notes", label = tr(loc, .Launch_Notes), installed = true, soon = false},
		{kind = .Browser, id = "tool:browser", label = tr(loc, .Launch_Browser), installed = true, soon = false},
		{kind = .Phone, id = "tool:phone", label = tr(loc, .Launch_Phone), installed = true, soon = false},
		{kind = .Files, id = "tool:files", label = tr(loc, .Launch_Files), installed = true, soon = true},
	}
	for t in tools {
		if t.kind == .Browser && !HAS_BROWSER do continue
		if t.kind == .Phone && !HAS_PHONE_PANE do continue
		if n < len(out) {
			out[n] = t
			n += 1
		}
	}
	return n
}

// ── Launchpad Visual Layout & Rendering (Dia-style Centered Pill Rows) ───────

Launchpad_Chip :: struct {
	item: Launcher_Item,
	r:    Rect,
}

Launchpad_Geom :: struct {
	project_pill_r:  Rect,
	checkout_pill_r: Rect,
	has_checkout:    bool,
	row1:            [8]Launchpad_Chip,
	row1_count:     int,
	row2:           [5]Launchpad_Chip,
	row2_count:     int,
	more_items:     [8]Launcher_Item,
	more_count:     int,
	more_btn_r:     Rect,
	hint_y:         f32,
	machine_pill_r: Rect, // remote_ui.odin: this Mac or a host (only once a host is added)
}

measure_launcher_chip_w :: proc(item: Launcher_Item, loc: Locale) -> f32 {
	tw := measure_text(item.label, 12.5, .Regular)
	w := 32.0 + tw + 14.0
	if item.soon {
		w += measure_text(tr(loc, .Launch_Soon), 10.0, .Regular) + 12.0
	}
	return w
}

layout_centered_chip_row :: proc(chips: []Launchpad_Chip, col_x, col_w, y, h, gap: f32, loc: Locale) {
	if len(chips) == 0 do return
	total: f32 = 0
	ws: [8]f32
	for i in 0 ..< len(chips) {
		ws[i] = measure_launcher_chip_w(chips[i].item, loc)
		total += ws[i]
		if i > 0 do total += gap
	}
	// If row overflows col_w, shrink gracefully
	scale := (total > col_w && total > 1.0) ? (col_w / total) : f32(1.0)
	cur_x := col_x + (col_w - total * scale) * 0.5
	for i in 0 ..< len(chips) {
		cw := ws[i] * scale
		chips[i].r = Rect{cur_x, y, cw, h}
		cur_x += cw + gap * scale
	}
}

compute_launchpad_geom :: proc(
	app: ^App_State,
	col_x, col_w, home_top_y, comp_bottom_y: f32,
) -> Launchpad_Geom {
	lg: Launchpad_Geom

	// Project context pill + Starting Checkout pill centered cleanly above headline!
	grp_lbl := tr(app.locale, .No_Project)
	grp_path := ""
	if app.new_chat_group >= 0 && app.new_chat_group < app.group_count {
		grp_lbl = group_label(&app.groups[app.new_chat_group], app.locale)
		if app.groups[app.new_chat_group].path_len > 0 {
			grp_path = string(app.groups[app.new_chat_group].path_buf[:app.groups[app.new_chat_group].path_len])
		}
	}
	checkout_sync_for_path(&app.checkout, grp_path)
	pw := min(col_w * 0.50, measure_text(grp_lbl, 11.5, .Regular) + 46.0)
	pill_y := home_top_y - 34.0
	if app.checkout.is_git_repo && app.new_chat_group >= 0 && ckm_host() < 0 { // a host has its own checkout
		cbuf: [96]u8
		clbl := checkout_pill_label(&app.checkout, app.locale, cbuf[:])
		cw := min(col_w * 0.44, measure_text(clbl, 11.5, .Regular) + 48.0) // text inset 23 + chevron 22 + rounding
		gap_p: f32 = 8.0
		tot_w := pw + gap_p + cw
		sx := col_x + (col_w - tot_w) * 0.5
		lg.project_pill_r = Rect{sx, pill_y, pw, 24.0}
		lg.checkout_pill_r = Rect{sx + pw + gap_p, pill_y, cw, 24.0}
		lg.has_checkout = true
	} else {
		lg.project_pill_r = Rect{col_x + (col_w - pw) * 0.5, pill_y, pw, 24.0}
		lg.has_checkout = false
	}
	remote_machine_chip_layout(app, &lg, col_x, col_w) // remote_ui.odin

	// Row 1: Installed TUI agents (MRU-ordered) + optional "More" pill for uninstalled CLIs
	inst: [8]Launcher_Item
	inst_n, more_n := launchers_build_tui_lists(&app.launchers, &inst, &lg.more_items)
	lg.more_count = more_n

	max_show := min(inst_n, 5)
	for i in 0 ..< max_show {
		lg.row1[lg.row1_count] = Launchpad_Chip{item = inst[i]}
		lg.row1_count += 1
	}
	if more_n > 0 && lg.row1_count < len(lg.row1) {
		lg.row1[lg.row1_count] = Launchpad_Chip{
			item = Launcher_Item{kind = .More_Agents, id = "more", label = tr(app.locale, .Launch_More), installed = true},
		}
		lg.row1_count += 1
	}

	// Row 2: Workspace tools (Terminal + Notes + Browser + Phone + Files)
	tools := [5]Launcher_Item{
		{kind = .Terminal, id = "tool:terminal", label = tr(app.locale, .Terminal_Row), installed = true},
		{kind = .Notes, id = "tool:notes", label = tr(app.locale, .Launch_Notes), installed = true, soon = false},
		{kind = .Browser, id = "tool:browser", label = tr(app.locale, .Launch_Browser), installed = true, soon = false},
		{kind = .Phone, id = "tool:phone", label = tr(app.locale, .Launch_Phone), installed = true, soon = false},
		{kind = .Files, id = "tool:files", label = tr(app.locale, .Launch_Files), installed = true, soon = true},
	}
	for t in tools {
		if t.kind == .Browser && !HAS_BROWSER do continue
		if t.kind == .Phone && !HAS_PHONE_PANE do continue
		lg.row2[lg.row2_count] = Launchpad_Chip{item = t}
		lg.row2_count += 1
	}

	chip_h: f32 = 32.0
	gap: f32 = 8.0
	y := comp_bottom_y + 18.0
	if lg.row1_count > 0 {
		layout_centered_chip_row(lg.row1[:lg.row1_count], col_x, col_w, y, chip_h, gap, app.locale)
		if more_n > 0 {
			lg.more_btn_r = lg.row1[lg.row1_count - 1].r
		}
		y += chip_h + 10.0
	}
	layout_centered_chip_row(lg.row2[:lg.row2_count], col_x, col_w, y, chip_h, gap, app.locale)
	lg.hint_y = y + chip_h + 14.0
	return lg
}

draw_launcher_item_icon :: proc(dl: ^Draw_List, item: Launcher_Item, cx, cy: f32, color: Color, th: ^Theme, sz: f32 = 13.5) {
	switch item.kind {
	case .Gui_Chat:
		draw_chat_icon(dl, cx, cy, color, sz)
	case .Tui_Agent:
		lid := tui_agent_logo_id(item.tui_agent)
		if lid != .None {
			draw_agent_logo(dl, lid, cx, cy, sz - 0.5, agent_logo_tint(lid, th))
		} else {
			draw_terminal_icon(dl, cx, cy, color, sz)
		}
	case .Terminal:
		draw_terminal_icon(dl, cx, cy, color, sz)
	case .Notes:
		draw_notes_icon(dl, cx, cy, color, sz)
	case .Browser:
		draw_browser_icon(dl, cx, cy, color, sz)
	case .Phone:
		draw_phone_pane_icon(dl, cx, cy, color, sz)
	case .Files:
		draw_files_icon(dl, cx, cy, color, sz)
	case .More_Agents:
		draw_more_icon(dl, cx, cy, color, sz)
	}
}

draw_launchpad_chip :: proc(
	dl: ^Draw_List,
	chip: Launchpad_Chip,
	hov: bool,
	loc: Locale,
	th: ^Theme,
) {
	r := chip.r
	rad := r.h * 0.5
	is_soon := chip.item.soon

	fill := Color{0, 0, 0, 0}
	if hov && !is_soon {
		fill = th.hover_fill
	}
	bdr := (hov && !is_soon) ? th.border_strong : th.border
	if is_soon {
		bdr[3] *= 0.62
	}
	draw_rect(dl, r, fill, rad, bdr, 1.0)

	ic := is_soon ? th.text_muted : (hov ? th.text : th.text_secondary)
	if is_soon do ic[3] *= 0.72
	draw_launcher_item_icon(dl, chip.item, r.x + 17.0, r.y + r.h * 0.5, ic, th, 13.0)

	tx := r.x + 29.0
	tcol := is_soon ? th.text_muted : (hov ? th.text : th.text_secondary)
	if is_soon {
		tcol[3] *= 0.78
		soon_lbl := tr(loc, .Launch_Soon)
		sw := measure_text(soon_lbl, 10.0, .Regular)
		draw_text_ellipsized(dl, chip.item.label, tx, r, max(16.0, r.w - 38.0 - sw), 12.5, tcol, .Regular)
		scol := th.text_muted; scol[3] *= 0.65
		draw_text_right(dl, soon_lbl, r, 11.0, 10.0, scol, .Regular)
	} else {
		draw_text_ellipsized(dl, chip.item.label, tx, r, max(16.0, r.w - 38.0), 12.5, tcol, .Regular)
	}
}

Project_Target_Kind :: enum {
	No_Project,
	Existing_Group,
	Discovered_Repo,
	Choose_Folder,
}

Project_Target_Entry :: struct {
	kind:      Project_Target_Kind,
	group_idx: int,
	label:     string,
	path:      string,
}

MAX_PROJECT_TARGETS :: MAX_GROUPS + 6 // every project, "No project", four found repositories, "Choose folder..."

build_project_target_entries :: proc(app: ^App_State, out: ^[MAX_PROJECT_TARGETS]Project_Target_Entry) -> int {
	n := 0
	// First option: "No project" (send messages or launch agents/terminals without binding to a project!)
	out[n] = Project_Target_Entry{
		kind      = .No_Project,
		group_idx = -1,
		label     = tr(app.locale, .No_Project),
	}
	n += 1
	for gi in 0 ..< app.group_count {
		if n >= len(out) - 1 do break
		p := (app.groups[gi].path_len > 0) ? string(app.groups[gi].path_buf[:app.groups[gi].path_len]) : ""
		out[n] = Project_Target_Entry{
			kind      = .Existing_Group,
			group_idx = gi,
			label     = group_label(&app.groups[gi], app.locale),
			path      = p,
		}
		n += 1
	}
	// Surface up to 4 discovered local git repos not yet in the sidebar for 1-click targeting!
	added_disc := 0
	if app.onboarding.disc.scanned {
		for pi in 0 ..< app.onboarding.disc.project_count {
			if added_disc >= 4 || n >= len(out) - 1 do break
			dp := &app.onboarding.disc.projects[pi]
			dpath := project_path(dp)
			dname := project_name(dp)
			if len(dpath) == 0 || len(dname) == 0 do continue
			dup := false
			for gi in 0 ..< app.group_count {
				gp := (app.groups[gi].path_len > 0) ? string(app.groups[gi].path_buf[:app.groups[gi].path_len]) : ""
				if (len(gp) > 0 && gp == dpath) || group_label(&app.groups[gi], app.locale) == dname {
					dup = true
					break
				}
			}
			if dup do continue
			out[n] = Project_Target_Entry{
				kind      = .Discovered_Repo,
				group_idx = -1,
				label     = dname,
				path      = dpath,
			}
			n += 1
			added_disc += 1
		}
	}
	// Always offer native macOS folder picker at the bottom!
	if n < len(out) {
		out[n] = Project_Target_Entry{
			kind      = .Choose_Folder,
			group_idx = -1,
			label     = tr(app.locale, .Choose_Folder),
		}
		n += 1
	}
	return n
}

// ── Automated Launcher Detection & MRU Proofs ────────────────────────────────

@(test)
test_launcher_mru_ranking_and_installed_split :: proc(t: ^testing.T) {
	reg: Launcher_Registry
	reg.scanned = true
	reg.tui_installed[.Claude] = true
	reg.tui_installed[.Codex] = true
	reg.tui_installed[.OpenCode] = true

	// Record OpenCode then Codex -> MRU order must be [Codex, OpenCode, Claude]!
	launchers_record_use(&reg, "tui:opencode", persist = false)
	launchers_record_use(&reg, "tui:codex", persist = false)

	inst: [8]Launcher_Item
	more: [8]Launcher_Item
	ic, mc := launchers_build_tui_lists(&reg, &inst, &more)
	testing.expect_value(t, ic, 3)
	testing.expect_value(t, mc, 4)
	testing.expect_value(t, inst[0].tui_agent, Tui_Agent_Kind.Codex)
	testing.expect_value(t, inst[1].tui_agent, Tui_Agent_Kind.OpenCode)
	testing.expect_value(t, inst[2].tui_agent, Tui_Agent_Kind.Claude)

	// Project picker starts with New Chat, then MRU installed TUIs, then Terminal + workspace tools!
	picker: [MAX_PICKER_ITEMS]Launcher_Item
	pc := launchers_build_project_picker(&reg, .EN, &picker)
	testing.expect(t, pc >= (HAS_BROWSER ? 8 : 7), "picker includes chat + 3 installed TUIs + the workspace tools")
	testing.expect_value(t, picker[0].kind, Launcher_Kind.Gui_Chat)
	testing.expect_value(t, picker[1].tui_agent, Tui_Agent_Kind.Codex)
	testing.expect_value(t, picker[4].kind, Launcher_Kind.Terminal)
}
