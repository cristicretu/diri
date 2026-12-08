package onboarding

import "core:fmt"
import "core:os"
import "core:strings"

// A made-up home folder with something to import from every source: Diri 1.0 (state, hosts,
// notes), Claude Code / Codex history, and herdr. Used by the tests, by `--make-fixture DIR`
// for screenshots, and for `--dry-run --home DIR`.
//
// Discovery skips projects under /tmp and /var/folders, so build fixtures somewhere else
// (the tests use the scratch HOME that build.sh sets).

@(private = "file")
put :: proc(path, body: string) {
	dir := path[:strings.last_index_byte(path, '/')]
	mkdir_all(dir)
	_ = os.write_entire_file(path, transmute([]u8)body)
}

mkdir_all :: proc(path: string) {
	if len(path) == 0 || os.exists(path) do return
	if i := strings.last_index_byte(path, '/'); i > 0 do mkdir_all(path[:i])
	os.make_directory(path)
}

make_fixture :: proc(home: string) {
	h := strings.trim_right(home, "/")
	repos := [3]string{"diri", "website", "api"}
	for r in repos {
		put(fmt.tprintf("%s/code/%s/.git/config", h, r), fmt.tprintf("[remote \"origin\"]\n\turl = git@github.com:acme/%s.git\n", r))
		put(fmt.tprintf("%s/code/%s/README.md", h, r), "fixture\n")
	}

	// Diri 1.0
	d1 := fmt.tprintf("%s/Library/Application Support/Dirijor", h)
	put(fmt.tprintf("%s/state.json", d1), fmt.tprintf(`{{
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
	put(fmt.tprintf("%s/hosts.json", d1), `{"hosts":[{"id":"devbox","name":"Devbox","ssh":"ana@devbox","defaultCwd":"~/code"}]}`)
	put(fmt.tprintf("%s/notes/20261001-133322-55f1.md", d1), "# Release checklist\n\n- [ ] Notarize\n")
	put(fmt.tprintf("%s/notes/20261006-080802-7bf8.md", d1), "# Ideas\n\nGroup chat for agents.\n")

	// Claude Code and Codex history
	cl := `{{"type":"user","cwd":"%s","sessionId":"%s","message":{{"role":"user","content":"%s"}}}}` + "\n"
	put(fmt.tprintf("%s/.claude/projects/-code-api/a1.jsonl", h), fmt.tprintf(cl, fmt.tprintf("%s/code/api", h), "a1", "Add rate limiting to the public API"))
	put(fmt.tprintf("%s/.claude/projects/-code-api/a2.jsonl", h), fmt.tprintf(cl, fmt.tprintf("%s/code/api", h), "a2", "Why is the health check slow?"))
	put(fmt.tprintf("%s/.claude/projects/-code-website/w1.jsonl", h), fmt.tprintf(cl, fmt.tprintf("%s/code/website", h), "w1", "Tighten the pricing page copy"))
	put(fmt.tprintf("%s/.claude/projects/-gone/g1.jsonl", h), fmt.tprintf(cl, fmt.tprintf("%s/code/deleted-project", h), "g1", "This folder no longer exists"))
	cx := `{{"type":"session_meta","payload":{{"cwd":"%s"}},"cwd":"%s"}}` + "\n" + `{{"type":"message","role":"user","content":"Profile the sidebar"}}` + "\n"
	put(fmt.tprintf("%s/.codex/sessions/2026/12/01/rollout-1.jsonl", h), fmt.tprintf(cx, fmt.tprintf("%s/code/diri", h), fmt.tprintf("%s/code/diri", h)))

	// herdr (snapshot v3 with tabs)
	put(fmt.tprintf("%s/.config/herdr/session.json", h), fmt.tprintf(`{{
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
}
