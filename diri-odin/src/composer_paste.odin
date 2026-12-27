package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Large text pastes (>= 32 KiB) become collapsible pasted-text chips in the composer instead of
// flooding the editor. ⌘⇧V (Ctrl+Shift+V on Linux/Windows) bypasses auto-chipping and pastes raw
// text inline. On send, every chip's full text is appended cleanly to the outgoing prompt.

PASTE_MAX            :: 16 << 20
PASTE_CHIP_THRESHOLD :: 32 * 1024 // 32 KiB (32,768 bytes)
PASTE_CHIP_CAP       :: 8
PASTE_CHIP_H         :: f32(24.0) // Fluid Functionalism ComboboxChip h-6
PASTE_CHIP_GAP       :: f32(6.0)
PASTE_PREVIEW_H      :: f32(112.0)
PASTE_PREVIEW_BYTES  :: 2048
PASTE_TAG_OPEN       :: "<pasted-text"
PASTE_TAG_CLOSE      :: "</pasted-text>"

Composer_Paste_Chip :: struct {
	text:       string, // heap: full pasted text
	byte_len:   int,
	line_count: int,
	label_buf:  [64]u8,
	label_len:  int,
}

Composer_Paste_Chips :: struct {
	chips:  [PASTE_CHIP_CAP]Composer_Paste_Chip,
	n:      int,
	open1:  int, // 1-based index of expanded preview chip (0 = none)
	pill_r: [PASTE_CHIP_CAP]Rect,
	x_r:    [PASTE_CHIP_CAP]Rect,
}

g_paste_chips: Composer_Paste_Chips

// ── Formatting & threshold helpers (pure; tested) ────────────────────────────

paste_count_lines :: proc(text: string) -> int {
	if len(text) == 0 do return 0
	n := 1
	end := len(text)
	// A trailing newline terminates the last line rather than starting an empty extra line.
	if end > 0 && text[end - 1] == '\n' do end -= 1
	for i in 0 ..< end {
		if text[i] == '\n' do n += 1
	}
	return n
}

paste_format_size :: proc(bytes: int, allocator := context.temp_allocator) -> string {
	if bytes < 1024 do return fmt.aprintf("%d B", max(0, bytes), allocator = allocator)
	if bytes < 1024 * 1024 {
		kb := (bytes + 512) / 1024
		return fmt.aprintf("%d KB", max(1, kb), allocator = allocator)
	}
	mb10 := (bytes * 10 + (1024 * 1024) / 2) / (1024 * 1024)
	return fmt.aprintf("%d.%d MB", mb10 / 10, mb10 % 10, allocator = allocator)
}

paste_format_label :: proc(bytes, lines: int, allocator := context.temp_allocator) -> string {
	sz := paste_format_size(bytes, context.temp_allocator)
	unit := lines == 1 ? "line" : "lines"
	return fmt.aprintf("Pasted text · %s · %d %s", sz, lines, unit, allocator = allocator)
}

composer_paste_should_chip :: proc(byte_len: int, force_inline: bool) -> bool {
	return !force_inline && byte_len >= PASTE_CHIP_THRESHOLD && byte_len <= PASTE_MAX
}

paste_chip_label :: proc(c: ^Composer_Paste_Chip) -> string {
	return string(c.label_buf[:c.label_len])
}

// ── State management ─────────────────────────────────────────────────────────

@(private = "file")
paste_chip_free :: proc(c: ^Composer_Paste_Chip) {
	delete(c.text)
	c^ = {}
}

composer_paste_chip_add :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > PASTE_MAX do return false
	text := text
	if g_paste_chips.n >= PASTE_CHIP_CAP { // full: the last one holds this paste too
		last := &g_paste_chips.chips[PASTE_CHIP_CAP - 1]
		text = strings.concatenate({last.text, strings.has_suffix(last.text, "\n") ? "\n" : "\n\n", text}, context.temp_allocator)
		paste_chip_free(last)
		g_paste_chips.n -= 1
	}
	lines := paste_count_lines(text)
	lbl := paste_format_label(len(text), lines, context.temp_allocator)
	c := &g_paste_chips.chips[g_paste_chips.n]
	c^ = Composer_Paste_Chip{
		text       = strings.clone(text),
		byte_len   = len(text),
		line_count = lines,
	}
	c.label_len = min(len(lbl), len(c.label_buf))
	copy(c.label_buf[:c.label_len], lbl[:c.label_len])
	g_paste_chips.n += 1
	g_paste_chips.open1 = 0
	return true
}

composer_paste_chip_remove :: proc(idx: int) {
	if idx < 0 || idx >= g_paste_chips.n do return
	paste_chip_free(&g_paste_chips.chips[idx])
	copy(g_paste_chips.chips[idx:g_paste_chips.n - 1], g_paste_chips.chips[idx + 1:g_paste_chips.n])
	g_paste_chips.chips[g_paste_chips.n - 1] = {}
	g_paste_chips.n -= 1
	g_paste_chips.open1 = 0
}

composer_paste_clear :: proc() {
	if g_paste_chips.n == 0 do return
	for i in 0 ..< g_paste_chips.n do paste_chip_free(&g_paste_chips.chips[i])
	g_paste_chips.n = 0
	g_paste_chips.open1 = 0
	g_paste_chips.pill_r = {}
	g_paste_chips.x_r = {}
}

// If a single pasted string is a recognized forge PR/MR or issue tracker URL, attaches it as an
// inline context chip ("!123", "ENG-412", "PROJ-88") and kicks off async metadata enrichment.
@(private = "file")
composer_paste_try_forge_url :: proc(app: ^App_State, text: string) -> bool {
	trimmed := strings.trim_space(text)
	if len(trimmed) < 12 || len(trimmed) > 512 || strings.contains_any(trimmed, " \t\r\n") do return false
	ref, ok := forge_parse_url(trimmed, context.temp_allocator)
	if !ok do return false
	tok := composer_context_attach_link(ref, "", "", "", .Unknown, context.temp_allocator)
	if len(tok) == 0 do return false
	ins := strings.concatenate({tok, " "}, context.temp_allocator)
	if !field_append_text(&app.composer_field, ins, true) do return false
	cwd := mention_project_root()
	tid := ""
	if th := app_active_store_thread(app); th != nil {
		tid = th.id
		if len(th.cwd) > 0 do cwd = th.cwd
	}
	forge_enrich_request(ref, tok, cwd, tid)
	return true
}

// Applies a plain-text paste to the composer: detected secrets become reviewable chips, single
// forge/tracker URLs become compact inline chips, and >= 32 KiB becomes a paste chip unless
// `force_inline` is set. Text that exceeds remaining field capacity also chips so nothing is
// silently truncated.
composer_paste_text :: proc(app: ^App_State, text: string, force_inline: bool = false) -> (chipped: bool, applied: bool) {
	if app == nil || len(text) == 0 || len(text) > PASTE_MAX do return false, false
	if !force_inline && composer_secrets_intercept_paste(app, text, false) {
		return true, true
	}
	if !force_inline && composer_paste_try_forge_url(app, text) {
		return true, true
	}
	room := FIELD_CAP - app.composer_field.len + len(field_selected_text(&app.composer_field))
	if composer_paste_should_chip(len(text), force_inline) || (!force_inline && len(text) >= room) {
		return true, composer_paste_chip_add(text)
	}
	if len(text) > room do return true, composer_paste_chip_add(text) // inline was asked for, but the box can't hold it
	return false, field_append_text(&app.composer_field, text, true)
}

// The files or the picture on the clipboard become attachments. False when it has neither.
composer_paste_files :: proc(app: ^App_State) -> bool {
	save_dir := fmt.ctprintf("%s/pasted-images", diri_data_dir(context.temp_allocator))
	if !composer_attach_paths(app, clip_files(save_dir)) do return false
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

// True when clipboard text was auto-chipped (detected secrets, large paste >= 32 KiB, or larger
// than field room), or was too long to take at all, which it says. `force_inline` (⌘⇧V / Ctrl+Shift+V)
// chips only what the field can't hold; false = the caller pastes inline.
composer_paste_as_file :: proc(app: ^App_State, force_inline: bool = false) -> bool {
	room := FIELD_CAP - app.composer_field.len + len(field_selected_text(&app.composer_field))
	n := int(diri_os_clipboard_text_len())
	if n <= 0 || force_inline && n < room do return false
	if n > PASTE_MAX {
		app_notice(.Paste_Too_Long)
		return true
	}
	txt := clip_text(context.allocator)
	defer delete(txt)
	if len(txt) == 0 do return false
	if !force_inline {
		if composer_secrets_intercept_paste(app, txt, false) do return true
		if composer_paste_try_forge_url(app, txt) do return true
		if n < PASTE_CHIP_THRESHOLD && n < room do return false
	}
	if !composer_paste_chip_add(txt) do return false
	// A chip bypasses the field paste. Its images still belong in the attachment strip.
	if inline_clip_matches(txt) {
		for img in g_image_clip.images do _ = composer_add_attachment(app, img.path, false)
	}
	return true
}

// ── Send payload expansion & sent-bubble splitting ───────────────────────────

composer_paste_compose :: proc(prompt: string, allocator := context.temp_allocator) -> string {
	if g_paste_chips.n == 0 do return prompt
	sb := strings.builder_make(allocator)
	if len(prompt) > 0 {
		strings.write_string(&sb, prompt)
		strings.write_string(&sb, "\n\n")
	}
	for i in 0 ..< g_paste_chips.n {
		c := &g_paste_chips.chips[i]
		if i > 0 do strings.write_string(&sb, "\n\n")
		fmt.sbprintf(&sb, "<pasted-text label=\"%s\">\n", paste_chip_label(c))
		strings.write_string(&sb, c.text)
		if len(c.text) > 0 && c.text[len(c.text) - 1] != '\n' do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, PASTE_TAG_CLOSE)
	}
	return strings.to_string(sb)
}

// Splits trailing `<pasted-text label="...">...</pasted-text>` blocks off a sent prompt so the
// chat bubble stays compact while the agent receives every pasted byte.
prompt_split_pasted :: proc(text: string, allocator := context.temp_allocator) -> (body: string, labels: []string) {
	body, labels, _ = prompt_take_pasted(text, allocator)
	return
}

// The same, with what each block holds (slices of `text`).
prompt_take_pasted :: proc(text: string, allocator := context.temp_allocator) -> (body: string, labels, pastes: []string) {
	trimmed := strings.trim_right(text, " \t\r\n")
	if !strings.has_suffix(trimmed, PASTE_TAG_CLOSE) do return text, nil, nil
	found := make([dynamic]string, 0, 2, allocator)
	held := make([dynamic]string, 0, 2, allocator)
	cur := trimmed
	for strings.has_suffix(cur, PASTE_TAG_CLOSE) {
		open := strings.last_index(cur, PASTE_TAG_OPEN)
		if open < 0 do break
		if open > 0 && cur[open - 1] != '\n' do break
		gt := strings.index_byte(cur[open:], '>')
		if gt < 0 do break
		tag := cur[open:open + gt]
		lbl := "Pasted text"
		if q0 := strings.index(tag, `label="`); q0 >= 0 {
			rest := tag[q0 + 7:]
			if q1 := strings.index_byte(rest, '"'); q1 >= 0 do lbl = rest[:q1]
		}
		append(&found, lbl)
		append(&held, strings.trim_prefix(cur[open + gt + 1:len(cur) - len(PASTE_TAG_CLOSE)], "\n"))
		cur = strings.trim_right(cur[:open], " \t\r\n")
	}
	if len(found) == 0 do return text, nil, nil
	// Reverse into original paste order.
	for i, j := 0, len(found) - 1; i < j; i, j = i + 1, j - 1 {
		found[i], found[j] = found[j], found[i]
		held[i], held[j] = held[j], held[i]
	}
	return cur, found[:], held[:]
}

// A prompt going back into the box to be edited: pasted text as chips again, and words the box can't
// hold as one more. Returns what goes in the box.
composer_take_pasted :: proc(prompt: string) -> string {
	body, labels, pastes := prompt_take_pasted(prompt)
	if len(body) > FIELD_CAP {
		_ = composer_paste_chip_add(body)
		body = ""
	}
	for p, i in pastes {
		bare := strings.trim_suffix(p, "\n") // the one composer_paste_compose adds
		_ = composer_paste_chip_add(paste_format_label(len(bare), paste_count_lines(bare)) == labels[i] ? bare : p)
	}
	return body
}

prompt_strip_pasted :: proc(text: string) -> string {
	body, _ := prompt_split_pasted(text, context.temp_allocator)
	return body
}

// ── Composer UI layout, drawing & interaction ────────────────────────────────

composer_paste_chips_backspace :: proc(app: ^App_State) -> bool {
	if g_paste_chips.n == 0 || app.composer_field.len > 0 || app.composer_field.marked_len > 0 do return false
	composer_paste_chip_remove(g_paste_chips.n - 1)
	return true
}

composer_paste_chips_click :: proc(app: ^App_State, x, y: f32) -> bool {
	for i in 0 ..< g_paste_chips.n {
		if rect_contains(g_paste_chips.x_r[i], x, y) {
			composer_paste_chip_remove(i)
			app.beh.focused_id = ID_COMPOSER_INPUT
			return true
		}
		if rect_contains(g_paste_chips.pill_r[i], x, y) {
			g_paste_chips.open1 = g_paste_chips.open1 == i + 1 ? 0 : i + 1
			app.beh.focused_id = ID_COMPOSER_INPUT
			return true
		}
	}
	return false
}

@(private = "file")
paste_chip_width :: proc(c: ^Composer_Paste_Chip, max_w: f32) -> f32 {
	tw := measure_text(paste_chip_label(c), 12.0, .Regular)
	return clamp(tw + 54.0, 112.0, max(112.0, max_w))
}

composer_paste_chips_area_h :: proc(comp_w: f32) -> f32 {
	if g_paste_chips.n == 0 do return 0
	max_w := max(120.0, comp_w - 28.0)
	x: f32 = 0
	rows := 1
	for i in 0 ..< g_paste_chips.n {
		pw := paste_chip_width(&g_paste_chips.chips[i], max_w)
		if x > 0 && x + pw > max_w {
			rows += 1
			x = 0
		}
		x += pw + PASTE_CHIP_GAP
	}
	h := f32(10.0) + f32(rows) * PASTE_CHIP_H + f32(max(0, rows - 1)) * PASTE_CHIP_GAP
	if g_paste_chips.open1 > 0 && g_paste_chips.open1 <= g_paste_chips.n {
		h += PASTE_PREVIEW_H + 8.0
	}
	return h
}

composer_paste_chips_draw :: proc(dl: ^Draw_List, box: Rect, y_off: f32, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	g_paste_chips.pill_r = {}
	g_paste_chips.x_r = {}
	if g_paste_chips.n == 0 do return 0
	x0 := box.x + 14.0
	max_x := box.x + box.w - 14.0
	max_w := max(120.0, max_x - x0)
	ax := x0
	ay := box.y + 10.0 + y_off

	for i in 0 ..< g_paste_chips.n {
		c := &g_paste_chips.chips[i]
		pw := paste_chip_width(c, max_w)
		if ax > x0 && ax + pw > max_x {
			ax = x0
			ay += PASTE_CHIP_H + PASTE_CHIP_GAP
		}
		pr := Rect{ax, ay, pw, PASTE_CHIP_H}
		g_paste_chips.pill_r[i] = pr
		expanded := g_paste_chips.open1 == i + 1
		// Hover × replaces the leading icon in place (concentric 20pt circle inside 24pt pill).
		btn_d := PASTE_CHIP_H - 4.0
		xr := Rect{pr.x + 2.0, pr.y + 2.0, btn_d, btn_d}
		g_paste_chips.x_r[i] = xr
		p_hov := !blocked && rect_contains(pr, mx, my)
		x_hov := !blocked && rect_contains(xr, mx, my)
		// Fluid Functionalism ComboboxChip (preset=bb1CK): borderless soft bg-hover full capsule.
		base_fill := th.dark ? Color{1, 1, 1, 0.085} : Color{0, 0, 0, 0.058}
		hov_fill := th.dark ? Color{1, 1, 1, 0.12} : Color{0, 0, 0, 0.085}
		fill := expanded ? th.active_fill : (p_hov ? hov_fill : base_fill)
		if !skin_draw_token(dl, pr, false) do draw_rect(dl, pr, fill, PASTE_CHIP_H * 0.5)
		mid_y := pr.y + pr.h * 0.5
		if p_hov {
			if x_hov do draw_rect(dl, xr, th.active_fill, btn_d * 0.5)
			draw_ui_icon(dl, .X_Close, xr.x + btn_d * 0.5, xr.y + btn_d * 0.5, 9.5, x_hov ? th.text : th.text_secondary)
		} else {
			draw_ui_icon(dl, .File_06, xr.x + btn_d * 0.5, mid_y, 11.5, th.text_muted)
		}
		draw_text_ellipsized(dl, paste_chip_label(c), pr.x + 26.0, pr, max(20.0, pr.w - 49.0), 12.0, th.text, .Regular)

		// Chevron indicates collapsible preview.
		draw_chevron_down(dl, pr.x + pr.w - 14.0, mid_y, p_hov && !x_hov ? th.text : th.text_muted, expanded)

		ax += pw + PASTE_CHIP_GAP
	}

	end_y := ay + PASTE_CHIP_H
	if g_paste_chips.open1 > 0 && g_paste_chips.open1 <= g_paste_chips.n {
		c := &g_paste_chips.chips[g_paste_chips.open1 - 1]
		py := end_y + 6.0
		// Hairline left bar + clipped monospace preview (no nested card).
		draw_rect(dl, Rect{box.x + 18.0, py + 2.0, 2.0, PASTE_PREVIEW_H - 4.0}, th.border_strong, 1.0)
		pr := Rect{box.x + 28.0, py, max(60.0, box.w - 44.0), PASTE_PREVIEW_H}
		old_clip := clip_push(dl, pr)
		old_fade := dl.fade
		dl.fade = scroll_fade_make(pr, 0, PASTE_PREVIEW_H + 32.0)
		prev_len := utf8_prefix_len(c.text, PASTE_PREVIEW_BYTES)
		rest := c.text[:prev_len]
		ly := pr.y
		lh: f32 = 16.0
		for line in strings.split_lines_iterator(&rest) {
			if ly > pr.y + pr.h do break
			l := strings.trim_right(line, "\r")
			draw_text_ellipsized(dl, l, pr.x, Rect{pr.x, ly, pr.w, lh}, pr.w, 11.0, th.text_muted, .Mono)
			ly += lh
		}
		dl.fade = old_fade
		dl.clip = old_clip
		end_y = py + PASTE_PREVIEW_H + 2.0
	}
	return end_y - (box.y + y_off)
}

@(private = "file")
paste_write_file :: proc(data_dir: string, text: []u8) -> string {
	dir := fmt.tprintf("%s/pasted-text", data_dir)
	if !os.exists(dir) && os.make_directory(dir, {.Read_User, .Write_User, .Execute_User}) != nil do return ""
	path := fmt.tprintf("%s/pasted-%d.txt", dir, time.to_unix_nanoseconds(time.now()) / 1_000_000)
	if os.write_entire_file(path, text, {.Read_User, .Write_User}) != nil do return ""
	return path
}

@(test)
test_paste_too_long_is_kept_whole_in_a_file :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "diri-paste-*", context.temp_allocator)
	if derr != nil do return
	defer os.remove_all(dir)
	text := make([]u8, FIELD_CAP * 2, context.temp_allocator)
	for &b, i in text do b = u8('a' + i % 26)
	path := paste_write_file(dir, text)
	testing.expect(t, len(path) > 0, "written")
	back, err := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, err == nil && string(back) == string(text), "every byte is there")
}

@(test)
test_field_takes_a_long_paste :: proc(t: ^testing.T) {
	f := new(Text_Field)
	defer free(f)
	text := make([]u8, 40_000, context.temp_allocator)
	for &b, i in text do b = u8('a' + i % 26)
	testing.expect(t, field_append_text(f, string(text), true), "pasted")
	testing.expect_value(t, f.len, 40_000)
	testing.expect(t, field_str(f) == string(text), "nothing cut")
}
