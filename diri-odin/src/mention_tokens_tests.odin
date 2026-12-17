package diri

import "core:strings"
import "core:testing"

@(private = "file")
mt_parse :: proc(s: string) -> []Mention_Token {
	out := make([dynamic]Mention_Token, 0, 4, context.temp_allocator)
	mention_tokens_parse(s, &out)
	return out[:]
}

@(test)
test_mention_tokens_agents_and_files :: proc(t: ^testing.T) {
	s := "@Neon read @src/main.odin and @README.md, mail a@b.co `@Opus` (@Neon)."
	toks := mt_parse(s)
	testing.expect_value(t, len(toks), 4)
	if len(toks) < 4 do return
	testing.expect(t, toks[0].kind == .Agent && s[toks[0].start:toks[0].end] == "@Neon")
	testing.expect(t, toks[1].kind == .File && s[toks[1].start:toks[1].end] == "@src/main.odin")
	testing.expect(t, toks[2].kind == .File && s[toks[2].start:toks[2].end] == "@README.md", "trailing comma is not part of the path")
	testing.expect(t, toks[3].kind == .Agent && s[toks[3].start:toks[3].end] == "@Neon", "agent in parens, period trimmed")
	testing.expect(t, !mention_looks_like_file("team"))
	testing.expect(t, !mention_looks_like_file("v1.2"))
	testing.expect(t, mention_looks_like_file("a/b"))

	// Codex gets bare paths; Claude and Gemini read @path themselves.
	testing.expect_value(t, mention_files_for_provider("@Neon see @src/a.ts", .Codex), "@Neon see src/a.ts")
	testing.expect_value(t, mention_files_for_provider("see @src/a.ts", .Claude), "see @src/a.ts")
}

@(private = "file")
mt_field :: proc(s: string, cursor: int) -> Text_Field {
	f: Text_Field
	_ = field_append_text(&f, s, true)
	f.cursor = cursor
	f.sel_anchor = -1
	return f
}

@(private = "file")
mt_key :: proc(k: Key_Code, mods: u32 = 0) -> Event {
	return Event{kind = .Key_Down, key = k, mods = mods}
}

@(test)
test_mention_tokens_atomic_editing :: proc(t: ^testing.T) {
	s := "ask @Neon about @src/main.odin now"
	toks := mt_parse(s)
	testing.expect_value(t, len(toks), 2)
	if len(toks) < 2 do return
	neon_s, neon_e := toks[0].start, toks[0].end // 4, 9

	// Backspace right after a token removes the whole token.
	f := mt_field(s, neon_e)
	testing.expect(t, mention_tokens_handle_key(&f, mt_key(.Backspace), toks))
	testing.expect_value(t, field_str(&f), "ask  about @src/main.odin now")
	testing.expect_value(t, f.cursor, neon_s)

	// Forward delete right before a token removes it too.
	f = mt_field(s, toks[1].start)
	testing.expect(t, mention_tokens_handle_key(&f, mt_key(.Delete), toks))
	testing.expect_value(t, field_str(&f), "ask @Neon about  now")

	// Elsewhere backspace is ordinary.
	f = mt_field(s, 3)
	testing.expect(t, !mention_tokens_handle_key(&f, mt_key(.Backspace), toks))

	// The caret never rests inside: moving left from the end lands on the start, right on the end.
	f = mt_field(s, neon_e - 1)
	f.cursor_active = true
	mention_tokens_snap(&f, neon_e, toks)
	testing.expect_value(t, f.cursor, neon_s)
	f.cursor = neon_s + 1
	mention_tokens_snap(&f, neon_s, toks)
	testing.expect_value(t, f.cursor, neon_e)
	// A click inside goes to the nearer edge.
	f.cursor = neon_s + 1
	mention_tokens_snap(&f, neon_s + 1, toks)
	testing.expect_value(t, f.cursor, neon_s)

	// Selections grow to cover tokens, so copy and cut take whole tokens as text.
	f = mt_field(s, neon_s + 2)
	f.sel_anchor = 0
	mention_tokens_snap(&f, 0, toks)
	testing.expect_value(t, field_selected_text(&f), "ask @Neon")
	f = mt_field(s, len(s))
	f.sel_anchor = neon_s + 2
	mention_tokens_snap(&f, len(s), toks)
	testing.expect(t, strings.has_prefix(field_selected_text(&f), "@Neon about"), "anchor moved to the token start")

	// Paste round-trips: the text of the selection parses back to the same tokens.
	back := mt_parse(field_selected_text(&f))
	testing.expect_value(t, len(back), 2)
}

@(test)
test_mention_bubble_measure_equals_draw :: proc(t: ^testing.T) {
	// The owner's bubble: a pill then words that wrap to a second line.
	text := "@Neon what do you think about the plan, anyhow?"
	toks := mt_parse(text)
	testing.expect_value(t, len(toks), 1)
	pt: f32 = 14.0
	for max_w in ([]f32{120, 180, 240, 300, 600}) {
		used_w, h := measure_text_with_mentions(text, max_w, pt, 20.0)
		items := make([dynamic]Mention_Flow_Item, 0, 32, context.temp_allocator)
		w2, lines := mention_flow_layout(text, toks, max_w, pt, .Regular, &items)
		testing.expect_value(t, h, f32(lines) * 20.0)
		testing.expect_value(t, w2, used_w)
		// Every drawn item ends inside the measured width, and the pill line height is the text's.
		for it in items do testing.expectf(t, it.x + it.w <= used_w + 0.01 || text[it.start] == ' ', "item %q at %v+%v exceeds %v (max %v)", text[it.start:it.end], it.x, it.w, used_w, max_w)
		// Drawing at the measured width reproduces the same lines.
		_, lines2 := mention_flow_layout(text, toks, max_w, pt, .Regular, &items)
		testing.expect_value(t, lines2, lines)
	}
	// Pills never change line height: same height as the text without the mention parsed.
	_, h_one := measure_text_with_mentions("@Neon hi", 600, pt, 20.0)
	testing.expect_value(t, h_one, f32(20.0))
}

@(test)
test_mention_project_files_list :: proc(t: ^testing.T) {
	root := #directory // the src folder of this checkout
	_, paths := mention_files_list(root, context.temp_allocator)
	found := false
	for p in paths do if strings.has_suffix(p, "mention_tokens.odin") { found = true; break }
	testing.expect(t, found, "lists the project's files")
	for p in paths do testing.expect(t, strings.index_byte(p, ' ') < 0, "no paths with spaces (they can't be tokens)")
}

// What a candidate is comes from its payload, and what picking it writes comes from there too.
@(test)
test_mention_payload_decides_what_picking_does :: proc(t: ^testing.T) {
	file: Mention_File
	file.path_len = copy(file.path_buf[:], "src/main.odin")
	spec := model_spec_by_id("claude-opus-5-5")
	Want :: struct {
		payload: Mention_Payload,
		kind:    Mention_Candidate_Kind,
		handle:  string,
		text:    string, // "" : not what this is about
	}
	for w in ([?]Want{
		{Mention_Agent{model = spec}, .Agent, "@Opus", "ask @Opus "},
		{file, .File, "main.odin", "ask @src/main.odin "},
		{Mention_Thread{}, .Thread, "Auth", ""},
		{Mention_Project{}, .Project, "api", ""},
		{Mention_PR{number = 42, state = .Merged}, .PR, "#42", ""},
		{Mention_Command{}, .Command, "/review", ""},
	}) {
		c := Mention_Candidate{payload = w.payload}
		c.handle_len = copy(c.handle_buf[:], w.handle)
		testing.expect_value(t, mention_candidate_kind(&c), w.kind)
		if len(w.text) == 0 do continue
		f: Text_Field
		_ = field_append_text(&f, "ask @m", false)
		st := new(Mention_Popup_State)
		defer free(st)
		st.open, st.trigger_start, st.trigger_end, st.candidate_count = true, 4, 6, 1
		st.candidates[0] = c
		testing.expect(t, mention_apply_completion(&f, st))
		testing.expect_value(t, field_str(&f), w.text)
	}
	blank: Mention_Candidate
	testing.expect_value(t, mention_candidate_kind(&blank), Mention_Candidate_Kind.Agent)
}
