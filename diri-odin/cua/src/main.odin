package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI-CUA — NATIVE ODIN UNIFIED COMPUTER-USE ENGINE
//
// CLI Entrypoints (100% compatible with Diri Odin's computer_use.odin probes):
//   diri-cua --version
//   diri-cua list-tools
//   diri-cua call check_permissions {}
//   diri-cua mcp
//   diri-cua surfaces [filter]
//   diri-cua observe <surface_id> [tree|diff|vision]
//   diri-cua bench
// ═════════════════════════════════════════════════════════════════════════════

run_parallel_bench :: proc() {
	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)

	// Populate 10 parallel surfaces: 8 background Chrome tabs (including a 10-field bank form),
	// 1 TikTok macOS app surface, and 1 iPhone Mirroring surface.
	bank_fields := [11]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.10, 0.4, 0.05}, label = "First name", native_id = 101},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.16, 0.4, 0.05}, label = "Last name", native_id = 102},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.22, 0.4, 0.05}, label = "Email address", native_id = 103},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.28, 0.4, 0.05}, label = "Routing number", native_id = 104},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.34, 0.4, 0.05}, label = "Account number", native_id = 105},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.40, 0.4, 0.05}, label = "Amount USD", native_id = 106},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.46, 0.4, 0.05}, label = "Recipient name", native_id = 107},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.52, 0.4, 0.05}, label = "Bank name", native_id = 108},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.58, 0.4, 0.05}, label = "Reference memo", native_id = 109},
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.64, 0.4, 0.05}, label = "Postal code", native_id = 110},
		{role = .Button,     flags = {.Enabled, .Focusable},            bounds = {0.1, 0.75, 0.2, 0.06}, label = "Continue", native_id = 111},
	}

	for i := 0; i < 10; i += 1 {
		kind := Surface_Kind.Mock_Surface
		sid := fmt.tprintf("mock:agent-%d", i)
		title := i == 8 ? "TikTok — For You" : (i == 9 ? "iPhone Mirroring" : fmt.tprintf("Chrome Tab #%d — Wire Transfer", 40 + i))
		registry_add_mock(&reg, sid, kind, title, "https://bank.example/wire", bank_fields[:])
	}

	payload := [10]Data_Entry{
		{"first_name", "Alex"},
		{"last_name", "Rivera"},
		{"email", "alex@example.com"},
		{"routing", "021000021"},
		{"account", "9876543210"},
		{"amount", "1250.00"},
		{"recipient", "Acme Corp"},
		{"bank_name", "First National"},
		{"memo", "Invoice #4821"},
		{"postal_code", "94107"},
	}

	t0 := time.now()
	total_fills := 0
	for i := 0; i < 10; i += 1 {
		sid := fmt.tprintf("mock:agent-%d", i)
		aid := fmt.tprintf("agent-%d", i)
		rep := brain_run_task(&reg, &sm, sid, aid, "Fill the wire transfer form and stop before confirmation", payload[:], 8, context.temp_allocator)
		total_fills += rep.batch_fills
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	rss_mb := f64(cua_hal_process_rss_bytes()) / (1024.0 * 1024.0)

	fmt.printf("diri-cua %s — 10-parallel-agent benchmark\n", DIRI_CUA_VERSION)
	fmt.printf("  active_sessions: %d\n", session_active_count(&sm))
	fmt.printf("  fields_filled:   %d (10 agents x 10 fields)\n", total_fills)
	fmt.printf("  total_time_ms:   %.2f ms (%.3f ms / agent)\n", elapsed_ms, elapsed_ms / 10.0)
	fmt.printf("  process_rss_mb:  %.2f MiB (hard ping-pong arenas)\n", rss_mb)
	fmt.printf("  llama_available: %s\n", cua_llama_is_available() ? "yes" : "no")
}

main :: proc() {
	cua_ignore_sigpipe()
	args := os.args
	if len(args) < 2 {
		fmt.println("Usage: diri-cua [--version | list-tools | call <tool> <json> | mcp [--text-only] | surfaces | observe | bench]")
		return
	}

	cmd := args[1]
	// Started by a browser for the Diri extension (ext_host.odin).
	if strings.has_prefix(cmd, "chrome-extension://") do os.exit(ext_host_main(cmd))
	switch cmd {
	case "browser-setup":
		open_page := false
		browser_override := ""
		for i := 2; i < len(args); i += 1 {
			if args[i] == "--open" do open_page = true
			else if args[i] == "--browser" && i + 1 < len(args) {
				i += 1
				browser_override = args[i]
			}
		}
		os.exit(ext_setup_main(open_page, browser_override))
	case "browser-repair":
		fmt.println(ext_repair())
		return
	case "browser-status":
		fmt.println(ext_status_json())
		return

	case "--version", "-v", "version":
		fmt.printf("diri-cua %s\n", DIRI_CUA_VERSION)
		return

	case "list-tools":
		txt := mcp_tool_catalog_text(context.temp_allocator)
		fmt.print(txt)
		return

	case "bench":
		run_parallel_bench()
		return

	case "selftest-cursor":
		run_cursor_selftest()
		return

	case "selftest-track":
		run_track_selftest()
		return

	case "render-rim":
		os.exit(run_render_rim(os.args[2:]))

	case "render-confirm":
		if len(args) >= 4 {
			ok_l := cua_hal_overlay_render_confirm_png(strings.clone_to_cstring(args[2], context.temp_allocator), false)
			ok_d := cua_hal_overlay_render_confirm_png(strings.clone_to_cstring(args[3], context.temp_allocator), true)
			os.exit(ok_l && ok_d ? 0 : 1)
		}
		fmt.eprintln("Usage: diri-cua render-confirm <light.png> <dark.png>")
		os.exit(1)
	}

	if code := run_cua_command(cmd, args); code != 0 {
		os.exit(code)
	}
}

// Runs stateful CLI/MCP subcommands inside a function scope so every `defer`
// (especially `cua_hal_damage_shutdown` draining ScreenCaptureKit streams and
// `recorder_destroy` joining background capture threads) always executes
// before `os.exit` tears down the process and its XPC connections.
run_cua_command :: proc(cmd: string, args: []string) -> int {
	reg: Surface_Registry
	sm: Session_Manager
	skills: Skill_Engine
	rec: Recorder_State
	watches: Watch_Registry
	repl: Repl_State
	registry_init(&reg, mock_only = false)
	session_manager_init(&sm, enable_overlay = true)
	skills_init(&skills)
	recorder_init(&rec)
	watch_registry_init(&watches)
	repl_init(&repl)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	defer skills_destroy(&skills)
	defer recorder_destroy(&rec)
	defer watch_registry_destroy(&watches)
	defer repl_destroy(&repl)
	defer cua_hal_virtual_display_remove_all()
	defer stream_shutdown_all()
	defer cua_live_shm_shutdown()
	defer cua_hal_damage_shutdown()

	// Each chat runs its own `diri-cua mcp`; Diri passes the agent's icon colour so the cursor
	// matches the sidebar (Claude coral, Gemini blue). Monochrome brands get the neutral colour.
	sm.tint = parse_tint_hex(os.get_env(TINT_ENV, context.temp_allocator))
	// Default motor profile for this process; a per-call `motor` on cua_act overrides it.
	cua_hal_set_motor(i32(parse_motor_mode(os.get_env(MOTOR_ENV, context.temp_allocator))))

	ctx := Mcp_Context{reg = &reg, sm = &sm, skills = &skills, rec = &rec, watches = &watches, repl = &repl}
	defer delete(ctx.last_surface)

	switch cmd {
	case "mcp":
		for i := 2; i < len(args); i += 1 {
			if args[i] == "--text-only" {
				ctx.text_only = true
			}
		}
		if cua_hal_gui_session_available() {
			// AppKit (the agent cursor) needs the main thread's run loop; MCP stdio moves to a
			// worker. The loop sleeps in the kernel while idle.
			worker := thread.create_and_start_with_poly_data(&ctx, proc(c: ^Mcp_Context) {
				mcp_run_stdio(c)
				cua_hal_overlay_quit_main_loop()
			})
			cua_hal_overlay_run_main_loop()
			thread.join(worker)
			thread.destroy(worker)
		} else {
			sm.overlay_on = false
			mcp_run_stdio(&ctx)
		}
		stream_shutdown_all()
		ab_shutdown()
		remote_cua_shutdown_all()
		ext_disconnect()
		coord_release_all()
		return 0

	case "call":
		if len(args) < 3 {
			fmt.eprintln("Usage: diri-cua call <tool> [json_args]")
			return 1
		}
		defer remote_cua_shutdown_all()
		tool := args[2]
		raw_json := len(args) >= 4 ? args[3] : "{}"
		targs: json.Object
		if val, perr := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator); perr == .None {
			if obj, ok := val.(json.Object); ok {
				targs = obj
			}
		}
		payload, is_err := mcp_dispatch_tool(&ctx, tool, targs, context.temp_allocator)
		fmt.println(payload)
		cua_hal_focus_watch_settle(350) // this process ends here, and its focus guard with it
		return is_err ? 1 : 0

	case "bootstrap":
		if len(args) < 3 {
			fmt.eprintln("Usage: diri-cua bootstrap <ssh_host>")
			return 1
		}
		rbin, berr := remote_cua_ensure_bootstrapped(args[2], context.temp_allocator)
		if len(berr) > 0 {
			fmt.eprintln(berr)
			return 1
		}
		fmt.println(rbin)
		return 0

	case "surfaces":
		filter := len(args) >= 3 ? args[2] : ""
		list := registry_list_surfaces(&reg, &sm, filter, context.temp_allocator)
		for info in list {
			fmt.printf("%-22s %-14s %s (%s)\n", info.id, surface_kind_str(info.kind), info.title, info.app_or_url)
		}
		return 0

	case "observe":
		if len(args) < 3 {
			fmt.eprintln("Usage: diri-cua observe <surface_id> [tree|diff|vision]")
			return 1
		}
		mode := Observe_Mode.Tree
		if len(args) >= 4 {
			switch args[3] {
			case "diff":   mode = .Diff
			case "vision": mode = .Vision
			}
		}
		text, err := registry_observe(&reg, &sm, args[2], "cli", mode, 120, context.temp_allocator)
		if len(err) > 0 {
			fmt.eprintln(err)
			return 1
		}
		fmt.print(text)
		return 0

	case:
		fmt.eprintf("Unknown command: %s\n", cmd)
		return 1
	}
}
