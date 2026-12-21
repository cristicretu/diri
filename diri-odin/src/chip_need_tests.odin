package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The composer's model name when Claude is signed out or not installed, through the real app_frame
// (headless Metal): what it says, what a click and Return do, in both themes and the narrowest
// window. Nothing signs in or installs: chip_need.odin only notes what it would have run.
// DIRI_CHIP_PNG=<dir> also writes the frames.
@(test)
test_chip_need_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/chip-need-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_CHIP_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.beh.overlay_count = 0
		composer_blur_frame_begin()
		g_app.dark_mode = true
		g_chip_acted = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	acp_test_pin_none()
	defer acp_test_unlock_dirs()
	if !sc_reset(t, home) do return

	prev := models_bank_published()
	defer models_bank_publish(prev)
	bank :: proc(claude: Model_Provider_Status) -> ^Model_Bank {
		per: [Agent_Provider][dynamic]Model_Entry
		for p in Agent_Provider do per[p] = make([dynamic]Model_Entry, 0, 4, context.temp_allocator)
		// Signed out or gone, its models are only names for the chats that used them.
		append(&per[.Claude], Model_Entry{id = "claude-opus-5-5", label = "Claude Opus 5.5", provider = .Claude, listed = claude == .Ok, efforts = {.Low, .Medium, .High, .XHigh, .Max}})
		append(&per[.Codex], Model_Entry{id = "gpt-6.3-astra", label = "GPT-6.3-Astra", provider = .Codex, listed = true, efforts = {.Low, .Medium, .High}})
		st := [Agent_Provider]Model_Provider_Status{.Claude = claude, .Codex = .Ok, .Gemini = .Unavailable, .Grok = .Unavailable, .Acp = .Unavailable}
		return model_bank_build(&per, st, 1, runtime.heap_allocator())
	}
	banks := [Model_Provider_Status]^Model_Bank{}
	for s in Model_Provider_Status do banks[s] = bank(s)
	model_select_id(&g_app, "claude-opus-5-5")
	effort_clear()
	defer effort_clear()
	effort_choose(model_spec_by_id("claude-opus-5-5"), .High)

	W, H :: f32(1100), f32(760)
	frame :: proc(w, h: f32, events: ..Event) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), w, h, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
	}
	settle :: proc(w, h: f32, n := 30) {for _ in 0 ..< n do frame(w, h)}
	shot :: proc(name: string, w, h: f32) {
		if len(g_sc.png) == 0 do return
		bg := g_sc.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s.png", g_sc.png, name), context.temp_allocator), g_sc.qc, w, h, &bg[0])
	}
	click :: proc(r: Rect, w, h: f32) {
		x, y := r.x + 40, r.y + r.h * 0.5
		frame(w, h, Event{kind = .Mouse_Move, x = x, y = y})
		frame(w, h, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		frame(w, h, Event{kind = .Mouse_Up, x = x, y = y})
		settle(w, h, 12)
	}

	// 1. What it says, in each state. Loading and a working CLI show the model, as before.
	spec := model_spec_by_id("claude-opus-5-5")
	want := [Model_Provider_Status]Chip_Need{.Unknown = .None, .Ok = .None, .Empty = .None, .Unavailable = .Install, .Signed_Out = .Sign_In, .Failed = .None}
	for s in Model_Provider_Status {
		models_bank_publish(banks[s])
		c := model_chip(spec, true)
		testing.expectf(t, c.need == want[s], "%v: %v", s, c.need)
		testing.expect_value(t, model_chip(spec).need, Chip_Need.None) // only the composer in use says it
	}
	full, short := chip_need_text(.Claude, .Sign_In)
	testing.expect_value(t, full, "Sign in to Claude")
	testing.expect_value(t, short, "Sign in")
	full, _ = chip_need_text(.Claude, .Install)
	testing.expect_value(t, full, "Install Claude Code")
	full, _ = chip_need_text(.Codex, .Install)
	testing.expect_value(t, full, "Install Codex")
	testing.expect_value(t, chip_install_command(.Claude), ODIN_OS == .Windows ? "irm https://claude.ai/install.ps1 | iex" : "curl -fsSL https://claude.ai/install.sh | bash")
	testing.expect_value(t, chip_need_for(&g_app, .Grok), Chip_Need.None) // nothing of its own to run

	// The frames: in a chat and on the new-chat page, dark and light, wide and narrowest.
	chat := g_app.active_agent
	defer g_app.active_agent = chat
	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		for size in ([2][2]f32{{W, H}, {640, 420}}) {
			for page in ([2]string{"chat", "home"}) {
				g_app.active_agent = page == "chat" ? chat : -1
				for s in ([3]Model_Provider_Status{.Ok, .Signed_Out, .Unavailable}) {
					models_bank_publish(banks[s])
					settle(size.x, size.y, 40)
					btn := g_mln.trigger
					testing.expectf(t, btn.w > 0 && btn.x + btn.w < size.x, "%v %s %v: the chip is in the window (%v)", size, page, s, btn)
					if s != .Ok {
						text, w := chip_need_fit(.Claude, want[s], btn.w - COMPOSER_CHIP_LABEL_X - COMPOSER_CHIP_CHEV_W + 0.5)
						testing.expectf(t, w <= btn.w - COMPOSER_CHIP_LABEL_X - COMPOSER_CHIP_CHEV_W + 0.5, "%v %s: %q isn't cut", size, page, text)
						if size.x == W do testing.expectf(t, strings.has_suffix(text, "Claude") || strings.has_suffix(text, "Code"), "%s: %q in full", page, text)
					}
					shot(fmt.tprintf("chip-%s-%s-%.0f-%v", dark ? "dark" : "light", page, size.x, s), size.x, size.y)
				}
			}
		}
	}
	g_app.dark_mode = true
	g_app.active_agent = chat

	// 2. Signed out, a click signs in and the model line stays shut.
	models_bank_publish(banks[.Signed_Out])
	settle(W, H)
	g_chip_acted = {}
	click(g_mln.trigger, W, H)
	testing.expect_value(t, g_chip_acted.n, 1)
	testing.expect_value(t, g_chip_acted.need, Chip_Need.Sign_In)
	testing.expect_value(t, g_chip_acted.prov, Agent_Provider.Claude)
	testing.expect(t, !behavior_is_open(&g_app.beh, ID_MODE_MENU), "the model line doesn't open")

	// Once the CLI says Ok, the model is back and a click opens the model line.
	models_bank_publish(banks[.Ok])
	settle(W, H)
	click(g_mln.trigger, W, H)
	testing.expect_value(t, g_chip_acted.n, 1)
	testing.expect(t, behavior_is_open(&g_app.beh, ID_MODE_MENU), "the model line opens")
	frame(W, H, Event{kind = .Key_Down, key = .Escape})
	settle(W, H)
	g_app.beh.overlay_count = 0

	// 3. Not installed, a click shows the command in full; Esc leaves it, Return runs it.
	models_bank_publish(banks[.Unavailable])
	settle(W, H)
	click(g_mln.trigger, W, H)
	testing.expect(t, chip_confirm_on_top(&g_app), "the install question is up")
	testing.expect(t, !behavior_is_open(&g_app.beh, ID_MODE_MENU), "the model line doesn't open")
	settle(W, H)
	shot("chip-install-question-dark", W, H)
	frame(W, H, Event{kind = .Key_Down, key = .Escape})
	settle(W, H, 5)
	testing.expect(t, !chip_confirm_on_top(&g_app), "Esc closes it")
	testing.expect_value(t, g_chip_acted.n, 1)
	g_app.dark_mode = false
	click(g_mln.trigger, W, H)
	settle(W, H)
	shot("chip-install-question-light", W, H)
	g_app.dark_mode = true
	frame(640, 420)
	settle(640, 420)
	shot("chip-install-question-640", 640, 420)
	frame(W, H, Event{kind = .Key_Down, key = .Enter})
	settle(W, H, 5)
	testing.expect(t, !chip_confirm_on_top(&g_app), "Return answers it")
	testing.expect_value(t, g_chip_acted.n, 2)
	testing.expect_value(t, g_chip_acted.need, Chip_Need.Install)
	testing.expect_value(t, g_chip_acted.cmd, chip_install_command(.Claude))

	// 4. Return on the new-chat page while signed out: nothing is sent, the words stay, sign-in starts.
	g_app.active_agent = -1
	models_bank_publish(banks[.Signed_Out])
	settle(W, H)
	field_clear(&g_app.composer_field)
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	words := "Find out why two sign-ins log one out"
	ev := Event{kind = .Text, text_len = i32(len(words))}
	copy(ev.text[:], words)
	frame(W, H, ev)
	settle(W, H, 3)
	testing.expect_value(t, field_str(&g_app.composer_field), words)
	n := g_app.agent_count
	frame(W, H, Event{kind = .Key_Down, key = .Enter})
	settle(W, H, 5)
	testing.expect_value(t, field_str(&g_app.composer_field), words)
	testing.expect_value(t, g_app.agent_count, n)
	testing.expect_value(t, g_chip_acted.n, 3)
	testing.expect_value(t, g_chip_acted.need, Chip_Need.Sign_In)
	// A message to another agent still goes.
	testing.expect(t, !chip_need_stops_send(&g_app, "@codex look at this"))
	field_clear(&g_app.composer_field)
}

// A new need eases the chip's width there, so the permission and schedule beside it slide; another
// model is taken at once.
@(test)
test_chip_need_width_eases :: proc(t: ^testing.T) {
	_ = chip_eased_w(.None, 100) // where it starts
	g_chip_motion = true
	defer g_chip_motion = false
	testing.expect_value(t, chip_eased_w(.None, 90), 90) // another model: at once
	testing.expect_value(t, chip_eased_w(.Sign_In, 120), 90) // on its way
	testing.expect(t, chip_settling())
	for _ in 0 ..< 60 do _ = chip_need_tick(&g_app, true, 1.0 / 60)
	testing.expect_value(t, chip_eased_w(.Sign_In, 120), 120)
	testing.expect(t, !chip_settling())
	g_chip_motion = false
	testing.expect_value(t, chip_eased_w(.None, 90), 90) // reduced motion: at once
}
