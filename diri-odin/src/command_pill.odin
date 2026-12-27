package diri

// The commands and skills named in a sent message ("/code-review") draw as a badge. The word is
// still text: it wraps, selects and copies like the words around it, in markdown and right-to-left
// messages too (words_md.odin, words_rtl.odin), and beside @mention pills (mention_tokens.odin).
//
// A word is a command when it is exactly "/name" and an agent here has that name, so "/tmp",
// "/review," and "src/main" stay text. The names are the lists the app already keeps for the "/"
// menu (agent_commands.odin); a chat opened before its list is known asks for it.

import "core:strings"
import "core:sync"

CMD_PILL_PAD_X :: f32(8.0)
CMD_PILL_STYLE :: Font_Style.Regular // with mention_pill_font_pt: the same lettering as a file's pill beside it

// On while a sent bubble's typed text is laid out (user_text_layout): replies and notes stay plain.
@(thread_local)
g_words_cmds: bool

// Changes when the names do: bubbles measured before are measured again (a badge is wider than
// its word).
g_cmd_names_rev: u64

// Caller holds g_cmd_gui.mu.
cmd_names_rev_update :: proc() {
	h: u64 = 0xcbf29ce484222325
	for &e in g_cmd_gui.entries do for &it in e.items do h = (h ~ text_hash(it.name)) * 0x100000001b3
	g_cmd_names_rev = h
}

// `word`, whole, is "/name" of a command some agent here has.
cmd_word_known :: proc(word: string) -> bool {
	if len(word) < 2 || word[0] != '/' do return false
	for i in 1 ..< len(word) do if !cmd_name_byte(word[i]) do return false
	name := word[1:]
	sync.guard(&g_cmd_gui.mu)
	for &e in g_cmd_gui.entries do for &it in e.items do if it.name == name do return true
	return false
}

// A plain word of a sent message that draws as a badge.
words_is_cmd :: proc(word: string, flags: Words_Inline_Flags) -> bool {
	return g_words_cmds && flags == {} && cmd_word_known(word)
}

// `body_pt` is the size of the text around the badge, here and in cmd_pill_draw.
cmd_pill_w :: proc(word: string, body_pt: f32) -> f32 {
	return measure_text(word, mention_pill_font_pt(body_pt), CMD_PILL_STYLE) + CMD_PILL_PAD_X * 2.0
}

// `r` is the badge's advance by the line's height. `alpha` follows the text's, which fades in.
cmd_pill_draw :: proc(dl: ^Draw_List, r: Rect, word: string, body_pt, alpha: f32, th: ^Theme) {
	ink := theme_tok(th, .Link)
	fill := ink
	ink[3] *= alpha
	fill[3] = (th.dark ? 0.16 : 0.11) * alpha
	h := r.h - 1.0 // a sliver between badges on neighbouring lines
	if skin_draw_chip(dl, Rect{r.x, r.y + 0.5, r.w, h}, th, alpha = alpha) { // skin_blades.odin
		ink = th.text
		ink[3] *= alpha
	} else do draw_rect(dl, Rect{r.x, r.y + 0.5, r.w, h}, fill, h * 0.5)
	draw_text_ellipsized(dl, word, r.x + CMD_PILL_PAD_X, r, max(0, r.w - CMD_PILL_PAD_X * 2.0), mention_pill_font_pt(body_pt), ink, CMD_PILL_STYLE)
}

// `toks` with the commands between them, in order, for a message that also has @mentions.
// Fenced and inline code is skipped, as in mention_tokens_parse.
cmd_tokens_merge :: proc(text: string, toks: []Mention_Token) -> []Mention_Token {
	if strings.index_byte(text, '/') < 0 do return toks
	out := make([dynamic]Mention_Token, 0, len(toks) + 4, context.temp_allocator)
	ti := 0
	fence, code := false, false
	for i := 0; i < len(text); {
		if !code && (i == 0 || text[i - 1] == '\n') && strings.has_prefix(text[i:], "```") {
			fence = !fence
			i += 3
			continue
		}
		if !fence && text[i] == '`' do code = !code
		if ti < len(toks) && toks[ti].start == i {
			append(&out, toks[ti])
			i = max(i + 1, toks[ti].end)
			ti += 1
			continue
		}
		if !fence && !code && text[i] == '/' && (i == 0 || text[i - 1] <= ' ') {
			end := i + 1
			for end < len(text) && text[end] > ' ' do end += 1
			if cmd_word_known(text[i:end]) {
				append(&out, Mention_Token{start = i, end = end, kind = .Command})
				i = end
				continue
			}
		}
		i += 1
	}
	return out[:]
}

// A sent message on screen that may name a command: ask for its chat's list if the app has none
// yet (the "/" menu hasn't been opened there since launch).
cmd_names_want :: proc(app: ^App_State, th: ^Store_Thread, m: ^Store_Message) {
	if th == nil || len(th.host) > 0 || !(strings.has_prefix(m.text, "/") || strings.contains(m.text, " /") || strings.contains(m.text, "\n/")) do return
	agent := agent_commands_key(model_spec_by_id(len(m.model_id) > 0 ? m.model_id : th.model_id))
	cwd := th.cwd
	if len(cwd) == 0 && th.group_idx >= 0 && th.group_idx < len(app.client.state.groups) do cwd = app.client.state.groups[th.group_idx].path
	if len(agent) == 0 || cmd_cache_find(&g_cmd_gui, agent, cwd) != nil do return
	_ = cmd_client_items(&app.client, agent, cwd)
}
