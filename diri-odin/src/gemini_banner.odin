package diri

// The turn owns the error. A model change in the composer must not relabel it.
gemini_failed_404 :: proc(t: ^Store_Thread) -> bool {
	if t == nil || t.running || !gemini_model_missing(t.last_error) || len(t.messages) == 0 do return false
	m := &t.messages[len(t.messages) - 1]
	return !m.from_user && model_spec_by_id(m.model_id).provider == .Gemini
}

Gemini_Banner :: struct {
	card, change: Rect,
	title, detail, action: string,
	pad: f32,
}

gemini_banner :: proc(t: ^Store_Thread, comp: Rect, below: f32, loc: Locale) -> (b: Gemini_Banner) {
	if t == nil || comp.w < 150 do return
	retrying := t.running && t.gemini_retrying
	if !retrying && !gemini_failed_404(t) do return
	labels := [Locale][5]string{
		.EN = {"Gemini stopped responding", "Continuing in this chat…", "Gemini couldn’t continue", "This model may be unavailable.", "Change model"},
		.ES = {"Gemini dejó de responder", "Reanudando el chat…", "Gemini no pudo continuar", "Es posible que el modelo no esté disponible.", "Cambiar modelo"},
		.ZH = {"Gemini 已停止响应", "正在当前对话中继续…", "Gemini 无法继续", "此模型可能暂时不可用。", "切换模型"},
	}
	words := labels[loc]
	b.title, b.detail = words[0], words[1]
	if !retrying do b.title, b.detail, b.action = words[2], words[3], words[4]
	w := comp.w - 60
	_, title_h := measure_text_wrapped(b.title, w, 14, 19, .Medium)
	_, detail_h := measure_text_wrapped(b.detail, w, 14, 19)
	h := 32 + title_h + 3 + detail_h
	if !retrying do h += 36
	b.pad = h + 8
	b.card = {comp.x, comp.y - below - b.pad, comp.w, h}
	if !retrying {
		b.change = {comp.x + 44, b.card.y + h - 44, min(w, measure_text(b.action, 12, .Medium) + 24), 28}
	}
	return
}

gemini_banner_draw :: proc(dl: ^Draw_List, b: Gemini_Banner, th: ^Theme, mx, my: f32, blocked: bool) {
	r := b.card
	if r.w == 0 do return
	draw_surface(dl, r, 2, 22, th)
	draw_ui_icon(dl, b.change.w > 0 ? .Alert_Circle : .Refresh_Cw_01, r.x + 24, r.y + 25, 16, th.text)
	h := draw_text_wrapped(dl, b.title, r.x + 44, r.y + 16, r.w - 60, 14, 19, th.text, .Medium)
	_ = draw_text_wrapped(dl, b.detail, r.x + 44, r.y + 19 + h, r.w - 60, 14, 19, th.text_secondary)
	if b.change.w > 0 {
		hot := !blocked && rect_contains(b.change, mx, my)
		draw_rect(dl, b.change, hot ? th.text_secondary : th.text, 14)
		draw_text_center(dl, b.action, b.change, 12, th.surfaces[1], .Medium)
	}
}
