package diri

// ═════════════════════════════════════════════════════════════════════════════
// SETTINGS › SANDBOXES (sandbox_ui.odin)
//
// Flat, quiet layout matching Settings › Hosts and Settings › MCP servers:
//   - Runtimes: Apple Container and Tart with installed version or a quiet
//     "Not installed" state and copyable Homebrew install command.
//   - Profiles: flat list with hairline dividers, one-click Network / Offline
//     toggle, inline Add / Edit form, and Remove.
//   - Auto-cleanup switch: remove sandboxes and backing worktrees on archive.
//   - Active sandboxes: rendered ONLY when >= 1 sandbox is running, with
//     one-click "Stop and remove".
// ═════════════════════════════════════════════════════════════════════════════

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

Sandbox_Str :: enum u8 {
	Title,
	Mode_Sandbox,
	Runtimes,
	Profiles,
	Active_Sandboxes,
	Add_Profile,
	Not_Installed,
	Version_Fmt,
	Version_Images_1,
	Version_Images_N,
	Copied,
	Copy_Cmd_Tip,
	Refresh_Tip,
	Network,
	Offline,
	Auto_Cleanup,
	Auto_Cleanup_Tip,
	Stop_And_Remove,
	Edit,
	Remove,
	Save,
	Cancel,
	Field_Name,
	Field_Runtime,
	Field_Image,
	Field_Template,
	Field_Cpus,
	Field_Memory,
	Field_Allow_Network,
	Unsupported_Platform,
	Cpus_Fmt,
}

@(rodata)
SANDBOX_STRINGS := [Locale][Sandbox_Str]string{
	.EN = {
		.Title                = "Sandboxes",
		.Mode_Sandbox         = "Sandbox",
		.Runtimes             = "Runtimes",
		.Profiles             = "Profiles",
		.Active_Sandboxes     = "Active sandboxes",
		.Add_Profile          = "Add profile",
		.Not_Installed        = "Not installed",
		.Version_Fmt          = "Version %s",
		.Version_Images_1     = "Version %s · 1 image",
		.Version_Images_N     = "Version %s · %d images",
		.Copied               = "Copied",
		.Copy_Cmd_Tip         = "Copy install command",
		.Refresh_Tip          = "Check installed runtimes",
		.Network              = "Network",
		.Offline              = "Offline",
		.Auto_Cleanup         = "Remove sandboxes when archiving a session",
		.Auto_Cleanup_Tip     = "Stops the sandbox and removes its backing git worktree",
		.Stop_And_Remove      = "Stop and remove",
		.Edit                 = "Edit",
		.Remove               = "Remove",
		.Save                 = "Save",
		.Cancel               = "Cancel",
		.Field_Name           = "Name",
		.Field_Runtime        = "Runtime",
		.Field_Image          = "Image",
		.Field_Template       = "VM template",
		.Field_Cpus           = "CPUs",
		.Field_Memory         = "Memory",
		.Field_Allow_Network  = "Allow network",
		.Unsupported_Platform = "Local sandboxes require macOS on Apple Silicon.",
		.Cpus_Fmt             = "%d CPUs",
	},
	.ES = {
		.Title                = "Sandboxes",
		.Mode_Sandbox         = "Sandbox",
		.Runtimes             = "Motores",
		.Profiles             = "Perfiles",
		.Active_Sandboxes     = "Sandboxes activos",
		.Add_Profile          = "Añadir perfil",
		.Not_Installed        = "No instalado",
		.Version_Fmt          = "Versión %s",
		.Version_Images_1     = "Versión %s · 1 imagen",
		.Version_Images_N     = "Versión %s · %d imágenes",
		.Copied               = "Copiado",
		.Copy_Cmd_Tip         = "Copiar comando de instalación",
		.Refresh_Tip          = "Comprobar motores instalados",
		.Network              = "Con red",
		.Offline              = "Sin red",
		.Auto_Cleanup         = "Eliminar sandboxes al archivar una sesión",
		.Auto_Cleanup_Tip     = "Detiene el sandbox y elimina su worktree de git",
		.Stop_And_Remove      = "Detener y eliminar",
		.Edit                 = "Editar",
		.Remove               = "Eliminar",
		.Save                 = "Guardar",
		.Cancel               = "Cancelar",
		.Field_Name           = "Nombre",
		.Field_Runtime        = "Motor",
		.Field_Image          = "Imagen",
		.Field_Template       = "Plantilla VM",
		.Field_Cpus           = "CPUs",
		.Field_Memory         = "Memoria",
		.Field_Allow_Network  = "Permitir red",
		.Unsupported_Platform = "Los sandboxes locales requieren macOS con Apple Silicon.",
		.Cpus_Fmt             = "%d CPUs",
	},
	.ZH = {
		.Title                = "沙盒",
		.Mode_Sandbox         = "沙盒",
		.Runtimes             = "运行时",
		.Profiles             = "配置",
		.Active_Sandboxes     = "运行中的沙盒",
		.Add_Profile          = "添加配置",
		.Not_Installed        = "未安装",
		.Version_Fmt          = "版本 %s",
		.Version_Images_1     = "版本 %s · 1 个镜像",
		.Version_Images_N     = "版本 %s · %d 个镜像",
		.Copied               = "已复制",
		.Copy_Cmd_Tip         = "复制安装命令",
		.Refresh_Tip          = "检查已安装的运行时",
		.Network              = "联网",
		.Offline              = "离线",
		.Auto_Cleanup         = "归档会话时移除沙盒",
		.Auto_Cleanup_Tip     = "停止沙盒并移除关联的 git 工作树",
		.Stop_And_Remove      = "停止并移除",
		.Edit                 = "编辑",
		.Remove               = "移除",
		.Save                 = "保存",
		.Cancel               = "取消",
		.Field_Name           = "名称",
		.Field_Runtime        = "运行时",
		.Field_Image          = "镜像",
		.Field_Template       = "虚拟机模板",
		.Field_Cpus           = "CPU",
		.Field_Memory         = "内存",
		.Field_Allow_Network  = "允许联网",
		.Unsupported_Platform = "本地沙盒需要搭载 Apple Silicon 的 macOS。",
		.Cpus_Fmt             = "%d 核",
	},
	.JA = {
		.Title                = "サンドボックス",
		.Mode_Sandbox         = "サンドボックス",
		.Runtimes             = "ランタイム",
		.Profiles             = "プロファイル",
		.Active_Sandboxes     = "実行中のサンドボックス",
		.Add_Profile          = "プロファイルを追加",
		.Not_Installed        = "未インストール",
		.Version_Fmt          = "バージョン %s",
		.Version_Images_1     = "バージョン %s · 1 イメージ",
		.Version_Images_N     = "バージョン %s · %d イメージ",
		.Copied               = "コピー済み",
		.Copy_Cmd_Tip         = "インストールコマンドをコピー",
		.Refresh_Tip          = "インストール済みのランタイムを確認",
		.Network              = "ネットワーク",
		.Offline              = "オフライン",
		.Auto_Cleanup         = "セッションをアーカイブ時にサンドボックスを削除",
		.Auto_Cleanup_Tip     = "サンドボックスを停止し、紐づく git worktree を削除します",
		.Stop_And_Remove      = "停止して削除",
		.Edit                 = "編集",
		.Remove               = "削除",
		.Save                 = "保存",
		.Cancel               = "キャンセル",
		.Field_Name           = "名前",
		.Field_Runtime        = "ランタイム",
		.Field_Image          = "イメージ",
		.Field_Template       = "VM テンプレート",
		.Field_Cpus           = "CPU",
		.Field_Memory         = "メモリ",
		.Field_Allow_Network  = "ネットワークを許可",
		.Unsupported_Platform = "ローカルサンドボックスには Apple Silicon 搭載の macOS が必要です。",
		.Cpus_Fmt             = "%d コア",
	},
	.KO = {
		.Title                = "샌드박스",
		.Mode_Sandbox         = "샌드박스",
		.Runtimes             = "런타임",
		.Profiles             = "프로필",
		.Active_Sandboxes     = "실행 중인 샌드박스",
		.Add_Profile          = "프로필 추가",
		.Not_Installed        = "설치되지 않음",
		.Version_Fmt          = "버전 %s",
		.Version_Images_1     = "버전 %s · 이미지 1개",
		.Version_Images_N     = "버전 %s · 이미지 %d개",
		.Copied               = "복사됨",
		.Copy_Cmd_Tip         = "설치 명령 복사",
		.Refresh_Tip          = "설치된 런타임 확인",
		.Network              = "네트워크",
		.Offline              = "오프라인",
		.Auto_Cleanup         = "세션 보관 시 샌드박스 제거",
		.Auto_Cleanup_Tip     = "샌드박스를 중지하고 연결된 git worktree를 제거합니다",
		.Stop_And_Remove      = "중지 및 제거",
		.Edit                 = "편집",
		.Remove               = "제거",
		.Save                 = "저장",
		.Cancel               = "취소",
		.Field_Name           = "이름",
		.Field_Runtime        = "런타임",
		.Field_Image          = "이미지",
		.Field_Template       = "VM 템플릿",
		.Field_Cpus           = "CPU",
		.Field_Memory         = "메모리",
		.Field_Allow_Network  = "네트워크 허용",
		.Unsupported_Platform = "로컬 샌드박스에는 Apple Silicon이 탑재된 macOS가 필요합니다.",
		.Cpus_Fmt             = "%d코어",
	},
}

sbtr :: proc(loc: Locale, id: Sandbox_Str) -> string {
	return SANDBOX_STRINGS[loc][id]
}

SANDBOX_UI_MAX_ROWS :: 32

Sandbox_Settings_Page :: struct {
	refresh_r:       Rect,
	copy_cmd_r:      [Sandbox_Runtime]Rect,
	copied_t:        [Sandbox_Runtime]f32,
	add_btn_r:       Rect,
	cleanup_sw_r:    Rect,
	// Profile rows
	prof_count:      int,
	prof_ids:        [SANDBOX_UI_MAX_ROWS][64]u8,
	prof_id_lens:    [SANDBOX_UI_MAX_ROWS]int,
	prof_row_r:      [SANDBOX_UI_MAX_ROWS]Rect,
	prof_net_r:      [SANDBOX_UI_MAX_ROWS]Rect,
	prof_edit_r:     [SANDBOX_UI_MAX_ROWS]Rect,
	prof_del_r:      [SANDBOX_UI_MAX_ROWS]Rect,
	// Active sandbox rows
	inst_count:      int,
	inst_ids:        [SANDBOX_UI_MAX_ROWS][64]u8,
	inst_id_lens:    [SANDBOX_UI_MAX_ROWS]int,
	inst_stop_r:     [SANDBOX_UI_MAX_ROWS]Rect,
	// Inline Add / Edit profile form
	form_open:       bool,
	form_edit_id:    [64]u8,
	form_edit_len:   int,
	form_rt:         Sandbox_Runtime,
	form_network:    bool,
	form_focus:      int, // 0 name, 1 image, 2 cpus, 3 memory
	form_field_r:    [4]Rect,
	form_rt_r:       [Sandbox_Runtime]Rect,
	form_net_sw_r:   Rect,
	form_save_r:     Rect,
	form_cancel_r:   Rect,
	form_err_buf:    [128]u8,
	form_err_len:    int,
	drawn_at:        time.Tick,
}

g_sandbox_ui := Sandbox_Settings_Page{form_focus = -1, form_network = true}
g_sandbox_fields: [4]Text_Field

@(private = "file")
sb_ui_set_field :: proc(f: ^Text_Field, s: string) {
	field_clear(f)
	if len(s) > 0 do _ = field_append_text(f, s, true)
}

@(private = "file")
sb_ui_open_add_form :: proc() {
	u := &g_sandbox_ui
	u.form_open = true
	u.form_edit_len = 0
	u.form_rt = .Apple_Container
	u.form_network = true
	u.form_focus = 0
	u.form_err_len = 0
	sb_ui_set_field(&g_sandbox_fields[0], "")
	sb_ui_set_field(&g_sandbox_fields[1], "ubuntu:24.04")
	sb_ui_set_field(&g_sandbox_fields[2], "4")
	sb_ui_set_field(&g_sandbox_fields[3], "4G")
}

@(private = "file")
sb_ui_open_edit_form :: proc(p: ^Sandbox_Profile) {
	if p == nil do return
	u := &g_sandbox_ui
	u.form_open = true
	u.form_edit_len = copy(u.form_edit_id[:], p.id)
	u.form_rt = p.runtime
	u.form_network = p.allow_network
	u.form_focus = 0
	u.form_err_len = 0
	sb_ui_set_field(&g_sandbox_fields[0], p.name)
	sb_ui_set_field(&g_sandbox_fields[1], p.image)
	sb_ui_set_field(&g_sandbox_fields[2], fmt.tprintf("%d", p.cpus))
	sb_ui_set_field(&g_sandbox_fields[3], p.memory)
}

@(private = "file")
sb_ui_close_form :: proc() {
	u := &g_sandbox_ui
	u.form_open = false
	u.form_edit_len = 0
	u.form_focus = -1
	u.form_err_len = 0
}

@(private = "file")
sb_ui_submit_form :: proc() -> bool {
	u := &g_sandbox_ui
	sandbox_ensure_loaded()
	name := strings.trim_space(field_str(&g_sandbox_fields[0]))
	image := strings.trim_space(field_str(&g_sandbox_fields[1]))
	cpus_s := strings.trim_space(field_str(&g_sandbox_fields[2]))
	mem := strings.trim_space(field_str(&g_sandbox_fields[3]))
	cpus, cok := strconv.parse_int(cpus_s, 10)
	if !cok do cpus = 0
	edit_id := string(u.form_edit_id[:u.form_edit_len])
	_, err_msg := sandbox_upsert_profile(&g_sandbox.cfg, edit_id, name, u.form_rt, image, cpus, mem, u.form_network)
	if len(err_msg) > 0 {
		u.form_err_len = copy(u.form_err_buf[:], err_msg)
		return false
	}
	sandbox_save_global()
	sb_ui_close_form()
	return true
}

@(private = "file")
sb_ui_draw_form :: proc(dl: ^Draw_List, loc: Locale, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	u := &g_sandbox_ui
	cy := y
	if !skin_draw_groove(dl, x, cy, w, th) do draw_rect(dl, Rect{x, cy, w, 1}, th.border)
	cy += 14

	// Runtime segmented toggle (Apple Container / Tart)
	draw_text_ellipsized(dl, sbtr(loc, .Field_Runtime), x, Rect{x, cy, w, 18}, w, 12.0, th.text_muted, .Regular)
	cy += 22
	rx := x
	for rt in Sandbox_Runtime {
		lbl := sandbox_runtime_name(rt)
		bw := measure_text(lbl, 12.5, .Regular) + 26
		br := Rect{rx, cy, bw, 28}
		u.form_rt_r[rt] = br
		sel := u.form_rt == rt
		hov := live && rect_contains(br, mx, my)
		if !skin_draw_tab(dl, br, sel, hov, th, br.h * 0.5) {
			fill := sel ? th.active_fill : (hov ? th.hover_fill : Color{0, 0, 0, 0})
			bdr := sel ? th.border_strong : th.border
			draw_rect(dl, br, fill, 7.0, bdr, 1.0)
		}
		draw_text_center(dl, lbl, br, 12.5, skin_tab_fg(th, sel, hov, sel || hov ? th.text : th.text_secondary), sel ? .Medium : .Regular)
		rx += bw + 8
	}
	cy += 38

	// Name & Image side by side
	half_w := (w - 12) * 0.5
	ime: [4]f32
	draw_text_ellipsized(dl, sbtr(loc, .Field_Name), x, Rect{x, cy, half_w, 18}, half_w, 12.0, th.text_muted, .Regular)
	img_lbl := u.form_rt == .Tart_VM ? sbtr(loc, .Field_Template) : sbtr(loc, .Field_Image)
	draw_text_ellipsized(dl, img_lbl, x + half_w + 12, Rect{x + half_w + 12, cy, half_w, 18}, half_w, 12.0, th.text_muted, .Regular)
	cy += 20
	u.form_field_r[0] = Rect{x, cy, half_w, 32}
	u.form_field_r[1] = Rect{x + half_w + 12, cy, half_w, 32}
	draw_ff_text_input(dl, u.form_field_r[0], &g_sandbox_fields[0], "Ubuntu 24.04", u.form_focus == 0, th, &ime, 8.0)
	img_ph := u.form_rt == .Tart_VM ? "macos-sequoia-base" : "ubuntu:24.04"
	draw_ff_text_input(dl, u.form_field_r[1], &g_sandbox_fields[1], img_ph, u.form_focus == 1, th, &ime, 8.0)
	cy += 42

	// CPUs, Memory, Allow network
	small_w := min(110.0, (w - 24) * 0.28)
	draw_text_ellipsized(dl, sbtr(loc, .Field_Cpus), x, Rect{x, cy, small_w, 18}, small_w, 12.0, th.text_muted, .Regular)
	draw_text_ellipsized(dl, sbtr(loc, .Field_Memory), x + small_w + 12, Rect{x + small_w + 12, cy, small_w, 18}, small_w, 12.0, th.text_muted, .Regular)
	net_x := x + (small_w + 12) * 2 + 8
	draw_text_ellipsized(dl, sbtr(loc, .Field_Allow_Network), net_x, Rect{net_x, cy, max(80.0, x + w - net_x), 18}, max(80.0, x + w - net_x), 12.0, th.text_muted, .Regular)
	cy += 20
	u.form_field_r[2] = Rect{x, cy, small_w, 32}
	u.form_field_r[3] = Rect{x + small_w + 12, cy, small_w, 32}
	draw_ff_text_input(dl, u.form_field_r[2], &g_sandbox_fields[2], "4", u.form_focus == 2, th, &ime, 8.0)
	draw_ff_text_input(dl, u.form_field_r[3], &g_sandbox_fields[3], "4G", u.form_focus == 3, th, &ime, 8.0)
	u.form_net_sw_r = Rect{net_x, cy + 6, skin_switch_w(), 20}
	draw_settings_switch(dl, u.form_net_sw_r, u.form_network, live && rect_contains(u.form_net_sw_r, mx, my), th)
	cy += 42

	if u.form_err_len > 0 {
		err_s := string(u.form_err_buf[:u.form_err_len])
		draw_text_ellipsized(dl, err_s, x, Rect{x, cy, w, 18}, w, 12.0, sbg_failed_color(th), .Regular)
		cy += 22
	}

	sl := sbtr(loc, .Save)
	sr := Rect{x, cy, measure_text(sl, 13.0, .Regular) + 32, 30}
	draw_ff_button(dl, sr, sl, .Primary, th, .Compact, live && rect_contains(sr, mx, my), false, false)
	u.form_save_r = sr

	cl := sbtr(loc, .Cancel)
	cr := Rect{sr.x + sr.w + 8, cy, measure_text(cl, 13.0, .Regular) + 28, 30}
	draw_ff_button(dl, cr, cl, .Ghost, th, .Compact, live && rect_contains(cr, mx, my), false, false)
	u.form_cancel_r = cr
	cy += 42
	return cy
}

sandbox_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> (anim: bool) {
	u := &g_sandbox_ui
	loc := app.locale
	sandbox_ensure_loaded()

	// Refresh runtime probe on page open (cached for 15s, never runs while closed).
	now := time.tick_now()
	reopened := u.drawn_at == {} || time.duration_seconds(time.tick_diff(u.drawn_at, now)) > 1.5
	u.drawn_at = now
	if reopened && !g_sandbox.no_persist {
		sandbox_probe_async()
	}

	for rt in Sandbox_Runtime {
		if u.copied_t[rt] > 0 {
			u.copied_t[rt] = max(0, u.copied_t[rt] - dt)
			anim = true
		}
		u.copy_cmd_r[rt] = {}
	}
	u.refresh_r = {}
	u.add_btn_r = {}
	u.cleanup_sw_r = {}
	u.prof_count = 0
	u.inst_count = 0

	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	px := pane.x + 28
	pw := max(260.0, pane.w - 56)
	live := is_top && rect_contains(vp, mx, my)

	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)

	y := pane.y + 66 - scroll_shown(sa)

	if !sandbox_platform_supported() {
		draw_text_ellipsized(dl, sbtr(loc, .Unsupported_Platform), px, Rect{px, y, pw, 22}, pw, 13.0, th.text_muted, .Regular)
		dl.fade = old_fade
		dl.clip = old_clip
		sa.content_h = 0
		return anim
	}

	// ── 1. Runtimes ──────────────────────────────────────────────────────────
	draw_text_ellipsized(dl, sbtr(loc, .Runtimes), px, Rect{px, y, pw - 36, 20}, pw - 36, 12.0, th.text_muted, .Medium)
	ref_r := Rect{px + pw - 26, y - 3, 26, 24}
	u.refresh_r = ref_r
	ref_hov := live && rect_contains(ref_r, mx, my)
	if !skin_draw_button(dl, ref_r, ref_r.h * 0.5, th, .Secondary, ref_hov, false, -1.0) {
		if ref_hov do draw_rect(dl, ref_r, th.hover_fill, 6.0)
	}
	draw_ui_icon(dl, .Refresh_Cw_01, ref_r.x + ref_r.w * 0.5, ref_r.y + ref_r.h * 0.5, 12.5, ref_hov ? th.text : th.text_muted)
	tip_hov(ref_hov, ref_r, sbtr(loc, .Refresh_Tip), "", 9610)
	y += 26

	RT_ROW_H :: f32(52)
	for rt, ri in ([2]Sandbox_Runtime{.Apple_Container, .Tart_VM}) {
		if ri > 0 {
			if !skin_draw_groove(dl, px, y, pw, th) do draw_rect(dl, Rect{px, y, pw, 1}, th.border)
		}
		rr := Rect{px, y, pw, RT_ROW_H}
		st := &g_sandbox.statuses[rt]
		ic := rt == .Apple_Container ? UI_Icon.Package : UI_Icon.Laptop
		draw_ui_icon(dl, ic, rr.x + 12, rr.y + 18, 14.0, st.installed ? th.text_secondary : th.text_muted)

		tx := rr.x + 32
		right_limit := rr.x + rr.w

		if !st.installed {
			cmd := sandbox_runtime_install_cmd(rt)
			copied := u.copied_t[rt] > 0
			lbl := copied ? sbtr(loc, .Copied) : cmd
			font_pt: f32 = copied ? 12.0 : 11.5
			bw := min(pw * 0.56, measure_text(lbl, font_pt, .Regular) + 34)
			br := Rect{rr.x + rr.w - bw, rr.y + (RT_ROW_H - 28) * 0.5, bw, 28}
			u.copy_cmd_r[rt] = br
			bhov := live && rect_contains(br, mx, my)
			if !skin_draw_button(dl, br, br.h * 0.5, th, .Secondary, bhov, false, -1.0) {
				draw_rect(dl, br, bhov ? th.hover_fill : Color{0, 0, 0, 0}, 7.0, bhov ? th.border_strong : th.border, 1.0)
			}
			if copied {
				draw_ui_icon(dl, .Check, br.x + 14, br.y + br.h * 0.5, 11.5, th.text)
				draw_text_ellipsized(dl, lbl, br.x + 25, br, br.w - 32, font_pt, th.text, .Regular)
			} else {
				draw_text_ellipsized(dl, lbl, br.x + 10, br, br.w - 30, font_pt, bhov ? th.text : th.text_secondary, .Regular)
				draw_ui_icon(dl, .Copy_01, br.x + br.w - 14, br.y + br.h * 0.5, 12.0, bhov ? th.text : th.text_muted)
				tip_hov(bhov, br, sbtr(loc, .Copy_Cmd_Tip), "", 9620 + ri)
			}
			right_limit = br.x - 12
		}

		tw := max(60.0, right_limit - tx)
		draw_text_ellipsized(dl, sandbox_runtime_name(rt), tx, Rect{tx, rr.y + 8, tw, 20}, tw, 13.0, th.text, .Medium)

		sub := sbtr(loc, .Not_Installed)
		if st.installed {
			ver := len(st.version) > 0 ? st.version : "installed"
			if rt == .Tart_VM && len(g_sandbox.tart_images) > 0 {
				if len(g_sandbox.tart_images) == 1 {
					sub = fmt.tprintf(sbtr(loc, .Version_Images_1), ver)
				} else {
					sub = fmt.tprintf(sbtr(loc, .Version_Images_N), ver, len(g_sandbox.tart_images))
				}
			} else if len(st.version) > 0 {
				sub = fmt.tprintf(sbtr(loc, .Version_Fmt), st.version)
			} else {
				sub = ver
			}
		}
		draw_text_ellipsized(dl, sub, tx, Rect{tx, rr.y + 28, tw, 18}, tw, 12.0, th.text_muted, .Regular)
		y += RT_ROW_H
	}

	// ── 2. Profiles ──────────────────────────────────────────────────────────
	y += 20
	draw_text_ellipsized(dl, sbtr(loc, .Profiles), px, Rect{px, y + 4, pw - 120, 20}, pw - 120, 12.0, th.text_muted, .Medium)
	if !u.form_open {
		add_lbl := sbtr(loc, .Add_Profile)
		aw := measure_text(add_lbl, 12.5, .Regular) + 26
		ar := Rect{px + pw - aw, y - 1, aw, 28}
		u.add_btn_r = ar
		draw_ff_button(dl, ar, add_lbl, .Outline, th, .Compact, live && rect_contains(ar, mx, my), false, false)
	}
	y += 34

	if u.form_open {
		y = sb_ui_draw_form(dl, loc, px, y, pw, th, mx, my, live)
	}

	PROF_ROW_H :: f32(52)
	for &p, i in g_sandbox.cfg.profiles {
		if i >= SANDBOX_UI_MAX_ROWS do break
		if i > 0 {
			if !skin_draw_groove(dl, px, y, pw, th) do draw_rect(dl, Rect{px, y, pw, 1}, th.border)
		}
		rr := Rect{px, y, pw, PROF_ROW_H}
		u.prof_count = i + 1
		u.prof_id_lens[i] = copy(u.prof_ids[i][:], p.id)
		u.prof_row_r[i] = rr
		u.prof_net_r[i] = {}
		u.prof_edit_r[i] = {}
		u.prof_del_r[i] = {}

		hov := live && rect_contains(rr, mx, my)
		if hov {
			hr := Rect{rr.x - 8, rr.y + 2, rr.w + 16, rr.h - 4}
			if !skin_draw_hover_row(dl, hr, 8.0, th) do draw_rect(dl, hr, th.hover_fill, 8.0)
		}

		// Right to left: Network / Offline toggle flush right, then subtle hover-only Edit & Remove icons.
		net_lbl := p.allow_network ? sbtr(loc, .Network) : sbtr(loc, .Offline)
		nw := measure_text(net_lbl, 12.0, .Regular) + 20
		nr := Rect{rr.x + rr.w - nw, rr.y + (PROF_ROW_H - 24) * 0.5, nw, 24}
		u.prof_net_r[i] = nr
		nh := live && rect_contains(nr, mx, my)
		net_skin := skin_draw_button(dl, nr, nr.h * 0.5, th, .Secondary, nh, false, -1.0)
		if !net_skin {
			draw_rect(dl, nr, nh ? th.active_fill : Color{0, 0, 0, 0}, 6.0, nh ? th.border_strong : th.border, 1.0)
		}
		draw_text_center(dl, net_lbl, nr, 12.0, net_skin ? (p.allow_network ? th.text : th.text_muted) : (nh ? th.text : (p.allow_network ? th.text_secondary : th.text_muted)), .Regular)

		rx := nr.x - 8
		if len(g_sandbox.cfg.profiles) > 1 {
			dr := Rect{rx - 26, rr.y + (PROF_ROW_H - 24) * 0.5, 26, 24}
			u.prof_del_r[i] = dr
			if hov {
				dh := live && rect_contains(dr, mx, my)
				if !skin_draw_button(dl, dr, dr.h * 0.5, th, .Secondary, dh, false, -1.0) {
					if dh do draw_rect(dl, dr, th.active_fill, 6.0)
				}
				draw_ui_icon(dl, .X_Close, dr.x + dr.w * 0.5, dr.y + dr.h * 0.5, 12.0, dh ? sbg_failed_color(th) : th.text_muted)
				tip_hov(dh, dr, sbtr(loc, .Remove), "", 9650 + i)
			}
			rx = dr.x - 4
		}
		er := Rect{rx - 26, rr.y + (PROF_ROW_H - 24) * 0.5, 26, 24}
		u.prof_edit_r[i] = er
		if hov {
			eh := live && rect_contains(er, mx, my)
			if !skin_draw_button(dl, er, er.h * 0.5, th, .Secondary, eh, false, -1.0) {
				if eh do draw_rect(dl, er, th.active_fill, 6.0)
			}
			draw_ui_icon(dl, .Edit_03, er.x + er.w * 0.5, er.y + er.h * 0.5, 12.0, eh ? th.text : th.text_muted)
			tip_hov(eh, er, sbtr(loc, .Edit), "", 9700 + i)
		}
		text_right := hov ? er.x - 8 : nr.x - 12

		tw := max(60.0, text_right - rr.x)
		draw_text_ellipsized(dl, p.name, rr.x, Rect{rr.x, rr.y + 8, tw, 20}, tw, 13.0, th.text, .Medium)
		meta := fmt.tprintf("%s · %s · %s · %s", sandbox_runtime_name(p.runtime), p.image, fmt.tprintf(sbtr(loc, .Cpus_Fmt), p.cpus), p.memory)
		draw_text_ellipsized(dl, meta, rr.x, Rect{rr.x, rr.y + 28, tw, 18}, tw, 12.0, th.text_muted, .Regular)
		y += PROF_ROW_H
	}

	// ── 3. Auto-cleanup on archive ───────────────────────────────────────────
	y += 10
	if !skin_draw_groove(dl, px, y, pw, th) do draw_rect(dl, Rect{px, y, pw, 1}, th.border)
	y += 14
	lbl_r := Rect{px, y + 4, min(pw - 60, measure_text(sbtr(loc, .Auto_Cleanup), 13.0, .Regular) + 4), 20}
	draw_text_ellipsized(dl, sbtr(loc, .Auto_Cleanup), px, lbl_r, pw - 60, 13.0, th.text, .Regular)
	tip_hov(live && rect_contains(lbl_r, mx, my), lbl_r, sbtr(loc, .Auto_Cleanup_Tip), "", 9630)
	sw_r := Rect{px + pw - skin_switch_w(), y + 4, skin_switch_w(), 20}
	u.cleanup_sw_r = sw_r
	draw_settings_switch(dl, sw_r, g_sandbox.cfg.auto_cleanup, live && rect_contains(sw_r, mx, my), th)
	y += 38

	// ── 4. Active sandboxes (ONLY shown when >= 1 sandbox is running!) ───────
	if len(g_sandbox.cfg.instances) > 0 {
		y += 12
		draw_text_ellipsized(dl, sbtr(loc, .Active_Sandboxes), px, Rect{px, y, pw, 20}, pw, 12.0, th.text_muted, .Medium)
		y += 26
		INST_ROW_H :: f32(52)
		for &inst, i in g_sandbox.cfg.instances {
			if i >= SANDBOX_UI_MAX_ROWS do break
			if i > 0 {
				if !skin_draw_groove(dl, px, y, pw, th) do draw_rect(dl, Rect{px, y, pw, 1}, th.border)
			}
			rr := Rect{px, y, pw, INST_ROW_H}
			u.inst_count = i + 1
			u.inst_id_lens[i] = copy(u.inst_ids[i][:], inst.sandbox_id)

			stop_lbl := sbtr(loc, .Stop_And_Remove)
			stw := measure_text(stop_lbl, 12.0, .Regular) + 22
			str := Rect{rr.x + rr.w - stw, rr.y + (INST_ROW_H - 26) * 0.5, stw, 26}
			u.inst_stop_r[i] = str
			shov := live && rect_contains(str, mx, my)
			if !skin_draw_button(dl, str, str.h * 0.5, th, .Secondary, shov, false, -1.0) {
				draw_rect(dl, str, shov ? th.hover_fill : Color{0, 0, 0, 0}, 7.0, shov ? th.border_strong : th.border, 1.0)
			}
			draw_text_center(dl, stop_lbl, str, 12.0, shov ? sbg_failed_color(th) : th.text_secondary, .Regular)

			tw := max(60.0, str.x - 12 - rr.x)
			title := len(inst.profile_name) > 0 ? fmt.tprintf("%s · %s", inst.sandbox_id, inst.profile_name) : inst.sandbox_id
			draw_text_ellipsized(dl, title, rr.x, Rect{rr.x, rr.y + 8, tw, 20}, tw, 13.0, th.text, .Medium)
			detail := len(inst.branch) > 0 \
				? fmt.tprintf("%s · %s · %s", sandbox_runtime_name(inst.runtime), inst.image, inst.branch) \
				: fmt.tprintf("%s · %s", sandbox_runtime_name(inst.runtime), inst.image)
			draw_text_ellipsized(dl, detail, rr.x, Rect{rr.x, rr.y + 28, tw, 18}, tw, 12.0, th.text_muted, .Regular)
			y += INST_ROW_H
		}
	}

	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = y + 16 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	anim |= draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt)
	return anim
}

sandbox_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_sandbox_ui
	sandbox_ensure_loaded()

	if u.refresh_r.w > 0 && rect_contains(u.refresh_r, x, y) {
		sandbox_probe_async(force = true)
		return true
	}

	for rt in Sandbox_Runtime {
		if u.copy_cmd_r[rt].w > 0 && rect_contains(u.copy_cmd_r[rt], x, y) {
			cmd := sandbox_runtime_install_cmd(rt)
			diri_os_clipboard_set(raw_data(cmd), i32(len(cmd)))
			u.copied_t[rt] = 1.5
			return true
		}
	}

	if u.add_btn_r.w > 0 && rect_contains(u.add_btn_r, x, y) {
		sb_ui_open_add_form()
		return true
	}

	if u.form_open {
		for rt in Sandbox_Runtime {
			if u.form_rt_r[rt].w > 0 && rect_contains(u.form_rt_r[rt], x, y) {
				if u.form_rt != rt {
					u.form_rt = rt
					cur_img := strings.trim_space(field_str(&g_sandbox_fields[1]))
					if rt == .Tart_VM && (len(cur_img) == 0 || cur_img == "ubuntu:24.04") {
						def_tpl := len(g_sandbox.tart_images) > 0 ? g_sandbox.tart_images[0].name : "macos-sequoia-base"
						sb_ui_set_field(&g_sandbox_fields[1], def_tpl)
					} else if rt == .Apple_Container && (len(cur_img) == 0 || cur_img == "macos-sequoia-base") {
						sb_ui_set_field(&g_sandbox_fields[1], "ubuntu:24.04")
					}
				}
				return true
			}
		}
		for fi in 0 ..< 4 {
			if rect_contains(u.form_field_r[fi], x, y) {
				u.form_focus = fi
				return true
			}
		}
		if rect_contains(u.form_net_sw_r, x, y) {
			u.form_network = !u.form_network
			return true
		}
		if rect_contains(u.form_save_r, x, y) {
			_ = sb_ui_submit_form()
			return true
		}
		if rect_contains(u.form_cancel_r, x, y) {
			sb_ui_close_form()
			return true
		}
	}

	for i in 0 ..< u.prof_count {
		pid := string(u.prof_ids[i][:u.prof_id_lens[i]])
		if u.prof_net_r[i].w > 0 && rect_contains(u.prof_net_r[i], x, y) {
			if p := sandbox_find_profile(&g_sandbox.cfg, pid); p != nil {
				p.allow_network = !p.allow_network
				sandbox_save_global()
			}
			return true
		}
		if u.prof_edit_r[i].w > 0 && rect_contains(u.prof_edit_r[i], x, y) {
			sb_ui_open_edit_form(sandbox_find_profile(&g_sandbox.cfg, pid))
			return true
		}
		if u.prof_del_r[i].w > 0 && rect_contains(u.prof_del_r[i], x, y) {
			if sandbox_remove_profile(&g_sandbox.cfg, pid) do sandbox_save_global()
			return true
		}
	}

	if u.cleanup_sw_r.w > 0 && rect_contains(u.cleanup_sw_r, x, y) {
		g_sandbox.cfg.auto_cleanup = !g_sandbox.cfg.auto_cleanup
		for &p in g_sandbox.cfg.profiles do p.auto_cleanup = g_sandbox.cfg.auto_cleanup
		sandbox_save_global()
		return true
	}

	for i in 0 ..< u.inst_count {
		if u.inst_stop_r[i].w > 0 && rect_contains(u.inst_stop_r[i], x, y) {
			sid := string(u.inst_ids[i][:u.inst_id_lens[i]])
			_ = sandbox_stop_and_remove_async(sid, remove_worktree = true)
			return true
		}
	}

	return false
}

@(private = "file")
sb_ui_on_page :: proc(app: ^App_State) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	return ok && top.id == ID_SETTINGS_DIALOG && app.settings_tab == .Sandboxes
}

sandbox_settings_escape :: proc(app: ^App_State) -> bool {
	if !sb_ui_on_page(app) do return false
	if g_sandbox_ui.form_open {
		sb_ui_close_form()
		return true
	}
	return false
}

sandbox_settings_key :: proc(app: ^App_State, e: Event) -> bool {
	if !sb_ui_on_page(app) do return false
	u := &g_sandbox_ui
	if !u.form_open || u.form_focus < 0 || u.form_focus >= 4 do return false
	fld := &g_sandbox_fields[u.form_focus]
	h := field_history_for(fld, i64(u.form_focus))
	field_history_sync(h, app.elapsed_sec)
	#partial switch e.key {
	case .Escape:
		sb_ui_close_form()
		return true
	case .Enter:
		_ = sb_ui_submit_form()
		return true
	case .Tab:
		u.form_focus = (u.form_focus + ((e.mods & MOD_SHIFT) != 0 ? 3 : 1)) % 4
		return true
	}
	if cmd := edit_cmd_from_key(e.key, e.mods); cmd != .None {
		if cmd == .Paste || cmd == .Paste_Inline {
			buf: [512]u8
			n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
			if n > 0 && field_append_text(fld, strings.trim_space(string(buf[:n]))) do field_history_sync(h, app.elapsed_sec)
		} else if _, changed := edit_field_apply(fld, cmd, false, h, app.elapsed_sec); changed {
			field_history_sync(h, app.elapsed_sec)
		}
		return true
	}
	field_handle_event(fld, e)
	return true
}

sandbox_settings_text :: proc(app: ^App_State, e: Event) -> bool {
	if !sb_ui_on_page(app) do return false
	u := &g_sandbox_ui
	if !u.form_open || u.form_focus < 0 || u.form_focus >= 4 do return false
	fld := &g_sandbox_fields[u.form_focus]
	if e.kind == .Text do field_history_sync(field_history_for(fld, i64(u.form_focus)), app.elapsed_sec)
	field_handle_event(fld, e)
	return true
}
