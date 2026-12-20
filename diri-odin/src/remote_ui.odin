package diri

// Remote hosts, UI side:
//   * "Connect a host…" page in ⌘K (also from the sidebar filter menu): hosts already added with
//     their live state, then ~/.ssh/config Host entries and Tailscale peers, one click to add.
//     Typing a name that is not listed offers it directly.
//   * Machine chip on the new-session page (This Mac / <host>), shown once a host exists. TUI
//     agents and shells launched there start on that machine.
//   * Sidebar: a small server glyph on remote rows; the host name or state text appears only when
//     the link is not healthy (connecting, reconnecting, offline). Status stays the coloured dot.
//   * Sidebar filter menu: "This Mac" and each host after the projects.
//
// Strings live here (one table per locale) so this feature never collides with i18n.odin edits.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

Remote_Str :: enum {
	Connect_Host,
	Placeholder,
	Chip,
	This_Mac,
	Connecting,
	Reconnecting,
	Offline,
	Connected,
	Connect_To,
	New_Shell,
	Empty,
	Run_On,
	Remove,
	Connect,
	Not_On,       // %s = host
	Sessions_1,
	Sessions_N,   // %d
	Tip_On,       // %s = host
	Tip_Connecting,   // %s
	Tip_Reconnecting, // %s
	Tip_Offline,      // %s host, %s ssh error
	Tip_Offline_Bare, // %s host
	Keep_Running_1,   // %s host
	Keep_Running_N,   // %d, %s host
	// Settings › Hosts facts (remote_stats.odin)
	F_System,
	F_Cpu,
	F_Memory,
	F_Disk,
	F_Sessions,
	F_Agents,
	F_Accounts,
	Acc_Same_Mac,
	Acc_Host_Own,
	Acc_Host_Short,
	Latency,     // %s state, %d ms
	Last_Seen,   // %s state, %s ago
	Up,          // %s span
	Cores_Load,  // %d cores, %s load
	Cores,       // %d cores
	Mem_Used,    // %s used, %s total
	Mem_Total,   // %s total
	Disk_Free,   // %s free, %s total
	Running,     // %d
	Dur_Min,
	Dur_H,
	Dur_D1,
	Dur_D,
	Ago,
	Just_Now,
	Cant_Reach,    // host state after repeated failures
	Not_Connected, // lazy link with nothing to do
	// remote_wake.odin
	Waking,
	Tip_Waking, // %s
	Wake,
}

@(rodata)
REMOTE_STRINGS := [Locale][Remote_Str]string{
	.EN = {
		.Connect_Host = "Connect a host…",
		.Placeholder = "SSH host or Tailscale name",
		.Chip = "Hosts",
		.This_Mac = "This Mac",
		.Connecting = "Connecting…",
		.Reconnecting = "Reconnecting…",
		.Offline = "Offline",
		.Connected = "Connected",
		.Connect_To = "Connect to",
		.New_Shell = "New shell",
		.Empty = "No hosts in your SSH config",
		.Run_On = "Run on",
		.Remove = "Remove",
		.Connect = "Connect",
		.Not_On = "Not on %s",
		.Sessions_1 = "1 session",
		.Sessions_N = "%d sessions",
		.Tip_On = "On %s",
		.Tip_Connecting = "Connecting to %s",
		.Tip_Reconnecting = "Reconnecting to %s",
		.Tip_Offline = "Can't reach %s: %s",
		.Tip_Offline_Bare = "Can't reach %s",
		.Keep_Running_1 = "1 session keeps running on %s.",
		.Keep_Running_N = "%d sessions keep running on %s.",
		.F_System = "System",
		.F_Cpu = "CPU",
		.F_Memory = "Memory",
		.F_Disk = "Disk",
		.F_Sessions = "Sessions",
		.F_Agents = "Agents",
		.F_Accounts = "Accounts",
		.Acc_Same_Mac = "Same as this Mac",
		.Acc_Host_Own = "Host's own login",
		.Acc_Host_Short = "host's own",
		.Latency = "%s · %d ms",
		.Last_Seen = "%s · last seen %s",
		.Up = "up %s",
		.Cores_Load = "%d cores · load %s",
		.Cores = "%d cores",
		.Mem_Used = "%s of %s used",
		.Mem_Total = "%s",
		.Disk_Free = "%s free of %s",
		.Running = "%d running",
		.Dur_Min = "%d min",
		.Dur_H = "%d h",
		.Dur_D1 = "1 day",
		.Dur_D = "%d days",
		.Ago = "%s ago",
		.Just_Now = "just now",
		.Cant_Reach = "Can't reach",
		.Not_Connected = "Not connected",
		.Waking = "Waking…",
		.Tip_Waking = "Waking %s",
		.Wake = "Wake",
	},
	.ES = {
		.Connect_Host = "Conectar un host…",
		.Placeholder = "Host SSH o nombre de Tailscale",
		.Chip = "Hosts",
		.This_Mac = "Este Mac",
		.Connecting = "Conectando…",
		.Reconnecting = "Reconectando…",
		.Offline = "Sin conexión",
		.Connected = "Conectado",
		.Connect_To = "Conectar a",
		.New_Shell = "Nuevo shell",
		.Empty = "No hay hosts en tu configuración SSH",
		.Run_On = "Ejecutar en",
		.Remove = "Quitar",
		.Connect = "Conectar",
		.Not_On = "No está en %s",
		.Sessions_1 = "1 sesión",
		.Sessions_N = "%d sesiones",
		.Tip_On = "En %s",
		.Tip_Connecting = "Conectando con %s",
		.Tip_Reconnecting = "Reconectando con %s",
		.Tip_Offline = "No se puede conectar con %s: %s",
		.Tip_Offline_Bare = "No se puede conectar con %s",
		.Keep_Running_1 = "1 sesión sigue en marcha en %s.",
		.Keep_Running_N = "%d sesiones siguen en marcha en %s.",
		.F_System = "Sistema",
		.F_Cpu = "CPU",
		.F_Memory = "Memoria",
		.F_Disk = "Disco",
		.F_Sessions = "Sesiones",
		.F_Agents = "Agentes",
		.F_Accounts = "Cuentas",
		.Acc_Same_Mac = "Igual que este Mac",
		.Acc_Host_Own = "Sesión propia del host",
		.Acc_Host_Short = "propia",
		.Latency = "%s · %d ms",
		.Last_Seen = "%s · visto %s",
		.Up = "activo %s",
		.Cores_Load = "%d núcleos · carga %s",
		.Cores = "%d núcleos",
		.Mem_Used = "%s de %s en uso",
		.Mem_Total = "%s",
		.Disk_Free = "%s libres de %s",
		.Running = "%d en marcha",
		.Dur_Min = "%d min",
		.Dur_H = "%d h",
		.Dur_D1 = "1 día",
		.Dur_D = "%d días",
		.Ago = "hace %s",
		.Just_Now = "ahora mismo",
		.Cant_Reach = "No se puede conectar",
		.Not_Connected = "Sin conectar",
		.Waking = "Encendiendo…",
		.Tip_Waking = "Encendiendo %s",
		.Wake = "Encender",
	},
	.ZH = {
		.Connect_Host = "连接主机…",
		.Placeholder = "SSH 主机或 Tailscale 名称",
		.Chip = "主机",
		.This_Mac = "这台 Mac",
		.Connecting = "正在连接",
		.Reconnecting = "正在重新连接",
		.Offline = "离线",
		.Connected = "已连接",
		.Connect_To = "连接到",
		.New_Shell = "新建 Shell",
		.Empty = "SSH 配置中没有主机",
		.Run_On = "运行于",
		.Remove = "移除",
		.Connect = "连接",
		.Not_On = "%s 上没有",
		.Sessions_1 = "1 个会话",
		.Sessions_N = "%d 个会话",
		.Tip_On = "在 %s 上",
		.Tip_Connecting = "正在连接 %s",
		.Tip_Reconnecting = "正在重新连接 %s",
		.Tip_Offline = "无法连接 %s：%s",
		.Tip_Offline_Bare = "无法连接 %s",
		.Keep_Running_1 = "%s 上的 1 个会话会继续运行。",
		.Keep_Running_N = "%d 个会话会继续在 %s 上运行。",
		.F_System = "系统",
		.F_Cpu = "CPU",
		.F_Memory = "内存",
		.F_Disk = "磁盘",
		.F_Sessions = "会话",
		.F_Agents = "智能体",
		.F_Accounts = "账户",
		.Acc_Same_Mac = "与这台 Mac 相同",
		.Acc_Host_Own = "主机自身登录",
		.Acc_Host_Short = "主机自身",
		.Latency = "%s · %d 毫秒",
		.Last_Seen = "%s · 上次在线 %s",
		.Up = "已运行 %s",
		.Cores_Load = "%d 核 · 负载 %s",
		.Cores = "%d 核",
		.Mem_Used = "已用 %s / 共 %s",
		.Mem_Total = "%s",
		.Disk_Free = "可用 %s / 共 %s",
		.Running = "%d 个运行中",
		.Dur_Min = "%d 分钟",
		.Dur_H = "%d 小时",
		.Dur_D1 = "1 天",
		.Dur_D = "%d 天",
		.Ago = "%s前",
		.Just_Now = "刚刚",
		.Cant_Reach = "无法连接",
		.Not_Connected = "未连接",
		.Waking = "正在唤醒",
		.Tip_Waking = "正在唤醒 %s",
		.Wake = "唤醒",
	},
}

rtr :: proc(loc: Locale, id: Remote_Str) -> string {
	return REMOTE_STRINGS[loc][id]
}

// ── Discovery: ~/.ssh/config and Tailscale ───────────────────────────────────

Remote_Cand_Source :: enum u8 {
	Ssh_Config,
	Tailscale,
}

Remote_Cand :: struct {
	name:   string,
	detail: string, // HostName / Tailscale OS
	source: Remote_Cand_Source,
	online: bool,   // Tailscale only
}

// `Host` aliases (no wildcards / negations), with each block's HostName as detail. `Include`
// lines are returned so the caller can read those files too (one level).
remote_parse_ssh_config :: proc(text: string, out: ^[dynamic]Remote_Cand, includes: ^[dynamic]string, allocator := context.allocator) {
	block_start := len(out)
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if len(line) == 0 || line[0] == '#' do continue
		sp := strings.index_any(line, " \t=")
		if sp < 0 do continue
		key := strings.to_lower(line[:sp], context.temp_allocator)
		val := strings.trim_left(line[sp:], " \t=")
		switch key {
		case "host":
			block_start = len(out)
			for name in strings.fields(val, context.temp_allocator) {
				if strings.index_any(name, "*?!%") >= 0 || !remote_valid_target(name) do continue
				dup := false
				for c in out do if c.name == name do dup = true
				if !dup do append(out, Remote_Cand{name = strings.clone(name, allocator), source = .Ssh_Config})
			}
		case "match":
			block_start = len(out)
		case "hostname":
			for i in block_start ..< len(out) {
				if len(out[i].detail) == 0 do out[i].detail = strings.clone(val, allocator)
			}
		case "include":
			if includes != nil do for f in strings.fields(val, context.temp_allocator) do append(includes, strings.clone(f, allocator))
		}
	}
}

// Peers from `tailscale status --json` (MagicDNS short names; self excluded).
remote_parse_tailscale :: proc(data: []u8, out: ^[dynamic]Remote_Cand, allocator := context.allocator) {
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, ok := v.(json.Object)
	if !ok do return
	peers, pok := root["Peer"].(json.Object)
	if !pok do return
	for _, pv in peers {
		p, ook := pv.(json.Object)
		if !ook do continue
		dns := json_obj_str(p, "DNSName", "")
		name := dns
		if i := strings.index_byte(dns, '.'); i > 0 do name = dns[:i]
		if len(name) == 0 do name = strings.to_lower(json_obj_str(p, "HostName", ""), context.temp_allocator)
		if !remote_valid_target(name) do continue
		dup := false
		for c in out do if c.name == name do dup = true
		if dup do continue
		online := false
		if b, bok := p["Online"].(json.Boolean); bok do online = bool(b)
		append(out, Remote_Cand{name = strings.clone(name, allocator), detail = strings.clone(json_obj_str(p, "OS", ""), allocator), source = .Tailscale, online = online})
	}
}

Remote_Ui :: struct {
	cands:       [dynamic]Remote_Cand, // heap; replaced by the discovery job
	loading:     bool,
	rows:        [48]Remote_Ui_Row,
	row_count:   int,
	typed_buf:   [128]u8,
	typed_len:   int,
	cmd_r:       Rect,
}

Remote_Ui_Row :: struct {
	kind: enum u8 {Host, Cand, Typed},
	idx:  int,
}

g_rui: Remote_Ui

@(private = "file")
Discover_Job :: struct {
	home:  string,
	cands: [dynamic]Remote_Cand,
}

@(private = "file")
discover_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j := (^Discover_Job)(p)
	includes := make([dynamic]string, context.temp_allocator)
	main_cfg := strings.concatenate({j.home, "/.ssh/config"}, context.temp_allocator)
	if data, err := os.read_entire_file_from_path(main_cfg, context.temp_allocator); err == nil {
		remote_parse_ssh_config(string(data), &j.cands, &includes, context.allocator)
	}
	for inc in includes {
		p := inc
		if strings.has_prefix(p, "~/") do p = strings.concatenate({j.home, p[1:]}, context.temp_allocator)
		if len(p) > 0 && !path_abs(p) do p = strings.concatenate({j.home, "/.ssh/", p}, context.temp_allocator)
		// One level of `Include dir/*`: read every file in the directory.
		if strings.has_suffix(p, "/*") {
			dir := p[:len(p) - 2]
			fis, derr := os.read_directory_by_path(dir, -1, context.temp_allocator)
			if derr != nil do continue
			for fi in fis {
				if data, err := os.read_entire_file_from_path(strings.concatenate({dir, "/", fi.name}, context.temp_allocator), context.temp_allocator); err == nil {
					remote_parse_ssh_config(string(data), &j.cands, nil, context.allocator)
				}
			}
		} else if data, err := os.read_entire_file_from_path(p, context.temp_allocator); err == nil {
			remote_parse_ssh_config(string(data), &j.cands, nil, context.allocator)
		}
	}
	ts := workspace_find_bin("tailscale")
	if len(ts) == 0 && os.exists("/Applications/Tailscale.app/Contents/MacOS/Tailscale") {
		ts = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
	}
	if len(ts) > 0 {
		st, stdout, _, err := proc_exec(os.Process_Desc{command = {ts, "status", "--json"}}, context.temp_allocator)
		if err == nil && st.exit_code == 0 do remote_parse_tailscale(stdout, &j.cands, context.allocator)
	}
}

@(private = "file")
discover_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Discover_Job)(p)
	for c in g_rui.cands {
		delete(c.name)
		delete(c.detail)
	}
	delete(g_rui.cands)
	g_rui.cands = j.cands
	g_rui.loading = false
	delete(j.home)
	free(j)
	diri_os_request_render()
}

remote_palette_active :: proc(app: ^App_State) -> bool {
	return cmd_page(&app.beh) == .Hosts
}

// Opens ⌘K on the hosts page (or switches an open palette to it).
remote_palette_enter :: proc(app: ^App_State) {
	field_clear(&app.cmd_field)
	g_cmd_layout.scroll = 0
	app.beh.focus_visible = true
	if !g_rui.loading {
		g_rui.loading = true
		j := new(Discover_Job, runtime.heap_allocator())
		j.home = strings.clone(os.get_env("HOME", context.temp_allocator), runtime.heap_allocator())
		j.cands = make([dynamic]Remote_Cand, runtime.heap_allocator())
		diri_os_dispatch_async_bg(discover_work, discover_done, j)
	}
	if behavior_is_open(&app.beh, ID_CMD_MENU) {
		app.beh.focused_id = ID_CMD_INPUT
		cmd_page_set(&app.beh, .Hosts)
		return
	}
	for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_CMD_MENU, kind = .Modal,
		bounds = g_rui.cmd_r, trigger_id = ID_CMD_TRIG,
		initial_focus_id = ID_CMD_INPUT,
		roving_count = 1, roving_index = 0, cmd_page = .Hosts,
	}) {
		trigger_overlay_entrance(app)
	}
}

remote_palette_leave :: proc(app: ^App_State) {
	field_clear(&app.cmd_field)
	g_cmd_layout.scroll = 0
	cmd_page_set(&app.beh, .Root)
}

remote_palette_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !remote_palette_active(app) do return false
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_CMD_MENU do return false
	if ev.mods & (MOD_CMD | MOD_ALT | MOD_CTRL | MOD_SHIFT) != 0 do return false
	if ev.key == .Escape || (ev.key == .Backspace && app.cmd_field.len == 0 && app.cmd_field.marked_len == 0) {
		remote_palette_leave(app)
		return true
	}
	return false
}

// The hosts page and the agents page (agent_palette.odin) name themselves the same way.
@(private = "file")
palette_chip :: proc(app: ^App_State) -> string {
	return agents_page_active(app) ? agents_tr(app, .Chip) : rtr(app.locale, .Chip)
}

remote_palette_layout_input :: proc(app: ^App_State, cmd_r: Rect, input_r: ^Rect) {
	g_rui.cmd_r = cmd_r
	if !remote_palette_active(app) && !agents_page_active(app) do return
	cw := measure_text(palette_chip(app), 11.5, .Medium) + 18 + 8
	input_r.x += cw
	input_r.w = max(40, input_r.w - cw)
}

remote_palette_draw_chip :: proc(app: ^App_State, dl: ^Draw_List, cmd_r: Rect, th: ^Theme) {
	if !remote_palette_active(app) && !agents_page_active(app) do return
	cw := measure_text(palette_chip(app), 11.5, .Medium) + 18
	r := Rect{cmd_r.x + 38, cmd_r.y + 15, cw, 22}
	draw_rect(dl, r, th.hover_fill, 11.0, th.border, 1.0)
	draw_text_center(dl, palette_chip(app), r, 11.5, th.text_secondary, .Medium)
}

remote_palette_placeholder :: proc(app: ^App_State) -> string {
	if agents_page_active(app) do return agents_tr(app, .Placeholder)
	return remote_palette_active(app) ? rtr(app.locale, .Placeholder) : folder_palette_placeholder(app)
}

remote_palette_empty_text :: proc(app: ^App_State) -> string {
	if agents_page_active(app) do return agents_tr(app, .Empty)
	return remote_palette_active(app) ? rtr(app.locale, .Empty) : folder_palette_empty_text(app)
}

// Rows: added hosts (live state), then discovered candidates not yet added, then the typed name.
remote_palette_entries :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry) -> int {
	q := strings.trim_space(query)
	n := 0
	g_rui.row_count = 0
	push :: proc(out: ^[48]Cmd_Entry, n: ^int, row: Remote_Ui_Row, label: string) {
		if n^ >= len(out) || g_rui.row_count >= len(g_rui.rows) do return
		g_rui.rows[g_rui.row_count] = row
		out[n^] = Cmd_Entry{kind = .Host_Item, agent_idx = -1, label = label, search_idx = g_rui.row_count}
		g_rui.row_count += 1
		n^ += 1
	}
	exact := false
	for h, i in g_remote.hosts {
		if contains_ci(h.name, q) do push(out, &n, Remote_Ui_Row{kind = .Host, idx = i}, h.name)
		if h.name == q do exact = true
	}
	for c, i in g_rui.cands {
		if remote_host_index(c.name) >= 0 do continue
		if contains_ci(c.name, q) || contains_ci(c.detail, q) do push(out, &n, Remote_Ui_Row{kind = .Cand, idx = i}, c.name)
		if c.name == q do exact = true
	}
	if len(q) > 0 && !exact && remote_valid_target(q) {
		g_rui.typed_len = copy(g_rui.typed_buf[:], q)
		push(out, &n, Remote_Ui_Row{kind = .Typed}, string(g_rui.typed_buf[:g_rui.typed_len]))
	}
	cmd_layout_build(out[:n]) // one "Hosts" header over the list
	return n
}

// ⌘K root entry.
remote_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n: int) -> int {
	lbl := rtr(app.locale, .Connect_Host)
	if n < len(out) && contains_ci(lbl, query) {
		out[n] = Cmd_Entry{kind = .Connect_Host, agent_idx = -1, label = lbl}
		return n + 1
	}
	return n
}

remote_palette_execute :: proc(app: ^App_State, entry: Cmd_Entry) {
	i := entry.search_idx
	if i < 0 || i >= g_rui.row_count do return
	row := g_rui.rows[i]
	switch row.kind {
	case .Host:
		// An added host: start a shell there in the current project and close the palette.
		if row.idx < 0 || row.idx >= len(g_remote.hosts) do return
		for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
		draft := split_focused_draft(app) // chosen from a ⌘D pane: the shell fills that pane
		if remote_spawn(app, row.idx, .Shell, remote_current_group(app)) >= 0 && draft != 0 do split_draft_after_launch(app, draft, false)
	case .Cand:
		if row.idx >= 0 && row.idx < len(g_rui.cands) do _ = remote_add_host(g_rui.cands[row.idx].name)
		remote_palette_enter(app) // stay on the page: the host's row now shows its live state
	case .Typed:
		_ = remote_add_host(string(g_rui.typed_buf[:g_rui.typed_len]))
		remote_palette_enter(app)
	}
}

remote_state_label :: proc(app: ^App_State, s: Remote_Host_State) -> string {
	switch s {
	case .Connecting: return rtr(app.locale, .Connecting)
	case .Reconnecting: return rtr(app.locale, .Reconnecting)
	case .Offline: return rtr(app.locale, .Cant_Reach)
	case .Online: return rtr(app.locale, .Connected)
	case .Idle: return rtr(app.locale, .Not_Connected)
	}
	return ""
}

// The same for one host: "Waking…" while it is being woken.
remote_host_state_label :: proc(app: ^App_State, host: string, s: Remote_Host_State) -> string {
	if s != .Online && remote_conn_waking(remote_host_conn(host)) do return rtr(app.locale, .Waking)
	if (s == .Offline || s == .Idle) && remote_conn_wake_missed(remote_host_conn(host)) do return rstr(app.locale, .Wake_Missed) // remote_setup.odin
	return remote_state_label(app, s)
}

// States that need no word: connected, or idle (connects when something needs the host).
remote_state_quiet :: proc(s: Remote_Host_State) -> bool {
	return s == .Online || s == .Idle
}

remote_state_color :: proc(s: Remote_Host_State, th: ^Theme) -> Color {
	#partial switch s {
	case .Offline: return sbg_failed_color(th)
	case .Connecting, .Reconnecting: return th.status_waiting
	}
	return th.text_muted
}

remote_palette_draw_row :: proc(dl: ^Draw_List, app: ^App_State, e: Cmd_Entry, ir: Rect, sel: bool, th: ^Theme) {
	i := e.search_idx
	if i < 0 || i >= g_rui.row_count do return
	row := g_rui.rows[i]
	icon_c := sel ? th.text : th.text_muted
	draw_ui_icon(dl, .Server, ir.x + 16, ir.y + ir.h * 0.5, 13.0, icon_c)
	label_x := ir.x + 32
	detail := ""
	dcol := th.text_muted
	switch row.kind {
	case .Host:
		h := g_remote.hosts[row.idx]
		st := remote_host_state(h.name)
		// Connected (or idle, connecting on demand) is the normal state: no word. Selected, the row
		// says what Enter does.
		if !remote_state_quiet(st) {
			detail = remote_host_state_label(app, h.name, st)
			dcol = remote_state_color(st, th)
			tip(ir, remote_host_tip(app, h.name), "", 300 + row.idx)
		} else if sel {
			detail = rtr(app.locale, .New_Shell)
		}
	case .Cand:
		c := g_rui.cands[row.idx]
		detail = c.detail // where a candidate came from (SSH config, Tailscale) is not the user's concern
	case .Typed:
		lbl := strings.concatenate({rtr(app.locale, .Connect_To), " ", e.label}, context.temp_allocator)
		draw_text_ellipsized(dl, lbl, label_x, ir, ir.w - 44, 13.0, sel ? th.text : th.text_secondary, .Regular)
		return
	}
	name_w := min(measure_text(e.label, 13.0, .Regular), (ir.w - 44) * 0.5)
	draw_text_ellipsized(dl, e.label, label_x, ir, name_w, 13.0, sel ? th.text : th.text_secondary, .Regular)
	px := label_x + name_w + 10
	draw_text_ellipsized(dl, detail, px, ir, max(0, ir.x + ir.w - 12 - px), 11.5, dcol, .Regular)
}

// ── Sidebar ──────────────────────────────────────────────────────────────────

// Server glyph on remote rows, tinted by the link state; the word "offline" only when the host is
// unreachable (the only state the user must act on). Host, state and ssh's own error live in the
// glyph's tooltip. Draws right-aligned ending at `right`; returns the width used (0 for local rows).
remote_row_badge :: proc(dl: ^Draw_List, app: ^App_State, idx: int, r: Rect, right: f32, th: ^Theme, sm: Size_Metrics, hov := false) -> f32 {
	host := remote_row_host(&app.agents[idx])
	if len(host) == 0 do return 0
	st := remote_host_state(host)
	x := right
	mid := r.y + r.h * 0.5
	col := remote_state_color(st, th)
	if remote_state_quiet(st) do col[3] *= 0.8
	if st == .Offline {
		lbl := rtr(app.locale, .Offline)
		pt := sm.cap_pt - 0.5
		x -= measure_text(lbl, pt, .Regular)
		draw_text_centered_y(dl, lbl, x, r, pt, col, .Regular)
		x -= 6
	}
	draw_ui_icon(dl, .Server, x - 6, mid, 11.0, col)
	x -= 14
	tip(Rect{x, r.y, right - x, r.h}, remote_host_tip(app, host), "", idx, !hov)
	return right - x
}

// One line: where it runs and, when it is not connected, why.
remote_host_tip :: proc(app: ^App_State, host: string) -> string {
	st := remote_host_state(host)
	if st != .Online && remote_conn_waking(remote_host_conn(host)) do return fmt.tprintf(rtr(app.locale, .Tip_Waking), host)
	switch st {
	case .Online, .Idle:
		return fmt.tprintf(rtr(app.locale, .Tip_On), host)
	case .Connecting:
		return fmt.tprintf(rtr(app.locale, .Tip_Connecting), host)
	case .Reconnecting:
		return fmt.tprintf(rtr(app.locale, .Tip_Reconnecting), host)
	case .Offline:
		err := ""
		if cn := remote_host_conn(host); cn != nil do err = remote_first_line(remote_conn_err(cn))
		if len(err) == 0 do return fmt.tprintf(rtr(app.locale, .Tip_Offline_Bare), host)
		return fmt.tprintf(rtr(app.locale, .Tip_Offline), host, err)
	}
	return host
}

remote_scope_menu_extra :: proc() -> int {
	return len(g_remote.hosts) > 0 ? 2 + len(g_remote.hosts) : 1
}

// k: 0 = This Mac, 1..hosts = host k-1, last = Connect a host… (without hosts only that entry).
remote_scope_menu_confirm :: proc(app: ^App_State, k: int) {
	nh := len(g_remote.hosts)
	if nh == 0 || k == nh + 1 {
		remote_palette_enter(app)
		return
	}
	want := k + 1 // 1 = this Mac, i+2 = host i
	g_remote.scope_machine = g_remote.scope_machine == want ? 0 : want
	sbg_mark_dirty(app, true)
}

remote_scope_menu_draw_item :: proc(dl: ^Draw_List, app: ^App_State, k: int, ir: Rect, rov: bool, th: ^Theme) {
	nh := len(g_remote.hosts)
	cy := ir.y + ir.h * 0.5
	tx := ir.x + 32
	if k == 0 && nh > 0 {
		draw_rect(dl, Rect{ir.x + 6, ir.y - 1, ir.w - 12, 1}, th.border) // projects / machines divider
	}
	lbl: string
	on := false
	if nh == 0 || k == nh + 1 {
		lbl = rtr(app.locale, .Connect_Host)
		draw_ui_icon(dl, .Plus, ir.x + 17, cy, 13.0, th.text_muted)
	} else if k == 0 {
		lbl = rtr(app.locale, .This_Mac)
		on = g_remote.scope_machine == 1
		draw_ui_icon(dl, .Laptop, ir.x + 17, cy, 13.0, th.text_muted)
	} else {
		h := g_remote.hosts[k - 1].name
		st := remote_host_state(h)
		lbl = h
		on = g_remote.scope_machine == k + 1
		draw_ui_icon(dl, .Server, ir.x + 17, cy, 13.0, remote_state_quiet(st) ? th.text_muted : remote_state_color(st, th))
		if !remote_state_quiet(st) && !on {
			sl := remote_host_state_label(app, h, st)
			draw_text_right(dl, sl, ir, 10, 11.5, remote_state_color(st, th), .Regular)
		}
	}
	draw_text_ellipsized(dl, lbl, tx, ir, max(0, ir.x + ir.w - 28 - tx), 12.5, (on || rov) ? th.text : th.text_secondary, .Regular)
	if on do draw_ui_icon(dl, .Check, ir.x + ir.w - 14, cy, 11.5, th.text_secondary)
}

// ── New-session machine pill ─────────────────────────────────────────────────

// "This Mac", the host and the branch its clone is on ("forge · main"), or "Sandbox · Node 22".
remote_machine_label :: proc(app: ^App_State) -> string {
	hi := ckm_host()
	if ckm_sandboxed(app) {
		sandbox_ensure_loaded()
		lbl := sbtr(app.locale, .Mode_Sandbox)
		p := sandbox_selected_profile(&g_sandbox.cfg)
		return p != nil ? fmt.tprintf("%s · %s", lbl, p.name) : lbl
	}
	if hi < 0 do return rtr(app.locale, .This_Mac)
	name := g_remote.hosts[hi].name
	if st, _, branch := ckm_remote_clone(app); st == .Found && len(branch) > 0 do return fmt.tprintf("%s · %s", name, branch)
	return name
}

// Between the project and the branch, once there is a host or a sandbox to choose.
remote_machine_chip_layout :: proc(app: ^App_State, lg: ^Launchpad_Geom, col_x, col_w: f32) {
	lg.machine_pill_r = {}
	g_remote.checkout_pill = lg.has_checkout ? lg.checkout_pill_r : {}
	if !ckm_has_machines(app) do return
	if g_remote.machine > len(g_remote.hosts) do g_remote.machine = 0
	gap :: f32(8)
	p, c := &lg.project_pill_r, &lg.checkout_pill_r
	mw := min(col_w * 0.34, measure_text(remote_machine_label(app), 11.5, .Regular) + 46.0)
	gaps := lg.has_checkout ? gap * 2 : gap
	sum := p.w + mw + (lg.has_checkout ? c.w : 0)
	k := min(1, (col_w - gaps) / sum) // a narrow pane: all give up width alike
	p.w, mw = p.w * k, mw * k
	p.x = col_x + (col_w - sum * k - gaps) * 0.5
	lg.machine_pill_r = Rect{p.x + p.w + gap, p.y, mw, p.h}
	if lg.has_checkout {
		c.w *= k
		c.x = lg.machine_pill_r.x + mw + gap
		g_remote.checkout_pill = c^
	}
}

remote_machine_chip_draw :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, hov: bool, th: ^Theme) {
	if r.w <= 0 do return
	hi := ckm_host()
	open := g_ckm.menu == .Machine && behavior_is_open(&app.beh, ID_CHECKOUT_MENU)
	on := hov || open
	draw_rect(dl, r, on ? th.hover_fill : Color{0, 0, 0, 0}, r.h * 0.5, on ? th.border_strong : th.border, 1.0)
	ic := on ? th.text_secondary : th.text_muted
	tip_s := rtr(app.locale, .Run_On)
	if hi >= 0 {
		name := g_remote.hosts[hi].name
		if st := remote_host_state(name); !remote_state_quiet(st) do ic = remote_state_color(st, th)
		tip_s = remote_host_tip(app, name)
		if clone, _, _ := ckm_remote_clone(app); clone == .Missing && app.checkout.is_git_repo do tip_s = fmt.tprintf(rtr(app.locale, .Not_On), name)
	}
	draw_ui_icon(dl, hi >= 0 ? .Server : (ckm_sandboxed(app) ? .Package : .Laptop), r.x + 13.0, r.y + r.h * 0.5, 11.5, ic)
	draw_text_ellipsized(dl, remote_machine_label(app), r.x + 23.0, r, max(16.0, r.w - 45.0), 11.5, on ? th.text : th.text_muted, .Regular)
	draw_chevron_down(dl, r.x + r.w - 12.0, r.y + r.h * 0.5, on ? th.text_secondary : th.text_muted, open)
	tip_hov(hov && !open, r, tip_s)
}

remote_current_group :: proc(app: ^App_State) -> int {
	if app.active_agent >= 0 && app.active_agent < app.agent_count do return app.agents[app.active_agent].group
	return app.new_chat_group
}

// execute_launcher_item hook: shells and TUI agents go to the chosen machine. The new row, or -1
// when the item starts on this Mac.
remote_launch :: proc(app: ^App_State, item: Launcher_Item, group_idx: int) -> int {
	m := g_remote.machine
	if m <= 0 || m > len(g_remote.hosts) do return -1
	agent: Tui_Agent_Kind
	#partial switch item.kind {
	case .Terminal:
		agent = .Shell
	case .Tui_Agent:
		agent = item.tui_agent
	case:
		return -1
	}
	g := group_idx == -2 ? remote_current_group(app) : group_idx
	return remote_spawn(app, m - 1, agent, g)
}
