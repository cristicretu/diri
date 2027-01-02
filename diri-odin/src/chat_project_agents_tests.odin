package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Each stand-in exists only in the destination. A launch in the old folder cannot answer.
// The Claude stand-in also checks the actual stream-json input without recording a prompt.
@(private = "file")
PROJECT_CLAUDE :: `import json, sys
assert "--resume" not in sys.argv and "--fork-session" not in sys.argv
for line in sys.stdin:
    if json.loads(line).get("type") == "user":
        assert "same order twice" in line and "original ID" in line and "Continue" in line
        print('{"type":"system","subtype":"init","session_id":"new-claude"}')
        print('{"type":"assistant","message":{"content":[{"type":"text","text":"Remembered."}]},"session_id":"new-claude"}')
        print('{"type":"result","subtype":"success","result":"Remembered.","session_id":"new-claude"}')
        break
`

@(test)
test_chat_project_agent_launches :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // POSIX test driver
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	diri_posix_ignore_sigpipe() // like the daemon when a stand-in exits after its answer
	saved, data := test_home_save(), g_test_data_dir
	defer test_home_restore(saved)
	defer g_test_data_dir = data
	home := os.make_directory_temp("", "move-agent-*", context.temp_allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	defer os.remove_all(home)
	os.set_env("HOME", home)
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(g_test_data_dir)
	acp_test_lock_dirs(home)
	defer acp_test_unlock_dirs()
	wrapper := fmt.tprintf("%s/mock", home)
	_ = os.write_entire_file(wrapper, "#!/bin/sh\nexec /usr/bin/python3 ./agent.py \"$@\"\n")
	_ = os.chmod(wrapper, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	old := g_ask_agent_bin_override
	defer g_ask_agent_bin_override = old
	for p in Agent_Provider do g_ask_agent_bin_override[p] = wrapper

	for test in ([]struct{model, sid: string}{
		{"claude-opus-5-5", ""}, {"codex", "exec-0001"}, {"codex", "gone-42"},
		{"acp:opencode", ""}, {"acp:pi", ""}, {"gemini-4-neon-high", ""}, {"grok-4.5", ""},
	}) {
		model := test.model
		d: Daemon
		project_test_init(&d, home)
		d.state.prefs.prompt_suggestions = false
		d.state.prefs.codex_suggestions_off = true
		defer {
			for &j in d.jobs {
				if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
				daemon_job_destroy(&j)
			}
			delete(d.jobs)
			delete(d.reap_pids); delete(d.reap_hard)
			turn_resume_daemon_destroy(&d.turn_resume)
			store_state_destroy(&d.state)
		}
		th := &d.state.threads[0]
		spec := model_spec_by_id(model)
		th.last_provider = spec.provider
		src, dst := d.state.groups[0].path, d.state.groups[1].path
		agent := FAKE_ACP_AGENT
		switch spec.provider {
		case .Claude: agent = PROJECT_CLAUDE
		case .Codex:
			agent = FAKE_CODEX_APP_SERVER
			th.codex_sid = strings.clone(test.sid)
		case .Gemini:
			agent = FAKE_AGY_ACP
			th.gemini_sid = strings.clone("old-gemini")
		case .Grok:   th.grok_sid = strings.clone("old-grok")
		case .Acp:
			th.acp_agent = strings.clone(model)
			th.acp_sid = fmt.aprintf("%s/old-session", src)
			_ = os.write_entire_file(th.acp_sid, "session")
			if pi_is_model(model) do agent = FAKE_PI_RPC
		}
		_ = os.write_entire_file(fmt.tprintf("%s/agent.py", dst), agent)
		project_test_move(&d, 1)
		// A send composed against a stale state can still name the source.
		daemon_launch_thread_turn(&d, 0, spec, "Continue", src, nil, false, defer_sync = true)
		if !testing.expectf(t, len(d.jobs) == 1, "%s starts", model) do return
		job := &d.jobs[0]
		if job.codex != nil {
			testing.expect_value(t, job.codex.cwd, dst)
			testing.expect(t, strings.contains(job.codex.fresh_prompt, "original ID"))
		} else if job.acp != nil {
			testing.expect(t, job.acp.cwd == dst && len(job.acp.load_sid) == 0 && strings.contains(job.acp.prompt, "original ID"))
		} else if job.pi != nil {
			testing.expect(t, job.pi.cwd == dst && job.pi.use_fresh && strings.contains(job.pi.prompt, "original ID"))
		}
		start := time.tick_now()
		for len(d.jobs) > 0 && time.tick_since(start) < 10 * time.Second {
			daemon_poll_jobs(&d)
			time.sleep(5 * time.Millisecond)
		}
		testing.expectf(t, len(d.jobs) == 0 && !th.running && len(th.last_error) == 0, "%s finished in the new directory", model)
		if !testing.expect(t, len(th.messages) == 4 && th.messages[2].text == "Continue" && th.cwd == dst) do return
		reply := th.messages[3].text
		switch spec.provider {
		case .Claude: testing.expect(t, reply == "Remembered." && th.claude_sid == "new-claude")
		case .Codex:  testing.expect(t, reply == "Got: Continue" && th.codex_sid == (test.sid == "gone-42" ? "thr-1" : test.sid))
		case .Gemini: testing.expect(t, th.gemini_sid == "agy-new-1" && len(reply) > 0)
		case .Grok, .Acp: testing.expectf(t, strings.contains(reply, "original ID") && strings.contains(reply, "Continue"), "%s received history", model)
		}
	}
}
