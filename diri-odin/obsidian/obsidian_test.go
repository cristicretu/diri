package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func makeTestVault(t *testing.T) (*Vault, string) {
	t.Helper()
	dir := t.TempDir()
	mustWrite := func(rel, content string) {
		t.Helper()
		full := filepath.Join(dir, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	mustWrite(".obsidian/daily-notes.json", `{"folder":"Daily","format":"YYYY-MM-DD"}`)
	mustWrite(".obsidian/app.json", `{"livePreview":true}`)
	mustWrite(".git/HEAD", "ref: refs/heads/main\n")
	mustWrite("Inbox.md", "---\ntags: [inbox, work/triage]\n---\n# Inbox\nReview [[Projects/Roadmap|Roadmap]] and [[Meeting Notes#Action Items]].\nAlso check #urgent items.\n")
	mustWrite("Projects/Roadmap.md", "---\ntags:\n  - planning\n  - work/triage\naliases: [Q4 Plan]\n---\n# Roadmap\nShip Obsidian MCP.\n\n## Decisions\n- Pure Go helper\n\n## Next\n- Ship PR\n")
	mustWrite("Meeting Notes.md", "Discussed the Q4 Plan with the team (unlinked mention).\n")
	mustWrite("Archive/Dup.md", "Older duplicate.\n")
	mustWrite("Work/Dup.md", "Newer duplicate.\n")
	mustWrite("Daily/2026-04-15.md", "# 2026-04-15\n- Standup\n")

	v, err := OpenVault(dir)
	if err != nil {
		t.Fatal(err)
	}
	return v, v.Root
}

func TestVaultConfinementAndProtectedDirs(t *testing.T) {
	v, root := makeTestVault(t)
	outside := t.TempDir()
	secretFile := filepath.Join(outside, "secret.md")
	if err := os.WriteFile(secretFile, []byte("top secret"), 0o644); err != nil {
		t.Fatal(err)
	}

	// Symlinks inside the vault pointing outside or into .obsidian/.
	if err := os.Symlink(outside, filepath.Join(root, "escape-dir")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(secretFile, filepath.Join(root, "escape-file.md")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(root, ".obsidian"), filepath.Join(root, "obs-link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(outside, "missing.md"), filepath.Join(root, "dangling.md")); err != nil {
		t.Fatal(err)
	}

	badWritePaths := []string{
		"",
		"../outside.md",
		"Projects/../../outside.md",
		"/etc/passwd",
		`C:\Windows\win.ini`,
		"foo\x00bar.md",
		"escape-dir/pwn.md",
		"escape-dir/nested/new.md",
		"escape-file.md",
		"dangling.md",
		".obsidian/app.json",
		".OBSIDIAN/plugins/evil.md",
		".git/hooks/pre-commit",
		".Git/config",
		"obs-link/evil.md",
	}
	for _, p := range badWritePaths {
		if _, _, err := v.ResolvePath(p, true); err == nil {
			t.Errorf("expected write confinement error for %q, got nil", p)
		}
		if _, _, _, err := v.ResolveNoteForTool("create_note", p); err == nil {
			t.Errorf("expected create_note confinement error for %q, got nil", p)
		}
	}

	// Valid new nested path inside vault succeeds.
	_, rel, err := v.ResolvePath("Notes/2026/Ideas.md", true)
	if err != nil || rel != "Notes/2026/Ideas.md" {
		t.Fatalf("expected valid path Notes/2026/Ideas.md, got rel=%q err=%v", rel, err)
	}
}

func TestReadSearchBacklinksTagsDaily(t *testing.T) {
	v, _ := makeTestVault(t)

	info, err := v.VaultInfo()
	if err != nil {
		t.Fatal(err)
	}
	if info["note_count"].(int) != 6 {
		t.Fatalf("expected 6 notes, got %v", info["note_count"])
	}

	// Unambiguous title lookup works.
	note, err := v.ReadNote("Roadmap")
	if err != nil {
		t.Fatal(err)
	}
	if note["path"] != "Projects/Roadmap.md" {
		t.Fatalf("unexpected path: %v", note["path"])
	}
	bls := note["backlinks"].([]string)
	if len(bls) != 1 || bls[0] != "Inbox.md" {
		t.Fatalf("expected backlink from Inbox.md, got %v", bls)
	}

	// Ambiguous title errors listing candidates.
	_, err = v.ReadNote("Dup")
	if err == nil || !strings.Contains(err.Error(), "Archive/Dup.md") || !strings.Contains(err.Error(), "Work/Dup.md") {
		t.Fatalf("expected ambiguity error listing candidates, got: %v", err)
	}

	// Backlinks + unlinked mentions (via alias "Q4 Plan").
	_, linked, unlinked, err := v.GetBacklinks("Roadmap")
	if err != nil {
		t.Fatal(err)
	}
	if len(linked) != 1 || linked[0].Path != "Inbox.md" {
		t.Fatalf("expected 1 linked backlink, got %+v", linked)
	}
	if len(unlinked) != 1 || unlinked[0].Path != "Meeting Notes.md" {
		t.Fatalf("expected 1 unlinked mention from Meeting Notes.md, got %+v", unlinked)
	}

	// Tags across frontmatter + inline.
	tags, err := v.ListTags(50)
	if err != nil {
		t.Fatal(err)
	}
	foundUrgent := false
	foundTriage := false
	for _, tc := range tags {
		if tc.Tag == "urgent" && tc.Count == 1 {
			foundUrgent = true
		}
		if tc.Tag == "work/triage" && tc.Count == 2 {
			foundTriage = true
		}
	}
	if !foundUrgent || !foundTriage {
		t.Fatalf("unexpected tags: %+v", tags)
	}

	// Full-text search with folder/tag filters.
	hits, err := v.SearchNotes("pure go", "Projects", "planning", 10)
	if err != nil || len(hits) != 1 || hits[0]["path"] != "Projects/Roadmap.md" {
		t.Fatalf("unexpected search hits: %+v err=%v", hits, err)
	}

	// Daily note honors .obsidian/daily-notes.json.
	daily, err := v.GetDailyNote("2026-04-15")
	if err != nil {
		t.Fatal(err)
	}
	if daily["path"] != "Daily/2026-04-15.md" || !strings.Contains(daily["content"].(string), "Standup") {
		t.Fatalf("unexpected daily note: %+v", daily)
	}
}

func TestCreateAppendPatchDeleteTrash(t *testing.T) {
	v, root := makeTestVault(t)

	// Create note with auto parent dir + .md suffix.
	res, err := v.CreateNote("Specs/NewFeature", "# New Feature\n\n## Goals\n- Fast\n\n## Notes\nDraft", false)
	if err != nil {
		t.Fatal(err)
	}
	if res["path"] != "Specs/NewFeature.md" {
		t.Fatalf("unexpected path: %v", res)
	}

	// Refuses overwrite when overwrite=false.
	if _, err := v.CreateNote("Specs/NewFeature.md", "boom", false); err == nil {
		t.Fatal("expected overwrite refusal")
	}

	// Append under heading.
	if _, err := v.AppendNote("Specs/NewFeature.md", "- Safe", "## Goals"); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(filepath.Join(root, "Specs/NewFeature.md"))
	got := string(b)
	if !strings.Contains(got, "- Fast\n- Safe\n\n## Notes") {
		t.Fatalf("unexpected heading append output:\n%s", got)
	}

	// Patch note.
	pres, err := v.PatchNote("Specs/NewFeature.md", "Draft", "Final", false)
	if err != nil || pres["replacements"].(int) != 1 {
		t.Fatalf("patch failed: %+v err=%v", pres, err)
	}
	b, _ = os.ReadFile(filepath.Join(root, "Specs/NewFeature.md"))
	if !strings.Contains(string(b), "Final") {
		t.Fatalf("patch did not persist: %s", string(b))
	}

	// Delete to .trash by default.
	dres, err := v.DeleteNote("Specs/NewFeature.md", false)
	if err != nil {
		t.Fatal(err)
	}
	if dres["trash_path"] != ".trash/Specs/NewFeature.md" {
		t.Fatalf("unexpected trash result: %+v", dres)
	}
	if _, err := os.Stat(filepath.Join(root, ".trash/Specs/NewFeature.md")); err != nil {
		t.Fatalf("expected file in .trash: %v", err)
	}

	// Permanent delete.
	if _, err := v.CreateNote("Temp.md", "bye", false); err != nil {
		t.Fatal(err)
	}
	if _, err := v.DeleteNote("Temp.md", true); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(root, "Temp.md")); !os.IsNotExist(err) {
		t.Fatal("expected Temp.md permanently removed")
	}
}

func TestDiscoverVaults(t *testing.T) {
	v1 := t.TempDir()
	v2 := t.TempDir()
	cfgDir := t.TempDir()
	cfgPath := filepath.Join(cfgDir, "obsidian.json")
	cfg := `{"vaults":{"a":{"path":` + mustJSON(v1) + `,"ts":100,"open":false},"b":{"path":` + mustJSON(v2) + `,"ts":200,"open":true},"missing":{"path":"/nonexistent/vault/xyz","ts":300,"open":true}}}`
	if err := os.WriteFile(cfgPath, []byte(cfg), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("DIRI_OBSIDIAN_CONFIG", cfgPath)
	vaults := DiscoverVaults()
	if len(vaults) != 2 {
		t.Fatalf("expected 2 existing vaults, got %+v", vaults)
	}
	if !vaults[0].Open || vaults[0].Path != v2 {
		t.Fatalf("expected open vault first, got %+v", vaults)
	}
}

func mustJSON(s string) string {
	b, _ := json.Marshal(s)
	return string(b)
}

func TestMCPServeAndResolvePathConcurrent(t *testing.T) {
	v, _ := makeTestVault(t)
	var out bytes.Buffer
	srv := NewMCPServer(v, false, &out)

	reqs := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
		`{"jsonrpc":"2.0","id":3,"method":"diri/resolve_path","params":{"tool":"create_note","path":"../escape.md"}}`,
		`{"jsonrpc":"2.0","id":4,"method":"diri/resolve_path","params":{"tool":"create_note","path":"Folder/NewNote"}}`,
		`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"vault_info","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"list_notes","arguments":{"limit":10}}}`,
	}, "\n") + "\n"

	if err := srv.Serve(context.Background(), strings.NewReader(reqs)); err != nil {
		t.Fatal(err)
	}

	byID := map[int]map[string]any{}
	for _, line := range strings.Split(strings.TrimSpace(out.String()), "\n") {
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("bad json line %q: %v", line, err)
		}
		id := int(m["id"].(float64))
		byID[id] = m
	}
	if len(byID) != 6 {
		t.Fatalf("expected 6 responses (WaitGroup drained), got %d", len(byID))
	}
	if byID[1]["result"].(map[string]any)["protocolVersion"] != "2025-06-18" {
		t.Fatalf("unexpected init: %+v", byID[1])
	}
	if byID[3]["error"] == nil {
		t.Fatalf("expected escape error for id=3, got %+v", byID[3])
	}
	if byID[4]["result"].(map[string]any)["path"] != "Folder/NewNote.md" {
		t.Fatalf("unexpected resolve_path result: %+v", byID[4])
	}
}

func TestLiveWatcherEvents(t *testing.T) {
	v, root := makeTestVault(t)
	var mu sync.Mutex
	var events []ObsidianEvent

	ctx, cancel := context.WithCancel(context.Background())
	done := StartWatcher(ctx, v, 40*time.Millisecond, func(ev ObsidianEvent) {
		mu.Lock()
		events = append(events, ev)
		mu.Unlock()
	})
	defer func() {
		cancel()
		<-done
	}()

	// Existing notes must not spam on startup.
	time.Sleep(100 * time.Millisecond)
	mu.Lock()
	if len(events) != 0 {
		t.Fatalf("expected 0 startup events, got %+v", events)
	}
	mu.Unlock()

	// Create, modify, delete a note; also touch .obsidian/ (must be ignored).
	notePath := filepath.Join(root, "LiveWatch.md")
	_ = os.WriteFile(filepath.Join(root, ".obsidian", "ignored.md"), []byte("ignore me"), 0o644)
	if err := os.WriteFile(notePath, []byte("# Watch\nHello #live\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	waitForEvent := func(want string) ObsidianEvent {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			mu.Lock()
			for _, ev := range events {
				if ev.EventType == want && ev.Path == "LiveWatch.md" {
					mu.Unlock()
					return ev
				}
			}
			mu.Unlock()
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for %s event; got %+v", want, events)
		return ObsidianEvent{}
	}

	evCreate := waitForEvent("note.created")
	if evCreate.Title != "LiveWatch" || len(evCreate.Tags) != 1 || evCreate.Tags[0] != "live" {
		t.Fatalf("unexpected create event: %+v", evCreate)
	}

	// Modify content + bump mtime explicitly so fast filesystems observe a change.
	if err := os.WriteFile(notePath, []byte("# Watch\nUpdated body content!\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(2 * time.Second)
	_ = os.Chtimes(notePath, future, future)
	evMod := waitForEvent("note.modified")
	if !strings.Contains(evMod.Snippet, "Updated body content!") {
		t.Fatalf("unexpected modify event: %+v", evMod)
	}

	if err := os.Remove(notePath); err != nil {
		t.Fatal(err)
	}
	_ = waitForEvent("note.deleted")
}

func TestMutatingToolsNeverFallbackAcrossFolders(t *testing.T) {
	v, root := makeTestVault(t)

	if _, err := v.CreateNote("A.md", "root copy", false); err != nil {
		t.Fatal(err)
	}
	if _, err := v.CreateNote("Archive/A.md", "archive copy", false); err != nil {
		t.Fatal(err)
	}

	// Resolving A.md while it exists returns exact root path "A.md".
	_, rel, exists, err := v.ResolveNoteForTool("delete_note", "A.md")
	if err != nil || !exists || rel != "A.md" {
		t.Fatalf("expected A.md resolved, got rel=%q exists=%v err=%v", rel, exists, err)
	}

	// Rename A.md between approval and execution.
	if err := os.Rename(filepath.Join(root, "A.md"), filepath.Join(root, "Renamed.md")); err != nil {
		t.Fatal(err)
	}

	// Mutating operations on "A.md" or "A" must fail with not found and NEVER touch Archive/A.md.
	if _, err := v.DeleteNote("A.md", false); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("expected not found on DeleteNote(A.md, false), got %v", err)
	}
	if _, err := v.DeleteNote("A.md", true); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("expected not found on DeleteNote(A.md, true), got %v", err)
	}
	if _, err := v.DeleteNote("A", false); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("expected not found on DeleteNote(A, false), got %v", err)
	}
	if _, err := v.AppendNote("A.md", "\nappended", ""); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("expected not found on AppendNote(A.md), got %v", err)
	}
	if _, err := v.PatchNote("A.md", "archive", "pwned", false); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("expected not found on PatchNote(A.md), got %v", err)
	}
	if _, _, _, err := v.ResolveNoteForTool("delete_note", "A.md"); err == nil || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("expected not found on ResolveNoteForTool(delete_note, A.md), got %v", err)
	}

	// Archive/A.md must still exist and remain completely untouched.
	got, err := os.ReadFile(filepath.Join(root, "Archive/A.md"))
	if err != nil {
		t.Fatalf("Archive/A.md was lost or moved: %v", err)
	}
	if string(got) != "archive copy" {
		t.Fatalf("Archive/A.md was modified: %q", string(got))
	}
}

func TestConcurrentAppendNoteNoDataLoss(t *testing.T) {
	v, root := makeTestVault(t)
	if _, err := v.CreateNote("Concurrent.md", "# Log\n", false); err != nil {
		t.Fatal(err)
	}

	const workers = 12
	start := make(chan struct{})
	var wg sync.WaitGroup
	errs := make([]error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			<-start
			_, errs[idx] = v.AppendNote("Concurrent.md", fmt.Sprintf("line-%d\n", idx), "")
		}(i)
	}
	close(start)
	wg.Wait()

	for i, err := range errs {
		if err != nil {
			t.Fatalf("worker %d failed: %v", i, err)
		}
	}

	raw, err := os.ReadFile(filepath.Join(root, "Concurrent.md"))
	if err != nil {
		t.Fatal(err)
	}
	content := string(raw)
	for i := 0; i < workers; i++ {
		want := fmt.Sprintf("line-%d", i)
		if !strings.Contains(content, want) {
			t.Errorf("missing %q in final file:\n%s", want, content)
		}
	}

	// Ensure no stray atomic temp files remain.
	entries, err := os.ReadDir(root)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".diri-obsidian-") {
			t.Errorf("stray temp file left behind: %s", e.Name())
		}
	}
}

func TestDeleteNoteTrashSymlinkConfinement(t *testing.T) {
	t.Run("symlinked_trash_root", func(t *testing.T) {
		v, root := makeTestVault(t)
		outside := t.TempDir()
		if _, err := v.CreateNote("secret.md", "confidential", false); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(outside, filepath.Join(root, ".trash")); err != nil {
			t.Fatal(err)
		}

		if _, err := v.DeleteNote("secret.md", false); err == nil {
			t.Fatal("expected error when .trash is a symlink outside vault, got nil")
		}
		// secret.md must still exist inside vault, untouched.
		got, err := os.ReadFile(filepath.Join(root, "secret.md"))
		if err != nil || string(got) != "confidential" {
			t.Fatalf("secret.md was moved or altered: err=%v content=%q", err, string(got))
		}
		// Outside directory must remain empty.
		entries, err := os.ReadDir(outside)
		if err != nil {
			t.Fatal(err)
		}
		if len(entries) != 0 {
			t.Fatalf("expected outside dir to stay empty, got %d entries", len(entries))
		}
	})

	t.Run("symlinked_trash_subdir", func(t *testing.T) {
		v, root := makeTestVault(t)
		outside := t.TempDir()
		if err := os.MkdirAll(filepath.Join(root, ".trash"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(outside, filepath.Join(root, ".trash", "Projects")); err != nil {
			t.Fatal(err)
		}

		if _, err := v.DeleteNote("Projects/Roadmap.md", false); err == nil {
			t.Fatal("expected error when .trash/Projects is a symlink, got nil")
		}
		if _, err := os.Stat(filepath.Join(root, "Projects/Roadmap.md")); err != nil {
			t.Fatalf("Projects/Roadmap.md should still exist in vault: %v", err)
		}
		entries, err := os.ReadDir(outside)
		if err != nil {
			t.Fatal(err)
		}
		if len(entries) != 0 {
			t.Fatalf("expected outside dir to stay empty, got %d entries", len(entries))
		}
	})

	t.Run("symlinked_trash_target_file", func(t *testing.T) {
		v, root := makeTestVault(t)
		outside := t.TempDir()
		outsideFile := filepath.Join(outside, "target.md")
		if err := os.WriteFile(outsideFile, []byte("outside"), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := v.CreateNote("secret.md", "confidential", false); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(root, ".trash"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(outsideFile, filepath.Join(root, ".trash", "secret.md")); err != nil {
			t.Fatal(err)
		}

		if _, err := v.DeleteNote("secret.md", false); err == nil {
			t.Fatal("expected error when .trash/secret.md is a symlink, got nil")
		}
		if _, err := os.Stat(filepath.Join(root, "secret.md")); err != nil {
			t.Fatalf("secret.md should still exist in vault: %v", err)
		}
	})
}
