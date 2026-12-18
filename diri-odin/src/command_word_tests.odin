package diri

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
cw_apply :: proc(js: string) {
	v, _ := json.parse_string(js, allocator = context.temp_allocator)
	cmd_client_apply(v.(json.Object))
}

// Which words are commands, what a badge adds to a line, and that everything else is untouched.
@(test)
test_command_words_in_sent_text :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the app's lists
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	before, _ := user_text_measure("/zqcmd go", 600, 14, 20)
	rev := g_cmd_names_rev
	cw_apply(`{"agent":"claude","cwd":"/diri-test/cmd-words","items":[{"name":"zqcmd"},{"name":"zqpack:run"}]}`)
	testing.expect(t, g_cmd_names_rev != rev, "new names")

	for w in ([]string{"/zqcmd", "/zqpack:run"}) do testing.expectf(t, cmd_word_known(w), "%s", w)
	for w in ([]string{"/", "/tmp", "/zqcmd,", "/zqcmd/x", "zqcmd", "src/zqcmd", "/zqcm"}) do testing.expectf(t, !cmd_word_known(w), "%s is text", w)

	// A bubble measured before the list came is measured again.
	after, h := user_text_measure("/zqcmd go", 600, 14, 20)
	// The badge swaps the word's width for its own; how much that adds depends on the font.
	grow := cmd_pill_w("/zqcmd", 14) - measure_text("/zqcmd", 14, .Regular)
	testing.expectf(t, grow > 0 && abs(after - before - grow) < 0.5, "room for the badge: %.1f -> %.1f, expected +%.1f", before, after, grow)
	testing.expect_value(t, h, f32(20)) // and never a taller line

	// The same lettering as a file's pill in the same message.
	fm := mention_pill_measure("@a.odin", Mention_Token{end = 7, kind = .File}, 14, .Regular, false, 20)
	testing.expect_value(t, cmd_pill_w("/zqcmd", 14) - 2 * CMD_PILL_PAD_X, measure_text("/zqcmd", fm.chip_pt, .Regular))

	// Alone, in markdown, right-to-left, and beside a mention, drawing takes the measured width.
	quads := make([]Quad, 4096, context.temp_allocator)
	th := theme_dark()
	for s in ([]string{"/zqcmd go", "**now**\n- /zqcmd go", "شغّل /zqcmd الآن", "@src/a.odin /zqcmd go", "run /zqcmd"}) {
		for max_w in ([]f32{600, 90}) {
			dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
			mw, mh := user_text_measure(s, max_w, 14, 20)
			dw, dh := user_text_layout(&dl, s, 10, 10, max_w, 14, 20, th.text, &th)
			testing.expectf(t, abs(mw - dw) < 0.01 && mh == dh, "%q at %.0f: %.1fx%.1f, drawn %.1fx%.1f", s, max_w, mw, mh, dw, dh)
			testing.expectf(t, mw <= max_w, "%q fits %.0f", s, max_w)
		}
	}

	// Beside a mention: code keeps its text; the mention stays.
	s := "@src/a.odin /zqcmd `x /zqcmd` /tmp\n```\n/zqcmd\n```\n/zqcmd"
	toks := cmd_tokens_merge(s, mention_tokens_cached(s))
	testing.expect_value(t, len(toks), 3)
	if len(toks) == 3 {
		testing.expect_value(t, toks[0].kind, Mention_Kind.File)
		testing.expect_value(t, s[toks[1].start:toks[1].end], "/zqcmd")
		testing.expect_value(t, toks[2].start, strings.last_index(s, "/zqcmd"))
	}

	// Replies and notes lay out as before.
	testing.expect(t, !g_words_cmds && !words_is_cmd("/zqcmd", {}), "only sent text")
}
