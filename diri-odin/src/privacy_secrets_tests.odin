package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Builds synthetic test keys at runtime so static secret scanners never mistake test fixtures for live keys.
@(private = "file")
ps_join :: proc(a, b: string) -> string {
	return strings.concatenate({a, b}, context.temp_allocator)
}

@(test)
test_secret_pattern_detection_and_false_positives :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	defer {
		composer_secrets_clear()
		composer_paste_clear()
		field_clear(&g_app.composer_field)
	}
	composer_secrets_clear()
	composer_paste_clear()
	field_clear(&g_app.composer_field)

	// 1. Single-key detection across providers.
	Case :: struct {
		prefix: string,
		body:   string,
		label:  string,
	}
	cases := [?]Case{
		{"sk-ant-",     "api03-9K7mP2qR4vW8xY1zA3bC5dE6fG9f2a",       "ANTHROPIC_API_KEY"},
		{"sk-proj-",    "7H4nQ9tM2wX5cB8vL1kJ3pR6sT4d1e",             "OPENAI_API_KEY"},
		{"sk-",         "9M2pQ4rS6tU8vW0xY2zA4bC6dE8fG0hI",           "OPENAI_API_KEY"},
		{"sk_live_",    "51N8kP2qR7vW9xY3zA6bC1dE4fG",                "STRIPE_SECRET_KEY"},
		{"ghp_",        "8K3mN6pQ9rS2tU5vW8xY1zA4bC7dE0fG8b1c",       "GITHUB_TOKEN"},
		{"gho_",        "4J7kL0mN3pQ6rS9tU2vW5xY8zA1bC4dE",           "GITHUB_TOKEN"},
		{"github_pat_", "11ABCDEFG0123456789_aBcDeFgHiJkLmNoPqRsTuV", "GITHUB_TOKEN"},
		{"xoxb-",       "123456789012-987654321098-aBcDeFgHiJkLmNoP", "SLACK_BOT_TOKEN"},
		{"xoxp-",       "234567890123-876543210987-zYxWvUtSrQpOnMlK", "SLACK_TOKEN"},
		{"AIza",        "SyD9kL2mN5pQ8rS1tU4vW7xY0zA3bC6dE9fG2hI",    "GOOGLE_API_KEY"},
		{"AKIA",        "7K9M2P4Q8R1S5T3V",                           "AWS_ACCESS_KEY_ID"},
		{"glpat-",      "7xK9mP2qR5vW8yB1nC4d",                       "GITLAB_TOKEN"},
		{"hf_",         "9K2mN5pQ8rS1tU4vW7xY0zA3bC6dE9fG",           "HF_TOKEN"},
	}
	for c in cases {
		raw := ps_join(c.prefix, c.body)
		hits := secret_detect_spans(raw, context.temp_allocator)
		testing.expectf(t, len(hits) == 1, "expected 1 hit for %s, got %d", c.label, len(hits))
		if len(hits) == 1 {
			testing.expect_value(t, hits[0].label, c.label)
			testing.expect_value(t, raw[hits[0].val_start:hits[0].val_end], raw)
		}
	}

	// 2. Bearer token detection.
	bearer_val := ps_join("eyJhbGciOiJIUzI1NiJ9.", "k9M2pQ4rS6tU8vW0xY2zA4bC6dE8fG0hI.sig7xK9")
	bearer_line := ps_join("Authorization: Bearer ", bearer_val)
	bhits := secret_detect_spans(bearer_line, context.temp_allocator)
	testing.expect_value(t, len(bhits), 1)
	if len(bhits) == 1 {
		testing.expect_value(t, bhits[0].label, "BEARER_TOKEN")
		testing.expect_value(t, bearer_line[bhits[0].val_start:bhits[0].val_end], bearer_val)
	}

	// 3. Multiple keys pasted together become individual chips without dumping raw text into composer_field.
	k_ant := ps_join("sk-ant-", "api03-9K7mP2qR4vW8xY1zA3bC5dE6fG9f2a")
	k_gh := ps_join("ghp_", "8K3mN6pQ9rS2tU5vW8xY1zA4bC7dE0fG8b1c")
	multi := fmt.tprintf("%s\n%s\n", k_ant, k_gh)
	chipped, applied := composer_paste_text(&g_app, multi, false)
	testing.expect(t, chipped && applied, "multi-key paste chips cleanly")
	testing.expect_value(t, g_app.composer_field.len, 0)
	testing.expect_value(t, g_secret_chips.n, 2)
	testing.expect_value(t, secret_chip_label(&g_secret_chips.chips[0]), "ANTHROPIC_API_KEY")
	testing.expect_value(t, secret_chip_preview(&g_secret_chips.chips[0]), "sk-ant-••••9f2a")
	testing.expect_value(t, secret_chip_label(&g_secret_chips.chips[1]), "GITHUB_TOKEN")
	testing.expect_value(t, secret_chip_preview(&g_secret_chips.chips[1]), "ghp_••••8b1c")

	// 4. .env block with mixed secret and non-secret lines.
	composer_secrets_clear()
	field_clear(&g_app.composer_field)
	env_block := fmt.tprintf(
		"# local env\nNODE_ENV=production\nPORT=3000\nCOMMIT_SHA=e3b0c44298fc1c149afbf4c8996fb92427ae41e4\nexport MY_CLAUDE_KEY=%s\nWEBHOOK_SIGNING_SECRET=\"%s\"\n",
		k_ant,
		ps_join("whsec_", "9K2mN5pQ8rS1tU4vW7xY0zA3bC6dE9fG"),
	)
	env_hits := secret_detect_spans(env_block, context.temp_allocator)
	testing.expect_value(t, len(env_hits), 2)
	if len(env_hits) == 2 {
		testing.expect_value(t, env_hits[0].label, "MY_CLAUDE_KEY")
		testing.expect_value(t, env_hits[1].label, "WEBHOOK_SIGNING_SECRET")
	}

	// 5. Embedded key in prose keeps prose readable with [LABEL] and zero raw key bytes in editor.
	composer_secrets_clear()
	field_clear(&g_app.composer_field)
	prose_with_key := fmt.tprintf("Please configure %s in staging.", k_ant)
	c_prose, ok_prose := composer_paste_text(&g_app, prose_with_key, false)
	testing.expect(t, c_prose && ok_prose, "embedded key chipped")
	testing.expect_value(t, g_secret_chips.n, 1)
	testing.expect_value(t, field_str(&g_app.composer_field), "Please configure [ANTHROPIC_API_KEY] in staging.")
	testing.expect(t, !strings.contains(field_str(&g_app.composer_field), k_ant), "raw secret never entered composer field")

	// 6. False-positive checks: ordinary prose, UUIDs, git SHAs, SHA-256 hashes, placeholders.
	safe_inputs := [?]string{
		"Refactor the renderer to batch quad uploads before commit.",
		"Session ID 550e8400-e29b-41d4-a716-446655440000 finished cleanly.",
		"Checked out commit e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 on main.",
		"Example format: sk-ant-xxxxxxxxxxxxxxxxxxxxxxxxxxxx or ghp_00000000000000000000000000000000",
		"API_KEY=your_api_key_placeholder_here\nPUBLIC_KEY=https://example.com/keys/public.pem\nDATABASE_URL=postgres://localhost:5432/dev\n",
		"disk-proj-9K7mP2qR4vW8xY1zA3bC5dE6fG9f2a is a disk label, not a key.",
	}
	for s in safe_inputs {
		hits := secret_detect_spans(s, context.temp_allocator)
		testing.expectf(t, len(hits) == 0, "false positive on %q (%d hits)", s, len(hits))
	}

	// 7. force_inline = true (⌘⇧V) explicitly bypasses secret chipping.
	composer_secrets_clear()
	field_clear(&g_app.composer_field)
	chipped_in, ok_in := composer_paste_text(&g_app, k_ant, true)
	testing.expect(t, !chipped_in && ok_in, "force_inline bypasses secret chip")
	testing.expect_value(t, g_secret_chips.n, 0)
	testing.expect_value(t, field_str(&g_app.composer_field), k_ant)
}

@(test)
test_secret_chips_storage_permissions_and_prompt_expansion :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-secret-test-*", context.temp_allocator)
	testing.expect(t, derr == nil, "temp home created")
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)
	defer {
		composer_secrets_clear()
		composer_paste_clear()
		field_clear(&g_app.composer_field)
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	composer_secrets_clear()
	field_clear(&g_app.composer_field)

	k1 := ps_join("sk-ant-", "api03-9K7mP2qR4vW8xY1zA3bC5dE6fG9f2a")
	k2 := ps_join("sk-ant-", "api03-2B4cD6eF8gH0jK2lM4nP6qR8sT1a2b")
	k3 := ps_join("ghp_", "8K3mN6pQ9rS2tU5vW8xY1zA4bC7dE0fG8b1c")

	// 1. Write two secrets with the SAME label -> must disambiguate on disk, never overwrite.
	p1, disp1, ok1 := secret_write_file("ANTHROPIC_API_KEY", k1, context.temp_allocator)
	p2, disp2, ok2 := secret_write_file("ANTHROPIC_API_KEY", k2, context.temp_allocator)
	testing.expect(t, ok1 && ok2, "both secrets saved")
	testing.expect(t, p1 != p2, "duplicate name disambiguated cleanly without overwriting")
	testing.expect(t, strings.has_suffix(disp1, "/.diri-odin/secrets/anthropic_api_key.secret"), "first filename")
	testing.expect(t, strings.has_suffix(disp2, "/.diri-odin/secrets/anthropic_api_key-2.secret"), "disambiguated second filename")

	// Verify exact file contents and strict owner-only permissions (0700 dir, 0600 file).
	b1, r1 := os.read_entire_file_from_path(p1, context.temp_allocator)
	b2, r2 := os.read_entire_file_from_path(p2, context.temp_allocator)
	testing.expect(t, r1 == nil && string(b1) == k1, "first secret preserved intact")
	testing.expect(t, r2 == nil && string(b2) == k2, "second secret saved intact")

	when ODIN_OS != .Windows {
		dir_fi, dir_err := os.stat(secret_dir_path(context.temp_allocator), context.temp_allocator)
		testing.expect(t, dir_err == nil && dir_fi.mode == {.Read_User, .Write_User, .Execute_User}, "secrets dir is 0700")
		f1_fi, f1_err := os.stat(p1, context.temp_allocator)
		testing.expect(t, f1_err == nil && f1_fi.mode == {.Read_User, .Write_User}, "secret file is 0600")
	}

	// Never touches daemon state.json.
	testing.expect(t, !os.exists(fmt.tprintf("%s/state.json", g_test_data_dir)), "never writes state.json")

	// 2. Chip actions: Rename, Paste as text, Backspace remove.
	idx_gh, ok_gh := composer_secret_chip_add("GITHUB_TOKEN", k3, "ghp_")
	testing.expect(t, ok_gh && idx_gh == 0, "added chip")
	testing.expect(t, composer_secret_chip_rename(0, "RELEASE_GH_TOKEN"), "renamed chip")
	testing.expect_value(t, secret_chip_label(&g_secret_chips.chips[0]), "RELEASE_GH_TOKEN")

	// Paste as text inserts raw value and removes chip.
	testing.expect(t, composer_secrets_paste_as_text(&g_app, 0), "paste as text")
	testing.expect_value(t, g_secret_chips.n, 0)
	testing.expect_value(t, field_str(&g_app.composer_field), k3)
	field_clear(&g_app.composer_field)

	// Backspace on empty composer drops last secret chip.
	_, _ = composer_secret_chip_add("GITHUB_TOKEN", k3, "ghp_")
	testing.expect_value(t, g_secret_chips.n, 1)
	testing.expect(t, composer_secrets_backspace(&g_app), "backspace drops secret chip")
	testing.expect_value(t, g_secret_chips.n, 0)

	// 3. Auto-secure on send: writes 0600 file, inserts clean path reference, NEVER leaks raw bytes.
	_, _ = composer_secret_chip_add("GITHUB_TOKEN", k3, "ghp_")
	sent := composer_secrets_compose("Deploy the staging worker.", context.temp_allocator)
	testing.expect(t, !strings.contains(sent, k3), "raw secret bytes must NEVER appear in outgoing prompt")
	testing.expect(t, strings.contains(sent, "GITHUB_TOKEN: ~/.diri-odin/secrets/github_token.secret"), "clean path reference in prompt")
	testing.expect(t, g_secret_chips.chips[0].secured, "chip marked secured")
	testing.expect_value(t, len(g_secret_chips.chips[0].value), 0)

	// Bubble splitting hides the trailing <diri-secrets> block from user_bubble_body while preserving caption.
	body, caps := prompt_split_secrets(sent, context.temp_allocator)
	testing.expect_value(t, body, "Deploy the staging worker.")
	testing.expect_value(t, len(caps), 1)
	testing.expect(t, strings.contains(caps[0], "GITHUB_TOKEN"), "caption mentions label")
	testing.expect_value(t, user_bubble_body(sent), "Deploy the staging worker.")
}

@(test)
test_privacy_mode_redaction_chrome_and_keybinding :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	saved_priv := g_privacy
	saved_groups := g_app.group_count
	saved_agents := g_app.agent_count
	saved_wi := g_app.ws_inspect
	defer {
		g_privacy = saved_priv
		g_app.group_count = saved_groups
		g_app.agent_count = saved_agents
		g_app.ws_inspect = saved_wi
		composer_secrets_clear()
	}

	// 1. Default OFF: zero toolbar footprint, zero text mutation.
	privacy_mode_set(false)
	testing.expect(t, !privacy_mode_active(), "privacy mode defaults off")
	testing.expect_value(t, privacy_toolbar_width(.EN), f32(0))
	raw_email := "Contact alice.dev@acme-corp.io for access."
	testing.expect_value(t, privacy_redact_text(raw_email), raw_email)

	// 2. Redaction covers API keys, emails, pairing URLs, and pairing codes while preserving normal prose.
	k_ant := ps_join("sk-ant-", "api03-9K7mP2qR4vW8xY1zA3bC5dE6fG9f2a")
	sample := fmt.tprintf(
		"Key %s owned by alice@acme.io — link http://100.64.0.1:8791/?token=pair987654321 and pairing code: 482-910 (v2.1).",
		k_ant,
	)
	masked := privacy_mask_text(sample, context.temp_allocator)
	testing.expect(t, !strings.contains(masked, k_ant), "API key masked")
	testing.expect(t, strings.contains(masked, "sk-ant-••••9f2a"), "API key masked preview kept")
	testing.expect(t, !strings.contains(masked, "alice@acme.io"), "email masked")
	testing.expect(t, strings.contains(masked, "••••@••••"), "email placeholder shown")
	testing.expect(t, !strings.contains(masked, "pair987654321"), "pairing token masked")
	testing.expect(t, !strings.contains(masked, "100.64.0.1"), "pairing tailscale IP masked")
	testing.expect(t, strings.contains(masked, "token=••••••••"), "token param masked")
	testing.expect(t, !strings.contains(masked, "482-910"), "pairing code masked")
	testing.expect(t, strings.contains(masked, "(v2.1)."), "ordinary prose preserved")

	// 3. Composer display redaction keeps caret & selection aligned.
	privacy_mode_set(true)
	testing.expect(t, privacy_toolbar_width(.EN) > 0, "toolbar indicator visible when active")
	comp_raw := "Send to bob@example.com now"
	disp, dcur, dlo, dhi := privacy_redact_composer_display(comp_raw, len(comp_raw), 0, 4, context.temp_allocator)
	testing.expect_value(t, disp, "Send to ••••@•••• now")
	testing.expect_value(t, dcur, len(disp))
	testing.expect_value(t, dlo, 0)
	testing.expect_value(t, dhi, 4)

	// 4. Turning Privacy Mode ON forces any open revealed chip back to masked.
	privacy_mode_set(false)
	_, _ = composer_secret_chip_add("ANTHROPIC_API_KEY", k_ant, "sk-ant-")
	g_secret_chips.open1 = 1
	g_secret_chips.revealed = true
	privacy_mode_set(true)
	testing.expect(t, !g_secret_chips.revealed, "privacy mode hides revealed chip value")

	// 5. Chrome masking: breadcrumb becomes generic "Diri", toolbar git branch hidden.
	g_app.ws_inspect.is_git_repo = true
	g_app.ws_inspect.branch_len = copy(g_app.ws_inspect.branch_buf[:], "feat/secret-client")
	testing.expect(t, !toolbar_git(&g_app).ok, "git branch hidden in privacy mode")
	if g_app.agent_count > 0 {
		steps: [BC_MAX_STEPS]Bc_Crumb
		ws: [BC_MAX_STEPS]f32
		n := bc_build_steps(&g_app, 0, &steps, &ws, bc_metrics(.Default), true)
		testing.expect_value(t, n, 1)
		testing.expect_value(t, steps[0].label, "Diri")
	}

	// 6. Clicking toolbar indicator toggles Privacy Mode off.
	g_privacy.toolbar_r = Rect{600, 8, 84, 24}
	testing.expect(t, privacy_toolbar_click(620, 18), "toolbar click handled")
	testing.expect(t, !privacy_mode_active(), "privacy mode toggled off")

	// 7. Command palette matches "Privacy mode" and "Mask sensitive details".
	entries: [48]Cmd_Entry
	testing.expect_value(t, privacy_cmd_append(&g_app, "privacy", &entries, 0), 1)
	testing.expect_value(t, entries[0].kind, Cmd_Item_Kind.Toggle_Privacy_Mode)
	testing.expect_value(t, privacy_cmd_append(&g_app, "mask sensitive", &entries, 0), 1)

	// 8. Keybinding `view.privacyMode` resolves cleanly with zero default conflicts.
	k := new(Keys_State)
	defer {keys_destroy(k); free(k)}
	keys_load_text(k, "")
	testing.expect_value(t, len(k.problems), 0)
	testing.expect_value(t, key_cmd_from_id("view.privacyMode"), Key_Cmd.Privacy_Mode)
	ev := Event{kind = .Key_Down, key = .Unknown, mods = MOD_CMD | MOD_SHIFT}
	ev.text[0] = 'h'
	ev.text_len = 1
	testing.expect_value(t, keys_resolve(k, ev, {.Chat}), Key_Cmd.Privacy_Mode)

	// 9. Every localized string is populated.
	for l in Locale {
		for s in Privacy_Str {
			testing.expect(t, len(privacy_tr_loc(l, s)) > 0)
		}
	}
}

// 2x Retina headless Metal screenshots for visual PR verification:
//   odin test src -define:PRIVACY_SECRETS_PNG_OUT=/tmp/diri-privacy-shots -define:ODIN_TEST_NAMES=diri.test_privacy_secrets_png ...
PRIVACY_SECRETS_PNG_OUT :: #config(PRIVACY_SECRETS_PNG_OUT, "")

@(test)
test_privacy_secrets_png :: proc(t: ^testing.T) {
	when PRIVACY_SECRETS_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-priv-shots-*", context.temp_allocator)
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)

	saved_priv := g_privacy
	saved_tier := g_app.size_tier
	saved_active := g_app.active_agent
	saved_groups := g_app.group_count
	saved_agents := g_app.agent_count
	saved_a0 := g_app.agents[0]
	saved_g0 := g_app.groups[0]
	saved_wi := g_app.ws_inspect
	defer {
		g_privacy = saved_priv
		g_app.size_tier = saved_tier
		g_app.active_agent = saved_active
		g_app.group_count = saved_groups
		g_app.agent_count = saved_agents
		g_app.agents[0] = saved_a0
		g_app.groups[0] = saved_g0
		g_app.ws_inspect = saved_wi
		composer_secrets_clear()
		composer_context_clear()
		composer_paste_clear()
		composer_quotes_clear()
		field_clear(&g_app.composer_field)
		mention_popup_close(&g_app.mention_popup)
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory(PRIVACY_SECRETS_PNG_OUT)
	g_marks_still = true
	g_app.size_tier = .Default
	g_app.active_agent = -1
	g_composer_footer = {}

	live := new(Store_Thread, context.temp_allocator)
	live.ctx_used_tokens = 38_000
	live.ctx_window_tokens = 200_000
	spec := model_spec_by_id("claude-opus-5-5")

	k_ant := ps_join("sk-ant-", "api03-9K7mP2qR4vW8xY1zA3bC5dE6fG9f2a")
	k_gh := ps_join("ghp_", "8K3mN6pQ9rS2tU5vW8xY1zA4bC7dE0fG8b1c")
	k_oai := ps_join("sk-proj-", "7H4nQ9tM2wX5cB8vL1kJ3pR6sT4d1e")

	// 1. Composer with pasted API key chips + open chip review popover + "Secure all" action (Dark + Light)
	for dark in ([2]bool{true, false}) {
		privacy_mode_set(false)
		composer_secrets_clear()
		composer_context_clear()
		composer_paste_clear()
		composer_quotes_clear()
		field_clear(&g_app.composer_field)

		_, _ = composer_secret_chip_add("ANTHROPIC_API_KEY", k_ant, "sk-ant-")
		_, _ = composer_secret_chip_add("GITHUB_TOKEN", k_gh, "ghp_")
		_, _ = composer_secret_chip_add("OPENAI_API_KEY", k_oai, "sk-proj-")
		_ = field_append_text(&g_app.composer_field, "Wire these credentials into the staging integration test.", true)

		g_secret_chips.open1 = 1
		g_secret_chips.revealed = false
		g_secret_chips.renaming = false
		g_secret_chips.open_sp = spring_init(1.0)
		g_secret_chips.hover = {}

		W, H :: f32(760), f32(360)
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		th := theme_build(.Neutral, dark, false)
		comp_w := W - 80.0
		ch := composer_desired_height(&g_app.composer_field, comp_w, false)
		comp_r := Rect{40.0, H - 22.0 - ch, comp_w, ch}
		ime: [4]f32

		// Pass 1 populates pill_r so the popover anchors cleanly to chip 1; pass 2 hovers "Secure to file".
		mx, my := f32(-100), f32(-100)
		for pass in 0 ..< 2 {
			dl := Draw_List{quads = quads, cap = qcap}
			draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[1], 0)
			_, _, mode_r, _ := draw_ff_input_message(
				&dl, comp_r, &g_app.composer_field, "Ask anything", "Claude Opus 5.5", spec.logo_id,
				false, true, false, 1.0, &th, .Default, mx, my, false, &ime,
				nil, nil, &g_app.voice, &g_app.composer_voice_hit, .Queue, 0, &g_app.composer_followup_hit, false,
			)
			composer_footer_draw(&dl, &g_app, mode_r, comp_r, live, false, spec.provider, &th, mx, my, false)
			g_secret_chips.open_sp = spring_init(1.0)
			_ = composer_secrets_draw_popover(&dl, &g_app, comp_r, &th, mx, my, 1.0 / 60.0)
			if pass == 0 && g_secret_chips.secure_one_r.w > 0 {
				mx = g_secret_chips.secure_one_r.x + 24.0
				my = g_secret_chips.secure_one_r.y + g_secret_chips.secure_one_r.h * 0.5
				g_secret_chips.hover = {}
				g_secret_chips.hover.opacity = spring_init(1.0)
				g_secret_chips.hover.x = spring_init(g_secret_chips.secure_one_r.x)
				g_secret_chips.hover.y = spring_init(g_secret_chips.secure_one_r.y)
				g_secret_chips.hover.w = spring_init(g_secret_chips.secure_one_r.w)
				g_secret_chips.hover.h = spring_init(g_secret_chips.secure_one_r.h)
				continue
			}
			bg := th.surfaces[1]
			bg[3] = 1
			path := fmt.tprintf("%s/secret-chips-%s.png", PRIVACY_SECRETS_PNG_OUT, dark ? "dark" : "light")
			testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
		}
	}

	// 2. Privacy Mode active: generic "Diri" title + quiet "Privacy" indicator + masked chat & composer (Dark + Light)
	for dark in ([2]bool{true, false}) {
		privacy_mode_set(true)
		composer_secrets_clear()
		composer_context_clear()
		composer_paste_clear()
		composer_quotes_clear()
		field_clear(&g_app.composer_field)

		g_app.group_count = max(1, g_app.group_count)
		g_app.agent_count = max(1, g_app.agent_count)
		g_app.active_agent = 0
		g_app.groups[0].name_len = copy(g_app.groups[0].name_buf[:], "acme-billing-prod")
		g_app.agents[0].group = 0
		g_app.agents[0].title_len = copy(g_app.agents[0].title_buf[:], "Rotate Stripe production keys")
		g_app.ws_inspect.is_git_repo = true
		g_app.ws_inspect.branch_len = copy(g_app.ws_inspect.branch_buf[:], "sec/rotate-stripe-live")

		_ = field_append_text(&g_app.composer_field, fmt.tprintf("Notify ops@acme-corp.io after rotating %s", k_ant), true)

		u_msg := Store_Message{
			from_user = true,
			text      = fmt.tprintf("Check why staging auth fails for alice.chen@acme-corp.io with pairing code: 482-910."),
		}
		a_msg := Store_Message{
			from_user = false,
			text      = fmt.tprintf(
				"Found the expired credential in `.env.staging`:\n\n```sh\nANTHROPIC_API_KEY=%s\nPHONE_URL=http://100.64.0.12:8791/?token=pair987654321\n```\n\nRotate the key and notify `security@acme-corp.io` once verified.",
				k_ant,
			),
		}

		W, H :: f32(840), f32(540)
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		sm := size_metrics(.Default)

		sheet := Rect{0, 0, W, H}
		draw_rect(&dl, sheet, th.surfaces[1], 0)

		// Toolbar row: generic "Diri" title on left + quiet "Privacy" indicator on right.
		hdr_h: f32 = 44.0
		bc_right := privacy_toolbar_draw(&dl, &g_app, W - 16.0, 0, hdr_h, &th, -100, -100, false)
		_ = toolbar_pane_header(&dl, &g_app, BC_MAIN_SLOT, 0, 20.0, bc_right, 0, hdr_h, true, true, &th, -100, -100, false, 1.0 / 60.0)
		draw_rect(&dl, Rect{0, hdr_h, W, 1.0}, th.border)

		// Conversation column with masked user bubble + masked assistant reply.
		col_x, col_w := chat_lane_column(0, W, CHAT_COL_MAX, CHAT_COL_MIN, CHAT_COL_MARGIN)
		cy := hdr_h + 24.0

		// User message bubble (rendered via user_msg_display_text -> masked!).
		max_bw := user_bubble_max_w(col_w)
		_, u_bub_h, lh, used_w := chat_user_block_h(&u_msg, col_w, sm.body_pt)
		bw, text_dx := user_bubble_fit(used_w, 14.0, USER_BUBBLE_R, max_bw)
		br := Rect{col_x + col_w - bw, cy, bw, u_bub_h}
		u_wrap := max(60.0, max_bw - 28.0)
		u_disp := user_msg_display_text(&u_msg)
		u_fold := user_fold(u_disp, u_wrap, sm.body_pt, lh, false)
		draw_surface(&dl, br, 2, USER_BUBBLE_R, &th, 0)
		user_bubble_draw_content(&dl, br, u_msg.text, u_disp, nil, 0, br.x + text_dx, br.y + 9.0, u_wrap, sm.body_pt, lh, u_fold, &th)
		cy += u_bub_h + 22.0

		// Assistant reply (rendered via words_layout_or_draw_metal -> masked!).
		draw_reply_logo(&dl, spec, 0, col_x, cy, false, 0, &th, false)
		cy += words_layout_or_draw_metal(&dl, a_msg.text, false, col_x, cy, col_w, sm, &th, false, "Copy", "Copied", -100, -100, false) + 12.0

		// Composer at bottom with masked input preview.
		ch := composer_desired_height(&g_app.composer_field, col_w, false)
		comp_r := Rect{col_x, H - 20.0 - ch, col_w, ch}
		ime: [4]f32
		_, _, mode_r, _ := draw_ff_input_message(
			&dl, comp_r, &g_app.composer_field, "Reply…", "Claude Opus 5.5", spec.logo_id,
			false, true, false, 1.0, &th, .Default, -100, -100, false, &ime,
			nil, nil, &g_app.voice, &g_app.composer_voice_hit, .Queue, 0, &g_app.composer_followup_hit, false,
		)
		composer_footer_draw(&dl, &g_app, mode_r, comp_r, live, false, spec.provider, &th, -100, -100, false)

		bg := th.surfaces[1]
		bg[3] = 1
		path := fmt.tprintf("%s/privacy-mode-%s.png", PRIVACY_SECRETS_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), path)
	}
}
