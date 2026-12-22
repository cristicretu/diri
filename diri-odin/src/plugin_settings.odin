package diri

// ═════════════════════════════════════════════════════════════════════════════
// SETTINGS › PLUGINS (Anti-Slop Native UI + GitHub Install + Security Review)
//
// Layout matches Settings › MCP servers (mcpx_settings.odin):
//   - Top action: "Install from GitHub…" (inline input for owner/repo or URL)
//   - One hairline-separated row per plugin: name, plain-English status, Open /
//     Review action, enable switch, and ⋯ menu (Security review, Remove).
//   - Inline Security & Permission Review panel before approving any plugin:
//     commit SHA, Tree SHA-256, plain-English capabilities, static risk warnings,
//     optional "Inspect with agent" second opinion, Approve & enable / Remove.
// ═════════════════════════════════════════════════════════════════════════════

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"

PLUGIN_SETTINGS_ROWS :: 32

Plugin_Str :: enum {
	Title,  // the Settings page
	Plugin, // what a plugin's tab is, in its card
}

@(private = "file")
PLUGIN_STRINGS := [Locale][Plugin_Str]string{
	.EN = {.Title = "Plugins", .Plugin = "Plugin"},
	.ES = {.Title = "Complementos", .Plugin = "Complemento"},
	.ZH = {.Title = "插件", .Plugin = "插件"},
}

pltr :: proc(loc: Locale, id: Plugin_Str) -> string {
	return PLUGIN_STRINGS[loc][id]
}

Plugin_Review_State :: struct {
	open:     bool,
	id:       string,
	manifest: Plugin_Manifest,
	entry:    Plugin_Lock_Entry,
	audit:    Plugin_Audit_Report,
	tampered: bool,
}

Plugin_Settings_State :: struct {
	entries:        [dynamic]Plugin_Lock_Entry,
	loaded:         bool,
	// Install form
	form_open:      bool,
	url_field:      Text_Field,
	installing:     bool,
	install_mu:     sync.Mutex,
	install_done:   bool,
	install_err:    string,
	install_new_id: string,
	notice:         string,
	// Review panel
	review:         Plugin_Review_State,
	// Hit rects (rebuilt every frame)
	last_vp:        Rect,
	add_r:          Rect,
	input_r:        Rect,
	submit_r:       Rect,
	cancel_r:       Rect,
	row_count:      int,
	row_open_r:     [PLUGIN_SETTINGS_ROWS]Rect,
	row_review_r:   [PLUGIN_SETTINGS_ROWS]Rect,
	row_switch_r:   [PLUGIN_SETTINGS_ROWS]Rect,
	row_remove_r:   [PLUGIN_SETTINGS_ROWS]Rect,
	// Review panel buttons
	rev_back_r:     Rect,
	rev_approve_r:  Rect,
	rev_remove_r:   Rect,
	rev_agent_r:    Rect,
}

g_plugin_set: Plugin_Settings_State

plugin_settings_is_active :: proc(app: ^App_State) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	return ok && top.id == ID_SETTINGS_DIALOG && app.settings_tab == .Plugins
}

plugin_settings_refresh :: proc() {
	plugins_ensure_builtins()
	for &e in g_plugin_set.entries do plugin_lock_entry_destroy(&e)
	clear(&g_plugin_set.entries)
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	for &e in lf.entries {
		append(&g_plugin_set.entries, clone_lock_entry(&e))
	}
	g_plugin_set.loaded = true
}

@(private = "file")
plugin_review_close :: proc() {
	r := &g_plugin_set.review
	delete(r.id)
	plugin_manifest_destroy(&r.manifest)
	plugin_lock_entry_destroy(&r.entry)
	plugin_audit_report_destroy(&r.audit)
	r^ = {}
}

plugin_review_open :: proc(id: string) -> bool {
	plugin_review_close()
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	idx := plugin_lock_find(&lf, id)
	if idx < 0 do return false
	e := &lf.entries[idx]

	m_bytes, rerr := os.read_entire_file_from_path(pjoin(e.install_dir, "manifest.json"), context.temp_allocator)
	if rerr != nil do return false
	m, mok, _ := plugin_manifest_parse(m_bytes)
	if !mok do return false

	r := &g_plugin_set.review
	r.open = true
	r.id = strings.clone(id)
	r.entry = clone_lock_entry(e)
	r.manifest = m
	r.audit = plugin_static_audit(e.install_dir, &r.manifest)
	vok, _ := plugin_verify_integrity(e)
	r.tampered = !vok
	return true
}

@(private = "file")
plugin_install_worker :: proc(t: ^thread.Thread) {
	defer free_all(context.temp_allocator)
	url := string((^string)(t.data)^)
	defer delete(url)
	defer free(t.data)

	res := plugin_install_from_github(url, false)
	defer plugin_install_result_destroy(&res)

	sync.mutex_lock(&g_plugin_set.install_mu)
	delete(g_plugin_set.install_err)
	delete(g_plugin_set.install_new_id)
	g_plugin_set.install_err = ""
	g_plugin_set.install_new_id = ""
	if res.ok {
		g_plugin_set.install_new_id = strings.clone(res.entry.id)
	} else {
		g_plugin_set.install_err = strings.clone(res.err)
	}
	g_plugin_set.installing = false
	g_plugin_set.install_done = true
	sync.mutex_unlock(&g_plugin_set.install_mu)
	diri_os_request_render()
}

@(private = "file")
plugin_is_installing :: proc() -> bool {
	sync.mutex_lock(&g_plugin_set.install_mu)
	defer sync.mutex_unlock(&g_plugin_set.install_mu)
	return g_plugin_set.installing
}

@(private = "file")
plugin_settings_start_install :: proc() {
	url := strings.trim_space(field_str(&g_plugin_set.url_field))
	if len(url) == 0 || plugin_is_installing() do return

	// Validate URL syntax synchronously before spawning worker
	gh, ok, err := plugin_parse_github_source(url)
	if !ok {
		delete(g_plugin_set.notice)
		g_plugin_set.notice = strings.clone(err)
		return
	}
	plugin_github_source_destroy(&gh)

	delete(g_plugin_set.notice)
	g_plugin_set.notice = ""
	sync.mutex_lock(&g_plugin_set.install_mu)
	g_plugin_set.installing = true
	sync.mutex_unlock(&g_plugin_set.install_mu)

	u_ptr := new(string)
	u_ptr^ = strings.clone(url)
	th := thread.create(plugin_install_worker)
	th.data = u_ptr
	th.creation_allocator = context.allocator
	th.flags += {.Self_Cleanup}
	thread.start(th)
}

@(private = "file")
plugin_settings_poll_install :: proc() {
	sync.mutex_lock(&g_plugin_set.install_mu)
	done := g_plugin_set.install_done
	if !done {
		sync.mutex_unlock(&g_plugin_set.install_mu)
		return
	}
	g_plugin_set.install_done = false
	err := strings.clone(g_plugin_set.install_err, context.temp_allocator)
	new_id := strings.clone(g_plugin_set.install_new_id, context.temp_allocator)
	sync.mutex_unlock(&g_plugin_set.install_mu)

	plugin_settings_refresh()
	if len(err) > 0 {
		delete(g_plugin_set.notice)
		g_plugin_set.notice = strings.clone(err)
	} else if len(new_id) > 0 {
		g_plugin_set.form_open = false
		field_clear(&g_plugin_set.url_field)
		delete(g_plugin_set.notice)
		g_plugin_set.notice = ""
		_ = plugin_review_open(new_id)
	}
}

plugin_settings_escape :: proc(app: ^App_State) -> bool {
	if !plugin_settings_is_active(app) do return false
	if g_plugin_set.review.open {
		plugin_review_close()
		return true
	}
	if g_plugin_set.form_open {
		g_plugin_set.form_open = false
		return true
	}
	return false
}

plugin_settings_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !plugin_settings_is_active(app) || !g_plugin_set.form_open do return false
	if ev.key == .Enter {
		plugin_settings_start_install()
		return true
	}
	return field_handle_event(&g_plugin_set.url_field, ev)
}

plugin_settings_text :: proc(app: ^App_State, ev: Event) -> bool {
	if !plugin_settings_is_active(app) || !g_plugin_set.form_open do return false
	if ev.text_len <= 0 do return false
	return field_handle_event(&g_plugin_set.url_field, ev)
}

plugin_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	if !g_plugin_set.loaded do plugin_settings_refresh()
	if g_plugin_set.last_vp.w > 0 && !rect_contains(g_plugin_set.last_vp, x, y) do return false

	// Security & Permission Review panel clicks
	if g_plugin_set.review.open {
		if rect_contains(g_plugin_set.rev_back_r, x, y) {
			plugin_review_close()
			return true
		}
		if rect_contains(g_plugin_set.rev_approve_r, x, y) && g_plugin_set.review.audit.level != .Blocked {
			id := strings.clone(g_plugin_set.review.id, context.temp_allocator)
			expected_sha := g_plugin_set.review.tampered ? "" : strings.clone(g_plugin_set.review.entry.tree_sha256, context.temp_allocator)
			if ok, err := plugin_approve_in_lock(id, true, expected_sha); !ok {
				delete(g_plugin_set.notice)
				g_plugin_set.notice = strings.clone(err)
			} else {
				delete(g_plugin_set.notice)
				g_plugin_set.notice = ""
				plugin_review_close()
				plugin_settings_refresh()
			}
			return true
		}
		if rect_contains(g_plugin_set.rev_remove_r, x, y) {
			id := strings.clone(g_plugin_set.review.id, context.temp_allocator)
			plugin_page_invalidate(id)
			_ = plugin_remove_installed(id)
			plugin_review_close()
			plugin_settings_refresh()
			return true
		}
		if rect_contains(g_plugin_set.rev_agent_r, x, y) {
			prompt := plugin_agent_audit_prompt(g_plugin_set.review.entry.install_dir, &g_plugin_set.review.manifest, &g_plugin_set.review.audit, context.temp_allocator)
			field_clear(&app.composer_field)
			field_append_text(&app.composer_field, prompt, true)
			behavior_dismiss_top(&app.beh)
			return true
		}
		return false
	}

	if rect_contains(g_plugin_set.add_r, x, y) {
		g_plugin_set.form_open = !g_plugin_set.form_open
		delete(g_plugin_set.notice)
		g_plugin_set.notice = ""
		return true
	}

	if g_plugin_set.form_open {
		if rect_contains(g_plugin_set.submit_r, x, y) {
			plugin_settings_start_install()
			return true
		}
		if rect_contains(g_plugin_set.cancel_r, x, y) {
			g_plugin_set.form_open = false
			return true
		}
		if rect_contains(g_plugin_set.input_r, x, y) do return true
	}

	n := min(len(g_plugin_set.entries), PLUGIN_SETTINGS_ROWS)
	for i in 0 ..< n {
		id := strings.clone(g_plugin_set.entries[i].id, context.temp_allocator)
		if g_plugin_set.row_open_r[i].w > 0 && rect_contains(g_plugin_set.row_open_r[i], x, y) {
			behavior_dismiss_top(&app.beh)
			_ = plugin_page_open(app, id)
			return true
		}
		if g_plugin_set.row_review_r[i].w > 0 && rect_contains(g_plugin_set.row_review_r[i], x, y) {
			_ = plugin_review_open(id)
			return true
		}
		if g_plugin_set.row_switch_r[i].w > 0 && rect_contains(g_plugin_set.row_switch_r[i], x, y) {
			want := !g_plugin_set.entries[i].enabled
			if ok, err := plugin_set_enabled_in_lock(id, want); !ok {
				delete(g_plugin_set.notice)
				g_plugin_set.notice = strings.clone(err)
			} else {
				delete(g_plugin_set.notice)
				g_plugin_set.notice = ""
				if !want do plugin_page_invalidate(id)
			}
			plugin_settings_refresh()
			return true
		}
		if g_plugin_set.row_remove_r[i].w > 0 && rect_contains(g_plugin_set.row_remove_r[i], x, y) {
			plugin_page_invalidate(id)
			_ = plugin_remove_installed(id)
			plugin_settings_refresh()
			return true
		}
	}
	return false
}

plugin_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane_r: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> bool {
	_ = dt
	if !g_plugin_set.loaded do plugin_settings_refresh()
	plugin_settings_poll_install()

	px := pane_r.x + 28
	pw := max(260.0, pane_r.w - 56)
	vp := settings_general_vp(pane_r)
	g_plugin_set.last_vp = vp
	old_clip := clip_push(dl, vp)
	defer dl.clip = old_clip

	y := vp.y + 8 - app.settings_scroll.offset

	// ── Review Security & Permissions Panel ──────────────────────────────────
	if g_plugin_set.review.open {
		r := &g_plugin_set.review
		g_plugin_set.rev_back_r = Rect{px, y, 64, 28}
		draw_ff_button(dl, g_plugin_set.rev_back_r, "Back", .Ghost, th, .Default, is_top && rect_contains(g_plugin_set.rev_back_r, mx, my), false, false)
		y += 38

		draw_text_ellipsized(dl, fmt.tprintf("%s  %s", r.manifest.name, r.manifest.version), px, Rect{px, y, pw, 24}, pw, 15.0, th.text, .Medium)
		y += 24
		if len(r.manifest.description) > 0 {
			draw_text_ellipsized(dl, r.manifest.description, px, Rect{px, y, pw, 20}, pw, 12.5, th.text_secondary, .Regular)
			y += 22
		}

		// Provenance & integrity digest
		sha_short := len(r.entry.tree_sha256) >= 16 ? r.entry.tree_sha256[:16] : r.entry.tree_sha256
		src_line := ""
		if r.entry.source == "builtin" {
			src_line = fmt.tprintf("Built-in plugin  ·  SHA-256 %s", sha_short)
		} else if len(r.entry.commit_sha) >= 8 {
			src_line = fmt.tprintf("%s @ %s  ·  SHA-256 %s", r.entry.source_url, r.entry.commit_sha[:8], sha_short)
		} else {
			src_line = fmt.tprintf("Local plugin  ·  SHA-256 %s", sha_short)
		}
		draw_text_ellipsized(dl, src_line, px, Rect{px, y, pw, 18}, pw, 11.5, th.text_muted, .Mono)
		y += 26

		if r.tampered {
			draw_text_ellipsized(dl, "Files changed on disk since last approval. Review carefully before approving.", px, Rect{px, y, pw, 20}, pw, 12.5, plugin_theme_token_color(th, 11), .Regular)
			y += 24
		}

		draw_rect(dl, Rect{px, y, pw, 1}, th.border)
		y += 14

		// Permissions list
		draw_text_ellipsized(dl, "Permissions", px, Rect{px, y, pw, 20}, pw, 13.0, th.text, .Medium)
		y += 24
		if len(r.manifest.perms.raw) == 0 {
			draw_text_ellipsized(dl, "No system permissions requested (UI and isolated storage only).", px, Rect{px, y, pw, 20}, pw, 12.5, th.text_secondary, .Regular)
			y += 24
		} else {
			for perm in r.manifest.perms.raw {
				desc, risk := plugin_perm_describe(perm)
				col := risk >= .High ? plugin_theme_token_color(th, 10) : th.text_secondary
				draw_text_ellipsized(dl, desc, px, Rect{px, y, pw - 90, 20}, pw - 90, 12.5, col, .Regular)
				draw_text_right(dl, perm, Rect{px, y, pw, 20}, 0, 11.5, th.text_muted, .Mono)
				y += 22
			}
		}

		// Static code scan findings (skip cap:* entries already shown under Permissions above)
		code_findings := 0
		for f in r.audit.findings do if !strings.has_prefix(f.code, "cap:") do code_findings += 1
		if code_findings > 0 {
			y += 10
			draw_rect(dl, Rect{px, y, pw, 1}, th.border)
			y += 14
			draw_text_ellipsized(dl, "Security check notes", px, Rect{px, y, pw, 20}, pw, 13.0, th.text, .Medium)
			y += 24
			for f in r.audit.findings {
				if strings.has_prefix(f.code, "cap:") do continue
				fc := f.severity >= .High ? plugin_theme_token_color(th, 11) : th.text_secondary
				draw_text_ellipsized(dl, f.message, px, Rect{px, y, pw, 20}, pw, 12.5, fc, .Regular)
				y += 21
			}
		}

		y += 18
		g_plugin_set.rev_approve_r = Rect{px, y, 136, 32}
		can_approve := r.audit.level != .Blocked
		draw_ff_button(dl, g_plugin_set.rev_approve_r, can_approve ? "Approve & enable" : "Blocked", can_approve ? .Primary : .Outline, th, .Default, can_approve && is_top && rect_contains(g_plugin_set.rev_approve_r, mx, my), false, false)

		g_plugin_set.rev_agent_r = Rect{px + 146, y, 144, 32}
		draw_ff_button(dl, g_plugin_set.rev_agent_r, "Inspect with agent", .Outline, th, .Default, is_top && rect_contains(g_plugin_set.rev_agent_r, mx, my), false, false)

		g_plugin_set.rev_remove_r = Rect{px + pw - 78, y, 78, 32}
		draw_ff_button(dl, g_plugin_set.rev_remove_r, "Remove", .Ghost, th, .Default, is_top && rect_contains(g_plugin_set.rev_remove_r, mx, my), false, false)

		y += 48
		app.settings_scroll.content_h = max(0, (y + app.settings_scroll.offset) - vp.y)
		return false
	}

	// ── Main Plugins List ────────────────────────────────────────────────────
	g_plugin_set.add_r = Rect{px, y, 168, 32}
	draw_ff_button(dl, g_plugin_set.add_r, "Install from GitHub…", .Secondary, th, .Default, is_top && rect_contains(g_plugin_set.add_r, mx, my), false, false)
	y += 44

	if g_plugin_set.form_open {
		g_plugin_set.input_r = Rect{px, y, max(160, pw - 160), 34}
		draw_rect(dl, g_plugin_set.input_r, th.surfaces[1], 8.0, th.focus_ring, 1.5)
		val := field_str(&g_plugin_set.url_field)
		inner := Rect{g_plugin_set.input_r.x + 10, g_plugin_set.input_r.y, g_plugin_set.input_r.w - 20, g_plugin_set.input_r.h}
		if len(val) > 0 {
			draw_text_ellipsized(dl, val, inner.x, inner, inner.w, 13.0, th.text, .Regular)
		} else {
			draw_text_ellipsized(dl, "owner/repo or https://github.com/owner/repo", inner.x, inner, inner.w, 12.5, th.text_muted, .Regular)
		}
		installing_now := plugin_is_installing()
		g_plugin_set.submit_r = Rect{g_plugin_set.input_r.x + g_plugin_set.input_r.w + 8, y, 74, 34}
		draw_ff_button(dl, g_plugin_set.submit_r, installing_now ? "Cloning…" : "Install", .Primary, th, .Default, !installing_now && is_top && rect_contains(g_plugin_set.submit_r, mx, my), false, false)
		g_plugin_set.cancel_r = Rect{g_plugin_set.submit_r.x + 80, y, 68, 34}
		draw_ff_button(dl, g_plugin_set.cancel_r, "Cancel", .Ghost, th, .Default, is_top && rect_contains(g_plugin_set.cancel_r, mx, my), false, false)
		y += 46
	}

	if len(g_plugin_set.notice) > 0 {
		draw_text_ellipsized(dl, g_plugin_set.notice, px, Rect{px, y, pw, 20}, pw, 12.5, plugin_theme_token_color(th, 11), .Regular)
		y += 28
	}

	n := min(len(g_plugin_set.entries), PLUGIN_SETTINGS_ROWS)
	g_plugin_set.row_count = n
	for i in 0 ..< n {
		g_plugin_set.row_open_r[i] = {}
		g_plugin_set.row_review_r[i] = {}
		g_plugin_set.row_switch_r[i] = {}
		g_plugin_set.row_remove_r[i] = {}

		e := &g_plugin_set.entries[i]
		row_h: f32 = 58.0
		if i > 0 do draw_rect(dl, Rect{px, y, pw, 1.0}, th.border)

		draw_text_ellipsized(dl, e.name, px, Rect{px, y + 10, pw - 210, 20}, pw - 210, 13.5, th.text, .Regular)
		status_s := e.enabled ? "Enabled" : (e.approved ? "Off" : "Needs approval")
		status_c := !e.approved ? plugin_theme_token_color(th, 10) : th.text_muted
		draw_text_ellipsized(dl, status_s, px, Rect{px, y + 31, pw - 210, 18}, pw - 210, 12.0, status_c, .Regular)

		rx := px + pw
		if e.source != "builtin" {
			g_plugin_set.row_remove_r[i] = Rect{rx - 64, y + 15, 64, 28}
			draw_ff_button(dl, g_plugin_set.row_remove_r[i], "Remove", .Ghost, th, .Default, is_top && rect_contains(g_plugin_set.row_remove_r[i], mx, my), false, false)
			rx -= 70
		}

		if e.approved {
			g_plugin_set.row_switch_r[i] = Rect{rx - 34, y + 19, 34, 20}
			draw_settings_switch(dl, g_plugin_set.row_switch_r[i], e.enabled, is_top && rect_contains(g_plugin_set.row_switch_r[i], mx, my), th)
			rx -= 46

			g_plugin_set.row_review_r[i] = Rect{rx - 66, y + 15, 66, 28}
			draw_ff_button(dl, g_plugin_set.row_review_r[i], "Review", .Ghost, th, .Default, is_top && rect_contains(g_plugin_set.row_review_r[i], mx, my), false, false)
			rx -= 72

			if e.enabled {
				g_plugin_set.row_open_r[i] = Rect{rx - 60, y + 15, 60, 28}
				draw_ff_button(dl, g_plugin_set.row_open_r[i], "Open", .Outline, th, .Default, is_top && rect_contains(g_plugin_set.row_open_r[i], mx, my), false, false)
			}
		} else {
			g_plugin_set.row_review_r[i] = Rect{rx - 76, y + 15, 76, 28}
			draw_ff_button(dl, g_plugin_set.row_review_r[i], "Review", .Primary, th, .Default, is_top && rect_contains(g_plugin_set.row_review_r[i], mx, my), false, false)
		}

		y += row_h
	}

	app.settings_scroll.content_h = max(0, (y + app.settings_scroll.offset) - vp.y + 12)
	return plugin_is_installing()
}
