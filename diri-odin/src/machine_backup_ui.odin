package diri

// Settings › General › Transfer & backup: export Diri's sessions, transcripts, worktrees and
// settings into a single `.diri-backup` file, or import one on another Mac (even with a
// different home folder name). Work runs off the main thread so the window stays responsive.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"

@(private = "file")
Backup_UI_Stage :: enum u8 {
	Idle,
	Running,
	Done,
}

@(private = "file")
Backup_UI_Op :: enum u8 {
	None,
	Export,
	Import,
	Apply_Worktrees,
}

@(private = "file")
Backup_UI :: struct {
	stage:           Backup_UI_Stage, // atomic
	op:              Backup_UI_Op,
	th:              ^thread.Thread,
	// Worker inputs/outputs
	req_path:        string,
	req_sock:        string,
	res_msg:         string,
	res_err:         bool,
	// Pending import preview (shown after picking a file, before overwriting)
	has_preview:     bool,
	preview_path:    string,
	preview_manifest: Backup_Manifest,
	preview_reloc:   bool,
	preview_to_home: string,
	// Cached pending worktrees count
	pending_wt:      int,
	// Last-frame status line
	status:          string,
	status_err:      bool,
	// Hit rects
	export_r:        Rect,
	choose_r:        Rect,
	confirm_r:       Rect,
	cancel_r:        Rect,
	restore_wt_r:    Rect,
}

@(private = "file")
g_bkui: Backup_UI
@(private = "file")
g_bkui_ctx: runtime.Context

backup_ui_sync :: proc() {
	g_bkui.pending_wt = backup_pending_worktree_count()
}

@(private = "file")
backup_ui_clear_preview :: proc() {
	u := &g_bkui
	u.has_preview = false
	delete(u.preview_path); u.preview_path = ""
	delete(u.preview_manifest.source_home)
	delete(u.preview_manifest.source_os)
	delete(u.preview_manifest.app_version)
	delete(u.preview_manifest.worktrees)
	u.preview_manifest = {}
	u.preview_reloc = false
	delete(u.preview_to_home); u.preview_to_home = ""
}

@(private = "file")
backup_ui_set_status :: proc(msg: string, is_err: bool) {
	delete(g_bkui.status)
	g_bkui.status = strings.clone(msg)
	g_bkui.status_err = is_err
}

@(private = "file")
backup_ui_format_counts :: proc(m: ^Backup_Manifest, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	add :: proc(sb: ^strings.Builder, n: int, sing, plur: string) {
		if n <= 0 do return
		if strings.builder_len(sb^) > 0 do strings.write_string(sb, ", ")
		fmt.sbprintf(sb, "%d %s", n, n == 1 ? sing : plur)
	}
	add(&sb, m.chat_count, "chat", "chats")
	add(&sb, m.term_count, "terminal", "terminals")
	add(&sb, m.note_count, "note", "notes")
	add(&sb, m.schedule_count, "schedule", "schedules")
	add(&sb, m.transcript_count, "transcript", "transcripts")
	add(&sb, m.worktree_count, "worktree", "worktrees")
	if strings.builder_len(sb) == 0 do return "Settings only"
	return strings.to_string(sb)
}

@(private = "file")
backup_ui_worker :: proc(u: ^Backup_UI) {
	heap := runtime.heap_allocator()
	defer {
		sync.atomic_store(&u.stage, Backup_UI_Stage.Done)
		remote_request_render()
	}
	switch u.op {
	case .None:
	case .Export:
		opts := Backup_Export_Opts{sock_path = u.req_sock}
		res := backup_export(u.req_path, opts, context.temp_allocator)
		if len(res.err) > 0 {
			u.res_msg = strings.clone(res.err, heap)
			u.res_err = true
		} else {
			kb := max(1, res.bytes / 1024)
			u.res_msg = fmt.aprintf("Saved backup (%d KB) — %s", kb, backup_ui_format_counts(&res.manifest), allocator = heap)
			u.res_err = false
		}
	case .Import:
		opts := Backup_Import_Opts{
			sock_path = u.req_sock,
			force     = true,
		}
		res := backup_import(u.req_path, opts, context.temp_allocator)
		if len(res.err) > 0 {
			u.res_msg = strings.clone(res.err, heap)
			u.res_err = true
		} else {
			if len(res.worktrees_pending) > 0 {
				u.res_msg = fmt.aprintf("Imported. Quit and reopen Diri. %d worktree(s) waiting for their repo.", len(res.worktrees_pending), allocator = heap)
			} else {
				u.res_msg = strings.clone("Imported. Quit and reopen Diri to load everything.", heap)
			}
			u.res_err = false
		}
	case .Apply_Worktrees:
		restored, pending, err := backup_apply_pending_worktrees("", context.temp_allocator)
		if len(err) > 0 {
			u.res_msg = strings.clone(err, heap)
			u.res_err = true
		} else if restored > 0 && pending == 0 {
			u.res_msg = fmt.aprintf("Restored %d %s.", restored, restored == 1 ? "worktree" : "worktrees", allocator = heap)
			u.res_err = false
		} else if restored > 0 {
			u.res_msg = fmt.aprintf("Restored %d; %d still waiting for their repo.", restored, pending, allocator = heap)
			u.res_err = false
		} else {
			u.res_msg = fmt.aprintf("%d still waiting — clone their repos first.", pending, allocator = heap)
			u.res_err = false
		}
	}
}

@(private = "file")
backup_ui_poll :: proc() {
	u := &g_bkui
	if sync.atomic_load(&u.stage) != .Done do return
	if u.th != nil {
		thread.join(u.th)
		thread.destroy(u.th)
		u.th = nil
	}
	backup_ui_set_status(u.res_msg, u.res_err)
	delete(u.res_msg); u.res_msg = ""
	delete(u.req_path); u.req_path = ""
	delete(u.req_sock); u.req_sock = ""
	if u.op == .Import && !u.res_err {
		backup_ui_clear_preview()
	}
	u.op = .None
	u.pending_wt = backup_pending_worktree_count()
	sync.atomic_store(&u.stage, Backup_UI_Stage.Idle)
}

@(private = "file")
backup_ui_start :: proc(app: ^App_State, op: Backup_UI_Op, path: string) {
	u := &g_bkui
	if sync.atomic_load(&u.stage) != .Idle do return
	u.op = op
	delete(u.req_path)
	u.req_path = strings.clone(path)
	delete(u.req_sock)
	sock := len(app.client.sock_path) > 0 ? app.client.sock_path : diri_default_sock_path(context.temp_allocator)
	u.req_sock = strings.clone(sock)
	u.res_err = false
	delete(u.res_msg); u.res_msg = ""
	sync.atomic_store(&u.stage, Backup_UI_Stage.Running)
	g_bkui_ctx = context
	g_bkui_ctx.allocator = runtime.heap_allocator()
	u.th = thread.create_and_start_with_poly_data(u, backup_ui_worker, g_bkui_ctx)
}

@(private = "file")
backup_ui_btn :: proc(dl: ^Draw_List, r: Rect, label: string, primary, disabled, live: bool, mx, my: f32, th: ^Theme) {
	hov := live && !disabled && rect_contains(r, mx, my)
	draw_ff_button(dl, r, label, primary ? .Primary : .Secondary, th, .Compact, hov, false, disabled)
}

backup_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y0, pw: f32, vp: Rect, th: ^Theme, mx, my: f32, is_top: bool) -> f32 {
	backup_ui_poll()
	u := &g_bkui
	u.export_r, u.choose_r, u.confirm_r, u.cancel_r, u.restore_wt_r = {}, {}, {}, {}, {}

	busy := sync.atomic_load(&u.stage) == .Running
	live := is_top && rect_contains(vp, mx, my)
	pitch := SETTINGS_GENERAL_PITCH
	cy := y0
	btn_h: f32 = 30
	btn_w: f32 = 108

	// Row 1: Export backup
	draw_text_ellipsized(dl, "Export backup", px, Rect{px, cy, pw - btn_w - 16, 34}, pw - btn_w - 16, 13.5, th.text, .Regular)
	u.export_r = Rect{px + pw - btn_w, cy + 2, btn_w, btn_h}
	exp_lbl := (busy && u.op == .Export) ? "Exporting…" : "Export…"
	backup_ui_btn(dl, u.export_r, exp_lbl, false, busy, live, mx, my, th)
	cy += pitch

	// Row 2: Import backup
	draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
	draw_text_ellipsized(dl, "Import backup", px, Rect{px, cy, pw - btn_w - 16, 34}, pw - btn_w - 16, 13.5, th.text, .Regular)
	u.choose_r = Rect{px + pw - btn_w, cy + 2, btn_w, btn_h}
	backup_ui_btn(dl, u.choose_r, "Choose file…", false, busy, live, mx, my, th)
	cy += pitch

	// Preview of chosen backup before applying (grouped directly under Import backup)
	if u.has_preview {
		cy -= 6
		summary := backup_ui_format_counts(&u.preview_manifest)
		draw_text_ellipsized(dl, summary, px, Rect{px, cy, pw, 20}, pw, 13.0, th.text, .Medium)
		cy += 22
		if u.preview_reloc {
			reloc_s := fmt.tprintf("Paths move from %s to %s", u.preview_manifest.source_home, u.preview_to_home)
			draw_text_ellipsized(dl, reloc_s, px, Rect{px, cy, pw, 18}, pw, 12.0, th.text_muted, .Regular)
			cy += 22
		} else if len(u.preview_manifest.source_home) > 0 {
			src_s := fmt.tprintf("From %s", u.preview_manifest.source_home)
			draw_text_ellipsized(dl, src_s, px, Rect{px, cy, pw, 18}, pw, 12.0, th.text_muted, .Regular)
			cy += 22
		}
		cy += 6
		imp_lbl := (busy && u.op == .Import) ? "Importing…" : "Import"
		u.confirm_r = Rect{px + pw - 96, cy, 96, btn_h}
		u.cancel_r = Rect{u.confirm_r.x - 84, cy, 76, btn_h}
		draw_ff_button(dl, u.cancel_r, "Cancel", .Ghost, th, .Compact, live && !busy && rect_contains(u.cancel_r, mx, my), false, busy)
		backup_ui_btn(dl, u.confirm_r, imp_lbl, true, busy, live, mx, my, th)
		cy += btn_h + 20
	}

	// Waiting worktrees (shown only when non-zero)
	if u.pending_wt > 0 {
		draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
		lbl := fmt.tprintf("Waiting worktrees (%d)", u.pending_wt)
		draw_text_ellipsized(dl, lbl, px, Rect{px, cy, pw - btn_w - 16, 34}, pw - btn_w - 16, 13.5, th.text, .Regular)
		u.restore_wt_r = Rect{px + pw - btn_w, cy + 2, btn_w, btn_h}
		wt_lbl := (busy && u.op == .Apply_Worktrees) ? "Restoring…" : "Restore"
		backup_ui_btn(dl, u.restore_wt_r, wt_lbl, false, busy, live, mx, my, th)
		cy += pitch
	}

	// Single feedback line when something finished or failed
	if len(u.status) > 0 {
		cy += 6
		err_col := th.dark ? Color{0.94, 0.44, 0.42, 1.0} : Color{0.78, 0.18, 0.18, 1.0}
		col := u.status_err ? err_col : th.text_muted
		draw_text_ellipsized(dl, u.status, px, Rect{px, cy, pw, 20}, pw, 12.5, col, .Regular)
		cy += 24
	}
	return cy
}

backup_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_bkui
	if sync.atomic_load(&u.stage) == .Running do return false
	if u.export_r.w > 0 && rect_contains(u.export_r, x, y) {
		buf: [1024]u8
		def := strings.clone_to_cstring(backup_default_filename(), context.temp_allocator)
		n := diri_os_save_file(def, cstring("diri-backup"), &buf[0], i32(len(buf)))
		if n > 0 {
			backup_ui_set_status("", false)
			backup_ui_start(app, .Export, string(buf[:n]))
		}
		return true
	}
	if u.choose_r.w > 0 && rect_contains(u.choose_r, x, y) {
		buf: [1024]u8
		n := diri_os_pick_file(cstring("diri-backup"), &buf[0], i32(len(buf)))
		if n > 0 {
			path := string(buf[:n])
			m, err := backup_inspect_file(path, runtime.heap_allocator())
			if len(err) > 0 {
				backup_ui_clear_preview()
				backup_ui_set_status(err, true)
			} else {
				backup_ui_clear_preview()
				backup_ui_set_status("", false)
				u.has_preview = true
				u.preview_path = strings.clone(path)
				u.preview_manifest = m
				u.preview_to_home = backup_default_home(runtime.heap_allocator())
				u.preview_reloc = len(m.source_home) > 0 && m.source_home != u.preview_to_home
			}
		}
		return true
	}
	if u.cancel_r.w > 0 && rect_contains(u.cancel_r, x, y) {
		backup_ui_clear_preview()
		return true
	}
	if u.confirm_r.w > 0 && rect_contains(u.confirm_r, x, y) && u.has_preview {
		backup_ui_set_status("", false)
		backup_ui_start(app, .Import, u.preview_path)
		return true
	}
	if u.restore_wt_r.w > 0 && rect_contains(u.restore_wt_r, x, y) {
		backup_ui_set_status("", false)
		backup_ui_start(app, .Apply_Worktrees, "")
		return true
	}
	return false
}

// ── Welcome onboarding › Bring your work over ────────────────────────────────
// Lets a person setting up a new Mac restore a `.diri-backup` file right from Chapter 1,
// before they ever land in an empty workspace.

Wl_Backup_Phase :: enum u8 {
	Idle,
	Preview,
	Restoring,
	Restored,
}

Wl_Backup_State :: struct {
	phase:      Wl_Backup_Phase,
	path:       string,
	manifest:   Backup_Manifest,
	reloc:      bool,
	to_home:    string,
	err:        string,
	pending_wt: int,
	// Worker handoff
	done:       bool, // atomic
	th:         ^thread.Thread,
	req_sock:   string,
	res_err:    string,
	res_wt_n:   int,
}

g_wl_bk: Wl_Backup_State
@(private = "file")
g_wl_bk_ctx: runtime.Context

wl_backup_reset :: proc() {
	heap := runtime.heap_allocator()
	b := &g_wl_bk
	if b.th != nil {
		thread.join(b.th)
		thread.destroy(b.th)
		b.th = nil
	}
	delete(b.path, heap)
	delete(b.manifest.source_home, heap)
	delete(b.manifest.source_os, heap)
	delete(b.manifest.app_version, heap)
	delete(b.manifest.worktrees, heap)
	delete(b.to_home, heap)
	delete(b.err, heap)
	delete(b.req_sock, heap)
	delete(b.res_err, heap)
	b^ = {}
}

wl_backup_load_file :: proc(path: string, target_home := "") -> bool {
	heap := runtime.heap_allocator()
	b := &g_wl_bk
	m, err := backup_inspect_file(path, heap)
	wl_backup_reset()
	if len(err) > 0 {
		b.err = strings.clone(err, heap)
		return false
	}
	to_h := len(target_home) > 0 ? backup_norm_home(target_home, heap) : backup_default_home(heap)
	b.phase = .Preview
	b.path = strings.clone(path, heap)
	b.manifest = m
	b.to_home = to_h
	b.reloc = len(m.source_home) > 0 && m.source_home != to_h
	return true
}

wl_backup_choose :: proc() {
	b := &g_wl_bk
	if b.phase == .Restoring do return
	buf: [1024]u8
	n := diri_os_pick_file(cstring("diri-backup"), &buf[0], i32(len(buf)))
	if n > 0 {
		_ = wl_backup_load_file(string(buf[:n]), wl.home)
	}
}

@(private = "file")
wl_backup_worker :: proc(b: ^Wl_Backup_State) {
	heap := runtime.heap_allocator()
	defer {
		sync.atomic_store(&b.done, true)
		remote_request_render()
	}
	opts := Backup_Import_Opts{
		to_home   = b.to_home,
		sock_path = b.req_sock,
		force     = true,
	}
	res := backup_import(b.path, opts, context.temp_allocator)
	if len(res.err) > 0 {
		b.res_err = strings.clone(res.err, heap)
	} else {
		b.res_wt_n = len(res.worktrees_pending)
	}
}

wl_backup_confirm :: proc() {
	heap := runtime.heap_allocator()
	b := &g_wl_bk
	if b.phase != .Preview || len(b.path) == 0 do return
	b.phase = .Restoring
	delete(b.err, heap); b.err = ""
	delete(b.res_err, heap); b.res_err = ""
	delete(b.req_sock, heap)
	sock := len(g_app.client.sock_path) > 0 ? g_app.client.sock_path : diri_default_sock_path(context.temp_allocator)
	b.req_sock = strings.clone(sock, heap)
	sync.atomic_store(&b.done, false)
	g_wl_bk_ctx = context
	g_wl_bk_ctx.allocator = heap
	b.th = thread.create_and_start_with_poly_data(b, wl_backup_worker, g_wl_bk_ctx)
}

wl_backup_poll :: proc() {
	heap := runtime.heap_allocator()
	b := &g_wl_bk
	if b.phase != .Restoring || !sync.atomic_load(&b.done) do return
	if b.th != nil {
		thread.join(b.th)
		thread.destroy(b.th)
		b.th = nil
	}
	if len(b.res_err) > 0 {
		b.err = strings.clone(b.res_err, heap)
		b.phase = .Preview
	} else {
		b.pending_wt = b.res_wt_n
		b.phase = .Restored
	}
	delete(b.res_err, heap); b.res_err = ""
	delete(b.req_sock, heap); b.req_sock = ""
}

wl_backup_draw :: proc(c: ^Wl_Ctx, y0: f32, has_local: bool) -> f32 {
	wl_backup_poll()
	b := &g_wl_bk
	th := c.th
	dl := c.dl
	y := y0

	if has_local {
		y += 14
		draw_rect(dl, Rect{c.x, y, c.w, 1}, th.border)
		y += 16
	} else if b.phase == .Idle {
		y += 20
	} else {
		y += 6
	}

	switch b.phase {
	case .Idle:
		lbl := wl_t(.Backup_Choose)
		bw := measure_text(lbl, 13.5) + 34
		br := Rect{c.x, y, bw, 34}
		wl_hit_add(WL_ID_BACKUP_CHOOSE, br)
		draw_ff_button(dl, br, lbl, .Outline, th, .Default, wl.hover_id == WL_ID_BACKUP_CHOOSE, wl.pressed == WL_ID_BACKUP_CHOOSE, false, wl_pressed_scale(WL_ID_BACKUP_CHOOSE))
		y += 34
		if len(b.err) > 0 {
			y += 10
			err_col := th.dark ? Color{0.94, 0.44, 0.42, 1.0} : Color{0.78, 0.18, 0.18, 1.0}
			y += wl_para(c, b.err, y, err_col, 12.5, 18)
		}

	case .Preview, .Restoring:
		summary := backup_ui_format_counts(&b.manifest)
		y += wl_para(c, summary, y, th.text, 13.5, 20) + 4
		if b.reloc {
			reloc_s := fmt.tprintf(wl_t(.Backup_Reloc), b.manifest.source_home, b.to_home)
			y += wl_para(c, reloc_s, y, th.text_muted, 12.5, 18) + 4
		} else if len(b.manifest.source_home) > 0 {
			y += wl_para(c, fmt.tprintf("From %s", b.manifest.source_home), y, th.text_muted, 12.5, 18) + 4
		}
		if len(b.err) > 0 {
			err_col := th.dark ? Color{0.94, 0.44, 0.42, 1.0} : Color{0.78, 0.18, 0.18, 1.0}
			y += wl_para(c, b.err, y, err_col, 12.5, 18) + 4
		}
		y += 10
		busy := b.phase == .Restoring
		lbl := busy ? wl_t(.Backup_Restoring) : wl_t(.Backup_Restore)
		bw := measure_text(lbl, 13.5) + 34
		br := Rect{c.x, y, bw, 34}
		if !busy do wl_hit_add(WL_ID_BACKUP_CONFIRM, br)
		draw_ff_button(dl, br, lbl, .Primary, th, .Default, !busy && wl.hover_id == WL_ID_BACKUP_CONFIRM, !busy && wl.pressed == WL_ID_BACKUP_CONFIRM, busy, wl_pressed_scale(WL_ID_BACKUP_CONFIRM))
		if !busy {
			clbl := wl_t(.Backup_Cancel)
			cw := measure_text(clbl, 13.5) + 28
			cr := Rect{br.x + br.w + 8, y, cw, 34}
			wl_hit_add(WL_ID_BACKUP_CANCEL, cr)
			draw_ff_button(dl, cr, clbl, .Ghost, th, .Default, wl.hover_id == WL_ID_BACKUP_CANCEL, wl.pressed == WL_ID_BACKUP_CANCEL, false, wl_pressed_scale(WL_ID_BACKUP_CANCEL))
		}
		y += 34

	case .Restored:
		draw_check_icon(dl, c.x + 8, y + 10, th.status_ready)
		c2 := Wl_Ctx{dl = dl, th = th, x = c.x + 22, w = c.w - 22}
		y += wl_para(&c2, wl_t(.Backup_Restored), y, th.text, 13.5, 20)
		if b.pending_wt > 0 {
			y += 6
			wt_s := wl_singular_ones(fmt.tprintf(wl_t(.Backup_Pending_Wt), b.pending_wt))
			y += wl_para(&c2, wt_s, y, th.text_muted, 12.5, 18)
		}
	}
	return y - y0
}

// Render-harness helper for Settings › General › Transfer & backup screenshots (machine_backup_render.odin).
backup_ui_set_render_state :: proc(has_preview: bool, manifest: Backup_Manifest, to_home: string, pending_wt: int, status: string, status_err: bool) {
	backup_ui_clear_preview()
	u := &g_bkui
	if has_preview {
		u.has_preview = true
		u.preview_manifest = manifest
		u.preview_manifest.source_home = strings.clone(manifest.source_home)
		u.preview_manifest.source_os = strings.clone(manifest.source_os)
		u.preview_manifest.app_version = strings.clone(manifest.app_version)
		u.preview_to_home = strings.clone(to_home)
		u.preview_reloc = len(manifest.source_home) > 0 && manifest.source_home != to_home
	}
	u.pending_wt = pending_wt
	backup_ui_set_status(status, status_err)
}

