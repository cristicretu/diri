package diri

import "core:fmt"
import "core:os"
import "core:strings"

// A made-up home folder with something to import from every source: Diri 1.0 (state, hosts,
// notes), Claude Code / Codex history, T3 Code, herdr, and Rex. Used by the tests and by `--render-welcome`.
//
// Discovery skips projects under /tmp and /var/folders, so build fixtures somewhere else
// (the tests use the scratch HOME that build.sh sets).

@(private = "file")
wl_put :: proc(path, body: string) {
	dir := path[:strings.last_index_byte(path, '/')]
	wl_mkdir_all(dir)
	_ = os.write_entire_file(path, transmute([]u8)body)
}

wl_mkdir_all :: proc(path: string) {
	if len(path) == 0 || os.exists(path) do return
	if i := strings.last_index_byte(path, '/'); i > 0 do wl_mkdir_all(path[:i])
	os.make_directory(path)
}

wl_make_fixture :: proc(home: string) {
	h := strings.trim_right(home, "/")
	repos := [3]string{"diri", "website", "api"}
	for r in repos {
		wl_put(fmt.tprintf("%s/code/%s/.git/config", h, r), fmt.tprintf("[remote \"origin\"]\n\turl = git@github.com:acme/%s.git\n", r))
		wl_put(fmt.tprintf("%s/code/%s/README.md", h, r), "fixture\n")
	}

	// Diri 1.0
	d1 := fmt.tprintf("%s/Library/Application Support/Dirijor", h)
	wl_put(fmt.tprintf("%s/state.json", d1), fmt.tprintf(`{{
  "version": 1,
  "projects": [
    {{"id": "local:%[0]s/code/diri", "root": "%[0]s/code/diri", "name": "diri"}},
    {{"id": "local:%[0]s/code/website", "root": "%[0]s/code/website", "name": "website"}}
  ],
  "sessions": [
    {{"id": "s_fix", "kind": {{"claudeCode": {{}}}}, "cwd": "%[0]s/code/diri", "projectID": "local:%[0]s/code/diri",
      "title": "Fix the login redirect", "titleSource": 4, "agentSessionID": "550e8400-e29b-41d4-a716-446655440000",
      "status": {{"idle": {{}}}}, "resumability": "resumable", "createdAt": 1764000000000.0, "updatedAt": 1764003600000.0}},
    {{"id": "s_docs", "kind": {{"codex": {{}}}}, "cwd": "%[0]s/code/diri", "projectID": "local:%[0]s/code/diri",
      "title": "Update the API docs", "titleSource": 4, "status": {{"idle": {{}}}}, "resumability": "live",
      "createdAt": 1764000000000.0, "updatedAt": 1764002000000.0}},
    {{"id": "s_dev", "kind": {{"shell": {{}}}}, "cwd": "%[0]s/code/website", "projectID": "local:%[0]s/code/website",
      "title": "npm run dev", "titleSource": 5, "status": {{"idle": {{}}}}, "resumability": "live",
      "createdAt": 1764000000000.0, "updatedAt": 1764001000000.0}},
    {{"id": "s_old", "kind": {{"claudeCode": {{}}}}, "cwd": "%[0]s/code/website", "projectID": "local:%[0]s/code/website",
      "title": "Old pricing experiment", "titleSource": 2, "agentSessionID": "11111111-2222-3333-4444-555555555555",
      "status": {{"exited": {{"_0": {{"reason": "archived"}}}}}}, "resumability": "resumable",
      "createdAt": 1763000000000.0, "updatedAt": 1763000500000.0, "archivedAt": 1763000500000.0}}
  ]
}}`, h))
	wl_put(fmt.tprintf("%s/hosts.json", d1), `{"hosts":[{"id":"devbox","name":"Devbox","ssh":"ana@devbox","defaultCwd":"~/code"}]}`)
	wl_put(fmt.tprintf("%s/notes/20261001-133322-55f1.md", d1), "# Release checklist\n\n- [ ] Notarize\n")
	wl_put(fmt.tprintf("%s/notes/20261006-080802-7bf8.md", d1), "# Ideas\n\nGroup chat for agents.\n")

	// Claude Code and Codex history
	cl := `{{"type":"user","cwd":"%s","sessionId":"%s","message":{{"role":"user","content":"%s"}}}}` + "\n"
	wl_put(fmt.tprintf("%s/.claude/projects/-code-api/a1.jsonl", h), fmt.tprintf(cl, fmt.tprintf("%s/code/api", h), "a1", "Add rate limiting to the public API"))
	wl_put(fmt.tprintf("%s/.claude/projects/-code-api/a2.jsonl", h), fmt.tprintf(cl, fmt.tprintf("%s/code/api", h), "a2", "Why is the health check slow?"))
	wl_put(fmt.tprintf("%s/.claude/projects/-code-website/w1.jsonl", h), fmt.tprintf(cl, fmt.tprintf("%s/code/website", h), "w1", "Tighten the pricing page copy"))
	wl_put(fmt.tprintf("%s/.claude/projects/-gone/g1.jsonl", h), fmt.tprintf(cl, fmt.tprintf("%s/code/deleted-project", h), "g1", "This folder no longer exists"))
	cx := `{{"type":"session_meta","payload":{{"cwd":"%s"}},"cwd":"%s"}}` + "\n" + `{{"type":"message","role":"user","content":"Profile the sidebar"}}` + "\n"
	wl_put(fmt.tprintf("%s/.codex/sessions/2026/12/01/rollout-1.jsonl", h), fmt.tprintf(cx, fmt.tprintf("%s/code/diri", h), fmt.tprintf("%s/code/diri", h)))

	// T3 Code
	if db := t3_fix_open(h); db != nil {
		t3_fix_add(db, .V2, {id = "webhooks", title = "Retry failed webhooks", project = fmt.tprintf("%s/code/api", h), provider = "claudeAgent", model = "claude-opus-5-5", msgs = {"u:Retry webhooks that fail with a 5xx", "a:They retry three times now, 1, 5 and 25 minutes apart."}})
		t3_fix_add(db, .V2, {id = "og", title = "Share images for posts", project = fmt.tprintf("%s/code/website", h), provider = "codex", model = "gpt-6.2-sol", days_ago = 2, msgs = {"u:Make a share image for each post", "a:Each post has one now."}})
		t3_fix_close(db, h)
	}

	// herdr (snapshot v3 with tabs)
	wl_put(fmt.tprintf("%s/.config/herdr/session.json", h), fmt.tprintf(`{{
  "version": 3,
  "workspaces": [
    {{"id": "w1", "custom_name": "api", "identity_cwd": "%[0]s/code/api", "active_tab": 0,
      "tabs": [{{"custom_name": null, "root_pane": 1, "layout": {{"Split": {{"first": {{"Pane": 1}}, "second": {{"Pane": 2}}}}}},
        "panes": {{
          "1": {{"cwd": "%[0]s/code/api", "agent_name": "claude",
                 "agent_session": {{"source": "claude", "agent": "claude", "kind": "id", "value": "0b6f2c1e-7a3d-4c55-9e1f-2a4b6c8d0e1f"}}}},
          "2": {{"cwd": "%[0]s/code/api", "label": "server"}}
        }}}}]}}
  ]
}}`, h))

	// Rex (read-only mock CLI in <home>/.local/bin/rex: 2 sessions, 3 local terminal panes,
	// plus 1 non-terminal block and 1 remote block that the importer skips)
	when ODIN_OS != .Windows {
		rex_bin := fmt.tprintf("%s/.local/bin/rex", h)
		wl_put(rex_bin, fmt.tprintf(`#!/bin/sh
while [ $# -gt 0 ]; do
  case "$1" in
    --autostart=*) shift ;;
    --timeout) shift 2 ;;
    --timeout=*) shift ;;
    *) break ;;
  esac
done
case "$1" in
  ls)
    printf '{{"sessions":[{{"session_id":"session:01a10000-0000-7000-8000-000000000001","label":"api"}},{{"session_id":"session:01a10000-0000-7000-8000-000000000002","label":"website-dev"}}]}}'
    ;;
  api)
    if [ "$2" = "call" ] && [ "$3" = "server.status" ]; then
      printf '{{"host_id":"host-fixture-local","instance_id":"inst-fixture-1"}}'
    else
      exit 1
    fi
    ;;
  session)
    if [ "$2" = "inspect" ]; then
      case "$3" in
        session:01a10000-0000-7000-8000-000000000001)
          printf '{{"session_id":"session:01a10000-0000-7000-8000-000000000001","label":"api","windows":[{{"window_id":"window:1","label":"Window 11aa22bb","layers":[{{"layer_id":"layer:1","kind":"tiled","blocks":[{{"block_id":"block:01a10000-0000-7000-8000-000000000101","label":"auth refactor","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-fixture-local"}},{{"block_id":"block:01a10000-0000-7000-8000-000000000102","label":"shell","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-fixture-local"}},{{"block_id":"block:01a10000-0000-7000-8000-000000000103","label":"docs preview","creator_name":"com.superlogical.browser","flavor":"com.superlogical.browser.page","host_id":"host-fixture-local"}},{{"block_id":"block:01a10000-0000-7000-8000-000000000104","label":"remote gpu","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-remote-gpu"}}]}}]}}]}}'
          ;;
        session:01a10000-0000-7000-8000-000000000002)
          printf '{{"session_id":"session:01a10000-0000-7000-8000-000000000002","label":"website-dev","windows":[{{"window_id":"window:2","label":"tests","layers":[{{"layer_id":"layer:2","kind":"tiled","blocks":[{{"block_id":"block:01a10000-0000-7000-8000-000000000201","label":"shell","creator_name":"com.superlogical.terminal","flavor":"com.superlogical.terminal.shell","host_id":"host-fixture-local"}}]}}]}}]}}'
          ;;
        *) exit 3 ;;
      esac
    else
      exit 1
    fi
    ;;
  block)
    if [ "$2" = "call" ] && [ "$3" = "-b" ]; then
      bid="$4"
      method="$5"
      case "$bid:$method" in
        block:01a10000-0000-7000-8000-000000000101:process)
          printf '{{"foreground":{{"pid":101,"user_id":501,"name":"claude","argv0":"claude","cwd":"%[0]s/code/api"}},"home":"%[0]s","last_exit":null}}'
          ;;
        block:01a10000-0000-7000-8000-000000000101:pwd)
          printf '{{"pwd":"%[0]s/code/api"}}'
          ;;
        block:01a10000-0000-7000-8000-000000000101:program_resume_records)
          printf '{{"records":[{{"owner":{{"pid":101,"name":"claude"}},"program":"claude","cwd":"%[0]s/code/api","reported_at":"2026-12-10T10:00:00Z","chosen":true,"trusted":true,"rule":"claude","command":["claude","--resume","77777777-8888-4999-aaaa-bbbbbbbbbbbb"]}}]}}'
          ;;
        block:01a10000-0000-7000-8000-000000000102:process)
          printf '{{"foreground":{{"pid":102,"user_id":501,"name":"zsh","argv0":"-zsh","cwd":"%[0]s/code/api"}},"home":"%[0]s","last_exit":null}}'
          ;;
        block:01a10000-0000-7000-8000-000000000102:pwd)
          printf '{{"pwd":"%[0]s/code/api"}}'
          ;;
        block:01a10000-0000-7000-8000-000000000102:program_resume_records)
          printf '{{"records":[]}}'
          ;;
        block:01a10000-0000-7000-8000-000000000201:process)
          printf '{{"foreground":{{"pid":201,"user_id":501,"name":"codex","argv0":"codex","cwd":"%[0]s/code/website"}},"home":"%[0]s","last_exit":null}}'
          ;;
        block:01a10000-0000-7000-8000-000000000201:pwd)
          printf '{{"pwd":"%[0]s/code/website"}}'
          ;;
        block:01a10000-0000-7000-8000-000000000201:program_resume_records)
          printf '{{"records":[{{"owner":{{"pid":201,"name":"codex"}},"program":"codex","cwd":"%[0]s/code/website","reported_at":"2026-12-10T10:05:00Z","chosen":true,"trusted":true,"rule":"codex","command":["codex","resume","019a2f7e-5b1c-7d3e-9f40-6a8b2c1d0e57"]}}]}}'
          ;;
        *) exit 1 ;;
      esac
    else
      exit 1
    fi
    ;;
  *) exit 1 ;;
esac
`, h))
		_ = os.chmod(rex_bin, {.Read_User, .Write_User, .Execute_User})
	}
}
