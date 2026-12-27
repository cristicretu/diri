package diri

import "core:fmt"
import "core:strings"

// ── Screen-sharing Privacy Mode ──────────────────────────────────────────────
//
// Default OFF. Toggleable via Command Palette ("Privacy mode" / "Mask sensitive
// details"), Settings › General, and the bindable shortcut `view.privacyMode`
// (default ⌘⇧H / Ctrl+Shift+H).
//
// When active:
//   - Masks detected API keys/secrets, email addresses, and pairing codes live
//     in rendered chat messages, composer input preview, and phone/remote panels.
//   - Replaces specific session/project paths in toolbar chrome with "Diri"
//     and hides git branch/PR metadata.
//   - Shows a single quiet toolbar indicator ("Privacy") ONLY while active;
//     clicking it turns Privacy Mode off. Zero visual noise when off.

Privacy_Mode_State :: struct {
	active:     bool,
	toolbar_r:  Rect,
	toggle_gen: u64,
}

g_privacy: Privacy_Mode_State

privacy_mode_active :: proc() -> bool {
	return g_privacy.active
}

privacy_mode_set :: proc(on: bool) {
	if g_privacy.active == on do return
	g_privacy.active = on
	g_privacy.toggle_gen += 1
	if on {
		// Never leave an unmasked secret revealed inside an open chip popover.
		g_secret_chips.revealed = false
	} else {
		g_privacy.toolbar_r = {}
	}
}

privacy_mode_toggle :: proc() {
	privacy_mode_set(!g_privacy.active)
}

// ── Localized copy (plain sentence-case, anti-slop compliant) ────────────────

Privacy_Str :: enum u8 {
	Setting_Title,
	Setting_Tip,
	Cmd_On,
	Cmd_Off,
	Toolbar_Label,
	Toolbar_Tip,
	Phone_Hidden,
	Secure_All,
	Tip_Secure_All,
	Chip_Saved,
	Rename,
	Save_Label,
	Reveal,
	Hide,
	Hidden_Short,
	Hidden_In_Privacy,
	Secure_To_File,
	Paste_As_Text,
	Remove_Chip,
}

@(rodata)
PRIVACY_STRINGS := [Locale][Privacy_Str]string{
	.EN = {
		.Setting_Title     = "Privacy mode",
		.Setting_Tip       = "Mask secrets, emails, pairing codes, and project paths while sharing your screen",
		.Cmd_On            = "Privacy mode",
		.Cmd_Off           = "Turn off privacy mode",
		.Toolbar_Label     = "Privacy",
		.Toolbar_Tip       = "Privacy mode is on · Click to turn off",
		.Phone_Hidden      = "Pairing code hidden while privacy mode is on.",
		.Secure_All        = "Secure all",
		.Tip_Secure_All    = "Save keys to private files and send only file paths",
		.Chip_Saved        = "Saved",
		.Rename            = "Rename",
		.Save_Label        = "Save",
		.Reveal            = "Reveal",
		.Hide              = "Hide",
		.Hidden_Short      = "Hidden",
		.Hidden_In_Privacy = "Hidden in privacy mode",
		.Secure_To_File    = "Secure to file",
		.Paste_As_Text     = "Paste as text",
		.Remove_Chip       = "Remove",
	},
	.ES = {
		.Setting_Title     = "Modo privacidad",
		.Setting_Tip       = "Oculta claves, correos, códigos de enlace y rutas al compartir pantalla",
		.Cmd_On            = "Modo privacidad",
		.Cmd_Off           = "Desactivar modo privacidad",
		.Toolbar_Label     = "Privacidad",
		.Toolbar_Tip       = "Modo privacidad activo · Haz clic para desactivar",
		.Phone_Hidden      = "El código de enlace está oculto en modo privacidad.",
		.Secure_All        = "Proteger todo",
		.Tip_Secure_All    = "Guarda las claves en archivos privados y envía solo sus rutas",
		.Chip_Saved        = "Guardada",
		.Rename            = "Renombrar",
		.Save_Label        = "Guardar",
		.Reveal            = "Mostrar",
		.Hide              = "Ocultar",
		.Hidden_Short      = "Oculto",
		.Hidden_In_Privacy = "Oculto en modo privacidad",
		.Secure_To_File    = "Guardar en archivo",
		.Paste_As_Text     = "Pegar como texto",
		.Remove_Chip       = "Quitar",
	},
	.ZH = {
		.Setting_Title     = "隐私模式",
		.Setting_Tip       = "共享屏幕时隐藏密钥、邮箱、配对码和项目路径",
		.Cmd_On            = "隐私模式",
		.Cmd_Off           = "关闭隐私模式",
		.Toolbar_Label     = "隐私",
		.Toolbar_Tip       = "隐私模式已开启 · 点击关闭",
		.Phone_Hidden      = "隐私模式开启时隐藏配对码。",
		.Secure_All        = "全部保护",
		.Tip_Secure_All    = "将密钥保存到私有文件，仅在提示中引用文件路径",
		.Chip_Saved        = "已保存",
		.Rename            = "重命名",
		.Save_Label        = "保存",
		.Reveal            = "显示",
		.Hide              = "隐藏",
		.Hidden_Short      = "已隐藏",
		.Hidden_In_Privacy = "隐私模式下已隐藏",
		.Secure_To_File    = "保存到文件",
		.Paste_As_Text     = "作为文本粘贴",
		.Remove_Chip       = "移除",
	},
	.JA = {
		.Setting_Title     = "プライバシーモード",
		.Setting_Tip       = "画面共有中にシークレット、メールアドレス、ペアリングコード、プロジェクトパスを隠します",
		.Cmd_On            = "プライバシーモード",
		.Cmd_Off           = "プライバシーモードをオフ",
		.Toolbar_Label     = "プライバシー",
		.Toolbar_Tip       = "プライバシーモードがオン · クリックしてオフ",
		.Phone_Hidden      = "プライバシーモードがオンの間、ペアリングコードは非表示です。",
		.Secure_All        = "すべて保護",
		.Tip_Secure_All    = "キーを非公開ファイルに保存し、ファイルパスだけを送ります",
		.Chip_Saved        = "保存済み",
		.Rename            = "名前を変更",
		.Save_Label        = "保存",
		.Reveal            = "表示",
		.Hide              = "隠す",
		.Hidden_Short      = "非表示",
		.Hidden_In_Privacy = "プライバシーモードで非表示",
		.Secure_To_File    = "ファイルに保護保存",
		.Paste_As_Text     = "テキストとして貼り付け",
		.Remove_Chip       = "削除",
	},
	.KO = {
		.Setting_Title     = "프라이버시 모드",
		.Setting_Tip       = "화면 공유 시 시크릿, 이메일, 페어링 코드, 프로젝트 경로를 가립니다",
		.Cmd_On            = "프라이버시 모드",
		.Cmd_Off           = "프라이버시 모드 끄기",
		.Toolbar_Label     = "프라이버시",
		.Toolbar_Tip       = "프라이버시 모드 켜짐 · 클릭하여 끄기",
		.Phone_Hidden      = "프라이버시 모드가 켜져 있는 동안 페어링 코드가 숨겨집니다.",
		.Secure_All        = "모두 보호",
		.Tip_Secure_All    = "키를 비공개 파일에 저장하고 파일 경로만 전달합니다",
		.Chip_Saved        = "저장됨",
		.Rename            = "이름 변경",
		.Save_Label        = "저장",
		.Reveal            = "보기",
		.Hide              = "숨기기",
		.Hidden_Short      = "숨김",
		.Hidden_In_Privacy = "프라이버시 모드에서 숨김",
		.Secure_To_File    = "파일에 안전하게 저장",
		.Paste_As_Text     = "텍스트로 붙여넣기",
		.Remove_Chip       = "제거",
	},
}

privacy_tr :: proc(s: Privacy_Str) -> string {
	return PRIVACY_STRINGS[g_app.locale][s]
}

privacy_tr_loc :: proc(loc: Locale, s: Privacy_Str) -> string {
	return PRIVACY_STRINGS[loc][s]
}

// ── Live text redaction (secrets, emails, pairing codes & tokens) ────────────

@(private = "file")
Redact_Span :: struct {
	start: int,
	end:   int,
	repl:  string,
}

@(private = "file")
priv_overlaps :: proc(spans: []Redact_Span, a, b: int) -> bool {
	for s in spans {
		if a < s.end && b > s.start do return true
	}
	return false
}

@(private = "file")
priv_is_email_local :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') ||
		b == '.' || b == '_' || b == '%' || b == '+' || b == '-'
}

@(private = "file")
priv_is_domain_char :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '.' || b == '-'
}

@(private = "file")
priv_is_url_val_char :: proc(b: u8) -> bool {
	return b > ' ' && b < 0x7F && b != '&' && b != '"' && b != '\'' && b != ')' && b != ']' && b != '>' && b != ',' && b != ';' && b != '`'
}

@(private = "file")
priv_is_code_char :: proc(b: u8) -> bool {
	return (b >= '0' && b <= '9') || (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || b == '-'
}

@(private = "file")
priv_has_digit :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] >= '0' && s[i] <= '9' do return true
	}
	return false
}

@(private = "file")
priv_collect_spans :: proc(text: string, allocator := context.temp_allocator) -> []Redact_Span {
	if len(text) < 5 do return nil
	spans := make([dynamic]Redact_Span, 0, 8, allocator)

	// 1. Detected API keys, bearer tokens, and .env secrets.
	if secs := secret_detect_spans(text, context.temp_allocator); len(secs) > 0 {
		for m in secs {
			val := text[m.val_start:m.val_end]
			repl := secret_mask_preview(val, m.prefix, allocator)
			append(&spans, Redact_Span{start = m.val_start, end = m.val_end, repl = repl})
		}
	}

	// 2. Pairing links (IP:port/?token=...), standalone `token=...`, and pairing codes in prose.
	for i := 0; i < len(text); {
		b := text[i]
		// Pairing URL with private/Tailscale IP + port + token query param: mask host:port too.
		if (b == 'h' || b == 'H') && i + 16 <= len(text) && (strings.has_prefix(text[i:], "http://") || strings.has_prefix(text[i:], "https://")) {
			scheme_len := text[i + 4] == 's' ? 8 : 7
			h0 := i + scheme_len
			h1 := h0
			for h1 < len(text) && ((text[h1] >= '0' && text[h1] <= '9') || text[h1] == '.' || text[h1] == ':') do h1 += 1
			host_port := text[h0:h1]
			if (strings.has_prefix(host_port, "100.") || strings.has_prefix(host_port, "192.168.") || strings.has_prefix(host_port, "10.")) && strings.contains(text[h1:min(len(text), h1 + 32)], "token=") {
				if !priv_overlaps(spans[:], h0, h1) {
					append(&spans, Redact_Span{start = h0, end = h1, repl = "•••.•••.•••.•••"})
					i = h1
					continue
				}
			}
		}

		// Query/param token: `token=<val>` (e.g. http://100.64.0.1:8791/?token=...)
		if (b == 't' || b == 'T') && i + 10 <= len(text) && strings.equal_fold(text[i:i + 6], "token=") {
			if i == 0 || text[i - 1] == '?' || text[i - 1] == '&' || text[i - 1] == ' ' || text[i - 1] == '\t' || text[i - 1] == '"' || text[i - 1] == '\'' {
				v0 := i + 6
				v1 := v0
				for v1 < len(text) && priv_is_url_val_char(text[v1]) do v1 += 1
				if v1 - v0 >= 4 && !priv_overlaps(spans[:], v0, v1) {
					append(&spans, Redact_Span{start = v0, end = v1, repl = "••••••••"})
					i = v1
					continue
				}
			}
		}

		// Pairing / verification codes: "pairing code: 482-910", "pairing code 847291", "pair code: ABCD-1234"
		if (b == 'p' || b == 'P' || b == 'c' || b == 'C') && i + 10 <= len(text) {
			matched_kw := 0
			for kw in ([]string{"pairing code", "pair code", "code:"}) {
				if i + len(kw) <= len(text) && strings.equal_fold(text[i:i + len(kw)], kw) {
					if i == 0 || !priv_is_email_local(text[i - 1]) {
						matched_kw = len(kw)
						break
					}
				}
			}
			if matched_kw > 0 {
				p := i + matched_kw
				for p < len(text) && (text[p] == ':' || text[p] == '=' || text[p] == ' ' || text[p] == '\t' || text[p] == '`') do p += 1
				p1 := p
				for p1 < len(text) && priv_is_code_char(text[p1]) do p1 += 1
				code := text[p:p1]
				if len(code) >= 6 && len(code) <= 32 && priv_has_digit(code) && !priv_overlaps(spans[:], p, p1) {
					append(&spans, Redact_Span{start = p, end = p1, repl = "••••••"})
					i = p1
					continue
				}
			}
		}

		// Email addresses: local@domain.tld
		if b == '@' && i > 0 && i + 4 < len(text) {
			l := i
			for l > 0 && priv_is_email_local(text[l - 1]) do l -= 1
			// Trim leading dots/dashes that aren't part of the address.
			for l < i && (text[l] == '.' || text[l] == '-') do l += 1
			r := i + 1
			for r < len(text) && priv_is_domain_char(text[r]) do r += 1
			for r > i + 1 && (text[r - 1] == '.' || text[r - 1] == '-') do r -= 1
			local := text[l:i]
			dom := text[i + 1:r]
			dot := strings.last_index_byte(dom, '.')
			// Require a real domain with TLD >= 2 alpha chars, and not a preceding '/' (like URLs/paths).
			if len(local) >= 1 && dot > 0 && len(dom) - dot - 1 >= 2 && len(dom) - dot - 1 <= 12 {
				tld := dom[dot + 1:]
				tld_ok := true
				for k in 0 ..< len(tld) {
					c := tld[k]
					if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) {
						tld_ok = false
						break
					}
				}
				if tld_ok && !priv_overlaps(spans[:], l, r) {
					append(&spans, Redact_Span{start = l, end = r, repl = "••••@••••"})
					i = r
					continue
				}
			}
		}

		i += 1
	}

	if len(spans) == 0 do return nil
	// Sort by start offset.
	for k in 1 ..< len(spans) {
		key := spans[k]
		j := k - 1
		for j >= 0 && spans[j].start > key.start {
			spans[j + 1] = spans[j]
			j -= 1
		}
		spans[j + 1] = key
	}
	return spans[:]
}

// Pure redaction helper: always masks secrets, emails, and pairing codes in `text`.
// Returns `text` unchanged (zero allocation) when nothing sensitive is found.
privacy_mask_text :: proc(text: string, allocator := context.temp_allocator) -> string {
	spans := priv_collect_spans(text, context.temp_allocator)
	if len(spans) == 0 do return text
	sb := strings.builder_make(0, len(text), allocator)
	cur := 0
	for s in spans {
		if s.start < cur do continue
		if s.start > cur do strings.write_string(&sb, text[cur:s.start])
		strings.write_string(&sb, s.repl)
		cur = s.end
	}
	if cur < len(text) do strings.write_string(&sb, text[cur:])
	return strings.to_string(sb)
}

// Redacts `text` only when Privacy Mode is currently active.
privacy_redact_text :: proc(text: string, allocator := context.temp_allocator) -> string {
	if !g_privacy.active || len(text) < 5 do return text
	return privacy_mask_text(text, allocator)
}

// Maps a raw byte offset through sorted non-overlapping `spans` into the redacted string.
@(private = "file")
priv_map_pos :: proc(spans: []Redact_Span, raw_pos: int) -> int {
	delta := 0
	for s in spans {
		if raw_pos <= s.start do break
		if raw_pos >= s.end {
			delta += len(s.repl) - (s.end - s.start)
		} else {
			// Caret inside a masked span snaps to the end of its masked replacement.
			return s.start + delta + len(s.repl)
		}
	}
	return raw_pos + delta
}

// Redacts composer text for live display while keeping caret & selection byte offsets aligned.
privacy_redact_composer_display :: proc(
	text: string,
	cur_pos, sel_lo, sel_hi: int,
	allocator := context.temp_allocator,
) -> (disp: string, out_cur, out_lo, out_hi: int) {
	out_cur, out_lo, out_hi = cur_pos, sel_lo, sel_hi
	if !g_privacy.active || len(text) < 5 do return text, cur_pos, sel_lo, sel_hi
	spans := priv_collect_spans(text, context.temp_allocator)
	if len(spans) == 0 do return text, cur_pos, sel_lo, sel_hi

	sb := strings.builder_make(0, len(text), allocator)
	cur := 0
	for s in spans {
		if s.start < cur do continue
		if s.start > cur do strings.write_string(&sb, text[cur:s.start])
		strings.write_string(&sb, s.repl)
		cur = s.end
	}
	if cur < len(text) do strings.write_string(&sb, text[cur:])
	disp = strings.to_string(sb)
	out_cur = clamp(priv_map_pos(spans, cur_pos), 0, len(disp))
	out_lo = clamp(priv_map_pos(spans, sel_lo), 0, len(disp))
	out_hi = clamp(priv_map_pos(spans, sel_hi), 0, len(disp))
	return
}

// ── Quiet toolbar indicator (ONLY rendered while Privacy Mode is active) ─────

privacy_toolbar_width :: proc(loc: Locale) -> f32 {
	if !g_privacy.active do return 0
	return measure_text(privacy_tr_loc(loc, .Toolbar_Label), 12.0, .Regular) + 32.0
}

// Draws the quiet Privacy indicator ending at `right` when Privacy Mode is on.
// Returns the new right edge for controls to its left. Draws zero pixels when off.
privacy_toolbar_draw :: proc(dl: ^Draw_List, app: ^App_State, right, hdr_y, hdr_h: f32, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	if !g_privacy.active {
		g_privacy.toolbar_r = {}
		return right
	}
	lbl := privacy_tr_loc(app.locale, .Toolbar_Label)
	w := measure_text(lbl, 12.0, .Regular) + 32.0
	h: f32 = 24.0
	r := Rect{right - w, hdr_y + (hdr_h - h) * 0.5, w, h}
	g_privacy.toolbar_r = r
	hov := !blocked && rect_contains(r, mx, my)
	fill := hov ? th.active_fill : th.hover_fill
	draw_rect(dl, r, fill, 7.0)
	mid_y := r.y + r.h * 0.5
	col := skin_titlebar_fg(th, hov ? th.text : th.text_secondary)
	draw_ui_icon(dl, .Eye_Off, r.x + 12.0, mid_y, 12.5, col)
	draw_text_centered_y(dl, lbl, r.x + 22.0, r, 12.0, col, .Regular)
	tip_hov(hov, r, privacy_tr_loc(app.locale, .Toolbar_Tip), keys_symbols(.Privacy_Mode), 9410)
	return r.x - 8.0
}

privacy_toolbar_click :: proc(x, y: f32) -> bool {
	if !g_privacy.active || g_privacy.toolbar_r.w <= 0 do return false
	if rect_contains(g_privacy.toolbar_r, x, y) {
		privacy_mode_set(false)
		return true
	}
	return false
}

privacy_toolbar_hover :: proc(mx, my: f32) -> bool {
	return g_privacy.active && g_privacy.toolbar_r.w > 0 && rect_contains(g_privacy.toolbar_r, mx, my)
}

// ── Command Palette integration ──────────────────────────────────────────────

privacy_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	if n_in >= len(out) do return n_in
	lbl := privacy_tr_loc(app.locale, g_privacy.active ? .Cmd_Off : .Cmd_On)
	if contains_ci(lbl, query) || contains_ci("Privacy mode", query) || contains_ci("Mask sensitive details", query) {
		out[n_in] = Cmd_Entry{
			kind      = .Toggle_Privacy_Mode,
			agent_idx = -1,
			label     = lbl,
			shortcut  = keys_label(.Privacy_Mode),
		}
		return n_in + 1
	}
	return n_in
}

privacy_cmd_execute :: proc(app: ^App_State) {
	_ = app
	privacy_mode_toggle()
}
