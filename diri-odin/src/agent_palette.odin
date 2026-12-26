package diri

// ⌘K › Agents: your own agents, next to the ones Diri knows (acp_catalog.odin). Type the command
// that starts one, Enter adds it and picks it for the next message. The page lists what you added;
// Enter on one removes it. Kept in ~/.diri-odin/agents.json, which the daemon reads too.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

CUSTOM_AGENT_MAX :: 16

// ── The list ─────────────────────────────────────────────────────────────────

@(private = "file") g_custom: struct {
	mu:       sync.Mutex,
	at:       time.Time,
	looked:   time.Tick,
	commands: []string,             // as typed
	all:      []Acp_Agent_Manifest, // built in, then these
}

// Splits a typed command into words: spaces separate, quotes group, a backslash keeps the next one.
command_split :: proc(s: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 6, allocator)
	b := strings.builder_make(allocator)
	quote: u8
	in_word := false
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch {
		case c == '\\' && quote != '\'' && i + 1 < len(s):
			i += 1
			strings.write_byte(&b, s[i])
			in_word = true
		case quote != 0:
			if c == quote do quote = 0
			else do strings.write_byte(&b, c)
		case c == '"' || c == '\'':
			quote = c
			in_word = true
		case c == ' ' || c == '\t':
			if in_word {
				append(&out, strings.clone(strings.to_string(b), allocator))
				strings.builder_reset(&b)
				in_word = false
			}
		case:
			strings.write_byte(&b, c)
			in_word = true
		}
	}
	if in_word do append(&out, strings.clone(strings.to_string(b), allocator))
	return out[:]
}

// Its manifest: named after the executable, with an ID no other agent has.
@(private = "file")
custom_manifest :: proc(command: string, taken: []Acp_Agent_Manifest, al: runtime.Allocator) -> (m: Acp_Agent_Manifest, ok: bool) {
	words := command_split(command, al)
	if len(words) == 0 || len(words[0]) == 0 do return
	name := filepath.base(words[0])
	b := strings.builder_make(al)
	for r in strings.to_lower(name, context.temp_allocator) do strings.write_rune(&b, (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') ? r : '-')
	id := strings.to_string(b)
	for n := 2; ; n += 1 {
		free := true
		for t in taken do if t.id == id do free = false
		if free do break
		id = fmt.aprintf("%s-%d", strings.to_string(b), n, allocator = al)
	}
	bins := make([]string, 1, al)
	bins[0] = words[0]
	return {id = id, name = strings.clone(name, al), bins = bins, args = words[1:], logo = .None}, true
}

// Replaces the list. What was handed out before stays valid: nothing is freed (it changes by hand).
@(private = "file")
custom_publish :: proc(commands: []string) {
	al := runtime.heap_allocator()
	all := make([dynamic]Acp_Agent_Manifest, 0, len(ACP_AGENTS) + len(commands), al)
	append(&all, ..ACP_AGENTS[:])
	keep := make([dynamic]string, 0, len(commands), al)
	for c in commands {
		if len(keep) >= CUSTOM_AGENT_MAX do break
		m, ok := custom_manifest(c, all[:], al)
		if !ok do continue
		append(&all, m)
		append(&keep, strings.clone(c, al))
	}
	g_custom.commands = keep[:]
	g_custom.all = all[:]
}

// Every agent Diri can start, yours included. Any thread; looks at the file once a second at most.
acp_agents :: proc() -> []Acp_Agent_Manifest {
	when ODIN_TEST {
		return g_custom.all != nil ? g_custom.all : ACP_AGENTS[:]
	} else {
		sync.mutex_lock(&g_custom.mu)
		defer sync.mutex_unlock(&g_custom.mu)
		if g_custom.all == nil || time.duration_seconds(time.tick_since(g_custom.looked)) >= 1 {
			g_custom.looked = time.tick_now()
			custom_load()
		}
		return g_custom.all
	}
}

@(private = "file")
custom_load :: proc() {
	path := custom_path()
	fi, err := os.stat(path, context.temp_allocator)
	at := err == nil ? fi.modification_time : time.Time{}
	if g_custom.all != nil && at == g_custom.at do return
	g_custom.at = at
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	if data, rerr := os.read_entire_file_from_path(path, context.temp_allocator); rerr == nil do custom_parse(data, &out)
	custom_publish(out[:])
}

@(private = "file")
custom_path :: proc() -> string {return fmt.tprintf("%s/agents.json", diri_ensure_data_dir())}

@(private = "file")
custom_parse :: proc(data: []u8, out: ^[dynamic]string) {
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	root, ok := v.(json.Object)
	if jerr != .None || !ok do return
	arr, _ := root["agents"].(json.Array)
	for a in arr do if o, is_o := a.(json.Object); is_o {
		if c := json_obj_str(o, "command", ""); len(c) > 0 do append(out, c)
	}
}

@(private = "file")
custom_encode :: proc(commands: []string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"agents":[`)
	for c, i in commands {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"command":`)
		json_write_str(&sb, c)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

@(private = "file")
custom_save :: proc(commands: []string) -> bool {
	sync.mutex_lock(&g_custom.mu)
	defer sync.mutex_unlock(&g_custom.mu)
	when !ODIN_TEST {
		path := custom_path()
		tmp := fmt.tprintf("%s.tmp", path)
		if os.write_entire_file(tmp, custom_encode(commands)) != nil || os.rename(tmp, path) != nil do return false
		if fi, err := os.stat(path, context.temp_allocator); err == nil do g_custom.at = fi.modification_time
	}
	custom_publish(commands)
	return true
}

custom_agents :: proc() -> []string {
	_ = acp_agents()
	return g_custom.commands
}

// ── The page ─────────────────────────────────────────────────────────────────

Agents_Str :: enum {Add, Placeholder, Chip, Empty, Add_One, Not_Found, Remove}

@(rodata)
AGENTS_STRINGS := [Locale][Agents_Str]string {
	.EN = {.Add = "Add an agent…", .Placeholder = "Command that starts an ACP agent", .Chip = "Agents", .Empty = "None added", .Add_One = "Add", .Not_Found = "Not found on this Mac", .Remove = "Remove"},
	.ES = {.Add = "Añadir un agente…", .Placeholder = "Comando que inicia un agente ACP", .Chip = "Agentes", .Empty = "Ninguno añadido", .Add_One = "Añadir", .Not_Found = "No está en este Mac", .Remove = "Quitar"},
	.ZH = {.Add = "添加代理…", .Placeholder = "启动 ACP 代理的命令", .Chip = "代理", .Empty = "尚未添加", .Add_One = "添加", .Not_Found = "此 Mac 上找不到", .Remove = "移除"},
	.JA = {.Add = "エージェントを追加…", .Placeholder = "ACP エージェントを起動するコマンド", .Chip = "エージェント", .Empty = "追加されていません", .Add_One = "追加", .Not_Found = "この Mac で見つかりません", .Remove = "削除"},
	.KO = {.Add = "에이전트 추가…", .Placeholder = "ACP 에이전트를 시작하는 명령", .Chip = "에이전트", .Empty = "추가된 항목 없음", .Add_One = "추가", .Not_Found = "이 Mac에서 찾을 수 없음", .Remove = "제거"},
}

@(private = "file") AGENTS_TYPED :: 1000 // search_idx of the typed command; below it, the added ones

@(private = "file") g_ap: struct {
	typed:   [256]u8,
	typed_n: int,
	found:   bool, // the typed command's executable exists
}

agents_tr :: proc(app: ^App_State, s: Agents_Str) -> string {return AGENTS_STRINGS[app.locale][s]}

agents_page_active :: proc(app: ^App_State) -> bool {
	return cmd_page(&app.beh) == .Agents
}

agents_page_enter :: proc(app: ^App_State) {
	g_ap.typed_n = 0
	field_clear(&app.cmd_field)
	g_cmd_layout.scroll = 0
	app.beh.focused_id = ID_CMD_INPUT
	cmd_page_set(&app.beh, .Agents)
}

agents_page_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !agents_page_active(app) do return false
	top, ok := behavior_top_overlay(&app.beh)
	if !ok || top.id != ID_CMD_MENU || ev.mods & (MOD_CMD | MOD_ALT | MOD_CTRL | MOD_SHIFT) != 0 do return false
	if ev.key == .Enter { // nothing to add yet: the page stays
		return g_ap.typed_n > 0 && !g_ap.found && int(top.roving_index) == g_cmd_layout.count - 1 && field_str(&app.cmd_field) != ""
	}
	if ev.key != .Escape && !(ev.key == .Backspace && app.cmd_field.len == 0 && app.cmd_field.marked_len == 0) do return false
	field_clear(&app.cmd_field)
	g_cmd_layout.scroll = 0
	cmd_page_set(&app.beh, .Root)
	return true
}

// ⌘K root entry.
agents_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n: int) -> int {
	if n >= len(out) || !contains_ci(agents_tr(app, .Add), query) do return n
	out[n] = Cmd_Entry{kind = .Add_Agent, agent_idx = -1, label = agents_tr(app, .Add)}
	return n + 1
}

agents_page_entries :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry) -> int {
	q := strings.trim_space(query)
	n := 0
	exact := false
	for c, i in custom_agents() {
		if c == q do exact = true
		if !contains_ci(c, q) do continue
		out[n] = Cmd_Entry{kind = .Agent_Item, agent_idx = -1, label = c, search_idx = i}
		n += 1
	}
	if len(q) > 0 && !exact && len(q) <= len(g_ap.typed) {
		if string(g_ap.typed[:g_ap.typed_n]) != q { // looked up once per keystroke
			g_ap.typed_n = copy(g_ap.typed[:], q)
			m, ok := custom_manifest(q, nil, context.temp_allocator)
			g_ap.found = ok && len(acp_find_agent_bin(&m, acp_search_dirs())) > 0
		}
		out[n] = Cmd_Entry{kind = .Agent_Item, agent_idx = -1, label = string(g_ap.typed[:g_ap.typed_n]), search_idx = AGENTS_TYPED}
		n += 1
	}
	cmd_layout_build(out[:n])
	return n
}

agents_page_execute :: proc(app: ^App_State, entry: Cmd_Entry) {
	cur := custom_agents()
	if entry.search_idx == AGENTS_TYPED {
		if !g_ap.found || len(cur) >= CUSTOM_AGENT_MAX do return
		next := make([dynamic]string, 0, len(cur) + 1, context.temp_allocator)
		append(&next, ..cur)
		append(&next, string(g_ap.typed[:g_ap.typed_n]))
		if !custom_save(next[:]) do return
		for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
		_ = models_reload_acp()
		select_model_id(app, fmt.tprintf("%s%s", ACP_MODEL_PREFIX, g_custom.all[len(g_custom.all) - 1].id))
		return
	}
	if entry.search_idx < 0 || entry.search_idx >= len(cur) do return
	next := slice.clone_to_dynamic(cur, context.temp_allocator)
	ordered_remove(&next, entry.search_idx)
	_ = custom_save(next[:])
	_ = models_reload_acp()
	agents_page_enter(app)
}

agents_page_draw_row :: proc(dl: ^Draw_List, app: ^App_State, e: Cmd_Entry, ir: Rect, sel: bool, th: ^Theme) {
	typed := e.search_idx == AGENTS_TYPED
	lbl := typed ? strings.concatenate({agents_tr(app, .Add_One), " ", e.label}, context.temp_allocator) : e.label
	detail := typed ? (g_ap.found ? "" : agents_tr(app, .Not_Found)) : sel ? agents_tr(app, .Remove) : ""
	dw := len(detail) > 0 ? measure_text(detail, 11.5, .Regular) : 0
	if dw > 0 do draw_text_ellipsized(dl, detail, ir.x + ir.w - 12 - dw, ir, dw + 1, 11.5, th.text_muted, .Regular)
	off := typed && !g_ap.found
	draw_ui_icon(dl, typed ? .Plus : .Terminal_Square, ir.x + 16, ir.y + ir.h * 0.5, 13.0, sel && !off ? th.text : th.text_muted)
	draw_text_ellipsized(dl, lbl, ir.x + 32, ir, max(0, ir.w - 32 - 12 - (dw > 0 ? dw + 12 : 0)), 13.0, off ? th.text_muted : sel ? th.text : th.text_secondary, .Regular)
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_custom_agent_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	w := command_split(`  "/My Apps/agent" acp --name 'a b'  x\ y `)
	testing.expect_value(t, len(w), 5)
	testing.expect(t, w[0] == "/My Apps/agent" && w[1] == "acp" && w[3] == "a b" && w[4] == "x y")
	m, ok := custom_manifest("~/bin/My.Agent acp", ACP_AGENTS[:], context.temp_allocator)
	testing.expect(t, ok && m.id == "my-agent" && m.name == "My.Agent" && m.args[0] == "acp" && m.logo == .None)
	dup, _ := custom_manifest("/other/opencode acp --x", ACP_AGENTS[:], context.temp_allocator)
	testing.expect_value(t, dup.id, "opencode-2")
	_, none := custom_manifest("   ", nil, context.temp_allocator)
	testing.expect(t, !none)
	out := make([dynamic]string, context.temp_allocator)
	custom_parse(transmute([]u8)custom_encode({`a "b c"`, "d"}), &out)
	testing.expect(t, len(out) == 2 && out[0] == `a "b c"` && out[1] == "d")
	custom_parse(transmute([]u8)string(`not json`), &out)
	testing.expect_value(t, len(out), 2)
}
