package diri

import "core:math/bits"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"

// ── Reply author gutter + sent-message attachments ──────────────────────────
// Assistant replies read like a group chat: the provider logo sits in the left gutter,
// level with the reply's first line, on the first reply of a run only. A run is broken by
// the person's own message or by a model change; a change also gets one quiet centred
// "Switched to X" line, because two models from one provider share a logo. The model name
// and time are on hover (logo tooltip, meta row under the reply). While the agent works,
// the line beside that logo says what it is doing (turn_pages.odin).
//
// Sent attachments follow Fluid Functionalism's ChatMessage: 64pt rounded thumbnails in a
// right-aligned row above the bubble, files as compact chips in the same row, and an
// attachment-only message has no text bubble.

Reply_Head :: enum u8 {
	Continue, // same model as the reply just above, no prompt between: no logo
	First,    // first reply after a prompt (or of the thread): logo
	Switch,   // the model changed: "Switched to X" line, then logo
	Named,    // group chat: a tagged agent's block, or the main agent right after one: name row, logo beside it
}

REPLY_GUTTER_DX :: f32(18.0) // logo centre, left of the text column
REPLY_LOGO_PT   :: f32(15.0)
REPLY_LINE_CY   :: f32(13.0) // first-line centre below the content top (steps toggle = 26pt)
REPLY_TEXT_PAD  :: f32(2.5)  // a 21pt text line starts this far down so its centre is on REPLY_LINE_CY
REPLY_LEAD      :: f32(14.0) // room above the first reply of a run (the prompt's hover row lives here)
REPLY_SWITCH_H  :: f32(30.0) // the "Switched to X" line
REPLY_META_H    :: f32(24.0) // hover row under a settled reply (Copy, time)
REPLY_META_UP   :: f32(12.0) // the row sits this far up into the reply's trailing paragraph gap
REPLY_THINK_H   :: f32(26.0)
REPLY_NAME_H    :: f32(24.0) // group chat author name row (its centre is level with REPLY_LINE_CY of the logo)
REPLY_NAME_PT   :: f32(12.5)

USER_BUBBLE_R   :: f32(18.0)
USER_THUMB      :: f32(64.0)
USER_THUMB_R    :: f32(14.0)
USER_ATT_GAP    :: f32(6.0)
USER_FILE_H     :: f32(36.0)
USER_ATT_MAX    :: COMPOSER_MAX_ATTACHMENTS

reply_model_id :: #force_inline proc(m: ^Store_Message, thread_model: string) -> string {
	return len(m.model_id) > 0 ? m.model_id : thread_model
}

// Models count as the same author when the ids match or they show the same name.
@(private = "file")
reply_same_author :: proc(a, b: string) -> bool {
	if a == b do return true
	return model_spec_by_id(a).label == model_spec_by_id(b).label
}

// Head for the reply at `mi`. Looks back only to the previous reply, so it is O(1) for a
// normal alternating thread.
reply_head_kind :: proc(msgs: []Store_Message, mi: int, thread_model: string) -> Reply_Head {
	if mi < 0 || mi >= len(msgs) || msgs[mi].from_user do return .First
	if group_is_block(&msgs[mi]) do return .Named // group_chat.odin
	return reply_head_for(msgs[:mi], reply_model_id(&msgs[mi], thread_model), thread_model)
}

// Head for a reply by `model` that would follow `before` (also used for the reply that has
// not arrived yet, so the thinking line sits exactly where the reply will start).
reply_head_for :: proc(before: []Store_Message, model, thread_model: string) -> Reply_Head {
	saw_prompt := false
	for j := len(before) - 1; j >= 0; j -= 1 {
		p := &before[j]
		if reply_bare_steered(p) || group_agent_only(p) do continue // not drawn, so it can't head the next reply
		if p.from_user {
			saw_prompt = true
			continue
		}
		if group_is_block(p) do return reply_same_author(reply_model_id(p, thread_model), model) && !saw_prompt ? .Continue : .Named
		if !reply_same_author(reply_model_id(p, thread_model), model) do return .Switch
		return saw_prompt ? .First : .Continue
	}
	return .First
}

reply_head_h :: proc(k: Reply_Head) -> f32 {
	switch k {
	case .Continue: return 0
	case .First:    return REPLY_LEAD
	case .Switch:   return REPLY_LEAD + REPLY_SWITCH_H
	case .Named:    return REPLY_LEAD + REPLY_NAME_H
	}
	return 0
}

// Extra pad before the content so the first line's centre lands on REPLY_LINE_CY.
reply_content_pad :: proc(m: ^Store_Message, steps_drawn: bool) -> f32 {
	if steps_drawn || len(m.text) == 0 do return 0 // empty: the thinking line takes the slot
	if m.mention.is_cross_agent && len(m.mention.reply_to_sender) > 0 && !group_is_block(m) do return 0
	return REPLY_TEXT_PAD
}

reply_meta_h :: #force_inline proc(live: bool) -> f32 {
	if live do return 0
	return active_skin_spec().bubble_style == .Balloon ? REPLY_META_H + SKIN_REPLY_META_GAP : REPLY_META_H - REPLY_META_UP
}

// Height-cache key salt: the head changes the block height without changing the message.
reply_head_key :: #force_inline proc(key: u64, k: Reply_Head) -> u64 {
	return (key ~ (u64(k) + 1) * 0x9E3779B97F4A7C15) | 1
}

// Height-cache key salt: only the last reply of a run reserves the hover action row.
reply_meta_key :: #force_inline proc(key: u64, has_meta: bool) -> u64 {
	return has_meta ? key : (key ~ 0x517CC1B727220A95) | 1
}

// True when assistant message `mi` ends its same-author run: no visible continuation reply follows it.
reply_run_ends :: proc(msgs: []Store_Message, mi: int, thread_id, thread_model: string, live_idx := -1) -> bool {
	if mi < 0 || mi >= len(msgs) || msgs[mi].from_user do return true
	if group_is_block(&msgs[mi]) do return true
	for j := mi + 1; j < len(msgs); j += 1 {
		if reply_steered_away(&msgs[j], j == live_idx, thread_id, j) do continue
		if msgs[j].from_user do return true
		return reply_head_kind(msgs, j, thread_model) != .Continue
	}
	return true
}

// Inclusive [first, last] bounds of the same-author reply run containing assistant message `mi`.
reply_run_bounds :: proc(msgs: []Store_Message, mi: int, thread_id, thread_model: string, live_idx := -1) -> (first, last: int) {
	if mi < 0 || mi >= len(msgs) || msgs[mi].from_user do return mi, mi
	first, last = mi, mi
	if group_is_block(&msgs[mi]) do return
	for j := mi; j > 0; j -= 1 {
		if reply_head_kind(msgs, j, thread_model) != .Continue do break
		prev := -1
		for k := j - 1; k >= 0; k -= 1 {
			if reply_steered_away(&msgs[k], k == live_idx, thread_id, k) do continue
			prev = k
			break
		}
		if prev < 0 || msgs[prev].from_user || group_is_block(&msgs[prev]) do break
		first = prev
		j = prev + 1
	}
	for j := mi + 1; j < len(msgs); j += 1 {
		if reply_steered_away(&msgs[j], j == live_idx, thread_id, j) do continue
		if msgs[j].from_user || reply_head_kind(msgs, j, thread_model) != .Continue do break
		last = j
	}
	return
}

// Visible prose of one message: hides the internal `(Steered)` and `(Stopped)` markers on replies.
reply_visible_text :: proc(m: ^Store_Message) -> string {
	if m.from_user do return m.text
	if m.text == STEERED_TEXT || m.text == TURN_STOPPED_TEXT do return ""
	return strings.trim_space(m.text)
}

// Visible prose across the whole same-author reply run containing `mi`, joined with blank lines.
reply_run_text :: proc(msgs: []Store_Message, mi: int, thread_id, thread_model: string, live_idx := -1, allocator := context.temp_allocator) -> string {
	if mi < 0 || mi >= len(msgs) do return ""
	if msgs[mi].from_user do return msgs[mi].text
	first, last := reply_run_bounds(msgs, mi, thread_id, thread_model, live_idx)
	sb := strings.builder_make(allocator)
	for j := first; j <= last; j += 1 {
		if reply_steered_away(&msgs[j], j == live_idx, thread_id, j) do continue
		t := reply_visible_text(&msgs[j])
		if len(t) == 0 do continue
		if strings.builder_len(sb) > 0 do strings.write_string(&sb, "\n\n")
		strings.write_string(&sb, t)
	}
	return strings.to_string(sb)
}

reply_run_has_text :: proc(msgs: []Store_Message, mi: int, thread_id, thread_model: string, live_idx := -1) -> bool {
	if mi < 0 || mi >= len(msgs) do return false
	if msgs[mi].from_user do return len(strings.trim_space(msgs[mi].text)) > 0
	first, last := reply_run_bounds(msgs, mi, thread_id, thread_model, live_idx)
	for j := first; j <= last; j += 1 {
		if reply_steered_away(&msgs[j], j == live_idx, thread_id, j) do continue
		if len(reply_visible_text(&msgs[j])) > 0 do return true
	}
	return false
}

@(private = "file")
g_reply_tip_buf: [160]u8

// Logo centres drawn this frame (top to bottom), for headless checks.
g_reply_logos: [16][2]f32
g_reply_logo_n: int

reply_logos_begin :: #force_inline proc() { g_reply_logo_n = 0 }

// The "Switched to X" line (when k == .Switch). Returns the y the logo row starts at.
draw_reply_head :: proc(dl: ^Draw_List, k: Reply_Head, y, col_x, col_w: f32, label: string, loc: Locale, th: ^Theme) -> f32 {
	if k == .Named {
		draw_text_centered_y(dl, label, col_x, Rect{col_x, y + REPLY_LEAD + 1.0, col_w, REPLY_NAME_H}, REPLY_NAME_PT, th.text_secondary, .Medium)
		return y + reply_head_h(k)
	}
	if k != .Switch do return y + reply_head_h(k)
	b: [128]u8
	txt := fmt.bprintf(b[:], "%s %s", tr(loc, .Reply_Switched_To), label)
	r := Rect{col_x, y + 8.0, col_w, REPLY_SWITCH_H - 8.0}
	draw_text_center(dl, txt, r, 11.5, th.text_muted, .Regular)
	return y + reply_head_h(k)
}

// How the logo stands while its agent works (turn_pages.odin): turned, dipping, in a state's colour.
Reply_Mark :: struct {
	angle, scale: f32,
	tinted:       bool,
	tint:         Color,
	hop:          f32, // OpenCode's inner block, 0 down .. 1 up
}

// The author logo in the gutter, level with the first line at `top`.
draw_reply_logo :: proc(dl: ^Draw_List, spec: Model_Spec, ts: i64, col_x, top: f32, th: ^Theme, blocked: bool, mark: Reply_Mark = {scale = 1}) {
	cx := col_x - REPLY_GUTTER_DX
	if skin_has_balloons(th) do cx = max(cx - SKIN_REPLY_MARK, min(cx, dl.clip.x + REPLY_LOGO_PT * 0.5 + 2.0))
	cy := top + REPLY_LINE_CY
	col := skin_logo_tone(th, mark.tinted ? mark.tint : agent_logo_tint(spec.logo_id, th)) // skin_blades.odin
	if mark.hop > 0 && spec.logo_id == .OpenCode do draw_opencode_hop(dl, cx, cy, REPLY_LOGO_PT, col, mark.hop)
	else do draw_agent_logo(dl, spec.logo_id, cx, cy, REPLY_LOGO_PT, col, mark.angle, mark.scale)
	if g_reply_logo_n < len(g_reply_logos) {
		g_reply_logos[g_reply_logo_n] = {cx, cy}
		g_reply_logo_n += 1
	}
	hr := Rect{cx - 11, cy - 11, 22, 22}
	if blocked || !rect_contains(hr, g_tip.mx, g_tip.my) do return
	tip(hr, reply_tip_label(spec.label, ts, g_reply_tip_buf[:]))
}

// OpenCode's logo with the block inside its frame moved up: the same picture twice, the frame without what
// is in it, and the block alone. In the logo's 24 units the opening is 8..16 by 6..18, the block 9..15 by 11..18.
@(private = "file")
draw_opencode_hop :: proc(dl: ^Draw_List, cx, cy, pt: f32, col: Color, hop: f32) {
	u := pt / 24
	x, y := cx - pt * 0.5, cy - pt * 0.5
	part :: proc(dl: ^Draw_List, r: Rect, cx, cy, pt: f32, col: Color, scale: f32 = 1) {
		old := clip_push(dl, r)
		defer dl.clip = old
		if dl.clip.w > 0 && dl.clip.h > 0 do draw_agent_logo(dl, .OpenCode, cx, cy, pt, col, 0, scale)
	}
	part(dl, Rect{x, y, pt, 6 * u}, cx, cy, pt, col)
	part(dl, Rect{x, y + 6 * u, 8.5 * u, 12 * u}, cx, cy, pt, col)
	part(dl, Rect{x + 15.5 * u, y + 6 * u, 8.5 * u, 12 * u}, cx, cy, pt, col)
	part(dl, Rect{x, y + 18 * u, pt, 6 * u}, cx, cy, pt, col)
	up := 5 * u * hop
	part(dl, Rect{x + 8.5 * u, y + 10.5 * u - up, 7 * u, 7.5 * u}, cx, cy - up, pt, col, 0.9999) // between pixels while it moves
}

// "GPT-6.2-Sol · 3:42 PM" (name only when the time is unknown).
reply_tip_label :: proc(label: string, ts: i64, buf: []u8) -> string {
	if ts > 0 {
		t, ok := msg_local_time(ts)
		now, ok2 := msg_local_time(diri_now_unix())
		if ok && ok2 {
			tb: [32]u8
			return fmt.bprintf(buf, "%s · %s", label, msg_time_short(t, now, tb[:]))
		}
	}
	return fmt.bprintf(buf, "%s", label)
}

// The working line: "Thinking · 4s" level with the gutter slot. With `logo` it also draws
// the logo (no reply block yet); otherwise the reply above already carries it.
draw_reply_thinking_row :: proc(dl: ^Draw_List, app: ^App_State, agent_idx: int, spec: Model_Spec, col_x, y, col_w: f32, logo: bool, th: ^Theme, blocked: bool) -> f32 {
	if logo do draw_reply_logo(dl, spec, 0, col_x, y, th, blocked)
	if agent_activity_card_shown(app, agent_idx) do return REPLY_THINK_H + 6.0 // agent_activity.odin
	ebuf: [32]u8
	mbuf: [40]u8
	label, elapsed := agent_activity_display(app, agent_idx, ebuf[:])
	meta := len(elapsed) > 0 ? fmt.bprintf(mbuf[:], "· %s", elapsed) : ""
	pt := size_metrics(app.size_tier).cap_pt + 0.5
	r := Rect{col_x, y, col_w, REPLY_THINK_H}
	lw := min(measure_text(label, pt, .Regular), max(0, col_w - 80))
	draw_text_ellipsized(dl, label, col_x, r, lw + 1, pt, th.text_secondary, .Regular)
	if len(meta) > 0 {
		mcol := th.text_muted
		mcol[3] *= 0.85
		draw_text_centered_y(dl, meta, col_x + lw + 6.0, r, pt - 0.5, mcol, .Regular)
	}
	return REPLY_THINK_H + 6.0
}

// ── Sent attachments ─────────────────────────────────────────────────────────

USER_VIDEO_W :: f32(116)

User_Att_Item :: struct {
	r:      Rect, // relative to the row's top-right corner (x <= 0)
	is_img: bool,
	is_vid: bool,
	idx:    int,
}

User_Att_Layout :: struct {
	items: [USER_ATT_MAX]User_Att_Item,
	count: int,
	h:     f32, // rows only, without the gap to the bubble
}

// Case-insensitive image extension check without allocating.
att_is_image_path :: proc(p: string) -> bool {
	dot := -1
	for i := len(p) - 1; i >= 0 && i >= len(p) - 6; i -= 1 {
		if p[i] == '.' { dot = i; break }
	}
	if dot < 0 do return false
	b: [5]u8
	ext := p[dot + 1:]
	if len(ext) > len(b) do return false
	for i in 0 ..< len(ext) {
		c := ext[i]
		b[i] = (c >= 'A' && c <= 'Z') ? c + 32 : c
	}
	switch string(b[:len(ext)]) {
	case "png", "jpg", "jpeg", "webp", "gif", "bmp", "heic":
		return true
	}
	return false
}

// Case-insensitive video extension check without allocating.
att_is_video_path :: proc(p: string) -> bool {
	dot := -1
	for i := len(p) - 1; i >= 0 && i >= len(p) - 6; i -= 1 {
		if p[i] == '.' { dot = i; break }
	}
	if dot < 0 do return false
	b: [5]u8
	ext := p[dot + 1:]
	if len(ext) > len(b) do return false
	for i in 0 ..< len(ext) {
		c := ext[i]
		b[i] = (c >= 'A' && c <= 'Z') ? c + 32 : c
	}
	switch string(b[:len(ext)]) {
	case "mp4", "mov", "m4v", "webm", "mkv":
		return true
	}
	return false
}

// Strip trailing path separators ("/" or "\\") without collapsing a bare root ("/" or "\\").
att_path_trim :: proc(p: string) -> string {
	s := strings.trim_space(p)
	for len(s) > 1 && (s[len(s) - 1] == '/' || s[len(s) - 1] == '\\') {
		s = s[:len(s) - 1]
	}
	return s
}

// Trailing separator to append to a folder path: match whichever separator appears last.
att_folder_sep :: proc(p: string) -> string {
	return strings.last_index_byte(p, '\\') > strings.last_index_byte(p, '/') ? "\\" : "/"
}

att_base_name :: proc(path: string) -> string {
	p := path
	for len(p) > 1 && (p[len(p) - 1] == '/' || p[len(p) - 1] == '\\') {
		p = p[:len(p) - 1]
	}
	for i := len(p) - 1; i >= 0; i -= 1 {
		if (p[i] == '/' || p[i] == '\\') && i + 1 < len(p) do return p[i + 1:]
	}
	return p
}

// A folder's path is kept with a trailing "/" or "\\" (composer_add_attachment).
att_is_folder :: proc(p: string) -> bool {
	return len(p) > 1 && (p[len(p) - 1] == '/' || p[len(p) - 1] == '\\')
}

att_icon :: proc(p: string) -> UI_Icon {
	if att_is_folder(p) do return .Folder
	if attachment_is_audio(p) do return .Volume_Max
	return .File_06
}

// Room a file tile's icon and name leave for its number, in the message box and in a sent message.
// 2-digit numbers (10..16, when quotes and attachments share the numbering) need extra horizontal room
// so the corner badge doesn't crowd the file/folder icon.
ATT_NUM_W   :: f32(13.0)
ATT_NUM_W_2 :: f32(20.0)

att_num_w :: proc(num: int) -> f32 {
	if num <= 0 do return 0
	return num >= 10 ? ATT_NUM_W_2 : ATT_NUM_W
}

att_is_numbered :: proc(ref_mask: u128, idx: int) -> bool {
	return idx < 128 && ref_mask & (u128(1) << u32(idx)) != 0
}

// Right-aligned wrap layout of the attachment row within `max_w`. `ref_mask`: the numbered ones.
user_att_layout :: proc(atts: []string, max_w: f32, ref_mask: u128 = 0, quotes: u32 = 0) -> (L: User_Att_Layout) {
	n := min(len(atts), USER_ATT_MAX)
	if n == 0 do return
	has_media := false
	for i in 0 ..< n do if att_is_image_path(atts[i]) || att_is_video_path(atts[i]) { has_media = true; break }
	row_h := has_media ? USER_THUMB : USER_FILE_H
	// Lay out left-to-right per line, then shift each line flush right.
	x: f32 = 0
	y: f32 = 0
	line_start := 0
	flush :: proc(L: ^User_Att_Layout, from: int, line_w: f32) {
		for k in from ..< L.count do L.items[k].r.x -= line_w
	}
	for i in 0 ..< n {
		img := att_is_image_path(atts[i])
		vid := !img && att_is_video_path(atts[i])
		media := img || vid
		num_w := att_is_numbered(ref_mask, i) ? att_num_w(inline_att_num(i, quotes)) : 0
		w := img ? USER_THUMB : (vid ? min(USER_VIDEO_W, max_w) : clamp(measure_text(att_base_name(atts[i]), 12.0, .Regular) + 40.0 + num_w, 80.0, min(220.0, max_w)))
		if x > 0 && x + w > max_w {
			flush(&L, line_start, x - USER_ATT_GAP)
			line_start = L.count
			x = 0
			y += row_h + USER_ATT_GAP
		}
		h := media ? USER_THUMB : USER_FILE_H
		L.items[L.count] = User_Att_Item{r = Rect{x, y + (row_h - h) * 0.5, w, h}, is_img = img, is_vid = vid, idx = i}
		L.count += 1
		x += w + USER_ATT_GAP
	}
	flush(&L, line_start, x - USER_ATT_GAP)
	L.h = y + row_h
	return
}

// Vertical space the attachment row takes above the bubble (0 when none).
user_att_block_h :: proc(atts: []string, max_w: f32, has_text: bool, ref_mask: u128 = 0, quotes: u32 = 0) -> f32 {
	if len(atts) == 0 do return 0
	L := user_att_layout(atts, max_w, ref_mask, quotes)
	return L.h + (has_text ? USER_ATT_GAP : 0)
}

user_bubble_max_w :: #force_inline proc(col_w: f32) -> f32 {
	return min(col_w * 0.80, 680.0)
}

// Counts thumbnails drawn while their picture was still loading, so what is kept of a drawing
// knows to draw again once it arrives (canvas.odin). Their size never depends on it.
g_att_img_waits: u64

// Draws the attachment row with its top-right corner at (right_x, y). Returns the row rect.
// zoom_key identifies the message for attachment_zoom.odin (the attachment's index is added); 0: not clickable.
// ref_mask bits mark 0-based attachments the text refers to (inline_images.odin):
// those show a corner index badge ("1", "2", ...) and bidirectionally hover-link with the bubble.
draw_user_attachments :: proc(dl: ^Draw_List, atts: []string, right_x, y, max_w: f32, th: ^Theme, zoom_key: u64 = 0, ref_mask: u128 = 0, quotes: u32 = 0) -> Rect {
	L := user_att_layout(atts, max_w, ref_mask, quotes)
	if L.count == 0 do return {}
	outline := th.dark ? Color{1, 1, 1, 0.10} : Color{0, 0, 0, 0.10}
	placed_n := int(bits.count_ones(quotes)) // these have numbers in the same count
	for k in 0 ..< L.count do if att_is_numbered(ref_mask, L.items[k].idx) do placed_n += 1
	min_x := right_x
	for k in 0 ..< L.count {
		it := L.items[k]
		r := Rect{right_x + it.r.x, y + it.r.y, it.r.w, it.r.h}
		min_x = min(min_x, r.x)
		p := atts[it.idx]
		placed := att_is_numbered(ref_mask, it.idx)
		idx1 := inline_att_num(it.idx, quotes)
		if placed && zoom_key != 0 do sent_inline_record(dl, r, zoom_key, idx1)
		linked := placed && zoom_key != 0 && sent_inline_is_linked(zoom_key, idx1)
		dimmed := placed && zoom_key != 0 && sent_inline_is_dimmed(zoom_key, idx1, placed_n)
		img_alpha: f32 = dimmed ? 0.48 : 1.0
		if it.is_img || it.is_vid {
			dr := r // stationary on hover: highlight with border & focus ring without shifting layout
			draw_rect(dl, dr, th.surfaces[2], USER_THUMB_R)
			cbuf: [1024]u8
			lifted := zoom_key != 0 && zoom_thumb(dl, dr, p, zoom_key | u64(it.idx), true, USER_THUMB_R, is_video = it.is_vid) // attachment_zoom.odin: open, leaves its slot
			if !lifted && len(p) < len(cbuf) {
				copy(cbuf[:], p)
				cbuf[len(p)] = 0
				iw, ih, u0, v0, u1, v1: f32
				st := diri_os_image_slot(cstring(&cbuf[0]), &iw, &ih, &u0, &v0, &u1, &v1)
				if st == 0 do g_att_img_waits += 1
				if st == 1 {
					cu0, cv0, cu1, cv1 := zoom_cover_uv_for(dr, iw, ih, u0, v0, u1, v1)
					draw_image_rect(dl, dr, cu0, cv0, cu1, cv1, USER_THUMB_R, alpha = img_alpha)
					if it.is_vid do zoom_draw_play_badge(dl, dr, false, img_alpha)
				} else if it.is_vid {
					zoom_draw_play_badge(dl, dr, false, img_alpha)
				} else {
					ic := th.text_muted
					ic[3] *= img_alpha
					draw_ui_icon(dl, .File_06, dr.x + dr.w * 0.5, dr.y + dr.h * 0.5, 16.0, ic)
				}
			}
			bcol := linked ? th.border_strong : outline
			draw_rect(dl, dr, Color{0, 0, 0, 0}, USER_THUMB_R, bcol, 1.0)
			if linked do draw_rect(dl, rect_inset(dr, -2.0), Color{0, 0, 0, 0}, USER_THUMB_R + 2.0, th.focus_ring, 1.5)
			if placed && !lifted do inline_draw_thumb_badge(dl, dr, idx1, false, dimmed ? 0.65 : 1.0)
		} else {
			num_w := placed ? att_num_w(idx1) : 0
			ic, tc := th.text_muted, linked ? th.text : th.text_secondary
			ic[3] *= img_alpha
			tc[3] *= img_alpha
			draw_rect(dl, r, th.surfaces[2], 12.0, linked ? th.border_strong : outline, 1.0)
			ir := Rect{r.x + 15.0 + num_w - 8, r.y + r.h * 0.5 - 8, 16, 16}
			if zoom_key == 0 || !audio_tile_draw(dl, r, ir, p, 12.0, ic, th) do draw_ui_icon(dl, att_icon(p), ir.x + 8, ir.y + 8, 12.5, ic) // audio_player.odin
			draw_text_ellipsized(dl, att_base_name(p), r.x + 28.0 + num_w, r, max(12.0, r.w - 38.0 - num_w), 12.0, tc, .Regular)
			if linked do draw_rect(dl, rect_inset(r, -2.0), Color{0, 0, 0, 0}, 14.0, th.focus_ring, 1.5)
			if placed do inline_draw_thumb_badge(dl, r, idx1, true, dimmed ? 0.65 : 1.0)
		}
	}
	return Rect{min_x, y, right_x - min_x, L.h}
}

// UVs cropped to the centred square of the image (object-fit: cover for a square cell).
cover_uv :: proc(iw, ih, u0, v0, u1, v1: f32) -> (f32, f32, f32, f32) {
	if iw <= 0 || ih <= 0 do return u0, v0, u1, v1
	if iw > ih {
		d := (u1 - u0) * (1 - ih / iw) * 0.5
		return u0 + d, v0, u1 - d, v1
	}
	d := (v1 - v0) * (1 - iw / ih) * 0.5
	return u0, v0 + d, u1, v1 - d
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_reply_head_runs_and_switches :: proc(t: ^testing.T) {
	U :: proc(model: string) -> Store_Message { return Store_Message{from_user = true, model_id = model} }
	A :: proc(model: string) -> Store_Message { return Store_Message{from_user = false, model_id = model} }
	msgs := []Store_Message{
		U("claude-opus-5-5"),
		A("claude-opus-5-5"), // 1 first of thread
		A("claude-opus-5-5"), // 2 same model, no prompt between: continue
		U("claude-opus-5-5"),
		A("claude-opus-5-5"), // 4 after a prompt: first
		U("gpt-6.2-sol"),
		A("gpt-6.2-sol"),     // 6 model changed: switch
		A(""),                // 7 empty id -> thread model (gpt): continue
		A("claude-opus-5-5"), // 8 changed back mid-run: switch
	}
	thread := "gpt-6.2-sol"
	want := [?]Reply_Head{.First, .First, .Continue, .First, .First, .First, .Switch, .Continue, .Switch}
	for w, i in want {
		if msgs[i].from_user do continue
		testing.expectf(t, reply_head_kind(msgs, i, thread) == w, "msg %d: got %v want %v", i, reply_head_kind(msgs, i, thread), w)
	}
	// The pending reply (thinking line) uses the same rule as the reply it becomes.
	testing.expect(t, reply_head_for(msgs[:6], "gpt-6.2-sol", thread) == .Switch)
	testing.expect(t, reply_head_for(msgs[:4], "claude-opus-5-5", thread) == .First)
	testing.expect(t, reply_head_for(nil, "claude-opus-5-5", thread) == .First)
	// Heights: continue adds nothing; a switch adds its line on top of the lead.
	testing.expect(t, reply_head_h(.Continue) == 0)
	testing.expect(t, reply_head_h(.Switch) == reply_head_h(.First) + REPLY_SWITCH_H)
	// Head is part of the height-cache key.
	testing.expect(t, reply_head_key(42, .First) != reply_head_key(42, .Switch))
	testing.expect(t, reply_meta_key(42, true) != reply_meta_key(42, false))
}

@(test)
test_reply_run_ends_and_text :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	steps1 := make([dynamic]string, context.temp_allocator)
	append(&steps1, "Run build.sh")
	msgs := []Store_Message{
		{from_user = true, model_id = "claude-opus-5-5", text = "fix it"},
		{model_id = "claude-opus-5-5", text = "Pushed. Waiting on CI."},
		{model_id = "claude-opus-5-5", text = ""},
		{model_id = "claude-opus-5-5", text = "All checks pass."},
		{model_id = "claude-opus-5-5", text = STEERED_TEXT, steps = steps1}, // steered with work stays visible
		{model_id = "claude-opus-5-5", text = STEERED_TEXT},                 // bare steered: hidden
		{model_id = "gpt-6.2-sol", text = "Second opinion."},
		{model_id = "gpt-6.2-sol", text = "Tagged reply.", mention = {is_cross_agent = true, child_thread_id = "t-kid"}},
		{from_user = true, model_id = "claude-opus-5-5", text = "thanks"},
	}
	// Run 1..4: only 4 ends the Claude run (5 is hidden, 6 switches model).
	testing.expect(t, !reply_run_ends(msgs, 1, "t-run", "claude-opus-5-5"))
	testing.expect(t, !reply_run_ends(msgs, 2, "t-run", "claude-opus-5-5"))
	testing.expect(t, !reply_run_ends(msgs, 3, "t-run", "claude-opus-5-5"))
	testing.expect(t, reply_run_ends(msgs, 4, "t-run", "claude-opus-5-5"))
	// Model switch & tagged block each end their own run.
	testing.expect(t, reply_run_ends(msgs, 6, "t-run", "claude-opus-5-5"))
	testing.expect(t, reply_run_ends(msgs, 7, "t-run", "claude-opus-5-5"))

	f1, l1 := reply_run_bounds(msgs, 1, "t-run", "claude-opus-5-5")
	f4, l4 := reply_run_bounds(msgs, 4, "t-run", "claude-opus-5-5")
	testing.expect(t, f1 == 1 && l1 == 4 && f4 == 1 && l4 == 4)
	testing.expect_value(t, reply_run_text(msgs, 4, "t-run", "claude-opus-5-5"), "Pushed. Waiting on CI.\n\nAll checks pass.")
	testing.expect(t, reply_run_has_text(msgs, 4, "t-run", "claude-opus-5-5"))

	// Standalone steered reply with steps only has no visible prose.
	only_steered := []Store_Message{
		{from_user = true, text = "go"},
		{model_id = "claude-opus-5-5", text = STEERED_TEXT, steps = steps1},
	}
	testing.expect(t, !reply_run_has_text(only_steered, 1, "t-s", "claude-opus-5-5"))
	testing.expect_value(t, reply_run_text(only_steered, 1, "t-s", "claude-opus-5-5"), "")
}

@(test)
test_user_attachment_layout :: proc(t: ^testing.T) {
	testing.expect(t, att_is_image_path("/a/b/Shot.PNG"))
	testing.expect(t, att_is_image_path("x.jpeg"))
	testing.expect(t, !att_is_image_path("/a/notes.md"))
	testing.expect(t, !att_is_image_path("/a/png"))
	testing.expect(t, att_base_name("/a/b/c.txt") == "c.txt")

	one := user_att_layout([]string{"/x/a.png"}, 400)
	testing.expect(t, one.count == 1 && one.h == USER_THUMB)
	testing.expect(t, one.items[0].r.x == -USER_THUMB, "flush right")

	three := user_att_layout([]string{"/x/a.png", "/x/b.jpg", "/x/c.webp"}, 400)
	testing.expect(t, three.count == 3 && three.h == USER_THUMB)
	testing.expect(t, three.items[2].r.x + three.items[2].r.w == 0, "last thumb ends at the right edge")
	testing.expect(t, three.items[1].r.x + three.items[1].r.w + USER_ATT_GAP == three.items[2].r.x)

	// Narrow: wraps to a second line, both lines flush right.
	wrap := user_att_layout([]string{"/x/a.png", "/x/b.png", "/x/c.png"}, 140)
	testing.expect(t, wrap.h == USER_THUMB * 2 + USER_ATT_GAP)
	testing.expect(t, wrap.items[2].r.y > 0 && wrap.items[2].r.x == -USER_THUMB)

	testing.expect(t, user_att_block_h(nil, 400, true) == 0)
	testing.expect(t, user_att_block_h([]string{"/x/a.png"}, 400, true) == USER_THUMB + USER_ATT_GAP)
	testing.expect(t, user_att_block_h([]string{"/x/a.png"}, 400, false) == USER_THUMB)

	cu0, _, cu1, _ := cover_uv(200, 100, 0, 0, 1, 1)
	testing.expect(t, abs(cu0 - 0.25) < 1e-5 && abs(cu1 - 0.75) < 1e-5)
}

// ── Shared block measurements (measure pass, click layout pass and draw pass agree) ──

USER_TURN_GAP :: f32(16.0)

// Height of a sent message: attachment row (+gap) and text bubble. The bubble is 0 when the
// message is attachments only, or its text only names them (inline_images.odin).
chat_user_block_h :: proc(m: ^Store_Message, col_w, body_pt: f32) -> (att_h, bubble_h, lh, text_w: f32) {
	max_bw := user_bubble_max_w(col_w)
	has_text := len(m.text) > 0 && !user_msg_only_atts(m)
	att_h = user_att_block_h(m.attachments[:], max_bw, has_text, user_msg_ref_mask(m), user_msg_quote_mask(m))
	lh = 20.0 // mention pills sit inside the line box; they never change line height
	if has_text {
		used_w, th_h, _ := user_fold_measure(user_msg_display_text(m), max(60.0, max_bw - 28.0), body_pt, lh, m.user_open, m.fold) // images in place (inline_images.odin)
		bubble_h = th_h + 18.0
		text_w = used_w
	}
	return
}

// A sent bubble's width and where its text starts. It hugs the text with `pad_x` either side,
// and is never narrower than its two rounded ends; a text narrower than that (one letter) sits
// in the middle, so both sides stay equal.
user_bubble_fit :: proc(used_w, pad_x, radius, max_bw: f32) -> (bw, text_dx: f32) {
	bw = min(max_bw, max(used_w + 2 * pad_x, 2 * radius))
	return bw, max(pad_x, (bw - used_w) * 0.5)
}

// A sent bubble in a split pane: narrower and tighter than the chat's, laid out by the same
// user_bubble_measure / user_text_layout pair at `wrap_w`, so the text fits its bubble.
SPLIT_BUBBLE_PAD_X :: f32(12.0)
SPLIT_BUBBLE_PAD_Y :: f32(8.0)
SPLIT_BUBBLE_LH :: f32(20.0)
SPLIT_BUBBLE_R :: f32(14.0)

split_user_bubble_size :: proc(text: string, col_w, body_pt: f32, open := false, motion := Fold_Motion{}) -> (bw, bh, wrap_w, text_dx: f32) {
	max_bw := min(col_w * 0.80, 420.0)
	wrap_w = max(60.0, max_bw - 2 * SPLIT_BUBBLE_PAD_X)
	used_w, th_h, _ := user_fold_measure(text, wrap_w, body_pt, SPLIT_BUBBLE_LH, open, motion) // user_fold.odin
	bw, text_dx = user_bubble_fit(used_w, SPLIT_BUBBLE_PAD_X, SPLIT_BUBBLE_R, max_bw)
	return bw, th_h + 2 * SPLIT_BUBBLE_PAD_Y, wrap_w, text_dx
}

// Space above a reply's content: its head plus the pad that puts the first line on the logo.
chat_reply_pre_h :: proc(m: ^Store_Message, k: Reply_Head, steps_drawn: bool) -> f32 {
	return reply_head_h(k) + reply_content_pad(m, steps_drawn)
}

// What the daemon leaves in a reply the person steered away from before it said anything
// (daemon.odin, live_turns.odin, group_chat.odin). It stays in the store as a marker and is never shown.
STEERED_TEXT :: "(Steered)"

// A steered-away reply, or tagged agent's block, with nothing else in it: no work or answers.
reply_bare_steered :: proc(m: ^Store_Message) -> bool {
	if m.from_user || m.text != STEERED_TEXT do return false
	return len(m.steps) == 0 && len(m.asked) == 0 && !m.mention.pending && !m.mention.failed
}

// Such a reply is not drawn, unless it is live or has subagents under it. Nor is anything a
// session posted only for this chat's agent (group_agent_only).
reply_steered_away :: proc(m: ^Store_Message, live: bool, thread_id: string, mi: int) -> bool {
	if group_agent_only(m) do return true // for the agent, not the person (group_chat.odin)
	if live || !reply_bare_steered(m) do return false
	return len(subagents_parent_steps(m, thread_id, mi)) == 0
}
