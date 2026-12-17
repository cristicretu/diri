package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-code-blocks OUT [light]`: a reply with code in four fences, headless,
// through the real app_frame. HOME is OUT/home.
//   blocks.png     Rust, TypeScript, Odin and a diff; the long command wraps
//   scrolled.png   Wrap turned off on the long command, after a sideways swipe over it
//   copied.png     one block just copied, pointer still on its button
//   settled.png    two seconds later
//   wrap-on.png    an email draft and a diff, wrapped and numbered by line, the pointer over the
//                  draft: its Wrap shows; wrap-narrow.png the same in a narrow window
//   wrap-off.png   Wrap turned off on the draft
// and prints what a drag, a triple-click and a double-click in the wrapped draft would copy.

@(private = "file")
Cr :: struct {
	quads: [^]Quad,
	cap:   i32,
	qc:    i32,
	bg:    [4]f32,
	w, h:  f32,
	out:   string,
}

@(private = "file")
cr_r: Cr

@(private = "file")
cr_frame :: proc(events: []Event) {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	_ = app_frame(raw_data(events), i32(len(events)), cr_r.w, cr_r.h, 1.0 / 60, cr_r.quads, cr_r.cap, &cr_r.qc, &cr_r.bg, &dark, &ime)
}

@(private = "file")
cr_png :: proc(name: string) {
	path := fmt.tprintf("%s/%s.png", cr_r.out, name)
	if !diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), cr_r.qc, cr_r.w, cr_r.h, &cr_r.bg[0]) do fmt.eprintln("render failed:", path)
}

@(private = "file")
cr_settle :: proc(events: []Event = nil) {
	cr_frame(events)
	for _ in 0 ..< 60 do cr_frame(nil)
}

@(private = "file")
CODE_REPLY :: "The retry now waits longer each time and gives up after five tries.\n\n```rust\n/* Backoff doubles up to\n   a 30 second ceiling. */\n#[derive(Debug)]\npub fn delay<'a>(try_no: u32, name: &'a str) -> Duration {\n    let secs = 2u64.pow(try_no).min(30); // never above 30\n    Duration::from_secs(secs)\n}\n```\n\nThe caller passes its own limit:\n\n```ts\nconst limit: number = options?.limit ?? 5\nconst url = `https://example.com/jobs/${id}`\nfor (let i = 0; i < limit; i++) await retry(url)\n```\n\n```diff\n--- a/src/retry.ts\n+++ b/src/retry.ts\n@@ -12,4 +12,4 @@ export async function retry\n   const res = await fetch(url)\n-  if (!res.ok) throw new Error(\"failed\")\n+  if (!res.ok) return retry(url, tries + 1)\n   return res.json()\n```\n\n```odin\ndelay :: proc(try_no: int) -> f32 {\n\treturn min(30, f32(1 << uint(try_no))) // seconds\n}\n```\n\nTo watch it against a slow server:\n\n```bash\ncurl --silent --retry 5 --retry-max-time 30 --header \"Accept: application/json\" \"https://example.com/jobs?state=failed&limit=100\" | jq '.jobs[] | select(.tries > 3)' > failed.json\n```"

@(private = "file")
WRAP_REPLY :: "Here is the email with the new date:\n\n```text\nSubject: Moving the launch review to Thursday\n\nHi Dana,\n\nThanks for the notes on the draft. I folded all of them in, moved the review to Thursday the 14th at 10:00, and asked Sam to bring the latest numbers so we can settle the pricing page in the same meeting.\n\nIf Thursday does not suit you, Friday morning is open too.\n\nBest,\nRobin\n```\n\nAnd the change to the template:\n\n```diff\n--- a/emails/review.txt\n+++ b/emails/review.txt\n@@ -1,3 +1,3 @@\n-Subject: Launch review on Tuesday\n+Subject: Moving the launch review to Thursday, with the pricing page on the agenda as well\n \tCafé, déjà vu, naïve résumé, 日本語のテキストも折り返します, accents and wide characters in one long line\n+token=Zm9vYmFyYmF6cXV4cXV1eGNvcmdlZ3JhdWx0Z2FycGx5d2FsZG9mcmVkcGx1Z2h4eXp6eTEyMzQ1Njc4OTBhYmNkZWZnaGlqa2xtbm9wcXJzdHV2d3h5eg\n```"

@(private = "file")
cr_click :: proc(x, y: f32, clicks := 1) {
	cr_frame({Event{kind = .Mouse_Move, x = x, y = y}, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(clicks)}, Event{kind = .Mouse_Up, x = x, y = y}})
}

// The rows line `line` of the block between y0 and y1 wrapped into.
@(private = "file")
cr_rows :: proc(line: i32, y0, y1: f32) -> (lo, hi: int) {
	wi := &g_app.words_wi
	lo, hi = -1, -1
	for r, i in wi.runs[:wi.run_count] {
		if r.code_line != line || r.r.y < y0 || r.r.y > y1 do continue
		if lo < 0 do lo = i
		hi = i
	}
	return
}

@(private = "file")
cr_wrap :: proc() -> int {
	for i in 0 ..< g_app.agent_count {
		if agent_id(&g_app.agents[i]) == "t-code-wrap" do select_agent(&g_app, i)
	}
	cr_r.w = 900
	cr_settle({Event{kind = .Mouse_Move, x = 4, y = 300}})
	wi := &g_app.words_wi
	if wi.copy_count < 2 {
		fmt.eprintln("render-code-blocks: expected the draft and the diff, got", wi.copy_count)
		return 1
	}
	draft, diff := wi.copies[0], wi.copies[1]
	cr_settle({Event{kind = .Mouse_Move, x = draft.r.x - 200, y = draft.r.y + 60}})
	if wi.wrap_count != 1 {
		fmt.eprintln("render-code-blocks: Wrap should show over the draft, got", wi.wrap_count)
		return 1
	}
	cr_png("wrap-on")
	for name in ([?]string{"wrap-off", ""}) { // off, and on again
		w := wi.wraps[0].r
		cr_click(w.x + w.w * 0.5, w.y + w.h * 0.5)
		cr_settle()
		if wi.copies[0].r.y != draft.r.y do fmt.eprintln("render-code-blocks: the draft moved from", draft.r.y, "to", wi.copies[0].r.y)
		if len(name) > 0 do cr_png(name)
	}
	cr_settle({Event{kind = .Mouse_Move, x = 4, y = 300}})

	// What a copy of a selection would take, without the real clipboard.
	diff = wi.copies[1]
	lo, hi := cr_rows(5, draft.r.y, diff.r.y) // "Thanks for the notes ..."
	if lo < 0 || hi <= lo {
		fmt.eprintln("render-code-blocks: the draft's long line should wrap")
		return 1
	}
	z := wi.runs[hi]
	intro: Rect // "Here is the email ..." above the draft
	for r in wi.runs[:wi.run_count] do if r.text == "Here" do intro = r.r
	cr_frame({Event{kind = .Mouse_Move, x = intro.x + 1, y = intro.y + intro.h * 0.5}, Event{kind = .Mouse_Down, x = intro.x + 1, y = intro.y + intro.h * 0.5, key = Key_Code(1)}})
	cr_frame({Event{kind = .Mouse_Move, x = z.r.x + 60, y = z.r.y + z.r.h * 0.5}})
	cr_frame({Event{kind = .Mouse_Up, x = z.r.x + 60, y = z.r.y + z.r.h * 0.5}})
	fmt.printf("drag from the text above into the draft:\n%q\n", words_extract_selected_text(wi, &g_app.words_sel))
	m := wi.runs[lo + 1]
	cr_click(m.r.x + 30, m.r.y + m.r.h * 0.5, 3)
	cr_frame(nil)
	fmt.printf("triple-click on its second row:\n%q\n", words_extract_selected_text(wi, &g_app.words_sel))
	cr_png("wrap-line")
	if tlo, thi := cr_rows(7, diff.r.y, 1e9); thi > tlo { // "+token=..." broken inside the word
		r := wi.runs[thi]
		cr_click(r.r.x + 10, r.r.y + r.r.h * 0.5, 2)
		cr_frame(nil)
		fmt.printf("double-click on the token's last row:\n%q\n", words_extract_selected_text(wi, &g_app.words_sel))
	}
	g_app.words_sel = {}
	cr_r.w = 560
	cr_settle({Event{kind = .Mouse_Move, x = 4, y = 300}})
	cr_png("wrap-narrow")
	return 0
}

code_block_render_main :: proc(args: []string) -> int {
	out := strings.trim_right(args[0], "/")
	if !strings.has_prefix(out, "/") {
		fmt.eprintln("render-code-blocks: give an absolute OUT")
		return 2
	}
	home := fmt.aprintf("%s/home", out)
	wl_mkdir_all(home)
	os.set_env("HOME", home)
	code_block_fixture(home)
	if !diri_os_headless_init(2, 1) {
		fmt.eprintln("render-code-blocks: Metal unavailable")
		return 1
	}
	cr_r.quads = diri_os_headless_quad_buf(&cr_r.cap)
	cr_r.out = out
	g_welcome_headless = true
	app_init()
	themes_store_init(themes_default_path())
	if store_state_load(fmt.tprintf("%s/.diri-odin/state.json", home), &g_app.client.state) {
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
	}
	g_app.dark_mode = !slice.contains(args, "light")
	g_themes.builtin_auto = false
	g_app.sidebar_open = false
	for i in 0 ..< g_app.agent_count {
		if agent_id(&g_app.agents[i]) == "t-code-1" do select_agent(&g_app, i)
	}
	cr_r.w, cr_r.h = 900, 1240
	cr_settle()
	cr_png("blocks")

	wi := &g_app.words_wi
	if wi.copy_count < 3 {
		fmt.eprintln("render-code-blocks: expected code on screen, got", wi.copy_count)
		return 1
	}
	last := wi.copies[wi.copy_count - 1].r
	at := Event{kind = .Mouse_Move, x = last.x - 200, y = last.y + 50}
	cr_settle({at})
	if wi.wrap_count != 1 {
		fmt.eprintln("render-code-blocks: Wrap should show over the command, got", wi.wrap_count)
		return 1
	}
	w := wi.wraps[0].r
	cr_click(w.x + w.w * 0.5, w.y + w.h * 0.5)
	cr_settle()
	for _ in 0 ..< 8 do cr_frame({Event{kind = .Scroll, x = at.x, y = at.y, dx = -40}})
	cr_settle({Event{kind = .Mouse_Move, x = 4, y = 300}})
	cr_png("scrolled")

	// As its Copy button does, without touching the real clipboard.
	b := wi.copies[1]
	words_mark_copied(b.key, b.y_doc)
	cr_frame({Event{kind = .Mouse_Move, x = b.r.x + b.r.w * 0.5, y = b.r.y + b.r.h * 0.5}})
	cr_png("copied")
	diri_sleep_ms(2000)
	cr_frame(nil)
	cr_png("settled")
	return cr_wrap()
}

@(private = "file")
code_block_fixture :: proc(home: string) {
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.exists(path) do return
	wave_fixture(home)
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	if !store_state_load(path, &st) do return
	now := now_unix_ms() / 1000
	t := Store_Thread{
		id         = strings.clone("t-code-1"),
		kind       = .Chat,
		group_idx  = 1,
		title      = strings.clone("Retry with backoff"),
		cwd        = fmt.aprintf("%s/code/website", home),
		updated_at = now - 30,
		live_from  = -1,
	}
	append(&t.messages, Store_Message{from_user = true, text = strings.clone("Make the job retry back off."), started_at = now - 200})
	append(&t.messages, Store_Message{text = strings.clone(CODE_REPLY), started_at = now - 150, worked_secs = 41})
	append(&st.threads, t)
	w := Store_Thread{
		id         = strings.clone("t-code-wrap"),
		kind       = .Chat,
		group_idx  = 1,
		title      = strings.clone("Launch review email"),
		cwd        = fmt.aprintf("%s/code/website", home),
		updated_at = now - 20,
		live_from  = -1,
	}
	append(&w.messages, Store_Message{from_user = true, text = strings.clone("Move the review to Thursday and redo the email."), started_at = now - 100})
	append(&w.messages, Store_Message{text = strings.clone(WRAP_REPLY), started_at = now - 90, worked_secs = 12})
	append(&st.threads, w)
	_ = store_state_save_atomic(path, &st)
}
