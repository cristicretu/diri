package diri

import "core:sync"
import "core:testing"

// Stop (or typing over it) silences the reply being read, not every reply after it.
@(test)
test_cvoice_reads_the_next_reply_after_an_interruption :: proc(t: ^testing.T) {
	sync.lock(&g_dterm_test_mu)
	defer sync.unlock(&g_dterm_test_mu)
	had := g_app.client.has_state
	g_app.client.has_state = true
	old_threads, old_voice := g_app.client.state.threads, g_app.voice
	g_app.voice = {}
	defer {
		g_app.client.state.threads, g_app.voice = old_threads, old_voice
		g_app.client.has_state = had
		app_set_active_thread_id(&g_app, "")
	}
	g_app.client.state.threads = make([dynamic]Store_Thread, context.temp_allocator)
	say :: proc(tid, jid, text: string) {
		th: Store_Thread
		th.id = tid
		th.messages = make([dynamic]Store_Message, context.temp_allocator)
		append(&th.messages, Store_Message{text = text, jid = jid})
		append(&g_app.client.state.threads, th)
	}
	say("t-cv-a", "a1", "The tests pass now.")
	say("t-cv-b", "b1", "Renamed the file.")
	a := &g_app.client.state.threads[0]
	v := &g_app.voice
	v.auto_speak_enabled = true

	app_set_active_thread_id(&g_app, "t-cv-a")
	testing.expect_value(t, cvoice_auto_take(&g_app), 0)
	v.tts_phase = .Speaking
	voice_begin_stt(v) // the user talks over it
	testing.expect_value(t, cvoice_auto_take(&g_app), -1) // and it stays quiet while the mic is open
	v.stt_phase = .Idle
	testing.expect_value(t, cvoice_auto_take(&g_app), -1) // the silenced reply doesn't start over

	append(&a.messages, Store_Message{from_user = true, text = "and lint?"})
	testing.expect_value(t, cvoice_auto_take(&g_app), -1)
	append(&a.messages, Store_Message{text = "Lint is clean too.", jid = "a2"})
	a.running = true
	testing.expect_value(t, cvoice_auto_take(&g_app), -1)
	a.running = false
	testing.expect_value(t, cvoice_auto_take(&g_app), 2) // the next reply is read

	app_set_active_thread_id(&g_app, "t-cv-b")
	testing.expect_value(t, cvoice_auto_take(&g_app), 0)
	app_set_active_thread_id(&g_app, "t-cv-a")
	testing.expect_value(t, cvoice_auto_take(&g_app), -1) // going back doesn't read it again
}
