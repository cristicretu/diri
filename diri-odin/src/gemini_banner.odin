package diri

// The turn owns the error. A model change in the composer must not relabel it.
gemini_failed_404 :: proc(t: ^Store_Thread) -> bool {
	if t == nil || t.running || !gemini_model_missing(t.last_error) || len(t.messages) == 0 do return false
	m := &t.messages[len(t.messages) - 1]
	return !m.from_user && model_spec_by_id(m.model_id).provider == .Gemini
}

// Over the composer (chat_notice.odin): "Gemini couldn’t continue. This model may be unavailable."
// and Change model.
Gemini_Banner :: struct {
	card, change: Rect, // and its button
	title, detail, action: string,
	title_w, detail_w: f32, // detail 0: no room for it
	pad: f32,
}

gemini_banner :: proc(t: ^Store_Thread, comp: Rect, below: f32, loc: Locale) -> (b: Gemini_Banner) {
	if t == nil || comp.w < 150 do return
	if t.elsewhere do return t3_notice(t, comp, below, loc) // t3_import.odin
	retrying := t.running && t.gemini_retrying
	if !retrying && !gemini_failed_404(t) do return
	labels := [Locale][5]string{
		.EN = {"Gemini stopped responding.", " Continuing in this chat…", "Gemini couldn’t continue.", " This model may be unavailable.", "Change model"},
		.ES = {"Gemini dejó de responder.", " Reanudando el chat…", "Gemini no pudo continuar.", " Es posible que el modelo no esté disponible.", "Cambiar modelo"},
		.ZH = {"Gemini 已停止响应。", "正在当前对话中继续…", "Gemini 无法继续。", "此模型可能暂时不可用。", "切换模型"},
		.JA = {"Gemini の応答が停止しました。", "このチャットで続行中…", "Gemini は続行できませんでした。", "このモデルは利用できない可能性があります。", "モデルを変更"},
		.KO = {"Gemini가 응답을 멈췄습니다.", " 이 채팅에서 계속하는 중…", "Gemini가 계속할 수 없습니다.", " 이 모델을 사용할 수 없을 수 있습니다.", "모델 변경"},
	}
	words := labels[loc]
	b.title, b.detail = words[0], words[1]
	if !retrying do b.title, b.detail, b.action = words[2], words[3], words[4]
	b.pad = CHAT_NOTICE_H + CHAT_NOTICE_GAP
	b.card = chat_notice_card_r(comp, comp.y - below)
	room := b.card.w - FAM_INSET * 2
	if !retrying {
		bw := chat_notice_btn_w(b.action)
		b.change = {b.card.x + b.card.w - CHAT_NOTICE_EDGE - bw, b.card.y + CHAT_NOTICE_EDGE, bw, CHAT_NOTICE_BTN_H}
		room = b.change.x - CHAT_NOTICE_TEXT_GAP - b.card.x - FAM_INSET
	}
	pt := chat_notice_pt(.Default)
	b.title_w = min(measure_text(b.title, pt, .Regular), max(0, room))
	if dw := measure_text(b.detail, pt, .Regular); b.title_w + dw <= room do b.detail_w = dw
	return
}

gemini_banner_draw :: proc(dl: ^Draw_List, b: Gemini_Banner, th: ^Theme, mx, my: f32, blocked: bool) {
	r := b.card
	if r.w == 0 do return
	ff_ask_draw_surface(dl, r, th)
	pt := chat_notice_pt(.Default)
	draw_text_ellipsized(dl, b.title, r.x + FAM_INSET, r, b.title_w + 1, pt, th.text, .Regular)
	if b.detail_w > 0 do draw_text_centered_y(dl, b.detail, r.x + FAM_INSET + b.title_w, r, pt, th.text_secondary, .Regular)
	if b.change.w > 0 do chat_notice_btn(dl, b.change, b.action, true, th, !blocked && rect_contains(b.change, mx, my))
}
