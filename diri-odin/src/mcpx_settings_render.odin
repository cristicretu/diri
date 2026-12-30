package diri

// `diri-odin --render-mcp-settings OUT`: headless PNGs of Settings › MCP servers through the real
// app_frame, fed made-up daemon events. HOME is pointed at OUT/home first, so nothing reads or
// writes the person's own files, and no daemon is asked for anything.
//
//   mcp-empty.png      no servers yet
//   mcp-list.png       four servers in their different states, with something to import
//   mcp-add-menu.png   the Add server menu
//   mcp-other.png      the "Other…" form, filled in
//   mcp-row-menu.png   a row's ⋯ menu
//   mcp-list-light.png, mcp-list-es.png, mcp-list-zh.png, mcp-list-ja.png, mcp-list-ko.png
//   mcp-ask-add.png, mcp-ask-local.png, mcp-ask-local-light.png  an agent's change waiting for Allow / Deny

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

@(private = "file")
MR_W :: f32(1280)
@(private = "file")
MR_H :: f32(800)

@(private = "file")
Mr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	out:   string,
}

@(private = "file")
mr: Mr

@(private = "file")
mr_frame :: proc(events: []Event, dt: f32) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), MR_W, MR_H, dt, mr.quads, mr.cap, &mr.qc, &mr.bg, &dark, &ime)
}

@(private = "file")
mr_settle :: proc(n := 40) {
	for _ in 0 ..< n do mr_frame(nil, 1.0 / 60)
	free_all(context.temp_allocator)
}

@(private = "file")
mr_shot :: proc(name_tmp: string) {
	name := strings.clone(name_tmp)
	defer delete(name)
	mr_frame(nil, 0.0001)
	path := fmt.tprintf("%s/%s.png", mr.out, name)
	bg := mr.bg
	bg[3] = 1
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), mr.qc, MR_W, MR_H, &bg[0]) do fmt.eprintln("render failed:", path)
	free_all(context.temp_allocator)
}

@(private = "file")
mr_event :: proc(line: string) {
	v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != nil {
		fmt.eprintln("bad event:", err)
		return
	}
	_ = mcpx_client_apply(&g_app.client, v.(json.Object))
}

@(private = "file")
mr_move :: proc(x, y: f32) {
	mr_frame({Event{kind = .Mouse_Move, x = x, y = y}}, 1.0 / 60)
}

@(private = "file")
mr_click :: proc(x, y: f32) {
	mr_frame({Event{kind = .Mouse_Move, x = x, y = y}, Event{kind = .Mouse_Down, x = x, y = y}, Event{kind = .Mouse_Up, x = x, y = y}}, 1.0 / 60)
}

@(private = "file")
mr_type :: proc(s: string) {
	e := Event{kind = .Text}
	e.text_len = i32(copy(e.text[:], s))
	mr_frame({e}, 1.0 / 60)
}

MR_LIST :: `{"ev":"mcpx","only_diri":false,"compact":false,"compact_manual":false,"compact_auto":true,"total_tools":54,"tool_threshold":24,"port":49321,"servers":[` +
	`{"id":"m1","name":"Slack — Team A","slug":"slack-team-a","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""},` +
	`{"id":"m2","name":"Slack — Team B","slug":"slack-team-b","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":false,"status":"idle","tools":0,"error":""},` +
	`{"id":"m3","name":"Linear","slug":"linear","preset":"linear","url":"https://mcp.linear.app/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":31,"error":""},` +
	`{"id":"m4","name":"Sentry","slug":"sentry","preset":"sentry","url":"https://mcp.sentry.dev/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"failed","tools":0,"error":"Couldn't reach mcp.sentry.dev."},` +
	`{"id":"m5","name":"Files","slug":"files","url":"","command":"npx","args":["-y","files-mcp"],"enabled":false,"auth":"none","status":"idle","tools":0,"error":""}` +
	`],"activity":[{"at":%d,"ms":120,"ok":true,"session":"s1","server":"m1","tool":"slack_read_channel"}]}`

mcpx_settings_render_main :: proc(out_in: string) -> int {
	out := strings.trim_right(out_in, "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-mcp-settings: give an absolute OUT")
		return 2
	}
	wl_mkdir_all(out)
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-mcp-settings: Metal unavailable")
		return 1
	}
	mr.quads = diri_os_headless_quad_buf(&mr.cap)
	mr.out = out
	g_welcome_headless = true
	app_init()
	perf_init(replay = true)
	themes_store_init(themes_default_path())
	g_app.dark_mode = true
	g_themes.builtin_auto = false
	if g_app.onboarding.active do welcome_close(&g_app)
	mr_settle()

	mr_frame({Event{kind = .Key_Down, key = .Comma, mods = MOD_CMD}}, 1.0 / 60)
	g_app.settings_tab = .Mcp
	mr_event(`{"ev":"mcpx","only_diri":false,"compact":false,"port":0,"servers":[],"activity":[]}`)
	mr_settle()
	mr_shot("mcp-empty")

	list, _ := strings.replace_all(MR_LIST, "%d", fmt.tprint((diri_now_unix() - 240) * 1000))
	mr_event(list)
	mr_event(`{"ev":"mcpx_imports","servers":[{"from":"Claude Code","name":"postgres"},{"from":"Claude Code","name":"figma"},{"from":"Codex","name":"context7"}]}`)
	mr_move(10, 10)
	mr_settle()
	mr_shot("mcp-list")

	// Hovering the second row shows its ⋯; open it.
	p := &g_mcpx_page
	r := p.row_r[1]
	mr_move(r.x + r.w * 0.5, r.y + r.h * 0.5)
	mr_settle(5)
	mr_shot("mcp-row-hover")
	m := p.more_r[1]
	mr_click(m.x + m.w * 0.5, m.y + m.h * 0.5)
	mr_settle(10)
	mr_shot("mcp-row-menu")
	mr_frame({Event{kind = .Key_Down, key = .Escape}}, 1.0 / 60)

	a := p.add_r
	mr_click(a.x + 10, a.y + 10)
	mr_settle(10)
	mr_shot("mcp-add-menu")
	o := p.add_item_r[p.add_items - 1]
	mr_click(o.x + 10, o.y + 10)
	mr_type("Docs")
	mr_frame({Event{kind = .Key_Down, key = .Tab}}, 1.0 / 60)
	mr_type("npx -y @acme/docs-mcp")
	mr_frame({Event{kind = .Key_Down, key = .Tab}}, 1.0 / 60)
	mr_type("DOCS_TOKEN=made-up")
	mr_move(10, 10)
	mr_settle(10)
	mr_shot("mcp-other")
	mr_frame({Event{kind = .Key_Down, key = .Escape}}, 1.0 / 60) // closes the form, not Settings
	mr_settle(3)
	r = p.row_r[1]
	mr_move(r.x + r.w * 0.5, r.y + r.h * 0.5)
	mr_settle(3)

	// Renaming a row in place.
	mr_click(m.x + m.w * 0.5, m.y + m.h * 0.5)
	mr_settle(3)
	ri := p.menu_item_r[0]
	mr_click(ri.x + 10, ri.y + 10)
	mr_move(10, 10)
	mr_settle(10)
	mr_shot("mcp-rename")
	mr_frame({Event{kind = .Key_Down, key = .Escape}}, 1.0 / 60)

	// Obsidian inline vault-folder form.
	mcpx_settings_open_form("obsidian")
	field_clear(&g_mcpx_fields[1])
	field_append_text(&g_mcpx_fields[1], "/Users/alex/Notes/Work")
	mr_move(10, 10)
	mr_settle(10)
	mr_shot("mcp-obsidian-form")
	mr_frame({Event{kind = .Key_Down, key = .Escape}}, 1.0 / 60)
	mr_settle(3)

	// WhatsApp just added: its helper is being downloaded.
	mr_event(`{"ev":"mcpx","only_diri":false,"compact":false,"port":49321,"servers":[{"id":"m1","name":"Slack — Team A","slug":"slack-team-a","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""},{"id":"m6","name":"WhatsApp","slug":"whatsapp","preset":"whatsapp","url":"","enabled":true,"auth":"qr","signed_in":false,"status":"idle","tools":0,"error":""}],"qr":{"preset":"whatsapp","server":"m6","status":"starting","code":""},"downloading":"whatsapp","activity":[]}`)
	mr_move(10, 10)
	mr_settle()
	mr_shot("mcp-whatsapp-downloading")

	// WhatsApp QR pairing inline view.
	mr_event(`{"ev":"mcpx","only_diri":false,"compact":false,"port":49321,"servers":[{"id":"m1","name":"Slack — Team A","slug":"slack-team-a","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""},{"id":"m6","name":"WhatsApp","slug":"whatsapp","preset":"whatsapp","url":"","enabled":true,"auth":"qr","signed_in":false,"status":"idle","tools":0,"error":""}],"qr":{"preset":"whatsapp","server":"m6","status":"qr","code":"2@mock-whatsapp-pairing-token-for-diri-screenshot-rendering-only"},"activity":[]}`)
	mr_move(10, 10)
	mr_settle()
	mr_shot("mcp-whatsapp-qr")

	// Telegram API credentials inline step.
	mr_event(`{"ev":"mcpx","only_diri":false,"compact":false,"port":49321,"servers":[{"id":"m1","name":"Slack — Team A","slug":"slack-team-a","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""},{"id":"m7","name":"Telegram","slug":"telegram","preset":"telegram","url":"","enabled":true,"auth":"qr","signed_in":false,"has_creds":false,"status":"idle","tools":0,"error":""}],"activity":[]}`)
	mcpx_settings_open_tg_creds("m7")
	field_append_text(&g_mcpx_fields[4], "28491042")
	mr_move(10, 10)
	mr_settle()
	mr_shot("mcp-telegram-creds")
	mr_frame({Event{kind = .Key_Down, key = .Escape}}, 1.0 / 60)

	// Telegram QR pairing inline view.
	mr_event(`{"ev":"mcpx","only_diri":false,"compact":false,"port":49321,"servers":[{"id":"m1","name":"Slack — Team A","slug":"slack-team-a","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""},{"id":"m7","name":"Telegram","slug":"telegram","preset":"telegram","url":"","enabled":true,"auth":"qr","signed_in":false,"has_creds":true,"status":"idle","tools":0,"error":""}],"qr":{"preset":"telegram","server":"m7","status":"qr","code":"tg://login?token=mock-telegram-pairing-token-for-diri-screenshot-only"},"activity":[]}`)
	mr_move(10, 10)
	mr_settle()
	mr_shot("mcp-telegram-qr")

	// Telegram 2FA Cloud Password inline prompt (masked).
	mr_event(`{"ev":"mcpx","only_diri":false,"compact":false,"port":49321,"servers":[{"id":"m1","name":"Slack — Team A","slug":"slack-team-a","preset":"slack","url":"https://mcp.slack.com/mcp","enabled":true,"auth":"oauth","signed_in":true,"status":"ready","tools":23,"error":""},{"id":"m7","name":"Telegram","slug":"telegram","preset":"telegram","url":"","enabled":true,"auth":"qr","signed_in":false,"has_creds":true,"status":"idle","tools":0,"error":""}],"qr":{"preset":"telegram","server":"m7","status":"password_needed","code":"","hint":"favorite city"},"activity":[]}`)
	field_append_text(&g_mcpx_fields[6], "hunter2")
	mr_move(10, 10)
	mr_settle()
	mr_shot("mcp-telegram-2fa")
	mr_event(list)

	g_app.dark_mode = false
	mr_settle()
	mr_shot("mcp-list-light")
	g_app.dark_mode = true
	for l in ([]Locale{.ES, .ZH, .JA, .KO}) {
		g_app.locale = l
		mr_settle()
		mr_shot(fmt.tprintf("mcp-list-%v", l))
	}
	// /mcp quick-connect palette over the main window (dark, light, and pasted-URL search).
	g_app.locale = .EN
	for _ in 0 ..< 3 do mr_frame({Event{kind = .Key_Down, key = .Escape}}, 1.0 / 60)
	mr_settle()
	mcpx_palette_open(&g_app)
	mr_move(10, 10)
	mr_settle()
	mr_shot("mcp-palette")
	g_app.dark_mode = false
	mr_settle()
	mr_shot("mcp-palette-light")
	g_app.dark_mode = true
	mr_type("https://mcp.example.com/mcp")
	mr_settle(10)
	mr_shot("mcp-palette-url")
	mcpx_palette_close(&g_app)
	mr_settle(5)

	// An agent asking to change the list (mcpx_ask.odin), over the main window.
	g_app.locale = .EN
	for _ in 0 ..< 3 do mr_frame({Event{kind = .Key_Down, key = .Escape}}, 1.0 / 60)
	mr_settle()
	ask :: proc(line: string) {
		v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		mcpx_ask_client_apply(v.(json.Object))
	}
	ask(`{"ev":"mcpx_ask","asks":[{"id":"a1","kind":"add","name":"Slack — Team B","to":"","target":"https://mcp.slack.com/mcp","local":false,"from":"Triage the support inbox"}]}`)
	mr_move(10, 10)
	mr_settle()
	mr_shot("mcp-ask-add")
	ask(`{"ev":"mcpx_ask","asks":[{"id":"a2","kind":"add","name":"docs-mcp","to":"","target":"npx -y @acme/docs-mcp --root /Users/me/work/acme-docs","local":true,"from":"Write the release notes"}]}`)
	mr_settle()
	mr_shot("mcp-ask-local")
	ask(`{"ev":"mcpx_ask","asks":[{"id":"a3","kind":"whatsapp_send","name":"Alex Rivera","to":"message","target":"On my way now — grabbing coffee first, see you in 10.","local":false,"from":"Reply to Alex"}]}`)
	mr_settle()
	mr_shot("mcp-ask-whatsapp")
	ask(`{"ev":"mcpx_ask","asks":[{"id":"a4","kind":"imessage_send","name":"Alex Rivera (iMessage;-;+15550001111)","to":"message","target":"On my way now — grabbing coffee first, see you in 10.","local":false,"from":"Reply to Alex"}]}`)
	mr_settle()
	mr_shot("mcp-ask-imessage")
	ask(`{"ev":"mcpx_ask","asks":[{"id":"a5","kind":"imessage_send","name":"Alex Rivera (iMessage;-;+15550001111)","to":"file","target":"/Users/me/Documents/roadmap.pdf — Q4 milestones","local":false,"from":"Send the roadmap"}]}`)
	mr_settle()
	mr_shot("mcp-ask-imessage-file")
	ask(`{"ev":"mcpx_ask","asks":[{"id":"a6","kind":"telegram_send","name":"Alex Rivera (123456789)","to":"message","target":"Shipped the build — ready for review whenever you have a minute.","local":false,"from":"Reply on Telegram"}]}`)
	mr_settle()
	mr_shot("mcp-ask-telegram")
	g_app.skin = .Cobalt_01
	mr_settle()
	mr_shot("mcp-ask-imessage-cobalt")
	g_app.skin = .Default
	ask(`{"ev":"mcpx_ask","asks":[{"id":"a6","kind":"obsidian_write","name":"Work — Projects/Roadmap.md","to":"append","target":"## Decisions\n- Q4 launch targets macOS, Linux, and Windows","local":false,"from":"Update project roadmap"}]}`)
	mr_settle()
	mr_shot("mcp-ask-obsidian-write")
	ask(`{"ev":"mcpx_ask","asks":[{"id":"a7","kind":"obsidian_write","name":"Work — Archive/Old Draft.md","to":"delete","target":"Moves this note to the vault's .trash folder.","local":false,"from":"Clean up stale drafts"}]}`)
	mr_settle()
	mr_shot("mcp-ask-obsidian-delete")
	g_app.skin = .Cobalt_01
	mr_settle()
	mr_shot("mcp-ask-obsidian-cobalt")
	g_app.skin = .Default
	g_app.dark_mode = false
	mr_settle()
	mr_shot("mcp-ask-local-light")
	g_app.dark_mode = true
	ask(`{"ev":"mcpx_ask","asks":[]}`)
	fmt.printf("rendered into %s\n", out)
	return 0
}
