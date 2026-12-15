package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"

// The model picker with an agent that has models of its own, and ⌘K › Agents, through the real
// app_frame (headless Metal). DIRI_MODELS_PNG=<dir> also writes the frames.
@(test)
test_agent_models_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/agent-models-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/bin", home))
	defer {wl_remove_tree(home); delete(home)}
	for b in ([?]string{"goose", "droid", "copilot", "my-agent"}) {
		p := fmt.tprintf("%s/bin/%s", home, b)
		_ = os.write_entire_file(p, "#!/bin/sh\n")
		_ = os.chmod(p, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
	png, has_png := os.lookup_env("DIRI_MODELS_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	bin := fmt.aprintf("%s/bin", home) // frames clear temp memory
	defer delete(bin)
	acp_test_lock_dirs(bin)
	defer acp_test_unlock_dirs()
	defer {
		g_acp_search_dirs_override = {"/nonexistent"}
		_ = models_reload_acp()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)

	// Goose and Factory Droid: agents no other test gives models.
	list := make([dynamic]Acp_Model, context.temp_allocator)
	append(&list, Acp_Model{id = "zen/big-pickle", name = "Zen/Big Pickle"}, Acp_Model{id = "zen/glm-5.3", name = "Zen/GLM-5.3"})
	for i in 0 ..< 40 do append(&list, Acp_Model{id = fmt.tprintf("zen/model-%d", i), name = fmt.tprintf("Zen/Nemotron %d Ultra with a long name", i)})
	append(&list, Acp_Model{id = "local/qwen", name = "My server/Qwen 4 Coder"})
	acp_models_keep("goose", list[:])
	if !sc_reset(t, home) do return
	_ = models_reload_acp()
	row := model_row_by_id("acp:goose")
	if !testing.expect(t, row >= 0, "Goose is in the list") do return

	open :: proc() {
		g_app.beh.overlay_count = 0
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_MODE_MENU, kind = .Dropdown, roving_count = i32(len(model_catalog_slice())), roving_index = i32(model_row_by_id(model_selected_id()))})
		model_picker_open_reset(&g_app)
		sc_settle()
	}
	typed :: proc(s: string) {
		ev := Event{kind = .Text, text_len = i32(len(s))}
		copy(ev.text[:], s)
		sc_frame(ev)
		sc_settle(3)
	}
	open()
	sc_shot("01-claude")
	model_picker_highlight(model_catalog_slice(), "acp:goose")
	sc_settle(20)
	sc_shot("02-goose")
	sc_key(.Right) // into Goose's own models: back row, then the first of them
	sc_key(.Down)
	testing.expect_value(t, g_picker.at, 2)
	testing.expect_value(t, g_picker.agent, "acp:goose")
	typed("qwe")
	sc_shot("03-search")
	sc_key(.Enter)
	testing.expect_value(t, model_selected_id(), "acp:goose/local/qwen")
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	testing.expect_value(t, model_current(&g_app).label, "Qwen 4 Coder")
	sc_shot("04-picked")
	// It opens where the choice is; Escape clears the search first, then closes.
	open()
	testing.expect(t, g_picker.scroll > 0 && g_picker.agent == "acp:goose")
	sc_shot("05-opened-at-choice")
	typed("nothing like it")
	sc_shot("06-no-match")
	sc_key(.Enter)
	testing.expect_value(t, g_app.beh.overlay_count, 1)
	sc_key(.Escape)
	testing.expect(t, g_app.beh.overlay_count == 1 && g_picker.qn == 0)
	sc_key(.Escape)
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	// The agent alone, with the keyboard: back out of its models, then Enter on it.
	open()
	sc_key(.Left)
	testing.expect_value(t, g_picker.agent, "")
	sc_key(.Enter)
	testing.expect_value(t, model_selected_id(), "acp:goose")
	g_app.dark_mode = false
	open()
	sc_shot("07-light")
	g_app.dark_mode = true
	g_app.beh.overlay_count = 0

	// ⌘K › Agents.
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, initial_focus_id = ID_CMD_INPUT, roving_count = 1})
	typed("agent")
	sc_shot("10-command")
	agents_page_enter(&g_app)
	sc_settle()
	sc_shot("11-agents-empty")
	typed("no-such-agent acp")
	sc_shot("12-not-found")
	sc_key(.Enter)
	testing.expect(t, len(custom_agents()) == 0 && agents_page_active(&g_app), "the page stays")
	field_clear(&g_app.cmd_field)
	typed("my-agent acp --fast")
	sc_shot("13-found")
	sc_key(.Enter)
	testing.expect(t, len(custom_agents()) == 1 && g_app.beh.overlay_count == 0)
	testing.expect_value(t, model_selected_id(), "acp:my-agent")
	testing.expect_value(t, model_current(&g_app).label, "my-agent")
	open()
	sc_shot("14-in-picker")
	g_app.beh.overlay_count = 0
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, initial_focus_id = ID_CMD_INPUT, roving_count = 1})
	agents_page_enter(&g_app)
	sc_settle()
	sc_shot("15-added")
	sc_key(.Enter)
	testing.expect_value(t, len(custom_agents()), 0)
}
