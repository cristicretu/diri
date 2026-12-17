package diri

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-odin --render-code-blocks OUT [light]`: a reply with code in four fences, headless,
// through the real app_frame. HOME is OUT/home.
//   blocks.png     Rust, TypeScript, Odin and a diff, the long command at its left edge
//   scrolled.png   after a sideways swipe over the long command
//   copied.png     one block just copied, pointer still on its button
//   settled.png    two seconds later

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
	return 0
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
		kind       = strings.clone("chat"),
		group_idx  = 1,
		title      = strings.clone("Retry with backoff"),
		cwd        = fmt.aprintf("%s/code/website", home),
		updated_at = now - 30,
		live_from  = -1,
	}
	append(&t.messages, Store_Message{from_user = true, text = strings.clone("Make the job retry back off."), started_at = now - 200})
	append(&t.messages, Store_Message{text = strings.clone(CODE_REPLY), started_at = now - 150, worked_secs = 41})
	append(&st.threads, t)
	_ = store_state_save_atomic(path, &st)
}
